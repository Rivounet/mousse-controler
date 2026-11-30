[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RegistryPath,
    [Parameter(Mandatory)][string]$Alias,
    [Parameter(Mandatory)][string]$ExpectedRole,
    [string]$ObservedComputerName,
    [ValidateSet('codex', 'delegation', 'desktop_commander')]
    [string]$RequiredChannel = 'codex',
    [ValidateRange(1, 3600)][int]$MaxChannelAgeSeconds = 300
)

$ErrorActionPreference = 'Stop'

function ConvertTo-NormalizedHostKey {
    param([Parameter(Mandatory)][string]$Value)

    $normalized = $Value.Trim().Normalize([Text.NormalizationForm]::FormKC)
    foreach ($dash in @([char]0x2010, [char]0x2011, [char]0x2012,
            [char]0x2013, [char]0x2014, [char]0x2212)) {
        $normalized = $normalized.Replace($dash, [char]'-')
    }
    if (-not $normalized -or $normalized.Length -gt 128 -or
        $normalized -match '[\x00-\x1f\x7f]') {
        throw "Host identifier is empty or invalid: $Value"
    }
    return $normalized.ToUpperInvariant()
}

$registryFile = [IO.Path]::GetFullPath($RegistryPath)
if (-not (Test-Path -LiteralPath $registryFile -PathType Leaf)) {
    throw "Host registry is missing: $registryFile"
}
$registry = Get-Content -Raw -LiteralPath $registryFile | ConvertFrom-Json
if ($registry.schema -cne 'mousse-qualification-host-registry-v1' -or
    @($registry.hosts).Count -lt 1) {
    throw 'Host registry schema is invalid'
}

$seenKeys = @{}
$seenCanonicalIds = @{}
$seenComputerNames = @{}
$seenActiveChannelIds = @{}
foreach ($hostEntry in @($registry.hosts)) {
    $keys = @($hostEntry.PSObject.Properties.Name | Sort-Object)
    $expectedKeys = @(
        'canonical_id', 'aliases', 'expected_computer_name', 'roles', 'channels'
    ) | Sort-Object
    if (($keys -join "`n") -cne ($expectedKeys -join "`n") -or
        [string]$hostEntry.canonical_id -notmatch '^[a-z0-9][a-z0-9-]{2,63}$' -or
        [string]$hostEntry.expected_computer_name -notmatch '^[A-Za-z0-9-]{1,63}$' -or
        @($hostEntry.aliases).Count -lt 1 -or @($hostEntry.roles).Count -lt 1) {
        throw 'Host registry entry is invalid'
    }

    $canonicalKey = ConvertTo-NormalizedHostKey ([string]$hostEntry.canonical_id)
    $computerKey = ConvertTo-NormalizedHostKey ([string]$hostEntry.expected_computer_name)
    if ($seenCanonicalIds.ContainsKey($canonicalKey)) {
        throw "Canonical host id is ambiguous: $($hostEntry.canonical_id)"
    }
    if ($seenComputerNames.ContainsKey($computerKey)) {
        throw "Expected computer name is ambiguous: $($hostEntry.expected_computer_name)"
    }
    $seenCanonicalIds[$canonicalKey] = $true
    $seenComputerNames[$computerKey] = $true

    $entryKeys = @(
        [string]$hostEntry.canonical_id
        [string]$hostEntry.expected_computer_name
        @($hostEntry.aliases)
    )
    $seenEntryKeys = @{}
    foreach ($entryKey in $entryKeys) {
        $normalized = ConvertTo-NormalizedHostKey ([string]$entryKey)
        if ($seenEntryKeys.ContainsKey($normalized)) { continue }
        $seenEntryKeys[$normalized] = $true
        if ($seenKeys.ContainsKey($normalized)) {
            throw "Host alias is ambiguous: $entryKey"
        }
        $seenKeys[$normalized] = $hostEntry
    }

    foreach ($channelProperty in @($hostEntry.channels.PSObject.Properties)) {
        if ($channelProperty.Name -notin @('codex', 'delegation', 'desktop_commander')) {
            throw "Unknown host channel: $($channelProperty.Name)"
        }
        $candidateChannel = $channelProperty.Value
        $candidateStatus = [string]$candidateChannel.status
        $candidateId = [string]$candidateChannel.id
        if ($candidateStatus -notin @('connected', 'online', 'offline') -or
            $candidateId -notmatch '^\S+$') {
            throw "Host channel '$($channelProperty.Name)' is invalid"
        }
        if ($candidateStatus -in @('connected', 'online')) {
            $activeIdKey = (ConvertTo-NormalizedHostKey $candidateId)
            $activeIdKey = "$($channelProperty.Name):$activeIdKey"
            if ($seenActiveChannelIds.ContainsKey($activeIdKey)) {
                throw "Active host channel id is ambiguous: $candidateId"
            }
            $seenActiveChannelIds[$activeIdKey] = $true
        }
    }
}

$lookup = ConvertTo-NormalizedHostKey $Alias
if (-not $seenKeys.ContainsKey($lookup)) { throw "Unknown host alias: $Alias" }
$selected = $seenKeys[$lookup]
if ($ExpectedRole -cnotin @($selected.roles)) {
    throw "Host alias '$Alias' is not authorized for role '$ExpectedRole'"
}
if ($ObservedComputerName -and
    -not $ObservedComputerName.Equals(
        [string]$selected.expected_computer_name,
        [StringComparison]::OrdinalIgnoreCase)) {
    throw "Host identity mismatch for '$Alias'"
}
$channel = $selected.channels.PSObject.Properties[$RequiredChannel].Value
if (-not $channel -or [string]$channel.id -notmatch '^\S+$' -or
    [string]$channel.status -notin @('connected', 'online')) {
    throw "Required channel '$RequiredChannel' is unavailable for '$Alias'"
}
try {
    $verifiedAt = if ($channel.verified_at_utc -is [DateTime]) {
        [DateTimeOffset]$channel.verified_at_utc
    } elseif ($channel.verified_at_utc -is [DateTimeOffset]) {
        $channel.verified_at_utc
    } else {
        [DateTimeOffset]::ParseExact(
            [string]$channel.verified_at_utc, 'o',
            [Globalization.CultureInfo]::InvariantCulture)
    }
}
catch { throw "Required channel '$RequiredChannel' has no valid verification time" }
$ageSeconds = ([DateTimeOffset]::UtcNow - $verifiedAt.ToUniversalTime()).TotalSeconds
if ($ageSeconds -lt -30 -or $ageSeconds -gt $MaxChannelAgeSeconds) {
    throw "Required channel '$RequiredChannel' status is stale for '$Alias'"
}

[ordered]@{
    schema = 'mousse-qualification-host-resolution-v1'
    requested_alias = $Alias
    normalized_alias = $lookup
    canonical_id = $selected.canonical_id
    expected_computer_name = $selected.expected_computer_name
    role = $ExpectedRole
    channel_kind = $RequiredChannel
    channel_id = $channel.id
    channel_status = $channel.status
    channel_verified_at_utc = $verifiedAt.ToString('o')
    identity_verified = [bool]$ObservedComputerName
} | ConvertTo-Json
