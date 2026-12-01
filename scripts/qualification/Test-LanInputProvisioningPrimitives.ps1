[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if (-not (Get-Command Get-FileHash -ErrorAction SilentlyContinue)) {
    function Get-FileHash {
        param([string]$Algorithm, [Parameter(Mandatory)][string]$LiteralPath)
        if ($Algorithm -ne 'SHA256') { throw 'Test fallback supports SHA256 only' }
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $stream = [IO.File]::OpenRead($LiteralPath)
            try {
                $hash = -join ($sha.ComputeHash($stream) | ForEach-Object {
                    $_.ToString('X2')
                })
            }
            finally { $stream.Dispose() }
        }
        finally { $sha.Dispose() }
        [pscustomobject]@{ Hash = $hash; Path = $LiteralPath }
    }
}
$provisioner = Join-Path (Split-Path $PSScriptRoot -Parent) `
    'target\Provision-LanInputQualificationAgent.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile(
    $provisioner, [ref]$tokens, [ref]$parseErrors
)
if ($parseErrors.Count -gt 0) {
    throw 'LAN input provisioner could not be parsed for primitive tests'
}

foreach ($name in @(
        'Write-DurableText', 'Read-SourceConfigSnapshot',
        'Resolve-AclOwnerSid', 'New-RestrictedDirectoryAcl',
        'New-RestrictedFileAcl', 'Set-RestrictedAcl',
        'Assert-RestrictedAcl', 'Write-OwnershipMarker',
        'Assert-OwnershipMarker', 'Remove-ProvisionDirectory')) {
    $definition = $ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq $name
    }, $true) | Select-Object -First 1
    if (-not $definition) { throw "Provisioner function not found: $name" }
    . ([scriptblock]::Create($definition.Extent.Text))
}

$script:identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$script:identitySid = $script:identity.User.Value
$script:systemSid = 'S-1-5-18'
$script:ownershipMarkerName = '.mousse-lan-input-owned.json'
$root = Join-Path ([IO.Path]::GetTempPath()) `
    ('mousse-lan-provision-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($root) | Out-Null
try {
    $script:installRoot = Join-Path $root 'LanInputQualification'
    $script:stage = $script:installRoot + '.provisioning'
    $config = Join-Path $root 'agent.json'
    $configValue = [ordered]@{
        Endpoint = 'https://MINI-PC-BACKEND:8765/v1/position'
        KeyId = 'qualification-test'
        SecretDpapi = 'not-a-real-secret'
        CertificateSha256 = ('A' * 64)
        EnableRemoteInput = $true
        RemoteInputStatePath = 'C:\source\state.json'
        RemoteInputStopRequestPath = 'C:\source\stop.request'
    } | ConvertTo-Json
    Write-DurableText $config $configValue
    $snapshot = Read-SourceConfigSnapshot $config
    if ($snapshot.Sha256 -ne
            (Get-FileHash -Algorithm SHA256 -LiteralPath $config).Hash -or
            $snapshot.Config.KeyId -ne 'qualification-test') {
        throw 'Config snapshot did not hash and parse the same bytes'
    }

    foreach ($acl in @(
            (New-RestrictedDirectoryAcl), (New-RestrictedFileAcl))) {
        $aclSids = @($acl.GetAccessRules(
            $true, $true, [Security.Principal.SecurityIdentifier]
        ) | ForEach-Object {
            $_.IdentityReference.Value
        } | Sort-Object -Unique)
        if (-not $acl.AreAccessRulesProtected -or $aclSids.Count -ne 2 -or
                $aclSids -notcontains $script:identitySid -or
                $aclSids -notcontains $script:systemSid) {
            throw 'Restricted ACL template is not current-user plus SYSTEM only'
        }
    }

    function New-MockRule([string]$sid, [bool]$inherited) {
        [pscustomobject]@{
            IdentityReference = [Security.Principal.SecurityIdentifier]::new($sid)
            AccessControlType = [Security.AccessControl.AccessControlType]::Allow
            FileSystemRights = [Security.AccessControl.FileSystemRights]::FullControl
            IsInherited = $inherited
        }
    }
    function New-MockFileAcl([bool]$protected, [object[]]$rules) {
        $acl = [pscustomobject]@{
            Owner = $script:identity.Name
            AreAccessRulesProtected = $protected
            Rules = $rules
        }
        $acl | Add-Member -MemberType ScriptMethod -Name GetAccessRules -Value {
            param($includeExplicit, $includeInherited, $targetType)
            return @($this.Rules)
        }
        $acl | Add-Member -MemberType ScriptMethod -Name GetOwner -Value {
            param($targetType)
            return $script:identity.User
        }
        return $acl
    }
    $parentPath = Join-Path $root 'protected-parent'
    $filePath = Join-Path $parentPath 'state.json'
    $script:aclMap = @{
        $parentPath = New-RestrictedDirectoryAcl
        $filePath = New-MockFileAcl $false @(
            (New-MockRule $script:identitySid $true),
            (New-MockRule $script:systemSid $true)
        )
    }
    function Get-Acl {
        param([Parameter(Mandatory)][string]$LiteralPath)
        return $script:aclMap[[IO.Path]::GetFullPath($LiteralPath)]
    }
    Assert-RestrictedAcl $filePath $false $true

    $script:aclMap[$filePath] = New-MockFileAcl $false @(
        (New-MockRule $script:identitySid $true),
        (New-MockRule $script:systemSid $false)
    )
    $mixedRejected = $false
    try { Assert-RestrictedAcl $filePath $false $true }
    catch { $mixedRejected = $true }
    if (-not $mixedRejected) { throw 'Mixed inherited/explicit ACL was accepted' }

    $script:aclMap[$filePath] = New-MockFileAcl $false @(
        (New-MockRule $script:identitySid $true),
        (New-MockRule $script:systemSid $true),
        (New-MockRule 'S-1-5-32-544' $true)
    )
    $extraSidRejected = $false
    try { Assert-RestrictedAcl $filePath $false $true }
    catch { $extraSidRejected = $true }
    if (-not $extraSidRejected) { throw 'Additional ACL identity was accepted' }

    $unprotectedParent = New-RestrictedDirectoryAcl
    $unprotectedParent.SetAccessRuleProtection($false, $true)
    $script:aclMap[$parentPath] = $unprotectedParent
    $script:aclMap[$filePath] = New-MockFileAcl $false @(
        (New-MockRule $script:identitySid $true),
        (New-MockRule $script:systemSid $true)
    )
    $unprotectedParentRejected = $false
    try { Assert-RestrictedAcl $filePath $false $true }
    catch { $unprotectedParentRejected = $true }
    if (-not $unprotectedParentRejected) {
        throw 'Inherited file ACL with unprotected parent was accepted'
    }

    [IO.Directory]::CreateDirectory($script:stage) | Out-Null
    # The target revalidates applied Windows ACLs. The isolated test harness
    # exercises the deterministic template while stubbing filesystem ACL writes
    # that the local Codex sandbox deliberately augments.
    function Set-RestrictedAcl { param($path, $directory) }
    function Assert-RestrictedAcl { param($path, $directory) }
    $transactionId = [guid]::NewGuid().ToString('D')
    Write-OwnershipMarker $script:stage $transactionId
    $payload = Join-Path $script:stage 'PositionAgent.exe'
    Write-DurableText $payload 'qualification-test'

    $wrongState = [pscustomobject]@{
        transaction_id = [guid]::NewGuid().ToString('D')
    }
    $wrongMarkerRejected = $false
    try { Remove-ProvisionDirectory $script:stage $wrongState }
    catch { $wrongMarkerRejected = $true }
    if (-not $wrongMarkerRejected -or
            -not (Test-Path -LiteralPath $script:stage -PathType Container)) {
        throw 'Ownership mismatch did not block recursive removal'
    }
    $state = [pscustomobject]@{ transaction_id = $transactionId }
    Remove-ProvisionDirectory $script:stage $state
    if (Test-Path -LiteralPath $script:stage) {
        throw 'Owned staging directory was not removed'
    }

    'LAN_INPUT_PROVISIONING_PRIMITIVES_OK'
}
finally {
    if (Test-Path -LiteralPath $root -PathType Container) {
        [IO.Directory]::Delete($root, $true)
    }
}
