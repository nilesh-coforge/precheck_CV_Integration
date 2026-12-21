<#
.SYNOPSIS
    Saves credentials for the CV toolkit (DPAPI-encrypted: same Windows user + same machine only).
.EXAMPLE
    .\Save-CVCredential.ps1 -Name vcenter
    .\Save-CVCredential.ps1 -Name win_local
    .\Save-CVCredential.ps1 -Name linux_root
    .\Save-CVCredential.ps1 -Name cvshare
    .\Save-CVCredential.ps1 -Name cvregister
    .\Save-CVCredential.ps1 -Name authcode -Secret
#>
param([Parameter(Mandatory = $true)][string]$Name, [switch]$Secret)
$dir = Join-Path $PSScriptRoot 'creds'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
if ($Secret) {
    Read-Host "Enter secret value for '$Name'" -AsSecureString | Export-Clixml -Path (Join-Path $dir "$Name.secret.xml") -Force
} else {
    $c = Get-Credential -Message "Credential for profile '$Name'"
    if (-not $c) { throw 'Cancelled.' }
    $c | Export-Clixml -Path (Join-Path $dir "$Name.xml") -Force
}
Write-Host "Saved '$Name' in creds\ for $env:USERNAME on $env:COMPUTERNAME" -ForegroundColor Green
