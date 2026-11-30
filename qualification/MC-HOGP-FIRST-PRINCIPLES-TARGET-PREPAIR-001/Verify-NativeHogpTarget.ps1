[CmdletBinding()]
param([string]$PairedAepSha256)

$ErrorActionPreference = 'Stop'
$failureCode = 'bond_or_pnp_unverified'
$targetDiagnostic = $null
try {
    if ($env:COMPUTERNAME -cne 'DESKTOP-NPIHO8K') { throw 'wrong_host' }
    if ($PairedAepSha256 -cnotmatch '^[0-9A-F]{64}$') { throw 'invalid_identity' }
    $root = Join-Path $PSScriptRoot '..\..'
    $tool = Join-Path $root 'out\MC-HOGP-FIRST-PRINCIPLES-TARGET-PREPAIR-001\TargetHogpQualification.exe'
    $raw = & $tool --verify $PairedAepSha256 2>$null
    $code = $LASTEXITCODE
    $bond = $raw | ConvertFrom-Json
    . (Join-Path $PSScriptRoot 'TargetHogpEvidence.ps1')
    $targetDiagnostic = ConvertTo-SafeTargetDiagnostic $bond
    if ($code -ne 0) {
        if ($bond.error_code -is [string] -and
            $bond.error_code -cmatch '^[a-z0-9_]{1,64}$') {
            $failureCode = [string]$bond.error_code
        }
        throw 'target_verifier_failed'
    }
    if ($bond.schema -cne 'native-hogp-target-qualification-v1' -or
        $bond.target -cne 'DESKTOP-NPIHO8K' -or $bond.mode -cne 'verify' -or
        $bond.status -cne 'bond_and_gatt_verified' -or
        $bond.bond_paired -ne $true -or $bond.paired_aep_sha256 -cne $PairedAepSha256 -or
        $bond.bond_protection -cnotin @('Encryption', 'EncryptionAndAuthentication')) { throw 'bond_not_verified' }
    if ($bond.gatt_shape_verified -ne $true -or $bond.gatt_hid_service_count -ne 1 -or
        $bond.gatt_battery_service_count -ne 1 -or $bond.gatt_device_information_service_count -ne 1 -or
        $bond.gatt_pnp_id_characteristic_count -ne 1 -or
        $bond.gatt_pnp_id_valid -ne $true -or
        $bond.application_gatt_connection_requested -ne $true -or
        $bond.application_gatt_connection_persistent -ne $false -or
        $bond.application_gatt_connection_released -ne $true) { throw 'gatt_shape_not_verified' }
    foreach ($hash in @($bond.container_sha256, $bond.peer_address_sha256)) {
        if ($null -ne $hash -and $hash -cnotmatch '^[0-9A-F]{64}$') { throw 'invalid_correlation_hash' }
    }
    . (Join-Path $PSScriptRoot 'NativeHogpPnp.ps1')
    $pnp = Get-NativeHogpPnpEvidence $bond.container_sha256 $bond.peer_address_sha256
    [ordered]@{
        schema = 'native-hogp-target-pnp-verification-v1'
        status = if ($pnp.native_hogp_present_healthy) { 'native_hogp_verified' } else { 'native_hogp_unverified' }
        paired_aep_sha256 = $PairedAepSha256; bond_paired = $true; bond_protection = $bond.bond_protection
        aep_present = $bond.aep_present; link_connected = $bond.link_connected
        gatt_shape_verified = $true; gatt_pnp_id_valid = $true
        pnp = $pnp; application_gatt_connection_requested = $true
        application_gatt_connection_persistent = $false
        application_gatt_connection_released = $true; mouse_effect_observed = $false
    } | ConvertTo-Json -Depth 9 -Compress
    if (!$pnp.native_hogp_present_healthy) { exit 1 }
} catch {
    $blocked = [ordered]@{
        schema = 'native-hogp-target-pnp-verification-v1'
        status = 'blocked'
        error_code = $failureCode
    }
    if ($null -ne $targetDiagnostic) { $blocked.target_diagnostic = $targetDiagnostic }
    $blocked | ConvertTo-Json -Depth 6 -Compress
    exit 1
}
