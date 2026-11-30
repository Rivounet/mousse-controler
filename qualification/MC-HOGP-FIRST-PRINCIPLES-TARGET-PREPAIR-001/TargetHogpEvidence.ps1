Set-StrictMode -Version Latest

function ConvertTo-SafeTargetDiagnostic {
    param([Parameter(Mandatory)]$Value)

    $safe = [ordered]@{}
    $hashFields = @('paired_aep_sha256', 'container_sha256', 'peer_address_sha256')
    $booleanFields = @(
        'pair_attempted', 'application_gatt_connection_requested',
        'application_gatt_connection_persistent', 'application_gatt_connection_released',
        'mouse_effect_observed', 'bond_paired', 'link_connected', 'aep_present',
        'gatt_pnp_id_valid', 'gatt_shape_verified'
    )
    $integerFields = @(
        'session', 'gatt_hid_service_count', 'gatt_battery_service_count',
        'gatt_device_information_service_count', 'gatt_pnp_id_characteristic_count'
    )
    $textFields = @(
        'schema', 'status', 'target', 'mode', 'bond_protection',
        'gatt_services_status', 'error_code'
    )

    foreach ($field in $hashFields) {
        if ($Value.PSObject.Properties.Name -cnotcontains $field) { continue }
        $item = $Value.$field
        if ($null -ne $item -and
            ($item -isnot [string] -or $item -cnotmatch '^[A-F0-9]{64}$')) {
            throw "unsafe target diagnostic hash: $field"
        }
        $safe[$field] = if ($null -eq $item) { $null } else { [string]$item }
    }
    foreach ($field in $booleanFields) {
        if ($Value.PSObject.Properties.Name -cnotcontains $field) { continue }
        $item = $Value.$field
        if ($null -ne $item -and $item -isnot [bool]) {
            throw "unsafe target diagnostic boolean: $field"
        }
        $safe[$field] = $item
    }
    foreach ($field in $integerFields) {
        if ($Value.PSObject.Properties.Name -cnotcontains $field) { continue }
        $item = $Value.$field
        if ($null -eq $item) { throw "missing target diagnostic integer: $field" }
        $typeCode = [Type]::GetTypeCode($item.GetType())
        if ($typeCode -notin @(
            [TypeCode]::SByte, [TypeCode]::Byte, [TypeCode]::Int16, [TypeCode]::UInt16,
            [TypeCode]::Int32, [TypeCode]::UInt32, [TypeCode]::Int64, [TypeCode]::UInt64
        )) { throw "unsafe target diagnostic integer: $field" }
        $number = [Int64]$item
        $maximum = if ($field -ceq 'session') { [Int64][UInt32]::MaxValue } else { [Int64]64 }
        if ($number -lt 0 -or $number -gt $maximum) {
            throw "out-of-range target diagnostic integer: $field"
        }
        $safe[$field] = $number
    }
    foreach ($field in $textFields) {
        if ($Value.PSObject.Properties.Name -cnotcontains $field) { continue }
        $item = $Value.$field
        if ($null -ne $item -and
            ($item -isnot [string] -or $item -cnotmatch '^[A-Za-z0-9_-]{1,80}$')) {
            throw "unsafe target diagnostic text: $field"
        }
        $safe[$field] = if ($null -eq $item) { $null } else { [string]$item }
    }
    if ($Value.PSObject.Properties.Name -ccontains 'pairing_task_gate') {
        $gate = $Value.pairing_task_gate
        if ($null -eq $gate -or $gate.exists -isnot [bool] -or
            $gate.task_enabled -isnot [bool] -or $gate.verdict -isnot [string]) {
            throw 'unsafe target diagnostic pairing task gate'
        }
        $triggerCode = [Type]::GetTypeCode($gate.enabled_trigger_count.GetType())
        if ($triggerCode -notin @(
            [TypeCode]::SByte, [TypeCode]::Byte, [TypeCode]::Int16, [TypeCode]::UInt16,
            [TypeCode]::Int32, [TypeCode]::UInt32, [TypeCode]::Int64, [TypeCode]::UInt64
        )) { throw 'unsafe target diagnostic trigger count' }
        $triggerCount = [Int64]$gate.enabled_trigger_count
        if ($triggerCount -lt 0 -or $triggerCount -gt 64 -or
            $gate.verdict -cnotin @('BLOCKED', 'ALLOWED', 'CLEAR')) {
            throw 'unsafe target diagnostic pairing task gate'
        }
        $safe.pairing_task_gate = [ordered]@{
            exists = $gate.exists
            task_enabled = $gate.task_enabled
            enabled_trigger_count = $triggerCount
            verdict = [string]$gate.verdict
        }
    }
    [pscustomobject]$safe
}
