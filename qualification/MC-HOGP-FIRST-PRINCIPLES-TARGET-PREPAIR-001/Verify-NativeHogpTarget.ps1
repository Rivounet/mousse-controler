[CmdletBinding()]
param([string]$PairedAepSha256)

$ErrorActionPreference = 'Stop'
try {
    if ($env:COMPUTERNAME -cne 'DESKTOP-NPIHO8K') { throw 'wrong_host' }
    if ($PairedAepSha256 -cnotmatch '^[0-9A-F]{64}$') { throw 'invalid_identity' }
    $root = Join-Path $PSScriptRoot '..\..'
    $tool = Join-Path $root 'out\MC-HOGP-FIRST-PRINCIPLES-TARGET-PREPAIR-001\TargetHogpQualification.exe'
    $raw = & $tool --verify $PairedAepSha256 2>$null
    $code = $LASTEXITCODE
    $bond = $raw | ConvertFrom-Json
    if ($code -ne 0 -or $bond.schema -cne 'native-hogp-target-qualification-v1' -or
        $bond.target -cne 'DESKTOP-NPIHO8K' -or $bond.mode -cne 'verify' -or $bond.status -cne 'bond_verified' -or
        $bond.bond_paired -ne $true -or $bond.paired_aep_sha256 -cne $PairedAepSha256 -or
        $bond.bond_protection -cnotin @('Encryption', 'EncryptionAndAuthentication')) { throw 'bond_not_verified' }
    foreach ($hash in @($bond.container_sha256, $bond.peer_address_sha256)) {
        if ($null -ne $hash -and $hash -cnotmatch '^[0-9A-F]{64}$') { throw 'invalid_correlation_hash' }
    }
    . (Join-Path $PSScriptRoot 'NativeHogpPnp.ps1')
    $pnp = Get-NativeHogpPnpEvidence $bond.container_sha256 $bond.peer_address_sha256
    [ordered]@{
        schema = 'native-hogp-target-pnp-verification-v1'
        status = if ($pnp.native_hid_present_healthy) { 'native_hid_verified' } else { 'native_hid_unverified' }
        paired_aep_sha256 = $PairedAepSha256; bond_paired = $true; bond_protection = $bond.bond_protection
        aep_present = $bond.aep_present; link_connected = $bond.link_connected
        pnp = $pnp; application_gatt_connection_requested = $false; mouse_effect_observed = $false
    } | ConvertTo-Json -Depth 9 -Compress
    if (!$pnp.native_hid_present_healthy) { exit 1 }
} catch {
    @{schema='native-hogp-target-pnp-verification-v1';status='blocked';error_code='bond_or_pnp_unverified'} |
        ConvertTo-Json -Compress
    exit 1
}
