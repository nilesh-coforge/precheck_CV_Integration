<#
.SYNOPSIS
    Fails (exit 1) if files that would be committed contain secrets or environment data.
.DESCRIPTION
    Checks every file git would commit (tracked + untracked, minus .gitignore), or every file under the
    repo when git is not available:
      - real config files that must stay local (settings.json, vm_list.csv, install.xml, creds\*.xml)
      - a non-placeholder password="..." value in an answer file
      - private (RFC 1918) IP addresses
      - private keys / DPAPI Export-Clixml credential blobs
      - any word listed in .secret-denylist.txt (one per line, gitignored: put your real host names,
        domains, customer and account names there)
    Run it before every push:  powershell -ExecutionPolicy Bypass -File .\tools\Test-NoSecrets.ps1
#>
[CmdletBinding()]
param([string]$Path = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $Path).Path

# Documentation examples that look private but are not real
$allowedPrivateIPs = @('10.1.1.1', '10.2.2.2')

$files = $null
if (Get-Command git -ErrorAction SilentlyContinue) {
    Push-Location $root
    try {
        $list = & git ls-files --cached --others --exclude-standard 2>$null
        if ($LASTEXITCODE -eq 0) { $files = @($list | Where-Object { $_ } | ForEach-Object { Join-Path $root $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) }
    } finally { Pop-Location }
}
if ($null -eq $files) {
    $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } | ForEach-Object { $_.FullName })
}

$deny = @()
$denyFile = Join-Path $root '.secret-denylist.txt'
if (Test-Path -LiteralPath $denyFile) {
    $deny = @(Get-Content -LiteralPath $denyFile | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
}

$forbiddenNames = '(^|[\\/])(settings\.json|vm_list\.csv|install\.xml)$|[\\/]creds[\\/].+\.xml$'
$ipRx       = '\b(10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3})\b'
$passRx     = 'password\s*=\s*"(?!CHANGE_ME|@@|")[^"]+"'
$keyRx      = '-----BEGIN [A-Z ]*PRIVATE KEY-----|<SS>[0-9a-f]{100,}</SS>'

$findings = New-Object System.Collections.Generic.List[string]
foreach ($f in $files) {
    $rel = $f.Substring($root.Length).TrimStart('\', '/')
    if ($rel -match $forbiddenNames) { $findings.Add("$rel : local-only file would be committed (copy from the .example file instead)"); continue }
    if ($rel -replace '\\', '/' -eq 'tools/Test-NoSecrets.ps1') { continue }
    $text = $null
    try { $text = [IO.File]::ReadAllText($f) } catch { continue }
    if ($text.IndexOf([char]0) -ge 0) { continue }   # binary
    $n = 0
    foreach ($line in ($text -split "`r?`n")) {
        $n++
        if ($line -match $passRx) { $findings.Add("${rel}:$n : password value in file") }
        if ($line -match $keyRx)  { $findings.Add("${rel}:$n : private key / credential blob") }
        foreach ($m in [regex]::Matches($line, $ipRx)) {
            if ($allowedPrivateIPs -notcontains $m.Value) { $findings.Add("${rel}:$n : private IP $($m.Value)") }
        }
        foreach ($w in $deny) {
            if ($line.IndexOf($w, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $findings.Add("${rel}:$n : denylisted word '$w'") }
        }
    }
}

if ($findings.Count) {
    Write-Host "Secret scan FAILED - $($findings.Count) finding(s):" -ForegroundColor Red
    $findings | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    exit 1
}
Write-Host "Secret scan passed ($($files.Count) files, $($deny.Count) denylist words)." -ForegroundColor Green
exit 0
