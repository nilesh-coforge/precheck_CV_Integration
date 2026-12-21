# Encodes a guest file into empty file NAMES (hex) so the jump host can read it with
# vCenter ListFilesInGuest - no ESXi file transfer needed. PowerShell 2.0 compatible.
param([string]$Src, [string]$Dir, [int]$Cap = 65536)
if (Test-Path $Dir) { Remove-Item $Dir -Recurse -Force }
New-Item -ItemType Directory -Path $Dir -Force | Out-Null
if (Test-Path $Src) {
    [byte[]]$b = [IO.File]::ReadAllBytes($Src)
    if ($b.Length -gt $Cap) { [byte[]]$b = $b[($b.Length - $Cap)..($b.Length - 1)] }
    $h = ''
    if ($b.Length -gt 0) { $h = [BitConverter]::ToString($b).Replace('-', '') }
    $i = 0; $n = 0
    while ($i -lt $h.Length) {
        $len = [Math]::Min(200, $h.Length - $i)
        [IO.File]::Create((Join-Path $Dir ('{0:D5}_{1}' -f $n, $h.Substring($i, $len)))).Close()
        $i += $len; $n++
    }
    [IO.File]::Create((Join-Path $Dir 'ok')).Close()
}
exit 0
