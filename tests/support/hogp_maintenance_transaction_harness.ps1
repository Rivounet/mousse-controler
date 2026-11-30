Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.Utility

$updater = Join-Path $PSScriptRoot '../../scripts/target/Invoke-HogpMaintenanceUpdate.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $updater, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -ne 0) { throw 'Maintenance updater has parse errors' }

foreach ($name in @(
        'Get-Sha256File', 'Normalize-Sha256', 'Assert-ExactKeys',
        'Replace-FileAtomicNoBackup', 'Write-JsonAtomic',
        'Invoke-MaintenancePhaseCheckpoint', 'Assert-MaintenanceTriplet',
        'Invoke-MaintenanceTransaction')) {
    $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq $name
    }, $false)
    if ($null -eq $definition) { throw "Missing transaction function: $name" }
    . ([scriptblock]::Create($definition.Extent.Text))
}

$script:failureStages = @()
$script:taskState = 'Running'
$script:processCount = 1
$script:runCount = 0

function Invoke-ScheduledTask(
        [ValidateSet('Run', 'End')][string]$Operation, [string]$Name) {
    if ($Operation -eq 'End') {
        $script:taskState = 'Ready'
        $script:processCount = 0
    } else {
        $script:taskState = 'Running'
        $script:processCount = 1
        $script:runCount++
    }
}

function Get-ControlProcessCount([string]$ExecutablePath) {
    return $script:processCount
}

function Wait-ControlProcess([string]$ExecutablePath, [int]$ExpectedCount) {
    if ($script:processCount -ne $ExpectedCount) {
        throw "Unexpected process count: $($script:processCount)"
    }
}

function Wait-ScheduledTaskState([string]$Name, [string]$ExpectedState) {
    if ($script:taskState -cne $ExpectedState) {
        throw "Unexpected task state: $($script:taskState)"
    }
}

function Get-ScheduledTask(
        [string]$TaskName,
        [System.Management.Automation.ActionPreference]$ErrorAction) {
    return [pscustomobject]@{ State = $script:taskState }
}

function Invoke-MaintenancePhaseCheckpoint([string]$Stage) {
    if ($script:failureStages -ccontains $Stage) {
        throw "Injected failure at $Stage"
    }
}

function New-Scenario([string]$Root) {
    $control = Join-Path $Root 'HogpControlAgent.exe'
    $manifest = Join-Path $Root 'install.json'
    $state = Join-Path $Root 'state.json'
    $temporaryControl = "$control.new"
    $backupControl = "$control.previous"
    $temporaryManifest = "$manifest.new"
    $backupManifest = "$manifest.previous"
    [IO.File]::WriteAllText($control, 'old-control')
    [IO.File]::WriteAllText($temporaryControl, 'new-control')
    $oldHash = Get-Sha256File $control
    $newHash = Get-Sha256File $temporaryControl
    $configHash = ('A' * 64)
    $oldManifest = [ordered]@{
        schema = 'mousse-hogp-control-install-v2'
        contract = 'MC-HOGP-NATIVE-OWNER-001'
        config_sha256 = $configHash
        executable_sha256 = $oldHash
    }
    $newManifest = [ordered]@{
        schema = 'mousse-hogp-control-install-v2'
        contract = 'MC-HOGP-NATIVE-OWNER-001'
        config_sha256 = $configHash
        executable_sha256 = $newHash
        maintenance_sequence = 1
        git_sha = ('b' * 40)
    }
    $oldState = [ordered]@{
        schema = 'mousse-hogp-maintenance-state-v1'
        last_sequence = 0
        last_git_sha = $null
        last_executable_sha256 = $oldHash
    }
    $nextState = [ordered]@{
        schema = 'mousse-hogp-maintenance-state-v1'
        last_sequence = 1
        last_git_sha = ('b' * 40)
        last_executable_sha256 = $newHash
    }
    $oldManifest | ConvertTo-Json | Set-Content -LiteralPath $manifest -Encoding utf8
    $newManifest | ConvertTo-Json | Set-Content -LiteralPath $temporaryManifest -Encoding utf8
    $oldState | ConvertTo-Json | Set-Content -LiteralPath $state -Encoding utf8
    return [pscustomobject]@{
        control = $control
        manifest = $manifest
        state = $state
        temporary_control = $temporaryControl
        backup_control = $backupControl
        temporary_manifest = $temporaryManifest
        backup_manifest = $backupManifest
        old_hash = $oldHash
        new_hash = $newHash
        config_hash = $configHash
        next_state = $nextState
        config = [pscustomobject]@{
            control_task_name = 'Mousse Control Agent'
            contract = 'MC-HOGP-NATIVE-OWNER-001'
        }
    }
}

function Invoke-Scenario([string]$Root, [string]$FailureStage, [switch]$FailRestore) {
    $scenario = New-Scenario $Root
    $result = [ordered]@{
        failure_stage = $null
        error_type = $null
        rollback_errors = @()
        rollback_performed = $false
    }
    $script:failureStages = if ($FailRestore) {
        @($FailureStage, 'manifest_restore')
    } else { @($FailureStage) }
    $script:taskState = 'Running'
    $script:processCount = 1
    $script:runCount = 0
    $threw = $false
    try {
        Invoke-MaintenanceTransaction `
            $scenario.config $scenario.control $scenario.manifest $scenario.state `
            $scenario.temporary_control $scenario.backup_control `
            $scenario.temporary_manifest $scenario.backup_manifest `
            $scenario.next_state $scenario.new_hash $scenario.config_hash $result
    } catch { $threw = $true }
    return [pscustomobject]@{
        scenario = $scenario
        result = $result
        threw = $threw
        task_state = $script:taskState
        process_count = $script:processCount
        run_count = $script:runCount
    }
}

$root = Join-Path ([IO.Path]::GetTempPath()) `
    ('mousse-maintenance-transaction-' + [Guid]::NewGuid().ToString('N'))
try {
    $null = New-Item -ItemType Directory -Path $root
    $phases = @(
        'control_stop', 'executable_replace', 'manifest_replace',
        'control_restart', 'state_persist'
    )
    $verifiedRollbacks = 0
    foreach ($phase in $phases) {
        $caseRoot = Join-Path $root $phase
        $null = New-Item -ItemType Directory -Path $caseRoot
        $outcome = Invoke-Scenario $caseRoot $phase
        if (-not $outcome.threw -or
            $outcome.result.failure_stage -cne $phase -or
            -not $outcome.result.rollback_performed -or
            @($outcome.result.rollback_errors).Count -ne 0 -or
            $outcome.task_state -cne 'Running' -or
            $outcome.process_count -ne 1 -or
            (Get-Sha256File $outcome.scenario.control) -cne $outcome.scenario.old_hash) {
            throw ("Rollback did not recover phase {0}: {1}" -f $phase,
                ([ordered]@{
                    threw = $outcome.threw
                    failure_stage = $outcome.result.failure_stage
                    rollback_performed = $outcome.result.rollback_performed
                    rollback_errors = @($outcome.result.rollback_errors)
                    task_state = $outcome.task_state
                    process_count = $outcome.process_count
                    control_hash = Get-Sha256File $outcome.scenario.control
                    expected_hash = $outcome.scenario.old_hash
                } | ConvertTo-Json -Compress))
        }
        Assert-MaintenanceTriplet `
            $outcome.scenario.control $outcome.scenario.manifest $outcome.scenario.state `
            $outcome.scenario.config.contract $outcome.scenario.config_hash
        $verifiedRollbacks++
    }

    $successRoot = Join-Path $root 'success'
    $null = New-Item -ItemType Directory -Path $successRoot
    $success = Invoke-Scenario $successRoot $null
    if ($success.threw -or $success.task_state -cne 'Running' -or
        $success.process_count -ne 1 -or
        (Get-Sha256File $success.scenario.control) -cne $success.scenario.new_hash) {
        throw 'Successful transaction did not commit'
    }
    Assert-MaintenanceTriplet `
        $success.scenario.control $success.scenario.manifest $success.scenario.state `
        $success.scenario.config.contract $success.scenario.config_hash

    $failClosedRoot = Join-Path $root 'restore-failure'
    $null = New-Item -ItemType Directory -Path $failClosedRoot
    $failClosed = Invoke-Scenario $failClosedRoot 'manifest_replace' -FailRestore
    if (-not $failClosed.threw -or $failClosed.result.rollback_performed -or
        $failClosed.task_state -cne 'Ready' -or $failClosed.process_count -ne 0 -or
        $failClosed.run_count -ne 0 -or
        -not (@($failClosed.result.rollback_errors) -match '^manifest_restore:') -or
        -not (@($failClosed.result.rollback_errors) -match '^triplet_verify:')) {
        throw 'Incomplete rollback did not fail closed'
    }

    $restartFailureRoot = Join-Path $root 'rollback-restart-failure'
    $null = New-Item -ItemType Directory -Path $restartFailureRoot
    $restartFailure = New-Scenario $restartFailureRoot
    $restartResult = [ordered]@{
        failure_stage = $null
        error_type = $null
        rollback_errors = @()
        rollback_performed = $false
    }
    $script:failureStages = @('manifest_replace', 'rollback_restart')
    $script:taskState = 'Running'
    $script:processCount = 1
    $script:runCount = 0
    try {
        Invoke-MaintenanceTransaction `
            $restartFailure.config $restartFailure.control $restartFailure.manifest `
            $restartFailure.state $restartFailure.temporary_control `
            $restartFailure.backup_control $restartFailure.temporary_manifest `
            $restartFailure.backup_manifest $restartFailure.next_state `
            $restartFailure.new_hash $restartFailure.config_hash $restartResult
        throw 'Injected transaction unexpectedly succeeded'
    } catch { }
    if ($restartResult.rollback_performed -or $script:taskState -cne 'Ready' -or
        $script:processCount -ne 0 -or $script:runCount -ne 1 -or
        -not (@($restartResult.rollback_errors) -match '^control_restart:')) {
        throw 'Failed rollback restart did not return to a stopped state'
    }
    Assert-MaintenanceTriplet `
        $restartFailure.control $restartFailure.manifest $restartFailure.state `
        $restartFailure.config.contract $restartFailure.config_hash

    [ordered]@{
        successful_transaction = 'passed'
        injected_phases = $verifiedRollbacks
        verified_rollbacks = $verifiedRollbacks
        incomplete_rollbacks_stopped = 2
    } | ConvertTo-Json -Compress
} finally {
    if (Test-Path -LiteralPath $root -PathType Container) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
