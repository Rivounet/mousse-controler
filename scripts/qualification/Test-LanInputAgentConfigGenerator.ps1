[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$generator = Join-Path $PSScriptRoot 'New-LanInputAgentConfig.ps1'
$temporaryRoot = Join-Path ([IO.Path]::GetTempPath()) `
    ('MousseLanInputConfig-' + [guid]::NewGuid().ToString('N'))

function Assert-Fails([scriptblock]$action, [string]$expected) {
    try {
        & $action
    }
    catch {
        if ($_.Exception.Message -notlike ('*' + $expected + '*')) {
            throw ('Unexpected failure: ' + $_.Exception.Message)
        }
        return
    }
    throw ('Expected failure containing: ' + $expected)
}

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

[IO.Directory]::CreateDirectory($temporaryRoot) | Out-Null
try {
    $controller = Join-Path $temporaryRoot 'controller.json'
    $certificate = Join-Path $temporaryRoot 'server-cert.pem'
    $output = Join-Path $temporaryRoot 'agent.json'

    $secret = [byte[]](1..32)
    $protected = [Security.Cryptography.ProtectedData]::Protect(
        $secret, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    try {
        [ordered]@{
            remote_input_agent_key_id = 'local-qualification'
            agent_keys_dpapi = [ordered]@{
                'local-qualification' = [Convert]::ToBase64String($protected)
            }
        } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $controller `
            -Encoding UTF8
    }
    finally {
        [Array]::Clear($secret, 0, $secret.Length)
        [Array]::Clear($protected, 0, $protected.Length)
    }

    Copy-Item -LiteralPath (Join-Path $root 'tests\support\lan-input-test-cert.pem') `
        -Destination $certificate

    Assert-Fails {
        & $generator -ControllerConfigPath $controller `
            -CertificatePath $certificate -OutputPath $output
    } 'DPAPI reuse is local-only'

    $result = & $generator -ControllerConfigPath $controller `
        -CertificatePath $certificate -OutputPath $output `
        -AllowCurrentUserDpapiReuse | ConvertFrom-Json
    if (-not $result.created -or
            $result.secret_scope -ne 'current-machine-current-user' -or
            -not (Test-Path -LiteralPath $output -PathType Leaf)) {
        throw 'Generator did not create a scoped local config'
    }

    Assert-Fails {
        & $generator -ControllerConfigPath $controller `
            -CertificatePath $certificate -OutputPath $output `
            -AllowCurrentUserDpapiReuse
    } 'OutputPath already exists'

    $controllerBeforeForce = Get-Sha256Hex $controller
    $certificateBeforeForce = Get-Sha256Hex $certificate
    $forced = & $generator -ControllerConfigPath $controller `
        -CertificatePath $certificate -OutputPath $output `
        -IntervalMilliseconds 80 -AllowCurrentUserDpapiReuse -Force |
        ConvertFrom-Json
    $forcedConfig = Get-Content -Raw -LiteralPath $output | ConvertFrom-Json
    if ($forcedConfig.IntervalMilliseconds -ne 80 -or
            $forced.config_sha256 -ne (Get-Sha256Hex $output) -or
            (Get-Sha256Hex $controller) -ne $controllerBeforeForce -or
            (Get-Sha256Hex $certificate) -ne $certificateBeforeForce) {
        throw 'Forced replacement did not preserve sources and output hash'
    }
    if (@(Get-ChildItem -LiteralPath $temporaryRoot -File |
            Where-Object Name -Like 'agent.json.new.*').Count -ne 0 -or
            @(Get-ChildItem -LiteralPath $temporaryRoot -File |
            Where-Object Name -Like 'agent.json.replace-backup.*').Count -ne 0) {
        throw 'Forced replacement left a temporary or backup residue'
    }

    $controllerHash = Get-Sha256Hex $controller
    Assert-Fails {
        & $generator -ControllerConfigPath $controller `
            -CertificatePath $certificate -OutputPath $controller `
            -AllowCurrentUserDpapiReuse -Force
    } 'OutputPath must be distinct'
    if ((Get-Sha256Hex $controller) -ne $controllerHash) {
        throw 'Controller source changed after collision refusal'
    }

    $certificateHash = Get-Sha256Hex $certificate
    Assert-Fails {
        & $generator -ControllerConfigPath $controller `
            -CertificatePath $certificate -OutputPath $certificate `
            -AllowCurrentUserDpapiReuse -Force
    } 'OutputPath must be distinct'
    if ((Get-Sha256Hex $certificate) -ne $certificateHash) {
        throw 'Certificate source changed after collision refusal'
    }

    foreach ($case in @(
            @{ Name = 'RequestTimeoutMilliseconds'; Value = 5001 },
            @{ Name = 'ClockSkewMilliseconds'; Value = 5001 },
            @{ Name = 'ButtonLeaseMilliseconds'; Value = 5001 })) {
        $boundedOutput = Join-Path $temporaryRoot ($case.Name + '.json')
        Assert-Fails {
            $arguments = @{
                ControllerConfigPath = $controller
                CertificatePath = $certificate
                OutputPath = $boundedOutput
                AllowCurrentUserDpapiReuse = $true
            }
            $arguments[$case.Name] = $case.Value
            & $generator @arguments
        } '5001'
    }

    $invalidController = Join-Path $temporaryRoot 'controller-invalid-dpapi.json'
    [ordered]@{
        remote_input_agent_key_id = 'local-qualification'
        agent_keys_dpapi = [ordered]@{ 'local-qualification' = 'AAAA' }
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $invalidController `
        -Encoding UTF8
    Assert-Fails {
        & $generator -ControllerConfigPath $invalidController `
            -CertificatePath $certificate `
            -OutputPath (Join-Path $temporaryRoot 'invalid-agent.json') `
            -AllowCurrentUserDpapiReuse
    } 'not reusable by the current Windows user'

    $invalidCertificate = Join-Path $temporaryRoot 'invalid-cert.pem'
    $dummyDer = [byte[]](1..32)
    try {
        @(
            '-----BEGIN CERTIFICATE-----'
            [Convert]::ToBase64String($dummyDer)
            '-----END CERTIFICATE-----'
        ) | Set-Content -LiteralPath $invalidCertificate -Encoding ASCII
    }
    finally { [Array]::Clear($dummyDer, 0, $dummyDer.Length) }
    $invalidCertificateOutput = Join-Path $temporaryRoot 'invalid-cert-agent.json'
    Assert-Fails {
        & $generator -ControllerConfigPath $controller `
            -CertificatePath $invalidCertificate `
            -OutputPath $invalidCertificateOutput `
            -AllowCurrentUserDpapiReuse
    } 'valid X.509 certificate'
    if (Test-Path -LiteralPath $invalidCertificateOutput) {
        throw 'Invalid certificate produced an agent config'
    }

    'LAN_INPUT_AGENT_CONFIG_GENERATOR_OK'
}
finally {
    if (Test-Path -LiteralPath $temporaryRoot -PathType Container) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
    }
}
