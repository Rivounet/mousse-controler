$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'NativeHogpPnp.ps1')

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
Assert-Test ($result.native_hid_present_healthy -and $result.services.hid.Count -eq 1 -and
    $result.services.battery.Count -eq 1 -and $result.services.device_information.Count -eq 1) 'native correlated inventory'
$json = $result | ConvertTo-Json -Depth 9 -Compress
Assert-Test ($json -notmatch '001122334455|SYNTHETIC|BTHLEDEVICE|10000000-0000') 'no raw PnP identity'
$result = ConvertTo-NativeHogpPnpEvidence @($endpoint,$hid) '' (Get-QualificationIdentityHash '001122334455')
Assert-Test $result.native_hid_present_healthy 'trusted address-hash correlation'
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

$sources = @('TargetHogpQualification.cs','NativeHogpPnp.ps1','Verify-NativeHogpTarget.ps1')
$code = ($sources | ForEach-Object { Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot $_) }) -join "`n"
Assert-Test ($code -notmatch '\b(MaintainConnection|GattSession|UnpairAsync|GetGattServices\w*|SendInput|FromIdAsync)\b') 'no application GATT connection, input or unpair entry point'
Assert-Test ([regex]::Matches($code,'\.PairAsync\(').Count -eq 1 -and
    $code.Contains('PairAsync(DevicePairingProtectionLevel.Encryption)')) 'one standard encrypted pairing entry point'
'PASS: PnP correlation, health, ambiguity, redaction, and static native-only contract'
