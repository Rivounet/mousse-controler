$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'NativeHogpPnp.ps1')
. (Join-Path $PSScriptRoot 'TargetHogpEvidence.ps1')

function Assert-Test([bool]$Condition, [string]$Label) {
    if (!$Condition) { throw "Failed: $Label" }
}

$container = [Guid]'10000000-0000-0000-0000-000000000001'
$other = [Guid]'20000000-0000-0000-0000-000000000002'
$parent = 'BTHLE\DEV_001122334455\SYNTHETIC'
function Node($name, $class, $id, $parentId, $status, $problem) {
    [pscustomobject]@{
        InstanceId = $name; Class = $class; ContainerId = $id; Parent = $parentId
        Status = $status; ProblemCode = $problem
        DriverProvider = 'Microsoft'; DriverInf = 'hidbthle.inf'; Service = 'mshidumdf'
    }
}
$endpoint = Node $parent 'Bluetooth' $container '' 'OK' 0
$hid = Node 'BTHLEDEVICE\{00001812-0000-1000-8000-00805F9B34FB}_HID' 'HIDClass' $container $parent 'OK' 0
$battery = Node 'BTHLEDEVICE\{0000180F-0000-1000-8000-00805F9B34FB}_BATT' 'Bluetooth' $container '' 'OK' 0
$dis = Node 'BTHLEDEVICE\{0000180A-0000-1000-8000-00805F9B34FB}_DIS' 'Bluetooth' $other $parent 'OK' 0
$unrelated = Node 'BTHLEDEVICE\{00001812-0000-1000-8000-00805F9B34FB}_OTHER' 'HIDClass' $other '' 'OK' 0
$digest = Get-QualificationContainerHash $container
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid,$battery,$dis,$unrelated) $digest ''
Assert-Test ($result.native_hogp_present_healthy -and $result.native_hid_present_healthy -and
    $result.services.hid.Count -eq 1 -and
    $result.services.battery.Count -eq 1 -and $result.services.device_information.Count -eq 1) 'native correlated inventory'
$json = $result | ConvertTo-Json -Depth 9 -Compress
Assert-Test ($json -notmatch '001122334455|SYNTHETIC|BTHLEDEVICE|10000000-0000') 'no raw PnP identity'
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid) '' (Get-QualificationIdentityHash '001122334455')
Assert-Test ($result.native_hid_present_healthy -and !$result.native_hogp_present_healthy) 'incomplete shape fails full gate'
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid,$dis) $digest ''
Assert-Test (!$result.native_hogp_present_healthy) 'missing Battery fails full gate'
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid,$battery) $digest ''
Assert-Test (!$result.native_hogp_present_healthy) 'missing Device Information fails full gate'
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid) '' ''
Assert-Test ($result.endpoint_match_count -eq 0 -and !$result.native_hid_present_healthy) 'missing correlation fails closed'
$duplicate = Node 'BTHLE\DEV_001122334455\DUPLICATE' 'Bluetooth' $container '' 'OK' 0
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$duplicate,$hid) $digest ''
Assert-Test ($result.endpoint_match_count -eq 2 -and !$result.native_hid_present_healthy) 'ambiguous endpoint fails closed'
$hid.ProblemCode = 43
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid) $digest ''
Assert-Test (!$result.native_hid_present_healthy) 'unhealthy HID fails closed'
$hid.ProblemCode = 0
$hid.DriverProvider = 'Synthetic'
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid) $digest ''
Assert-Test (!$result.native_hid_present_healthy) 'unexpected HID driver fails closed'
$hid.DriverProvider = 'Microsoft'
$battery.ProblemCode = 43
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid,$battery,$dis) $digest ''
Assert-Test (!$result.native_hogp_present_healthy) 'unhealthy Battery fails full gate'
$battery.ProblemCode = 0
$dis.ProblemCode = 43
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid,$battery,$dis) $digest ''
Assert-Test (!$result.native_hogp_present_healthy) 'unhealthy Device Information fails full gate'
$dis.ProblemCode = 0

$safeDiagnostic = ConvertTo-SafeTargetDiagnostic ([pscustomobject]@{
    schema = 'native-hogp-target-qualification-v1'
    status = 'blocked'
    target = 'DESKTOP-NPIHO8K'
    mode = 'verify'
    session = [Int64]65
    pair_attempted = $false
    application_gatt_connection_requested = $true
    application_gatt_connection_persistent = $false
    application_gatt_connection_released = $true
    mouse_effect_observed = $false
    paired_aep_sha256 = ('A' * 64)
    gatt_hid_service_count = [Int64]1
    gatt_battery_service_count = [Int64]1
    gatt_device_information_service_count = [Int64]0
    gatt_pnp_id_characteristic_count = [Int64]0
    error_code = 'gatt_required_service_shape_unverified'
    ignored_untrusted_field = 'not published'
})
Assert-Test ($safeDiagnostic.session -is [Int64] -and $safeDiagnostic.session -eq 65 -and
    $safeDiagnostic.gatt_hid_service_count -eq 1 -and
    $safeDiagnostic.application_gatt_connection_released -eq $true -and
    $safeDiagnostic.PSObject.Properties.Name -cnotcontains 'ignored_untrusted_field') `
    'safe diagnostic preserves Int64 evidence and drops unknown fields'
$unsafeDiagnosticRejected = $false
try {
    ConvertTo-SafeTargetDiagnostic ([pscustomobject]@{ session = [double]1 }) | Out-Null
} catch { $unsafeDiagnosticRejected = $true }
Assert-Test $unsafeDiagnosticRejected 'safe diagnostic rejects non-integral numeric types'
$unsafeScalarCases = @(
    [pscustomobject]@{ status = [Int64]1 },
    [pscustomobject]@{ error_code = $true },
    [pscustomobject]@{ paired_aep_sha256 = @(('A' * 64)) },
    [pscustomobject]@{ container_sha256 = [pscustomobject]@{ value = ('A' * 64) } },
    [pscustomobject]@{
        pairing_task_gate = [pscustomobject]@{
            exists = $true; task_enabled = $false
            enabled_trigger_count = [Int64]1; verdict = @('BLOCKED')
        }
    }
)
foreach ($unsafe in $unsafeScalarCases) {
    $rejected = $false
    try { ConvertTo-SafeTargetDiagnostic $unsafe | Out-Null } catch { $rejected = $true }
    Assert-Test $rejected 'safe diagnostic rejects non-string text and hash values'
}

$sources = @(
    'TargetHogpQualification.cs', 'NativeHogpPnp.ps1',
    'TargetHogpEvidence.ps1', 'Verify-NativeHogpTarget.ps1'
)
$code = ($sources | ForEach-Object { Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot $_) }) -join "`n"
Assert-Test ($code -notmatch '\b(MaintainConnection|GattSession|UnpairAsync|SendInput)\b') 'no persistent GATT session, input or unpair entry point'
Assert-Test ([regex]::Matches($code,'BluetoothLEDevice\.FromIdAsync').Count -eq 1 -and
    [regex]::Matches($code,'GetGattServicesAsync').Count -eq 1 -and
    $code.Contains('application_gatt_connection_released') -and $code.Contains('DisposeServices(discovery)') -and
    $code.Contains('Task.WhenAny') -and $code.Contains('operation.Cancel') -and
    $code.Contains('WaitTask')) 'one bounded transient GATT verifier'
Assert-Test ($code.Contains('00002a50-0000-1000-8000-00805f9b34fb') -and
    $code.Contains('gatt_pnp_id_characteristic_count') -and $code.Contains('IsValidPnpId')) 'PnP ID is a mandatory measured gate'
Assert-Test ($code.Contains('gatt_pnp_id_valid') -and $code -notmatch 'gatt_pnp_id_(sha256|vendor_source)') 'PnP ID proof is non-identifying'
$verifyStart = $code.IndexOf('if (mode == "verify")')
$verifyGatt = $code.IndexOf('VerifyGattShape(endpoint, report);', $verifyStart)
$verifyGuard = $code.LastIndexOf('RequireNoCompetingClient();', $verifyGatt)
Assert-Test ($verifyGuard -gt $code.IndexOf('SelectBond(args[1])', $verifyStart) -and
    $verifyGuard -lt $verifyGatt) 'verify rechecks exclusivity immediately before transient GATT'
$pairStart = $code.IndexOf('private static void Pair(')
$pairAsync = $code.IndexOf('PairAsync(DevicePairingProtectionLevel.Encryption)', $pairStart)
$pairGuard = $code.LastIndexOf('RequireNoCompetingClient();', $pairAsync)
Assert-Test ($pairGuard -gt $code.LastIndexOf('ExactBonds()', $pairAsync) -and
    $pairGuard -lt $pairAsync) 'pair rechecks exclusivity after the final bond inventory'
Assert-Test ($code.Contains("error_code -cmatch '^[a-z0-9_]{1,64}$'") -and
    $code.Contains("failureCode = [string]`$bond.error_code")) 'authoritative safe failure code is preserved'
Assert-Test ($code.Contains('PersistentControlTask') -and
    $code.Contains('persistent_competing_control_task')) 'persistent competing task blocks pairing'
Assert-Test ($code.Contains('--inspect-pairing-task') -and $code.Contains('pairing_task_gate') -and
    $code.IndexOf('if (mode == "inspect_pairing_task")') -lt
    $code.IndexOf('BluetoothAdapter.GetDefaultAsync')) 'read-only task inspection precedes every Bluetooth access'
Assert-Test ($code.Contains('if (exists)') -and !$code.Contains('if (exists && enabled)')) 'disabled task still inventories retained triggers'
Assert-Test ([regex]::Matches($code,'\.PairAsync\(').Count -eq 1 -and
    $code.Contains('PairAsync(DevicePairingProtectionLevel.Encryption)')) 'one standard encrypted pairing entry point'
'PASS: full HOGP PnP shape, transient GATT PnP ID, persistent-task gate, redaction, and native ownership'
