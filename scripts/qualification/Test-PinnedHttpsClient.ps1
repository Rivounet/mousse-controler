[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
. (Join-Path $root 'scripts\build\Resolve-BuildTools.ps1')
$tools = Resolve-MousseBuildTools -RequireWindowsSdk
$temporary = Join-Path ([IO.Path]::GetTempPath()) `
    ('mousse-pinned-https-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temporary) | Out-Null
try {
    $executable = Join-Path $temporary 'PinnedHttpsClientTests.exe'
    & $tools.Compiler /nologo /target:exe /warn:4 /warnaserror+ `
        /reference:System.dll /reference:System.Core.dll `
        "/out:$executable" `
        (Join-Path $root 'src\position-agent\PinnedHttpsClient.cs') `
        (Join-Path $root 'tests\support\PinnedHttpsClientTests.cs')
    if ($LASTEXITCODE -ne 0) {
        throw "Pinned HTTPS client test compilation failed: $LASTEXITCODE"
    }
    & $executable
    if ($LASTEXITCODE -ne 0) {
        throw "Pinned HTTPS client tests failed: $LASTEXITCODE"
    }
}
finally {
    if (Test-Path -LiteralPath $temporary -PathType Container) {
        [IO.Directory]::Delete($temporary, $true)
    }
}
