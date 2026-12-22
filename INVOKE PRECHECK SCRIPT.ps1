<#
.SYNOPSIS
 One entry point for the VMware 25-point migration precheck and the Commvault agent toolkit.   v3.0

.DESCRIPTION
 cvtoolkit\ is your working standalone "CommVault_Agent_Deployment_VMWare_Toolkit_v2", unchanged.
 This launcher only prepares its inputs (vCenter, credentials, selected VMs) and calls it exactly the
 way you run it by hand:  Invoke-CVAgentDeploy.ps1 -Mode PreCheck | Install | PostCheck

 Modes (run without -Mode for a menu)
   MigrationPrecheck  25-point migration precheck only                                  read-only
   CVPreCheck         Commvault PreCheck only                                           read-only
   DryRun             25-point precheck + Commvault PreCheck                            read-only
   CVInstall          Commvault Install + PostCheck (safety PreCheck runs first)        CHANGES VMs
   CVPreCheckInstall  Commvault PreCheck, then Install + PostCheck where it is safe     CHANGES VMs
   Execution          25-point precheck + CVPreCheckInstall                             CHANGES VMs
 Every mode that changes VMs asks you to type EXECUTE first. Install touches only VMs where the PreCheck
 proved Commvault is absent; VMs with an agent (or unknown state) are skipped untouched. Nothing reboots a VM.

 vCenter : asked once and saved in cvtoolkit\config\settings.json (vCenterServers), which is where the
           Commvault toolkit reads it. -VCenter <name> uses and saves another one; -ChangeVCenter asks again.
 Credentials (DPAPI, cvtoolkit\creds - the same files the toolkit uses):
   -Credentials Saved    use saved, ask only for missing ones (default)
   -Credentials RunOnly  different credentials for this run only (saved ones untouched)
   -Credentials Replace  enter new credentials and overwrite the saved ones

.EXAMPLE
 & ".\INVOKE PRECHECK SCRIPT.ps1"
 & ".\INVOKE PRECHECK SCRIPT.ps1" -Mode DryRun -VCenter vcenter02.example.local
 & ".\INVOKE PRECHECK SCRIPT.ps1" -Mode CVPreCheckInstall -VMName TEST-VM01
#>
[CmdletBinding()]
param(
    [ValidateSet('MigrationPrecheck', 'CVPreCheck', 'DryRun', 'CVInstall', 'CVPreCheckInstall', 'Execution')][string]$Mode,
    [string[]]$VCenter,
    [switch]$ChangeVCenter,
    [ValidateSet('Saved', 'RunOnly', 'Replace')][string]$Credentials,
    [string[]]$VMName,
    [string]$VMListFile,
    [string]$Customer = 'Customer',
    [ValidateSet('Snapshot', 'Agent')][string]$MigrationType = 'Snapshot',
    [switch]$SkipWinRM,
    [switch]$SkipSSH,
    [switch]$OpenReports,
    [switch]$NoOpenReport
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$precheck = Join-Path $root '25-Point-Precheck.ps1'
$lib = Join-Path $root 'lib\Launcher.Common.ps1'
$cvRoot = Join-Path $root 'cvtoolkit'
$settingsPath = Join-Path $cvRoot 'config\settings.json'
$inventoryPath = Join-Path $cvRoot 'config\vm_list.csv'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$runDir = Join-Path (Join-Path $root 'Integrated-Reports') "Run-$stamp"
$runDirNote = $null
try { New-Item -ItemType Directory -Path $runDir -Force -ErrorAction Stop | Out-Null }
catch {
    # The extracted folder is not writable for this user: keep the reports in the user's profile instead.
    $base = $env:LOCALAPPDATA; if (-not $base) { $base = [IO.Path]::GetTempPath() }
    $runDirNote = "Cannot write to $root ($($_.Exception.Message)). Reports go to the user profile instead."
    $runDir = Join-Path (Join-Path $base 'PreCheck_Automation\Integrated-Reports') "Run-$stamp"
    New-Item -ItemType Directory -Path $runDir -Force | Out-Null
}
$log = Join-Path $runDir "Integration-$stamp.log"
$script:Transcript = $false
try { Start-Transcript -LiteralPath (Join-Path $runDir "Transcript-$stamp.txt") -Force | Out-Null; $script:Transcript = $true } catch { }
# Files extracted from a downloaded zip are blocked ("not digitally signed"). Unblock this folder only.
try { Get-ChildItem -LiteralPath $root -Recurse -Include *.ps1 -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue } catch { }

function Log([string]$Text, [string]$Color = 'Gray') {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Text"
    Write-Host $line -ForegroundColor $Color
    # $script: matters - Get-CVCredential calls this while its own $Log parameter is in scope
    Add-Content -LiteralPath $script:log -Value $line
}
function Require-File([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Required file missing: $Path" }
}
function Run-Child([string]$Label, [string]$Path, [hashtable]$Arguments, [switch]$AllowFail) {
    Log "START $Label" 'Cyan'
    # Separate PowerShell process, exactly like running the script by hand.
    $exe = (Get-Process -Id $PID).Path
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Path)
    foreach ($key in $Arguments.Keys) {
        $val = $Arguments[$key]
        if ($val -is [bool] -or $val -is [switch]) { if ($val) { $argv += "-$key" }; continue }
        if ($null -eq $val -or [string]$val -eq '') { continue }
        $argv += "-$key"
        if ($val -is [array]) { $argv += (@($val) -join ',') } else { $argv += [string]$val }
    }
    & $exe @argv
    $exit = $LASTEXITCODE
    if ($exit -ne 0) {
        if ($AllowFail) { Log "$Label exited with code $exit - see its log/report" 'Yellow'; return $exit }
        throw "$Label exited with code $exit - see the console output above / Transcript in $runDir"
    }
    Log "FINISHED $Label" 'Green'
    return 0
}
function Invoke-CVToolkit([string]$CVMode, [string]$VMList) {
    # Runs the unchanged Commvault toolkit and returns the folder of the report it created.
    $outRoot = Join-Path $script:cvRun 'output'
    $before = @{}
    if (Test-Path -LiteralPath $outRoot) { Get-ChildItem -LiteralPath $outRoot -Directory | ForEach-Object { $before[$_.FullName] = $true } }
    $null = Run-Child "Commvault $CVMode" $script:cvScript @{ Mode = $CVMode; SettingsFile = $script:cvSettings; VMListFile = $VMList; OpenReport = [bool]$OpenReports }
    $new = @(Get-ChildItem -LiteralPath $outRoot -Directory | Where-Object { $_.Name -like "*_$CVMode" -and -not $before.ContainsKey($_.FullName) } | Sort-Object LastWriteTime -Descending)
    if ($new.Count -lt 1) { throw "Commvault $CVMode produced no report folder in $outRoot" }
    # keep a copy with the rest of this run's output
    Copy-Item -LiteralPath $new[0].FullName -Destination (Join-Path $runDir "CV-$CVMode") -Recurse -Force
    Log "Commvault $CVMode report: $(Join-Path $runDir "CV-$CVMode")"
    return $new[0].FullName
}
function Confirm-Execute([object[]]$Rows, [object[]]$RouteRows, $Settings) {
    Write-Host ''
    if (@($Rows).Count) {
        Write-Host "WARNING: Commvault Install changes software, services, the hosts file and persistent routes on $(@($Rows).Count) VM(s):" -ForegroundColor Yellow
        foreach ($r in $Rows) { Write-Host ("   {0,-35} {1,-8} route {2} mask {3} via {4}" -f $r.VMName, $r.OS, $r.RouteNetwork, $r.RouteMask, $r.RouteGateway) }
        Write-Host "Proxy $($Settings.Proxy.Name) ($($Settings.Proxy.IP)):$($Settings.Proxy.Port) | AddHostsEntry=$($Settings.AddHostsEntry) AddStaticRoute=$($Settings.AddStaticRoute) ForceReinstall=$($Settings.ForceReinstall)"
    }
    if (@($RouteRows).Count) {
        Write-Host "ROUTE ONLY: Commvault is already installed on $(@($RouteRows).Count) VM(s) and the static route is missing." -ForegroundColor Yellow
        Write-Host '   Only the persistent route is added (no install, upgrade, service, hosts or reboot change; existing routes are never changed):' -ForegroundColor Yellow
        foreach ($r in $RouteRows) {
            Write-Host ("   {0,-35} {1,-8} ADD route {2} mask {3} via {4}" -f $r.VMName, $r.OS, $r.RouteNetwork, $r.RouteMask, $r.RouteGateway)
            if ($script:RouteNotes -and $script:RouteNotes[$r.VMName]) { Write-Host ("      NOTE: $($script:RouteNotes[$r.VMName])") -ForegroundColor Yellow }
        }
    }
    $a = Read-Host 'Type EXECUTE to approve, anything else cancels'
    if ($a -cne 'EXECUTE') { Log 'Cancelled by operator - nothing was changed.' 'Yellow'; return $false }
    if (@($Rows).Count) { Log "Operator approved install on: $((@($Rows) | ForEach-Object { $_.VMName }) -join ', ')" }
    if (@($RouteRows).Count) { Log "Operator approved route-only change on: $((@($RouteRows) | ForEach-Object { $_.VMName }) -join ', ')" }
    return $true
}
function Get-RouteOutcome($Check) {
    # Maps a StaticRoute check row to: Already present / Added / Missing / Conflict / Failed / Not needed / Unknown
    if (-not $Check) { return 'Unknown' }
    $d = [string]$Check.Detail
    switch ([string]$Check.Status) {
        'PASS' { if ($d -match '(?i)^ADDED|added and persisted|Persistent route added') { return 'Added' } else { return 'Already present' } }
        'INFO' { return 'Not needed' }
        'FAIL' { return 'Failed' }
        'WARN' {
            if ($d -match '(?i)^ADDED') { if ($d -match '(?i)prefers the NEW') { return 'Added (other route also present, new one preferred)' } else { return 'Added (other route also present - check detail)' } }
            if ($d -match '(?i)^CONFLICT') { return 'Conflict - not changed' }
            if ($d -match '(?i)^ALREADY PRESENT') { return 'Already present (not persistent)' }
            if ($d -match '(?i)missing.*another route') { return 'Missing (another route exists)' }
            if ($d -match '(?i)missing') { return 'Missing' }
            return 'Added (check detail)'
        }
    }
    return 'Unknown'
}
function Write-RunSummary([object[]]$Rows, [string]$Dir) {
    # One CSV + one HTML page for the whole run, with links to every detailed report.
    $csv = Join-Path $Dir 'Run-Summary.csv'
    $Rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    $enc = { param($t) [Net.WebUtility]::HtmlEncode([string]$t) }
    $color = @{ 'Added' = '#d4edda'; 'Already present' = '#e8f4fd'; 'Failed' = '#f8d7da'; 'Missing' = '#fff3cd' }
    $trs = foreach ($r in $Rows) {
        $bg = '#ffffff'; foreach ($k in $color.Keys) { if ([string]$r.Route -like "$k*") { $bg = $color[$k] } }
        if ([string]$r.Route -like 'Conflict*' -or [string]$r.Route -like 'Missing*') { $bg = '#fff3cd' }
        "<tr><td>$(& $enc $r.VMName)</td><td>$(& $enc $r.OS)</td><td>$(& $enc $r.Commvault)</td><td>$(& $enc $r.Action)</td><td style='background:$bg'><b>$(& $enc $r.Route)</b></td><td>$(& $enc $r.RouteDetail)</td></tr>"
    }
    $links = foreach ($h in @(Get-ChildItem -LiteralPath $Dir -Recurse -Filter *.html -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'Run-Summary.html' -and $_.FullName -notlike '*cvtoolkit-this-run*' })) {
        $rel = $h.FullName.Substring($Dir.Length).TrimStart('\', '/') -replace '\\', '/'
        "<li><a href='$(& $enc $rel)'>$(& $enc $rel)</a></li>"
    }
    $html = @"
<!DOCTYPE html><html><head><meta charset="utf-8"><title>PreCheck run summary $stamp</title>
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#222}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ccc;padding:6px 8px;text-align:left;vertical-align:top;font-size:13px}th{background:#1f3b5a;color:#fff}</style></head><body>
<h2>PreCheck / Commvault run summary</h2>
<p>Mode: <b>$(& $enc $Mode)</b> &nbsp; vCenter: <b>$(& $enc ($vcList -join ', '))</b> &nbsp; Run: $(& $enc $stamp) &nbsp; Operator: $(& $enc "$env:USERDOMAIN\$env:USERNAME")</p>
<table><tr><th>VM</th><th>OS</th><th>Commvault</th><th>Action</th><th>Static route</th><th>Route detail</th></tr>
$($trs -join "`n")
</table>
<h3>Detailed reports</h3><ul>$($links -join "`n")</ul>
<p>Log: Integration-$stamp.log &nbsp; Transcript: Transcript-$stamp.txt</p>
</body></html>
"@
    $file = Join-Path $Dir 'Run-Summary.html'
    [IO.File]::WriteAllText($file, $html, (New-Object Text.UTF8Encoding($false)))
    return $file
}

$script:TempToolkit = $null
$exitCode = 0
try {
    if ($runDirNote) { Log "WARNING: $runDirNote" 'Yellow' }
    Log "Launcher v3.0.6 started by $env:USERDOMAIN\$env:USERNAME on $env:COMPUTERNAME - run folder $runDir"
    foreach ($f in @($precheck, $lib, $settingsPath, $inventoryPath, (Join-Path $cvRoot 'Invoke-CVAgentDeploy.ps1'))) { Require-File $f }
    . $lib
    $settings = Read-CVSettings -Path $settingsPath
    $interactive = (-not $Mode)

    # ------------------------------------------------------------------ mode
    if (-not $Mode) {
        Write-Host ''
        Write-Host 'What do you want to run?'
        Write-Host '  1. Migration precheck (25-point) only                       - read-only'
        Write-Host '  2. Commvault PreCheck only                                  - read-only'
        Write-Host '  3. Dry run: migration precheck + Commvault PreCheck         - read-only'
        Write-Host '  4. Commvault Install (+ PostCheck), read-only safety PreCheck first - CHANGES VMs'
        Write-Host '  5. Commvault PreCheck, then Install (+ PostCheck)           - CHANGES VMs'
        Write-Host '  6. Everything: migration precheck + Commvault PreCheck + Install - CHANGES VMs'
        switch (Read-Host 'Select 1-6') {
            '1' { $Mode = 'MigrationPrecheck' } '2' { $Mode = 'CVPreCheck' } '3' { $Mode = 'DryRun' }
            '4' { $Mode = 'CVInstall' } '5' { $Mode = 'CVPreCheckInstall' } '6' { $Mode = 'Execution' }
            default { throw 'Invalid selection. Nothing was run.' }
        }
    }
    $runMigration = @('MigrationPrecheck', 'DryRun', 'Execution') -contains $Mode
    # Install ALWAYS runs the read-only Commvault PreCheck first: a VM is installed only when it proves Commvault is absent.
    $runCVPre     = @('CVPreCheck', 'DryRun', 'CVInstall', 'CVPreCheckInstall', 'Execution') -contains $Mode
    $runInstall   = @('CVInstall', 'CVPreCheckInstall', 'Execution') -contains $Mode

    # ------------------------------------------------------------------ VMs
    $names = @()
    if ($VMListFile) {
        Require-File $VMListFile
        if ($VMListFile -match '\.csv$') { $names = @(Import-Csv -LiteralPath $VMListFile | ForEach-Object { if ($_.VMName) { $_.VMName } else { $_.Name } }) }
        else { $names = @(Get-Content -LiteralPath $VMListFile | Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() }) }
    }
    $vmFilter = @($VMName | ForEach-Object { "$_" -split ',' } | Where-Object { $_.Trim() })
    # One route for all VMs (settings.json DefaultRoute; vm_list.csv route columns override it per VM)
    $dr = $settings.DefaultRoute
    $defaultRoute = @{
        RouteNetwork = $(if ($dr -and $dr.Network) { [string]$dr.Network } elseif ($settings.Proxy.IP) { [string]$settings.Proxy.IP } else { '192.0.2.10' })
        RouteMask    = $(if ($dr -and $dr.Mask) { [string]$dr.Mask } else { '255.255.255.255' })
        RouteGateway = $(if ($dr -and $dr.Gateway) { [string]$dr.Gateway } else { '198.51.100.1' })
    }
    Log "Default route for all VMs: $($defaultRoute.RouteNetwork) mask $($defaultRoute.RouteMask) via $($defaultRoute.RouteGateway) (vm_list.csv can override per VM)"
    $inventory = Read-CVInventory -Path $inventoryPath -VMName $vmFilter -NamesFromFile $names -DefaultRoute $defaultRoute
    if (-not $inventory.Count) { throw "No enabled VMs in $inventoryPath (Enabled=Yes) matching your selection." }
    $osList = @($inventory | ForEach-Object { $_.OS } | Select-Object -Unique)
    $vmNames = @($inventory | ForEach-Object { $_.VMName })

    # ------------------------------------------------------------------ vCenter (asked once, saved)
    $vcList = @()
    if ($VCenter) { $vcList = Resolve-CVVCenterList -Explicit $VCenter -Settings $null }
    else {
        # remembered per Windows user (outside the toolkit folder); first run falls back to settings.json
        $vcList = @(Get-CVSavedVCenter)
        if (-not $vcList.Count) { $vcList = Resolve-CVVCenterList -Explicit @() -Settings $settings }
        if ($vcList.Count -and $interactive -and -not $ChangeVCenter) {
            $a = Read-Host "vCenter: $($vcList -join ', ')  - press Enter to use it, or type another name"
            if ($a.Trim()) { $vcList = Resolve-CVVCenterList -Explicit @($a) -Settings $null }
        }
        if (-not $vcList.Count -or $ChangeVCenter) {
            $vcList = Resolve-CVVCenterList -Explicit @(Read-Host 'vCenter FQDN (comma separated if VMs are on several)') -Settings $null
        }
    }
    if (-not $vcList.Count) { throw 'No vCenter given. Nothing was run.' }
    if ((@(Get-CVSavedVCenter) -join ',') -ne (@($vcList) -join ',')) {
        $r = Save-CVSavedVCenter -List $vcList
        if ($r -eq $true) { Log "vCenter remembered for next runs: $($vcList -join ', ')" 'Green' }
        else { Log "WARNING: could not remember the vCenter for next runs ($r). Continuing with $($vcList -join ', ')." 'Yellow' }
    }
    Log "Mode=$Mode; vCenter=$($vcList -join ', '); VMs=$($inventory.Count): $($vmNames -join ', ')"

    # ------------------------------------------------------------------ install safety (before asking for anything else)
    $noAnswerFile = @()
    if ($runInstall) {
        if (ConvertTo-CVBool $settings.ForceReinstall) { throw 'ForceReinstall=true in settings.json. Set it to false; the launcher never reinstalls over an existing agent.' }
        foreach ($os in $osList) {
            $af = [string]$settings.$os.AnswerFile
            if (-not [IO.Path]::IsPathRooted($af)) { $af = Join-Path $cvRoot $af }
            if (-not (Test-Path -LiteralPath $af) -and $Mode -eq 'Execution') {
                # the read-only checks must still run for these VMs; only the install is left out
                $noAnswerFile += $os
                Log "WARNING: $os answer file not found: $af - $os VMs are checked but Commvault is NOT installed on them." 'Yellow'
            } elseif (-not (Test-Path -LiteralPath $af)) { throw "$os answer file not found: $af - $os installs would fail." }
        }
    }

    # ------------------------------------------------------------------ credentials
    if (-not $Credentials) {
        $Credentials = 'Saved'
        if ($interactive) {
            Write-Host ''
            Write-Host 'Credentials:'
            Write-Host '  1. Use saved credentials (asks only for missing ones)  [Enter]'
            Write-Host '  2. Use different credentials for this run only'
            Write-Host '  3. Enter new credentials and replace the saved ones'
            switch (Read-Host 'Select 1-3') { '2' { $Credentials = 'RunOnly' } '3' { $Credentials = 'Replace' } default { $Credentials = 'Saved' } }
        }
    }
    $savedCredDir = Join-Path $cvRoot 'creds'
    $needed = [ordered]@{ 'vcenter' = 'vCenter credential (e.g. administrator@vsphere.local)' }
    foreach ($row in $inventory) { $needed[(Get-CVGuestProfileName $row)] = "Guest OS admin for $($row.OS) VMs $(if ($row.OS -eq 'Linux') { '(root or sudo account)' } else { '(domain account as DOMAIN\user, local admin)' })" }
    if ($runInstall -and ($osList -contains 'Windows' -or [string]$settings.Linux.PackageSource -eq 'CIFS')) { $needed['cvshare'] = 'Commvault package share account (cvproxy01\cv_share_user)' }
    if ($runInstall -and [string]$settings.RegistrationMode -eq 'SIMCallWrapper') { $needed['cvregister'] = 'Commvault registration account (cv_register_user)' }

    # The toolkit always reads <toolkit>\creds. For run-only credentials it runs from a copy in the run folder.
    $script:cvRun = $cvRoot
    $credDir = $savedCredDir
    if ($Credentials -eq 'RunOnly') {
        $script:TempToolkit = Join-Path $runDir 'cvtoolkit-this-run'
        New-Item -ItemType Directory -Path $script:TempToolkit -Force | Out-Null
        Get-ChildItem -LiteralPath $cvRoot | Where-Object { @('creds', 'output') -notcontains $_.Name } | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $script:TempToolkit -Recurse -Force }
        New-Item -ItemType Directory -Path (Join-Path $script:TempToolkit 'creds'), (Join-Path $script:TempToolkit 'output') -Force | Out-Null
        $script:cvRun = $script:TempToolkit
        $credDir = Join-Path $script:TempToolkit 'creds'
    }
    Log "Credentials: $Credentials"
    # Fail early with a clear message if the toolkit folders cannot be written by this Windows user.
    $mustWrite = @()
    if ($runCVPre -or $runInstall) { $mustWrite += (Join-Path $script:cvRun 'output') }
    if ($Credentials -ne 'RunOnly') { $mustWrite += $credDir }
    foreach ($d in $mustWrite) {
        if (-not (Test-CVWritableDir $d)) {
            throw "Windows user $env:USERNAME cannot write to '$d'. Run PowerShell as Administrator, or give your account Modify rights on '$root' (or extract the zip under C:\Users\$env:USERNAME). Nothing was changed."
        }
    }
    $logCb = { param($m) Log $m 'Yellow' }
    foreach ($prof in $needed.Keys) {
        if ($Credentials -eq 'Saved') { $null = Get-CVCredential -CredDir $credDir -ProfileName $prof -Message $needed[$prof] -Prompt -Log $logCb; continue }
        $saved = Import-CVCredential -CredDir $savedCredDir -ProfileName $prof
        $hint = ''; if ($saved) { $hint = "  (Cancel = keep saved '$($saved.UserName)')" }
        $c = $null
        try { $c = Get-Credential -Message "$($needed[$prof])  [profile: $prof]$hint" } catch { $c = $null }
        if (-not $c -or -not $c.UserName) {
            if (-not $saved) { throw "No credential entered for '$prof' and none is saved." }
            $c = $saved; Log "Profile '$prof': keeping saved credential ($($saved.UserName))"
        } elseif ($Credentials -eq 'Replace') { Log "Profile '$prof': saved credential replaced ($($c.UserName))" 'Green' }
        else { Log "Profile '$prof': this run only ($($c.UserName))" 'Green' }
        $null = Save-CVCredentialFile -CredDir $credDir -ProfileName $prof -Credential $c
    }
    $script:cvScript = Join-Path $script:cvRun 'Invoke-CVAgentDeploy.ps1'
    $script:cvSettings = Join-Path $script:cvRun 'config\settings.json'
    if ($runCVPre -or $runInstall) {
        # The toolkit gets this run's vCenter through a settings copy in the run folder; cvtoolkit\config is never written.
        $script:cvSettings = New-CVRunSettings -SettingsPath $script:cvSettings -List $vcList -Destination (Join-Path $runDir 'cv-settings-this-run.json')
    }

    # Inventories for this run
    $cvInventory = Join-Path $runDir "CV-Selected-VMs-$stamp.csv"
    $inventory | Export-Csv -LiteralPath $cvInventory -NoTypeInformation -Encoding UTF8
    $preInventory = Join-Path $runDir "Selected-VMs-$stamp.csv"
    $inventory | Select-Object @{N = 'VMName'; E = { $_.VMName } }, @{N = 'OSType'; E = { $_.OS } }, RouteNetwork, RouteMask, RouteGateway, GuestCredProfile |
        Export-Csv -LiteralPath $preInventory -NoTypeInformation -Encoding UTF8

    # ------------------------------------------------------------------ 1) 25-point migration precheck
    if ($runMigration) {
        $null = Run-Child '25-point migration precheck' $precheck @{
            VMListFile = $preInventory; OutputFolder = (Join-Path $runDir 'MigrationPrecheck'); Customer = $Customer
            MigrationType = $MigrationType; VCenter = $vcList; CredentialStore = $credDir
            SkipWinRM = [bool]$SkipWinRM; SkipSSH = [bool]$SkipSSH; PromptOnLoginFailure = $interactive; NoOpenReport = (-not $OpenReports)
        }
    }

    # ------------------------------------------------------------------ 2) Commvault PreCheck
    $installRows = @($inventory)
    $routeRows = @()
    $status = [ordered]@{}
    foreach ($row in $inventory) { $status[$row.VMName] = [pscustomobject]@{ VMName = $row.VMName; OS = $row.OS; Commvault = 'Not checked'; Action = 'None'; Route = 'Not checked'; RouteDetail = '' } }
    if ($runCVPre) {
        if ($runInstall) { Log 'SAFETY: install only where this PreCheck shows ExistingAgent=PASS (no Commvault). Existing agent or unknown state = SKIP. No VM is rebooted.' 'Cyan' }
        $preDir = Invoke-CVToolkit 'PreCheck' $cvInventory
        $cvChecks = @(Import-Csv -LiteralPath (Join-Path $preDir 'all_checks.csv'))
        $installRows = @()
        foreach ($row in $inventory) {
            $vmChecks = @($cvChecks | Where-Object { $_.VMName -eq $row.VMName })
            $agent = @($vmChecks | Where-Object { $_.Check -eq 'ExistingAgent' }) | Select-Object -First 1
            $rc = @($vmChecks | Where-Object { $_.Check -eq 'StaticRoute' }) | Select-Object -First 1
            $st = $status[$row.VMName]
            $st.Route = Get-RouteOutcome $rc; if ($rc) { $st.RouteDetail = $rc.Detail }
            if ($rc -and [string]$rc.Detail -match 'NOTE: (another route.*)$') { if (-not $script:RouteNotes) { $script:RouteNotes = @{} }; $script:RouteNotes[$row.VMName] = $Matches[1] + ' The exact route is added next to it; the existing one is NOT removed or changed.' }
            if (-not $agent) { $st.Commvault = 'Unknown'; $st.Action = 'Skipped (state unknown)' }
            elseif ($agent.Status -eq 'PASS') { $st.Commvault = 'Not installed' }
            else {
                $st.Commvault = 'Installed'; $st.Action = 'Skipped (already installed)'
                # Route-only fix for VMs that already have Commvault: only when PreCheck saw the route missing.
                if ($runInstall -and $st.Route -like 'Missing*' -and (ConvertTo-CVBool $settings.AddStaticRoute)) { $routeRows += $row; $st.Action = 'Skipped install; route-only fix' }
            }
            # proxy connectivity may fail only because the route/hosts entry is not there yet; Install adds
            # them first and the guest installer re-tests port 8452 before installing anything
            $pending = @($vmChecks | Where-Object { @('StaticRoute', 'HostsEntry') -contains $_.Check -and $_.Status -eq 'WARN' }).Count -gt 0
            $blocking = @($vmChecks | Where-Object { $_.Status -eq 'FAIL' -and -not ($pending -and @('PingProxy', 'ResolveProxy', 'TcpProxyPort', 'TcpProxySMB') -contains $_.Check) })
            if (-not $agent) { Log "  $($row.VMName): SKIPPED - Commvault state unknown, PreCheck did not reach the agent check ($((@($vmChecks | Where-Object { $_.Status -eq 'FAIL' }) | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; '))" 'Yellow' }
            elseif ($agent.Status -ne 'PASS') { Log "  $($row.VMName): SKIPPED - Commvault already installed, nothing will be reinstalled/upgraded/changed ($($agent.Detail))" 'Yellow' }
            elseif ($blocking.Count) { $st.Action = 'Skipped (blocking check failed)'; Log "  $($row.VMName): SKIPPED - blocking check failed: $(($blocking | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; ')" 'Yellow' }
            elseif ($noAnswerFile -contains $row.OS) { $st.Action = "Skipped (no $($row.OS) answer file)"; Log "  $($row.VMName): SKIPPED - no $($row.OS) answer file, nothing installed" 'Yellow' }
            else { Log "  $($row.VMName): install candidate (Commvault absent, nothing blocking)" 'Green'; $installRows += $row; $st.Action = $(if ($runInstall) { 'Install candidate' } else { 'Would install' }) }
            if ($st.Commvault -eq 'Installed') { Log "  $($row.VMName): static route $($st.Route)$(if ($st.Route -like 'Missing*') { $(if ($runInstall) { ' - will be added (route only)' } else { ' - would be added by an install run (route only)' }) })" $(if ($st.Route -like 'Missing*') { 'Yellow' } else { 'Gray' }) }
        }
    }

    # ------------------------------------------------------------------ 3) Route-only fix + Install + PostCheck
    if ($runInstall) {
        if (-not $installRows.Count -and -not $routeRows.Count) { Log 'No VM qualifies for installation and no route is missing. Nothing was changed.' 'Yellow' }
        elseif (Confirm-Execute $installRows $routeRows $settings) {
            if ($routeRows.Count) {
                $rfList = Join-Path $runDir "CV-RouteFix-VMs-$stamp.csv"
                $routeRows | Export-Csv -LiteralPath $rfList -NoTypeInformation -Encoding UTF8
                $rfDir = Invoke-CVToolkit 'RouteFix' $rfList
                $rfChecks = @(Import-Csv -LiteralPath (Join-Path $rfDir 'all_checks.csv'))
                foreach ($row in $routeRows) {
                    $rc = @($rfChecks | Where-Object { $_.VMName -eq $row.VMName -and $_.Check -eq 'StaticRoute' }) | Select-Object -First 1
                    $st = $status[$row.VMName]; $st.Route = Get-RouteOutcome $rc
                    if ($rc) { $st.RouteDetail = $rc.Detail } else { $st.RouteDetail = ((@($rfChecks | Where-Object { $_.VMName -eq $row.VMName -and $_.Status -eq 'FAIL' }) | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; ') }
                    if ($st.Route -eq 'Unknown') { $st.Route = 'Failed' }
                    if ($st.Route -eq 'Failed') { $exitCode = 1 }
                    Log "ROUTE $($row.VMName): $($st.Route) - $($st.RouteDetail)" $(if ($st.Route -eq 'Added' -or $st.Route -like 'Already*') { 'Green' } elseif ($st.Route -eq 'Failed') { 'Red' } else { 'Yellow' })
                }
            }
            if ($installRows.Count) {
                $instList = Join-Path $runDir "CV-Install-VMs-$stamp.csv"
                $installRows | Export-Csv -LiteralPath $instList -NoTypeInformation -Encoding UTF8
                $instDir = Invoke-CVToolkit 'Install' $instList
                $instChecks = @(Import-Csv -LiteralPath (Join-Path $instDir 'all_checks.csv'))
                foreach ($row in $installRows) {
                    $rc = @($instChecks | Where-Object { $_.VMName -eq $row.VMName -and $_.Check -eq 'StaticRoute' }) | Select-Object -First 1
                    $st = $status[$row.VMName]; $st.Action = 'Installed (see PostCheck)'; $st.Route = Get-RouteOutcome $rc; if ($rc) { $st.RouteDetail = $rc.Detail }
                }
                $postDir = Invoke-CVToolkit 'PostCheck' $instList
                foreach ($p in @(Import-Csv -LiteralPath (Join-Path $postDir 'summary.csv'))) {
                    Log "POSTCHECK $($p.VMName): $($p.Overall) $(if ($p.FailedChecks) { 'failed: ' + $p.FailedChecks })" $(if ($p.Overall -eq 'PASS') { 'Green' } elseif ($p.Overall -eq 'WARN') { 'Yellow' } else { 'Red' })
                    if ($status.Contains($p.VMName)) { $status[$p.VMName].Action = "Installed - PostCheck $($p.Overall)" }
                    if ($p.Overall -eq 'FAIL') { $exitCode = 1 }
                }
            }
        } else {
            foreach ($row in @($routeRows)) { $status[$row.VMName].Route = 'Missing - not added (cancelled)' }
            foreach ($row in @($installRows)) { $status[$row.VMName].Action = 'Install cancelled' }
        }
    }
    if ($status -and $status.Count) {
        try {
            $summary = Write-RunSummary @($status.Values) $runDir
            Log "Run summary: $summary" 'Green'
            $canOpen = (-not $NoOpenReport) -and [Environment]::UserInteractive -and ($IsWindows -or $env:OS -eq 'Windows_NT')
            if ($canOpen) { try { Start-Process -FilePath $summary -ErrorAction Stop } catch { Log "Could not open the report automatically ($($_.Exception.Message)). Open it from: $summary" 'Yellow' } }
            else { Log "Open the report: $summary" }
        } catch { Log "WARNING: could not write the run summary: $($_.Exception.Message)" 'Yellow' }
    }
    Log "DONE ($Mode). All reports: $runDir" 'Green'
} catch {
    $exitCode = 1
    Log "ERROR: $($_.Exception.Message)" 'Red'
    if ($_.InvocationInfo) { Log ('  at: ' + ($_.InvocationInfo.PositionMessage -replace "`r?`n", ' ')) 'Red' }
} finally {
    if ($script:TempToolkit -and (Test-Path -LiteralPath (Join-Path $script:TempToolkit 'creds'))) {
        Remove-Item -LiteralPath (Join-Path $script:TempToolkit 'creds') -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($script:Transcript) { try { Stop-Transcript | Out-Null } catch { } }
}
exit $exitCode
