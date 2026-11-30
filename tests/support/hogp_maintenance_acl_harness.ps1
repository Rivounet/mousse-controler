Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$manager = Join-Path $PSScriptRoot '../../scripts/target/Manage-HogpMaintenanceAgent.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $manager, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -ne 0) { throw 'Maintenance manager has parse errors' }

# Load only the pure ACL functions. The CLI and Task Scheduler calls are never executed.
foreach ($name in @('Get-ExpectedMaintenanceTaskSddl',
        'Get-CanonicalMaintenanceTaskAccessMask',
        'Assert-MaintenanceTaskSecurityDescriptor')) {
    $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq $name
    }, $false)
    if ($null -eq $definition) { throw "Missing ACL function: $name" }
    . ([scriptblock]::Create($definition.Extent.Text))
}

$userSid = 'S-1-5-21-1000-2000-3000-1001'
$userAce = "(A;;GRGX;;;$userSid)"
$systemAce = '(A;;FA;;;SY)'
$adminAce = '(A;;FA;;;BA)'
$exact = "O:BAG:SYD:P$systemAce$adminAce$userAce"
$evidence = [ordered]@{}
Assert-MaintenanceTaskSecurityDescriptor $exact $userSid
$evidence.exact = 'accepted'
Assert-MaintenanceTaskSecurityDescriptor "O:BAG:SYD:P$userAce$adminAce$systemAce" $userSid
$evidence.reordered_allow_aces = 'accepted'
$mappedUserAce = "(A;;0x1200a9;;;$userSid)"
Assert-MaintenanceTaskSecurityDescriptor `
    $exact.Replace($userAce, $mappedUserAce) $userSid
$evidence.task_scheduler_mapped = 'accepted'

$invalid = [ordered]@{
    duplicate_principal = "$exact(A;;FR;;;$userSid)"
    dangerous_user_mask = $exact.Replace($userAce, "(A;;GRGWGX;;;$userSid)")
    wrong_owner = $exact.Replace('O:BA', 'O:SY')
    wrong_group = $exact.Replace('G:SY', 'G:BA')
    unprotected_dacl = $exact.Replace('D:P', 'D:')
    missing_system = $exact.Replace($systemAce, '')
    wrong_sid = $exact.Replace($userSid, 'S-1-5-21-1000-2000-3000-1002')
    wrong_ace_type = $exact.Replace($userAce, "(D;;GRGX;;;$userSid)")
    wrong_ace_flags = $exact.Replace($userAce, "(A;CI;GRGX;;;$userSid)")
    non_common_ace = $exact.Replace(
        $userAce, "(OA;;GRGX;32d08479-57e5-4e01-8636-0d648159e3e2;;$userSid)")
    callback_ace = $exact.Replace(
        $userAce, ('(XA;;GRGX;;;{0};(@User.department == "Engineering"))' -f $userSid))
    duplicate_without_admin = $exact.Replace($adminAce, $userAce)
}
foreach ($case in $invalid.GetEnumerator()) {
    # A malformed fixture must fail here, not count as a validator rejection.
    $null = [Security.AccessControl.RawSecurityDescriptor]::new($case.Value)
    try {
        Assert-MaintenanceTaskSecurityDescriptor $case.Value $userSid
    } catch {
        if ($_.Exception.Message -notlike 'Maintenance task *') { throw }
        $evidence[$case.Key] = 'rejected'
        continue
    }
    throw "Unexpectedly accepted ACL case: $($case.Key)"
}

$evidence | ConvertTo-Json -Compress
