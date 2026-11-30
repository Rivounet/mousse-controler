[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CompilerPath,
    [Parameter(Mandatory)][string]$WindowsSdkRoot,
    [switch]$Tests
)

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
. (Join-Path $root 'scripts\build\Resolve-BuildTools.ps1')
$sdk = Get-HighestVersionDirectory -Root (Join-Path $WindowsSdkRoot 'UnionMetadata') -Accept {
    param($path)
    Test-Path -LiteralPath (Join-Path $path 'Facade\windows.winmd') -PathType Leaf
}
if (!$sdk) { throw 'SDK metadata missing' }
$references = Join-Path $WindowsSdkRoot ('References\' + $sdk.Version)
$winmds = foreach ($contract in @('Windows.Foundation.UniversalApiContract','Windows.Foundation.FoundationContract')) {
    $item = Get-HighestVersionDirectory -Root (Join-Path $references $contract) -Accept {
        param($path)
        Test-Path -LiteralPath (Join-Path $path "$contract.winmd") -PathType Leaf
    }
    if (!$item) { throw 'WinRT contract metadata missing' }
    Join-Path $item.Path "$contract.winmd"
}
$framework = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319'
$output = Join-Path $root 'out\MC-HOGP-FIRST-PRINCIPLES-TARGET-PREPAIR-001'
$null = New-Item -ItemType Directory -Force -Path $output
$main = if ($Tests) { 'TargetHogpQualificationTests' } else { 'TargetHogpQualification' }
$exe = Join-Path $output "$main.exe"
$files = @((Join-Path $PSScriptRoot 'TargetHogpQualification.cs'))
if ($Tests) { $files += Join-Path $PSScriptRoot 'TargetHogpQualificationTests.cs' }
$refs = @('System.dll','System.Core.dll','System.Web.Extensions.dll') + @(
    'System.Runtime.WindowsRuntime.dll', 'System.Runtime.InteropServices.WindowsRuntime.dll', 'System.Runtime.dll' |
        ForEach-Object { Join-Path $framework $_ }
) + @((Join-Path $sdk.Path 'Facade\windows.winmd')) + @($winmds)
$argsList = @('/nologo','/target:exe','/platform:x64','/optimize+','/warn:4','/warnaserror+','/deterministic+',
    "/out:$exe", "/main:$main") + @($refs | ForEach-Object { "/reference:$_" }) + $files
& $CompilerPath @argsList
if ($LASTEXITCODE -ne 0) { throw 'Qualification C# compilation failed' }
[pscustomobject]@{ artifact = "$main.exe"; sdk = $sdk.Version.ToString(); sha256 = (Get-FileHash -LiteralPath $exe).Hash }
