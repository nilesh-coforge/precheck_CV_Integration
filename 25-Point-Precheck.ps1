<#
.SYNOPSIS
    VMware Migration Pre-Check (25-point) for Windows & Linux VMs.   v4.9
    Connects to vCenter, logs in to each guest (VMware Tools -> WinRM / SSH fallback),
    and produces one HTML report (VM dropdown, clickable PASS/WARNING/FAIL cards with
    consolidated view, evidence per check).

.DESCRIPTION
    Guest access order
      Windows : 1) VMware Tools  2) WinRM (5985/5986)
      Linux   : 1) VMware Tools  2) vCenter API only (no ESXi:443 needed)  3) SSH (Posh-SSH module, TCP 22)
    VMware Tools method: the guest script is COPIED into the VM as a file (Copy-VMGuestFile),
    executed with 'powershell -ExecutionPolicy Bypass -File' (or 'bash file'), the output is written
    to a file inside the guest and copied back. Needs NO WinRM / SSH ports.

    v4.9 changes (report)
      - Checks are grouped by topic and numbered in that order (see $CheckLayout). Numbers in the notes below are the old ones.
      - Filter bar: VM and status checkbox dropdowns, Export PDF (browser print, works offline) of what is shown.
      - 'VM Configuration' is always INFO. An independent persistent disk is WARNING instead of FAIL.

    v4.8 changes (report)
      - #3 is PASS when the guest login works and every other check could be run.
      - #8 forward = hostname to IP, reverse = IP to hostname, asked at the real DNS servers (not /etc/hosts).
      - #15 renamed to 'Disk Details'.

    v4.7 changes (Linux guest login)
      - The VM list column GuestCredProfile is honoured: each VM logs in with its own saved credential.
        Before, every Linux VM used 'linux_root' whatever the VM list said.
      - Linux: when the jump host cannot reach the ESXi host (or the file copy fails), the checks run through
        the vCenter API only, the same way the Commvault toolkit does. Before, all guest checks were lost.
      - Linux: DOMAIN\user, HOST\user, .\user and user@domain are also tried as plain 'user'.
      - A rejected password is reported as such, with Linux steps to fix it; -PromptOnLoginFailure asks once
        for another account.

    v4.6 changes (production hardening)
      - READ-ONLY by default: nothing is changed on the VM except a temporary script/output file in the
        guest temp folder, which is now deleted even when the run fails half-way.
      - Exit code 1 on fatal errors (PowerCLI missing, vCenter login failed, VM list missing). Before,
        the script returned exit code 0 and the launcher reported success.
      - -VCenter accepts several vCenters (array or "vc1,vc2"); each VM is reported with the vCenter
        it was found on. VM lookup is an exact name match.
      - -CredentialStore: re-uses the DPAPI credentials saved by the Commvault toolkit
        (vcenter / win_local / linux_root), so the launcher no longer asks for passwords twice.
      - #22 static route: expected route comes from the VM list CSV (RouteNetwork/RouteMask/RouteGateway)
        or -ExpectedRoute* parameters instead of being hard-coded. Linux route detection fixed
        ("192.0.2.10/32 via ..." and "ip route" output were never matched before).
      - #25 uptime: fixed crash on empty/locale-formatted uptime, duplicated warning lines and the
        "Windows" wording on Linux VMs.
      - -NoOpenReport for unattended / launcher runs.

    v4.5 changes
      - RMS detection explicitly recognizes service name 'RMService' and display name
        'RMS Migration Service', in addition to configurable pattern matching.
      - PendingFileRenameOperations is retained as informational evidence but no longer
        triggers a pending-reboot WARNING by itself. Authoritative indicators remain CBS,
        Windows Update, SCCM, pending computer rename, and pending domain join.

    v4.3 fixes
      - BUG FIX: guest results after check #17 (VirtIO, RMS Agent, CommVault, Static Routes, Roles,
        Time Zone, Pending Reboot) were lost because a loop variable ($k) overwrote the guest-data
        table ($K - PowerShell variables are case-insensitive). Guest data table renamed to $GK.
      - Time Zone: full details (zone, ID, UTC offset, local time, NTP source, sync status).
      - Pending Reboot: reasons, last boot time and uptime; status WARNING when pending.

    v4.2 changes
      - Clickable summary cards with consolidated view; #2 vCenter/Cluster/Folder; #8 DNS failure = WARNING;
        #17 per-disk CBT; old #18/#19 removed; "RMS Agent Installation".

.EXAMPLE
    .\25-Point-Precheck.ps1 -VCenter vcenter01.example.local -VMListFile .\vmlist.csv -SkipWinRM
    .\25-Point-Precheck.ps1 -VCenter vc1.example.com,vc2.example.com -VMName APP01 -CredentialStore .\cvtoolkit\creds
#>
[CmdletBinding()]
param(
    [string[]] $VCenter,
    [pscredential] $VCenterCredential,
    [string]   $VMListFile,                       # .txt (one VM per line) or .csv (VMName[,OSType])
    [string[]] $VMName,
    [pscredential] $WindowsCredential,
    [pscredential] $LinuxCredential,
    [string]   $Customer          = 'Customer',
    [ValidateSet('Snapshot','Agent')]
    [string]   $MigrationType     = 'Snapshot',
    [string]   $OutputFolder      = (Join-Path -Path $PWD -ChildPath 'PreCheck-Reports'),
    [string]   $WindowsGuestTemp  = 'C:\Windows\Temp',
    [string]   $LinuxGuestTemp    = '/tmp',
    [string]   $RmsPattern        = 'rivermeadow|rmsagent|rms-agent|rms agent|^rmservice$|rms migration service',
    [string]   $ExpectedRouteNetwork = '192.0.2.10',   # CommVault proxy route; per-VM CSV columns override
    [string]   $ExpectedRouteMask    = '255.255.255.255',
    [string]   $ExpectedRouteGateway = '198.51.100.1',
    [string]   $CredentialStore   = '',                   # folder with DPAPI credential XMLs (vcenter.xml, win_local.xml, linux_root.xml)
    [string]   $ExpectedTimeZone  = '',
    [int]      $DatastoreFreeWarnPct = 15,
    [int]      $DiskUsedWarnPct   = 85,
    [int]      $DiskUsedFailPct   = 95,
    [int]      $GuestTimeoutSec   = 300,
    [switch]   $SkipWinRM,
    [switch]   $SkipSSH,
    [switch]   $WinRMUseSSL,
    [switch]   $AddTrustedHosts,      # changes the JUMP HOST WinRM TrustedHosts list (opt-in)
    [switch]   $UpdateHostsFile,      # changes the JUMP HOST hosts file (opt-in, needs admin)
    [switch]   $PromptOnLoginFailure, # ask once per VM for another account when the guest rejects the login
    [switch]   $NoOpenReport
)

$ErrorActionPreference = 'Continue'
$ToolVersion = 'v4.9'
$CB0 = [string][char]0x2610
$CB1 = [string][char]0x2611
function CB([bool]$b) { if ($b) { $CB1 } else { $CB0 } }

# ----------------------------------------------------------------------------------------------
# Output / logging
# ----------------------------------------------------------------------------------------------
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
try { if (-not (Test-Path $OutputFolder)) { New-Item -ItemType Directory -Path $OutputFolder -Force -ErrorAction Stop | Out-Null } }
catch { Write-Host "Cannot create output folder '$OutputFolder': $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
$EvidenceRoot = Join-Path $OutputFolder "Evidence-$Stamp"
New-Item -ItemType Directory -Path $EvidenceRoot -Force | Out-Null
$script:LogFile = Join-Path $OutputFolder "PreCheck-$Stamp.log"

function Write-Log {
    param([string]$Message, [ValidateSet('INFO','OK','WARN','ERR')][string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERR = 'Red' }[$Level]
    Write-Host $line -ForegroundColor $color
    Add-Content -Path $script:LogFile -Value $line
}
function HE([object]$s) { if ($null -eq $s) { return '' }; [System.Net.WebUtility]::HtmlEncode([string]$s) }
function Short([string]$s, [int]$n = 420) { if (-not $s) { return '' }; $s = ($s -replace '\s+', ' ').Trim(); if ($s.Length -gt $n) { $s.Substring(0, $n) + '...' } else { $s } }
function SafeName([string]$s) { ($s -replace '[^\w\.-]', '_') }
function ToInt($v) { $n = 0; [void][int]::TryParse(("$v").Trim(), [ref]$n); return $n }

# ----------------------------------------------------------------------------------------------
# Network helpers (run on jump host)
# ----------------------------------------------------------------------------------------------
function Test-Tcp {
    param([string]$Target, [int]$Port, [int]$TimeoutMs = 4000)
    try {
        $c  = New-Object System.Net.Sockets.TcpClient
        $ar = $c.BeginConnect($Target, $Port, $null, $null)
        $ok = $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($ok -and $c.Connected) { $c.EndConnect($ar); $c.Close(); return $true }
        $c.Close(); return $false
    } catch { return $false }
}
function Resolve-Fwd([string]$Name) {
    if (-not $Name) { return $null }
    try {
        if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) {
            $r = @(Resolve-DnsName -Name $Name -Type A -DnsOnly -ErrorAction Stop | Where-Object { $_.IPAddress })
            if ($r.Count) { return (($r | ForEach-Object { $_.IPAddress }) -join ', ') }
            return $null
        }
        $a = @([System.Net.Dns]::GetHostAddresses($Name) | Where-Object { $_.AddressFamily -eq 'InterNetwork' })
        if ($a.Count) { return (($a | ForEach-Object { $_.IPAddressToString }) -join ', ') }
    } catch { }
    return $null
}
function Resolve-Rev([string]$Ip) {
    if (-not $Ip) { return $null }
    try {
        if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) {
            $r = Resolve-DnsName -Name $Ip -Type PTR -DnsOnly -ErrorAction Stop | Where-Object { $_.NameHost } | Select-Object -First 1
            if ($r) { return $r.NameHost }
            return $null
        }
        $h = [System.Net.Dns]::GetHostEntry($Ip).HostName
        if ($h -and $h -ne $Ip) { return $h }
    } catch { }
    return $null
}
function ConvertTo-PrefixLen([string]$Mask) {
    try { $bits = 0; foreach ($o in $Mask.Split('.')) { $bits += ([Convert]::ToString([int]$o, 2) -replace '0', '').Length }; return $bits } catch { return $null }
}

# ----------------------------------------------------------------------------------------------
# Guest scripts (output: '@@@SEC:<NAME>' section markers + '##KV:key=value' facts)
# ----------------------------------------------------------------------------------------------
$WinGuestTemplate = @'
$ErrorActionPreference='SilentlyContinue'
$ProgressPreference='SilentlyContinue'
$RMS='__RMSPATTERN__'
function S([string]$n){ Write-Output ('@@@SEC:'+$n) }
function KV([string]$k,$v){ Write-Output ('##KV:'+$k+'='+(([string]$v) -replace "`r|`n",' ')) }
function Get-Apps([string]$pat){
  $r=@()
  foreach($k in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')){
    $r+=@(Get-ItemProperty $k | Where-Object { $_.DisplayName -and ($_.DisplayName -match $pat) })
  }
  return $r
}
function Get-Svcs([string]$pat){
  $r=@(Get-WmiObject Win32_Service | Where-Object { ($_.Name -match $pat) -or ($_.DisplayName -match $pat) })
  $r+=@(Get-WmiObject Win32_SystemDriver | Where-Object { ($_.Name -match $pat) -or ($_.DisplayName -match $pat) })
  return $r
}
$os=Get-WmiObject Win32_OperatingSystem
$cs=Get-WmiObject Win32_ComputerSystem
$cv=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$ubr=$cv.UBR
$fqdn=$env:COMPUTERNAME
if($cs.PartOfDomain){ $fqdn=$env:COMPUTERNAME+'.'+$cs.Domain }
$ipc=@(Get-WmiObject Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True')
$gw=''; $pip=''; $dnss=@()
foreach($a in $ipc){
  if($a.DNSServerSearchOrder){ $dnss+=$a.DNSServerSearchOrder }
  if(-not $gw -and $a.DefaultIPGateway){
    foreach($g in $a.DefaultIPGateway){ if(-not $gw -and $g -match '^\d+\.\d+\.\d+\.\d+$'){ $gw=$g } }
    foreach($i in $a.IPAddress){ if(-not $pip -and $i -match '^\d+\.\d+\.\d+\.\d+$'){ $pip=$i } }
  }
}
if(-not $pip){ foreach($a in $ipc){ foreach($i in $a.IPAddress){ if(-not $pip -and $i -match '^\d+\.\d+\.\d+\.\d+$'){ $pip=$i } } } }
$lastBoot=$os.ConvertToDateTime($os.LastBootUpTime)

S 'IDENTITY'
$wid=[Security.Principal.WindowsIdentity]::GetCurrent()
$elev=(New-Object Security.Principal.WindowsPrincipal($wid)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$grp=(whoami /groups 2>$null) | Out-String
$inAdm=($grp -match 'S-1-5-32-544')
KV 'HOSTNAME' $env:COMPUTERNAME
KV 'FQDN' $fqdn
KV 'WHOAMI' (whoami)
KV 'ELEVATED' $elev
KV 'ADMIN_GROUP' $inAdm
Write-Output ('> whoami : '+(whoami))
Write-Output ('Elevated token (IsInRole Administrators) : '+$elev)
Write-Output ('Member of BUILTIN\Administrators (S-1-5-32-544) : '+$inAdm)
Write-Output ('Domain joined : '+$cs.PartOfDomain+' | Domain/Workgroup : '+$cs.Domain)
foreach($l in ($grp -split "`n")){ if($l -match 'S-1-5-32-544|Mandatory Label'){ Write-Output $l.Trim() } }

S 'OS'
$kern=$os.Version+' (Build '+$os.BuildNumber
if($ubr){ $kern=$kern+'.'+$ubr }
$kern=$kern+')'
KV 'OS' $os.Caption
KV 'KERNEL' $kern
KV 'ARCH' $os.OSArchitecture
Write-Output ('Caption        : '+$os.Caption)
Write-Output ('Version/Build  : '+$kern)
Write-Output ('Architecture   : '+$os.OSArchitecture)
Write-Output ('Install Date   : '+$os.ConvertToDateTime($os.InstallDate))
Write-Output ('Last Boot      : '+$lastBoot)
Write-Output ('Manufacturer   : '+$cs.Manufacturer+' / '+$cs.Model)
Write-Output ((cmd /c ver) | Out-String)

S 'IPCONFIG'
KV 'PRIMARY_IP' $pip
KV 'GATEWAY' $gw
KV 'DNS_SERVERS' ($dnss -join ', ')
Write-Output '> ipconfig /all'
Write-Output ((ipconfig /all) | Out-String)

S 'PING'
if($gw){
  $p=(ping -n 3 -w 1000 $gw) | Out-String
  $pr='FAIL'; if($p -match 'TTL='){ $pr='OK' }
  KV 'GW_PING' $pr
  Write-Output ('> ping -n 3 -w 1000 '+$gw)
  Write-Output $p
} else { KV 'GW_PING' 'NOGW'; Write-Output 'No default gateway configured' }

S 'DNS'
$fw='FAIL'; $fwv=''; $rv='FAIL'; $rvv=''
$n1=(nslookup $fqdn 2>&1) | Out-String
Write-Output ('> nslookup '+$fqdn); Write-Output $n1
# only the answer part (after Name:); with several A records the one of this VM counts
if($n1 -match '(?s)(?:Name|Nombre):\s+\S+(.*)'){
  $fa=@([regex]::Matches($matches[1],'(?<![\w:.])\d{1,3}(?:\.\d{1,3}){3}(?![\w:.])') | ForEach-Object { $_.Value })
  if($fa.Count){ $fw='OK'; $fwv=$fa[0]; if($fa -contains $pip){ $fwv=$pip } }
}
if($pip){
  $n2=(nslookup $pip 2>&1) | Out-String
  Write-Output ('> nslookup '+$pip); Write-Output $n2
  if($n2 -match '(?:Name|Nombre):\s+(\S+)'){ $rv='OK'; $rvv=$matches[1] }
}
KV 'DNS_FQDN' $fqdn
KV 'DNS_FWD' $fw
KV 'DNS_FWD_IP' $fwv
KV 'DNS_REV' $rv
KV 'DNS_REV_NAME' $rvv

S 'NIC'
$nas=@(Get-WmiObject Win32_NetworkAdapter | Where-Object { $_.NetConnectionID })
KV 'NIC_COUNT' $nas.Count
foreach($n in $nas){
  $sp='n/a'
  if($n.Speed -and ([double]$n.Speed -lt 1e12)){ $sp=([math]::Round([double]$n.Speed/1e9,1)).ToString()+' Gbps' }
  $st='Status '+$n.NetConnectionStatus
  if($n.NetConnectionStatus -eq 2){ $st='Connected' } elseif($n.NetConnectionStatus -eq 7 -or $n.NetConnectionStatus -eq 0){ $st='Disconnected' }
  Write-Output ($n.NetConnectionID+' | '+$n.Name+' | '+$st+' | Speed '+$sp+' | MAC '+$n.MACAddress)
  if($n.MACAddress){ KV ('NICMAC_'+(($n.MACAddress -replace '[:-]','').ToLower())) ($st+'|'+$sp+'|'+$n.NetConnectionID) }
}

S 'DISK'
if(Get-Command Get-Disk -ErrorAction SilentlyContinue){
  $dk=@(Get-Disk)
  foreach($x in $dk){ Write-Output ('Disk '+$x.Number+' | '+[math]::Round($x.Size/1GB,2)+' GB | Partition Style '+$x.PartitionStyle+' | '+$x.OperationalStatus+' | Offline '+$x.IsOffline+' | ReadOnly '+$x.IsReadOnly) }
  KV 'DISK_OFFLINE' (@($dk | Where-Object { $_.IsOffline }).Count)
  KV 'PART_STYLES' ((@($dk | ForEach-Object { 'Disk'+$_.Number+'='+$_.PartitionStyle })) -join ', ')
} else {
  $pt=@(Get-WmiObject Win32_DiskPartition)
  $ps=@{}
  foreach($p in $pt){ $s='MBR'; if($p.Type -match 'GPT'){ $s='GPT' }; $ps['Disk'+$p.DiskIndex]=$s }
  KV 'DISK_OFFLINE' 0
  KV 'PART_STYLES' ((@($ps.Keys | ForEach-Object { $_+'='+$ps[$_] })) -join ', ')
  Write-Output ((Get-WmiObject Win32_DiskDrive | Select-Object Index,Model,Size,Partitions | Format-Table -AutoSize) | Out-String -Width 300)
}
$ld=@(Get-WmiObject Win32_LogicalDisk -Filter 'DriveType=3')
$vu=@(); $vf=@()
foreach($l in $ld){
  $sz=[math]::Round($l.Size/1GB,2); $fr=[math]::Round($l.FreeSpace/1GB,2); $u=0
  if($l.Size){ $u=[math]::Round(100-($l.FreeSpace*100/$l.Size),1) }
  Write-Output ($l.DeviceID+'\ | '+$l.FileSystem+' | Size '+$sz+' GB | Free '+$fr+' GB | Used '+$u+'%')
  $vu+=($l.DeviceID+'\='+$u); $vf+=($l.DeviceID+'\:'+$l.FileSystem)
}
KV 'VOLUSE' ($vu -join ';')
KV 'VOLUMES' ($vf -join ', ')

S 'VIRTIO'
$vp='(?i)virtio|qemu|^vioscsi$|^viostor$|^netkvm$|^balloon$|^blnsvr$|^vioser$|^viorng$|^vioinput$|^viofs$|^fwcfg$|^pvpanic$'
$va=@(Get-Apps '(?i)virtio|qemu|spice')
$vs=@(Get-Svcs $vp)
KV 'VIRTIO_APPS' $va.Count
KV 'VIRTIO_SVCS' $vs.Count
KV 'VIRTIO_RUNNING' (@($vs | Where-Object { $_.State -eq 'Running' }).Count)
foreach($x in $va){ Write-Output ('Installed program : '+$x.DisplayName+' '+$x.DisplayVersion) }
foreach($x in $vs){ Write-Output ('Service/Driver    : '+$x.Name+' ('+$x.DisplayName+') | State '+$x.State+' | StartMode '+$x.StartMode) }
if(-not $va.Count -and -not $vs.Count){ Write-Output 'No VirtIO / QEMU programs, services or drivers found' }

S 'RMS'
$ra=@(Get-Apps $RMS)
$rs=@(Get-WmiObject Win32_Service | Where-Object { $_.Name -eq 'RMService' -or $_.DisplayName -eq 'RMS Migration Service' -or $_.Name -match $RMS -or $_.DisplayName -match $RMS })
KV 'RMS_APPS' $ra.Count
KV 'RMS_SVCS' $rs.Count
KV 'RMS_RUNNING' (@($rs | Where-Object { $_.State -eq 'Running' }).Count)
KV 'RMS_NAMES' ((@($ra | ForEach-Object { $_.DisplayName+' '+$_.DisplayVersion })) -join '; ')
KV 'RMS_SVCLIST' ((@($rs | ForEach-Object { $_.Name+'='+$_.State+'/'+$_.StartMode })) -join '; ')
KV 'RMS_COLLECTED' 'Yes'
foreach($x in $ra){ Write-Output ('Installed program : '+$x.DisplayName+' '+$x.DisplayVersion) }
foreach($x in $rs){ Write-Output ('Service : '+$x.Name+' ('+$x.DisplayName+') | State '+$x.State+' | StartMode '+$x.StartMode) }
if(-not $ra.Count -and -not $rs.Count){ Write-Output ('No matching RiverMeadow registered program or service: '+$RMS) }
S 'ZABBIX'
$za=@(Get-Apps '(?i)zabbix')
$zs=@(Get-WmiObject Win32_Service | Where-Object { $_.Name -match '(?i)^zabbix(?:[ _-]?agent(?:[ _-]?2)?)?$' -or $_.DisplayName -match '(?i)^zabbix agent(?: 2)?$' })
KV 'ZBX_APPS' $za.Count
KV 'ZBX_SVCS' $zs.Count
KV 'ZBX_RUNNING' (@($zs | Where-Object { $_.State -eq 'Running' }).Count)
KV 'ZBX_NAMES' ((@($za | ForEach-Object { $_.DisplayName+' '+$_.DisplayVersion })) -join '; ')
KV 'ZBX_SVCLIST' ((@($zs | ForEach-Object { $_.Name+'='+$_.State+'/'+$_.StartMode })) -join '; ')
KV 'ZBX_COLLECTED' 'Yes'
foreach($x in $za){ Write-Output ('Installed Zabbix program: '+$x.DisplayName+' '+$x.DisplayVersion) }
foreach($x in $zs){ Write-Output ('Zabbix service: '+$x.Name+' ('+$x.DisplayName+') | State '+$x.State+' | StartMode '+$x.StartMode) }
S 'COMMVAULT'
$ca=@(Get-Apps '(?i)commvault'); $cs2=@(Get-Svcs '(?i)commvault|^GxCVD|^GxClMgrS|^GxFWD|^GxBlr|^GXMMM')
KV 'CV_APPS' $ca.Count
KV 'CV_SVCS' $cs2.Count
KV 'CV_RUNNING' (@($cs2 | Where-Object { $_.State -eq 'Running' }).Count)
KV 'CV_NAMES' ((@($ca | ForEach-Object { $_.DisplayName+' '+$_.DisplayVersion })) -join '; ')
KV 'CV_SVCLIST' ((@($cs2 | ForEach-Object { $_.Name+'='+$_.State })) -join '; ')
foreach($x in $ca){ Write-Output ('Installed program : '+$x.DisplayName+' '+$x.DisplayVersion) }
foreach($x in $cs2){ Write-Output ('Service           : '+$x.Name+' ('+$x.DisplayName+') | State '+$x.State+' | StartMode '+$x.StartMode) }
if(-not $ca.Count -and -not $cs2.Count){ Write-Output 'CommVault agent not found' }

S 'ROUTES'
$pr=@(); $rk='HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\PersistentRoutes'
if(Test-Path $rk){ $pr=@((Get-Item $rk).GetValueNames() | Where-Object { $_ }) }
KV 'PERSIST_ROUTES' ($pr -join ';')
Write-Output '> route print -4'
Write-Output ((route print -4) | Out-String)

S 'ROLES'
Import-Module ServerManager -ErrorAction SilentlyContinue
if(Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue){
  $rf=@(Get-WindowsFeature | Where-Object { $_.Installed -and $_.FeatureType -eq 'Role' })
  KV 'ROLES' ((@($rf | ForEach-Object { $_.DisplayName })) -join ', ')
  foreach($x in $rf){ Write-Output ('Role    : '+$x.DisplayName+' ['+$x.Name+']') }
} else { KV 'ROLES' 'N/A (ServerManager not available)' }
$sql=@(Get-WmiObject Win32_Service | Where-Object { $_.Name -match '^MSSQL\$|^MSSQLSERVER$' })
KV 'SQL' ((@($sql | ForEach-Object { $_.Name+'('+$_.State+')' })) -join ', ')
foreach($x in $sql){ Write-Output ('SQL     : '+$x.Name+' | '+$x.State+' | '+$x.StartMode) }

S 'TIME'
$tzid=''; $tzn=''; $off=''
try{ $tz=[TimeZoneInfo]::Local; $tzid=$tz.Id; $tzn=$tz.DisplayName; $o=$tz.GetUtcOffset((Get-Date)); $sg='+'; if($o.Ticks -lt 0){ $sg='-' }; $off=('UTC'+$sg+('{0:00}:{1:00}' -f [math]::Abs($o.Hours),[math]::Abs($o.Minutes))) }catch{ $tzid=((tzutil /g) | Out-String).Trim() }
$w32=(w32tm /query /status) | Out-String
$ls=''; if($w32 -match 'Last Successful Sync Time:\s*(.+)'){ $ls=$matches[1].Trim() }
KV 'TZ_ID' $tzid
KV 'TZ_NAME' $tzn
KV 'UTC_OFFSET' $off
KV 'LOCAL_TIME' ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
KV 'NTP_SOURCE' (((w32tm /query /source) 2>$null | Out-String).Trim())
KV 'NTP_LASTSYNC' $ls
Write-Output ('Local time : '+(Get-Date).ToString('yyyy-MM-dd HH:mm:ss')+' | TZ : '+$tzn+' | '+$off)
Write-Output '> w32tm /query /status'
Write-Output $w32

S 'REBOOT'
$rr=@()

# Authoritative Windows reboot indicators
if(Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'){
  $rr+='Component Based Servicing (CBS) RebootPending'
}
if(Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'){
  $rr+='Windows Update RebootRequired'
}

$an=(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -ErrorAction SilentlyContinue).ComputerName
$pn=(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -ErrorAction SilentlyContinue).ComputerName
if($an -and $pn -and ($an -ne $pn)){
  $rr+=('Computer rename pending ('+$an+' -> '+$pn+')')
}
if(Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\JoinDomain'){
  $rr+='Domain join pending'
}
try{
  $cc=Invoke-WmiMethod -Namespace 'root\ccm\clientsdk' -Class CCM_ClientUtilities -Name DetermineIfRebootPending -ErrorAction Stop
  if($cc.RebootPending -or $cc.IsHardRebootPending){ $rr+='SCCM client reboot pending' }
}catch{}

# Keep PendingFileRenameOperations visible, but do not use it alone as a reboot decision.
$pf=@(
  (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations |
  Where-Object { $_ }
)

$pend='No'; if($rr.Count){ $pend='Yes' }
$upd=[math]::Round(((Get-Date)-$lastBoot).TotalDays,1)
KV 'PENDING_REBOOT' $pend
KV 'REBOOT_REASONS' ($rr -join '; ')
KV 'LAST_BOOT' ($lastBoot.ToString('yyyy-MM-dd HH:mm:ss'))
KV 'UPTIME_DAYS' $upd
KV 'PENDING_FILE_RENAMES' $pf.Count
Write-Output ('Pending reboot : '+$pend)
if($rr.Count){
  Write-Output 'Authoritative reboot reason(s):'
  foreach($x in $rr){ Write-Output (' - '+$x) }
}else{
  Write-Output 'No authoritative Windows reboot requirement detected.'
}
if($pf.Count){
  Write-Output ('PendingFileRenameOperations : '+$pf.Count+' entrie(s) detected - informational only')
  foreach($x in @($pf | Select-Object -First 20)){ Write-Output ('   '+$x) }
}
Write-Output ('Last boot : '+$lastBoot+' | Uptime : '+$upd+' days')
'@

$LinuxGuestTemplate = @'
export LC_ALL=C
export PATH=$PATH:/usr/sbin:/sbin:/usr/local/bin
RMS='__RMSPATTERN__'
S(){ echo "@@@SEC:$1"; }
KV(){ printf '##KV:%s=%s\n' "$1" "$(printf '%s' "$2" | tr '\n\r' '  ')"; }
SUDO=''
if [ "$(id -u)" != "0" ] && sudo -n true 2>/dev/null; then SUDO='sudo -n'; fi

S IDENTITY
KV HOSTNAME "$(hostname -s 2>/dev/null || hostname)"
FQDN=$(hostname -f 2>/dev/null || hostname)
KV FQDN "$FQDN"
KV WHOAMI "$(whoami)"
KV UID "$(id -u)"
if [ "$(id -u)" = "0" ]; then KV ROOT Yes; else KV ROOT No; fi
if sudo -n true 2>/dev/null; then KV SUDO Yes; else KV SUDO No; fi
echo "> id"; id

S OS
[ -f /etc/os-release ] && . /etc/os-release
OSN="${PRETTY_NAME:-$(cat /etc/redhat-release 2>/dev/null)}"
KV OS "$OSN"
KV KERNEL "$(uname -r)"
KV ARCH "$(uname -m)"
echo "> cat /etc/os-release"; cat /etc/os-release 2>/dev/null
echo "> uname -a"; uname -a
echo "> uptime"; uptime

S IPCONFIG
GW=$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')
PIP=$(ip -4 route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
[ -z "$PIP" ] && PIP=$(hostname -I 2>/dev/null | awk '{print $1}')
KV PRIMARY_IP "$PIP"
KV GATEWAY "$GW"
KV DNS_SERVERS "$(awk '/^nameserver/{printf "%s ",$2}' /etc/resolv.conf 2>/dev/null)"
echo "> ip -4 addr"; ip -4 addr 2>/dev/null
echo "> ip route"; ip route 2>/dev/null
echo "> cat /etc/resolv.conf"; cat /etc/resolv.conf 2>/dev/null

S PING
if [ -n "$GW" ]; then
  echo "> ping -c 3 -W 2 $GW"
  if ping -c 3 -W 2 "$GW" 2>&1; then KV GW_PING OK; else KV GW_PING FAIL; fi
else KV GW_PING NOGW; echo "No default gateway configured"; fi

S DNS
# Forward = hostname -> IP, reverse = IP -> hostname. The real DNS servers are asked directly: the systemd-resolved
# stub (127.0.0.53) also answers from /etc/hosts, e.g. 127.0.1.1 for the own hostname on Ubuntu.
HN=$(hostname -s 2>/dev/null || hostname)
DNSV=$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null)
case " $(echo $DNSV) " in *" 127.0.0.53 "*)
  up=$(awk '/^nameserver/{print $2}' /run/systemd/resolve/resolv.conf 2>/dev/null); [ -n "$up" ] && DNSV=$up;;
esac
NAMES=$FQDN; [ "$HN" != "$FQDN" ] && NAMES="$FQDN $HN"
TOOL=''; for t in dig nslookup host; do command -v $t >/dev/null 2>&1 && { TOOL=$t; break; }; done
q_fwd() { case $TOOL in
  dig) dig +short +search +time=2 +tries=1 "@$2" "$1" A 2>/dev/null | grep -E '^[0-9.]+$';;
  nslookup) nslookup -timeout=2 -retry=1 "$1" "$2" 2>/dev/null | awk '/^Name:/{f=1;next} f&&/^Address/{print $2}' | grep -E '^[0-9.]+$';;
  host) host -W 2 -t A "$1" "$2" 2>/dev/null | awk '/has address/{print $4}';;
esac; }
q_rev() { case $TOOL in
  dig) dig +short +time=2 +tries=1 -x "$1" "@$2" 2>/dev/null | grep -v '^;';;
  nslookup) nslookup -timeout=2 -retry=1 "$1" "$2" 2>/dev/null | awk -F'name = ' '/name = /{print $2}';;
  host) host -W 2 "$1" "$2" 2>/dev/null | awk '/pointer/{print $5}';;
esac | head -1 | sed 's/\.$//'; }
fwd=''; rev=''; src=''; used=$FQDN
if [ -n "$TOOL" ] && [ -n "$DNSV" ]; then
  for sv in $(echo "$DNSV" | head -3); do
    if [ -z "$fwd" ]; then for nm in $NAMES; do
      a=$(q_fwd "$nm" "$sv"); echo "> $TOOL $nm (DNS server $sv)"; echo "${a:-<no answer>}"
      [ -n "$a" ] || continue
      # several A records: the one of this VM counts
      fwd=$(echo "$a" | grep -Fx -- "$PIP" | head -1); [ -n "$fwd" ] || fwd=$(echo "$a" | head -1)
      used=$nm; break
    done; fi
    if [ -z "$rev" ] && [ -n "$PIP" ]; then rev=$(q_rev "$PIP" "$sv"); echo "> $TOOL $PIP (DNS server $sv)"; echo "${rev:-<no answer>}"; fi
    src="${src:+$src, }$sv"
    [ -n "$fwd" ] && [ -n "$rev" ] && break
  done
  src="DNS server $src"
  [ -z "$fwd" ] && KV DNS_LOCAL "$(getent ahostsv4 "$HN" 2>/dev/null | awk 'NR==1{print $1}')"
else
  echo "> getent (no dig/nslookup/host or no DNS server configured - result may come from /etc/hosts)"
  src='system resolver, may be /etc/hosts - dig/nslookup/host or DNS server missing'
  for nm in $NAMES; do
    a=$(getent ahostsv4 "$nm" 2>/dev/null | awk '$1!~/^127\./{print $1}' | sort -u); [ -n "$a" ] || continue
    fwd=$(echo "$a" | grep -Fx -- "$PIP" | head -1); [ -n "$fwd" ] || fwd=$(echo "$a" | head -1)
    used=$nm; break
  done
  [ -n "$PIP" ] && rev=$(getent hosts "$PIP" 2>/dev/null | awk 'NR==1{print $2}')
  echo "fwd: $fwd"; echo "rev: $rev"
fi
KV DNS_SOURCE "$src"
KV DNS_FQDN "$used"
if [ -n "$fwd" ]; then KV DNS_FWD OK; else KV DNS_FWD FAIL; fi
KV DNS_FWD_IP "$fwd"
if [ -n "$rev" ]; then KV DNS_REV OK; else KV DNS_REV FAIL; fi
KV DNS_REV_NAME "$rev"

S NIC
n=0
for d in /sys/class/net/*; do
  i=$(basename "$d")
  case "$i" in lo|docker*|veth*|virbr*|br-*|cni*|flannel*|tun*) continue;; esac
  n=$((n+1))
  st=$(cat "$d/operstate" 2>/dev/null); sp=$(cat "$d/speed" 2>/dev/null); mac=$(cat "$d/address" 2>/dev/null)
  drv=$(readlink "$d/device/driver" 2>/dev/null); drv=${drv##*/}
  echo "$i | state $st | speed ${sp:-n/a} Mb/s | MAC $mac | driver ${drv:-n/a}"
  KV "NICMAC_$(echo "$mac" | tr -d ':' | tr 'A-F' 'a-f')" "$st|${sp:-n/a} Mb/s|$i"
done
KV NIC_COUNT "$n"

S DISK
echo "> lsblk"; lsblk -o NAME,SIZE,TYPE,FSTYPE,PTTYPE,MOUNTPOINT 2>/dev/null || lsblk 2>/dev/null
KV PART_STYLES "$(lsblk -dno NAME,PTTYPE 2>/dev/null | awk '$1!~/^(sr|loop|fd)/{p=$2; if(p=="") p="none"; printf "%s=%s ",$1,p}')"
echo "> df -PTh"; df -PTh -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null
KV VOLUSE "$(df -PT -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1{u=$6; gsub("%","",u); printf "%s=%s;",$7,u}')"
KV VOLUMES "$(df -PT -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1{printf "%s:%s, ",$7,$2}')"
KV DISK_OFFLINE 0
echo "> /etc/fstab"; grep -v '^#' /etc/fstab 2>/dev/null | grep -v '^$'

S VIRTIO
vm=$(lsmod 2>/dev/null | grep -i virtio)
echo "> lsmod | grep -i virtio"; echo "${vm:-none}"
qp=''
if command -v rpm >/dev/null 2>&1; then qp=$(rpm -qa 2>/dev/null | grep -iE 'qemu-guest-agent|spice-vdagent')
elif command -v dpkg >/dev/null 2>&1; then qp=$(dpkg -l 2>/dev/null | awk '/^ii/{print $2"-"$3}' | grep -iE 'qemu-guest-agent|spice-vdagent'); fi
echo "> installed QEMU/SPICE packages"; echo "${qp:-none}"
qs=$(systemctl is-active qemu-guest-agent 2>/dev/null); echo "qemu-guest-agent service: ${qs:-not present}"
KV VIRTIO_APPS "$(printf '%s' "$qp" | grep -c .)"
if [ "$qs" = "active" ]; then KV VIRTIO_SVCS 1; KV VIRTIO_RUNNING 1; else KV VIRTIO_SVCS 0; KV VIRTIO_RUNNING 0; fi
KV VIRTIO_MODS "$(printf '%s' "$vm" | grep -c .)"

S RMS
# Package and known installation directory evidence (no process alone proves installation).
r1=$(ls -d /opt/*rivermeadow* /opt/*RiverMeadow* /opt/rms* /usr/local/*rivermeadow* 2>/dev/null)
rp=''
if command -v rpm >/dev/null 2>&1; then rp=$(rpm -qa 2>/dev/null | grep -iE "$RMS" || true); fi
if command -v dpkg-query >/dev/null 2>&1; then rd=$(dpkg-query -W -f='${binary:Package} ${db:Status-Abbrev}\n' 2>/dev/null | grep -iE "$RMS" | grep -E ' ii *$' || true); rp=$(printf '%s\n%s' "$rp" "$rd" | grep .); fi
units=''
if command -v systemctl >/dev/null 2>&1; then
  u1=$(systemctl list-units --all --type=service --no-legend --no-pager 2>/dev/null | awk '{print $1}' | grep -iE "$RMS" || true)
  u2=$(systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null | awk '{print $1}' | grep -iE "$RMS" || true)
  units=$(printf '%s\n%s\n' "$u1" "$u2" | grep -E '\.service$' | sort -u)
fi
svc_count=0; running_count=0; svc_list=''
while IFS= read -r unit; do
  [ -n "$unit" ] || continue
  svc_count=$((svc_count+1))
  state=$(systemctl is-active "$unit" 2>/dev/null || true)
  [ "$state" = active ] && running_count=$((running_count+1))
  svc_list="${svc_list}${unit}=${state}; "
  echo "Service : $unit | State ${state:-unknown}"
done <<EOF_RMS_UNITS
$units
EOF_RMS_UNITS
echo '> installation directories'; echo "${r1:-none}"
echo '> installed packages'; printf '%s\n' "${rp:-none}"
echo '> service units'; echo "${units:-none}"
app_count=$(printf '%s\n%s\n' "$r1" "$rp" | grep -c .)
KV RMS_APPS "$app_count"
KV RMS_SVCS "$svc_count"
KV RMS_RUNNING "$running_count"
KV RMS_NAMES "$(printf '%s\n%s' "$r1" "$rp" | tr '\n' ';')"
KV RMS_SVCLIST "$svc_list"
if command -v systemctl >/dev/null 2>&1; then KV RMS_COLLECTED Yes; else KV RMS_COLLECTED No; echo 'systemctl unavailable'; fi
S ZABBIX
zp=''
if command -v rpm >/dev/null 2>&1; then zp=$(rpm -qa 2>/dev/null | grep -iE '^zabbix-agent(2)?([.-]|$)' || true); fi
if command -v dpkg-query >/dev/null 2>&1; then zd=$(dpkg-query -W -f='${binary:Package} ${db:Status-Abbrev}\n' 2>/dev/null | grep -iE '^zabbix-agent(2)? ' | grep -E ' ii *$' || true); zp=$(printf '%s\n%s' "$zp" "$zd" | grep .); fi
zunits=''
if command -v systemctl >/dev/null 2>&1; then
  zunits=$( { systemctl list-units --all --type=service --no-legend --no-pager 2>/dev/null; systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null; } | awk '{print $1}' | grep -iE '^zabbix-agent(2)?\.service$' | sort -u)
fi
zc=0; zr=0; zl=''
while IFS= read -r unit; do
  [ -n "$unit" ] || continue
  zc=$((zc+1)); state=$(systemctl is-active "$unit" 2>/dev/null || true)
  [ "$state" = active ] && zr=$((zr+1))
  zl="${zl}${unit}=${state}; "
  echo "Zabbix service: $unit | State ${state:-unknown}"
done <<EOF_ZBX
$zunits
EOF_ZBX
echo 'Zabbix installed packages:'; printf '%s\n' "${zp:-none}"
KV ZBX_APPS "$(printf '%s\n' "$zp" | grep -c .)"
KV ZBX_SVCS "$zc"
KV ZBX_RUNNING "$zr"
KV ZBX_NAMES "$(printf '%s' "$zp" | tr '\n' ';')"
KV ZBX_SVCLIST "$zl"
if command -v systemctl >/dev/null 2>&1; then KV ZBX_COLLECTED Yes; else KV ZBX_COLLECTED No; fi
S COMMVAULT
c1=$(ls -d /opt/commvault /opt/commvault* /etc/CommVaultRegistry 2>/dev/null)
c2=$(systemctl list-units --all --type=service --no-pager --no-legend 2>/dev/null | grep -i commvault)
c3=$(ps -eo pid,user,args 2>/dev/null | grep -iE 'cvd|cvlaunchd|commvault' | grep -v -e grep -e precheck_)
echo "> install dirs"; echo "${c1:-none}"
echo "> services"; echo "${c2:-none}"
echo "> processes"; echo "${c3:-none}"
if command -v commvault >/dev/null 2>&1; then echo "> commvault status"; $SUDO commvault status 2>&1 | head -40; fi
KV CV_APPS "$(printf '%s' "$c1" | grep -c .)"
KV CV_SVCS "$(printf '%s' "$c2" | grep -c .)"
KV CV_RUNNING "$(printf '%s' "$c3" | grep -c .)"
KV CV_NAMES "$(printf '%s' "$c1" | tr '\n' ';')"
KV CV_SVCLIST "$(printf '%s' "$c2" | awk '{print $1"="$3"/"$4}' | tr '\n' ';')"

S ROUTES
echo "> ip route"; ip -4 route 2>/dev/null
# dest,gateway pairs (dest without /32 suffix for host routes)
KV ROUTES_ACTIVE "$(ip -4 route 2>/dev/null | awk '{d=$1; sub("/32$","",d); g=""; for(i=1;i<NF;i++) if($i=="via") g=$(i+1); printf "%s,%s;",d,g}')"
pr=''
for f in /etc/sysconfig/network-scripts/route-* /etc/sysconfig/network/routes /etc/sysconfig/network/ifroute-*; do
  [ -f "$f" ] || continue
  echo "> $f"; cat "$f"
  # "10.1.1.1/32 via 10.2.2.2 dev eth0" (RHEL)  or  "10.1.1.1 10.2.2.2 255.255.255.255 eth0" (SUSE)
  pr="$pr$(grep -E '^[0-9]' "$f" | awk '{d=$1; sub("/32$","",d); if($2=="via") g=$3; else g=$2; printf "%s,%s;",d,g}')"
  # ifcfg style ADDRESS0=/GATEWAY0=
  for n in $(grep -oE '^ADDRESS[0-9]+' "$f" | sed 's/ADDRESS//'); do
    a=$(grep -E "^ADDRESS$n=" "$f" | cut -d= -f2 | tr -d '"'); g=$(grep -E "^GATEWAY$n=" "$f" | cut -d= -f2 | tr -d '"')
    pr="$pr$a,$g;"
  done
done
if ls /etc/netplan/*.yaml >/dev/null 2>&1; then echo "> netplan routes"; grep -A2 -E 'to:' /etc/netplan/*.yaml; pr="$pr$(cat /etc/netplan/*.yaml 2>/dev/null | tr -d "\"'" | awk 'function out(){if(d!="")printf "%s,%s;",d,g; d="";g=""} /^ *- /{out()} / to:/{d=$NF; sub("/32$","",d)} / via:/{g=$NF} END{out()}')"; fi
if command -v nmcli >/dev/null 2>&1; then
  for c in $(nmcli -t -f NAME con show --active 2>/dev/null | tr ' ' '#'); do
    cn=$(echo "$c" | tr '#' ' '); r=$(nmcli -g ipv4.routes con show "$cn" 2>/dev/null)
    [ -n "$r" ] && echo "nmcli [$cn] ipv4.routes: $r" && pr="$pr$(echo "$r" | tr ',' '\n' | awk '{d=$1; sub("/32$","",d); printf "%s,%s;",d,$2}')"
  done
fi
KV PERSIST_ROUTES "$pr"

S ROLES
svc=$(systemctl list-units --type=service --state=running --no-pager --no-legend 2>/dev/null | awk '{print $1}' | sed 's/\.service$//')
KV ROLES "$(echo "$svc" | grep -iE 'httpd|nginx|apache|mysql|mariadb|postgres|oracle|mongod|docker|containerd|tomcat|jboss|wildfly|named|smb|nfs|vsftpd|postfix|haproxy|redis|kafka|elasticsearch|sssd|crond|sshd' | tr '\n' ',')"
echo "> running services"; echo "$svc"

S TIME
tz=$(timedatectl show -p Timezone --value 2>/dev/null)
[ -z "$tz" ] && tz=$(timedatectl 2>/dev/null | awk -F': ' '/Time zone/{print $2}' | awk '{print $1}')
[ -z "$tz" ] && tz=$(readlink /etc/localtime 2>/dev/null | sed 's#.*/zoneinfo/##')
[ -z "$tz" ] && tz=$(cat /etc/timezone 2>/dev/null)
KV TZ_ID "$tz"
KV TZ_NAME "$tz ($(date +%Z))"
KV UTC_OFFSET "UTC$(date +%:z 2>/dev/null || date +%z)"
KV LOCAL_TIME "$(date '+%Y-%m-%d %H:%M:%S')"
ntp=$(chronyc -n sources 2>/dev/null | awk '/^\^\*/{print $2}')
[ -z "$ntp" ] && ntp=$(ntpq -pn 2>/dev/null | awk '/^\*/{print substr($1,2)}')
KV NTP_SOURCE "${ntp:-unknown}"
KV NTP_LASTSYNC "synchronized=$(timedatectl 2>/dev/null | awk -F': ' '/synchronized/{print $2; exit}')"
echo "Local time: $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "> timedatectl"; timedatectl 2>/dev/null
echo "> chronyc sources"; chronyc -n sources 2>/dev/null

S REBOOT
rs=''
[ -f /var/run/reboot-required ] && rs="$rs /var/run/reboot-required present;"
if command -v needs-restarting >/dev/null 2>&1; then $SUDO needs-restarting -r >/dev/null 2>&1; [ $? -eq 1 ] && rs="$rs needs-restarting -r reports reboot required;"; fi
lk=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's#/boot/vmlinuz-##' | grep -v rescue | sort -V | tail -1)
[ -n "$lk" ] && [ "$lk" != "$(uname -r)" ] && rs="$rs newer kernel installed ($lk) than running ($(uname -r));"
if [ -n "$rs" ]; then KV PENDING_REBOOT Yes; else KV PENDING_REBOOT No; fi
KV REBOOT_REASONS "$rs"
KV LAST_BOOT "$(uptime -s 2>/dev/null || who -b 2>/dev/null | awk '{print $3" "$4}')"
KV UPTIME_DAYS "$(awk '{printf "%.1f",$1/86400}' /proc/uptime 2>/dev/null)"
echo "Running kernel        : $(uname -r)"
echo "Latest installed kernel: ${lk:-n/a}"
echo "Reasons               : ${rs:-none}"
echo "> uptime"; uptime
'@

function Get-GuestScript([string]$OsType) {
    if ($OsType -eq 'Windows') { return $WinGuestTemplate.Replace('__RMSPATTERN__', $RmsPattern.Replace("'", "''")) }
    return (($LinuxGuestTemplate.Replace('__RMSPATTERN__', $RmsPattern.Replace("'", "'\''"))) -replace "`r", '')
}

function ConvertFrom-GuestOutput([string]$Text) {
    $kv = @{}; $sec = @{}; $cur = '_'; $sb = New-Object System.Text.StringBuilder
    foreach ($l in ($Text -split "\r?\n")) {
        $l = $l.TrimStart([char]0xFEFF)
        if ($l -match '^##KV:([^=]+)=(.*)$') { $kv[$matches[1].Trim()] = $matches[2].Trim(); continue }
        if ($l -match '^@@@SEC:(\S+)') { $sec[$cur] = $sb.ToString().TrimEnd(); $cur = $matches[1]; $sb = New-Object System.Text.StringBuilder; continue }
        [void]$sb.AppendLine($l)
    }
    $sec[$cur] = $sb.ToString().TrimEnd()
    return @{ KV = $kv; SEC = $sec }
}

# ----------------------------------------------------------------------------------------------
# Credentials
# ----------------------------------------------------------------------------------------------
$script:ProfileCreds = @{}
function Get-GuestCred([string]$OsType, [string]$ProfileName = '') {
    # A profile named in the VM list (GuestCredProfile) wins over the common Windows / Linux login.
    $common = 'linux_root'; if ($OsType -eq 'Windows') { $common = 'win_local' }
    if ($ProfileName -and $ProfileName -ne $common) {
        if (-not $script:ProfileCreds.ContainsKey($ProfileName)) {
            $pc = Import-StoredCredential $ProfileName
            if (-not $pc) { $pc = Get-Credential -Message "$OsType VM login  [profile: $ProfileName]" }
            $script:ProfileCreds[$ProfileName] = $pc
        }
        return $script:ProfileCreds[$ProfileName]
    }
    if ($OsType -eq 'Windows') {
        if (-not $script:WindowsCredential) { $script:WindowsCredential = Get-Credential -Message 'Windows VM login (local admin e.g. .\Administrator, or DOMAIN\user)' }
        return $script:WindowsCredential
    }
    if (-not $script:LinuxCredential) { $script:LinuxCredential = Get-Credential -Message 'Linux VM login (root or sudo user)' }
    return $script:LinuxCredential
}
function Get-CredVariants([pscredential]$Cred, [string]$Hostname, [string]$OsType) {
    $list = New-Object System.Collections.ArrayList
    $seen = @{}
    $user = $Cred.UserName
    $names = @($user)
    if ($OsType -eq 'Windows') {
        $plain = $user
        if ($plain -like '.\*') { $plain = $plain.Substring(2); $names = @($plain) }
        if ($plain -notmatch '[\\@]' -and $Hostname) { $names += ("$Hostname\$plain") }
    } else {
        # Windows-style names: a Linux guest usually knows the account by its short name only.
        $short = (($user -split '\\')[-1] -split '@')[0]
        if ($user -match '^\.?\\') { $names = @($short) } elseif ($short) { $names += $short }
    }
    foreach ($n in $names) {
        if ($seen.ContainsKey($n.ToLower())) { continue }
        $seen[$n.ToLower()] = 1
        [void]$list.Add((New-Object System.Management.Automation.PSCredential($n, $Cred.Password)))
    }
    return , $list
}

# ----------------------------------------------------------------------------------------------
# ESXi pre-flight
# ----------------------------------------------------------------------------------------------
$script:EsxiCache = @{}
function Test-EsxiReach($VMHost) {
    $n = $VMHost.Name
    if ($script:EsxiCache.ContainsKey($n)) { return $script:EsxiCache[$n] }
    $r = @{ Ok = $false; Hint = ''; Info = ''; Name = $n; MgmtIp = '' }
    $mgmt = $null
    try { $mgmt = (Get-VMHostNetworkAdapter -VMHost $VMHost -VMKernel -ErrorAction Stop | Where-Object { $_.ManagementTrafficEnabled } | Select-Object -First 1).IP } catch { }
    $r.MgmtIp = $mgmt
    $ips = $null
    if ($n -match '^\d+\.\d+\.\d+\.\d+$') { $ips = $n }
    else { try { $ips = (([System.Net.Dns]::GetHostAddresses($n) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1).IPAddressToString) } catch { } }
    if (-not $ips -and $UpdateHostsFile -and $mgmt) {
        try {
            $hf = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
            Add-Content -Path $hf -Value ("`r`n{0}`t{1}`t# added by VMware-PreCheck {2}" -f $mgmt, $n, (Get-Date -Format 'yyyy-MM-dd')) -ErrorAction Stop
            ipconfig /flushdns | Out-Null
            Start-Sleep -Seconds 1
            try { $ips = (([System.Net.Dns]::GetHostAddresses($n) | Select-Object -First 1).IPAddressToString) } catch { }
            Write-Log "Hosts file entry added: $mgmt $n" 'OK'
        } catch { Write-Log "Could not update hosts file (run PowerShell as Administrator): $($_.Exception.Message)" 'WARN' }
    }
    if (-not $ips) {
        $r.Hint = "ESXi host '$n' is not resolvable from this jump host (causes 'The requested name is valid, but no data of the requested type was found'). Add to C:\Windows\System32\drivers\etc\hosts : $mgmt  $n   (or re-run with -UpdateHostsFile as Administrator)"
    } elseif (-not (Test-Tcp $n 443 5000)) {
        $r.Hint = "TCP 443 from this jump host to ESXi '$n' ($ips) is blocked - required for VMware Tools guest operations. Open firewall jump host -> ESXi:443."
    } else {
        $r.Ok = $true; $r.Info = "ESXi '$n' resolves to $ips and TCP 443 is reachable"
    }
    $script:EsxiCache[$n] = $r
    return $r
}

# ----------------------------------------------------------------------------------------------
# VMware Tools execution: copy script to guest -> run (ExecutionPolicy Bypass) -> copy output back
# ----------------------------------------------------------------------------------------------
function Invoke-ToolsGuestScript {
    param($VM, [string]$OsType, [string]$ScriptText, [pscredential]$Cred)
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $localDir = Join-Path $env:TEMP "precheck_$id"
    New-Item -ItemType Directory -Path $localDir -Force | Out-Null
    $r = $null; $out = ''; $stage = 'copy script to guest'; $copied = $false; $cleaned = $false
    $gScript = ''; $gOut = ''
    try {
        if ($OsType -eq 'Windows') {
            $gDir    = $WindowsGuestTemp.TrimEnd('\')
            $gScript = "$gDir\precheck_$id.ps1"
            $gOut    = "$gDir\precheck_$id.txt"
            $lScript = Join-Path $localDir "precheck_$id.ps1"
            [IO.File]::WriteAllText($lScript, $ScriptText, (New-Object Text.UTF8Encoding($true)))
            Copy-VMGuestFile -Source $lScript -Destination $gScript -VM $VM -LocalToGuest -GuestCredential $Cred -Force -ErrorAction Stop -WarningAction SilentlyContinue
            $copied = $true
            $stage = 'run script in guest'
            $cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$gScript`" > `"$gOut`" 2>&1"
            $r = Invoke-VMScript -VM $VM -ScriptText $cmd -ScriptType Bat -GuestCredential $Cred -ToolsWaitSecs 120 -ErrorAction Stop -WarningAction SilentlyContinue
            $stage = 'copy output from guest'
            Copy-VMGuestFile -Source $gOut -Destination $localDir -VM $VM -GuestToLocal -GuestCredential $Cred -Force -ErrorAction Stop -WarningAction SilentlyContinue
            $lOut = Join-Path $localDir "precheck_$id.txt"
            if (Test-Path $lOut) { $out = [IO.File]::ReadAllText($lOut) }
            try { Invoke-VMScript -VM $VM -ScriptText "del /f /q `"$gScript`" `"$gOut`"" -ScriptType Bat -GuestCredential $Cred -ErrorAction SilentlyContinue -WarningAction SilentlyContinue | Out-Null; $cleaned = $true } catch { }
        } else {
            $gDir    = $LinuxGuestTemp.TrimEnd('/')
            $gScript = "$gDir/precheck_$id.sh"
            $gOut    = "$gDir/precheck_$id.txt"
            $lScript = Join-Path $localDir "precheck_$id.sh"
            [IO.File]::WriteAllText($lScript, ($ScriptText -replace "`r", ''), (New-Object Text.UTF8Encoding($false)))
            Copy-VMGuestFile -Source $lScript -Destination $gScript -VM $VM -LocalToGuest -GuestCredential $Cred -Force -ErrorAction Stop -WarningAction SilentlyContinue
            $copied = $true
            $stage = 'run script in guest'
            $r = Invoke-VMScript -VM $VM -ScriptText "bash $gScript > $gOut 2>&1" -ScriptType Bash -GuestCredential $Cred -ToolsWaitSecs 120 -ErrorAction Stop -WarningAction SilentlyContinue
            $stage = 'copy output from guest'
            Copy-VMGuestFile -Source $gOut -Destination $localDir -VM $VM -GuestToLocal -GuestCredential $Cred -Force -ErrorAction Stop -WarningAction SilentlyContinue
            $lOut = Join-Path $localDir "precheck_$id.txt"
            if (Test-Path $lOut) { $out = [IO.File]::ReadAllText($lOut) }
            try { Invoke-VMScript -VM $VM -ScriptText "rm -f $gScript $gOut" -ScriptType Bash -GuestCredential $Cred -ErrorAction SilentlyContinue -WarningAction SilentlyContinue | Out-Null; $cleaned = $true } catch { }
        }
    } catch {
        throw "[$stage] $($_.Exception.Message)"
    } finally {
        Remove-Item $localDir -Recurse -Force -ErrorAction SilentlyContinue
        # leave nothing behind in the guest, also when the run failed after the copy
        if ($copied -and -not $cleaned) {
            try {
                if ($OsType -eq 'Windows') { Invoke-VMScript -VM $VM -ScriptText "del /f /q `"$gScript`" `"$gOut`"" -ScriptType Bat -GuestCredential $Cred -ErrorAction Stop -WarningAction SilentlyContinue | Out-Null }
                else { Invoke-VMScript -VM $VM -ScriptText "rm -f $gScript $gOut" -ScriptType Bash -GuestCredential $Cred -ErrorAction Stop -WarningAction SilentlyContinue | Out-Null }
            } catch { Write-Log "  [$($VM.Name)] Could not remove temporary guest file $gScript - delete it manually" 'WARN' }
        }
    }
    $ec = $null; $direct = ''
    if ($r) { $ec = $r.ExitCode; $direct = [string]$r.ScriptOutput }
    return [pscustomobject]@{ Output = [string]$out; ExitCode = $ec; Direct = $direct }
}

# ----------------------------------------------------------------------------------------------
# Linux through the vCenter API only (no connection to the ESXi host). Same technique as the Commvault toolkit:
#   upload   : base64 chunks appended to a file with StartProgramInGuest
#   download : the output is gzipped and written as empty file NAMES (hex), read with ListFilesInGuest
# ----------------------------------------------------------------------------------------------
$LinuxApiRunner = @'
#!/bin/sh
cd "$(dirname "$0")" && mkdir out || exit 1
bash ./precheck.sh > result.txt 2>&1 < /dev/null
gzip -c result.txt > result.gz || cat result.txt > result.gz
od -An -v -tx1 result.gz | tr -d ' \n' | fold -w 200 | {
  i=100000
  while read -r l || [ -n "$l" ]; do
    [ -n "$l" ] && : > "out/${i}_$l"
    i=$((i+1))
  done
}
'@
function Invoke-VcApiGuestScript {
    param($VM, [string]$ScriptText, [pscredential]$Cred)
    $si   = Get-View ServiceInstance -Server $script:VC -ErrorAction Stop
    $gom  = Get-View $si.Content.GuestOperationsManager -Server $script:VC -ErrorAction Stop
    $proc = Get-View $gom.ProcessManager -Server $script:VC -ErrorAction Stop
    $file = Get-View $gom.FileManager -Server $script:VC -ErrorAction Stop
    $mo   = $VM.ExtensionData.MoRef
    $auth = New-Object VMware.Vim.NamePasswordAuthentication
    $auth.Username = $Cred.UserName
    $auth.Password = $Cred.GetNetworkCredential().Password
    $auth.InteractiveSession = $false
    $run = {
        param([string]$Command, [int]$TimeoutSec)
        $spec = New-Object VMware.Vim.GuestProgramSpec
        $spec.ProgramPath = '/bin/sh'
        $spec.Arguments = "-c `"$Command`""
        $spec.WorkingDirectory = '/'
        [long]$gpid = $proc.StartProgramInGuest($mo, $auth, $spec)
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while ($true) {
            $p = @($proc.ListProcessesInGuest($mo, $auth, [long[]]@($gpid))) | Select-Object -First 1
            if ($p -and $p.EndTime) { return [int]$p.ExitCode }
            if ((Get-Date) -gt $deadline) { throw "guest command did not finish within $TimeoutSec s" }
            Start-Sleep -Seconds 1
        }
    }
    $dir = "$($LinuxGuestTemp.TrimEnd('/'))/precheck_$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $made = $false; $stage = 'guest login'
    try {
        $ec = & $run "umask 077; mkdir '$dir'" 60
        if ($ec -ne 0) { $stage = 'create temp folder'; throw "cannot create $dir (exit $ec)" }
        $made = $true
        $stage = 'copy script to guest'
        $utf8 = New-Object Text.UTF8Encoding($false)
        foreach ($f in @(@('precheck.sh', $ScriptText), @('run.sh', $LinuxApiRunner))) {
            $b64 = [Convert]::ToBase64String($utf8.GetBytes(($f[1] -replace "`r", '') + "`n"))
            for ($i = 0; $i -lt $b64.Length; $i += 7000) {
                $chunk = $b64.Substring($i, [Math]::Min(7000, $b64.Length - $i))
                $ec = & $run "printf %s $chunk >> '$dir/$($f[0]).b64'" 60
                if ($ec -ne 0) { throw "write to $dir failed (exit $ec)" }
            }
            $ec = & $run "base64 -d '$dir/$($f[0]).b64' > '$dir/$($f[0])'" 60
            if ($ec -ne 0) { throw "decode of $($f[0]) failed (exit $ec)" }
        }
        $stage = 'run script in guest'
        $ec = & $run "sh '$dir/run.sh'" $GuestTimeoutSec
        if ($ec -ne 0) { throw "script runner failed (exit $ec)" }
        $stage = 'copy output from guest'
        $names = New-Object System.Collections.Generic.List[string]
        $index = 0
        while ($true) {
            $r = $file.ListFilesInGuest($mo, $auth, "$dir/out", $index, 500, '.*')
            $batch = @($r.Files | Where-Object { $_ })
            foreach ($x in $batch) { $n = ([string]$x.Path -split '/')[-1]; if ($n -match '^\d{6}_[0-9a-f]+$') { $names.Add($n) } }
            $index += $batch.Count
            if (-not $batch.Count -or -not $r.Remaining) { break }
        }
        $names.Sort([StringComparer]::Ordinal)
        $hex = ($names | ForEach-Object { $_.Substring(7) }) -join ''
        $bytes = New-Object byte[] ([int]($hex.Length / 2))
        for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16) }
        if ($bytes.Length -gt 2 -and $bytes[0] -eq 0x1f -and $bytes[1] -eq 0x8b) {
            $ms = New-Object IO.MemoryStream(, $bytes)
            $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Decompress)
            $sr = New-Object IO.StreamReader($gz, $utf8)
            try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
        }
        return $utf8.GetString($bytes)
    } catch {
        throw "[$stage] $($_.Exception.Message)"
    } finally {
        if ($made) {
            try { $null = $file.DeleteDirectoryInGuest($mo, $auth, $dir, $true) }
            catch { Write-Log "  [$($VM.Name)] Could not remove temporary guest folder $dir - delete it manually" 'WARN' }
        }
    }
}

# ----------------------------------------------------------------------------------------------
# Guest collection (VMware Tools -> WinRM / vCenter API, SSH)
# ----------------------------------------------------------------------------------------------
function Invoke-GuestCollection {
    param($VM, [string]$OsType, [string]$Hostname, [string]$Ip, [pscredential]$Cred, $Esxi)
    $res = [pscustomobject]@{ Success = $false; Method = ''; User = ''; Output = ''; Diag = (New-Object System.Collections.ArrayList); Fix = (New-Object System.Collections.ArrayList); LoginRejected = $false }
    $rxRejected = 'Failed to authenticate|InvalidGuestLogin|supplied credentials|incorrect user ?name or password'
    $rejected = @{}
    $variants = Get-CredVariants -Cred $Cred -Hostname $Hostname -OsType $OsType
    $scriptText = Get-GuestScript $OsType

    # ---- 1) VMware Tools ----
    $toolsRun = $VM.ExtensionData.Guest.ToolsRunningStatus
    if ($toolsRun -ne 'guestToolsRunning') {
        [void]$res.Diag.Add("VMware Tools : SKIPPED - VMware Tools not running in guest ($toolsRun)")
        [void]$res.Fix.Add('Install / start VMware Tools in the guest so vCenter guest operations can be used.')
    } elseif (-not $Esxi.Ok) {
        [void]$res.Diag.Add("VMware Tools : SKIPPED - $($Esxi.Hint)")
        [void]$res.Fix.Add($Esxi.Hint)
    } else {
        [void]$res.Diag.Add("Pre-flight : $($Esxi.Info)")
        $loginOk = $false
        foreach ($c in $variants) {
            try {
                Write-Log "  [$($VM.Name)] VMware Tools guest login as '$($c.UserName)' (file copy + ExecutionPolicy Bypass) ..."
                $t = Invoke-ToolsGuestScript -VM $VM -OsType $OsType -ScriptText $scriptText -Cred $c
                $loginOk = $true
                if ($t.Output -match '##KV:HOSTNAME=') {
                    [void]$res.Diag.Add("VMware Tools login as '$($c.UserName)' : SUCCESS (script copied to guest, exit code $($t.ExitCode))")
                    $res.Success = $true; $res.Method = 'VMware Tools'; $res.User = $c.UserName; $res.Output = $t.Output
                    return $res
                }
                [void]$res.Diag.Add("VMware Tools login as '$($c.UserName)' : FAILED - login OK but script returned no data (exit code $($t.ExitCode)). Guest output: $(Short ($t.Output + ' ' + $t.Direct) 300)")
            } catch {
                $m = $_.Exception.Message
                if ($m -match $rxRejected) { $rejected[$c.UserName] = 1; $res.LoginRejected = $true }
                elseif ($m -match 'run script|copy output') { $loginOk = $true }
                [void]$res.Diag.Add("VMware Tools login as '$($c.UserName)' : FAILED - $(Short $m) ($($Esxi.Name):443)")
            }
        }
        if ($OsType -eq 'Linux') {
            if ($loginOk) { [void]$res.Fix.Add("Guest login works but the script could not run/write. Check that '$LinuxGuestTemp' is writable and not full (else use -LinuxGuestTemp /var/tmp) and that bash is installed.") }
        } elseif ($loginOk) {
            [void]$res.Fix.Add("Guest login works but script could not run/write. Check: account is local admin; '$WindowsGuestTemp' writable (else use -WindowsGuestTemp C:\Users\Public); powershell.exe not blocked by AppLocker/GPO; antivirus not blocking precheck_*.ps1.")
        } else {
            [void]$res.Fix.Add('Verify the guest username/password (local account: use HOSTNAME\user), account not locked/expired, and UAC/remote restrictions.')
        }
    }

    # ---- 1b) Linux: vCenter API only. Not repeated for a login the guest has already rejected. ----
    if ($OsType -eq 'Linux' -and $toolsRun -eq 'guestToolsRunning') {
        foreach ($c in $variants) {
            if ($rejected.ContainsKey($c.UserName)) { continue }
            try {
                Write-Log "  [$($VM.Name)] vCenter API guest login as '$($c.UserName)' (no ESXi connection) ..."
                $out = Invoke-VcApiGuestScript -VM $VM -ScriptText $scriptText -Cred $c
                if ($out -match '##KV:HOSTNAME=') {
                    [void]$res.Diag.Add("vCenter API login as '$($c.UserName)' : SUCCESS (ESXi connection not needed)")
                    $res.Success = $true; $res.Method = 'vCenter API'; $res.User = $c.UserName; $res.Output = $out; $res.LoginRejected = $false
                    return $res
                }
                [void]$res.Diag.Add("vCenter API login as '$($c.UserName)' : FAILED - login OK but script returned no data. Guest output: $(Short $out 300)")
            } catch {
                $m = $_.Exception.Message
                if ($m -match $rxRejected) { $res.LoginRejected = $true }
                [void]$res.Diag.Add("vCenter API login as '$($c.UserName)' : FAILED - $(Short $m)")
            }
        }
        if ($res.LoginRejected) {
            [void]$res.Fix.Add("The Linux guest rejected the user name/password. Test it on the VM console with that account. If it is wrong or outdated, run the launcher again and choose credentials option 3 (replace the saved ones); for a VM with its own account set GuestCredProfile in vm_list.csv.")
            [void]$res.Fix.Add("If the password is right, check on the VM: 'passwd -S USER' (locked, or key-only account with no password), 'chage -l USER' (expired), 'systemctl status vmtoolsd vgauthd' (must be running), and /var/log/secure or /var/log/auth.log for the vmtoolsd line.")
        }
    }

    if (-not $Ip) {
        [void]$res.Diag.Add('Network fallback : SKIPPED - no IPv4 address reported by VMware Tools')
        return $res
    }

    # ---- 2a) WinRM ----
    if ($OsType -eq 'Windows') {
        if ($SkipWinRM) { [void]$res.Diag.Add('WinRM : SKIPPED (-SkipWinRM)'); return $res }
        $port = 5985; if ($WinRMUseSSL) { $port = 5986 }
        if (-not (Test-Tcp $Ip $port 4000)) {
            [void]$res.Diag.Add("WinRM @ ${Ip}:$port : FAILED - TCP port not reachable from jump host")
            [void]$res.Fix.Add("Optional: open TCP $port from jump host to $Ip and run 'Enable-PSRemoting -Force' on the VM (not needed if VMware Tools works).")
            return $res
        }
        if ($AddTrustedHosts) {
            try {
                $th = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value
                if ($th -ne '*' -and ($th -split ',') -notcontains $Ip) { Set-Item WSMan:\localhost\Client\TrustedHosts -Value $Ip -Concatenate -Force -ErrorAction Stop; Write-Log "  Added $Ip to WinRM TrustedHosts" 'OK' }
            } catch { [void]$res.Diag.Add("TrustedHosts update failed (run as Administrator): $(Short $_.Exception.Message 150)") }
        }
        $so = New-PSSessionOption -SkipCACheck -SkipCNCheck -SkipRevocationCheck -OpenTimeout 30000 -OperationTimeout ($GuestTimeoutSec * 1000)
        $sbk = [scriptblock]::Create($scriptText)
        foreach ($c in $variants) {
            try {
                Write-Log "  [$($VM.Name)] WinRM login as '$($c.UserName)' @ $Ip ..."
                $icm = @{ ComputerName = $Ip; Credential = $c; ScriptBlock = $sbk; Authentication = 'Negotiate'; SessionOption = $so; Port = $port; ErrorAction = 'Stop' }
                if ($WinRMUseSSL) { $icm['UseSSL'] = $true }
                $o = Invoke-Command @icm
                $out = (@($o) | ForEach-Object { [string]$_ }) -join "`n"
                if ($out -match '##KV:HOSTNAME=') {
                    [void]$res.Diag.Add("WinRM as '$($c.UserName)' @ $Ip : SUCCESS")
                    $res.Success = $true; $res.Method = 'WinRM'; $res.User = $c.UserName; $res.Output = $out
                    return $res
                }
                [void]$res.Diag.Add("WinRM as '$($c.UserName)' @ $Ip : FAILED - no data returned")
            } catch {
                [void]$res.Diag.Add("WinRM as '$($c.UserName)' @ $Ip : FAILED - $(Short $_.Exception.Message)")
            }
        }
        [void]$res.Fix.Add("For WinRM fallback run on the jump host (as admin): Set-Item WSMan:\localhost\Client\TrustedHosts -Value `"$Ip`" -Concatenate -Force (or re-run with -AddTrustedHosts). Error 0x8009030e = credentials not valid on target: use HOSTNAME\user for local accounts.")
        return $res
    }

    # ---- 2b) SSH ----
    if ($SkipSSH) { [void]$res.Diag.Add('SSH : SKIPPED (-SkipSSH)'); return $res }
    if (-not (Get-Module -ListAvailable -Name Posh-SSH)) {
        [void]$res.Diag.Add('SSH : SKIPPED - Posh-SSH module not installed on jump host')
        [void]$res.Fix.Add('Install-Module Posh-SSH -Scope CurrentUser   (enables SSH fallback for Linux VMs)')
        return $res
    }
    if (-not (Test-Tcp $Ip 22 4000)) {
        [void]$res.Diag.Add("SSH @ ${Ip}:22 : FAILED - TCP port not reachable from jump host")
        [void]$res.Fix.Add("Open TCP 22 from jump host to $Ip.")
        return $res
    }
    Import-Module Posh-SSH -ErrorAction SilentlyContinue
    foreach ($c in $variants) {
        $sess = $null
        try {
            Write-Log "  [$($VM.Name)] SSH login as '$($c.UserName)' @ $Ip ..."
            $sess = New-SSHSession -ComputerName $Ip -Credential $c -AcceptKey -ConnectionTimeout 30 -ErrorAction Stop
            $cmd = "bash -s <<'__PRECHK_EOF__'`n$scriptText`n__PRECHK_EOF__"
            $r = Invoke-SSHCommand -SessionId $sess.SessionId -Command $cmd -TimeOut $GuestTimeoutSec -ErrorAction Stop
            $out = (@($r.Output) -join "`n")
            if ($out -match '##KV:HOSTNAME=') {
                [void]$res.Diag.Add("SSH as '$($c.UserName)' @ $Ip : SUCCESS")
                $res.LoginRejected = $false
                $res.Success = $true; $res.Method = 'SSH'; $res.User = $c.UserName; $res.Output = $out
                return $res
            }
            [void]$res.Diag.Add("SSH as '$($c.UserName)' @ $Ip : FAILED - no data returned (exit $($r.ExitStatus))")
        } catch {
            [void]$res.Diag.Add("SSH as '$($c.UserName)' @ $Ip : FAILED - $(Short $_.Exception.Message)")
        } finally {
            if ($sess) { Remove-SSHSession -SessionId $sess.SessionId -ErrorAction SilentlyContinue | Out-Null }
        }
    }
    [void]$res.Fix.Add('Verify Linux username/password and that PasswordAuthentication is enabled in /etc/ssh/sshd_config.')
    return $res
}

# ----------------------------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------------------------
function New-Check {
    param([int]$No, [string]$Item, [string]$Status, [string[]]$Details, [string]$Evidence = '', [string]$Action = '')
    [pscustomobject]@{ No = $No; Group = 'Server and Access'; Item = $Item; Status = $Status; Details = (($Details | Where-Object { $null -ne $_ }) -join "`n"); Evidence = $Evidence; Action = $Action }
}
# Report order. The numbers are the ones used in Get-VMPreCheck; Set-CheckLayout renumbers the checks 1..25 in this order.
$CheckLayout = @(
    @{ Group = 'Server and Access';            Checks = 1, 4, 5, 3 },
    @{ Group = 'vCenter and VM Configuration'; Checks = 2, 6, 14 },
    @{ Group = 'Storage and Backup Readiness'; Checks = 15, 16, 17, 13 },
    @{ Group = 'Network';                      Checks = 7, 9, 8, 10, 11, 12 },
    @{ Group = 'Agents and Tools';             Checks = 18, 19, 20, 21, 22 },
    @{ Group = 'Guest OS State';               Checks = 23, 24, 25 }
)
function Set-CheckLayout($Checks) {
    $n = 0; $byOldNo = @{}
    foreach ($c in $Checks) { $byOldNo[[int]$c.No] = $c }   # looked up first: the numbers change below
    foreach ($g in $CheckLayout) {
        foreach ($old in $g.Checks) {
            $n++
            $c = $byOldNo[$old]
            if ($c) { $c.Group = $g.Group; $c.No = $n; $c }
        }
    }
}
function Get-VMFolderPath($VM) {
    $parts = @()
    try {
        $f = $VM.Folder
        $guard = 0
        while ($f -and $guard -lt 30) {
            $guard++
            if ($f.GetType().Name -match 'Datacenter') { break }
            if ($f.Name -eq 'vm' -and ($f.Parent -and $f.Parent.GetType().Name -match 'Datacenter')) { break }
            $parts = @($f.Name) + $parts
            $f = $f.Parent
        }
    } catch { }
    if (-not $parts.Count) { return '/ (root VM folder)' }
    return '/' + ($parts -join '/')
}
function Get-CtlPrefix($Ctl) {
    if (-not $Ctl) { return 'scsi' }
    $t = $Ctl.GetType().Name
    if ($t -match 'IDE') { return 'ide' }
    if ($t -match 'SATA|AHCI') { return 'sata' }
    if ($t -match 'NVME') { return 'nvme' }
    return 'scsi'
}

# ----------------------------------------------------------------------------------------------
# Per-VM pre-check
# NOTE: guest data table is $GK (do NOT use $k / $K anywhere in this function -
#       PowerShell variable names are case-insensitive)
# ----------------------------------------------------------------------------------------------
function Get-VMPreCheck {
    param([string]$Name, [string]$OsOverride, $Route, [string]$CredProfile)

    $NG = 'Not collected - guest access failed (see Guest Access Diagnostics)'
    $vcNames = ($script:VCs | ForEach-Object { $_.Name }) -join ', '
    $found = @(Get-VM -Name ([Management.Automation.WildcardPattern]::Escape($Name)) -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $Name })
    if ($found.Count -ne 1) {
        if ($found.Count -eq 0) { $why = "VM '$Name' was not found in vCenter(s) $vcNames"; $fx = 'Check the VM name (exact, case/spaces) and that the right vCenter was given (-VCenter).' }
        else { $why = "$($found.Count) VMs named '$Name' exist across vCenter(s) $vcNames - refusing to guess"; $fx = 'Run against a single vCenter or rename the duplicate VM.' }
        Write-Log $why 'ERR'
        return [pscustomobject]@{ VMName = $Name; Hostname = '-'; IP = '-'; OS = '-'; Cluster = '-'; Access = 'NOTFOUND'; AccessText = 'VM not found'; Method = ''; User = ''
            Diag = @($why); Fix = @($fx)
            Checks = @(New-Check 1 'Hostname / Server Name' 'FAIL' @($why) '' $fx); Overall = 'FAIL'; EvidenceDir = '' }
    }
    $vm = $found[0]
    # vCenter this VM lives on (used by checks #2 / #6 and the report)
    $vmSrv = ([regex]::Match([string]$vm.Uid, '@([^:/]+)')).Groups[1].Value
    $script:VC = @($script:VCs | Where-Object { $_.Name -eq $vmSrv }) | Select-Object -First 1
    if (-not $script:VC) { $script:VC = $script:VCs[0] }
    $v = $vm.ExtensionData
    $evDir = Join-Path $EvidenceRoot (SafeName $vm.Name)
    New-Item -ItemType Directory -Path $evDir -Force | Out-Null

    # ---------------- vCenter facts ----------------
    $vmhost   = $vm.VMHost
    $cluster  = Get-Cluster -VM $vm -ErrorAction SilentlyContinue | Select-Object -First 1
    $dc       = Get-Datacenter -VM $vm -ErrorAction SilentlyContinue | Select-Object -First 1
    $nics     = @(Get-NetworkAdapter -VM $vm -ErrorAction SilentlyContinue)
    $disks    = @(Get-HardDisk -VM $vm -ErrorAction SilentlyContinue)
    $snaps    = @(Get-Snapshot -VM $vm -ErrorAction SilentlyContinue)
    $dss      = @(Get-Datastore -RelatedObject $vm -ErrorAction SilentlyContinue)
    $devices  = @($v.Config.Hardware.Device)
    $rp       = $null; try { $rp = $vm.ResourcePool } catch { }
    $folderPath = Get-VMFolderPath $vm

    $osFamily = $v.Guest.GuestFamily
    $osType = 'Linux'
    if ($OsOverride) { $osType = $OsOverride }
    elseif ($osFamily -eq 'windowsGuest' -or $v.Config.GuestId -match '^win' -or $v.Config.GuestFullName -match 'Windows') { $osType = 'Windows' }

    $toolsHost = $v.Guest.HostName
    $toolsOS   = $v.Guest.GuestFullName
    $cfgOS     = $v.Config.GuestFullName
    $primaryIp = $null
    if ($v.Guest.IpAddress -match '^\d+\.\d+\.\d+\.\d+$') { $primaryIp = $v.Guest.IpAddress }
    $ipLines = @()
    foreach ($gn in @($v.Guest.Net)) {
        $ips4 = @($gn.IpConfig.IpAddress | Where-Object { $_.IpAddress -match '^\d+\.\d+\.\d+\.\d+$' } | ForEach-Object { "$($_.IpAddress)/$($_.PrefixLength)" })
        if (-not $ips4.Count) { $ips4 = @($gn.IpAddress | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' }) }
        if (-not $primaryIp -and $ips4.Count) { $primaryIp = ($ips4[0] -split '/')[0] }
        $ipLines += "[$($gn.Network)] MAC $($gn.MacAddress) : IP $(if ($ips4.Count) { $ips4 -join ', ' } else { '-' })"
    }
    $tGw = $null; $tDns = $null
    foreach ($ipst in @($v.Guest.IpStack)) {
        if (-not $tGw) { $tGw = @($ipst.IpRouteConfig.IpRoute | Where-Object { $_.Network -eq '0.0.0.0' -and $_.PrefixLength -eq 0 -and $_.Gateway.IpAddress } | ForEach-Object { $_.Gateway.IpAddress }) | Select-Object -First 1 }
        if (-not $tDns -and $ipst.DnsConfig.IpAddress) { $tDns = ($ipst.DnsConfig.IpAddress -join ', ') }
    }

    $vcEvidence = New-Object System.Text.StringBuilder
    [void]$vcEvidence.AppendLine("VM : $($vm.Name) | PowerState $($vm.PowerState) | GuestId $($v.Config.GuestId) | Config OS '$cfgOS' | Tools OS '$toolsOS'")
    [void]$vcEvidence.AppendLine("Tools : $($v.Guest.ToolsRunningStatus) / $($v.Guest.ToolsVersionStatus2) / $($v.Guest.ToolsVersion) | Tools hostname $toolsHost | IP $primaryIp")

    # ---------------- Guest collection ----------------
    $guest = $null; $g = $null; $access = 'FAILED'; $accessText = 'FAILED'
    $diag = @(); $fix = @()
    $esxi = Test-EsxiReach $vmhost
    if ($vm.PowerState -ne 'PoweredOn') {
        $access = 'SKIPPED'; $accessText = 'SKIPPED (Powered Off)'
        $diag = @("VM is $($vm.PowerState) - guest checks skipped"); $fix = @('Power on the VM and re-run to complete guest checks.')
    } else {
        $cred = Get-GuestCred $osType $CredProfile
        $hn = $toolsHost; if (-not $hn) { $hn = $vm.Name }; $hn = ($hn -split '\.')[0]
        $guest = Invoke-GuestCollection -VM $vm -OsType $osType -Hostname $hn -Ip $primaryIp -Cred $cred -Esxi $esxi
        if (-not $guest.Success -and $guest.LoginRejected -and $PromptOnLoginFailure) {
            Write-Log "  [$($vm.Name)] The guest rejected the login '$($cred.UserName)' - asking for another account (Cancel = skip)" 'WARN'
            $retry = $null
            try { $retry = Get-Credential -Message "'$($cred.UserName)' was rejected by $($vm.Name). Enter another $osType login for this VM (this run only), or Cancel to skip." } catch { $retry = $null }
            if ($retry -and $retry.UserName) {
                $first = @($guest.Diag); $cred = $retry
                $guest = Invoke-GuestCollection -VM $vm -OsType $osType -Hostname $hn -Ip $primaryIp -Cred $cred -Esxi $esxi
                $guest.Diag.InsertRange(0, $first)
            }
        }
        $diag = @($guest.Diag); $fix = @($guest.Fix)
        if ($guest.Success) {
            $g = ConvertFrom-GuestOutput $guest.Output
            $access = 'OK'; $accessText = "OK ($($guest.Method))"
            Set-Content -Path (Join-Path $evDir 'guest-raw-output.txt') -Value $guest.Output -Encoding UTF8
            Write-Log "  [$($vm.Name)] Guest access OK via $($guest.Method) as '$($guest.User)'" 'OK'
        } else {
            Write-Log "  [$($vm.Name)] Guest access FAILED - guest checks will be UNVERIFIED" 'WARN'
            foreach ($x in $diag) { Write-Log "     $x" 'WARN' }
        }
    }
    $GK = @{}; if ($g) { $GK = $g.KV }
    # ---- v4.4 safety net: derive results from the same evidence text shown in the report ----
    if ($g) {
        $S = $g.SEC
        foreach ($pair in @(@('RMS','RMS'), @('COMMVAULT','CV'))) {
            $txt = "$($S[$pair[0]])"; $p = $pair[1]
            $apps = @([regex]::Matches($txt, '(?m)^Installed program\s*:\s*(.+)$') | ForEach-Object { $_.Groups[1].Value.Trim() })
            $svcs = @([regex]::Matches($txt, '(?m)^Service(?:/Driver)?\s*:\s*(\S+).*?State\s+(\w+)') | ForEach-Object { "$($_.Groups[1].Value)=$($_.Groups[2].Value)" })
            if ($apps.Count -and (ToInt $GK["$($p)_APPS"]) -eq 0) { $GK["$($p)_APPS"] = $apps.Count; if (-not $GK["$($p)_NAMES"]) { $GK["$($p)_NAMES"] = $apps -join '; ' } }
            if ($svcs.Count -and (ToInt $GK["$($p)_SVCS"]) -eq 0) { $GK["$($p)_SVCS"] = $svcs.Count; if (-not $GK["$($p)_SVCLIST"]) { $GK["$($p)_SVCLIST"] = $svcs -join '; ' } }
            $run = @($svcs | Where-Object { $_ -match '=Running$' }).Count
            if ($run -gt 0 -and (ToInt $GK["$($p)_RUNNING"]) -eq 0) { $GK["$($p)_RUNNING"] = $run }
        }
        if (-not $GK['PERSIST_ROUTES'] -and $osType -eq 'Windows') {
            $rt = "$($S['ROUTES'])"
            if ($rt -match '(?s)Persistent Routes:\s*\r?\n(.*?)(?:\r?\n=+|\z)') {
                $pl = @([regex]::Matches($matches[1], '(?m)^\s*(\d+\.\d+\.\d+\.\d+)\s+(\d+\.\d+\.\d+\.\d+)\s+(\d+\.\d+\.\d+\.\d+)\s+(\S+)') | ForEach-Object { "$($_.Groups[1].Value),$($_.Groups[2].Value),$($_.Groups[3].Value),$($_.Groups[4].Value)" })
                if ($pl.Count) { $GK['PERSIST_ROUTES'] = $pl -join ';' }
            }
        }
        if (-not $GK['ROLES'] -or $GK['ROLES'] -match '^N/A') {
            $rl = @([regex]::Matches("$($S['ROLES'])", '(?m)^Role\s*:\s*(.+?)\s*\[') | ForEach-Object { $_.Groups[1].Value.Trim() })
            if ($rl.Count) { $GK['ROLES'] = $rl -join ', ' }
        }
        $tt = "$($S['TIME'])"
        if (-not $GK['TZ_NAME'] -and $tt -match 'TZ\s*:\s*([^|\r\n]+)') { $GK['TZ_NAME'] = $matches[1].Trim() }
        if (-not $GK['LOCAL_TIME'] -and $tt -match 'Local time\s*:\s*([0-9\-]+ [0-9:]+)') { $GK['LOCAL_TIME'] = $matches[1] }
        if (-not $GK['NTP_SOURCE'] -and $tt -match '(?m)^Source:\s*(.+)$') { $GK['NTP_SOURCE'] = $matches[1].Trim() }
        if (-not $GK['NTP_LASTSYNC'] -and $tt -match 'Last Successful Sync Time:\s*(.+)') { $GK['NTP_LASTSYNC'] = $matches[1].Trim() }
        $rb = "$($S['REBOOT'])"
        if (-not $GK['PENDING_REBOOT'] -and $rb -match 'Pending reboot\s*:\s*(Yes|No)') { $GK['PENDING_REBOOT'] = $matches[1] }
        if (-not $GK['REBOOT_REASONS']) { $rs = @([regex]::Matches($rb, '(?m)^ - (.+)$') | ForEach-Object { $_.Groups[1].Value.Trim() }); if ($rs.Count) { $GK['REBOOT_REASONS'] = $rs -join '; ' } }
        if (-not $GK['PENDING_FILE_RENAMES'] -and $rb -match 'PendingFileRenameOperations\s*:\s*(\d+)') { $GK['PENDING_FILE_RENAMES'] = $matches[1] }
        if (-not $GK['LAST_BOOT'] -and $rb -match 'Last boot\s*:\s*([^|\r\n]+)') { $GK['LAST_BOOT'] = $matches[1].Trim() }
    }
    $gMethod = ''; $gUser = ''; if ($guest) { $gMethod = $guest.Method; $gUser = $guest.User }
    $GSEC = @{}; if ($g) { $GSEC = $g.SEC }
    $GEv = { param($sec) if ($GSEC.ContainsKey($sec)) { "[Guest via $gMethod as '$gUser']`n" + $GSEC[$sec] } else { '' } }

    $checks = New-Object System.Collections.ArrayList
    $hostnameFinal = $toolsHost; if ($GK['HOSTNAME']) { $hostnameFinal = $GK['HOSTNAME'] }
    if (-not $hostnameFinal) { $hostnameFinal = '-' }
    $ipFinal = $primaryIp; if (-not $ipFinal -and $GK['PRIMARY_IP']) { $ipFinal = $GK['PRIMARY_IP'] }
    $osFinal = $toolsOS; if (-not $osFinal) { $osFinal = $cfgOS }; if ($GK['OS']) { $osFinal = $GK['OS'] }

    # 1 Hostname
    $d = @()
    if ($toolsHost) { $d += "Hostname : $toolsHost  (source: VMware Tools)" }
    if ($GK['HOSTNAME']) { $d += "Hostname : $($GK['HOSTNAME']) | FQDN : $($GK['FQDN'])  (source: guest OS)" }
    $d += "vCenter VM Name : $($vm.Name)"
    $st = 'PASS'
    if (-not $toolsHost -and -not $GK['HOSTNAME']) { $st = 'WARNING'; $d += 'Hostname not reported (VMware Tools not running / guest not accessible)' }
    elseif ($hostnameFinal -ne '-' -and (($hostnameFinal -split '\.')[0]) -ne (($vm.Name -split '\.')[0])) { $d += "NOTE : VM name and guest hostname differ" }
    [void]$checks.Add((New-Check 1 'Hostname / Server Name' $st $d ("[vCenter] Guest.HostName = $toolsHost ; VM Name = $($vm.Name)`n" + (& $GEv 'IDENTITY')) 'Verify hostname'))

    # 2 vCenter Name / Cluster Name / Folder Name
    $d = @("vCenter Name : $($script:VC.Name) (version $($script:VC.Version), build $($script:VC.Build))",
           "Datacenter : $(if ($dc) { $dc.Name } else { '-' })")
    $st = 'PASS'
    if ($cluster) {
        $d += "Cluster Name : $($cluster.Name)"
        $d += "      HA Enabled : $($cluster.HAEnabled) | DRS Enabled : $($cluster.DrsEnabled) | DRS Automation : $($cluster.DrsAutomationLevel)"
    } else {
        $st = 'WARNING'
        $d += 'Cluster Name : - (VM is on a standalone ESXi host, no cluster)'
    }
    $d += "ESXi Host : $($vmhost.Name)"
    $d += "Folder Name : $($vm.Folder.Name)"
    $d += "Folder Path : $(if ($dc) { $dc.Name } else { '' })$folderPath"
    if ($rp) { $d += "Resource Pool : $($rp.Name)" }
    [void]$checks.Add((New-Check 2 'vCenter Name / Cluster Name / Folder Name' $st $d ("[vCenter] Server=$($script:VC.Name) Version=$($script:VC.Version) Build=$($script:VC.Build)`n[vCenter] Get-Datacenter -VM => $($dc.Name)`n[vCenter] Get-Cluster -VM => $(if ($cluster) { "$($cluster.Name) HAEnabled=$($cluster.HAEnabled) DrsEnabled=$($cluster.DrsEnabled) DrsAutomationLevel=$($cluster.DrsAutomationLevel)" } else { 'none' })`n[vCenter] VM.Folder => $($vm.Folder.Name) ; Path => $folderPath`n[vCenter] ResourcePool => $($rp.Name)") 'Confirm source host placement (standalone host)'))

    # 3 Access privileges
    $credUser = ''; if ($guest) { $credUser = $cred.UserName }
    if ($access -eq 'OK') {
        if ($osType -eq 'Windows') {
            if ($GK['ELEVATED'] -eq 'True') { $st = 'PASS'; $msg = 'Administrator rights confirmed (elevated token)' }
            elseif ($GK['ADMIN_GROUP'] -eq 'True') { $st = 'WARNING'; $msg = 'Member of local Administrators but token is UAC-filtered (not elevated) - some checks may be incomplete' }
            else { $st = 'FAIL'; $msg = 'Account is NOT a local administrator' }
        } else {
            if ($GK['ROOT'] -eq 'Yes') { $st = 'PASS'; $msg = 'Logged in as root' }
            elseif ($GK['SUDO'] -eq 'Yes') { $st = 'PASS'; $msg = 'Non-root user with passwordless sudo' }
            else { $st = 'WARNING'; $msg = 'Non-root user without passwordless sudo - privileged details may be limited' }
        }
        $c3Msg = $msg
        [void]$checks.Add((New-Check 3 'Access Privileges Check' $st @("$(CB ($st -eq 'PASS')) Verified", "Credential used : $gUser via $gMethod", $msg) (& $GEv 'IDENTITY') 'Use an account with local admin / root (sudo) rights'))
    } elseif ($access -eq 'SKIPPED') {
        [void]$checks.Add((New-Check 3 'Access Privileges Check' 'UNVERIFIED' @("$CB0 Verified", $accessText) '' 'Power on VM and re-run'))
    } else {
        [void]$checks.Add((New-Check 3 'Access Privileges Check' 'FAIL' @("$CB0 Verified", "Credential supplied : $credUser", 'Guest login / execution failed - see Guest Access Diagnostics for each attempt and the fix.') (($diag) -join "`n") 'Fix guest access (see Guest Access Diagnostics)'))
    }

    # 4 OS version
    $d = @()
    if ($toolsOS) { $d += "OS : $toolsOS  (source: VMware Tools)" }
    if ($GK['OS']) { $d += "OS : $($GK['OS']) $($GK['ARCH'])  (source: guest OS)" }
    if (-not $d.Count) { $d += "OS (VM configuration) : $cfgOS" }
    $d += "Guest family : $osFamily"
    $st = 'PASS'
    if ($osFinal -match 'Windows Server 200[038]|Windows 2000|CentOS( Linux)? [56]|Red Hat Enterprise Linux (Server )?(release )?[56]|SUSE Linux Enterprise Server 1[01]\b') { $st = 'WARNING'; $d += 'WARNING : Legacy / end-of-support OS - confirm target platform support' }
    [void]$checks.Add((New-Check 4 'OS Version' $st $d ("[vCenter] Config.GuestFullName = $cfgOS ; Guest.GuestFullName = $toolsOS`n" + (& $GEv 'OS')) 'Confirm OS supported on target'))

    # 5 Kernel
    if ($GK['KERNEL']) { [void]$checks.Add((New-Check 5 'Kernel Version' 'PASS' @("Kernel / Build : $($GK['KERNEL'])") (& $GEv 'OS'))) }
    else { [void]$checks.Add((New-Check 5 'Kernel Version' 'UNVERIFIED' @($NG))) }

    # 6 vCenter platform
    $esxVer = "ESXi $($vmhost.Version) build $($vmhost.Build)"
    $d = @("Platform : VMware vCenter $($script:VC.Version) (build $($script:VC.Build))",
           "vCenter : $($script:VC.Name) | Datacenter : $($dc.Name)",
           "Cluster : $(if ($cluster) { $cluster.Name } else { '-' })",
           "ESXi Host : $($vmhost.Name) ($esxVer) | Host state : $($vmhost.ConnectionState)",
           "VM Folder : $($vm.Folder.Name) | Power State : $($vm.PowerState)")
    $st = 'PASS'; if ($vmhost.ConnectionState -ne 'Connected') { $st = 'WARNING'; $d += "WARNING : ESXi host state is $($vmhost.ConnectionState)" }
    [void]$checks.Add((New-Check 6 'vCenter / OpenShift Cluster' $st $d ("[vCenter] $($script:VC.Name) $($script:VC.Version)/$($script:VC.Build) ; Host $($vmhost.Name) $esxVer ; Datacenter $($dc.Name)") 'Check ESXi host connection state'))

    # 7 IP / Subnet / Gateway
    $d = @(); $d += $ipLines
    $gwFinal = $tGw; if (-not $gwFinal -and $GK['GATEWAY']) { $gwFinal = $GK['GATEWAY'] }
    $dnsFinal = $tDns; if ($GK['DNS_SERVERS']) { $dnsFinal = $GK['DNS_SERVERS'] }
    $d += "Gateway : $(if ($gwFinal) { $gwFinal } else { '-' }) | DNS : $(if ($dnsFinal) { $dnsFinal } else { '-' })"
    $src = 'VMware Tools'; if ($GK['PRIMARY_IP']) { $src = 'VMware Tools + guest OS' }
    $d += "(source: $src)"
    $st = 'PASS'
    if (-not $ipFinal) { $st = 'FAIL'; $d += 'FAIL : No IPv4 address reported' }
    elseif (-not $gwFinal) { $st = 'WARNING'; $d += 'WARNING : No default gateway found' }
    [void]$checks.Add((New-Check 7 'IP Address / Subnet / Gateway' $st $d ("[vCenter] Guest.Net / Guest.IpStack`n" + ($ipLines -join "`n") + "`nGateway=$tGw DNS=$tDns`n" + (& $GEv 'IPCONFIG')) 'Verify IP / gateway configuration'))

    # 8 DNS Resolution (failed lookup = WARNING)
    $d = @(); $st = 'PASS'
    if ($GK['DNS_FWD']) {
        $fOk = ($GK['DNS_FWD'] -eq 'OK'); $rOk = ($GK['DNS_REV'] -eq 'OK')
        $d += "$(CB $fOk) Forward Lookup (hostname to IP)   $(CB $rOk) Reverse Lookup (IP to hostname)"
        $d += "Forward : hostname $($GK['DNS_FQDN']) -> $(if ($fOk) { $GK['DNS_FWD_IP'] } else { 'NOT found in DNS' })"
        $d += "Reverse : IP $($GK['PRIMARY_IP']) -> $(if ($rOk) { $GK['DNS_REV_NAME'] } else { 'NO PTR record' })"
        $d += "(source: lookup from guest OS$(if ($GK['DNS_SOURCE']) { ', ' + $GK['DNS_SOURCE'] } else { ' against its configured DNS' }))"
        if (-not $fOk -and $GK['DNS_LOCAL']) { $d += "Note : the VM itself resolves its name to $($GK['DNS_LOCAL']) from its local hosts file, not from DNS" }
        if (-not $fOk -or -not $rOk) { $st = 'WARNING' }
        elseif ($GK['PRIMARY_IP'] -and $GK['DNS_FWD_IP'] -and $GK['DNS_FWD_IP'] -ne $GK['PRIMARY_IP']) { $st = 'WARNING'; $d += "WARNING : hostname resolves to $($GK['DNS_FWD_IP']), but the VM IP is $($GK['PRIMARY_IP'])" }
        if ($rOk -and (($GK['DNS_REV_NAME'] -split '\.')[0]) -ne (($GK['DNS_FQDN'] -split '\.')[0])) { $d += "Note : reverse lookup returns another name than the hostname ($($GK['DNS_FQDN']))" }
        $ev = & $GEv 'DNS'
    } else {
        $qn = $toolsHost; if (-not $qn) { $qn = $vm.Name }
        $fwdIp = Resolve-Fwd $qn; $revNm = Resolve-Rev $primaryIp
        $d += "$(CB ([bool]$fwdIp)) Forward Lookup (hostname to IP)   $(CB ([bool]$revNm)) Reverse Lookup (IP to hostname)"
        $d += "Forward : hostname $qn -> $(if ($fwdIp) { $fwdIp } else { 'NOT resolved' })"
        $d += "Reverse : IP $primaryIp -> $(if ($revNm) { $revNm } else { 'NO PTR record' })"
        $d += '(source: lookup from jump host - guest DNS not validated)'
        if (-not $fwdIp -or -not $revNm) { $st = 'WARNING' }
        $ev = "[Jump host $env:COMPUTERNAME] Resolve-DnsName $qn -Type A => $fwdIp`n[Jump host] Resolve-DnsName $primaryIp -Type PTR => $revNm"
    }
    [void]$checks.Add((New-Check 8 'DNS Resolution' $st $d $ev 'Create or correct DNS A and PTR records'))

    # 9 Gateway ping
    if ($GK['GW_PING']) {
        $ok = ($GK['GW_PING'] -eq 'OK')
        $st = 'PASS'; if (-not $ok) { $st = 'FAIL' }
        $d = @("$(CB $ok) Success   $(CB (-not $ok)) Failed", "Gateway : $($GK['GATEWAY'])")
        if ($GK['GW_PING'] -eq 'NOGW') { $d += 'No default gateway configured in guest' }
        [void]$checks.Add((New-Check 9 'Gateway Ping Status' $st $d (& $GEv 'PING') 'Check gateway reachability / ICMP'))
    } else {
        [void]$checks.Add((New-Check 9 'Gateway Ping Status' 'UNVERIFIED' @("$CB0 Success   $CB0 Failed", "Gateway (VMware Tools) : $tGw", $NG)))
    }

    # 10 NIC check
    $d = @("Number of NICs : $($nics.Count) (vCenter)$(if ($GK['NIC_COUNT']) { " | $($GK['NIC_COUNT']) (guest OS)" })")
    $st = 'PASS'; $ni = 0; $nicEv = @()
    foreach ($n in $nics) {
        $ni++
        $spd = '1 Gbps (E1000 default)'; if ("$($n.Type)" -match 'Vmxnet') { $spd = '10 Gbps (VMXNET3 default)' }
        $con = 'Disconnected'; if ($n.ConnectionState.Connected) { $con = 'Connected' }
        $gkey = 'NICMAC_' + (($n.MacAddress -replace '[:-]', '').ToLower())
        $gInfo = ''; if ($GK[$gkey]) { $gp = $GK[$gkey] -split '\|'; $gInfo = " | Guest : $($gp[2]) $($gp[0]) $($gp[1])" }
        $d += "NIC $ni : $($n.Name) | Status : $con (vCenter) | Speed : $spd | MAC : $($n.MacAddress)$gInfo"
        $d += "      Type : $($n.Type) | Port Group : $($n.NetworkName) | Connect at Power On : $($n.ConnectionState.StartConnected)"
        if (-not $n.ConnectionState.Connected -and $vm.PowerState -eq 'PoweredOn') { $st = 'FAIL'; $d += "FAIL : $($n.Name) is not connected" }
        elseif (-not $n.ConnectionState.StartConnected) { if ($st -eq 'PASS') { $st = 'WARNING' }; $d += "WARNING : $($n.Name) 'Connect at Power On' is disabled" }
        $nicEv += "[vCenter] $($n.Name) Type=$($n.Type) PG=$($n.NetworkName) MAC=$($n.MacAddress) Connected=$($n.ConnectionState.Connected) StartConnected=$($n.ConnectionState.StartConnected)"
    }
    if (-not $nics.Count) { $st = 'FAIL'; $d += 'FAIL : VM has no network adapter' }
    [void]$checks.Add((New-Check 10 'NIC Check' $st $d (($nicEv -join "`n") + "`n" + (& $GEv 'NIC')) 'Connect NIC / enable Connect at Power On'))

    # 11 VLAN details
    $d = @(); $st = 'PASS'; $vlanIds = @(); $vlEv = @()
    foreach ($n in $nics) {
        $pg = $n.NetworkName
        if (-not $script:PgCache.ContainsKey($pg)) {
            $info = @{ Vlan = 'Unknown'; Sw = '-'; Type = '' }
            $vdpg = $null
            try { $vdpg = Get-VDPortgroup -Name $pg -ErrorAction Stop | Select-Object -First 1 } catch { }
            if ($vdpg) {
                $vc = $vdpg.VlanConfiguration
                $info.Vlan = 'None (VLAN 0)'; if ($vc) { $info.Vlan = "$vc" }
                $info.Sw = $vdpg.VDSwitch.Name; $info.Type = 'Distributed Switch'
            } else {
                $spg = $null
                try { $spg = Get-VirtualPortGroup -VMHost $vmhost -Name $pg -Standard -ErrorAction Stop | Select-Object -First 1 } catch { }
                if ($spg) { $info.Vlan = "VLAN $($spg.VLanId)"; $info.Sw = $spg.VirtualSwitchName; $info.Type = 'Standard Switch' }
                elseif ($n.ExtensionData.Backing -and $n.ExtensionData.Backing.GetType().Name -match 'Opaque') { $info.Vlan = 'NSX segment (opaque network)'; $info.Type = 'NSX' }
            }
            $script:PgCache[$pg] = $info
        }
        $info = $script:PgCache[$pg]
        $d += "$($n.Name) : $($info.Vlan) | Port Group : $pg | $($info.Type) : $($info.Sw)"
        $vlanIds += $info.Vlan
        $vlEv += "[vCenter] PortGroup '$pg' => $($info.Vlan) on $($info.Type) '$($info.Sw)'"
        if ($info.Vlan -eq 'Unknown') { $st = 'WARNING' }
    }
    if (-not $nics.Count) { $st = 'NA'; $d = @('No network adapters') }
    [void]$checks.Add((New-Check 11 'VLAN Details' $st $d ($vlEv -join "`n") 'Confirm VLAN / port group mapping for target'))

    # 12 VLAN status (dual NIC)
    if ($nics.Count -le 1) { [void]$checks.Add((New-Check 12 'VLAN Status (Same/Different)' 'NA' @('Single NIC VM - not applicable (applicable for Dual NIC VMs)'))) }
    else {
        $uniq = @($vlanIds | Select-Object -Unique)
        if ($uniq.Count -eq 1) { [void]$checks.Add((New-Check 12 'VLAN Status (Same/Different)' 'WARNING' @("$CB1 Same   $CB0 Different", "All $($nics.Count) NICs on $($uniq[0]) - confirm design / routing on target") ($vlEv -join "`n") 'Confirm multi-NIC same-VLAN design')) }
        else { [void]$checks.Add((New-Check 12 'VLAN Status (Same/Different)' 'PASS' @("$CB0 Same   $CB1 Different", ($uniq -join ' / ')) ($vlEv -join "`n"))) }
    }

    # 13 Snapshots
    if (-not $snaps.Count) { [void]$checks.Add((New-Check 13 'Snapshot Validation' 'PASS' @("$CB1 No Snapshot Present   $CB1 Validated") "[vCenter] Get-Snapshot -VM '$($vm.Name)' => none")) }
    else {
        $d = @("$CB0 No Snapshot Present   $CB1 Validated", "Snapshots found : $($snaps.Count)")
        foreach ($s in $snaps) { $d += " - $($s.Name) | Created $($s.Created.ToString('yyyy-MM-dd HH:mm')) | $([math]::Round($s.SizeGB,2)) GB" }
        [void]$checks.Add((New-Check 13 'Snapshot Validation' 'FAIL' $d (($snaps | ForEach-Object { "[vCenter] $($_.Name) Created=$($_.Created) SizeGB=$([math]::Round($_.SizeGB,2)) PowerState=$($_.PowerState)" }) -join "`n") 'Delete / consolidate existing snapshots'))
    }

    # 14 VM configuration (always INFO; findings are listed as notes)
    $d = @(); $warn = @()
    $cps = $v.Config.Hardware.NumCoresPerSocket
    $d += "vCPU : $($vm.NumCpu) ($cps cores/socket) | Memory : $($vm.MemoryGB) GB"
    $d += "Provisioned : $([math]::Round($vm.ProvisionedSpaceGB,2)) GB | Used : $([math]::Round($vm.UsedSpaceGB,2)) GB | Disks : $($disks.Count) ($([math]::Round((($disks | Measure-Object CapacityGB -Sum).Sum),2)) GB)"
    $sbt = $v.Config.BootOptions.EfiSecureBootEnabled
    $d += "HW Version : $($v.Config.Version) | Firmware : $($v.Config.Firmware) | Secure Boot : $(if ($null -ne $sbt) { $sbt } else { 'False' })"
    $d += "VMware Tools : $($v.Guest.ToolsRunningStatus) | Version $($v.Guest.ToolsVersion) | $($v.Guest.ToolsVersionStatus2)"
    $d += "CPU Hot Add : $($v.Config.CpuHotAddEnabled) | Memory Hot Add : $($v.Config.MemoryHotAddEnabled)"
    foreach ($ds in $dss) {
        $pct = 0; if ($ds.CapacityGB) { $pct = [math]::Round($ds.FreeSpaceGB * 100 / $ds.CapacityGB, 1) }
        $d += "Datastore : $($ds.Name) (Free $([math]::Round($ds.FreeSpaceGB,1)) of $([math]::Round($ds.CapacityGB,1)) GB, $pct% free)"
        if ($pct -lt 5) { $warn += "Note : Datastore $($ds.Name) critically low ($pct% free)" }
        elseif ($pct -lt $DatastoreFreeWarnPct) { $warn += "Note : Datastore $($ds.Name) below $DatastoreFreeWarnPct% free ($pct%)" }
    }
    $ts = "$($v.Guest.ToolsVersionStatus2)"
    if ($ts -eq 'guestToolsNotInstalled') { $warn += 'Note : VMware Tools not installed' }
    elseif ($ts -match 'SupportedOld|NeedUpgrade|TooOld|Blacklisted|Unmanaged') { $warn += "Note : VMware Tools upgrade recommended ($ts)" }
    if ($v.Guest.ToolsRunningStatus -ne 'guestToolsRunning' -and $vm.PowerState -eq 'PoweredOn') { $warn += 'Note : VMware Tools not running' }
    if ($cfgOS -and $toolsOS -and $cfgOS -ne $toolsOS) { $warn += "Note : Guest OS type mismatch: configured '$cfgOS' but running '$toolsOS'" }
    $d += $warn
    [void]$checks.Add((New-Check 14 'VM Configuration' 'INFO' $d ("[vCenter] NumCpu=$($vm.NumCpu) CoresPerSocket=$cps MemoryGB=$($vm.MemoryGB) HW=$($v.Config.Version) Firmware=$($v.Config.Firmware) SecureBoot=$sbt ToolsStatus=$ts`n" + (($dss | ForEach-Object { "[vCenter] Datastore $($_.Name) Capacity=$([math]::Round($_.CapacityGB,1))GB Free=$([math]::Round($_.FreeSpaceGB,1))GB" }) -join "`n")) 'Review VM configuration warnings (datastore free space, VMware Tools version, Guest OS type)'))

    # 15 Disk details
    $d = @('Filesystems / Utilization (source: VMware Tools) :'); $st = 'PASS'
    $tDisks = @($v.Guest.Disk)
    foreach ($gd in $tDisks) {
        if (-not $gd.Capacity) { continue }
        $u = [math]::Round(100 - ($gd.FreeSpace * 100 / $gd.Capacity), 1)
        $flag = ''
        if ($u -ge $DiskUsedFailPct) { $st = 'FAIL'; $flag = '  << CRITICAL' } elseif ($u -ge $DiskUsedWarnPct) { if ($st -eq 'PASS') { $st = 'WARNING' }; $flag = '  << HIGH' }
        $d += " - $($gd.DiskPath) | Size $([math]::Round($gd.Capacity/1GB,2)) GB | Free $([math]::Round($gd.FreeSpace/1GB,2)) GB | Used $u%$flag"
    }
    if (-not $tDisks.Count) { $d += ' - not reported by VMware Tools' }
    if ($GK['VOLUSE'] -and -not $tDisks.Count) {
        foreach ($pair in ($GK['VOLUSE'] -split ';' | Where-Object { $_ })) {
            $p = $pair -split '=', 2; $u = 0; [double]::TryParse($p[1], [ref]$u) | Out-Null
            $flag = ''; if ($u -ge $DiskUsedFailPct) { $st = 'FAIL'; $flag = '  << CRITICAL' } elseif ($u -ge $DiskUsedWarnPct) { if ($st -eq 'PASS') { $st = 'WARNING' }; $flag = '  << HIGH' }
            $d += " - $($p[0]) | Used $u% (guest OS)$flag"
        }
    }
    if ($g) {
        $d += "Disk layout (partition style) : $($GK['PART_STYLES'])"
        $d += "Filesystem types : $($GK['VOLUMES'])"
        if ((ToInt $GK['DISK_OFFLINE']) -gt 0) { $st = 'FAIL'; $d += "FAIL : $($GK['DISK_OFFLINE']) disk(s) OFFLINE in guest" }
    } else { $d += 'Disk layout (partition style / filesystem type) : not collected - guest access failed' }
    $fsEv = ($tDisks | ForEach-Object { "[vCenter] Guest.Disk $($_.DiskPath) Capacity=$($_.Capacity) Free=$($_.FreeSpace)" }) -join "`n"
    [void]$checks.Add((New-Check 15 'Disk Details' $st $d ($fsEv + "`n" + (& $GEv 'DISK')) 'Free disk space / bring disks online'))

    # 16 Disk mode
    $d = @(); $st = 'PASS'; $dEv = @()
    foreach ($hd in $disks) {
        $mode = 'Dependent'; if ("$($hd.Persistence)" -match 'Independent') { $mode = "$($hd.Persistence)" -replace 'Independent', 'Independent-' }
        $fmt = "$($hd.StorageFormat)"; $typ = "$($hd.DiskType)"
        $ck = $hd.ExtensionData.ControllerKey
        $ctl = $devices | Where-Object { $_.Key -eq $ck } | Select-Object -First 1
        $ctlTxt = '-'; if ($ctl) { $ctlTxt = "$($ctl.DeviceInfo.Label) $($ctl.BusNumber):$($hd.ExtensionData.UnitNumber) ($($ctl.GetType().Name -replace '^Virtual',''))" }
        $d += "$($hd.Name) | $([math]::Round($hd.CapacityGB,2)) GB | $mode | $fmt | $typ | $ctlTxt"
        if ("$($hd.Persistence)" -eq 'IndependentPersistent') { if ($st -eq 'PASS') { $st = 'WARNING' }; $d += "WARNING : $($hd.Name) is $mode - excluded from snapshots" }
        elseif ($mode -ne 'Dependent') { $st = 'FAIL'; $d += "FAIL : $($hd.Name) is $mode - excluded from snapshots, changes are lost at power off" }
        if ($typ -eq 'RawPhysical') { $st = 'FAIL'; $d += "FAIL : $($hd.Name) is a physical-mode RDM" }
        elseif ($typ -eq 'RawVirtual' -and $st -eq 'PASS') { $st = 'WARNING'; $d += "WARNING : $($hd.Name) is a virtual-mode RDM" }
        $dEv += "[vCenter] $($hd.Name) File=$($hd.Filename) Persistence=$($hd.Persistence) Format=$fmt Type=$typ"
    }
    if (-not $disks.Count) { $st = 'FAIL'; $d += 'No virtual disks found' }
    [void]$checks.Add((New-Check 16 'Disk Mode' $st $d ($dEv -join "`n") 'Change independent disks to Dependent / review RDMs'))

    # 17 CBT (VM level + per disk)
    $cbt = [bool]$v.Config.ChangeTrackingEnabled
    $adv = @{}
    try { foreach ($as in @(Get-AdvancedSetting -Entity $vm -Name '*ctkEnabled' -ErrorAction Stop)) { $adv[$as.Name.ToLower()] = "$($as.Value)" } } catch { }
    if ($adv.ContainsKey('ctkenabled')) { $vmCtkAdv = $adv['ctkenabled'] } else { $vmCtkAdv = '(not set)' }
    $d = @("$(CB $cbt) Enabled   $(CB (-not $cbt)) Disabled",
           "VM level : ChangeTrackingEnabled = $cbt | ctkEnabled = $vmCtkAdv",
           "Migration type : $MigrationType (CBT required only for Snapshot-based migration)",
           'Per-disk CBT status :')
    $diskOff = 0; $cbtEv = @("[vCenter] Config.ChangeTrackingEnabled = $cbt", "[vCenter] Get-AdvancedSetting -Name '*ctkEnabled' :")
    foreach ($advKey in ($adv.Keys | Sort-Object)) { $cbtEv += "   $advKey = $($adv[$advKey])" }
    if (-not $adv.Count) { $cbtEv += '   (no ctkEnabled advanced settings found)' }
    foreach ($hd in $disks) {
        $ck = $hd.ExtensionData.ControllerKey
        $ctl = $devices | Where-Object { $_.Key -eq $ck } | Select-Object -First 1
        $pref = Get-CtlPrefix $ctl
        $bus = 0; if ($ctl) { $bus = $ctl.BusNumber }
        $slot = "$pref$($bus):$($hd.ExtensionData.UnitNumber)"
        $slotKey = "$slot.ctkenabled"
        $val = '(not set)'; if ($adv.ContainsKey($slotKey)) { $val = $adv[$slotKey] }
        $chId = $null; try { $chId = $hd.ExtensionData.Backing.ChangeId } catch { }
        $indep = ("$($hd.Persistence)" -match 'Independent')
        $on = (($val -eq 'TRUE' -or $val -eq 'True') -or [bool]$chId)
        $state = 'Disabled'; if ($on) { $state = 'Enabled' }
        if ($indep) { $state = "$state (Independent disk - CBT not supported)" }
        if (-not $on) { $diskOff++ }
        $d += "   $($hd.Name) [$slot] | $([math]::Round($hd.CapacityGB,2)) GB | CBT : $state | $slot.ctkEnabled = $val | ChangeId : $(if ($chId) { $chId } else { '-' })"
        $cbtEv += "[vCenter] $($hd.Name) Slot=$slot File=$($hd.Filename) ctkEnabled=$val ChangeId=$chId Persistence=$($hd.Persistence)"
    }
    if (-not $disks.Count) { $d += '   No virtual disks found' }
    $st = 'PASS'
    if ($MigrationType -eq 'Snapshot') {
        if (-not $cbt) { $st = 'FAIL'; $d += 'FAIL : CBT disabled at VM level' }
        elseif ($diskOff -gt 0) { $st = 'WARNING'; $d += "WARNING : CBT not active on $diskOff of $($disks.Count) disk(s) - run a snapshot create/delete (stun) cycle to activate" }
    } else {
        if (-not $cbt) { $st = 'NA' }
    }
    [void]$checks.Add((New-Check 17 'CBT Enablement' $st $d ($cbtEv -join "`n") 'Enable CBT (ctkEnabled) for VM and all disks - requires stun / snapshot cycle'))

    # 18 VirtIO / QEMU
    if ($g) {
        $va = ToInt $GK['VIRTIO_APPS']; $vs = ToInt $GK['VIRTIO_SVCS']; $vr = ToInt $GK['VIRTIO_RUNNING']
        if ($osType -eq 'Windows') {
            if ($va -eq 0 -and $vs -eq 0) { $st = 'PASS'; $msg = 'Not installed - no VirtIO / QEMU programs, services or drivers' }
            elseif ($va -eq 0) { $st = 'WARNING'; $msg = "Not installed; $vs driver/service entry(ies) still registered ($vr running)" }
            else { $st = 'WARNING'; $msg = "Installed : $va program(s), $vs service/driver(s), $vr running - uninstall required" }
        } else {
            $mods = ToInt $GK['VIRTIO_MODS']
            if ($va -eq 0 -and $vr -eq 0) { $st = 'PASS'; $msg = "qemu-guest-agent / spice not installed (virtio kernel modules loaded: $mods - in-kernel, informational)" }
            else { $st = 'WARNING'; $msg = "QEMU/SPICE packages : $va | qemu-guest-agent running : $vr - remove before migration" }
        }
        [void]$checks.Add((New-Check 18 'VirtIO and QEMU Validation' $st @("$(CB ($st -ne 'PASS')) Uninstall (Only for VMware VMs)", $msg) (& $GEv 'VIRTIO') 'Uninstall VirtIO / QEMU guest components'))
    } else { [void]$checks.Add((New-Check 18 'VirtIO and QEMU Validation' 'UNVERIFIED' @("$CB0 Uninstall (Only for VMware VMs)", $NG))) }

    # 19 RiverMeadow RMS: both installation evidence and ALL detected services running required.
    if ($g -and $GK['RMS_COLLECTED'] -eq 'Yes') {
        $ra = ToInt $GK['RMS_APPS']; $rsv = ToInt $GK['RMS_SVCS']; $rr = ToInt $GK['RMS_RUNNING']
        $installed = ($ra -gt 0)
        $allRunning = ($rsv -gt 0 -and $rr -eq $rsv)
        $d = @("$(CB $installed) Agent installed   $(CB $allRunning) All services running",
               "RiverMeadow services running: $rr / $rsv")
        if ($installed -and $allRunning) { $st='PASS'; $d += 'Installation verified; all detected RiverMeadow services running' }
        else {
            $st='WARNING'
            if (-not $installed) { $d += 'No RiverMeadow installation evidence found' }
            if ($rsv -eq 0) { $d += 'No RiverMeadow services detected' }
            elseif (-not $allRunning) { $d += 'One or more RiverMeadow services stopped/inactive' }
        }
        if ($GK['RMS_NAMES']) { $d += "Installation evidence: $($GK['RMS_NAMES'])" }
        if ($GK['RMS_SVCLIST']) {
            foreach ($entry in @($GK['RMS_SVCLIST'] -split ';' | Where-Object { $_.Trim() })) {
                $d += "Service evidence: $($entry.Trim())"
            }
        }
        [void]$checks.Add((New-Check 19 'RiverMeadow RMS Agent and Services' $st $d (& $GEv 'RMS') 'Install/verify RiverMeadow agent and start all required RMS services'))
    } else {
        [void]$checks.Add((New-Check 19 'RiverMeadow RMS Agent and Services' 'UNVERIFIED' @($NG, 'RMS collection unavailable or incomplete') (& $GEv 'RMS')))
    }
    # 20 Zabbix Agent: installation and every detected agent service must be running.
    if ($g -and $GK['ZBX_COLLECTED'] -eq 'Yes') {
        $za=ToInt $GK['ZBX_APPS']; $zc=ToInt $GK['ZBX_SVCS']; $zr=ToInt $GK['ZBX_RUNNING']
        $zi=($za -gt 0); $zall=($zc -gt 0 -and $zr -eq $zc)
        $d=@("$(CB $zi) Zabbix agent installed   $(CB $zall) All agent services running", "Zabbix services running: $zr / $zc")
        if ($zi -and $zall) { $st='PASS'; $d+='Installed Zabbix agent; all detected agent services running' }
        else {
            $st='WARNING'
            if (-not $zi) { $d+='No registered Zabbix agent installation/package detected' }
            if ($zc -eq 0) { $d+='No Zabbix agent service detected' }
            elseif (-not $zall) { $d+='One or more Zabbix agent services stopped/inactive' }
        }
        if ($GK['ZBX_NAMES']) { $d+="Installation evidence: $($GK['ZBX_NAMES'])" }
        if ($GK['ZBX_SVCLIST']) { foreach ($entry in @($GK['ZBX_SVCLIST'] -split ';' | Where-Object { $_.Trim() })) { $d+="Service evidence: $($entry.Trim())" } }
        [void]$checks.Add((New-Check 20 'Zabbix Agent Installation and Services' $st $d (& $GEv 'ZABBIX') 'Install/verify Zabbix agent and start its services'))
    } else { [void]$checks.Add((New-Check 20 'Zabbix Agent Installation and Services' 'UNVERIFIED' @($NG, 'Zabbix service collection unavailable') (& $GEv 'ZABBIX'))) }

    # 21 CommVault agent
    if ($g) {
        $ca = ToInt $GK['CV_APPS']; $cvs = ToInt $GK['CV_SVCS']; $cr = ToInt $GK['CV_RUNNING']
        $inst = ($ca + $cvs) -gt 0
        $d = @("$(CB $inst) Installed   $(CB ($inst -and $cr -gt 0)) Verified")
        if ($inst -and $cr -gt 0) { $st = 'PASS'; $d += "CommVault agent installed and running ($cr service(s)/process(es) running)" }
        elseif ($inst) { $st = 'WARNING'; $d += 'CommVault agent installed but services NOT running' }
        else { $st = 'WARNING'; $d += 'CommVault agent not installed' }
        if ($GK['CV_NAMES'])   { $d += "Program(s) : $(($GK['CV_NAMES']) -replace ';\s*$','')" }
        if ($GK['CV_SVCLIST']) { $d += "Service(s) : $(($GK['CV_SVCLIST']) -replace ';\s*$','')" }
        [void]$checks.Add((New-Check 21 'CommVault Agent Installation' $st $d (& $GEv 'COMMVAULT') 'Install / start CommVault agent'))
    } else { [void]$checks.Add((New-Check 21 'CommVault Agent Installation' 'UNVERIFIED' @("$CB0 Installed   $CB0 Verified", $NG))) }

    # 22 Static routes - expected route per VM (CSV) or from -ExpectedRoute* parameters
    if ($g) {
        $persist = @(($GK['PERSIST_ROUTES'] -split ';') | Where-Object { $_ })
        $active  = @(($GK['ROUTES_ACTIVE'] -split ';') | Where-Object { $_ })
        $d = @()
        foreach ($p in $persist) {
            if ($osType -eq 'Windows') { $pp = $p -split ','; $pl = ConvertTo-PrefixLen $pp[1]; $d += "Persistent : $($pp[0]) mask $($pp[1]) ( /$pl ) via $($pp[2]) metric $($pp[3])" }
            else { $pp = $p -split ','; $d += "Persistent : $($pp[0]) via $(if ($pp.Count -gt 1 -and $pp[1]) { $pp[1] } else { '?' })" }
        }
        if (-not $persist.Count) { $d += 'Persistent static routes : none' }

        $eNet = $ExpectedRouteNetwork; $eMask = $ExpectedRouteMask; $eGw = $ExpectedRouteGateway; $eSrc = 'script parameters'
        if ($Route -and $Route.Network) { $eNet = $Route.Network; $eMask = $Route.Mask; $eGw = $Route.Gateway; $eSrc = 'VM list' }
        if (-not $eNet -or -not $eGw) {
            $st = 'INFO'; $added = $false
            $d += 'No expected CommVault route configured for this VM (RouteNetwork/RouteGateway empty) - listing only'
        } else {
            if (-not $eMask) { $eMask = '255.255.255.255' }
            $persistOk = $false; $activeOk = $false
            foreach ($p in $persist) {
                $pp = @($p -split ',')
                if ($osType -eq 'Windows') {
                    if ($pp[0] -eq $eNet -and $pp[1] -eq $eMask -and $pp[2] -eq $eGw) { $persistOk = $true }
                } else {
                    $dst = ($pp[0] -replace '/32$', '')
                    if ($dst -eq $eNet -and $pp.Count -gt 1 -and $pp[1] -eq $eGw) { $persistOk = $true }
                }
            }
            foreach ($p in $active) {
                $pp = @($p -split ',')
                if (($pp[0] -replace '/32$', '') -eq $eNet -and $pp.Count -gt 1 -and $pp[1] -eq $eGw) { $activeOk = $true }
            }
            if ($osType -eq 'Windows' -and -not $activeOk) {
                # active table from 'route print -4' evidence
                $rx = '(?m)^\s*' + [regex]::Escape($eNet) + '\s+' + [regex]::Escape($eMask) + '\s+' + [regex]::Escape($eGw) + '\s'
                if ("$($GSEC['ROUTES'])" -match $rx) { $activeOk = $true }
            }
            $added = ($persistOk -or $activeOk)
            $d += "Expected route ($eSrc) : $eNet mask $eMask via $eGw"
            if ($persistOk) { $st = 'PASS'; $d += 'Expected route PRESENT and persistent' }
            elseif ($activeOk) { $st = 'WARNING'; $d += 'Expected route is ACTIVE but NOT persistent - lost on reboot' }
            else { $st = 'WARNING'; $d += 'Expected route MISSING' }
            if ($GK['GATEWAY'] -and $GK['GATEWAY'] -ne $eGw -and $GK['PRIMARY_IP']) {
                $d += "Note : VM default gateway is $($GK['GATEWAY']) (VM IP $($GK['PRIMARY_IP'])) - confirm $eGw is on the VM's subnet"
            }
        }
        $d = @("$(CB $added) Added   $(CB ($st -eq 'PASS')) Verified", "Persistent routes found : $($persist.Count)") + $d
        [void]$checks.Add((New-Check 22 'CommVault Agent Static Routes' $st $d (& $GEv 'ROUTES') 'Add persistent static route for CommVault (route -p add / route-ethX / nmcli)'))
    } else { [void]$checks.Add((New-Check 22 'CommVault Agent Static Routes' 'UNVERIFIED' @("$CB0 Added   $CB0 Verified", $NG))) }

    # 23 Roles
    if ($g) {
        $d = @()
        if ($osType -eq 'Windows') {
            $rl = @(($GK['ROLES'] -split ',\s*') | Where-Object { $_ })
            $d += "Roles installed : $($rl.Count)"
            foreach ($x in $rl) { $d += " - $x" }
            if (-not $rl.Count) { $d += ' - None' }
            if ($GK['SQL']) { $d += "SQL Server : $($GK['SQL'])" }
        } else {
            $rl = @(($GK['ROLES'] -split ',') | Where-Object { $_ })
            $d += "Key services running : $($rl.Count)"
            foreach ($x in $rl) { $d += " - $x" }
            if (-not $rl.Count) { $d += ' - None detected' }
        }
        [void]$checks.Add((New-Check 23 'Role Installed on VM' 'INFO' $d (& $GEv 'ROLES')))
    } else { [void]$checks.Add((New-Check 23 'Role Installed on VM' 'UNVERIFIED' @($NG))) }

    # 24 Time zone
    if ($g) {
        $d = @("Time Zone : $($GK['TZ_NAME'])",
               "Time Zone ID : $($GK['TZ_ID'])",
               "UTC Offset : $($GK['UTC_OFFSET'])",
               "Local time on VM : $($GK['LOCAL_TIME'])",
               "Time source (NTP) : $($GK['NTP_SOURCE'])")
        if ($GK['NTP_LASTSYNC']) { $d += "Last sync / status : $($GK['NTP_LASTSYNC'])" }
        $st = 'PASS'
        if (-not $GK['TZ_ID'] -and -not $GK['TZ_NAME']) { $st = 'WARNING'; $d += 'WARNING : Time zone could not be determined' }
        if ($ExpectedTimeZone -and $GK['TZ_ID'] -ne $ExpectedTimeZone) { $st = 'WARNING'; $d += "WARNING : Expected time zone '$ExpectedTimeZone'" }
        if ($GK['NTP_SOURCE'] -match 'Local CMOS Clock|Free-running|unknown|VM IC Time') { if ($st -eq 'PASS') { $st = 'WARNING' }; $d += "WARNING : No external NTP source ($($GK['NTP_SOURCE']))" }
        if ($GK['NTP_LASTSYNC'] -match 'synchronized=no') { if ($st -eq 'PASS') { $st = 'WARNING' }; $d += 'WARNING : System clock not synchronized' }
        [void]$checks.Add((New-Check 24 'Time Zone' $st $d (& $GEv 'TIME') 'Correct time zone / configure NTP source'))
    } else { [void]$checks.Add((New-Check 24 'Time Zone' 'UNVERIFIED' @($NG))) }

    # 25 Pending reboot (+ uptime > 90 days)
    if ($g) {
        $pend = ($GK['PENDING_REBOOT'] -eq 'Yes')
        $uptimeDays = 0.0
        [void][double]::TryParse(("$($GK['UPTIME_DAYS'])" -replace ',', '.'), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$uptimeDays)
        $uptimeExceeded = ($uptimeDays -gt 90)
        $d = @("$(CB $pend) Reboot Pending   $(CB (-not $pend)) No Reboot Required")
        $st = 'PASS'
        if ($pend) {
            $st = 'WARNING'
            $d += 'Reboot pending - reason(s) :'
            foreach ($x in (($GK['REBOOT_REASONS'] -split ';') | Where-Object { $_.Trim() })) { $d += " - $($x.Trim())" }
        } else {
            $d += "No authoritative $osType reboot requirement detected."
        }
        if ($uptimeExceeded) { $st = 'WARNING'; $d += "WARNING : Server uptime exceeds 90 days ($uptimeDays days)" }
        $pfCount = ToInt $GK['PENDING_FILE_RENAMES']
        if ($pfCount -gt 0) { $d += "PendingFileRenameOperations : $pfCount entrie(s) (informational only)" }
        $d += "Last boot : $($GK['LAST_BOOT']) | Uptime : $($GK['UPTIME_DAYS']) days"
        [void]$checks.Add((New-Check 25 'Pending Reboot' $st $d (& $GEv 'REBOOT') 'Reboot the VM before migration (after change approval)'))
    } else { [void]$checks.Add((New-Check 25 'Pending Reboot' 'UNVERIFIED' @($NG))) }

    # 3 again: the login is good enough when it could run every other check. The privilege level stays visible as a note.
    $c3 = $checks | Where-Object { $_.No -eq 3 } | Select-Object -First 1
    if ($access -eq 'OK' -and $c3.Status -ne 'PASS' -and $GSEC.ContainsKey('REBOOT') -and -not @($checks | Where-Object { $_.Status -eq 'UNVERIFIED' }).Count) {
        $c3.Status = 'PASS'
        $c3.Details = @("$CB1 Verified", "Credential used : $gUser via $gMethod", 'Guest login works and all other checks could be run', "Note : $c3Msg") -join "`n"
    }

    $checks = @(Set-CheckLayout $checks)

    # ---------------- Evidence files ----------------
    $evTxt = New-Object System.Text.StringBuilder
    [void]$evTxt.AppendLine("Pre-check evidence : $($vm.Name)   generated $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') by $env:USERDOMAIN\$env:USERNAME on $env:COMPUTERNAME")
    [void]$evTxt.AppendLine($vcEvidence.ToString())
    [void]$evTxt.AppendLine('Guest access diagnostics:'); foreach ($x in $diag) { [void]$evTxt.AppendLine(" - $x") }
    foreach ($c in $checks) {
        [void]$evTxt.AppendLine(''); [void]$evTxt.AppendLine(('=' * 100))
        [void]$evTxt.AppendLine("#$($c.No) $($c.Item) : $($c.Status)"); [void]$evTxt.AppendLine($c.Details)
        if ($c.Evidence) { [void]$evTxt.AppendLine('--- evidence ---'); [void]$evTxt.AppendLine($c.Evidence) }
    }
    Set-Content -Path (Join-Path $evDir 'precheck-evidence.txt') -Value $evTxt.ToString() -Encoding UTF8

    $overall = 'PASS'
    if (@($checks | Where-Object { $_.Status -eq 'FAIL' }).Count) { $overall = 'FAIL' }
    elseif (@($checks | Where-Object { $_.Status -in 'WARNING', 'UNVERIFIED' }).Count) { $overall = 'WARNING' }

    return [pscustomobject]@{
        VMName = $vm.Name; Hostname = $hostnameFinal; IP = $(if ($ipFinal) { $ipFinal } else { '-' }); OS = $osFinal
        Cluster = $(if ($cluster) { $cluster.Name } else { '-' }); Access = $access; AccessText = $accessText
        Method = $gMethod; User = $gUser
        Diag = $diag; Fix = $fix; Checks = $checks; Overall = $overall; EvidenceDir = $evDir
    }
}

# ----------------------------------------------------------------------------------------------
# HTML report
# ----------------------------------------------------------------------------------------------
function Get-Badge([string]$s) { $t = $s; if ($s -eq 'NA') { $t = 'N/A' }; "<span class='b $s'>$t</span>" }
function Format-Det([string]$s) { (HE $s) -replace "`r?`n", '<br>' }

function New-ConsolidatedPanel($Results) {
    # every check of every VM in one table; the filter bar decides which rows are visible
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("<div class='panel' id='con' style='display:none'><h3 style='margin-top:0'>Consolidated View</h3>")
    [void]$sb.Append("<table><thead><tr><th style='width:45px'>No.</th><th style='width:230px'>Check Item</th><th style='width:95px'>Status</th><th>Details / Status</th><th style='width:220px'>Action</th></tr></thead>")
    $idx = 0
    foreach ($r in $Results) {
        $idx++
        [void]$sb.Append("<tbody class='blk' data-vm='vm$idx'><tr class='vmhead'><td colspan='5'><b>$(HE $r.VMName)</b> &nbsp; $(Get-Badge $r.Overall) &nbsp; <span class='mini'>Hostname $(HE $r.Hostname) | IP $(HE $r.IP) | OS $(HE $r.OS) | Cluster $(HE $r.Cluster) | Guest access: $(HE $r.AccessText)</span></td></tr>")
        foreach ($ck in $r.Checks) {
            $act = ''; if ($ck.Status -notin 'PASS', 'NA', 'INFO') { $act = HE $ck.Action }
            [void]$sb.Append("<tr class='r-$($ck.Status)' data-s='$($ck.Status)'><td class='c'>$($ck.No)</td><td>$(HE $ck.Item)</td><td>$(Get-Badge $ck.Status)</td><td class='det'>$(Format-Det $ck.Details)</td><td>$act</td></tr>")
        }
        [void]$sb.Append('</tbody>')
    }
    [void]$sb.Append('</table></div>')
    return $sb.ToString()
}

function New-HtmlReport($Results, [string]$Path) {
    $total = $Results.Count
    $nP = @($Results | Where-Object { $_.Overall -eq 'PASS' }).Count
    $nW = @($Results | Where-Object { $_.Overall -eq 'WARNING' }).Count
    $nF = @($Results | Where-Object { $_.Overall -eq 'FAIL' }).Count
    $runBy = "$env:USERNAME"
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append(@"
<!DOCTYPE html><html><head><meta charset="utf-8"><title>Migration Pre-Check Validation - $(HE $Customer)</title>
<style>
body{font-family:'Segoe UI',Arial,sans-serif;background:#eef2f7;margin:0;color:#1d2939;font-size:13px}
.hdr{background:linear-gradient(90deg,#0b2e59,#1f5fa8);color:#fff;padding:22px 32px}.hdr h1{margin:0;font-size:24px}.hdr div{opacity:.9;margin-top:6px}
.wrap{padding:20px 32px}.cards{display:flex;gap:14px;margin-bottom:18px}
.card{flex:1;background:#fff;border-radius:10px;padding:14px 18px;box-shadow:0 2px 8px #0001;border-top:4px solid #1f5fa8;cursor:pointer;transition:transform .1s,box-shadow .1s}
.card:hover{transform:translateY(-2px);box-shadow:0 4px 14px #0002}.card.sel{outline:3px solid #1f5fa8}
.card .n{font-size:28px;font-weight:700}.card .h{font-size:11px;color:#667085}.card.p{border-color:#12b76a}.card.w{border-color:#f79009}.card.f{border-color:#f04438}
.card.p.sel{outline-color:#12b76a}.card.w.sel{outline-color:#f79009}.card.f.sel{outline-color:#f04438}
.panel{background:#fff;border-radius:10px;padding:16px;box-shadow:0 2px 8px #0001;margin-bottom:18px}
table{width:100%;border-collapse:collapse}th{background:#1f3b63;color:#fff;text-align:left;padding:8px;font-weight:600}td{padding:7px 8px;border-bottom:1px solid #e4e7ec;vertical-align:top}
td.c{text-align:center}.det{font-family:Consolas,'Segoe UI',monospace;font-size:12px;line-height:1.55;white-space:pre-wrap}
.b{display:inline-block;padding:2px 9px;border-radius:10px;font-size:11px;font-weight:700;color:#fff}
.PASS{background:#12b76a}.WARNING{background:#f79009}.FAIL{background:#f04438}.INFO{background:#2e90fa}.NA{background:#98a2b3}.UNVERIFIED{background:#7a5af8}.OK{background:#12b76a}.FAILED{background:#f04438}.SKIPPED{background:#98a2b3}.NOTFOUND{background:#f04438}
tr.r-FAIL td{background:#fef3f2}tr.r-WARNING td{background:#fffaeb}tr.r-UNVERIFIED td{background:#f6f5ff;color:#667085}
tr.vmhead td{background:#e8eef7;border-top:2px solid #1f3b63}tr.grp td{background:#dfe8f4;color:#0b2e59;font-weight:700;padding:6px 10px}
.vm{background:#fff;border-radius:10px;box-shadow:0 2px 8px #0001;margin-bottom:18px;overflow:hidden}
.vm summary{padding:12px 16px;background:#f2f6fb;cursor:pointer;font-size:15px}.vmn{font-weight:700;margin-right:8px}.mini{margin-left:14px;color:#475467;font-size:12px}
.meta{padding:8px 16px;color:#344054}.act{padding:6px 16px 14px}.act li{margin:4px 0}
.diag{margin:6px 16px 12px;padding:10px 14px;background:#fef3f2;border-left:4px solid #f04438;border-radius:6px}.diag h4{margin:0 0 6px}.diag li{margin:3px 0;font-family:Consolas,monospace;font-size:12px}
.diag.ok{background:#ecfdf3;border-left-color:#12b76a}
.ev{margin-top:6px;white-space:normal}.ev summary{cursor:pointer;color:#1f5fa8;font-size:11px;font-weight:600;font-family:'Segoe UI',Arial,sans-serif}
.ev pre{background:#0f172a;color:#e2e8f0;padding:8px 10px;border-radius:6px;max-height:340px;overflow:auto;font-size:11px;white-space:pre-wrap;margin:6px 0 0}
.bar{display:flex;flex-wrap:wrap;gap:10px;align-items:center;margin-bottom:14px;padding:10px 14px;background:#fff;border-radius:10px;box-shadow:0 2px 8px #0002;position:sticky;top:0;z-index:5}
button,.dd>summary{padding:6px 12px;border:1px solid #98a2b3;border-radius:6px;background:#fff;font:inherit;cursor:pointer}
button:hover,.dd>summary:hover{background:#f2f6fb}button.on{background:#1f3b63;color:#fff;border-color:#1f3b63}button.pdf{background:#1f5fa8;color:#fff;border-color:#1f5fa8;font-weight:600}
.dd{position:relative}.dd>summary{list-style:none;min-width:150px}.dd>summary::-webkit-details-marker{display:none}.dd>summary:after{content:'\25BE';float:right;margin-left:10px}
.dd>div{position:absolute;left:0;top:calc(100% + 4px);min-width:250px;max-height:340px;overflow:auto;background:#fff;border:1px solid #98a2b3;border-radius:8px;box-shadow:0 8px 24px #0003;padding:8px;z-index:9}
.dd label{display:block;padding:5px 6px;border-radius:5px;cursor:pointer;white-space:nowrap}.dd label:hover{background:#f2f6fb}.dd label.all{font-weight:700;border-bottom:1px solid #e4e7ec;border-radius:0;margin-bottom:4px}
.dd input[type=text]{width:100%;box-sizing:border-box;padding:6px 8px;margin-bottom:6px;border:1px solid #98a2b3;border-radius:6px;font:inherit}
.sep{width:1px;height:24px;background:#d0d5dd}#shown{color:#475467;margin-left:auto}#pinfo{display:none}
.legend span{margin-right:6px}.foot{color:#667085;padding:10px 32px 30px}
@page{size:A4 landscape;margin:10mm}
@media print{
*{-webkit-print-color-adjust:exact;print-color-adjust:exact}
body{background:#fff;font-size:10px}.hdr{padding:12px 16px}.hdr h1{font-size:18px}.wrap{padding:10px 0}.foot{padding:6px 0}
.bar,.cards,.diag.ok,.ev:not([open]){display:none!important}#pinfo{display:block;margin:0 0 10px}
.panel,.vm{box-shadow:none;border:1px solid #d0d5dd;border-radius:0;overflow:visible}.det{font-size:9px;line-height:1.4}td,th{padding:4px 6px}
tr{break-inside:avoid}tr.grp,tr.vmhead,.vm summary,h3,h4{break-after:avoid}thead{display:table-header-group}.ev pre{max-height:none}a{color:inherit;text-decoration:none}
}
</style>
<script>
var view='vm';
function all(q,root){return Array.prototype.slice.call((root||document).querySelectorAll(q));}
function el(id){return document.getElementById(id);}
function show(e,on){e.style.display=on?'':'none';}
function picked(id){return all('#'+id+' input[data-v]').filter(function(x){return x.checked;}).map(function(x){return x.getAttribute('data-v');});}
function mark(id,f){all('#'+id+' input[data-v]').forEach(function(x){x.checked=f(x);});apply();}
function label(id,name){
  var t=all('#'+id+' input[data-v]'),c=t.filter(function(x){return x.checked;}),a=el(id).querySelector('.all input');
  a.checked=(c.length===t.length);a.indeterminate=(c.length>0&&c.length<t.length);
  var txt=c.length===t.length?'All':c.length===0?'None':c.length<3?c.map(function(x){return x.getAttribute('data-n');}).join(', '):c.length+' of '+t.length;
  el(id).querySelector('summary').textContent=name+': '+txt;return txt;
}
function apply(){
  var v=picked('ddvm'),s=picked('ddst'),every=s.length===all('#ddst input[data-v]').length,nv=0,nc=0;
  all('.blk').forEach(function(b){
    var on=v.indexOf(b.getAttribute('data-vm'))>=0,n=0;
    all('tr[data-s]',b).forEach(function(r){var m=s.indexOf(r.getAttribute('data-s'))>=0;show(r,m);if(m){n++;}});
    all('tr.grp',b).forEach(function(g){var r=g.nextElementSibling,any=false;while(r&&!r.classList.contains('grp')){if(r.style.display!=='none'){any=true;}r=r.nextElementSibling;}show(g,any);});
    all('li[data-s]',b).forEach(function(l){show(l,s.indexOf(l.getAttribute('data-s'))>=0);});
    all('.act',b).forEach(function(a){show(a,all('li',a).some(function(l){return l.style.display!=='none';}));});
    show(b,on&&(n>0||every));
    if(on&&n>0&&b.classList.contains('vm')){nv++;nc+=n;}
  });
  all('#sum tr[data-vm]').forEach(function(r){show(r,v.indexOf(r.getAttribute('data-vm'))>=0);});
  show(el('con'),view==='con'&&nc>0);show(el('vms'),view==='vm');show(el('empty'),nc===0);
  el('bvm').className=view==='vm'?'on':'';el('bcon').className=view==='con'?'on':'';
  var a=label('ddvm','VMs'),b=label('ddst','Status');
  el('shown').textContent='Showing '+nv+' of '+all('.vm').length+' VMs, '+nc+' of '+all('.vm tr[data-s]').length+' checks';
  el('pinfo').textContent='Filter - VMs: '+a+' | Check status: '+b+' | '+el('shown').textContent;
}
function clr(){all('.card').forEach(function(c){c.classList.remove('sel');});}
function setView(x){view=x;apply();}
function flt(s){
  clr();el('card-'+s).classList.add('sel');view='con';
  mark('ddvm',function(x){return s==='ALL'||x.getAttribute('data-o')===s;});
  el('bar').scrollIntoView({behavior:'smooth'});
}
function pick(v){clr();view='vm';mark('ddvm',function(x){return x.getAttribute('data-v')===v;});el(v).open=true;el('bar').scrollIntoView();}
function find(t){t=t.toLowerCase();all('#ddvm label[data-n]').forEach(function(l){show(l,l.getAttribute('data-n').toLowerCase().indexOf(t)>=0);});}
function reset(){clr();view='vm';el('find').value='';find('');all('#ddst input[data-v]').forEach(function(x){x.checked=true;});mark('ddvm',function(){return true;});}
var shut=[],title=document.title;
window.addEventListener('beforeprint',function(){
  shut=all('.vm').filter(function(e){return !e.open;});shut.forEach(function(e){e.open=true;});
  var s=picked('ddst');document.title=el('bar').getAttribute('data-file')+(s.length===all('#ddst input[data-v]').length?'':'-'+s.join('-'));
});
window.addEventListener('afterprint',function(){shut.forEach(function(e){e.open=false;});document.title=title;});
document.addEventListener('click',function(e){all('.dd[open]').forEach(function(d){if(!d.contains(e.target)){d.open=false;}});});
window.addEventListener('DOMContentLoaded',apply);
function tog(o){var e=document.querySelectorAll('.vm');for(var i=0;i<e.length;i++){e[i].open=o;}}
function evs(o){var e=document.querySelectorAll('details.ev');for(var i=0;i<e.length;i++){e[i].open=o;}}
</script></head><body>
<div class="hdr"><h1>Migration Pre-Check Validation Report</h1>
<div>Customer: <b>$(HE $Customer)</b> &nbsp;|&nbsp; vCenter: <b>$(HE $script:VC.Name)</b> &nbsp;|&nbsp; Migration Type: <b>$MigrationType</b> &nbsp;|&nbsp; Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm') &nbsp;|&nbsp; Run by: $(HE $runBy)</div></div>
<div class="wrap">
<div class="cards">
<div class="card" id="card-ALL" onclick="flt('ALL')"><div>Total VMs</div><div class="n">$total</div><div class="h">Click to view all in one place</div></div>
<div class="card p" id="card-PASS" onclick="flt('PASS')"><div>Ready (PASS)</div><div class="n">$nP</div><div class="h">Click to view details</div></div>
<div class="card w" id="card-WARNING" onclick="flt('WARNING')"><div>Needs Attention (WARNING)</div><div class="n">$nW</div><div class="h">Click to view details</div></div>
<div class="card f" id="card-FAIL" onclick="flt('FAIL')"><div>Blocked (FAIL)</div><div class="n">$nF</div><div class="h">Click to view details</div></div>
</div>
"@)
    [void]$sb.Append(@"
<div id="pinfo"></div>
<div class="panel" id="sum"><h3 style="margin-top:0">VM Summary</h3>
<table><thead><tr><th>VM Name</th><th>Hostname</th><th>IP Address</th><th>OS</th><th>Cluster</th><th>Guest Access</th><th>Overall</th><th>PASS</th><th>WARN</th><th>FAIL</th><th>UNVERIFIED</th></tr></thead><tbody>
"@)
    $idx = 0
    foreach ($r in $Results) {
        $idx++
        $cP = @($r.Checks | Where-Object { $_.Status -eq 'PASS' }).Count; $cW = @($r.Checks | Where-Object { $_.Status -eq 'WARNING' }).Count
        $cF = @($r.Checks | Where-Object { $_.Status -eq 'FAIL' }).Count; $cU = @($r.Checks | Where-Object { $_.Status -eq 'UNVERIFIED' }).Count
        $r | Add-Member -NotePropertyName Counts -NotePropertyValue @($cP, $cW, $cF, $cU) -Force
        [void]$sb.Append("<tr data-vm='vm$idx'><td><a href='#' onclick=`"pick('vm$idx');return false;`">$(HE $r.VMName)</a></td><td>$(HE $r.Hostname)</td><td>$(HE $r.IP)</td><td>$(HE $r.OS)</td><td>$(HE $r.Cluster)</td><td><span class='b $($r.Access)'>$(HE $r.AccessText)</span></td><td>$(Get-Badge $r.Overall)</td><td class='c'>$cP</td><td class='c'>$cW</td><td class='c'>$cF</td><td class='c'>$cU</td></tr>")
    }
    [void]$sb.Append("</tbody></table>`n<p class=`"legend`"><span class=`"b PASS`">PASS</span>Validated OK <span class=`"b WARNING`">WARNING</span>Review / action recommended <span class=`"b FAIL`">FAIL</span>Must be fixed before migration <span class=`"b INFO`">INFO</span>Information <span class=`"b UNVERIFIED`">UNVERIFIED</span>Needs guest access <span class=`"b NA`">N/A</span>Not applicable</p></div>`n")
    [void]$sb.Append("<div class='bar' id='bar' data-file='$(HE ([IO.Path]::GetFileNameWithoutExtension($Path)))'><details class='dd' id='ddvm'><summary>VMs</summary><div><input type='text' id='find' placeholder='Search VM' oninput='find(this.value)'><label class='all'><input type='checkbox' checked onchange=`"var c=this.checked;clr();mark('ddvm',function(x){return c&&x.parentNode.style.display!=='none';})`"> Select all</label>")
    $idx = 0; foreach ($r in $Results) { $idx++; [void]$sb.Append("<label data-n='$(HE $r.VMName)'><input type='checkbox' checked data-v='vm$idx' data-n='$(HE $r.VMName)' data-o='$($r.Overall)' onchange='clr();apply()'> $(HE $r.VMName) $(Get-Badge $r.Overall)</label>") }
    [void]$sb.Append("</div></details><details class='dd' id='ddst'><summary>Status</summary><div><label class='all'><input type='checkbox' checked onchange=`"var c=this.checked;mark('ddst',function(){return c;})`"> Select all</label>")
    foreach ($x in 'PASS', 'WARNING', 'FAIL', 'INFO', 'UNVERIFIED', 'NA') { $t = $x; if ($x -eq 'NA') { $t = 'N/A' }; [void]$sb.Append("<label><input type='checkbox' checked data-v='$x' data-n='$t' onchange='apply()'> $(Get-Badge $x)</label>") }
    [void]$sb.Append("</div></details><button onclick='reset()'>Reset</button><span class='sep'></span><button id='bvm' onclick=`"setView('vm')`">Per VM</button><button id='bcon' onclick=`"setView('con')`">Consolidated</button><span class='sep'></span><button onclick='tog(true)'>Expand All</button><button onclick='tog(false)'>Collapse All</button><button onclick='evs(true)'>Show All Evidence</button><button onclick='evs(false)'>Hide Evidence</button><button class='pdf' onclick='window.print()' title='Choose Save as PDF as the printer. Only the filtered VMs and checks are exported.'>Export PDF</button><span id='shown'></span></div>")
    [void]$sb.Append("<div class='panel' id='empty' style='display:none'>No checks match the selected VMs and status.</div>")
    [void]$sb.Append((New-ConsolidatedPanel $Results))
    [void]$sb.Append("<div id='vms'>")

    $idx = 0
    foreach ($r in $Results) {
        $idx++
        $c = $r.Counts
        [void]$sb.Append("<details class='vm blk' id='vm$idx' data-vm='vm$idx' open><summary><span class='vmn'>$(HE $r.VMName)</span> $(Get-Badge $r.Overall)<span class='mini'>PASS $($c[0]) &middot; WARNING $($c[1]) &middot; FAIL $($c[2]) &middot; UNVERIFIED $($c[3]) &middot; Guest access: $(HE $r.AccessText)$(if ($r.User) { " as '" + (HE $r.User) + "'" })</span></summary>")
        [void]$sb.Append("<div class='meta'><b>Hostname:</b> $(HE $r.Hostname) &nbsp; <b>IP:</b> $(HE $r.IP) &nbsp; <b>OS:</b> $(HE $r.OS) &nbsp; <b>Cluster:</b> $(HE $r.Cluster)$(if ($r.EvidenceDir) { " &nbsp; <b>Evidence file:</b> " + (HE ((Split-Path $EvidenceRoot -Leaf) + '\' + (Split-Path $r.EvidenceDir -Leaf) + '\precheck-evidence.txt')) })</div>")
        $okCls = ''; if ($r.Access -eq 'OK') { $okCls = ' ok' }
        [void]$sb.Append("<div class='diag$okCls'><h4>Guest Access Diagnostics</h4><ul>")
        foreach ($x in $r.Diag) { [void]$sb.Append("<li>$(HE $x)</li>") }
        [void]$sb.Append('</ul>')
        if ($r.Access -ne 'OK' -and $r.Fix.Count) {
            [void]$sb.Append('<b>How to fix:</b><ul>'); foreach ($x in ($r.Fix | Select-Object -Unique)) { [void]$sb.Append("<li>$(HE $x)</li>") }; [void]$sb.Append('</ul>')
            [void]$sb.Append('<i>Checks marked UNVERIFIED need guest access. Checks from vCenter / VMware Tools are still reported.</i>')
        }
        [void]$sb.Append("</div><table class='chk'><thead><tr><th style='width:55px'>Sr. No.</th><th style='width:250px'>Check Item</th><th style='width:105px'>Status</th><th>Details / Status</th></tr></thead><tbody>")
        $grp = ''
        foreach ($ck in $r.Checks) {
            if ($ck.Group -ne $grp) { $grp = $ck.Group; [void]$sb.Append("<tr class='grp'><td colspan='4'>$(HE $grp)</td></tr>") }
            $ev = ''
            if ($ck.Evidence -and $ck.Evidence.Trim()) { $ev = "<details class='ev'><summary>Evidence</summary><pre>$(HE $ck.Evidence.Trim())</pre></details>" }
            [void]$sb.Append("<tr class='r-$($ck.Status)' data-s='$($ck.Status)'><td class='c'>$($ck.No)</td><td>$(HE $ck.Item)</td><td>$(Get-Badge $ck.Status)</td><td class='det'>$(Format-Det $ck.Details)$ev</td></tr>")
        }
        [void]$sb.Append("</tbody></table><div class='act'><h4>Action Items</h4><ul>")
        $acts = @($r.Checks | Where-Object { $_.Status -in 'FAIL', 'WARNING' })
        foreach ($ck in $acts) {
            $a = $ck.Action; if (-not $a) { $a = 'Review' }
            [void]$sb.Append("<li data-s='$($ck.Status)'>$(Get-Badge $ck.Status) #$($ck.No) $(HE $ck.Item) : $(HE $a)</li>")
        }
        $un = @($r.Checks | Where-Object { $_.Status -eq 'UNVERIFIED' } | ForEach-Object { "#$($_.No)" })
        if ($un.Count) { [void]$sb.Append("<li data-s='UNVERIFIED'>$(Get-Badge 'UNVERIFIED') Checks $($un -join ', ') not collected : resolve guest access and re-run</li>") }
        if (-not $acts.Count -and -not $un.Count) { [void]$sb.Append("<li data-s='PASS'>$(Get-Badge 'PASS') No action required - VM ready for migration</li>") }
        [void]$sb.Append('</ul></div></details>')
    }
    [void]$sb.Append("`n</div></div><div class=`"foot`">Generated by VMware-PreCheck-25Point $ToolVersion (Windows / Linux) &nbsp;|&nbsp; Jump host: $(HE $env:COMPUTERNAME) &nbsp;|&nbsp; Evidence folder: $(HE (Split-Path $EvidenceRoot -Leaf))</div></body></html>")
    [System.IO.File]::WriteAllText($Path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
}

# ==============================================================================================
# MAIN
# ==============================================================================================
function Import-StoredCredential([string]$ProfileName) {
    # DPAPI credential saved by cvtoolkit\Save-CVCredential.ps1 (same Windows user + machine only)
    if (-not $CredentialStore) { return $null }
    $f = Join-Path $CredentialStore "$ProfileName.xml"
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try { $c = Import-Clixml -LiteralPath $f -ErrorAction Stop; $null = $c.GetNetworkCredential().Password; Write-Log "Using saved credential '$ProfileName' ($($c.UserName))"; return $c }
    catch { Write-Log "Saved credential '$ProfileName' cannot be decrypted by $env:USERNAME on $env:COMPUTERNAME - you will be prompted" 'WARN'; return $null }
}

$script:ExitCode = 0
Write-Log "VMware Migration Pre-Check $ToolVersion started (read-only; run by $env:USERDOMAIN\$env:USERNAME on $env:COMPUTERNAME)"
if (-not (Get-Module -ListAvailable -Name VMware.VimAutomation.Core)) {
    Write-Log 'VMware PowerCLI not found. Install with: Install-Module VMware.PowerCLI -Scope CurrentUser -AllowClobber' 'ERR'; exit 1
}
try {
    Import-Module VMware.VimAutomation.Core -ErrorAction Stop
    Import-Module VMware.VimAutomation.Vds -ErrorAction SilentlyContinue
    Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -DefaultVIServerMode Multiple -Scope Session -Confirm:$false | Out-Null
} catch { Write-Log "PowerCLI could not be loaded: $($_.Exception.Message)" 'ERR'; exit 1 }
try { Set-PowerCLIConfiguration -ParticipateInCEIP $false -Scope User -Confirm:$false -ErrorAction Stop | Out-Null } catch { }

# --- VM list first (fail fast before any login)
$vmInput = New-Object System.Collections.ArrayList
if ($VMListFile) {
    if (-not (Test-Path -LiteralPath $VMListFile)) { Write-Log "VM list file not found: $VMListFile" 'ERR'; exit 1 }
    if ($VMListFile -match '\.csv$') {
        foreach ($row in (Import-Csv -LiteralPath $VMListFile)) {
            $nm = $row.VMName; if (-not $nm) { $nm = $row.Name }
            $ost = "$($row.OSType)".Trim(); if (-not $ost) { $ost = "$($row.OS)".Trim() }
            $rt = $null
            if ("$($row.RouteNetwork)".Trim() -and "$($row.RouteGateway)".Trim() -and "$($row.RouteGateway)" -notlike 'CHANGE_ME*') {
                $rt = [pscustomobject]@{ Network = "$($row.RouteNetwork)".Trim(); Mask = "$($row.RouteMask)".Trim(); Gateway = "$($row.RouteGateway)".Trim() }
            }
            if ($nm -and $nm.Trim()) { [void]$vmInput.Add([pscustomobject]@{ Name = $nm.Trim(); OSType = $ost; Route = $rt; CredProfile = "$($row.GuestCredProfile)".Trim() }) }
        }
    } else {
        foreach ($l in (Get-Content -LiteralPath $VMListFile)) { if ($l.Trim() -and $l -notmatch '^\s*#') { [void]$vmInput.Add([pscustomobject]@{ Name = $l.Trim(); OSType = ''; Route = $null }) } }
    }
}
foreach ($n in $VMName) { foreach ($x in ("$n" -split ',')) { if ($x.Trim()) { [void]$vmInput.Add([pscustomobject]@{ Name = $x.Trim(); OSType = ''; Route = $null }) } } }
if (-not $vmInput.Count) {
    $ans = Read-Host 'Enter VM name(s) as in vCenter (comma separated)'
    foreach ($n in ($ans -split ',')) { if ($n.Trim()) { [void]$vmInput.Add([pscustomobject]@{ Name = $n.Trim(); OSType = ''; Route = $null }) } }
}
if (-not $vmInput.Count) { Write-Log 'No VMs supplied.' 'ERR'; exit 1 }

# --- vCenter(s)
$vcList = @($VCenter | ForEach-Object { "$_" -split '[,;\s]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
if (-not $vcList.Count) { $vcList = @((Read-Host 'vCenter FQDN / IP (comma separated for several)') -split '[,;\s]+' | Where-Object { $_ }) }
if (-not $vcList.Count) { Write-Log 'No vCenter supplied.' 'ERR'; exit 1 }
if (-not $VCenterCredential) { $VCenterCredential = Import-StoredCredential 'vcenter' }
if (-not $VCenterCredential) { $VCenterCredential = Get-Credential -Message "vCenter login for $($vcList -join ', ') (e.g. administrator@vsphere.local)" }
if (-not $VCenterCredential) { Write-Log 'No vCenter credential supplied.' 'ERR'; exit 1 }
if (-not $WindowsCredential) { $WindowsCredential = Import-StoredCredential 'win_local' }
if (-not $LinuxCredential)   { $LinuxCredential   = Import-StoredCredential 'linux_root' }

$script:VCs = @()
foreach ($vcName in $vcList) {
    try {
        $conn = Connect-VIServer -Server $vcName -Credential $VCenterCredential -ErrorAction Stop
        $script:VCs += $conn
        Write-Log "Connected to vCenter $($conn.Name) (version $($conn.Version) build $($conn.Build))" 'OK'
    } catch { Write-Log "vCenter connection to '$vcName' failed: $($_.Exception.Message)" 'ERR' }
}
if (-not $script:VCs.Count) { Write-Log 'No vCenter connection - nothing checked.' 'ERR'; exit 1 }
if ($script:VCs.Count -lt $vcList.Count) { $script:ExitCode = 1 }
$script:VC = $script:VCs[0]
Write-Log "VMs to check: $($vmInput.Count)"

$script:PgCache = @{}
$results = New-Object System.Collections.ArrayList
$i = 0
foreach ($item in $vmInput) {
    $i++
    Write-Log "[$i/$($vmInput.Count)] Pre-check: $($item.Name)"
    $os = $null
    if ($item.OSType -match '^(?i)win') { $os = 'Windows' } elseif ($item.OSType -match '^(?i)(lin|rhel|cent|ubu|sles|suse|ora)') { $os = 'Linux' }
    try {
        $res = Get-VMPreCheck -Name $item.Name -OsOverride $os -Route $item.Route -CredProfile $item.CredProfile
        [void]$results.Add($res)
        Write-Log "  [$($item.Name)] Overall : $($res.Overall)" $(if ($res.Overall -eq 'PASS') { 'OK' } elseif ($res.Overall -eq 'FAIL') { 'ERR' } else { 'WARN' })
        foreach ($ck in @($res.Checks | Where-Object { $_.Status -in 'FAIL', 'WARNING', 'UNVERIFIED' })) {
            Write-Log ("     #{0} {1} : {2}" -f $ck.No, $ck.Item, $ck.Status) $(if ($ck.Status -eq 'FAIL') { 'ERR' } else { 'WARN' })
        }
    } catch {
        Write-Log "  [$($item.Name)] Unexpected error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" 'ERR'
        [void]$results.Add([pscustomobject]@{ VMName = $item.Name; Hostname = '-'; IP = '-'; OS = '-'; Cluster = '-'; Access = 'FAILED'; AccessText = 'ERROR'; Method = ''; User = ''
            Diag = @("Script error: $($_.Exception.Message)"); Fix = @(); Checks = @(New-Check 1 'Pre-check execution' 'FAIL' @($_.Exception.Message) '' 'Review log and re-run'); Overall = 'FAIL'; EvidenceDir = '' })
    }
}

# report header shows every connected vCenter
$script:VC = [pscustomobject]@{ Name = (($script:VCs | ForEach-Object { $_.Name }) -join ', '); Version = (($script:VCs | ForEach-Object { $_.Version } | Select-Object -Unique) -join '/'); Build = '' }
$html = Join-Path $OutputFolder "PreCheck-Report-$Stamp.html"
$csv = Join-Path $OutputFolder "PreCheck-Checks-$Stamp.csv"
try {
    New-HtmlReport -Results $results -Path $html
    $results | ForEach-Object { $r = $_; $r.Checks | ForEach-Object { [pscustomobject]@{ VMName = $r.VMName; Hostname = $r.Hostname; IP = $r.IP; GuestAccess = $r.AccessText; Overall = $r.Overall; No = $_.No; Group = $_.Group; Check = $_.Item; Status = $_.Status; Details = ($_.Details -replace "`n", ' | ') } } } |
        Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    Write-Log "HTML report : $html" 'OK'
    Write-Log "CSV         : $csv" 'OK'
    Write-Log "Evidence    : $EvidenceRoot" 'OK'
} catch {
    Write-Log "Report generation failed: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" 'ERR'
    $script:ExitCode = 1
}

Disconnect-VIServer -Server * -Confirm:$false -ErrorAction SilentlyContinue
if (-not $NoOpenReport -and (Test-Path -LiteralPath $html)) { try { Invoke-Item $html } catch { } }
exit $script:ExitCode
