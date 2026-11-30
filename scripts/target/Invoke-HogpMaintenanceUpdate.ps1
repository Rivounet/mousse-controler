[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
$ExpectedSchema = 'mousse-hogp-maintenance-config-v1'
$RequestSchema = 'mousse-hogp-maintenance-request-v1'

function Get-Sha256Bytes([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Get-Sha256File([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToUpperInvariant()
}

function Normalize-Sha256([string]$Value, [string]$Name) {
    $value = ($Value -replace '[:\s]', '').ToUpperInvariant()
    if ($value -notmatch '^[0-9A-F]{64}$') { throw "$Name is not a SHA-256 value" }
    return $value
}

function Assert-RegularPath([string]$Path, [switch]$RequireLeaf) {
    $full = [IO.Path]::GetFullPath($Path)
    if ($RequireLeaf -and -not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw "Required file is missing: $full"
    }
    $item = Get-Item -LiteralPath $full -Force
    while ($item) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Reparse point refused: $($item.FullName)"
        }
        $item = if ($item -is [IO.DirectoryInfo]) { $item.Parent } else { $item.Directory }
    }
    return $full
}

function Assert-ExactKeys($Value, [string[]]$Expected, [string]$Name) {
    $actual = @($Value.PSObject.Properties.Name | Sort-Object)
    $wanted = @($Expected | Sort-Object)
    if (($actual -join "`n") -cne ($wanted -join "`n")) {
        throw "$Name has an unexpected shape"
    }
}

function Replace-FileAtomicNoBackup([string]$Source, [string]$Destination) {
    $destinationFull = [IO.Path]::GetFullPath($Destination)
    $discard = Join-Path ([IO.Path]::GetDirectoryName($destinationFull)) `
        ('.discard.' + [Guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::Replace([IO.Path]::GetFullPath($Source), $destinationFull, $discard)
    } finally {
        Remove-Item -LiteralPath $discard -Force -ErrorAction SilentlyContinue
    }
}

function Write-JsonAtomic([string]$Path, $Value) {
    $temporary = "$Path.new.$([Guid]::NewGuid().ToString('N'))"
    try {
        $Value | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temporary -Encoding utf8
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            Replace-FileAtomicNoBackup $temporary $Path
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-ScheduledTask([ValidateSet('Run', 'End')][string]$Operation, [string]$Name) {
    $scheduler = Join-Path $env:SystemRoot 'System32\schtasks.exe'
    $output = & $scheduler "/$Operation" /TN $Name 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Task Scheduler $Operation failed with exit code $LASTEXITCODE"
    }
}

function Get-ControlProcessCount([string]$ExecutablePath) {
    $expected = [IO.Path]::GetFullPath($ExecutablePath)
    return @(Get-CimInstance Win32_Process -Filter "Name='HogpControlAgent.exe'" |
        Where-Object {
            $_.ExecutablePath -and [IO.Path]::GetFullPath($_.ExecutablePath).Equals(
                $expected, [StringComparison]::OrdinalIgnoreCase)
        }).Count
}

function Wait-ControlProcess([string]$ExecutablePath, [int]$ExpectedCount) {
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    do {
        $count = Get-ControlProcessCount $ExecutablePath
        if ($count -eq $ExpectedCount) { return }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Expected $ExpectedCount control process, observed $count"
}

function Wait-ScheduledTaskState([string]$Name, [string]$ExpectedState) {
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    do {
        $state = (Get-ScheduledTask -TaskName $Name -ErrorAction Stop).State.ToString()
        if ($state -eq $ExpectedState) { return }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Expected task state $ExpectedState, observed $state"
}

function Invoke-MaintenancePhaseCheckpoint([string]$Stage) {
    # Deliberately empty in production. The transaction harness overrides this
    # protected-script seam to inject deterministic failures after each phase.
}

function Assert-MaintenanceTriplet(
        [string]$ControlExecutablePath,
        [string]$InstallManifestPath,
        [string]$StatePath,
        [string]$ExpectedContract,
        [string]$ExpectedConfigSha256) {
    $executableHash = Get-Sha256File $ControlExecutablePath
    $manifest = Get-Content -Raw -LiteralPath $InstallManifestPath | ConvertFrom-Json
    $state = Get-Content -Raw -LiteralPath $StatePath | ConvertFrom-Json
    Assert-ExactKeys $state @(
        'schema', 'last_sequence', 'last_git_sha', 'last_executable_sha256'
    ) 'Maintenance state'
    try {
        $sequence = [Convert]::ToInt64(
            $state.last_sequence, [Globalization.CultureInfo]::InvariantCulture)
    } catch { throw 'Maintenance state sequence is invalid' }
    $stateHash = Normalize-Sha256 `
        ([string]$state.last_executable_sha256) 'state executable hash'
    $manifestHash = Normalize-Sha256 `
        ([string]$manifest.executable_sha256) 'manifest executable hash'
    $manifestConfigHash = Normalize-Sha256 `
        ([string]$manifest.config_sha256) 'manifest config hash'
    if ($state.schema -cne 'mousse-hogp-maintenance-state-v1' -or
        $manifest.schema -cne 'mousse-hogp-control-install-v2' -or
        $manifest.contract -cne $ExpectedContract -or
        $manifestConfigHash -cne $ExpectedConfigSha256 -or
        $stateHash -cne $executableHash -or
        $manifestHash -cne $executableHash) {
        throw 'Protected control installation triplet is inconsistent'
    }
    $manifestSequence = $manifest.PSObject.Properties['maintenance_sequence']
    $manifestGitSha = $manifest.PSObject.Properties['git_sha']
    if ($sequence -eq 0) {
        if ($null -ne $state.last_git_sha -or
            ($null -ne $manifestSequence -and [long]$manifestSequence.Value -ne 0) -or
            ($null -ne $manifestGitSha -and $null -ne $manifestGitSha.Value)) {
            throw 'Initial maintenance triplet metadata is inconsistent'
        }
    } elseif ($null -eq $manifestSequence -or $null -eq $manifestGitSha -or
        [long]$manifestSequence.Value -ne $sequence -or
        [string]$manifestGitSha.Value -cne [string]$state.last_git_sha) {
        throw 'Maintenance triplet sequence metadata is inconsistent'
    }
}

function Invoke-MaintenanceTransaction(
        $Config,
        [string]$ControlExecutablePath,
        [string]$InstallManifestPath,
        [string]$StatePath,
        [string]$TemporaryExecutablePath,
        [string]$BackupExecutablePath,
        [string]$TemporaryManifestPath,
        [string]$BackupManifestPath,
        $NextState,
        [string]$RequestExecutableSha256,
        [string]$RequestConfigSha256,
        $Result) {
    $executableReplaced = $false
    $manifestReplaced = $false
    $stage = 'control_stop'
    try {
        Invoke-ScheduledTask End ([string]$Config.control_task_name)
        Wait-ControlProcess $ControlExecutablePath 0
        Wait-ScheduledTaskState ([string]$Config.control_task_name) 'Ready'
        Invoke-MaintenancePhaseCheckpoint $stage
        Remove-Item -LiteralPath $BackupExecutablePath, $BackupManifestPath `
            -Force -ErrorAction SilentlyContinue

        $stage = 'executable_replace'
        [IO.File]::Replace(
            $TemporaryExecutablePath, $ControlExecutablePath, $BackupExecutablePath)
        $executableReplaced = $true
        Invoke-MaintenancePhaseCheckpoint $stage

        $stage = 'manifest_replace'
        [IO.File]::Replace(
            $TemporaryManifestPath, $InstallManifestPath, $BackupManifestPath)
        $manifestReplaced = $true
        if ((Get-Sha256File $ControlExecutablePath) -cne $RequestExecutableSha256) {
            throw 'Installed executable hash mismatch after replacement'
        }
        Invoke-MaintenancePhaseCheckpoint $stage

        $stage = 'control_restart'
        Invoke-ScheduledTask Run ([string]$Config.control_task_name)
        Wait-ControlProcess $ControlExecutablePath 1
        Invoke-MaintenancePhaseCheckpoint $stage

        $stage = 'state_persist'
        Invoke-MaintenancePhaseCheckpoint $stage
        Write-JsonAtomic $StatePath $NextState
    } catch {
        $updateError = $_
        $Result.failure_stage = $stage
        $Result.error_type = $updateError.Exception.GetType().Name
        $rollbackErrors = [Collections.Generic.List[string]]::new()
        try {
            $controlState = (Get-ScheduledTask -TaskName $Config.control_task_name `
                -ErrorAction Stop).State.ToString()
            if ($controlState -ne 'Ready' -or
                (Get-ControlProcessCount $ControlExecutablePath) -ne 0) {
                Invoke-ScheduledTask End ([string]$Config.control_task_name)
            }
            Wait-ControlProcess $ControlExecutablePath 0
            Wait-ScheduledTaskState ([string]$Config.control_task_name) 'Ready'
        } catch { $rollbackErrors.Add('control_stop:' + $_.Exception.GetType().Name) }

        if ($manifestReplaced) {
            if (Test-Path -LiteralPath $BackupManifestPath -PathType Leaf) {
                try {
                    Invoke-MaintenancePhaseCheckpoint 'manifest_restore'
                    Replace-FileAtomicNoBackup $BackupManifestPath $InstallManifestPath
                }
                catch { $rollbackErrors.Add('manifest_restore:' + $_.Exception.GetType().Name) }
            } else { $rollbackErrors.Add('manifest_restore:MissingBackup') }
        }
        if ($executableReplaced) {
            if (Test-Path -LiteralPath $BackupExecutablePath -PathType Leaf) {
                try {
                    Invoke-MaintenancePhaseCheckpoint 'executable_restore'
                    Replace-FileAtomicNoBackup $BackupExecutablePath $ControlExecutablePath
                }
                catch { $rollbackErrors.Add('executable_restore:' + $_.Exception.GetType().Name) }
            } else { $rollbackErrors.Add('executable_restore:MissingBackup') }
        }

        try {
            Assert-MaintenanceTriplet `
                $ControlExecutablePath $InstallManifestPath $StatePath `
                ([string]$Config.contract) $RequestConfigSha256
        } catch { $rollbackErrors.Add('triplet_verify:' + $_.Exception.GetType().Name) }

        # Fail closed: an incomplete or unverified compensation must leave the
        # control task stopped. It is never safe to run a mixed installation.
        if ($rollbackErrors.Count -eq 0) {
            try {
                Invoke-ScheduledTask Run ([string]$Config.control_task_name)
                Invoke-MaintenancePhaseCheckpoint 'rollback_restart'
                Wait-ControlProcess $ControlExecutablePath 1
            } catch {
                $rollbackErrors.Add('control_restart:' + $_.Exception.GetType().Name)
                try {
                    Invoke-ScheduledTask End ([string]$Config.control_task_name)
                    Wait-ControlProcess $ControlExecutablePath 0
                    Wait-ScheduledTaskState ([string]$Config.control_task_name) 'Ready'
                } catch {
                    $rollbackErrors.Add(
                        'fail_closed_stop:' + $_.Exception.GetType().Name)
                }
            }
        }
        $Result.rollback_errors = @($rollbackErrors)
        $Result.rollback_performed = ($rollbackErrors.Count -eq 0)
        throw $updateError
    }
}

function Assert-ControlTask($Config) {
    $task = Get-ScheduledTask -TaskName $Config.control_task_name -ErrorAction Stop
    if ($task.Principal.RunLevel.ToString() -ne 'Limited' -or
        $task.Principal.LogonType.ToString() -ne 'Interactive' -or
        @($task.Actions).Count -ne 1) {
        throw 'Control task privilege boundary is invalid'
    }
    $action = $task.Actions[0]
    $expectedArguments = '--config "{0}"' -f $Config.control_config_path
    if (-not [IO.Path]::GetFullPath([string]$action.Execute).Equals(
            [IO.Path]::GetFullPath([string]$Config.control_executable_path),
            [StringComparison]::OrdinalIgnoreCase) -or
        [string]$action.Arguments -cne $expectedArguments) {
        throw 'Control task action is invalid'
    }
}

function Get-CanonicalRequestBytes($Request) {
    $lines = @(
        [string]$Request.schema,
        [string]$Request.contract,
        [string]$Request.target_id,
        [string]$Request.expected_computer_name,
        ([string]$Request.sequence),
        [string]$Request.git_sha,
        ([string]$Request.expires_at_unix_ms),
        [string]$Request.executable_sha256,
        [string]$Request.current_config_sha256
    )
    return [Text.Encoding]::ASCII.GetBytes(($lines -join "`n") + "`n")
}

function Test-RequestSignature($Request, [string]$PublicKeyXml) {
    try { $signature = [Convert]::FromBase64String([string]$Request.signature) }
    catch { throw 'Maintenance request signature is not base64' }
    $rsa = [Security.Cryptography.RSACryptoServiceProvider]::new()
    try {
        $rsa.FromXmlString($PublicKeyXml)
        $oid = [Security.Cryptography.CryptoConfig]::MapNameToOID('SHA256')
        return $rsa.VerifyData((Get-CanonicalRequestBytes $Request), $oid, $signature)
    } finally {
        if ($signature) { [Array]::Clear($signature, 0, $signature.Length) }
        $rsa.Dispose()
    }
}

$result = [ordered]@{
    schema = 'mousse-hogp-maintenance-result-v1'
    status = 'failed'
    sequence = $null
    git_sha = $null
    executable_sha256 = $null
    rollback_performed = $false
    detail = 'initialization_failed'
    failure_stage = $null
    error_type = $null
    rollback_errors = @()
}
$auditRecord = $null
$mutex = $null

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Maintenance task is not elevated'
    }
    $configPath = Assert-RegularPath $ConfigPath -RequireLeaf
    $config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
    Assert-ExactKeys $config @(
        'schema', 'contract', 'target_id', 'expected_computer_name',
        'authorized_sid', 'public_key_xml', 'inbox_directory',
        'state_path', 'audit_path', 'control_task_name', 'control_executable_path',
        'control_config_path', 'install_manifest_path'
    ) 'Maintenance config'
    if ($config.schema -cne $ExpectedSchema -or
        $config.contract -cne 'MC-HOGP-NATIVE-OWNER-001' -or
        [string]$config.target_id -notmatch '^[a-z0-9][a-z0-9-]{2,63}$' -or
        -not [Environment]::MachineName.Equals(
            [string]$config.expected_computer_name,
            [StringComparison]::OrdinalIgnoreCase) -or
        $config.authorized_sid -cne $identity.User.Value) {
        throw 'Maintenance config identity is invalid'
    }
    $inbox = Assert-RegularPath ([string]$config.inbox_directory)
    $statePath = Assert-RegularPath ([string]$config.state_path) -RequireLeaf
    $auditPath = Assert-RegularPath ([string]$config.audit_path) -RequireLeaf
    $controlExe = Assert-RegularPath ([string]$config.control_executable_path) -RequireLeaf
    $controlConfig = Assert-RegularPath ([string]$config.control_config_path) -RequireLeaf
    $installManifest = Assert-RegularPath ([string]$config.install_manifest_path) -RequireLeaf
    Assert-ControlTask $config

    $mutex = [Threading.Mutex]::new($false,
        'Global\MousseControler.HogpMaintenance.MC-HOGP-NATIVE-OWNER-001')
    if (-not $mutex.WaitOne(0)) { throw 'Another maintenance update is active' }

    $requestPath = Join-Path $inbox 'request.json'
    $candidatePath = Join-Path $inbox 'HogpControlAgent.exe.candidate'
    Assert-RegularPath $requestPath -RequireLeaf | Out-Null
    Assert-RegularPath $candidatePath -RequireLeaf | Out-Null
    $requestBytes = [IO.File]::ReadAllBytes($requestPath)
    $candidateBytes = [IO.File]::ReadAllBytes($candidatePath)
    if ($requestBytes.Length -gt 16384 -or $candidateBytes.Length -lt 4096 -or
        $candidateBytes.Length -gt 10485760) {
        throw 'Maintenance request or candidate size is invalid'
    }
    $request = [Text.Encoding]::UTF8.GetString($requestBytes) | ConvertFrom-Json
    Assert-ExactKeys $request @(
        'schema', 'contract', 'target_id', 'expected_computer_name',
        'sequence', 'git_sha', 'expires_at_unix_ms',
        'executable_sha256', 'current_config_sha256', 'signature'
    ) 'Maintenance request'
    $requestExeHash = Normalize-Sha256 ([string]$request.executable_sha256) 'candidate hash'
    $requestConfigHash = Normalize-Sha256 ([string]$request.current_config_sha256) 'config hash'
    try {
        $requestSequence = [Convert]::ToInt64($request.sequence, [Globalization.CultureInfo]::InvariantCulture)
        $requestExpiry = [Convert]::ToInt64($request.expires_at_unix_ms, [Globalization.CultureInfo]::InvariantCulture)
    } catch { throw 'Maintenance request numeric fields are invalid' }
    if ($request.schema -cne $RequestSchema -or
        $request.contract -cne $config.contract -or
        $request.target_id -cne $config.target_id -or
        -not ([string]$request.expected_computer_name).Equals(
            [string]$config.expected_computer_name,
            [StringComparison]::OrdinalIgnoreCase) -or
        [string]$request.git_sha -notmatch '^[0-9a-f]{40}$' -or
        $requestSequence -lt 1) {
        throw 'Maintenance request identity is invalid'
    }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($requestExpiry -le $now -or $requestExpiry -gt ($now + 900000)) {
        throw 'Maintenance request is expired or exceeds the 15-minute horizon'
    }
    if (-not (Test-RequestSignature $request ([string]$config.public_key_xml))) {
        throw 'Maintenance request signature is invalid'
    }
    if ((Get-Sha256Bytes $candidateBytes) -cne $requestExeHash) {
        throw 'Candidate hash does not match the signed request'
    }
    if ((Get-Sha256File $controlConfig) -cne $requestConfigHash) {
        throw 'Installed config does not match the signed request'
    }

    $state = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
    Assert-ExactKeys $state @('schema', 'last_sequence', 'last_git_sha', 'last_executable_sha256') 'Maintenance state'
    try {
        $lastSequence = [Convert]::ToInt64($state.last_sequence, [Globalization.CultureInfo]::InvariantCulture)
    } catch { throw 'Maintenance state sequence is invalid' }
    if ($state.schema -cne 'mousse-hogp-maintenance-state-v1' -or
        $requestSequence -ne ($lastSequence + 1)) {
        throw 'Maintenance request sequence is not the next authorized value'
    }

    Assert-MaintenanceTriplet `
        $controlExe $installManifest $statePath ([string]$config.contract) $requestConfigHash
    $manifest = Get-Content -Raw -LiteralPath $installManifest | ConvertFrom-Json

    $result.sequence = $requestSequence
    $result.git_sha = $request.git_sha
    $result.executable_sha256 = $requestExeHash
    $stage = 'candidate_staging'
    $temporaryExe = "$controlExe.new"
    $backupExe = "$controlExe.previous"
    $temporaryManifest = "$installManifest.new"
    $backupManifest = "$installManifest.previous"
    foreach ($path in @($temporaryExe, $temporaryManifest)) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    [IO.File]::WriteAllBytes($temporaryExe, $candidateBytes)
    if ((Get-Sha256File $temporaryExe) -cne $requestExeHash) {
        throw 'Protected candidate staging hash mismatch'
    }
    $manifest.executable_sha256 = $requestExeHash
    $manifest | Add-Member -NotePropertyName maintenance_sequence `
        -NotePropertyValue $requestSequence -Force
    $manifest | Add-Member -NotePropertyName git_sha `
        -NotePropertyValue ([string]$request.git_sha) -Force
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $temporaryManifest -Encoding utf8

    $nextState = [ordered]@{
        schema = 'mousse-hogp-maintenance-state-v1'
        last_sequence = $requestSequence
        last_git_sha = [string]$request.git_sha
        last_executable_sha256 = $requestExeHash
    }
    Invoke-MaintenanceTransaction `
        $config $controlExe $installManifest $statePath `
        $temporaryExe $backupExe $temporaryManifest $backupManifest `
        $nextState $requestExeHash $requestConfigHash $result

    $result.status = 'succeeded'
    $result.detail = 'signed_update_applied'
} catch {
    if (-not $result.failure_stage) { $result.failure_stage = 'validation' }
    if (-not $result.error_type) { $result.error_type = $_.Exception.GetType().Name }
    $result.detail = switch -Regex ($_.Exception.Message) {
        'signature' { 'signature_rejected'; break }
        'sequence' { 'sequence_rejected'; break }
        'expired|horizon' { 'expiry_rejected'; break }
        'config' { 'config_binding_rejected'; break }
        'hash' { 'integrity_rejected'; break }
        'reparse' { 'path_rejected'; break }
        default { 'maintenance_failed' }
    }
} finally {
    try {
        if ($config -and $inbox) {
            Write-JsonAtomic (Join-Path $inbox 'result.json') $result
        }
    } catch { }
    try {
        if ($auditPath) {
            $auditRecord = [ordered]@{
                observed_at_utc = [DateTimeOffset]::UtcNow.ToString('o')
                status = $result.status
                sequence = $result.sequence
                git_sha = $result.git_sha
                executable_sha256 = $result.executable_sha256
                rollback_performed = $result.rollback_performed
                detail = $result.detail
                failure_stage = $result.failure_stage
                error_type = $result.error_type
                rollback_errors = @($result.rollback_errors)
            }
            Add-Content -LiteralPath $auditPath -Value ($auditRecord | ConvertTo-Json -Compress)
        }
    } catch { }
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch { }
        $mutex.Dispose()
    }
    if ($requestBytes) { [Array]::Clear($requestBytes, 0, $requestBytes.Length) }
    if ($candidateBytes) { [Array]::Clear($candidateBytes, 0, $candidateBytes.Length) }
}

$result | ConvertTo-Json -Depth 6
if ($result.status -ne 'succeeded') { exit 1 }
