Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$updater = Join-Path $PSScriptRoot '../../scripts/target/Invoke-HogpMaintenanceUpdate.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $updater, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -ne 0) { throw 'Maintenance updater has parse errors' }

foreach ($name in @('Replace-FileAtomicNoBackup', 'Write-JsonAtomic')) {
    $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq $name
    }, $false)
    if ($null -eq $definition) { throw "Missing atomic file function: $name" }
    . ([scriptblock]::Create($definition.Extent.Text))
}

$root = Join-Path ([IO.Path]::GetTempPath()) `
    ('mousse-maintenance-atomic-' + [Guid]::NewGuid().ToString('N'))
try {
    $null = New-Item -ItemType Directory -Path $root
    $source = Join-Path $root 'source.txt'
    $destination = Join-Path $root 'destination.txt'
    [IO.File]::WriteAllText($source, 'new')
    [IO.File]::WriteAllText($destination, 'old')
    Replace-FileAtomicNoBackup $source $destination
    if ((Test-Path -LiteralPath $source) -or
        [IO.File]::ReadAllText($destination) -cne 'new') {
        throw 'Atomic replacement did not commit the source'
    }

    $state = Join-Path $root 'state.json'
    [IO.File]::WriteAllText($state, '{"sequence":0}')
    Write-JsonAtomic $state ([ordered]@{ sequence = 1; status = 'ready' })
    $written = Get-Content -Raw -LiteralPath $state | ConvertFrom-Json
    if ($written.sequence -ne 1 -or $written.status -cne 'ready') {
        throw 'Atomic JSON replacement did not commit the new state'
    }
    $discard = @(Get-ChildItem -LiteralPath $root -File |
        Where-Object Name -Like '*.discard.*')
    [ordered]@{
        atomic_replace = 'passed'
        json_replace = 'passed'
        discard_files = $discard.Count
    } | ConvertTo-Json -Compress
} finally {
    if (Test-Path -LiteralPath $root -PathType Container) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
