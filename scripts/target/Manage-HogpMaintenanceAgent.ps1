[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Install', 'Status', 'Submit', 'Uninstall')]
    [string]$Action,
    [string]$SourceUpdaterPath,
    [string]$ExpectedUpdaterSha256,
    [string]$PublicKeyPath,
    [string]$ExpectedPublicKeySha256,
    [string]$CanonicalTargetId,
    [string]$ExpectedComputerName,
    [string]$RequestPath,
    [string]$CandidateExecutablePath
)

$ErrorActionPreference = 'Stop'
$contract = 'MC-HOGP-NATIVE-OWNER-001'
$taskName = "MousseControler-$contract-Maintenance"
$controlTaskName = "MousseControler-$contract-ControlAgent"
$installDirectory = Join-Path $env:ProgramFiles "MousseControler\Qualification\$contract\Maintenance"
$dataDirectory = Join-Path $env:ProgramData "MousseControler\Qualification\$contract\Maintenance"
$inboxDirectory = Join-Path $env:LOCALAPPDATA "MousseControler\Qualification\$contract\maintenance-inbox"
$updaterPath = Join-Path $installDirectory 'Invoke-HogpMaintenanceUpdate.ps1'
$configPath = Join-Path $dataDirectory 'maintenance-config.json'
$statePath = Join-Path $dataDirectory 'maintenance-state.json'
$auditPath = Join-Path $dataDirectory 'maintenance-audit.jsonl'
$installManifestPath = Join-Path $env:ProgramData "MousseControler\Qualification\$contract\install-manifest.json"
$controlExecutablePath = Join-Path $env:ProgramFiles "MousseControler\Qualification\$contract\HogpControlAgent.exe"
$controlConfigPath = Join-Path $env:ProgramData "MousseControler\Qualification\$contract\hogp-control-agent.json"
$systemPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return [Security.Principal.WindowsPrincipal]::new($identity).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Administrator {
    if (-not (Test-Administrator)) {
        throw 'Maintenance bootstrap requires one elevated installation'
    }
}

function Normalize-Sha256([string]$Value, [string]$Name) {
    $normalized = ($Value -replace '[:\s]', '').ToUpperInvariant()
    if ($normalized -notmatch '^[0-9A-F]{64}$') {
        throw "$Name must contain 64 hexadecimal characters"
    }
    return $normalized
}

function Resolve-Sid([string]$Value) {
    if ($Value -match '^S-1-') {
        return [Security.Principal.SecurityIdentifier]::new($Value).Value
    }
    return [Security.Principal.NTAccount]::new($Value).Translate(
        [Security.Principal.SecurityIdentifier]).Value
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

function Set-ProtectedDirectoryAcl([string]$Path, [string]$ReadPrincipalSid) {
    $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($administrators)
    foreach ($principal in @($system, $administrators)) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $principal, 'FullControl', $inheritance,
            [Security.AccessControl.PropagationFlags]::None, 'Allow'))
    }
    if ($ReadPrincipalSid) {
        $reader = [Security.Principal.SecurityIdentifier]::new($ReadPrincipalSid)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $reader, 'ReadAndExecute', $inheritance,
            [Security.AccessControl.PropagationFlags]::None, 'Allow'))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Set-InboxDirectoryAcl([string]$Path, [string]$UserSid) {
    $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $user = [Security.Principal.SecurityIdentifier]::new($UserSid)
    $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($user)
    foreach ($principal in @($system, $administrators, $user)) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $principal, 'FullControl', $inheritance,
            [Security.AccessControl.PropagationFlags]::None, 'Allow'))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Assert-ProtectedDirectory([string]$Path) {
    Assert-RegularPath $Path | Out-Null
    $acl = Get-Acl -LiteralPath $Path
    if (-not $acl.AreAccessRulesProtected -or (Resolve-Sid ([string]$acl.Owner)) -ne 'S-1-5-32-544') {
        throw "Protected maintenance directory owner or inheritance is invalid: $Path"
    }
    $writeMask = [Security.AccessControl.FileSystemRights]::Write -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    foreach ($rule in @($acl.Access)) {
        if ($rule.AccessControlType -eq 'Allow' -and ($rule.FileSystemRights -band $writeMask)) {
            $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
            if ($sid -notin @('S-1-5-18', 'S-1-5-32-544')) {
                throw "Protected maintenance directory grants mutation to an unexpected principal: $Path"
            }
        }
    }
}

function Get-MaintenanceTaskSddl {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    return $service.GetFolder('\').GetTask($taskName).GetSecurityDescriptor(7)
}

function Get-ExpectedMaintenanceTaskSddl([string]$UserSid) {
    $sid = [Security.Principal.SecurityIdentifier]::new($UserSid).Value
    if ($sid -in @('S-1-5-18', 'S-1-5-32-544')) {
        throw 'Maintenance task requires a distinct user SID'
    }
    return "O:BAG:SYD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;$sid)"
}

function Set-MaintenanceTaskSddl([string]$UserSid) {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $task = $service.GetFolder('\').GetTask($taskName)
    $sddl = Get-ExpectedMaintenanceTaskSddl $UserSid
    # Prevent Task Scheduler from appending another ACE for the task principal.
    $TASK_DONT_ADD_PRINCIPAL_ACE = 0x10
    $task.SetSecurityDescriptor($sddl, $TASK_DONT_ADD_PRINCIPAL_ACE)
}

function Get-CanonicalMaintenanceTaskAccessMask(
        [int]$AccessMask, [string]$AceSid, [string]$UserSid) {
    $genericReadExecute = -1610612736 # 0xA0000000 (GR | GX)
    $fileReadExecute = 1179817 # 0x001200A9 after Task Scheduler task-file mapping
    if ($AceSid -ceq $UserSid -and
        $AccessMask -in @($genericReadExecute, $fileReadExecute)) {
        return $fileReadExecute
    }
    return $AccessMask
}

function Assert-MaintenanceTaskSecurityDescriptor([string]$Sddl, [string]$UserSid) {
    $actual = [Security.AccessControl.RawSecurityDescriptor]::new($Sddl)
    $expected = [Security.AccessControl.RawSecurityDescriptor]::new(
        (Get-ExpectedMaintenanceTaskSddl $UserSid))
    $requiredFlags = [Security.AccessControl.ControlFlags]::DiscretionaryAclProtected -bor
        [Security.AccessControl.ControlFlags]::DiscretionaryAclPresent
    if (-not $expected.Owner.Equals($actual.Owner) -or
        -not $expected.Group.Equals($actual.Group) -or
        ($actual.ControlFlags -band $requiredFlags) -ne $requiredFlags -or
        $null -eq $actual.DiscretionaryAcl -or
        $actual.DiscretionaryAcl.Count -ne $expected.DiscretionaryAcl.Count) {
        throw 'Maintenance task security descriptor has an unexpected owner, group or DACL'
    }

    $expectedAces = @{}
    foreach ($ace in $expected.DiscretionaryAcl) {
        $expectedAces[$ace.SecurityIdentifier.Value] = $ace
    }
    foreach ($ace in $actual.DiscretionaryAcl) {
        if ($ace -isnot [Security.AccessControl.CommonAce] -or $ace.IsCallback) {
            throw 'Maintenance task DACL contains an unexpected ACE class'
        }
        $sid = $ace.SecurityIdentifier.Value
        $expectedAce = $expectedAces[$sid]
        $actualMask = Get-CanonicalMaintenanceTaskAccessMask `
            ([int]$ace.AccessMask) $sid $UserSid
        $expectedMask = if ($null -ne $expectedAce) {
            Get-CanonicalMaintenanceTaskAccessMask `
                ([int]$expectedAce.AccessMask) $sid $UserSid
        } else { $null }
        if ($null -eq $expectedAce -or $ace.AceType -ne $expectedAce.AceType -or
            $ace.AceFlags -ne $expectedAce.AceFlags -or
            $actualMask -ne $expectedMask) {
            throw 'Maintenance task DACL contains an unexpected or duplicate ACE'
        }
        $expectedAces.Remove($sid)
    }
    if ($expectedAces.Count -ne 0) {
        throw 'Maintenance task DACL is missing an expected ACE'
    }
}

function Assert-MaintenanceTask([string]$UserSid) {
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
    $triggers = @($task.Triggers | Where-Object { $null -ne $_ })
    $actions = @($task.Actions | Where-Object { $null -ne $_ })
    if ($task.Principal.RunLevel.ToString() -ne 'Highest' -or
        $task.Principal.LogonType.ToString() -ne 'Interactive' -or
        (Resolve-Sid ([string]$task.Principal.UserId)) -ne $UserSid -or
        $triggers.Count -ne 0 -or $actions.Count -ne 1) {
        throw 'Maintenance task definition or principal is invalid'
    }
    $action = $actions[0]
    $expectedArguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -ConfigPath "{1}"' -f $updaterPath, $configPath
    if (-not [IO.Path]::GetFullPath([string]$action.Execute).Equals(
            [IO.Path]::GetFullPath($systemPowerShell),
            [StringComparison]::OrdinalIgnoreCase) -or
        [string]$action.Arguments -cne $expectedArguments -or
        -not [IO.Path]::GetFullPath([string]$action.WorkingDirectory).Equals(
            [IO.Path]::GetFullPath($installDirectory),
            [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Maintenance task action is not fixed to the protected updater'
    }
    Assert-MaintenanceTaskSecurityDescriptor (Get-MaintenanceTaskSddl) $UserSid
}

function Get-MaintenanceStatus {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    $config = if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
    } else { $null }
    [ordered]@{
        schema = 'mousse-hogp-maintenance-status-v1'
        contract = $contract
        installed = ($null -ne $task -and $null -ne $config)
        task_name = $taskName
        task_state = if ($task) { $task.State.ToString() } else { $null }
        task_run_level = if ($task) { $task.Principal.RunLevel.ToString() } else { $null }
        target_id = if ($config) { $config.target_id } else { $null }
        expected_computer_name = if ($config) { $config.expected_computer_name } else { $null }
        current_sid_matches = if ($config) { $config.authorized_sid -eq $identity.User.Value } else { $false }
        updater_sha256 = if (Test-Path -LiteralPath $updaterPath -PathType Leaf) {
            (Get-FileHash -Algorithm SHA256 -LiteralPath $updaterPath).Hash
        } else { $null }
        state = if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
        } else { $null }
        inbox = [IO.Path]::GetFullPath($inboxDirectory)
    }
}

switch ($Action) {
    'Install' {
        Assert-Administrator
        if (-not $SourceUpdaterPath -or -not $ExpectedUpdaterSha256 -or
            -not $PublicKeyPath -or -not $ExpectedPublicKeySha256 -or
            -not $CanonicalTargetId -or -not $ExpectedComputerName) {
            throw 'Install requires updater/public-key paths, hashes and target identity'
        }
        if ($CanonicalTargetId -cnotmatch '^[a-z0-9][a-z0-9-]{2,63}$' -or
            -not [Environment]::MachineName.Equals(
                $ExpectedComputerName, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Maintenance target identity does not match this machine'
        }
        $sourceUpdater = Assert-RegularPath $SourceUpdaterPath -RequireLeaf
        $sourcePublicKey = Assert-RegularPath $PublicKeyPath -RequireLeaf
        $updaterHash = Normalize-Sha256 $ExpectedUpdaterSha256 'ExpectedUpdaterSha256'
        $publicKeyHash = Normalize-Sha256 $ExpectedPublicKeySha256 'ExpectedPublicKeySha256'
        if ((Get-FileHash -Algorithm SHA256 -LiteralPath $sourceUpdater).Hash -cne $updaterHash -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $sourcePublicKey).Hash -cne $publicKeyHash) {
            throw 'Maintenance bootstrap source hash mismatch'
        }
        $key = Get-Content -Raw -LiteralPath $sourcePublicKey | ConvertFrom-Json
        if ($key.schema -cne 'mousse-hogp-maintenance-public-key-v1' -or
            [string]$key.key_id -notmatch '^[0-9A-F]{64}$' -or
            [string]$key.public_key_xml -notmatch '^<RSAKeyValue>') {
            throw 'Maintenance public key is invalid'
        }
        if (-not (Test-Path -LiteralPath $controlExecutablePath -PathType Leaf) -or
            -not (Test-Path -LiteralPath $controlConfigPath -PathType Leaf) -or
            -not (Test-Path -LiteralPath $installManifestPath -PathType Leaf)) {
            throw 'Control agent must be installed before maintenance bootstrap'
        }
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
            throw 'Maintenance task already exists; uninstall explicitly before bootstrap replacement'
        }
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        foreach ($directory in @($installDirectory, $dataDirectory, $inboxDirectory)) {
            New-Item -ItemType Directory -Force -Path $directory | Out-Null
        }
        Set-ProtectedDirectoryAcl $installDirectory $identity.User.Value
        Set-ProtectedDirectoryAcl $dataDirectory $identity.User.Value
        Set-InboxDirectoryAcl $inboxDirectory $identity.User.Value
        Assert-ProtectedDirectory $installDirectory
        Assert-ProtectedDirectory $dataDirectory
        Copy-Item -LiteralPath $sourceUpdater -Destination $updaterPath -Force
        if ((Get-FileHash -Algorithm SHA256 -LiteralPath $updaterPath).Hash -cne $updaterHash) {
            throw 'Installed updater hash mismatch'
        }
        [ordered]@{
            schema = 'mousse-hogp-maintenance-config-v1'
            contract = $contract
            target_id = $CanonicalTargetId
            expected_computer_name = $ExpectedComputerName.ToUpperInvariant()
            authorized_sid = $identity.User.Value
            public_key_xml = [string]$key.public_key_xml
            inbox_directory = [IO.Path]::GetFullPath($inboxDirectory)
            state_path = [IO.Path]::GetFullPath($statePath)
            audit_path = [IO.Path]::GetFullPath($auditPath)
            control_task_name = $controlTaskName
            control_executable_path = [IO.Path]::GetFullPath($controlExecutablePath)
            control_config_path = [IO.Path]::GetFullPath($controlConfigPath)
            install_manifest_path = [IO.Path]::GetFullPath($installManifestPath)
        } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding utf8
        [ordered]@{
            schema = 'mousse-hogp-maintenance-state-v1'
            last_sequence = [long]0
            last_git_sha = $null
            last_executable_sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $controlExecutablePath).Hash
        } | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8
        New-Item -ItemType File -Path $auditPath -Force | Out-Null
        $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -ConfigPath "{1}"' -f $updaterPath, $configPath
        $taskAction = New-ScheduledTaskAction -Execute $systemPowerShell `
            -Argument $arguments -WorkingDirectory $installDirectory
        $principal = New-ScheduledTaskPrincipal -UserId $identity.Name `
            -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5) `
            -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $taskName -Action $taskAction `
            -Principal $principal -Settings $settings | Out-Null
        Set-MaintenanceTaskSddl $identity.User.Value
        Assert-MaintenanceTask $identity.User.Value
        Get-MaintenanceStatus | ConvertTo-Json -Depth 6
    }
    'Status' {
        Get-MaintenanceStatus | ConvertTo-Json -Depth 6
    }
    'Submit' {
        if (-not $RequestPath -or -not $CandidateExecutablePath) {
            throw 'Submit requires a signed request and candidate executable'
        }
        $requestSource = Assert-RegularPath $RequestPath -RequireLeaf
        $candidateSource = Assert-RegularPath $CandidateExecutablePath -RequireLeaf
        $config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        if ($config.authorized_sid -cne $identity.User.Value) {
            throw 'Current user is not the maintenance principal'
        }
        Assert-MaintenanceTask $identity.User.Value
        $request = Get-Content -Raw -LiteralPath $requestSource | ConvertFrom-Json
        $expectedCandidate = Normalize-Sha256 ([string]$request.executable_sha256) 'request executable hash'
        if ((Get-FileHash -Algorithm SHA256 -LiteralPath $candidateSource).Hash -cne $expectedCandidate) {
            throw 'Candidate does not match signed request metadata'
        }
        $requestTarget = Join-Path $inboxDirectory 'request.json'
        $candidateTarget = Join-Path $inboxDirectory 'HogpControlAgent.exe.candidate'
        $resultTarget = Join-Path $inboxDirectory 'result.json'
        foreach ($path in @($requestTarget, $candidateTarget, $resultTarget)) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
        Copy-Item -LiteralPath $requestSource -Destination $requestTarget
        Copy-Item -LiteralPath $candidateSource -Destination $candidateTarget
        Start-ScheduledTask -TaskName $taskName
        $deadline = [DateTime]::UtcNow.AddMinutes(5)
        do {
            if (Test-Path -LiteralPath $resultTarget -PathType Leaf) {
                $result = Get-Content -Raw -LiteralPath $resultTarget | ConvertFrom-Json
                $result | ConvertTo-Json -Depth 6
                if ($result.status -ne 'succeeded') { exit 1 }
                break
            }
            Start-Sleep -Milliseconds 250
        } while ([DateTime]::UtcNow -lt $deadline)
        if (-not (Test-Path -LiteralPath $resultTarget -PathType Leaf)) {
            throw 'Maintenance task did not publish a result before timeout'
        }
    }
    'Uninstall' {
        Assert-Administrator
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($task) {
            Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        }
        foreach ($path in @($updaterPath, $configPath, $statePath, $auditPath)) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
        foreach ($directory in @($installDirectory, $dataDirectory)) {
            if ((Test-Path -LiteralPath $directory -PathType Container) -and
                @(Get-ChildItem -LiteralPath $directory -Force).Count -eq 0) {
                Remove-Item -LiteralPath $directory -Force
            }
        }
        Get-MaintenanceStatus | ConvertTo-Json -Depth 6
    }
}
