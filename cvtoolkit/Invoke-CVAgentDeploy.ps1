<#
.SYNOPSIS
    Commvault (CV) agent deployment toolkit v2.1 - vCenter-ONLY transport (no ESXi connection).

.DESCRIPTION
    Uses only vCenter API calls (vSphere GuestOperationsManager via PowerCLI Get-View):
      StartProgramInGuest / ListProcessesInGuest      - run commands, get exit codes
      MakeDirectoryInGuest / DeleteFileInGuest /
      DeleteDirectoryInGuest / ListFilesInGuest       - folders, cleanup, read results
    Does NOT use Invoke-VMScript, Copy-VMGuestFile or InitiateFileTransfer* (those connect to ESXi:443).

      Upload   : file -> base64 -> appended to a guest file in chunks -> decoded in guest
      Download : guest helper encodes the file into empty file NAMES (hex) -> read with ListFilesInGuest

    v2.1 changes
      - Fixed "Argument types do not match" after VM processing (results are now plain PSCustomObjects,
        no dictionary casts, no ++ on hashtable entries, function output leakage suppressed)
      - Each output stage (CSV / HTML / disconnect) runs isolated; on failure the exact line is logged
      - Credentials that cannot be decrypted are re-prompted and re-saved

.EXAMPLE
    .\Invoke-CVAgentDeploy.ps1 -Mode PreCheck -OpenReport
    .\Invoke-CVAgentDeploy.ps1 -Mode Install -VMName EXAMPLE-VM01 -OpenReport
    .\Invoke-CVAgentDeploy.ps1 -Mode PostCheck -OpenReport
#>
[CmdletBinding()]
param(
    [ValidateSet('PreCheck', 'Install', 'PostCheck', 'RouteFix')]
    [string]$Mode = 'PreCheck',
    [string]$SettingsFile = (Join-Path $PSScriptRoot 'config\settings.json'),
    [string]$VMListFile   = (Join-Path $PSScriptRoot 'config\vm_list.csv'),
    [string[]]$VMName,
    [switch]$OpenReport
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Module -ListAvailable -Name VMware.VimAutomation.Core)) {
    throw 'VMware PowerCLI is not installed. Run: Install-Module VMware.PowerCLI -Scope CurrentUser'
}
Import-Module VMware.VimAutomation.Core -ErrorAction Stop | Out-Null

$Settings  = Get-Content -Raw -Path $SettingsFile | ConvertFrom-Json
$CredDir   = Join-Path $PSScriptRoot 'creds'
$RunStamp  = Get-Date -Format 'yyyyMMdd_HHmmss'
$RunDir    = Join-Path $PSScriptRoot "output\$($RunStamp)_$Mode"
New-Item -ItemType Directory -Path $RunDir -Force | Out-Null
$RunLog    = Join-Path $RunDir 'run.log'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$GuestTimeout = 3600
if ($Settings.GuestCommandTimeoutSeconds) { $GuestTimeout = [int]$Settings.GuestCommandTimeoutSeconds }
$ChunkSize = 7000

# ===================================================================== common
function Write-RunLog {
    param([string]$Message, [string]$Color = 'Gray')
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path $RunLog -Value $line
    Write-Host $line -ForegroundColor $Color
}

function Write-ErrorDetail {
    param([string]$Stage, $ErrorRecord)
    Write-RunLog "STAGE '$Stage' FAILED: $($ErrorRecord.Exception.Message)" 'Red'
    if ($ErrorRecord.InvocationInfo) {
        Write-RunLog ('  at: ' + ($ErrorRecord.InvocationInfo.PositionMessage -replace "`r?`n", ' ')) 'Red'
    }
    if ($ErrorRecord.ScriptStackTrace) {
        Write-RunLog ('  stack: ' + ($ErrorRecord.ScriptStackTrace -replace "`r?`n", ' <- ')) 'Red'
    }
}

function Invoke-Stage {
    param([string]$Name, [scriptblock]$Block)
    try { & $Block } catch { Write-ErrorDetail $Name $_ }
}

function Resolve-ToolkitPath {
    param([string]$Path)
    if (-not $Path) { return '' }
    if ([IO.Path]::IsPathRooted($Path)) { return $Path }
    return (Join-Path $PSScriptRoot $Path)
}

$script:CredCache = @{}
function Get-ToolkitCredential {
    param([string]$ProfileName, [string]$Message)
    if ($script:CredCache.ContainsKey($ProfileName)) { return $script:CredCache[$ProfileName] }
    $file = Join-Path $CredDir "$ProfileName.xml"
    $c = $null
    if (Test-Path $file) {
        try {
            $c = Import-Clixml -Path $file -ErrorAction Stop
            $null = $c.GetNetworkCredential().Password
        } catch {
            Write-RunLog ("Saved credential '{0}' cannot be decrypted by {1} on {2} - please re-enter it." -f $ProfileName, [Environment]::UserName, $env:COMPUTERNAME) 'Yellow'
            $c = $null
        }
    }
    if (-not $c) {
        $c = Get-Credential -Message "$Message  [profile: $ProfileName]"
        if ($c) {
            New-Item -ItemType Directory -Path $CredDir -Force | Out-Null
            $c | Export-Clixml -Path $file -Force
            Write-RunLog "Credential '$ProfileName' saved to $file for future runs" 'Green'
        }
    }
    if (-not $c) { throw "No credential supplied for profile '$ProfileName'" }
    $script:CredCache[$ProfileName] = $c
    return $c
}

function Get-ToolkitSecret {
    param([string]$Name)
    $file = Join-Path $CredDir "$Name.secret.xml"
    if (-not (Test-Path $file)) { return '' }
    try { $sec = Import-Clixml -Path $file -ErrorAction Stop }
    catch { Write-RunLog "Secret '$Name' cannot be decrypted - re-save with .\Save-CVCredential.ps1 -Name $Name -Secret" 'Yellow'; return '' }
    return (New-Object System.Management.Automation.PSCredential('x', $sec)).GetNetworkCredential().Password
}

function ConvertTo-B64 {
    param([string]$Value)
    if (-not $Value) { return '' }
    return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Value))
}

function ConvertTo-GuestBytes {
    param([string]$Text, [string]$OS)
    if ($OS -eq 'Linux') { $Text = $Text -replace "`r`n", "`n" }
    else { $Text = ($Text -replace "`r`n", "`n") -replace "`n", "`r`n" }
    return ,$Utf8NoBom.GetBytes($Text)
}

# ======================================================== vCenter-only transport
$script:GomCache = @{}

function New-CVGuestContext {
    param($VM, [System.Management.Automation.PSCredential]$Credential, [string]$OS, [string]$ToolkitDir, [bool]$UseSudo)
    $srvName = ([regex]::Match([string]$VM.Uid, '@([^:/]+)')).Groups[1].Value
    $srv = @($global:DefaultVIServers | Where-Object { $_.Name -eq $srvName -and $_.IsConnected }) | Select-Object -First 1
    if (-not $srv) { $srv = @($global:DefaultVIServers | Where-Object { $_.IsConnected }) | Select-Object -First 1 }
    $key = [string]$srv.Name
    if (-not $script:GomCache.ContainsKey($key)) {
        $si  = Get-View ServiceInstance -Server $srv
        $gom = Get-View $si.Content.GuestOperationsManager -Server $srv
        $script:GomCache[$key] = [pscustomobject]@{
            File = (Get-View $gom.FileManager -Server $srv)
            Proc = (Get-View $gom.ProcessManager -Server $srv)
        }
    }
    $auth = New-Object VMware.Vim.NamePasswordAuthentication
    $auth.Username = $Credential.UserName
    $auth.Password = $Credential.GetNetworkCredential().Password
    $auth.InteractiveSession = $false
    $sep = '/'
    if ($OS -eq 'Windows') { $sep = '\' }
    return [pscustomobject]@{
        VM      = $VM
        MoRef   = $VM.ExtensionData.MoRef
        Auth    = $auth
        OS      = $OS
        File    = $script:GomCache[$key].File
        Proc    = $script:GomCache[$key].Proc
        Dir     = $ToolkitDir.TrimEnd('\', '/')
        Sep     = $sep
        UseSudo = $UseSudo
        PsPath  = [string]$Settings.Windows.PowerShellPath
    }
}

function Join-GuestPath { param($Ctx, [string]$Leaf) return ([string]$Ctx.Dir + [string]$Ctx.Sep + $Leaf) }

function Start-CVGuestProgram {
    param($Ctx, [string]$Program, [string]$Arguments, [int]$TimeoutSec = 300)
    $spec = New-Object VMware.Vim.GuestProgramSpec
    $spec.ProgramPath = $Program
    $spec.Arguments = $Arguments
    if ($Ctx.OS -eq 'Windows') { $spec.WorkingDirectory = 'C:\Windows\Temp' } else { $spec.WorkingDirectory = '/tmp' }
    [long]$gpid = $Ctx.Proc.StartProgramInGuest($Ctx.MoRef, $Ctx.Auth, $spec)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $delay = 1
    while ($true) {
        Start-Sleep -Seconds $delay
        $plist = $Ctx.Proc.ListProcessesInGuest($Ctx.MoRef, $Ctx.Auth, [long[]]@($gpid))
        $p = @($plist) | Select-Object -First 1
        if ($p -and $p.EndTime) { return [int]$p.ExitCode }
        if ((Get-Date) -gt $deadline) { throw "Guest command did not finish within $TimeoutSec s (pid $gpid): $Program" }
        if ($delay -lt 5) { $delay++ }
    }
}

function New-CVGuestDirectory {
    param($Ctx, [string]$Path)
    try { $null = $Ctx.File.MakeDirectoryInGuest($Ctx.MoRef, $Ctx.Auth, $Path, $true) }
    catch { if ($_.Exception.Message -notmatch 'exist') { throw } }
}

function Remove-CVGuestFile {
    param($Ctx, [string]$Path)
    try { $null = $Ctx.File.DeleteFileInGuest($Ctx.MoRef, $Ctx.Auth, $Path) } catch {}
}

function Write-CVGuestFile {
    param($Ctx, [byte[]]$Bytes, [string]$GuestPath)
    $b64 = [Convert]::ToBase64String($Bytes)
    $tmp = "$GuestPath.b64"
    Remove-CVGuestFile $Ctx $tmp
    if ($b64.Length -eq 0) {
        if ($Ctx.OS -eq 'Windows') { $null = Start-CVGuestProgram $Ctx 'C:\Windows\System32\cmd.exe' "/c type nul >`"$tmp`"" }
        else { $null = Start-CVGuestProgram $Ctx '/bin/sh' "-c `": > '$tmp'`"" }
    }
    for ($i = 0; $i -lt $b64.Length; $i += $ChunkSize) {
        $chunk = $b64.Substring($i, [Math]::Min($ChunkSize, $b64.Length - $i))
        if ($Ctx.OS -eq 'Windows') {
            $ec = Start-CVGuestProgram $Ctx 'C:\Windows\System32\cmd.exe' "/c >>`"$tmp`" echo $chunk"
        } else {
            $ec = Start-CVGuestProgram $Ctx '/bin/sh' "-c `"printf %s $chunk >> '$tmp'`""
        }
        if ($ec -ne 0) { throw "Chunk write to $tmp failed (exit $ec)" }
    }
    if ($Ctx.OS -eq 'Windows') {
        $ps = "`$t = [IO.File]::ReadAllText('$tmp') -replace '\s',''; [IO.File]::WriteAllBytes('$GuestPath', [Convert]::FromBase64String(`$t)); Remove-Item '$tmp' -Force"
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ps))
        $ec = Start-CVGuestProgram $Ctx $Ctx.PsPath "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc"
    } else {
        $ec = Start-CVGuestProgram $Ctx '/bin/sh' "-c `"base64 -d '$tmp' > '$GuestPath' && rm -f '$tmp'`""
    }
    if ($ec -ne 0) { throw "Decode of $GuestPath failed (exit $ec)" }
}

function Read-CVGuestFile {
    param($Ctx, [string]$GuestPath, [int]$Cap = 65536)
    $outDir = Join-GuestPath $Ctx 'cvout'
    if ($Ctx.OS -eq 'Windows') {
        $helper = Join-GuestPath $Ctx 'cv_readout.ps1'
        $ec = Start-CVGuestProgram $Ctx $Ctx.PsPath "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$helper`" -Src `"$GuestPath`" -Dir `"$outDir`" -Cap $Cap"
    } else {
        $helper = Join-GuestPath $Ctx 'cv_readout.sh'
        $ec = Start-CVGuestProgram $Ctx '/bin/sh' "`"$helper`" `"$GuestPath`" `"$outDir`" $Cap"
    }
    if ($ec -ne 0) { throw "Readout helper failed for $GuestPath (exit $ec)" }

    $names = New-Object System.Collections.ArrayList
    $ok = $false
    [int]$index = 0
    while ($true) {
        $r = $Ctx.File.ListFilesInGuest($Ctx.MoRef, $Ctx.Auth, $outDir, $index, 500, '.*')
        $files = @($r.Files)
        foreach ($f in $files) {
            $n = Split-Path -Leaf ([string]$f.Path)
            if ($n -eq 'ok') { $ok = $true }
            elseif ($n -match '^\d{5}_[0-9A-Fa-f]+$') { $null = $names.Add($n) }
        }
        $index += $files.Count
        if (-not $r.Remaining -or $r.Remaining -le 0 -or $files.Count -eq 0) { break }
    }
    try { $null = $Ctx.File.DeleteDirectoryInGuest($Ctx.MoRef, $Ctx.Auth, $outDir, $true) } catch {}
    if (-not $ok) { return $null }

    $sorted = [string[]]($names.ToArray([string]))
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    $sb = New-Object System.Text.StringBuilder
    foreach ($s in $sorted) { $null = $sb.Append($s.Substring(6)) }
    $hex = $sb.ToString()
    $bytes = New-Object byte[] ([int]($hex.Length / 2))
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16) }
    return [Text.Encoding]::UTF8.GetString($bytes)
}

# ================================================================== per VM
function Invoke-CVOnVM {
    param($Row)

    $checks  = New-Object System.Collections.ArrayList
    $info    = @{ OS = [string]$Row.OS; GuestOS = ''; IP = '' }
    $add     = { param($n, $s, $d) $null = $checks.Add([pscustomobject]@{ Check = [string]$n; Status = [string]$s; Detail = [string]$d }) }

    # inner work; any 'return' just ends the work, result is built below
    $work = {
        $os = (Get-Culture).TextInfo.ToTitleCase(([string]$Row.OS).Trim().ToLower())
        if (@('Windows', 'Linux') -notcontains $os) { & $add 'Inventory' 'FAIL' "OS column must be Windows or Linux (got '$($Row.OS)')"; return }
        $info.OS = $os

        $vms = @(Get-VM -Name $Row.VMName -ErrorAction SilentlyContinue)
        if ($vms.Count -eq 0) { & $add 'vCenterLookup' 'FAIL' 'VM not found in connected vCenter(s)'; return }
        if ($vms.Count -gt 1) { & $add 'vCenterLookup' 'WARN' "$($vms.Count) VMs share this name - using the first one" }
        $vm = $vms[0]
        $info.GuestOS = [string]$vm.Guest.OSFullName
        $ips = @($vm.Guest.IPAddress | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' })
        if ($ips.Count -gt 0) { $info.IP = [string]$ips[0] }

        if ([string]$vm.PowerState -ne 'PoweredOn') { & $add 'PowerState' 'FAIL' "VM is $($vm.PowerState)"; return }
        $g = $vm.ExtensionData.Guest
        if ([string]$g.ToolsRunningStatus -ne 'guestToolsRunning') { & $add 'VMwareTools' 'FAIL' "VMware Tools status: $($g.ToolsRunningStatus)"; return }
        & $add 'VMwareTools' 'PASS' "Running ($($g.ToolsVersionStatus2))"
        if ($g.GuestOperationsReady -eq $false) { & $add 'GuestOpsReady' 'FAIL' 'vCenter reports guest operations not ready (restart VMware Tools service in guest)'; return }
        $family = [string]$g.GuestFamily
        if (($os -eq 'Windows' -and $family -eq 'linuxGuest') -or ($os -eq 'Linux' -and $family -eq 'windowsGuest')) {
            & $add 'OSMatch' 'FAIL' "Inventory says $os but vCenter reports $family"; return
        }

        $profileName = [string]$Row.GuestCredProfile
        if (-not $profileName) { if ($os -eq 'Windows') { $profileName = 'win_local' } else { $profileName = 'linux_root' } }
        $guestCred = Get-ToolkitCredential $profileName "Guest OS admin/root credential for $os VMs"

        if ($os -eq 'Windows') { $gDir = [string]$Settings.Windows.GuestToolkitDir } else { $gDir = [string]$Settings.Linux.GuestToolkitDir }
        $useSudo = ($os -eq 'Linux' -and [bool]$Settings.Linux.UseSudo)
        $ctx = New-CVGuestContext -VM $vm -Credential $guestCred -OS $os -ToolkitDir $gDir -UseSudo $useSudo

        $vmDir = Join-Path $RunDir (([string]$Row.VMName) -replace '[\\/:*?"<>|]', '_')
        New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
        $secretPath = Join-GuestPath $ctx 'cv_secrets.txt'

        try {
            # --- guest login test
            try {
                if ($os -eq 'Windows') { $null = Start-CVGuestProgram $ctx 'C:\Windows\System32\cmd.exe' '/c exit 0' 60 }
                else { $null = Start-CVGuestProgram $ctx '/bin/sh' '-c true' 60 }
                & $add 'GuestLogin' 'PASS' "Authenticated as $($guestCred.UserName) via vCenter guest operations"
            } catch {
                & $add 'GuestLogin' 'FAIL' "Guest login/run failed for $($guestCred.UserName): $($_.Exception.Message)"
                return
            }

            # --- stage toolkit files
            New-CVGuestDirectory $ctx $ctx.Dir
            Remove-CVGuestFile $ctx (Join-GuestPath $ctx 'cv_result.txt')

            if ($os -eq 'Windows') {
                $files = @(@('guest\windows\Install-CVAgent.ps1', 'Install-CVAgent.ps1'), @('guest\windows\cv_readout.ps1', 'cv_readout.ps1'))
            } else {
                $files = @(@('guest\linux\install_cv_agent.sh', 'install_cv_agent.sh'), @('guest\linux\cv_readout.sh', 'cv_readout.sh'))
            }
            foreach ($f in $files) {
                $src = Join-Path $PSScriptRoot $f[0]
                if (-not (Test-Path $src)) { throw "Toolkit file missing: $src" }
                $text = [IO.File]::ReadAllText($src)
                Write-CVGuestFile $ctx (ConvertTo-GuestBytes $text $os) (Join-GuestPath $ctx $f[1])
            }

            $clientHost = [string]$Row.ClientHostName
            if (-not $clientHost) { $clientHost = $info.IP }
            $p = [ordered]@{
                ProxyName        = $Settings.Proxy.Name
                ProxyIP          = $Settings.Proxy.IP
                ProxyPort        = $Settings.Proxy.Port
                CSClientName     = $Settings.CommServe.ClientName
                CSHostName       = $Settings.CommServe.HostName
                ClientGroup      = $Settings.ClientGroup
                StoragePolicy    = $Settings.StoragePolicy
                RegistrationMode = $Settings.RegistrationMode
                AddHostsEntry    = $Settings.AddHostsEntry
                AddStaticRoute   = $Settings.AddStaticRoute
                ForceReinstall   = $Settings.ForceReinstall
                CleanupStaging   = $Settings.CleanupStaging
                MinFreeSpaceMB   = $Settings.MinFreeSpaceMB
                ClientName       = $Row.ClientName
                ClientHostName   = $clientHost
                RouteNetwork     = $Row.RouteNetwork
                RouteMask        = $Row.RouteMask
                RouteGateway     = $Row.RouteGateway
            }
            if ($os -eq 'Windows') {
                $p['PackageUNC']      = $Settings.Windows.PackageUNC
                $p['GuestStagingDir'] = $Settings.Windows.GuestStagingDir
            } else {
                $p['PackageSource']    = $Settings.Linux.PackageSource
                $p['CifsShare']        = $Settings.Linux.CifsShare
                $p['PackageURL']       = $Settings.Linux.PackageURL
                $p['ExtraInstallArgs'] = $Settings.Linux.ExtraInstallArgs
                $p['GuestStagingDir']  = $Settings.Linux.GuestStagingDir
            }
            $lines = foreach ($k in @($p.Keys)) { '{0}={1}' -f $k, $p[$k] }
            $paramText = ($lines -join "`n") + "`n"
            Write-CVGuestFile $ctx (ConvertTo-GuestBytes $paramText $os) (Join-GuestPath $ctx 'cv_params.txt')

            if ($Mode -eq 'Install') {
                if ($os -eq 'Windows') { $answerSrc = Resolve-ToolkitPath $Settings.Windows.AnswerFile } else { $answerSrc = Resolve-ToolkitPath $Settings.Linux.AnswerFile }
                if ($answerSrc -and (Test-Path $answerSrc)) {
                    Write-CVGuestFile $ctx ([IO.File]::ReadAllBytes($answerSrc)) (Join-GuestPath $ctx 'install.xml')
                }
                $sec = @()
                if ($os -eq 'Windows' -or [string]$Settings.Linux.PackageSource -eq 'CIFS') {
                    $sc = Get-ToolkitCredential 'cvshare' 'Commvault package share account (e.g. cvproxy01\cv_share_user)'
                    $sec += 'ShareUserB64=' + (ConvertTo-B64 $sc.UserName)
                    $sec += 'SharePassB64=' + (ConvertTo-B64 $sc.GetNetworkCredential().Password)
                }
                if ([string]$Settings.RegistrationMode -eq 'SIMCallWrapper') {
                    $rc = Get-ToolkitCredential 'cvregister' 'Commvault registration account'
                    $sec += 'RegUserB64=' + (ConvertTo-B64 $rc.UserName)
                    $sec += 'RegPassB64=' + (ConvertTo-B64 $rc.GetNetworkCredential().Password)
                }
                $ac = Get-ToolkitSecret 'authcode'
                if ($ac) { $sec += 'AuthCodeB64=' + (ConvertTo-B64 $ac) }
                if ($sec.Count -gt 0) {
                    Write-CVGuestFile $ctx (ConvertTo-GuestBytes ((($sec -join "`n") + "`n")) $os) $secretPath
                }
            }

            # --- execute
            Write-RunLog "  Running $Mode in guest (via vCenter)..."
            $script = Join-GuestPath $ctx $files[0][1]
            if ($os -eq 'Windows') {
                $ec = Start-CVGuestProgram $ctx $ctx.PsPath "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`" -Mode $Mode -NoPrompt" $GuestTimeout
            } elseif ($useSudo) {
                $ec = Start-CVGuestProgram $ctx '/usr/bin/sudo' "-n /bin/bash `"$script`" --mode $($Mode.ToLower())" $GuestTimeout
            } else {
                $ec = Start-CVGuestProgram $ctx '/bin/bash' "`"$script`" --mode $($Mode.ToLower())" $GuestTimeout
            }

            # --- collect
            $resText = Read-CVGuestFile $ctx (Join-GuestPath $ctx 'cv_result.txt') 262144
            $logText = $null
            try { $logText = Read-CVGuestFile $ctx (Join-GuestPath $ctx 'cv_install.log') 65536 } catch {}
            if ($logText) { [IO.File]::WriteAllText((Join-Path $vmDir 'cv_install.log'), [string]$logText, $Utf8NoBom) }

            if ($null -eq $resText) {
                & $add 'GuestScript' 'FAIL' "No result file produced (exit $ec). See cv_install.log"
            } else {
                [IO.File]::WriteAllText((Join-Path $vmDir 'cv_result.txt'), [string]$resText, $Utf8NoBom)
                $gotSummary = $false
                foreach ($l in ([string]$resText -split "`r?`n")) {
                    if ($l -match '^CHECK\|([^|]*)\|([^|]*)\|(.*)$') { & $add $Matches[1] $Matches[2] $Matches[3].Trim() }
                    elseif ($l -match '^SUMMARY\|') { $gotSummary = $true }
                }
                if (-not $gotSummary) { & $add 'GuestScript' 'FAIL' "Guest script did not complete (exit $ec)" }
            }
        } catch {
            & $add 'GuestOperation' 'FAIL' $_.Exception.Message
            Write-ErrorDetail "GuestOperation $($Row.VMName)" $_
        } finally {
            Remove-CVGuestFile $ctx $secretPath
        }
    }

    try { $null = & $work }
    catch {
        & $add 'Orchestrator' 'FAIL' $_.Exception.Message
        Write-ErrorDetail "Orchestrator $($Row.VMName)" $_
    }

    $statuses = @($checks | ForEach-Object { [string]$_.Status })
    $overall = 'PASS'
    if ($statuses -contains 'WARN') { $overall = 'WARN' }
    if ($statuses -contains 'FAIL') { $overall = 'FAIL' }
    if ($checks.Count -eq 0) { $overall = 'FAIL' }

    return [pscustomobject]@{
        VMName  = [string]$Row.VMName
        OS      = [string]$info.OS
        GuestOS = [string]$info.GuestOS
        IP      = [string]$info.IP
        Mode    = [string]$Mode
        Overall = [string]$overall
        Checks  = [object[]]$checks.ToArray()
    }
}

# =============================================================== HTML report
function ConvertTo-Html5 { param($t) return [System.Net.WebUtility]::HtmlEncode([string]$t) }

function New-CVReport {
    param([object[]]$Results, [string]$Path)
    [int]$cPass = 0; [int]$cWarn = 0; [int]$cFail = 0
    foreach ($r in $Results) {
        switch ([string]$r.Overall) { 'PASS' { $cPass++ } 'WARN' { $cWarn++ } default { $cFail++ } }
    }

    $rows = New-Object System.Text.StringBuilder
    [int]$i = 0
    foreach ($r in $Results) {
        $i++
        $det = New-Object System.Text.StringBuilder
        foreach ($c in @($r.Checks)) {
            $st = ConvertTo-Html5 $c.Status
            $null = $det.Append('<tr><td>' + (ConvertTo-Html5 $c.Check) + '</td><td><span class="b ' + $st + '">' + $st + '</span></td><td>' + (ConvertTo-Html5 $c.Detail) + '</td></tr>')
        }
        $fails = (@($r.Checks) | Where-Object { [string]$_.Status -eq 'FAIL' } | ForEach-Object { [string]$_.Check }) -join ', '
        $ov = ConvertTo-Html5 $r.Overall
        $nm = ConvertTo-Html5 $r.VMName
        $null = $rows.Append('<tbody class="vm" data-status="' + $ov + '" data-name="' + $nm + '">')
        $null = $rows.Append('<tr class="main" onclick="tog(''d' + $i + ''')"><td>&#9656; <b>' + $nm + '</b></td><td>' + (ConvertTo-Html5 $r.OS) + '</td><td>' + (ConvertTo-Html5 $r.GuestOS) + '</td><td>' + (ConvertTo-Html5 $r.IP) + '</td><td><span class="b ' + $ov + '">' + $ov + '</span></td><td class="small">' + (ConvertTo-Html5 $fails) + '</td></tr>')
        $null = $rows.Append('<tr id="d' + $i + '" class="det"><td colspan="6"><table class="inner"><tr><th>Check</th><th>Status</th><th>Detail</th></tr>' + $det.ToString() + '</table></td></tr></tbody>')
    }

    $tpl = @'
<!DOCTYPE html><html><head><meta charset="utf-8"><title>__TITLE__</title>
<style>
body{font-family:Segoe UI,Arial,sans-serif;margin:0;background:#f4f6f9;color:#1f2937}
header{background:linear-gradient(90deg,#0b3d91,#1565c0);color:#fff;padding:18px 28px}
header h1{margin:0;font-size:22px} header .sub{opacity:.85;font-size:13px;margin-top:4px}
.wrap{padding:20px 28px}.cards{display:flex;gap:14px;flex-wrap:wrap;margin-bottom:16px}
.card{background:#fff;border-radius:8px;padding:14px 22px;min-width:130px;cursor:pointer;box-shadow:0 1px 3px rgba(0,0,0,.12);border-top:4px solid #64748b}
.card.sel{outline:2px solid #0b3d91}.card .n{font-size:28px;font-weight:600}.card .l{font-size:12px;text-transform:uppercase;color:#64748b}
.card.PASS{border-top-color:#16a34a}.card.WARN{border-top-color:#d97706}.card.FAIL{border-top-color:#dc2626}
input#q{padding:8px 12px;width:280px;border:1px solid #cbd5e1;border-radius:6px;margin-bottom:12px}
table.main{width:100%;border-collapse:collapse;background:#fff;box-shadow:0 1px 3px rgba(0,0,0,.12)}
table.main>thead th{background:#e2e8f0;text-align:left;padding:9px;font-size:13px}
tr.main td{padding:9px;border-top:1px solid #e5e7eb;cursor:pointer;font-size:13px} tr.main:hover{background:#f1f5f9}
tr.det{display:none} tr.det.open{display:table-row}
table.inner{width:100%;border-collapse:collapse;margin:6px 0 10px} table.inner th,table.inner td{border:1px solid #e5e7eb;padding:6px;font-size:12px;text-align:left}
table.inner th{background:#f8fafc}.b{padding:2px 8px;border-radius:10px;font-size:11px;font-weight:600;color:#fff}
.b.PASS{background:#16a34a}.b.WARN{background:#d97706}.b.FAIL{background:#dc2626}.b.INFO{background:#2563eb}
.small{font-size:12px;color:#b91c1c} footer{font-size:11px;color:#64748b;padding:14px 28px}
</style></head><body>
<header><h1>__BRAND__ &mdash; __TITLE__</h1><div class="sub">Mode: <b>__MODE__</b> &nbsp;|&nbsp; Generated: __DATE__ &nbsp;|&nbsp; Prepared by: __BY__ &nbsp;|&nbsp; Proxy: __PROXY__ &nbsp;|&nbsp; Transport: vCenter API only</div></header>
<div class="wrap"><div class="cards">
<div class="card sel" onclick="flt('ALL',this)"><div class="n">__TOTAL__</div><div class="l">All VMs</div></div>
<div class="card PASS" onclick="flt('PASS',this)"><div class="n">__PASS__</div><div class="l">Pass</div></div>
<div class="card WARN" onclick="flt('WARN',this)"><div class="n">__WARN__</div><div class="l">Warning</div></div>
<div class="card FAIL" onclick="flt('FAIL',this)"><div class="n">__FAIL__</div><div class="l">Fail</div></div></div>
<input id="q" placeholder="Search VM name..." oninput="apply()">
<table class="main"><thead><tr><th>VM</th><th>OS</th><th>Guest OS (vCenter)</th><th>IP</th><th>Overall</th><th>Failed checks</th></tr></thead>
__ROWS__
</table></div><footer>Click a VM row to expand evidence. Click a status card to filter.</footer>
<script>
var cur='ALL';function tog(id){document.getElementById(id).classList.toggle('open');}
function flt(f,el){cur=f;document.querySelectorAll('.card').forEach(function(c){c.classList.remove('sel')});el.classList.add('sel');apply();}
function apply(){var q=document.getElementById('q').value.toLowerCase();document.querySelectorAll('tbody.vm').forEach(function(b){var ok=(cur==='ALL'||b.getAttribute('data-status')===cur)&&b.getAttribute('data-name').toLowerCase().indexOf(q)>-1;b.style.display=ok?'':'none';});}
</script></body></html>
'@
    $proxyText = '{0} ({1}):{2}' -f [string]$Settings.Proxy.Name, [string]$Settings.Proxy.IP, [string]$Settings.Proxy.Port
    $html = [string]$tpl
    $html = $html.Replace('__TITLE__', [string](ConvertTo-Html5 $Settings.Report.Title))
    $html = $html.Replace('__BRAND__', [string](ConvertTo-Html5 $Settings.Report.Brand))
    $html = $html.Replace('__MODE__',  [string]$Mode)
    $html = $html.Replace('__DATE__',  [string](Get-Date -Format 'yyyy-MM-dd HH:mm'))
    $html = $html.Replace('__BY__',    [string](ConvertTo-Html5 $Settings.Report.PreparedBy))
    $html = $html.Replace('__PROXY__', [string](ConvertTo-Html5 $proxyText))
    $html = $html.Replace('__TOTAL__', [string]@($Results).Count)
    $html = $html.Replace('__PASS__',  [string]$cPass)
    $html = $html.Replace('__WARN__',  [string]$cWarn)
    $html = $html.Replace('__FAIL__',  [string]$cFail)
    $html = $html.Replace('__ROWS__',  [string]$rows.ToString())
    [IO.File]::WriteAllText($Path, $html, $Utf8NoBom)
}

# ===================================================================== main
Write-RunLog "Commvault agent toolkit v2.1 (vCenter-only) - Mode $Mode - output $RunDir" 'Cyan'

$inventory = @(Import-Csv -Path $VMListFile | Where-Object { $_.VMName -and ([string]$_.Enabled -match '^(yes|y|true|1|)$') })
if ($VMName) { $inventory = @($inventory | Where-Object { $VMName -contains $_.VMName }) }
if ($inventory.Count -eq 0) { throw 'No enabled VMs selected from the inventory file.' }
Write-RunLog "VMs selected: $($inventory.Count)"

if ($Mode -eq 'Install') {
    if (@($inventory | Where-Object { $_.OS -eq 'Windows' }).Count -gt 0 -and -not (Test-Path (Resolve-ToolkitPath $Settings.Windows.AnswerFile))) {
        Write-RunLog 'WARNING: Windows answer file not found - Windows installs will FAIL (packages\windows\install.xml)' 'Yellow'
    }
    if (@($inventory | Where-Object { $_.OS -eq 'Linux' }).Count -gt 0 -and -not (Test-Path (Resolve-ToolkitPath $Settings.Linux.AnswerFile))) {
        Write-RunLog 'WARNING: Linux answer file not found - Linux installs will FAIL (packages\linux\install.xml)' 'Yellow'
    }
    if ([string]$Settings.CommServe.ClientName -like 'CHANGE_ME*' -and [string]$Settings.RegistrationMode -eq 'SIMCallWrapper') {
        throw 'CommServe values in settings.json still contain CHANGE_ME - required for SIMCallWrapper registration.'
    }
}

Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -DefaultVIServerMode Multiple -Scope Session -Confirm:$false | Out-Null
$vcCred = Get-ToolkitCredential 'vcenter' 'vCenter credential'
foreach ($vc in @($Settings.vCenterServers)) {
    Write-RunLog "Connecting to $vc ..."
    Connect-VIServer -Server $vc -Credential $vcCred -ErrorAction Stop | Out-Null
}

$results = New-Object System.Collections.ArrayList
[int]$n = 0
foreach ($row in $inventory) {
    $n++
    Write-RunLog "[$n/$($inventory.Count)] $($row.VMName) ($($row.OS))" 'Cyan'
    $r = $null
    try {
        # keep only the result object even if anything else leaked to the pipeline
        $r = @(Invoke-CVOnVM -Row $row) | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['Overall'] -and $_.PSObject.Properties['Checks'] } | Select-Object -Last 1
    } catch {
        Write-ErrorDetail "VM $($row.VMName)" $_
    }
    if (-not $r) {
        $r = [pscustomobject]@{
            VMName = [string]$row.VMName; OS = [string]$row.OS; GuestOS = ''; IP = ''; Mode = [string]$Mode; Overall = 'FAIL'
            Checks = @([pscustomobject]@{ Check = 'Orchestrator'; Status = 'FAIL'; Detail = 'No result returned - see run.log' })
        }
    }
    $null = $results.Add($r)
    $color = 'Red'
    if ($r.Overall -eq 'PASS') { $color = 'Green' } elseif ($r.Overall -eq 'WARN') { $color = 'Yellow' }
    Write-RunLog "  Result: $($r.Overall)" $color
}
$resultArray = [object[]]$results.ToArray()

Invoke-Stage 'summary.csv' {
    $rows = foreach ($x in $resultArray) {
        [pscustomobject]@{
            VMName       = $x.VMName
            OS           = $x.OS
            GuestOS      = $x.GuestOS
            IP           = $x.IP
            Mode         = $x.Mode
            Overall      = $x.Overall
            FailedChecks = ((@($x.Checks) | Where-Object { $_.Status -eq 'FAIL' } | ForEach-Object { $_.Check }) -join '; ')
            WarnChecks   = ((@($x.Checks) | Where-Object { $_.Status -eq 'WARN' } | ForEach-Object { $_.Check }) -join '; ')
        }
    }
    $rows | Export-Csv -Path (Join-Path $RunDir 'summary.csv') -NoTypeInformation
}

Invoke-Stage 'all_checks.csv' {
    $rows = foreach ($x in $resultArray) {
        foreach ($c in @($x.Checks)) {
            [pscustomobject]@{ VMName = $x.VMName; Check = $c.Check; Status = $c.Status; Detail = $c.Detail }
        }
    }
    $rows | Export-Csv -Path (Join-Path $RunDir 'all_checks.csv') -NoTypeInformation
}

$report = Join-Path $RunDir "CV_Agent_$($Mode)_Report_$RunStamp.html"
Invoke-Stage 'HTML report' {
    New-CVReport -Results $resultArray -Path $report
    Write-RunLog "Report: $report" 'Green'
}

Invoke-Stage 'disconnect' { Disconnect-VIServer -Server * -Confirm:$false -ErrorAction SilentlyContinue | Out-Null }
if ($OpenReport -and (Test-Path $report)) { Invoke-Item $report }
