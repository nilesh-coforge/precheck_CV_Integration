<#
.SYNOPSIS
    First-time setup after cloning: creates the local config files from the *.example templates.
.DESCRIPTION
    Copies, only when the target does not exist yet (never overwrites):
      cvtoolkit\config\settings.example.json      -> settings.json
      cvtoolkit\config\vm_list.example.csv        -> vm_list.csv
      cvtoolkit\packages\windows\install.example.xml -> install.xml
    The created files are in .gitignore. Edit them with your real values afterwards.
#>
[CmdletBinding()]
param([switch]$WhatIf)

$root = Split-Path -Parent $PSScriptRoot
$pairs = @(
    @('cvtoolkit\config\settings.example.json',        'cvtoolkit\config\settings.json'),
    @('cvtoolkit\config\vm_list.example.csv',          'cvtoolkit\config\vm_list.csv'),
    @('cvtoolkit\packages\windows\install.example.xml', 'cvtoolkit\packages\windows\install.xml')
)
foreach ($p in $pairs) {
    $src = Join-Path $root ($p[0] -replace '\\', [IO.Path]::DirectorySeparatorChar)
    $dst = Join-Path $root ($p[1] -replace '\\', [IO.Path]::DirectorySeparatorChar)
    if (Test-Path -LiteralPath $dst) { Write-Host "exists, kept : $($p[1])" -ForegroundColor Yellow; continue }
    if ($WhatIf) { Write-Host "would create : $($p[1])"; continue }
    Copy-Item -LiteralPath $src -Destination $dst
    Write-Host "created      : $($p[1])" -ForegroundColor Green
}
Write-Host ''
Write-Host 'Now replace every CHANGE_ME / example value in those files (see docs\CONFIGURATION.md).' -ForegroundColor Cyan
