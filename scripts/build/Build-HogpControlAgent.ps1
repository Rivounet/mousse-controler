[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [string]$QualificationManifestPath
)

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $root 'out\HogpControlAgent' }
$source = Join-Path $root 'src\hogp-control-agent\HogpControlAgent.cs'
$manifest = Join-Path $root 'src\hogp-control-agent\HogpControlAgent.manifest'
. (Join-Path $PSScriptRoot 'Resolve-BuildTools.ps1')
$tools = Resolve-MousseBuildTools -RequireWindowsSdk

function New-BuildInputRecord([string]$Name, [string]$Path) {
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    [PSCustomObject]@{
        name = $Name
        path = $item.FullName
        size = $item.Length
        sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $item.FullName).Hash.ToLowerInvariant()
    }
}

$references = @(
    New-BuildInputRecord 'System' (Join-Path $tools.FrameworkRoot 'System.dll')
    New-BuildInputRecord 'System.Core' (Join-Path $tools.FrameworkRoot 'System.Core.dll')
    New-BuildInputRecord 'System.Management' (Join-Path $tools.FrameworkRoot 'System.Management.dll')
    New-BuildInputRecord 'System.Security' (Join-Path $tools.FrameworkRoot 'System.Security.dll')
    New-BuildInputRecord 'System.Web.Extensions' (Join-Path $tools.FrameworkRoot 'System.Web.Extensions.dll')
    New-BuildInputRecord 'System.Runtime.WindowsRuntime' $tools.Runtime
    New-BuildInputRecord 'System.Runtime.InteropServices.WindowsRuntime' $tools.InteropRuntime
    New-BuildInputRecord 'System.Runtime' $tools.SystemRuntime
    New-BuildInputRecord 'windows.winmd' $tools.WindowsMetadata
    New-BuildInputRecord 'Windows.Foundation.UniversalApiContract' $tools.UniversalContract
    New-BuildInputRecord 'Windows.Foundation.FoundationContract' $tools.FoundationContract
)

$output = [IO.Path]::GetFullPath($OutputDirectory)
New-Item -ItemType Directory -Force -Path $output | Out-Null
$executable = Join-Path $output 'HogpControlAgent.exe'
& $tools.Compiler /nologo /target:exe /optimize+ /platform:x64 /deterministic+ /warn:4 /warnaserror+ `
    /win32manifest:$manifest /out:$executable `
    "/reference:$($references[0].path)" "/reference:$($references[1].path)" `
    "/reference:$($references[2].path)" "/reference:$($references[3].path)" `
    "/reference:$($references[4].path)" `
    "/reference:$($tools.Runtime)" "/reference:$($tools.InteropRuntime)" `
    "/reference:$($tools.SystemRuntime)" "/reference:$($tools.WindowsMetadata)" `
    "/reference:$($tools.UniversalContract)" "/reference:$($tools.FoundationContract)" `
    $source
if ($LASTEXITCODE -ne 0) { throw "HogpControlAgent compilation failed: $LASTEXITCODE" }
Copy-Item -LiteralPath (Join-Path $root 'src\hogp-control-agent\agent.example.json') `
    -Destination $output -Force
$hash = Get-FileHash -Algorithm SHA256 -LiteralPath $executable
if ($QualificationManifestPath) {
    $qualificationManifest = [IO.Path]::GetFullPath($QualificationManifestPath)
    $manifestParent = Split-Path -Parent $qualificationManifest
    if ($manifestParent) { New-Item -ItemType Directory -Force -Path $manifestParent | Out-Null }
    [PSCustomObject]@{
        contract = 'MC-HOGP-NATIVE-OWNER-001'
        target_framework = '.NET Framework 4.x (v4.0.30319 reference assemblies)'
        compiler_version = $tools.CompilerVersion
        windows_sdk_version = $tools.WindowsSdkVersion
        options = @('/target:exe', '/optimize+', '/platform:x64', '/deterministic+', '/warn:4', '/warnaserror+')
        inputs = [PSCustomObject]@{
            source = New-BuildInputRecord 'HogpControlAgent.cs' $source
            win32_manifest = New-BuildInputRecord 'HogpControlAgent.manifest' $manifest
            compiler = New-BuildInputRecord 'csc.exe' $tools.Compiler
            references = $references
        }
        artifact = [PSCustomObject]@{
            path = $executable
            size = (Get-Item -LiteralPath $executable).Length
            sha256 = $hash.Hash.ToLowerInvariant()
        }
        installed = $false
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $qualificationManifest -Encoding UTF8
}
$hash | Select-Object Algorithm, Hash, Path
