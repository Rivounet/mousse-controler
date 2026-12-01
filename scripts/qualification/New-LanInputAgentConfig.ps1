[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ControllerConfigPath,
    [Parameter(Mandatory)][string]$CertificatePath,
    [Parameter(Mandatory)][string]$OutputPath,
    [string]$Endpoint = 'https://MINI-PC-BACKEND:8765/v1/position',
    [ValidateRange(20, 1000)][int]$IntervalMilliseconds = 40,
    [ValidateRange(100, 5000)][int]$RequestTimeoutMilliseconds = 3000,
    [ValidateRange(0, 5000)][int]$ClockSkewMilliseconds = 1000,
    [ValidateRange(250, 5000)][int]$ButtonLeaseMilliseconds = 1500,
    [switch]$AllowCurrentUserDpapiReuse,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security

function Get-Sha256Hex([string]$path) {
    $stream = [IO.File]::OpenRead($path)
    $digest = $null
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $hash.ComputeHash($stream)
        return -join ($digest | ForEach-Object { $_.ToString('X2') })
    }
    finally {
        $hash.Dispose()
        $stream.Dispose()
        if ($digest) { [Array]::Clear($digest, 0, $digest.Length) }
    }
}

$controllerPath = [IO.Path]::GetFullPath($ControllerConfigPath)
$certificate = [IO.Path]::GetFullPath($CertificatePath)
$output = [IO.Path]::GetFullPath($OutputPath)
foreach ($required in @($controllerPath, $certificate)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw 'LAN input configuration source file is missing'
    }
}
foreach ($source in @($controllerPath, $certificate)) {
    if ([string]::Equals(
            $output, $source, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'OutputPath must be distinct from all source files'
    }
}
if (Test-Path -LiteralPath $output) {
    if (-not (Test-Path -LiteralPath $output -PathType Leaf)) {
        throw 'OutputPath must identify a file'
    }
    if (-not $Force) {
        throw 'OutputPath already exists; pass -Force to replace it explicitly'
    }
}
if (-not $AllowCurrentUserDpapiReuse) {
    throw ('DPAPI reuse is local-only and requires ' +
        '-AllowCurrentUserDpapiReuse for the current machine and Windows user')
}
$endpointUri = $null
if (-not [Uri]::TryCreate($Endpoint, [UriKind]::Absolute, [ref]$endpointUri) -or
        $endpointUri.Scheme -ne 'https' -or
        $endpointUri.AbsolutePath -ne '/v1/position') {
    throw 'Endpoint must be HTTPS /v1/position'
}

$controller = Get-Content -Raw -LiteralPath $controllerPath | ConvertFrom-Json
$keyId = [string]$controller.remote_input_agent_key_id
if ([string]::IsNullOrWhiteSpace($keyId)) {
    throw 'Controller config has no remote input agent key id'
}
$keyProperty = $controller.agent_keys_dpapi.PSObject.Properties |
    Where-Object Name -CEQ $keyId | Select-Object -First 1
if (-not $keyProperty -or
        [string]::IsNullOrWhiteSpace([string]$keyProperty.Value)) {
    throw 'Controller config has no protected value for the remote input agent'
}
$protectedSecret = $null
$clearSecret = $null
try {
    $protectedSecret = [Convert]::FromBase64String([string]$keyProperty.Value)
    $clearSecret = [Security.Cryptography.ProtectedData]::Unprotect(
        $protectedSecret, $null,
        [Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    if ($clearSecret.Length -eq 0) {
        throw 'The current-user DPAPI value is empty'
    }
}
catch {
    throw ('The protected key is not reusable by the current Windows user ' +
        'on this machine; target enrollment must protect a distinct key locally')
}
finally {
    if ($protectedSecret) { [Array]::Clear($protectedSecret, 0, $protectedSecret.Length) }
    if ($clearSecret) { [Array]::Clear($clearSecret, 0, $clearSecret.Length) }
}

$pem = Get-Content -Raw -LiteralPath $certificate
$base64 = ($pem -replace '-----BEGIN CERTIFICATE-----', '' `
    -replace '-----END CERTIFICATE-----', '' -replace '\s', '')
$der = [Convert]::FromBase64String($base64)
$parsedCertificate = $null
try {
    $parsedCertificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new(
        $der
    )
    if ($parsedCertificate.RawData.Length -ne $der.Length) {
        throw 'certificate encoding changed during X.509 parsing'
    }
}
catch {
    [Array]::Clear($der, 0, $der.Length)
    throw 'CertificatePath must contain a valid X.509 certificate in PEM form'
}
$sha = [Security.Cryptography.SHA256]::Create()
try {
    $pin = -join ($sha.ComputeHash($der) | ForEach-Object { $_.ToString('X2') })
}
finally {
    $sha.Dispose()
    if ($parsedCertificate) { $parsedCertificate.Reset() }
    [Array]::Clear($der, 0, $der.Length)
}

$parent = [IO.Path]::GetDirectoryName($output)
if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
    [IO.Directory]::CreateDirectory($parent) | Out-Null
}
$statePath = Join-Path $parent 'remote-input-state.json'
$stopPath = Join-Path $parent 'remote-input-stop.request'
$value = [ordered]@{
    Endpoint = $endpointUri.AbsoluteUri
    KeyId = $keyId
    SecretDpapi = [string]$keyProperty.Value
    CertificateSha256 = $pin
    IntervalMilliseconds = $IntervalMilliseconds
    RequestTimeoutMilliseconds = $RequestTimeoutMilliseconds
    EnableRemoteInput = $true
    RemoteInputStatePath = $statePath
    RemoteInputStopRequestPath = $stopPath
    RemoteInputClockSkewMilliseconds = $ClockSkewMilliseconds
    RemoteInputButtonLeaseMilliseconds = $ButtonLeaseMilliseconds
} | ConvertTo-Json
$transaction = [guid]::NewGuid().ToString('N')
$temporary = $output + '.new.' + $transaction
$backup = $output + '.replace-backup.' + $transaction
$bytes = [Text.UTF8Encoding]::new($false).GetBytes($value)
try {
    $stream = [IO.FileStream]::new(
        $temporary, [IO.FileMode]::Create, [IO.FileAccess]::Write,
        [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough
    )
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    }
    finally { $stream.Dispose() }
    if (Test-Path -LiteralPath $output -PathType Leaf) {
        [IO.File]::Replace($temporary, $output, $backup, $true)
        [IO.File]::Delete($backup)
    }
    else { [IO.File]::Move($temporary, $output) }
}
finally {
    [Array]::Clear($bytes, 0, $bytes.Length)
    $pin = $null
    if (Test-Path -LiteralPath $temporary -PathType Leaf) {
        [IO.File]::Delete($temporary)
    }
}

[ordered]@{
    created = $true
    key_id = $keyId
    endpoint = $endpointUri.AbsoluteUri
    secret_scope = 'current-machine-current-user'
    config_sha256 = Get-Sha256Hex $output
} | ConvertTo-Json
