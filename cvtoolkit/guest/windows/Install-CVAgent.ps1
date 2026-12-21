<#
.SYNOPSIS
    In-guest Commvault (CV) File System agent installer for Windows (PowerShell 2.0+, Server 2008 R2+).

.DESCRIPTION
    Modes: PreCheck | Install | PostCheck
    Reads <ToolkitDir>\cv_params.txt (Key=Value) and <ToolkitDir>\cv_secrets.txt (Base64 values, deleted on read).
    Writes <ToolkitDir>\cv_result.txt :  CHECK|<name>|<PASS|WARN|FAIL|INFO>|<detail>   and   SUMMARY|<status>|<text>
           <ToolkitDir>\cv_install.log

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File C:\CVToolkit\Install-CVAgent.ps1 -Mode PreCheck
#>
param(
    [string]$Mode = 'PreCheck',
    [string]$ParamFile = '',
    [string]$SecretFile = '',
    [switch]$NoPrompt
)

$ErrorActionPreference = 'Continue'
$script:ToolkitDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ParamFile)  { $ParamFile  = Join-Path $script:ToolkitDir 'cv_params.txt' }
if (-not $SecretFile) { $SecretFile = Join-Path $script:ToolkitDir 'cv_secrets.txt' }
$script:ResultFile = Join-Path $script:ToolkitDir 'cv_result.txt'
$script:LogFile    = Join-Path $script:ToolkitDir 'cv_install.log'
$script:Checks     = @()

if (@('PreCheck', 'Install', 'PostCheck', 'RouteFix') -notcontains $Mode) {
    [IO.File]::WriteAllText($script:ResultFile, "SUMMARY|FAIL|Invalid -Mode '$Mode'")
    exit 2
}

# ----------------------------------------------------------------- helpers
function Write-Log {
    param([string]$Message)
    Add-Content -Path $script:LogFile -Value ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
}

function Add-Check {
    param([string]$Name, [string]$Status, [string]$Detail)
    $Detail = ($Detail -replace '[\r\n|]+', ' ').Trim()
    $line = 'CHECK|{0}|{1}|{2}' -f $Name, $Status, $Detail
    $script:Checks += $line
    Write-Log $line
    Write-Host $line
}

function Read-KeyValueFile {
    param([string]$Path)
    $h = @{}
    if (-not (Test-Path $Path)) { return $h }
    foreach ($l in (Get-Content -Path $Path)) {
        if ($l -match '^\s*#' -or $l -notmatch '=') { continue }
        $idx = $l.IndexOf('=')
        $h[$l.Substring(0, $idx).Trim()] = $l.Substring($idx + 1).Trim()
    }
    return $h
}

function ConvertFrom-B64 {
    param([string]$Value)
    if (-not $Value) { return '' }
    return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Value))
}

function Get-Param {
    param([string]$Key, [string]$Default = '')
    if ($script:P.ContainsKey($Key) -and $script:P[$Key] -ne '') { return $script:P[$Key] }
    return $Default
}

function Get-Secret {
    param([string]$Key)
    if ($script:S.ContainsKey($Key)) { return (ConvertFrom-B64 $script:S[$Key]) }
    return ''
}

function Test-IsTrue { param([string]$v) return (@('true', 'yes', '1', 'y') -contains ("$v".ToLower())) }

function Test-TcpPort {
    param([string]$Target, [int]$Port, [int]$TimeoutMs = 5000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $client.BeginConnect($Target, $Port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false) -and $client.Connected) { $client.EndConnect($ar); return $true }
        return $false
    } catch { return $false }
    finally { $client.Close() }
}

function Test-Ping {
    param([string]$Target)
    $ok = 0
    try {
        $p = New-Object System.Net.NetworkInformation.Ping
        for ($i = 0; $i -lt 3; $i++) { if ($p.Send($Target, 2000).Status -eq 'Success') { $ok++ } }
    } catch {}
    return $ok
}

function Get-CVServices {
    return @(Get-Service -ErrorAction SilentlyContinue | Where-Object {
        $_.DisplayName -like '*Commvault*' -or $_.Name -like 'GxCVD*' -or $_.Name -like 'GxClMgrS*' -or $_.Name -like 'GxFWD*' })
}

function Get-CVInstallInfo {
    $info = @{ Installed = $false; Instance = ''; Version = ''; Home = '' }
    $root = 'HKLM:\SOFTWARE\CommVault Systems\Galaxy'
    if (Test-Path $root) {
        $inst = @(Get-ChildItem $root -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like 'Instance*' })
        if ($inst.Count -gt 0) {
            $info.Installed = $true
            $info.Instance = $inst[0].PSChildName
            $base = Join-Path $inst[0].PSPath 'Base'
            if (Test-Path $base) {
                $b = Get-ItemProperty $base -ErrorAction SilentlyContinue
                if ($b.dGALAXYHOME) { $info.Home = $b.dGALAXYHOME }
                if ($b.sProductVersion) { $info.Version = $b.sProductVersion }
            }
        }
    }
    if (-not $info.Installed -and (Get-CVServices).Count -gt 0) { $info.Installed = $true }
    return $info
}

function Find-SIMCallWrapper {
    param([string]$GalaxyHome)
    $c = @()
    if ($GalaxyHome) { $c += (Join-Path $GalaxyHome 'SIMCallWrapper.exe'); $c += (Join-Path $GalaxyHome 'Base\SIMCallWrapper.exe') }
    $c += "$env:ProgramFiles\Commvault\ContentStore\Base\SIMCallWrapper.exe"
    $c += "$env:ProgramFiles\CommVault\Simpana\Base\SIMCallWrapper.exe"
    foreach ($x in $c) { if (Test-Path $x) { return $x } }
    return ''
}

# ------------------------------------------------------------- check blocks
function Invoke-SystemCheck {
    $os = Get-WmiObject Win32_OperatingSystem -ErrorAction SilentlyContinue
    if ($os) { Add-Check 'OperatingSystem' 'INFO' "$($os.Caption) $($os.CSDVersion) build $($os.BuildNumber) / PS $($PSVersionTable.PSVersion)" }
    $min = [int](Get-Param 'MinFreeSpaceMB' '2048')
    $d = Get-WmiObject Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'" -ErrorAction SilentlyContinue
    if ($d) {
        $free = [math]::Round($d.FreeSpace / 1MB)
        if ($free -ge $min) { Add-Check 'FreeSpace' 'PASS' "$($env:SystemDrive) free $free MB (min $min MB)" }
        else { Add-Check 'FreeSpace' 'FAIL' "$($env:SystemDrive) free $free MB is below $min MB" }
    }
}

function Invoke-HostsCheck {
    param([bool]$Apply)
    $name = Get-Param 'ProxyName'; $ip = Get-Param 'ProxyIP'
    if (-not $name -or -not $ip) { Add-Check 'HostsEntry' 'WARN' 'ProxyName/ProxyIP not supplied - skipped'; return }
    $hosts = "$env:SystemRoot\System32\drivers\etc\hosts"
    $content = ''
    if (Test-Path $hosts) { $content = [IO.File]::ReadAllText($hosts) }
    $pattern = '(?m)^\s*' + [regex]::Escape($ip) + '\s+.*\b' + [regex]::Escape($name) + '\b'
    if ($content -match $pattern) { Add-Check 'HostsEntry' 'PASS' "$ip $name present in hosts file"; return }
    if (-not $Apply) { Add-Check 'HostsEntry' 'WARN' "$ip $name missing from hosts file (added during Install)"; return }
    try {
        $backup = "$hosts.cvbak_$(Get-Date -Format 'yyyyMMddHHmmss')"
        Copy-Item $hosts $backup -Force
        $item = Get-Item $hosts -Force
        if ($item.IsReadOnly) { $item.IsReadOnly = $false }
        $prefix = ''
        if ($content.Length -gt 0 -and -not $content.EndsWith("`n")) { $prefix = "`r`n" }
        [IO.File]::AppendAllText($hosts, ($prefix + "## BACKUP-COMMVAULT ##`r`n$ip`t$name`r`n"), [Text.Encoding]::ASCII)
        Add-Check 'HostsEntry' 'PASS' "Added $ip $name (backup: $backup)"
    } catch { Add-Check 'HostsEntry' 'FAIL' "Could not update hosts file: $($_.Exception.Message)" }
}

function Invoke-RouteCheck {
    param([bool]$Apply)
    $net = Get-Param 'RouteNetwork'; $mask = Get-Param 'RouteMask'; $gw = Get-Param 'RouteGateway'
    if (-not $net -or -not $mask -or -not $gw -or $gw -like 'CHANGE_ME*') { Add-Check 'StaticRoute' 'INFO' 'No static route defined for this VM - skipped'; return }
    $rx = '(?m)^\s*' + [regex]::Escape($net) + '\s+' + [regex]::Escape($mask) + '\s+' + [regex]::Escape($gw)
    $table = (& route.exe print -4 2>$null) | Out-String
    if ($table -match $rx) { Add-Check 'StaticRoute' 'PASS' "Route $net mask $mask via $gw present"; return }
    if (-not $Apply) {
        $oth = '(?m)^\s*' + [regex]::Escape($net) + '\s+' + [regex]::Escape($mask) + '\s+(\d+\.\d+\.\d+\.\d+)\s+\S+\s+(\d+)'
        $om = @([regex]::Matches($table, $oth) | ForEach-Object { "via $($_.Groups[1].Value) metric $($_.Groups[2].Value)" })
        $note = ''; if ($om.Count) { $note = " NOTE: another route to the same destination exists ($($om -join ', ')); it is kept unchanged." }
        Add-Check 'StaticRoute' 'WARN' "Route $net mask $mask via $gw missing (added during Install).$note"; return
    }
    $out = (& route.exe -p add $net mask $mask $gw 2>&1) | Out-String
    $table = (& route.exe print -4 2>$null) | Out-String
    if ($table -match $rx) { Add-Check 'StaticRoute' 'PASS' "Persistent route added: $net mask $mask via $gw" }
    else { Add-Check 'StaticRoute' 'FAIL' "route add failed: $out" }
}

function Get-RouteTable {
    # Parses 'route print -4' into active and persistent IPv4 routes.
    $text = (& route.exe print -4 2>$null) | Out-String
    $active = @(); $persist = @(); $section = ''
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match 'Active Routes') { $section = 'A'; continue }
        if ($line -match 'Persistent Routes') { $section = 'P'; continue }
        if ($line -match '^\s*=+\s*$') { if ($section -eq 'A') { $section = '' }; continue }
        $f = @($line.Trim() -split '\s+')
        if ($section -eq 'A' -and $f.Count -ge 5 -and $f[0] -match '^\d+\.\d+\.\d+\.\d+$') {
            $active += [pscustomobject]@{ Net = $f[0]; Mask = $f[1]; Gateway = $f[2]; Interface = $f[3]; Metric = [string]$f[4] }
        } elseif ($section -eq 'P' -and $f.Count -ge 3 -and $f[0] -match '^\d+\.\d+\.\d+\.\d+$') {
            $persist += [pscustomobject]@{ Net = $f[0]; Mask = $f[1]; Gateway = $f[2]; Metric = [string]$(if ($f.Count -ge 4) { $f[3] } else { '' }) }
        }
    }
    return @{ Text = $text; Active = $active; Persistent = $persist }
}

function Invoke-RouteFix {
    # RouteFix (VMs that already have Commvault): adds ONLY the exact persistent route RouteNetwork/RouteMask via RouteGateway
    # when that exact route (destination + mask + gateway) is missing. Never removes or changes any existing route.
    # No metric is forced, so an existing route to the same destination is not silently overridden.
    $net = Get-Param 'RouteNetwork'; $mask = Get-Param 'RouteMask'; $gw = Get-Param 'RouteGateway'
    if (-not $net -or -not $mask -or -not $gw -or $gw -like 'CHANGE_ME*') { Add-Check 'StaticRoute' 'INFO' 'NOT NEEDED - no static route defined for this VM'; return }
    $t = Get-RouteTable
    $isMine = { param($r) $r.Net -eq $net -and $r.Mask -eq $mask -and $r.Gateway -eq $gw }
    $others = @($t.Active | Where-Object { $_.Net -eq $net -and $_.Mask -eq $mask -and $_.Gateway -ne $gw })
    $otherText = ($others | ForEach-Object { "via $($_.Gateway) metric $($_.Metric)" }) -join ', '
    if (@($t.Active | Where-Object { & $isMine $_ }).Count) {
        $extra = ''; if ($others.Count) { $extra = " Other route(s) to the same destination: $otherText." }
        if (@($t.Persistent | Where-Object { & $isMine $_ }).Count) { Add-Check 'StaticRoute' 'PASS' "ALREADY PRESENT - $net mask $mask via $gw (persistent). No change.$extra" }
        else { Add-Check 'StaticRoute' 'WARN' "ALREADY PRESENT (active, not persistent) - $net mask $mask via $gw. Left unchanged.$extra" }
        return
    }
    $out = ((& route.exe -p add $net mask $mask $gw 2>&1) | Out-String).Trim()
    $t = Get-RouteTable
    $mine = @($t.Active | Where-Object { & $isMine $_ }) | Select-Object -First 1
    $persisted = @($t.Persistent | Where-Object { & $isMine $_ }).Count -gt 0
    if (-not $mine) {
        $hint = ''; if ($others.Count) { $hint = " Existing route(s) left unchanged: $otherText." }
        Add-Check 'StaticRoute' 'FAIL' "FAILED - route -p add $net mask $mask $gw : $out (Windows refuses a gateway that is not reachable on a local subnet).$hint"
        return
    }
    $msg = "ADDED - route $net mask $mask via $gw metric $($mine.Metric)"
    if ($persisted) { $msg += ' (persistent, verified in active and persistent tables)' } else { $msg += ' (active only - NOT found in persistent routes)' }
    if (-not $others.Count) {
        if ($persisted) { Add-Check 'StaticRoute' 'PASS' $msg } else { Add-Check 'StaticRoute' 'WARN' $msg }
        return
    }
    # Another route to the same destination exists: report which one Windows prefers (lowest metric wins).
    $all = @($others) + @($mine)
    $best = [int](($all | ForEach-Object { [int]$_.Metric } | Measure-Object -Minimum).Minimum)
    $winners = @($all | Where-Object { [int]$_.Metric -eq $best })
    if ($winners.Count -gt 1) { $pref = "equal metric $best - Windows may use either route; the new one is not guaranteed to be used" }
    elseif ($winners[0].Gateway -eq $gw) { $pref = "Windows prefers the NEW route via $gw (metric $best); the other route stays as fallback" }
    else { $pref = "Windows prefers the EXISTING route via $($winners[0].Gateway) (metric $best); the new route via $gw is a fallback and is NOT used while the other one is up" }
    Add-Check 'StaticRoute' 'WARN' "$msg. Other route kept unchanged: $otherText. Routes compete: $pref."
}

function Invoke-ConnectivityCheck {
    $name = Get-Param 'ProxyName'; $ip = Get-Param 'ProxyIP'; $port = [int](Get-Param 'ProxyPort' '8452')
    $target = $ip; if (-not $target) { $target = $name }
    $ok = Test-Ping $target
    if ($ok -gt 0) { Add-Check 'PingProxy' 'PASS' "$target replied $ok/3" }
    else { Add-Check 'PingProxy' 'WARN' "$target did not reply to ICMP (may be blocked - TCP test is authoritative)" }
    if ($name) {
        try { $res = [Net.Dns]::GetHostAddresses($name) | Select-Object -First 1; Add-Check 'ResolveProxy' 'PASS' "$name -> $res" }
        catch { Add-Check 'ResolveProxy' 'FAIL' "$name does not resolve (check hosts file / DNS)" }
    }
    if (Test-TcpPort $target $port) { Add-Check 'TcpProxyPort' 'PASS' "TCP $target`:$port reachable" }
    else { Add-Check 'TcpProxyPort' 'FAIL' "TCP $target`:$port NOT reachable - check route/VRF/firewall" }
    if (Test-TcpPort $target 445) { Add-Check 'TcpProxySMB' 'PASS' "TCP $target`:445 reachable (package share)" }
    else { Add-Check 'TcpProxySMB' 'WARN' "TCP $target`:445 not reachable - package share copy will fail" }
}

function Invoke-ExistingAgentCheck {
    $i = Get-CVInstallInfo
    if ($i.Installed) {
        $svc = (Get-CVServices | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join ', '
        Add-Check 'ExistingAgent' 'WARN' "Commvault already present ($($i.Instance) $($i.Version)) services: $svc"
        return $true
    }
    Add-Check 'ExistingAgent' 'PASS' 'No Commvault agent found'
    return $false
}

function Invoke-PostCheck {
    $i = Get-CVInstallInfo
    if ($i.Installed) { Add-Check 'AgentInstalled' 'PASS' "Instance $($i.Instance) version $($i.Version) home $($i.Home)" }
    else { Add-Check 'AgentInstalled' 'FAIL' 'Commvault registry/instance not found'; return }
    $svcs = Get-CVServices
    if ($svcs.Count -eq 0) { Add-Check 'AgentServices' 'FAIL' 'No Commvault services found' }
    else {
        $list = ($svcs | ForEach-Object { "$($_.DisplayName)=$($_.Status)" }) -join '; '
        $stopped = @($svcs | Where-Object { $_.Status -ne 'Running' })
        if ($stopped.Count -eq 0) { Add-Check 'AgentServices' 'PASS' $list }
        else {
            foreach ($s in $stopped) { try { Start-Service $s.Name -ErrorAction Stop } catch {} }
            Start-Sleep -Seconds 10
            $still = @(Get-CVServices | Where-Object { $_.Status -ne 'Running' })
            if ($still.Count -eq 0) { Add-Check 'AgentServices' 'PASS' "Started stopped services. $list" }
            else { Add-Check 'AgentServices' 'WARN' "Not running: $(($still | ForEach-Object { $_.DisplayName }) -join ', ')" }
        }
    }
    $port = [int](Get-Param 'ProxyPort' '8452'); $name = Get-Param 'ProxyName'
    if ($name) {
        if (Test-TcpPort $name $port) { Add-Check 'PostTcpProxy' 'PASS' "$name`:$port reachable from client" }
        else { Add-Check 'PostTcpProxy' 'FAIL' "$name`:$port not reachable after install" }
    }
}

# ---------------------------------------------------------------- install
function Invoke-Install {
    $already = Invoke-ExistingAgentCheck
    if ($already -and -not (Test-IsTrue (Get-Param 'ForceReinstall' 'false'))) {
        Add-Check 'Install' 'WARN' 'Agent already installed - install skipped (set ForceReinstall=true to override)'
        Invoke-PostCheck
        return
    }
    $answer = Join-Path $script:ToolkitDir 'install.xml'
    if (-not (Test-Path $answer)) { Add-Check 'AnswerFile' 'FAIL' "Answer file $answer not found (README section 4)"; return }
    Add-Check 'AnswerFile' 'PASS' $answer

    $unc = Get-Param 'PackageUNC'
    $stage = Get-Param 'GuestStagingDir' 'C:\CVInstall'
    $localPkg = Join-Path $stage 'WinX64'
    $shareRoot = ''
    if ($unc -match '^(\\\\[^\\]+\\[^\\]+)') { $shareRoot = $Matches[1] }
    $user = Get-Secret 'ShareUserB64'
    $pass = Get-Secret 'SharePassB64'
    if (-not $user -and -not $NoPrompt) {
        $user = Read-Host 'Share user (e.g. cvproxy01\cv_share_user)'
        $sec = Read-Host 'Share password' -AsSecureString
        $pass = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
    }
    try {
        if ($user) {
            & net.exe use $shareRoot /delete /y 2>&1 | Out-Null
            $nu = (& net.exe use $shareRoot $pass "/user:$user" /persistent:no 2>&1) | Out-String
            if ($LASTEXITCODE -ne 0) { Add-Check 'ShareAccess' 'FAIL' "net use $shareRoot failed: $nu"; return }
        }
        if (-not (Test-Path (Join-Path $unc 'Setup.exe'))) { Add-Check 'ShareAccess' 'FAIL' "Setup.exe not found at $unc"; return }
        Add-Check 'ShareAccess' 'PASS' "Accessed $unc"
        if (-not (Test-Path $localPkg)) { New-Item -ItemType Directory -Path $localPkg -Force | Out-Null }
        & robocopy.exe $unc $localPkg /E /R:2 /W:5 /NP /NFL /NDL 2>&1 | Out-Null
        $code = $LASTEXITCODE
        if ($code -ge 8) { Add-Check 'PackageCopy' 'FAIL' "robocopy exit $code"; return }
        Add-Check 'PackageCopy' 'PASS' "Package copied to $localPkg (robocopy exit $code)"
    } finally {
        if ($shareRoot -and $user) { & net.exe use $shareRoot /delete /y 2>&1 | Out-Null }
        $pass = $null
    }

    $setup = Join-Path $localPkg 'Setup.exe'
    $setupArgs = "/silent /play `"$answer`""
    $auth = Get-Secret 'AuthCodeB64'
    if ($auth) { $setupArgs += " /authcode $auth" }
    Write-Log "Running: $setup /silent /play $answer$(if ($auth) { ' /authcode ****' })"
    try {
        $proc = Start-Process -FilePath $setup -ArgumentList $setupArgs -WorkingDirectory $localPkg -Wait -PassThru
        $ec = $proc.ExitCode
    } catch { Add-Check 'SilentInstall' 'FAIL' "Setup.exe could not start: $($_.Exception.Message)"; return }
    if ($ec -eq 0) { Add-Check 'SilentInstall' 'PASS' 'Setup.exe completed with exit code 0' }
    elseif ($ec -eq 3010) { Add-Check 'SilentInstall' 'WARN' 'Setup.exe completed - reboot required (3010)' }
    else { Add-Check 'SilentInstall' 'FAIL' "Setup.exe exit code $ec - check Commvault install logs" }

    if ((Get-Param 'RegistrationMode' 'AnswerFile') -eq 'SIMCallWrapper' -and ($ec -eq 0 -or $ec -eq 3010)) {
        $i = Get-CVInstallInfo
        $sim = Find-SIMCallWrapper $i.Home
        $ru = Get-Secret 'RegUserB64'; $rp = Get-Secret 'RegPassB64'
        if (-not $sim) { Add-Check 'Registration' 'FAIL' 'SIMCallWrapper.exe not found' }
        elseif (-not $ru) { Add-Check 'Registration' 'FAIL' 'cvregister credential not supplied' }
        else {
            $outFile = Join-Path $script:ToolkitDir 'simcall_output.xml'
            $client = Get-Param 'ClientName' $env:COMPUTERNAME
            $chost = Get-Param 'ClientHostName' $env:COMPUTERNAME
            $a = "-OpType 1000 -CSName `"$(Get-Param 'CSClientName')`" -CSHost `"$(Get-Param 'CSHostName')`" -ClientName `"$client`" -ClientHostName `"$chost`" -user `"$ru`" -password `"$rp`" -ClientGroup `"$(Get-Param 'ClientGroup')`" -StoragePolicy `"$(Get-Param 'StoragePolicy')`" -ConnectionInfo `"$(Get-Param 'ProxyName'):$(Get-Param 'ProxyPort' '8452')`" -output `"$outFile`""
            Write-Log "Running SIMCallWrapper -OpType 1000 for client $client (password masked)"
            $p2 = Start-Process -FilePath $sim -ArgumentList $a -Wait -PassThru
            $rp = $null
            $detail = ''
            if (Test-Path $outFile) { $detail = ([IO.File]::ReadAllText($outFile)) -replace '\s+', ' ' }
            if ($p2.ExitCode -eq 0 -and $detail -notmatch 'ErrorCode="[1-9]') { Add-Check 'Registration' 'PASS' "Registered $client via SIMCallWrapper" }
            else { Add-Check 'Registration' 'FAIL' "SIMCallWrapper exit $($p2.ExitCode) $($detail.Substring(0, [Math]::Min(300, $detail.Length)))" }
        }
    }

    Invoke-PostCheck
    if (Test-IsTrue (Get-Param 'CleanupStaging' 'true')) {
        Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
        Add-Check 'Cleanup' 'INFO' "Removed staging $stage"
    }
}

# ------------------------------------------------------------------ main
Set-Content -Path $script:LogFile -Value "=== Commvault agent toolkit  Mode=$Mode  Host=$env:COMPUTERNAME  $(Get-Date) ==="
$script:P = Read-KeyValueFile $ParamFile
$script:S = Read-KeyValueFile $SecretFile
if (Test-Path $SecretFile) { Remove-Item $SecretFile -Force -ErrorAction SilentlyContinue }

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isAdmin) { Add-Check 'Elevation' 'PASS' "Running as $($id.Name)" }
else { Add-Check 'Elevation' 'FAIL' "$($id.Name) is not elevated - use built-in Administrator or a domain admin" }

try {
    switch ($Mode) {
        'PreCheck' {
            Invoke-SystemCheck
            Invoke-HostsCheck $false
            Invoke-RouteCheck $false
            Invoke-ConnectivityCheck
            [void](Invoke-ExistingAgentCheck)
        }
        'Install' {
            if ($isAdmin) {
                Invoke-SystemCheck
                Invoke-HostsCheck (Test-IsTrue (Get-Param 'AddHostsEntry' 'true'))
                Invoke-RouteCheck (Test-IsTrue (Get-Param 'AddStaticRoute' 'true'))
                Invoke-ConnectivityCheck
                $blocking = @($script:Checks | Where-Object { $_ -match '^CHECK\|(TcpProxyPort|FreeSpace)\|FAIL' })
                if ($blocking.Count -gt 0) { Add-Check 'Install' 'FAIL' 'Install aborted: proxy port unreachable or insufficient disk space' }
                else { Invoke-Install }
            }
        }
        'RouteFix' {
            if ($isAdmin) { Invoke-RouteFix } else { Add-Check 'StaticRoute' 'FAIL' 'FAILED - guest account is not elevated, route not added' }
        }
        'PostCheck' {
            Invoke-HostsCheck $false
            Invoke-RouteCheck $false
            Invoke-PostCheck
        }
    }
} catch { Add-Check 'Unhandled' 'FAIL' $_.Exception.Message }

$overall = 'PASS'
if (@($script:Checks | Where-Object { $_ -match '^CHECK\|[^|]+\|WARN\|' }).Count -gt 0) { $overall = 'WARN' }
if (@($script:Checks | Where-Object { $_ -match '^CHECK\|[^|]+\|FAIL\|' }).Count -gt 0) { $overall = 'FAIL' }
$summary = "SUMMARY|$overall|Mode=$Mode Host=$env:COMPUTERNAME"
Write-Host $summary
Write-Log $summary
[IO.File]::WriteAllText($script:ResultFile, ((@($script:Checks) + $summary) -join "`r`n"), [Text.Encoding]::ASCII)
if ($overall -eq 'FAIL') { exit 1 } else { exit 0 }
