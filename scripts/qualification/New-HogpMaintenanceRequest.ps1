[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PrivateKeyPath,
    [Parameter(Mandatory)][ValidateRange(1, [long]::MaxValue)][long]$Sequence,
    [Parameter(Mandatory)][string]$GitSha,
    [Parameter(Mandatory)][string]$TargetId,
    [Parameter(Mandatory)][string]$ExpectedComputerName,
    [Parameter(Mandatory)][string]$ExecutablePath,
    [Parameter(Mandatory)][string]$QualificationSummaryPath,
    [Parameter(Mandatory)][string]$CurrentConfigSha256,
    [Parameter(Mandatory)][string]$OutputPath,
    [ValidateRange(60, 900)][int]$ExpiresInSeconds = 600
)

$ErrorActionPreference = 'Stop'

function Normalize-Sha256([string]$Value, [string]$Name) {
    $normalized = ($Value -replace '[:\s]', '').ToUpperInvariant()
    if ($normalized -notmatch '^[0-9A-F]{64}$') {
        throw "$Name must contain 64 hexadecimal characters"
    }
    return $normalized
}

if ($GitSha -cnotmatch '^[0-9a-f]{40}$') { throw 'GitSha must be a lowercase full commit SHA' }
if ($TargetId -cnotmatch '^[a-z0-9][a-z0-9-]{2,63}$' -or
    $ExpectedComputerName -notmatch '^[A-Za-z0-9-]{1,63}$') {
    throw 'TargetId or ExpectedComputerName is invalid'
}
$privatePath = [IO.Path]::GetFullPath($PrivateKeyPath)
$executable = [IO.Path]::GetFullPath($ExecutablePath)
$summaryPath = [IO.Path]::GetFullPath($QualificationSummaryPath)
$output = [IO.Path]::GetFullPath($OutputPath)
if (-not (Test-Path -LiteralPath $privatePath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $executable -PathType Leaf) -or
    -not (Test-Path -LiteralPath $summaryPath -PathType Leaf)) {
    throw 'Private key, executable or qualification summary is missing'
}
if (Test-Path -LiteralPath $output) { throw "Refusing to overwrite request: $output" }
$qualificationRoot = Split-Path -Parent $summaryPath
$qualifiedExecutable = [IO.Path]::GetFullPath((Join-Path $qualificationRoot 'artifacts\HogpControlAgent\HogpControlAgent.exe'))
$buildManifestPath = [IO.Path]::GetFullPath((Join-Path $qualificationRoot 'artifacts\hogp-control-agent-build.json'))
if (-not $executable.Equals($qualifiedExecutable, [StringComparison]::OrdinalIgnoreCase) -or
    -not (Test-Path -LiteralPath $buildManifestPath -PathType Leaf)) {
    throw 'Executable is not the artifact bound to the qualification summary'
}
$summary = Get-Content -Raw -LiteralPath $summaryPath | ConvertFrom-Json
if ($summary.verdict -cne 'PASS' -or $summary.profile -cne 'full-local' -or
    $summary.git_sha -cne $GitSha -or -not $summary.git.clean -or
    $summary.tests.failures -ne 0 -or $summary.tests.errors -ne 0 -or
    $summary.tests.skipped -ne 0) {
    throw 'Qualification summary does not authorize signing this commit'
}
$buildManifest = Get-Content -Raw -LiteralPath $buildManifestPath | ConvertFrom-Json
$candidateHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $executable).Hash.ToUpperInvariant()
if ([IO.Path]::GetFullPath([string]$buildManifest.artifact.path) -ine $executable -or
    (Normalize-Sha256 ([string]$buildManifest.artifact.sha256) 'build artifact hash') -cne
        $candidateHash -or
    [long]$buildManifest.artifact.size -ne (Get-Item -LiteralPath $executable).Length) {
    throw 'Qualified build manifest does not match the executable'
}
$configHash = Normalize-Sha256 $CurrentConfigSha256 'CurrentConfigSha256'
$expiry = [DateTimeOffset]::UtcNow.AddSeconds($ExpiresInSeconds).ToUnixTimeMilliseconds()
$request = [ordered]@{
    schema = 'mousse-hogp-maintenance-request-v1'
    contract = 'MC-HOGP-NATIVE-OWNER-001'
    target_id = $TargetId
    expected_computer_name = $ExpectedComputerName.ToUpperInvariant()
    sequence = $Sequence
    git_sha = $GitSha
    expires_at_unix_ms = $expiry
    executable_sha256 = $candidateHash
    current_config_sha256 = $configHash
}
$canonical = @(
    $request.schema,
    $request.contract,
    $request.target_id,
    $request.expected_computer_name,
    [string]$request.sequence,
    $request.git_sha,
    [string]$request.expires_at_unix_ms,
    $request.executable_sha256,
    $request.current_config_sha256
) -join "`n"
$canonicalBytes = [Text.Encoding]::ASCII.GetBytes($canonical + "`n")
$protectedBytes = [IO.File]::ReadAllBytes($privatePath)
$privateBytes = $null
$signature = $null
$rsa = [Security.Cryptography.RSACryptoServiceProvider]::new()
try {
    $privateBytes = [Security.Cryptography.ProtectedData]::Unprotect(
        $protectedBytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    $rsa.FromXmlString([Text.Encoding]::UTF8.GetString($privateBytes))
    $oid = [Security.Cryptography.CryptoConfig]::MapNameToOID('SHA256')
    $signature = $rsa.SignData($canonicalBytes, $oid)
    $request['signature'] = [Convert]::ToBase64String($signature)
    $parent = Split-Path -Parent $output
    if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $request | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $output -Encoding utf8
    [ordered]@{
        schema = 'mousse-hogp-maintenance-request-created-v1'
        sequence = $Sequence
        git_sha = $GitSha
        target_id = $TargetId
        expected_computer_name = $ExpectedComputerName.ToUpperInvariant()
        expires_at_unix_ms = $expiry
        executable_sha256 = $candidateHash
        current_config_sha256 = $configHash
        request_path = $output
        request_sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $output).Hash
    } | ConvertTo-Json
} finally {
    foreach ($bytes in @($canonicalBytes, $protectedBytes, $privateBytes, $signature)) {
        if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
    }
    $rsa.Dispose()
}
