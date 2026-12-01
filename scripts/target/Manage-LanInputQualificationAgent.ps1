[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Initialize', 'Start', 'Status', 'Stop', 'Update', 'RecoverUpdate')]
    [string]$Action,
    [string]$ArtifactPath,
    [string]$ExecutablePath = "$env:LOCALAPPDATA\MousseControler\LanInputQualification\PositionAgent.exe",
    [string]$ConfigPath = "$env:LOCALAPPDATA\MousseControler\LanInputQualification\agent.json",
    [string]$TaskName = 'MousseControler-LanInput-Qualification',
    [Parameter(DontShow)][ValidateRange(1, 30)]
    [int]$ReadinessTimeoutSeconds = 10,
    [Parameter(DontShow)]
    [switch]$RequireNoManagerStopIntent,
    [Parameter(DontShow)]
    [string]$ExpectedExecutableSha256,
    [Parameter(DontShow)]
    [string]$ExpectedConfigSha256,
    [Parameter(DontShow)]
    [string]$ProvisionCommitStatePath,
    [Parameter(DontShow)]
    [string]$ProvisionTransactionId
)

$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class LanInputInteractiveSession {
    [DllImport("wtsapi32.dll", SetLastError = true)]
    private static extern bool WTSQuerySessionInformation(
        IntPtr server, int sessionId, int informationClass,
        out IntPtr buffer, out int bytesReturned);

    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(IntPtr memory);

    public static bool IsActive(int sessionId) {
        IntPtr buffer = IntPtr.Zero;
        int bytesReturned = 0;
        try {
            if (!WTSQuerySessionInformation(
                    IntPtr.Zero, sessionId, 8,
                    out buffer, out bytesReturned) ||
                    buffer == IntPtr.Zero || bytesReturned < sizeof(int)) {
                return false;
            }
            return Marshal.ReadInt32(buffer) == 0;
        }
        finally {
            if (buffer != IntPtr.Zero) WTSFreeMemory(buffer);
        }
    }
}
'@

$executable = [IO.Path]::GetFullPath($ExecutablePath)
$configFile = [IO.Path]::GetFullPath($ConfigPath)
$managerStopIntent = $executable + '.lan-input-manager-stop.json'
$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$identity = $currentIdentity.Name
$identitySid = $currentIdentity.User.Value

function Resolve-IdentitySid([string]$userId) {
    if ([string]::IsNullOrWhiteSpace($userId)) {
        throw 'Scheduled task identity is empty'
    }
    try {
        return ([Security.Principal.SecurityIdentifier]::new($userId)).Value
    }
    catch [ArgumentException] {}

    $candidates = @($userId)
    if ($userId -notmatch '[\\@]') {
        $candidates = @(('{0}\{1}' -f $env:COMPUTERNAME, $userId), $userId)
    }
    foreach ($candidate in $candidates) {
        try {
            return ([Security.Principal.NTAccount]::new($candidate).Translate(
                [Security.Principal.SecurityIdentifier]
            )).Value
        }
        catch [Security.Principal.IdentityNotMappedException] {}
    }
    throw 'Scheduled task identity cannot be resolved to a SID'
}

function Get-ManagedTask {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) { return $null }
    $actions = @($task.Actions)
    if ($actions.Count -ne 1) {
        throw 'Refusing to manage a qualification task with multiple actions'
    }
    $managedExecutable = [IO.Path]::GetFullPath(
        [Environment]::ExpandEnvironmentVariables($actions[0].Execute)
    )
    $match = [regex]::Match($actions[0].Arguments, '^--config\s+"([^"]+)"$')
    if ($managedExecutable -ne $executable -or -not $match.Success -or
            [IO.Path]::GetFullPath($match.Groups[1].Value) -ne $configFile) {
        throw 'Refusing to manage an unrelated scheduled task'
    }
    $triggers = @($task.Triggers)
    try {
        $principalSid = Resolve-IdentitySid ([string]$task.Principal.UserId)
        $triggerSid = if ($triggers.Count -eq 1) {
            Resolve-IdentitySid ([string]$triggers[0].UserId)
        } else { $null }
    }
    catch {
        throw 'Refusing to manage a task with an unexpected principal or trigger'
    }
    if ($principalSid -ne $identitySid -or
            $task.Principal.RunLevel.ToString() -ne 'Limited' -or
            $task.Principal.LogonType.ToString() -ne 'Interactive' -or
            $triggers.Count -ne 1 -or
            $triggers[0].CimClass.CimClassName -notlike '*LogonTrigger' -or
            $triggerSid -ne $identitySid) {
        throw 'Refusing to manage a task with an unexpected principal or trigger'
    }
    return $task
}

function Read-QualificationConfig {
    if (-not (Test-Path -LiteralPath $configFile -PathType Leaf)) {
        throw 'LAN input qualification config not found'
    }
    $config = Get-Content -Raw -LiteralPath $configFile | ConvertFrom-Json
    if ($config.EnableRemoteInput -ne $true) {
        throw 'Qualification config must explicitly enable remote input'
    }
    $endpoint = $null
    if (-not [Uri]::TryCreate([string]$config.Endpoint, [UriKind]::Absolute, [ref]$endpoint) -or
            $endpoint.Scheme -ne 'https' -or $endpoint.AbsolutePath -ne '/v1/position') {
        throw 'Qualification endpoint must be HTTPS /v1/position'
    }
    if ([string]::IsNullOrWhiteSpace([string]$config.RemoteInputStatePath) -or
            -not [IO.Path]::IsPathRooted([string]$config.RemoteInputStatePath)) {
        throw 'Qualification remote input state path must be absolute'
    }
    if ([string]::IsNullOrWhiteSpace([string]$config.RemoteInputStopRequestPath) -or
            -not [IO.Path]::IsPathRooted([string]$config.RemoteInputStopRequestPath) -or
            [IO.Path]::GetFullPath([string]$config.RemoteInputStopRequestPath) -eq
                [IO.Path]::GetFullPath([string]$config.RemoteInputStatePath)) {
        throw 'Qualification stop request path must be absolute and distinct'
    }
    return $config
}

function Get-AgentProcesses {
    @(Get-CimInstance Win32_Process -Filter "Name = 'PositionAgent.exe'" `
            -ErrorAction SilentlyContinue |
        Where-Object {
            $_.ExecutablePath -and
            [IO.Path]::GetFullPath($_.ExecutablePath) -eq $executable
        })
}

function Test-DurableSafeState($config) {
    try {
        $statePath = [IO.Path]::GetFullPath([string]$config.RemoteInputStatePath)
        if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { return $false }
        $state = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
        $names = @($state.PSObject.Properties.Name)
        foreach ($required in @(
                'schema', 'phase', 'buttons_mask', 'risk_buttons_mask')) {
            if ($names -notcontains $required) { return $false }
        }
        if (($state.buttons_mask -isnot [int] -and
                $state.buttons_mask -isnot [long]) -or
                ($state.risk_buttons_mask -isnot [int] -and
                $state.risk_buttons_mask -isnot [long])) {
            return $false
        }
        return (
            $state.schema -eq 'mousse-remote-input-state-v1' -and
            @('IDLE', 'EXECUTING', 'FINAL') -contains [string]$state.phase -and
            [int]$state.buttons_mask -eq 0 -and
            [int]$state.risk_buttons_mask -eq 0
        )
    }
    catch { return $false }
}

function Test-FreshReadiness($config, $process, [int64]$notBeforeMs,
        [string]$expectedExecutableHash, [int64]$maxAgeMs = 5000) {
    try {
        $readyPath = [IO.Path]::GetFullPath(
            [string]$config.RemoteInputStatePath
        ) + '.ready.json'
        if (-not (Test-Path -LiteralPath $readyPath -PathType Leaf)) { return $false }
        $ready = Get-Content -Raw -LiteralPath $readyPath | ConvertFrom-Json
        $names = @($ready.PSObject.Properties.Name)
        foreach ($required in @(
                'schema', 'process_id', 'agent_instance_id', 'session_id',
                'executable_sha256', 'ready_at_ms')) {
            if ($names -notcontains $required) { return $false }
        }
        foreach ($numeric in @('process_id', 'session_id', 'ready_at_ms')) {
            if ($ready.$numeric -isnot [int] -and $ready.$numeric -isnot [long]) {
                return $false
            }
        }
        $parsed = [guid]::Empty
        $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        return (
            $ready.schema -eq 'mousse-remote-input-ready-v1' -and
            [int64]$ready.process_id -eq [int64]$process.ProcessId -and
            [int64]$ready.session_id -eq [int64]$process.SessionId -and
            [guid]::TryParse([string]$ready.agent_instance_id, [ref]$parsed) -and
            $parsed.ToString() -eq [string]$ready.agent_instance_id -and
            [string]$ready.executable_sha256 -match '^[A-F0-9]{64}$' -and
            [string]$ready.executable_sha256 -eq $expectedExecutableHash -and
            [int64]$ready.ready_at_ms -ge $notBeforeMs -and
            [int64]$ready.ready_at_ms -le $nowMs + 5000 -and
            $nowMs - [int64]$ready.ready_at_ms -le $maxAgeMs
        )
    }
    catch { return $false }
}

function Test-QualificationReady($config, [int64]$notBeforeMs,
        [string]$expectedExecutableHash) {
    $task = Get-ManagedTask
    $processes = @(Get-AgentProcesses)
    if (-not $task -or $task.State.ToString() -ne 'Running' -or
            $processes.Count -ne 1 -or -not (Test-DurableSafeState $config)) {
        return $false
    }
    return (
        [LanInputInteractiveSession]::IsActive([int]$processes[0].SessionId) -and
        (Test-FreshReadiness $config $processes[0] $notBeforeMs `
            $expectedExecutableHash)
    )
}

function Assert-NoIncompleteUpdate([string]$executablePath = $executable) {
    foreach ($path in @(
            ($executablePath + '.lan-input-update.json'),
            ($executablePath + '.lan-input.swap'),
            ($executablePath + '.lan-input.new'))) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            throw 'Incomplete LAN input transaction requires RecoverUpdate'
        }
    }
}

function Enter-ManagerOperationLock([string]$path, [int]$timeoutSeconds = 120) {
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
                throw 'Another LAN input manager operation is still in progress'
            }
            Start-Sleep -Milliseconds 100
        }
    } while ($true)
}

function Write-ManagerStopIntent([string]$path) {
    $temporary = $path + '.new'
    $value = [ordered]@{
        schema = 'mousse-lan-input-manager-stop-v1'
        requested_at_ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    } | ConvertTo-Json -Compress
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($value)
    try {
        $stream = [IO.FileStream]::new(
            $temporary, [IO.FileMode]::Create, [IO.FileAccess]::Write,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough
        )
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        }
        finally { $stream.Dispose() }
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $backup = $path + '.replace-backup'
            if (Test-Path -LiteralPath $backup -PathType Leaf) {
                [IO.File]::Delete($backup)
            }
            [IO.File]::Replace($temporary, $path, $backup, $true)
            [IO.File]::Delete($backup)
        }
        else { [IO.File]::Move($temporary, $path) }
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
        if (Test-Path -LiteralPath $temporary -PathType Leaf) {
            [IO.File]::Delete($temporary)
        }
    }
}

function Request-GracefulStop($config) {
    $processes = @(Get-AgentProcesses)
    if ($processes.Count -gt 1) {
        throw 'Refusing to signal multiple qualification agent processes'
    }
    if ($processes.Count -le 1) {
        $stopPath = [IO.Path]::GetFullPath([string]$config.RemoteInputStopRequestPath)
        $parent = [IO.Path]::GetDirectoryName($stopPath)
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
            New-Item -ItemType Directory -Path $parent | Out-Null
        }
        [IO.File]::WriteAllText(
            $stopPath,
            [DateTimeOffset]::UtcNow.ToString('O'),
            [Text.UTF8Encoding]::new($false)
        )
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while ([DateTime]::UtcNow -lt $deadline) {
        $remaining = @(Get-AgentProcesses)
        $task = Get-ManagedTask
        $taskInfo = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($remaining.Count -eq 0 -and $task -and
                $task.State.ToString() -ne 'Running' -and $taskInfo -and
                [int64]$taskInfo.LastTaskResult -eq 0 -and
                (Test-DurableSafeState $config)) {
            return
        }
        Start-Sleep -Milliseconds 100
    }
    throw 'Qualification agent stop lacks durable release and successful-exit proof'
}

function Register-AndStartQualificationTask(
        $config, [bool]$clearManagerStopIntent = $false) {
    $startRecovery = $executable + '.lan-input-start-recovery.json'
    if (Test-Path -LiteralPath $startRecovery -PathType Leaf) {
        throw 'Incomplete qualification start requires a successful Stop recovery'
    }
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        throw 'Refusing to register over an existing qualification task'
    }
    if ($clearManagerStopIntent) {
        if (Test-Path -LiteralPath $managerStopIntent -PathType Leaf) {
            [IO.File]::Delete($managerStopIntent)
        }
    }
    elseif (Test-Path -LiteralPath $managerStopIntent -PathType Leaf) {
        throw 'Durable manager stop intent prevents qualification activation'
    }
    $stopPath = [IO.Path]::GetFullPath([string]$config.RemoteInputStopRequestPath)
    if (Test-Path -LiteralPath $stopPath -PathType Leaf) {
        [IO.File]::Delete($stopPath)
    }
    $readyPath = [IO.Path]::GetFullPath(
        [string]$config.RemoteInputStatePath
    ) + '.ready.json'
    foreach ($staleReady in @(
            $readyPath, ($readyPath + '.new'), ($readyPath + '.previous'))) {
        if (Test-Path -LiteralPath $staleReady -PathType Leaf) {
            [IO.File]::Delete($staleReady)
        }
    }
    $expectedExecutableHash = (
        Get-FileHash -Algorithm SHA256 -LiteralPath $executable
    ).Hash
    $notBeforeMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $taskAction = New-ScheduledTaskAction -Execute $executable `
        -Argument ('--config "{0}"' -f $configFile)
    $principal = New-ScheduledTaskPrincipal -UserId $identity `
        -LogonType Interactive -RunLevel Limited
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -MultipleInstances IgnoreNew -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 1)
    try {
        Register-ScheduledTask -TaskName $TaskName -Action $taskAction `
            -Principal $principal -Trigger $trigger -Settings $settings | Out-Null
        Start-ScheduledTask -TaskName $TaskName
        $deadline = [DateTime]::UtcNow.AddSeconds($ReadinessTimeoutSeconds)
        while ([DateTime]::UtcNow -lt $deadline) {
            $task = Get-ManagedTask
            $processes = @(Get-AgentProcesses)
            if ($task.State.ToString() -eq 'Running' -and
                    $processes.Count -eq 1 -and
                    [LanInputInteractiveSession]::IsActive(
                        [int]$processes[0].SessionId) -and
                    (Test-DurableSafeState $config) -and
                    (Test-FreshReadiness $config $processes[0] $notBeforeMs `
                        $expectedExecutableHash)) {
                return
            }
            Start-Sleep -Milliseconds 100
        }
        throw 'qualification readiness deadline expired'
    }
    catch {
        $activationError = $_.Exception.Message
        $cleanupError = $null
        try { Quiesce-QualificationForRecovery $config }
        catch { $cleanupError = $_.Exception.Message }
        if ($cleanupError) {
            Write-StartRecoveryState $startRecovery `
                ($activationError + ' | cleanup: ' + $cleanupError)
            throw 'Qualification activation failed and cleanup requires recovery'
        }
        throw ('Qualification activation failed; task and process were removed safely: ' +
            $activationError)
    }
}

function Write-StartRecoveryState([string]$path, [string]$errorMessage) {
    $temporary = $path + '.new'
    $value = [ordered]@{
        schema = 'mousse-lan-input-start-recovery-v1'
        state = 'RECOVERY_REQUIRED'
        error = $errorMessage
        recorded_at_ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    } | ConvertTo-Json -Compress
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($value)
    try {
        $stream = [IO.FileStream]::new(
            $temporary, [IO.FileMode]::Create, [IO.FileAccess]::Write,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough
        )
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        }
        finally { $stream.Dispose() }
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $backup = $path + '.replace-backup'
            if (Test-Path -LiteralPath $backup -PathType Leaf) {
                [IO.File]::Delete($backup)
            }
            [IO.File]::Replace($temporary, $path, $backup, $true)
            [IO.File]::Delete($backup)
        }
        else { [IO.File]::Move($temporary, $path) }
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
        if (Test-Path -LiteralPath $temporary -PathType Leaf) {
            [IO.File]::Delete($temporary)
        }
    }
}

function Write-UpdateState([string]$path, [string]$phase,
        [string]$beforeHash, [string]$candidateHash, [string]$errorMessage,
        [bool]$resumePreviousRuntime = $true) {
    $temporary = $path + '.new'
    $value = [ordered]@{
        schema = 'mousse-lan-input-update-v2'
        phase = $phase
        previous_sha256 = $beforeHash
        candidate_sha256 = $candidateHash
        resume_previous_runtime = $resumePreviousRuntime
        error = $errorMessage
    } | ConvertTo-Json -Compress
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($value)
    try {
        $stream = [IO.FileStream]::new(
            $temporary, [IO.FileMode]::Create, [IO.FileAccess]::Write,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough
        )
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        }
        finally { $stream.Dispose() }
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $replaceBackup = $path + '.replace-backup'
            if (Test-Path -LiteralPath $replaceBackup -PathType Leaf) {
                [IO.File]::Delete($replaceBackup)
            }
            [IO.File]::Replace($temporary, $path, $replaceBackup, $true)
            [IO.File]::Delete($replaceBackup)
        }
        else {
            [IO.File]::Move($temporary, $path)
        }
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
        if (Test-Path -LiteralPath $temporary -PathType Leaf) {
            [IO.File]::Delete($temporary)
        }
    }
}

function Read-UpdateState([string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw 'LAN input update state is missing'
    }
    $state = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    $names = @($state.PSObject.Properties.Name)
    foreach ($required in @(
            'schema', 'phase', 'previous_sha256', 'candidate_sha256', 'error')) {
        if ($names -notcontains $required) {
            throw 'LAN input update state is incomplete'
        }
    }
    if ($state.schema -notin @(
                'mousse-lan-input-update-v1', 'mousse-lan-input-update-v2') -or
            $state.phase -notin @('PREPARED', 'REPLACED', 'RECOVERY_REQUIRED') -or
            [string]$state.previous_sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
            [string]$state.candidate_sha256 -notmatch '^[A-Fa-f0-9]{64}$') {
        throw 'LAN input update state is invalid'
    }
    if ($state.schema -eq 'mousse-lan-input-update-v2') {
        if ($names -notcontains 'resume_previous_runtime' -or
                $state.resume_previous_runtime -isnot [bool]) {
            throw 'LAN input update state is invalid'
        }
    }
    else {
        $state | Add-Member -NotePropertyName resume_previous_runtime `
            -NotePropertyValue $true
    }
    return $state
}

function Replace-ExecutableFrom([string]$source, [string]$expectedHash) {
    if (-not (Test-Path -LiteralPath $source -PathType Leaf) -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $source).Hash -ne
                $expectedHash) {
        throw 'Replacement source hash mismatch'
    }
    $staging = $executable + '.lan-input.new'
    [IO.File]::Copy($source, $staging, $true)
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $staging).Hash -ne
            $expectedHash) {
        throw 'Replacement staging hash mismatch'
    }
    if (Test-Path -LiteralPath $executable -PathType Leaf) {
        $swapBackup = $executable + '.lan-input.swap'
        if (Test-Path -LiteralPath $swapBackup -PathType Leaf) {
            throw 'Incomplete executable swap requires update recovery'
        }
        [IO.File]::Replace($staging, $executable, $swapBackup, $true)
    }
    else {
        [IO.File]::Move($staging, $executable)
    }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $executable).Hash -ne
            $expectedHash) {
        throw 'Installed executable hash mismatch'
    }
    $swapBackup = $executable + '.lan-input.swap'
    if (Test-Path -LiteralPath $swapBackup -PathType Leaf) {
        [IO.File]::Delete($swapBackup)
    }
}

function Quiesce-QualificationForRecovery($config) {
    $task = Get-ManagedTask
    $processes = @(Get-AgentProcesses)
    if (-not $task -and $processes.Count -gt 0) {
        throw 'Refusing recovery beside an unmanaged qualification process'
    }
    if ($task -and $processes.Count -gt 0) {
        Request-GracefulStop $config
    }
    elseif ($task -and -not (Test-DurableSafeState $config)) {
        throw 'Stopped task lacks durable safe journal proof'
    }
    if ($task) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
}

function Recover-LanInputUpdate($config, [string]$updateState) {
    $state = Read-UpdateState $updateState
    Quiesce-QualificationForRecovery $config
    $beforeHash = ([string]$state.previous_sha256).ToUpperInvariant()
    $candidateHash = ([string]$state.candidate_sha256).ToUpperInvariant()
    $installedHash = if (Test-Path -LiteralPath $executable -PathType Leaf) {
        (Get-FileHash -Algorithm SHA256 -LiteralPath $executable).Hash
    } else { $null }
    $swapBackup = $executable + '.lan-input.swap'
    if (Test-Path -LiteralPath $swapBackup -PathType Leaf) {
        $swapHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $swapBackup).Hash
        $validInterruptedSwap = (
            ($installedHash -eq $candidateHash -and $swapHash -eq $beforeHash) -or
            ($installedHash -eq $beforeHash -and $swapHash -eq $candidateHash)
        )
        if (-not $validInterruptedSwap) {
            throw 'Interrupted executable swap has inconsistent hashes'
        }
    }
    if ($installedHash -ne $beforeHash) {
        if ($installedHash -ne $candidateHash) {
            throw 'Installed executable matches neither transaction hash'
        }
        $backup = $executable + '.lan-input.previous'
        if (-not (Test-Path -LiteralPath $backup -PathType Leaf) -or
                (Get-FileHash -Algorithm SHA256 -LiteralPath $backup).Hash -ne
                    $beforeHash) {
            throw 'Verified rollback artifact is unavailable'
        }
        if (Test-Path -LiteralPath $swapBackup -PathType Leaf) {
            if ((Get-FileHash -Algorithm SHA256 -LiteralPath $swapBackup).Hash -ne
                    $beforeHash) {
                throw 'Interrupted executable swap has an unexpected backup hash'
            }
            [IO.File]::Delete($swapBackup)
        }
        Replace-ExecutableFrom $backup $beforeHash
    }
    elseif (Test-Path -LiteralPath $swapBackup -PathType Leaf) {
        [IO.File]::Delete($swapBackup)
    }
    if (Test-Path -LiteralPath $swapBackup -PathType Leaf) {
        throw 'Executable swap cleanup is incomplete'
    }
    if ([bool]$state.resume_previous_runtime -and
            -not (Test-Path -LiteralPath $managerStopIntent -PathType Leaf)) {
        Register-AndStartQualificationTask $config
    }
    elseif ((Get-ManagedTask) -or (Get-AgentProcesses).Count -gt 0 -or
            -not (Test-DurableSafeState $config)) {
        throw 'Stopped pre-update state was not restored safely'
    }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $executable).Hash -ne
            $beforeHash) {
        throw 'Recovered runtime has an unexpected executable hash'
    }
    [IO.File]::Delete($updateState)
}

function Get-Status {
    $task = Get-ManagedTask
    $processes = @(Get-AgentProcesses)
    $config = if (Test-Path -LiteralPath $configFile -PathType Leaf) {
        Read-QualificationConfig
    } else { $null }
    $statePath = if ($config) {
        [IO.Path]::GetFullPath([string]$config.RemoteInputStatePath)
    } else { $null }
    $taskInfo = if ($task) {
        Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    } else { $null }
    $executableHash = if (Test-Path -LiteralPath $executable -PathType Leaf) {
        (Get-FileHash -Algorithm SHA256 -LiteralPath $executable).Hash
    } else { $null }
    $configHash = if (Test-Path -LiteralPath $configFile -PathType Leaf) {
        (Get-FileHash -Algorithm SHA256 -LiteralPath $configFile).Hash
    } else { $null }
    $processSessionStates = @($processes | ForEach-Object {
        [ordered]@{
            session_id = [int]$_.SessionId
            wts_active = [LanInputInteractiveSession]::IsActive(
                [int]$_.SessionId)
        }
    })
    $wtsActive = $processSessionStates.Count -gt 0 -and
        @($processSessionStates | Where-Object wts_active).Count -eq
            $processSessionStates.Count
    $runtimeReady = $false
    if ($config -and $task -and $task.State.ToString() -eq 'Running' -and
            $processes.Count -eq 1 -and $wtsActive -and $executableHash -and
            (Test-DurableSafeState $config)) {
        $runtimeReady = Test-FreshReadiness $config $processes[0] 0 `
            $executableHash
    }
    [ordered]@{
        task_name = $TaskName
        task_present = ($null -ne $task)
        task_state = if ($task) { $task.State.ToString() } else { $null }
        last_task_result = if ($taskInfo) { [int64]$taskInfo.LastTaskResult } else { $null }
        run_level = if ($task) { $task.Principal.RunLevel.ToString() } else { $null }
        logon_type = if ($task) { $task.Principal.LogonType.ToString() } else { $null }
        executable_sha256 = $executableHash
        config_sha256 = $configHash
        remote_input_enabled = if ($config) { [bool]$config.EnableRemoteInput } else { $false }
        journal_exists = if ($statePath) {
            Test-Path -LiteralPath $statePath -PathType Leaf
        } else { $false }
        journal_safe = if ($config) { Test-DurableSafeState $config } else { $false }
        recovery_receipt_sha256 = if ($statePath -and
                (Test-Path -LiteralPath ($statePath + '.recovery.json') -PathType Leaf)) {
            (Get-FileHash -Algorithm SHA256 -LiteralPath ($statePath + '.recovery.json')).Hash
        } else { $null }
        start_recovery_required = Test-Path -LiteralPath `
            ($executable + '.lan-input-start-recovery.json') -PathType Leaf
        manager_stop_requested = Test-Path -LiteralPath `
            $managerStopIntent -PathType Leaf
        update_recovery_required = Test-Path -LiteralPath `
            ($executable + '.lan-input-update.json') -PathType Leaf
        process_count = $processes.Count
        process_session_ids = @($processes | ForEach-Object SessionId | Sort-Object -Unique)
        process_session_states = $processSessionStates
        wts_active = $wtsActive
        ready = $runtimeReady
        input_desktop_attested = $runtimeReady
    }
}

function Get-ProvisionStatePath {
    return [IO.Path]::GetDirectoryName($executable) + '.provision.json'
}

function Assert-NoIncompleteProvision {
    if (Test-Path -LiteralPath (Get-ProvisionStatePath) -PathType Leaf) {
        throw 'Incomplete LAN input provisioning requires provisioner Recover or authorized Start'
    }
}

function Read-AuthorizedProvisionState {
    if (-not $ProvisionCommitStatePath -or
            -not $ProvisionTransactionId -or
            -not $ExpectedExecutableSha256 -or
            -not $ExpectedConfigSha256) {
        throw 'Provision commit requires state, transaction and expected hashes'
    }
    $expectedStatePath = Get-ProvisionStatePath
    $commitPath = [IO.Path]::GetFullPath($ProvisionCommitStatePath)
    if (-not [string]::Equals(
            $commitPath, $expectedStatePath,
            [StringComparison]::OrdinalIgnoreCase) -or
            -not (Test-Path -LiteralPath $commitPath -PathType Leaf)) {
        throw 'Provision commit state path is invalid'
    }
    $state = Get-Content -Raw -LiteralPath $commitPath | ConvertFrom-Json
    if ($state.schema -ne 'mousse-lan-input-provision-v1' -or
            $state.phase -ne 'INSTALLED' -or
            [string]$state.transaction_id -ne $ProvisionTransactionId -or
            [string]$state.artifact_sha256 -ne
                $ExpectedExecutableSha256.ToUpperInvariant() -or
            [string]$state.installed_config_sha256 -ne
                $ExpectedConfigSha256.ToUpperInvariant()) {
        throw 'Provision commit state does not match the activated runtime'
    }
    return $state
}

function Assert-ProvisionStartAuthorized {
    $stateExists = Test-Path -LiteralPath (Get-ProvisionStatePath) -PathType Leaf
    $commitRequested = $ProvisionCommitStatePath -or $ProvisionTransactionId
    if ($stateExists) {
        $null = Read-AuthorizedProvisionState
    }
    elseif ($commitRequested) {
        throw 'Provision commit was requested without provisioning state'
    }
}

function Commit-ProvisionState {
    if (-not $ProvisionCommitStatePath -and -not $ProvisionTransactionId) {
        return
    }
    $null = Read-AuthorizedProvisionState
    [IO.File]::Delete([IO.Path]::GetFullPath($ProvisionCommitStatePath))
}

$managerLockPath = Join-Path ([IO.Path]::GetTempPath()) `
    ($TaskName + '.manager.lock')
$managerLock = Enter-ManagerOperationLock $managerLockPath
try {
switch ($Action) {
    'Initialize' {
        Assert-NoIncompleteProvision
        if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
            throw 'LAN input qualification executable not found'
        }
        $config = Read-QualificationConfig
        if (Test-Path -LiteralPath `
                ($executable + '.lan-input-start-recovery.json') -PathType Leaf) {
            throw 'Qualification start recovery must be cleared by Stop first'
        }
        Assert-NoIncompleteUpdate
        if ((Get-ManagedTask) -or (Get-AgentProcesses).Count -gt 0) {
            throw 'Refusing journal initialization while a task or process exists'
        }
        $statePath = [IO.Path]::GetFullPath([string]$config.RemoteInputStatePath)
        foreach ($historicalPath in @(
                $statePath, ($statePath + '.previous'), ($statePath + '.lock'),
                ($statePath + '.recovery.json'))) {
            if (Test-Path -LiteralPath $historicalPath) {
                throw 'Refusing first-provision initialization because journal history exists'
            }
        }
        & $executable '--initialize-remote-input-state' $statePath
        if ($LASTEXITCODE -ne 0 -or -not (Test-DurableSafeState $config)) {
            throw 'Qualification journal initialization did not produce safe durable state'
        }
        Get-Status | ConvertTo-Json -Depth 4
    }
    'Start' {
        Assert-ProvisionStartAuthorized
        if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
            throw 'LAN input qualification executable not found'
        }
        $config = Read-QualificationConfig
        if (Test-Path -LiteralPath `
                ($executable + '.lan-input-start-recovery.json') -PathType Leaf) {
            throw 'Qualification start recovery must be cleared by Stop first'
        }
        Assert-NoIncompleteUpdate
        if (-not (Test-DurableSafeState $config)) {
            throw 'Qualification journal is missing, invalid, or risky; explicit initialization or recovery is required'
        }
        if ($ExpectedExecutableSha256) {
            if ($ExpectedExecutableSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                    (Get-FileHash -Algorithm SHA256 -LiteralPath $executable).Hash -ne
                        $ExpectedExecutableSha256.ToUpperInvariant()) {
                throw 'Qualification executable does not match the expected hash'
            }
        }
        if ($ExpectedConfigSha256) {
            if ($ExpectedConfigSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                    (Get-FileHash -Algorithm SHA256 -LiteralPath $configFile).Hash -ne
                        $ExpectedConfigSha256.ToUpperInvariant()) {
                throw 'Qualification config does not match the expected hash'
            }
        }
        $existing = Get-ManagedTask
        if ($existing) {
            Request-GracefulStop $config
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        }
        elseif ((Get-AgentProcesses).Count -gt 0) {
            throw 'Refusing to start beside an unmanaged qualification agent process'
        }
        Register-AndStartQualificationTask $config `
            (-not $RequireNoManagerStopIntent)
        $startStatus = Get-Status | ConvertTo-Json -Depth 4
        Commit-ProvisionState
        $startStatus
    }
    'Status' {
        Get-Status | ConvertTo-Json -Depth 4
    }
    'Stop' {
        Write-ManagerStopIntent $managerStopIntent
        $config = Read-QualificationConfig
        $existing = Get-ManagedTask
        if ($existing) {
            Request-GracefulStop $config
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        }
        if ((Get-AgentProcesses).Count -eq 0 -and
                (Test-DurableSafeState $config)) {
            $startRecovery = $executable + '.lan-input-start-recovery.json'
            if (Test-Path -LiteralPath $startRecovery -PathType Leaf) {
                [IO.File]::Delete($startRecovery)
            }
        }
        Get-Status | ConvertTo-Json -Depth 4
    }
    'Update' {
        Assert-NoIncompleteProvision
        if (-not $ArtifactPath) { throw '-ArtifactPath is required for Update' }
        $artifact = [IO.Path]::GetFullPath($ArtifactPath)
        if (-not (Test-Path -LiteralPath $artifact -PathType Leaf) -or
                [IO.Path]::GetFileName($artifact) -ne 'PositionAgent.exe' -or
                $artifact -eq $executable) {
            throw 'Update artifact must be a distinct PositionAgent.exe file'
        }
        $config = Read-QualificationConfig
        if (Test-Path -LiteralPath `
                ($executable + '.lan-input-start-recovery.json') -PathType Leaf) {
            throw 'Qualification start recovery must be cleared by Stop before Update'
        }
        Assert-NoIncompleteUpdate
        $existing = Get-ManagedTask
        if (-not $existing -and (Get-AgentProcesses).Count -gt 0) {
            throw 'Refusing to update beside an unmanaged qualification agent process'
        }
        $resumePreviousRuntime = $null -ne $existing
        if (-not (Test-DurableSafeState $config)) {
            throw 'Qualification journal is not safe before Update'
        }
        $beforeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $executable).Hash
        $candidateHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $artifact).Hash
        if ($candidateHash -eq $beforeHash) {
            if ($existing -and -not (Test-QualificationReady $config 0 $beforeHash)) {
                throw 'Matching update hash does not prove a ready qualification runtime'
            }
            if (-not $existing) {
                Register-AndStartQualificationTask $config $true
            }
            [ordered]@{
                changed = $false
                activated = (-not $existing)
                sha256 = $beforeHash
            } | ConvertTo-Json
            break
        }
        $backup = $executable + '.lan-input.previous'
        $updateState = $executable + '.lan-input-update.json'
        Write-UpdateState $updateState 'PREPARED' $beforeHash $candidateHash `
            $null $resumePreviousRuntime
        try {
            if ($existing) {
                Request-GracefulStop $config
                Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            }
            [IO.File]::Copy($executable, $backup, $true)
            if ((Get-FileHash -Algorithm SHA256 -LiteralPath $backup).Hash -ne $beforeHash) {
                throw 'LAN input update backup hash mismatch'
            }
            Replace-ExecutableFrom $artifact $candidateHash
            Write-UpdateState $updateState 'REPLACED' $beforeHash $candidateHash `
                $null $resumePreviousRuntime
            Register-AndStartQualificationTask $config $true
            [IO.File]::Delete($updateState)
            [ordered]@{
                changed = $true
                sha256 = $candidateHash
                previous_sha256 = $beforeHash
                rollback_available = $true
            } | ConvertTo-Json
        }
        catch {
            $updateError = $_.Exception.Message
            try {
                Recover-LanInputUpdate $config $updateState
            }
            catch {
                $rollbackError = $_.Exception.Message
                Write-UpdateState $updateState 'RECOVERY_REQUIRED' `
                    $beforeHash $candidateHash `
                    ($updateError + ' | rollback: ' + $rollbackError) `
                    $resumePreviousRuntime
                throw 'LAN input update and automatic rollback failed; recovery is required'
            }
            throw ('LAN input update failed and was rolled back: ' + $updateError)
        }
    }
    'RecoverUpdate' {
        Assert-NoIncompleteProvision
        $config = Read-QualificationConfig
        $updateState = $executable + '.lan-input-update.json'
        Recover-LanInputUpdate $config $updateState
        Get-Status | ConvertTo-Json -Depth 4
    }
}
}
finally {
    if ($managerLock) { $managerLock.Dispose() }
}
