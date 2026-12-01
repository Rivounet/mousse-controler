[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if (-not (Get-Command Get-FileHash -ErrorAction SilentlyContinue)) {
    function Get-FileHash {
        param([string]$Algorithm, [Parameter(Mandatory)][string]$LiteralPath)
        if ($Algorithm -ne 'SHA256') { throw 'Test hash fallback supports SHA256 only' }
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $stream = [IO.File]::OpenRead($LiteralPath)
            try {
                $hash = -join ($sha.ComputeHash($stream) | ForEach-Object {
                    $_.ToString('X2')
                })
            }
            finally { $stream.Dispose() }
        }
        finally { $sha.Dispose() }
        [pscustomobject]@{ Hash = $hash; Path = $LiteralPath }
    }
}
$manager = Join-Path (Split-Path $PSScriptRoot -Parent) `
    'target\Manage-LanInputQualificationAgent.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile(
    $manager, [ref]$tokens, [ref]$parseErrors
)
if ($parseErrors.Count -gt 0) {
    throw 'LAN input manager could not be parsed for transaction tests'
}

foreach ($name in @(
        'Resolve-IdentitySid', 'Write-UpdateState', 'Read-UpdateState',
        'Replace-ExecutableFrom',
        'Recover-LanInputUpdate', 'Test-QualificationReady',
        'Test-FreshReadiness', 'Register-AndStartQualificationTask',
        'Write-StartRecoveryState', 'Assert-NoIncompleteUpdate',
        'Write-ManagerStopIntent', 'Get-ProvisionStatePath',
        'Assert-NoIncompleteProvision')) {
    $definition = $ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq $name
    }, $true) | Select-Object -First 1
    if (-not $definition) { throw "Manager function not found: $name" }
    . ([scriptblock]::Create($definition.Extent.Text))
}
$lockDefinition = $ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Enter-ManagerOperationLock'
}, $true) | Select-Object -First 1
if (-not $lockDefinition) {
    throw 'Manager operation lock function not found'
}
. ([scriptblock]::Create($lockDefinition.Extent.Text))
$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$currentSid = $currentIdentity.User.Value
$unqualifiedIdentity = $currentIdentity.Name.Split('\')[-1]
foreach ($alias in @($currentIdentity.Name, $currentSid, $unqualifiedIdentity)) {
    if ((Resolve-IdentitySid $alias) -ne $currentSid) {
        throw "Identity alias did not resolve to the current SID: $alias"
    }
}
$actualRegisterAndStart = (
    Get-Command Register-AndStartQualificationTask
).ScriptBlock

function Quiesce-QualificationForRecovery($config) {
    $null = $config
    $script:quiesced = $true
}
function Register-AndStartQualificationTask($config) {
    $null = $config
    $script:started = $true
}
function Get-ManagedTask {
    if ($script:failProbe) { throw 'injected readiness probe failure' }
    if (-not $script:taskPresent) { return $null }
    [pscustomobject]@{ State = 'Running' }
}
function Get-AgentProcesses { @() }
function Test-DurableSafeState($config) { $null = $config; return $true }
function Get-ScheduledTask { param($TaskName, $ErrorAction); $null = $TaskName; $null = $ErrorAction; return $null }
function New-ScheduledTaskAction { param($Execute, $Argument); [pscustomobject]@{ Execute = $Execute; Argument = $Argument } }
function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel); [pscustomobject]@{} }
function New-ScheduledTaskTrigger { param([switch]$AtLogOn, $User); [pscustomobject]@{} }
function New-ScheduledTaskSettingsSet {
    param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries,
        $ExecutionTimeLimit, $MultipleInstances, $RestartCount, $RestartInterval)
    [pscustomobject]@{}
}
function Register-ScheduledTask { param($TaskName, $Action, $Principal, $Trigger, $Settings); [pscustomobject]@{} }
function Start-ScheduledTask {
    param($TaskName)
    $null = $TaskName
    if ($script:failStart) { throw 'injected start failure' }
}

$script:failProbe = $false
$script:failStart = $false
$script:taskPresent = $true

if (Test-QualificationReady ([pscustomobject]@{}) 0 ('0' * 64)) {
    throw 'Stopped same-hash runtime was incorrectly reported ready'
}

$root = Join-Path ([IO.Path]::GetTempPath()) `
    ('mousse-lan-update-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($root) | Out-Null
try {
    $script:executable = Join-Path $root 'PositionAgent.exe'
    $script:configFile = Join-Path $root 'agent.json'
    $script:managerStopIntent = $script:executable + `
        '.lan-input-manager-stop.json'
    $script:TaskName = 'MousseControler-LanInput-Qualification-Test'
    $script:identity = 'TEST\User'
    $script:ReadinessTimeoutSeconds = 0
    $candidate = Join-Path $root 'candidate\PositionAgent.exe'
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($candidate)) |
        Out-Null
    [IO.File]::WriteAllText($script:executable, 'previous-version')
    [IO.File]::WriteAllText($candidate, 'candidate-version')
    $provisionState = [IO.Path]::GetDirectoryName($script:executable) +
        '.provision.json'
    [IO.File]::WriteAllText($provisionState, '{}')
    $provisionGateClosed = $false
    try { Assert-NoIncompleteProvision }
    catch { $provisionGateClosed = $true }
    [IO.File]::Delete($provisionState)
    if (-not $provisionGateClosed) {
        throw 'Incomplete provisioning did not block lifecycle mutation'
    }
    $managerLockPath = $script:executable + '.lan-input-manager.lock'
    $heldLock = [IO.FileStream]::new(
        $managerLockPath, [IO.FileMode]::OpenOrCreate,
        [IO.FileAccess]::ReadWrite, [IO.FileShare]::None
    )
    try {
        $contentionRejected = $false
        try {
            $unexpectedLock = Enter-ManagerOperationLock $managerLockPath 1
            $unexpectedLock.Dispose()
        }
        catch {
            $contentionRejected = $_.Exception.Message -like '*still in progress*'
        }
        if (-not $contentionRejected) {
            throw 'Concurrent manager operation was not rejected deterministically'
        }
    }
    finally { $heldLock.Dispose() }
    $releasedLock = Enter-ManagerOperationLock $managerLockPath 1
    $releasedLock.Dispose()
    $incompleteState = $script:executable + '.lan-input-update.json'
    [IO.File]::WriteAllText($incompleteState, 'incomplete')
    $incompleteRejected = $false
    try { Assert-NoIncompleteUpdate $script:executable }
    catch { $incompleteRejected = $true }
    [IO.File]::Delete($incompleteState)
    if (-not $incompleteRejected) {
        throw 'Incomplete transaction did not block activation'
    }
    $startConfig = [pscustomobject]@{
        RemoteInputStopRequestPath = (Join-Path $root 'stop.request')
        RemoteInputStatePath = (Join-Path $root 'state.json')
    }
    $script:quiesced = $false
    $startFailedSafely = $false
    $startFailureMessage = $null
    try { & $actualRegisterAndStart $startConfig }
    catch {
        $startFailureMessage = $_.Exception.Message
        $startFailedSafely = $_.Exception.Message -like '*removed safely*'
    }
    if (-not $startFailedSafely -or -not $script:quiesced) {
        throw ('Backend-absent start did not compensate task/process activation: ' +
            $startFailureMessage + '; quiesced=' + $script:quiesced)
    }
    $readyPath = $startConfig.RemoteInputStatePath + '.ready.json'
    [IO.File]::WriteAllText($readyPath, (@{
        schema = 'mousse-remote-input-ready-v1'
        process_id = 42
        agent_instance_id = [guid]::NewGuid().ToString()
        session_id = 7
        executable_sha256 = ('A' * 64)
        ready_at_ms = 0
    } | ConvertTo-Json -Compress))
    if (Test-FreshReadiness $startConfig `
            ([pscustomobject]@{ ProcessId = 42; SessionId = 7 }) 0 ('A' * 64)) {
        throw 'Stale readiness marker was accepted'
    }

    foreach ($fault in @('Start', 'Probe')) {
        $script:failStart = $fault -eq 'Start'
        $script:failProbe = $fault -eq 'Probe'
        $script:ReadinessTimeoutSeconds = if ($fault -eq 'Probe') { 1 } else { 0 }
        $script:quiesced = $false
        $failedSafely = $false
        try { & $actualRegisterAndStart $startConfig }
        catch { $failedSafely = $_.Exception.Message -like '*removed safely*' }
        if (-not $failedSafely -or -not $script:quiesced) {
            throw "Activation fault was not compensated: $fault"
        }
    }
    $script:failStart = $false
    $script:failProbe = $false
    $script:ReadinessTimeoutSeconds = 0
    $beforeHash = (Get-FileHash -Algorithm SHA256 `
        -LiteralPath $script:executable).Hash
    $candidateHash = (Get-FileHash -Algorithm SHA256 `
        -LiteralPath $candidate).Hash
    $backup = $script:executable + '.lan-input.previous'
    [IO.File]::Copy($script:executable, $backup, $true)
    $statePath = $script:executable + '.lan-input-update.json'

    # Crash after candidate File.Replace: installed=candidate, swap=previous.
    Write-UpdateState $statePath 'PREPARED' $beforeHash $candidateHash $null
    $staging = $script:executable + '.lan-input.new'
    $swap = $script:executable + '.lan-input.swap'
    [IO.File]::Copy($candidate, $staging, $true)
    [IO.File]::Replace($staging, $script:executable, $swap, $true)
    $script:started = $false
    Recover-LanInputUpdate ([pscustomobject]@{}) $statePath
    if (-not $script:started -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $script:executable).Hash -ne
                $beforeHash -or
            (Test-Path -LiteralPath $swap) -or
            (Test-Path -LiteralPath $statePath)) {
        throw 'Candidate-replace crash did not recover cleanly'
    }

    # Crash after rollback File.Replace: installed=previous, swap=candidate.
    Write-UpdateState $statePath 'REPLACED' $beforeHash $candidateHash $null
    [IO.File]::Copy($candidate, $swap, $true)
    $script:started = $false
    Recover-LanInputUpdate ([pscustomobject]@{}) $statePath
    if (-not $script:started -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $script:executable).Hash -ne
                $beforeHash -or
            (Test-Path -LiteralPath $swap) -or
            (Test-Path -LiteralPath $statePath)) {
        throw 'Rollback-replace crash did not recover cleanly'
    }

    # Offline installation recovery restores the prior stopped state without
    # attempting to start the previous, potentially incompatible executable.
    Write-UpdateState $statePath 'PREPARED' $beforeHash $candidateHash $null $false
    [IO.File]::Copy($candidate, $staging, $true)
    [IO.File]::Replace($staging, $script:executable, $swap, $true)
    $script:started = $false
    $script:taskPresent = $false
    Recover-LanInputUpdate ([pscustomobject]@{}) $statePath
    if ($script:started -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $script:executable).Hash -ne
                $beforeHash -or
            (Test-Path -LiteralPath $swap) -or
            (Test-Path -LiteralPath $statePath)) {
        throw 'Offline candidate crash did not restore the stopped state cleanly'
    }

    # A Stop issued after the candidate became ready but before the update
    # commit remains authoritative across recovery and prevents resurrection.
    Write-UpdateState $statePath 'REPLACED' $beforeHash $candidateHash $null $true
    [IO.File]::Copy($candidate, $staging, $true)
    [IO.File]::Replace($staging, $script:executable, $swap, $true)
    Write-ManagerStopIntent $script:managerStopIntent
    $script:started = $false
    $script:taskPresent = $false
    Recover-LanInputUpdate ([pscustomobject]@{}) $statePath
    if ($script:started -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $script:executable).Hash -ne
                $beforeHash -or
            (Test-Path -LiteralPath $swap) -or
            (Test-Path -LiteralPath $statePath) -or
            -not (Test-Path -LiteralPath $script:managerStopIntent)) {
        throw 'Durable Stop intent did not prevent update recovery resurrection'
    }

    'LAN_INPUT_UPDATE_PRIMITIVES_OK'
}
finally {
    if (Test-Path -LiteralPath $root -PathType Container) {
        [IO.Directory]::Delete($root, $true)
    }
}
