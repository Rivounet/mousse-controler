[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
. (Join-Path $root 'scripts\build\Resolve-BuildTools.ps1')
$tools = Resolve-MousseBuildTools
$temporary = Join-Path ([IO.Path]::GetTempPath()) (
    'mousse-remote-input-processor-' + [Guid]::NewGuid().ToString('N')
)
New-Item -ItemType Directory -Path $temporary | Out-Null
try {
    $executable = Join-Path $temporary 'RemoteInputProcessorTests.exe'
    & $tools.Compiler /nologo /target:exe /platform:x64 /warn:4 /warnaserror+ `
        /out:$executable /reference:System.dll /reference:System.Core.dll `
        /reference:System.Security.dll /reference:System.Web.Extensions.dll `
        (Join-Path $root 'src\position-agent\RemoteInput.cs') `
        (Join-Path $root 'tests\support\RemoteInputProcessorTests.cs')
    if ($LASTEXITCODE -ne 0) {
        throw "RemoteInput processor test compilation failed: $LASTEXITCODE"
    }
    & $executable
    if ($LASTEXITCODE -ne 0) {
        throw "RemoteInput processor tests failed: $LASTEXITCODE"
    }
}
finally {
    if (Test-Path -LiteralPath $temporary) {
        Remove-Item -LiteralPath $temporary -Recurse -Force
    }
}
