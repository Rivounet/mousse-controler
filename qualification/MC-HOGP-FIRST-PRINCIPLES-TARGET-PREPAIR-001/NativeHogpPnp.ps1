function Get-QualificationIdentityHash([string]$Value) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Value))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Get-QualificationContainerHash($Value) {
    $id = [Guid]::Empty
    if ([Guid]::TryParse([string]$Value, [ref]$id) -and $id -ne [Guid]::Empty) {
        Get-QualificationIdentityHash $id.ToString('D').ToUpperInvariant()
    }
}

function ConvertTo-NativeHogpPnpEvidence {
    param([array]$Nodes, [string]$ContainerSha256, [string]$PeerAddressSha256)

    $endpoints = @(foreach ($node in $Nodes) {
        if ($node.Class -ne 'Bluetooth' -or
            $node.InstanceId -notmatch '^BTHLE\\DEV_([0-9A-F]{12})(?:\\|$)') { continue }
        $addressHash = Get-QualificationIdentityHash $Matches[1].ToUpperInvariant()
        $containerHash = Get-QualificationContainerHash $node.ContainerId
        if (($PeerAddressSha256 -and $addressHash -ceq $PeerAddressSha256) -or
            ($ContainerSha256 -and $containerHash -ceq $ContainerSha256)) { $node }
    })
    $evidence = [ordered]@{
        source = 'windows_pnp_inventory'
        endpoint_match_count = $endpoints.Count
        endpoint_instance_id_sha256 = $null
        native_hid_present_healthy = $false
        native_hogp_present_healthy = $false
        services = [ordered]@{ hid = @(); battery = @(); device_information = @() }
    }
    if ($endpoints.Count -ne 1) { return $evidence }
    $endpoint = $endpoints[0]
    $evidence.endpoint_instance_id_sha256 = Get-QualificationIdentityHash $endpoint.InstanceId
    $peerContainer = Get-QualificationContainerHash $endpoint.ContainerId
    foreach ($node in $Nodes) {
        if ($node.InstanceId -notmatch '^BTHLEDEVICE\\\{0000(1812|180F|180A)-0000-1000-8000-00805F9B34FB\}(?:_|\\|$)') { continue }
        $service = switch ($Matches[1].ToUpperInvariant()) {
            '1812' { 'hid' } '180F' { 'battery' } '180A' { 'device_information' }
        }
        $container = Get-QualificationContainerHash $node.ContainerId
        if ($node.Parent -ine $endpoint.InstanceId -and
            (!$peerContainer -or $container -cne $peerContainer)) { continue }
        $evidence.services[$service] += [ordered]@{
            instance_id_sha256 = Get-QualificationIdentityHash $node.InstanceId
            status_ok = ($node.Status -eq 'OK')
            problem_code_zero = ($null -ne $node.ProblemCode -and $node.ProblemCode -eq 0)
            hid_class = ($node.Class -eq 'HIDClass')
            microsoft_driver = ($node.DriverProvider -eq 'Microsoft')
            native_le_hid_inf = ($node.DriverInf -eq 'hidbthle.inf')
            native_hid_service = ($node.Service -eq 'mshidumdf')
        }
    }
    if ($endpoint.Status -eq 'OK' -and $null -ne $endpoint.ProblemCode -and
        $endpoint.ProblemCode -eq 0 -and $evidence.services.hid.Count -eq 1) {
        $hid = $evidence.services.hid[0]
        $evidence.native_hid_present_healthy = $hid.status_ok -and $hid.problem_code_zero -and
            $hid.hid_class -and $hid.microsoft_driver -and $hid.native_le_hid_inf -and $hid.native_hid_service
        if ($evidence.native_hid_present_healthy -and $evidence.services.battery.Count -eq 1 -and
            $evidence.services.device_information.Count -eq 1) {
            $battery = $evidence.services.battery[0]
            $information = $evidence.services.device_information[0]
            $evidence.native_hogp_present_healthy = $battery.status_ok -and
                $battery.problem_code_zero -and $information.status_ok -and $information.problem_code_zero
        }
    }
    return $evidence
}

function Get-NativeHogpPnpEvidence([string]$ContainerSha256, [string]$PeerAddressSha256) {
    $properties = @(
        'ContainerId','Parent','ProblemCode','DriverProvider','DriverInfPath','Service'
    ) | ForEach-Object { "DEVPKEY_Device_$_" }
    $nodes = @(foreach ($device in Get-PnpDevice -PresentOnly -ErrorAction Stop) {
        if ($device.InstanceId -notmatch '^BTHLE\\DEV_|^BTHLEDEVICE\\') { continue }
        $values = @{}
        foreach ($property in Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName $properties -ErrorAction SilentlyContinue) {
            $values[$property.KeyName] = $property.Data
        }
        [pscustomobject]@{
            InstanceId = $device.InstanceId; Class = $device.Class; Status = $device.Status
            ContainerId = $values['DEVPKEY_Device_ContainerId']; Parent = $values['DEVPKEY_Device_Parent']
            ProblemCode = $values['DEVPKEY_Device_ProblemCode']
            DriverProvider = $values['DEVPKEY_Device_DriverProvider']
            DriverInf = $values['DEVPKEY_Device_DriverInfPath']; Service = $values['DEVPKEY_Device_Service']
        }
    })
    ConvertTo-NativeHogpPnpEvidence -Nodes $nodes -ContainerSha256 $ContainerSha256 -PeerAddressSha256 $PeerAddressSha256
}
