[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Plan', 'Install', 'Recover')]
    [string]$Action,
    [string]$ArtifactPath,
    [string]$ConfigArtifactPath,
    [string]$InstallDirectory =
        "$env:LOCALAPPDATA\MousseControler\LanInputQualification",
    [string]$ManagerPath =
        (Join-Path $PSScriptRoot 'Manage-LanInputQualificationAgent.ps1'),
    [string]$TaskName = 'MousseControler-LanInput-Qualification',
    [Parameter(DontShow)][ValidateRange(1, 30)]
    [int]$ReadinessTimeoutSeconds = 15
)

$ErrorActionPreference = 'Stop'

$installRoot = [IO.Path]::GetFullPath($InstallDirectory)
$approvedInstallRoot = [IO.Path]::GetFullPath(
    "$env:LOCALAPPDATA\MousseControler\LanInputQualification"
).TrimEnd([IO.Path]::DirectorySeparatorChar)
if (-not [string]::Equals(
        $installRoot.TrimEnd([IO.Path]::DirectorySeparatorChar),
        $approvedInstallRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'InstallDirectory must be the canonical LAN input qualification path'
}
$parent = [IO.Path]::GetDirectoryName($installRoot)
$stage = $installRoot + '.provisioning'
$statePath = $installRoot + '.provision.json'
$executable = Join-Path $installRoot 'PositionAgent.exe'
$configFile = Join-Path $installRoot 'agent.json'
$journal = Join-Path $installRoot 'remote-input-state.json'
$stopRequest = Join-Path $installRoot 'remote-input-stop.request'
$ownershipMarkerName = '.mousse-lan-input-owned.json'
$lockPath = Join-Path ([IO.Path]::GetTempPath()) ($TaskName + '.manager.lock')
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$identitySid = $identity.User.Value
$systemSid = 'S-1-5-18'

function Enter-ProvisionLock([string]$path, [int]$timeoutSeconds = 120) {
    $deadline = [DateTime]::UtcNow.AddSeconds($timeoutSeconds)
    do {
        try {
            return [IO.FileStream]::new(
                $path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
                [IO.FileShare]::None, 1, [IO.FileOptions]::WriteThrough
            )
        }
        catch [IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) {
                throw 'Another LAN input provisioning operation is still in progress'
            }
            Start-Sleep -Milliseconds 100
        }
    } while ($true)
}

function Write-DurableText([string]$path, [string]$value) {
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($value)
    try {
        $stream = [IO.FileStream]::new(
            $path, [IO.FileMode]::Create, [IO.FileAccess]::Write,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough
        )
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        }
        finally { $stream.Dispose() }
    }
    finally { [Array]::Clear($bytes, 0, $bytes.Length) }
}

function Write-ProvisionState(
        [string]$transactionId, [string]$phase,
        [string]$artifactHash, [string]$sourceConfigHash,
        [string]$installedConfigHash, [string]$errorMessage) {
    $temporary = $statePath + '.new'
    $value = [ordered]@{
        schema = 'mousse-lan-input-provision-v1'
        transaction_id = $transactionId
        phase = $phase
        artifact_sha256 = $artifactHash
        source_config_sha256 = $sourceConfigHash
        installed_config_sha256 = $installedConfigHash
        error = $errorMessage
    } | ConvertTo-Json -Compress
    try {
        Write-DurableText $temporary $value
        if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            $backup = $statePath + '.replace-backup'
            if (Test-Path -LiteralPath $backup -PathType Leaf) {
                [IO.File]::Delete($backup)
            }
            [IO.File]::Replace($temporary, $statePath, $backup, $true)
            [IO.File]::Delete($backup)
        }
        else { [IO.File]::Move($temporary, $statePath) }
    }
    finally {
        if (Test-Path -LiteralPath $temporary -PathType Leaf) {
            [IO.File]::Delete($temporary)
        }
    }
}

function Read-ProvisionState {
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
        throw 'LAN input provisioning state is missing'
    }
    $state = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
    $names = @($state.PSObject.Properties.Name)
    foreach ($required in @(
            'schema', 'transaction_id', 'phase', 'artifact_sha256',
            'source_config_sha256',
            'installed_config_sha256', 'error')) {
        if ($names -notcontains $required) {
            throw 'LAN input provisioning state is incomplete'
        }
    }
    $parsedTransactionId = [guid]::Empty
    if ($state.schema -ne 'mousse-lan-input-provision-v1' -or
            -not [guid]::TryParse(
                [string]$state.transaction_id, [ref]$parsedTransactionId) -or
            $state.phase -notin @(
                'PREPARING', 'STAGED', 'INSTALLED', 'RECOVERY_REQUIRED') -or
            [string]$state.artifact_sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
            [string]$state.source_config_sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
            ([string]$state.installed_config_sha256 -and
                [string]$state.installed_config_sha256 -notmatch
                    '^[A-Fa-f0-9]{64}$')) {
        throw 'LAN input provisioning state is invalid'
    }
    return $state
}

function Resolve-RequiredArtifact([string]$path, [string]$fileName) {
    if ([string]::IsNullOrWhiteSpace($path)) {
        throw "-$fileName source path is required"
    }
    $resolved = [IO.Path]::GetFullPath($path)
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw "$fileName source file not found"
    }
    return $resolved
}

function Read-SourceConfigSnapshot([string]$path) {
    $stream = [IO.FileStream]::new(
        $path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        [IO.FileShare]::Read
    )
    $bytes = $null
    try {
        if ($stream.Length -le 0 -or $stream.Length -gt 1024 * 1024) {
            throw 'Source config size is outside the provisioning bound'
        }
        $bytes = [byte[]]::new([int]$stream.Length)
        $offset = 0
        while ($offset -lt $bytes.Length) {
            $read = $stream.Read($bytes, $offset, $bytes.Length - $offset)
            if ($read -le 0) { throw 'Source config read was truncated' }
            $offset += $read
        }
    }
    finally { $stream.Dispose() }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = -join ($sha.ComputeHash($bytes) | ForEach-Object {
            $_.ToString('X2')
        })
        $encoding = [Text.UTF8Encoding]::new($false, $true)
        $text = $encoding.GetString($bytes).TrimStart([char]0xFEFF)
        $config = $text | ConvertFrom-Json
    }
    finally {
        $sha.Dispose()
        if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
    }
    if ($config.EnableRemoteInput -ne $true -or
            [string]::IsNullOrWhiteSpace([string]$config.SecretDpapi) -or
            [string]$config.CertificateSha256 -notmatch '^[A-Fa-f0-9]{64}$') {
        throw 'Source config is not an enabled pinned LAN input configuration'
    }
    $endpoint = $null
    if (-not [Uri]::TryCreate(
            [string]$config.Endpoint, [UriKind]::Absolute, [ref]$endpoint) -or
            $endpoint.Scheme -ne 'https' -or
            $endpoint.AbsolutePath -ne '/v1/position') {
        throw 'Source config endpoint must be HTTPS /v1/position'
    }
    return [pscustomobject]@{ Config = $config; Sha256 = $hash }
}

function Resolve-AclOwnerSid($acl) {
    return $acl.GetOwner(
        [Security.Principal.SecurityIdentifier]
    ).Value
}

function New-RestrictedDirectoryAcl {
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($identity.User)
    $acl.SetAccessRuleProtection($true, $false)
    $inheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit `
        -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    foreach ($sidValue in @($identitySid, $systemSid)) {
        $sid = [Security.Principal.SecurityIdentifier]::new($sidValue)
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $sid, [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance, [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow
        )
        $null = $acl.AddAccessRule($rule)
    }
    return ,$acl
}

function New-RestrictedFileAcl {
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetOwner($identity.User)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sidValue in @($identitySid, $systemSid)) {
        $sid = [Security.Principal.SecurityIdentifier]::new($sidValue)
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $sid, [Security.AccessControl.FileSystemRights]::FullControl,
            [Security.AccessControl.AccessControlType]::Allow
        )
        $null = $acl.AddAccessRule($rule)
    }
    return ,$acl
}

function Set-RestrictedAcl([string]$path, [bool]$directory) {
    $acl = if ($directory) {
        New-RestrictedDirectoryAcl
    }
    else { New-RestrictedFileAcl }
    Set-Acl -LiteralPath $path -AclObject $acl
}

function Assert-RestrictedAcl(
        [string]$path, [bool]$directory,
        [bool]$allowSecureInheritance = $false) {
    $acl = Get-Acl -LiteralPath $path
    if ((Resolve-AclOwnerSid $acl) -ne $identitySid) {
        throw 'Provisioned ACL owner is invalid'
    }
    if ($directory -and -not $acl.AreAccessRulesProtected) {
        throw 'Provisioned directory ACL inheritance is not protected'
    }
    if (-not $directory -and -not $acl.AreAccessRulesProtected -and
            -not $allowSecureInheritance) {
        throw 'Provisioned file ACL inheritance is not protected'
    }
    $seen = @{}
    $rules = $acl.GetAccessRules(
        $true, $true, [Security.Principal.SecurityIdentifier]
    )
    foreach ($rule in @($rules)) {
        $sid = $rule.IdentityReference.Value
        if ($rule.AccessControlType.ToString() -ne 'Allow' -or
                $sid -notin @($identitySid, $systemSid) -or
                ($rule.FileSystemRights -band
                    [Security.AccessControl.FileSystemRights]::FullControl) -ne
                    [Security.AccessControl.FileSystemRights]::FullControl -or
                ($acl.AreAccessRulesProtected -and $rule.IsInherited) -or
                (-not $acl.AreAccessRulesProtected -and
                    -not $rule.IsInherited)) {
            throw 'Provisioned ACL is broader or weaker than the required ACL'
        }
        $seen[$sid] = $true
    }
    if ($seen.Count -ne 2 -or -not $seen[$identitySid] -or
            -not $seen[$systemSid]) {
        throw 'Provisioned ACL does not contain exactly current user and SYSTEM'
    }
    if ($directory -and
            -not ($acl -is [Security.AccessControl.DirectorySecurity])) {
        throw 'Provisioned directory ACL has an unexpected type'
    }
    if (-not $directory -and -not $acl.AreAccessRulesProtected) {
        Assert-RestrictedAcl ([IO.Path]::GetDirectoryName($path)) $true
    }
}

function Assert-ConfigRewriteOnly($source, $installed) {
    $sourceNames = @($source.PSObject.Properties.Name | Sort-Object)
    $installedNames = @($installed.PSObject.Properties.Name | Sort-Object)
    if (($sourceNames -join "`n") -ne ($installedNames -join "`n")) {
        throw 'Provisioned config property set changed unexpectedly'
    }
    foreach ($property in $source.PSObject.Properties) {
        if ($property.Name -in @(
                'RemoteInputStatePath', 'RemoteInputStopRequestPath')) {
            continue
        }
        $before = $property.Value | ConvertTo-Json -Compress -Depth 10
        $after = $installed.($property.Name) |
            ConvertTo-Json -Compress -Depth 10
        if ($before -ne $after) {
            throw "Provisioned config changed unexpected property $($property.Name)"
        }
    }
}

function Test-SafeJournal([string]$path) {
    try {
        $value = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
        return (
            $value.schema -eq 'mousse-remote-input-state-v1' -and
            $value.phase -eq 'IDLE' -and
            [int]$value.buttons_mask -eq 0 -and
            [int]$value.risk_buttons_mask -eq 0
        )
    }
    catch { return $false }
}

function Assert-NoRuntime {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        throw 'Qualification task already exists'
    }
    $processes = @(Get-CimInstance Win32_Process `
        -Filter "Name = 'PositionAgent.exe'" -ErrorAction SilentlyContinue)
    if ($processes.Count -gt 0) {
        throw 'PositionAgent must be stopped before first provisioning'
    }
}

function Assert-TransactionFile(
        [string]$path, [string]$expectedName, [string]$expectedHash) {
    $candidate = Join-Path $path $expectedName
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf) -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $candidate).Hash -ne
                $expectedHash) {
        throw "Provisioned $expectedName does not match the transaction"
    }
}

function Write-OwnershipMarker([string]$directory, [string]$transactionId) {
    $path = Join-Path $directory $ownershipMarkerName
    $value = [ordered]@{
        schema = 'mousse-lan-input-owned-v1'
        transaction_id = $transactionId
        install_root = $installRoot
    } | ConvertTo-Json -Compress
    Write-DurableText $path $value
    Set-RestrictedAcl $path $false
    Assert-RestrictedAcl $path $false
}

function Assert-OwnershipMarker([string]$directory, $state) {
    $path = Join-Path $directory $ownershipMarkerName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw 'Provisioning ownership marker is missing'
    }
    $marker = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    if ($marker.schema -ne 'mousse-lan-input-owned-v1' -or
            [string]$marker.transaction_id -ne [string]$state.transaction_id -or
            -not [string]::Equals(
                [IO.Path]::GetFullPath([string]$marker.install_root),
                $installRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Provisioning ownership marker does not match the transaction'
    }
}

function Remove-ProvisionDirectory([string]$path, $state) {
    $resolved = [IO.Path]::GetFullPath($path)
    if ($resolved -notin @($installRoot, $stage)) {
        throw 'Refusing to remove an unexpected provisioning directory'
    }
    if (Test-Path -LiteralPath $resolved -PathType Container) {
        $entries = @([IO.Directory]::GetFileSystemEntries($resolved))
        if ($entries.Count -eq 0 -and $resolved -eq $stage) {
            [IO.Directory]::Delete($resolved, $false)
            return
        }
        Assert-OwnershipMarker $resolved $state
        [IO.Directory]::Delete($resolved, $true)
    }
}

function Invoke-ProvisionRollback($state) {
    if (Test-Path -LiteralPath $installRoot -PathType Container) {
        if (Test-Path -LiteralPath $configFile -PathType Leaf) {
            & $ManagerPath -Action Stop -ExecutablePath $executable `
                -ConfigPath $configFile -TaskName $TaskName | Out-Null
        }
    }
    $rollbackLock = Enter-ProvisionLock $lockPath
    try {
        $currentState = Read-ProvisionState
        if ([string]$currentState.transaction_id -ne
                [string]$state.transaction_id) {
            throw 'Provisioning transaction changed before rollback'
        }
        Assert-NoRuntime
        if (Test-Path -LiteralPath $installRoot -PathType Container) {
            Assert-TransactionFile $installRoot 'PositionAgent.exe' `
                ([string]$state.artifact_sha256).ToUpperInvariant()
            if ([string]$state.installed_config_sha256) {
                Assert-TransactionFile $installRoot 'agent.json' `
                    ([string]$state.installed_config_sha256).ToUpperInvariant()
            }
            Remove-ProvisionDirectory $installRoot $state
        }
        if (Test-Path -LiteralPath $stage -PathType Container) {
            if ($state.phase -in @('STAGED', 'INSTALLED', 'RECOVERY_REQUIRED')) {
                Assert-TransactionFile $stage 'PositionAgent.exe' `
                    ([string]$state.artifact_sha256).ToUpperInvariant()
                if ([string]$state.installed_config_sha256) {
                    Assert-TransactionFile $stage 'agent.json' `
                        ([string]$state.installed_config_sha256).ToUpperInvariant()
                }
            }
            Remove-ProvisionDirectory $stage $state
        }
        [IO.File]::Delete($statePath)
    }
    finally { $rollbackLock.Dispose() }
}

$provisionLock = Enter-ProvisionLock $lockPath
try {
    if ($Action -eq 'Plan') {
        $artifact = Resolve-RequiredArtifact $ArtifactPath 'ArtifactPath'
        $configArtifact = Resolve-RequiredArtifact `
            $ConfigArtifactPath 'ConfigArtifactPath'
        if ([IO.Path]::GetFileName($artifact) -ne 'PositionAgent.exe') {
            throw 'ArtifactPath must identify PositionAgent.exe'
        }
        $configSnapshot = Read-SourceConfigSnapshot $configArtifact
        [ordered]@{
            action = 'Plan'
            install_directory = $installRoot
            artifact_sha256 = (Get-FileHash -Algorithm SHA256 `
                -LiteralPath $artifact).Hash
            source_config_sha256 = $configSnapshot.Sha256
            destination_present = Test-Path -LiteralPath $installRoot
            staging_present = Test-Path -LiteralPath $stage
            recovery_required = Test-Path -LiteralPath $statePath
        } | ConvertTo-Json
        return
    }

    if ($Action -eq 'Recover') {
        $state = Read-ProvisionState
        $provisionLock.Dispose()
        $provisionLock = $null
        Invoke-ProvisionRollback $state
        [ordered]@{ recovered = $true; installed = $false } | ConvertTo-Json
        return
    }

    $artifact = Resolve-RequiredArtifact $ArtifactPath 'ArtifactPath'
    $configArtifact = Resolve-RequiredArtifact `
        $ConfigArtifactPath 'ConfigArtifactPath'
    if ([IO.Path]::GetFileName($artifact) -ne 'PositionAgent.exe') {
        throw 'ArtifactPath must identify PositionAgent.exe'
    }
    if (-not (Test-Path -LiteralPath $ManagerPath -PathType Leaf)) {
        throw 'LAN input lifecycle manager not found'
    }
    Assert-NoRuntime
    if ((Test-Path -LiteralPath $installRoot) -or
            (Test-Path -LiteralPath $stage) -or
            (Test-Path -LiteralPath $statePath)) {
        throw 'Provisioning destination or recovery state already exists'
    }
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        [IO.Directory]::CreateDirectory($parent) | Out-Null
    }
    $artifactHash = (Get-FileHash -Algorithm SHA256 `
        -LiteralPath $artifact).Hash
    $configSnapshot = Read-SourceConfigSnapshot $configArtifact
    $sourceConfigHash = $configSnapshot.Sha256
    $transactionId = [guid]::NewGuid().ToString('D')
    Write-ProvisionState $transactionId 'PREPARING' $artifactHash `
        $sourceConfigHash $null $null
    $provisionStep = 'prepare-staging-directory'
    try {
        $sourceConfig = $configSnapshot.Config
        [IO.Directory]::CreateDirectory($stage) | Out-Null
        Set-RestrictedAcl $stage $true
        Assert-RestrictedAcl $stage $true
        $provisionStep = 'write-ownership-marker'
        Write-OwnershipMarker $stage $transactionId
        $stagedExecutable = Join-Path $stage 'PositionAgent.exe'
        $stagedConfig = Join-Path $stage 'agent.json'
        $stagedJournal = Join-Path $stage 'remote-input-state.json'
        $provisionStep = 'stage-executable'
        [IO.File]::Copy($artifact, $stagedExecutable, $false)
        Set-RestrictedAcl $stagedExecutable $false
        Assert-RestrictedAcl $stagedExecutable $false
        if ((Get-FileHash -Algorithm SHA256 `
                -LiteralPath $stagedExecutable).Hash -ne $artifactHash) {
            throw 'Staged PositionAgent hash mismatch'
        }
        $provisionStep = 'stage-config'
        $sourceConfig.RemoteInputStatePath = $journal
        $sourceConfig.RemoteInputStopRequestPath = $stopRequest
        Write-DurableText $stagedConfig `
            ($sourceConfig | ConvertTo-Json -Depth 10)
        Set-RestrictedAcl $stagedConfig $false
        Assert-RestrictedAcl $stagedConfig $false
        $installedSnapshot = Read-SourceConfigSnapshot $stagedConfig
        Assert-ConfigRewriteOnly $configSnapshot.Config `
            $installedSnapshot.Config
        if ([IO.Path]::GetFullPath(
                [string]$installedSnapshot.Config.RemoteInputStatePath) -ne
                $journal -or
                [IO.Path]::GetFullPath(
                    [string]$installedSnapshot.Config.RemoteInputStopRequestPath) -ne
                    $stopRequest) {
            throw 'Provisioned config paths do not match the stable runtime'
        }
        $installedConfigHash = $installedSnapshot.Sha256
        $provisionStep = 'initialize-journal'
        & $stagedExecutable '--initialize-remote-input-state' $stagedJournal
        if ($LASTEXITCODE -ne 0 -or -not (Test-SafeJournal $stagedJournal)) {
            throw 'Initial remote input journal is not durably safe'
        }
        $provisionStep = 'seal-staged-acls'
        foreach ($file in @(Get-ChildItem -LiteralPath $stage -File)) {
            Assert-RestrictedAcl $file.FullName $false $true
        }
        Assert-RestrictedAcl $stage $true
        $provisionStep = 'seal-staged-hashes'
        Write-ProvisionState $transactionId 'STAGED' $artifactHash `
            $sourceConfigHash $installedConfigHash $null
        if ((Get-FileHash -Algorithm SHA256 `
                -LiteralPath $stagedExecutable).Hash -ne $artifactHash -or
                (Get-FileHash -Algorithm SHA256 `
                    -LiteralPath $stagedConfig).Hash -ne $installedConfigHash) {
            throw 'Staged runtime changed after validation'
        }
        $provisionStep = 'atomic-install-move'
        [IO.Directory]::Move($stage, $installRoot)
        $provisionStep = 'verify-installed-runtime'
        Assert-OwnershipMarker $installRoot (Read-ProvisionState)
        Assert-RestrictedAcl $installRoot $true
        foreach ($file in @(Get-ChildItem -LiteralPath $installRoot -File)) {
            Assert-RestrictedAcl $file.FullName $false $true
        }
        Write-ProvisionState $transactionId 'INSTALLED' $artifactHash `
            $sourceConfigHash $installedConfigHash $null
        if ((Get-FileHash -Algorithm SHA256 `
                -LiteralPath $executable).Hash -ne $artifactHash -or
                (Get-FileHash -Algorithm SHA256 `
                    -LiteralPath $configFile).Hash -ne $installedConfigHash) {
            throw 'Installed runtime changed after the atomic move'
        }
        $provisionStep = 'activate-managed-runtime'
        $provisionLock.Dispose()
        $provisionLock = $null
        $managerResult = & $ManagerPath -Action Start `
            -ExecutablePath $executable -ConfigPath $configFile `
            -TaskName $TaskName `
            -ReadinessTimeoutSeconds $ReadinessTimeoutSeconds `
            -RequireNoManagerStopIntent `
            -ExpectedExecutableSha256 $artifactHash `
            -ExpectedConfigSha256 $installedConfigHash `
            -ProvisionCommitStatePath $statePath `
            -ProvisionTransactionId $transactionId
        [ordered]@{
            installed = $true
            executable_sha256 = $artifactHash
            config_sha256 = $installedConfigHash
            manager = ($managerResult | Out-String).Trim()
        } | ConvertTo-Json -Depth 5
    }
    catch {
        $installError = $_.Exception.Message
        try {
            if ($provisionLock) {
                $provisionLock.Dispose()
                $provisionLock = $null
            }
            $state = Read-ProvisionState
            Invoke-ProvisionRollback $state
        }
        catch {
            $rollbackError = $_.Exception.Message
            $errorStateLock = Enter-ProvisionLock $lockPath
            try {
                $state = Read-ProvisionState
                Write-ProvisionState ([string]$state.transaction_id) `
                    'RECOVERY_REQUIRED' ([string]$state.artifact_sha256) `
                    ([string]$state.source_config_sha256) `
                    ([string]$state.installed_config_sha256) `
                    ($installError + ' | rollback: ' + $rollbackError)
            }
            finally { $errorStateLock.Dispose() }
            throw 'LAN input provisioning failed and requires Recover'
        }
        throw ('LAN input provisioning failed and was rolled back at ' +
            $provisionStep + ': ' + $installError)
    }
}
finally {
    if ($provisionLock) { $provisionLock.Dispose() }
}
