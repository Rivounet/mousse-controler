[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PrivateKeyPath,
    [Parameter(Mandatory)][string]$PublicKeyPath
)

$ErrorActionPreference = 'Stop'

foreach ($path in @($PrivateKeyPath, $PublicKeyPath)) {
    $full = [IO.Path]::GetFullPath($path)
    if (Test-Path -LiteralPath $full) { throw "Refusing to overwrite signing material: $full" }
    $parent = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
}

$parameters = [Security.Cryptography.CspParameters]::new(24)
$parameters.Flags = [Security.Cryptography.CspProviderFlags]::CreateEphemeralKey
$rsa = [Security.Cryptography.RSACryptoServiceProvider]::new(3072, $parameters)
$privateBytes = $null
$protectedBytes = $null
try {
    $privateXml = $rsa.ToXmlString($true)
    $publicXml = $rsa.ToXmlString($false)
    $privateBytes = [Text.Encoding]::UTF8.GetBytes($privateXml)
    $protectedBytes = [Security.Cryptography.ProtectedData]::Protect(
        $privateBytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    [IO.File]::WriteAllBytes([IO.Path]::GetFullPath($PrivateKeyPath), $protectedBytes)

    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $keyId = ([BitConverter]::ToString(
            $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($publicXml)))).Replace('-', '')
    } finally { $sha.Dispose() }
    [ordered]@{
        schema = 'mousse-hogp-maintenance-public-key-v1'
        key_id = $keyId
        public_key_xml = $publicXml
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $PublicKeyPath -Encoding utf8

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetOwner($identity.User)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($principal in @($identity.User, $system)) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $principal, 'FullControl', 'Allow'))
    }
    Set-Acl -LiteralPath $PrivateKeyPath -AclObject $acl

    [ordered]@{
        schema = 'mousse-hogp-maintenance-key-initialization-v1'
        key_id = $keyId
        private_key_path = [IO.Path]::GetFullPath($PrivateKeyPath)
        public_key_path = [IO.Path]::GetFullPath($PublicKeyPath)
        private_key_dpapi = $true
        private_key_sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $PrivateKeyPath).Hash
        public_key_sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $PublicKeyPath).Hash
    } | ConvertTo-Json
} finally {
    if ($privateBytes) { [Array]::Clear($privateBytes, 0, $privateBytes.Length) }
    if ($protectedBytes) { [Array]::Clear($protectedBytes, 0, $protectedBytes.Length) }
    $rsa.PersistKeyInCsp = $false
    $rsa.Dispose()
}
