<#
.SYNOPSIS
    Shared helpers for the Commvault toolkit and the integrated precheck launcher.
    Dot-source this file:  . (Join-Path $PSScriptRoot 'lib\CVToolkit.Common.ps1')

    - Settings / inventory loading with validation (fail early, with a clear message)
    - DPAPI credential store (creds\<profile>.xml, readable only by the same Windows user on the same machine)
    - Small validators (IPv4, netmask, host names, guest paths)
#>

Set-StrictMode -Off

function Test-CVIPv4 {
    param([string]$Value)
    if (-not $Value) { return $false }
    if ($Value -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') { return $false }
    foreach ($i in 1..4) { if ([int]$Matches[$i] -gt 255) { return $false } }
    return $true
}

function Test-CVNetmask {
    param([string]$Value)
    if (-not (Test-CVIPv4 $Value)) { return $false }
    $bits = ($Value.Split('.') | ForEach-Object { [Convert]::ToString([int]$_, 2).PadLeft(8, '0') }) -join ''
    return ($bits -notmatch '01')   # contiguous 1s followed by 0s only
}

function Test-CVHostName {
    param([string]$Value)
    if (-not $Value) { return $false }
    if (Test-CVIPv4 $Value) { return $true }
    return ($Value -match '^(?=.{1,253}$)([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$')
}

function Test-CVProfileName {
    param([string]$Value)
    return ($Value -match '^[A-Za-z0-9_.-]{1,64}$')
}

function Test-CVSafeGuestDir {
    # Guest toolkit/staging directories are created and later deleted recursively.
    # Refuse anything that is a drive root, a system directory or too shallow.
    param([string]$Path, [ValidateSet('Windows', 'Linux')][string]$OS)
    if (-not $Path) { return $false }
    if ($OS -eq 'Windows') {
        if ($Path -notmatch '^[A-Za-z]:\\[^\\/:*?"<>|]+') { return $false }
        $norm = $Path.TrimEnd('\').ToLower()
        $deny = @('c:\windows', 'c:\windows\system32', 'c:\windows\temp', 'c:\program files', 'c:\program files (x86)', 'c:\programdata', 'c:\users')
        return ($deny -notcontains $norm)
    }
    if ($Path -notmatch '^/[^\s''"`$;&|]+$') { return $false }
    $norm = $Path.TrimEnd('/')
    $deny = @('', '/tmp', '/var', '/var/tmp', '/opt', '/usr', '/etc', '/home', '/root', '/bin', '/sbin', '/lib', '/boot', '/srv', '/mnt')
    return ($deny -notcontains $norm)
}

function ConvertTo-CVBool {
    param($Value, [bool]$Default = $false)
    if ($null -eq $Value -or "$Value" -eq '') { return $Default }
    if ($Value -is [bool]) { return $Value }
    return (@('true', 'yes', 'y', '1') -contains "$Value".Trim().ToLower())
}

# --------------------------------------------------------------------------------- vCenter list
function Resolve-CVVCenterList {
    <#
      Order: explicit -VCenter value(s) > settings.json vCenterServers. Blank entries are dropped.
      Accepts "a,b" strings (needed when values are passed through powershell.exe -File).
    #>
    param([string[]]$Explicit, $Settings)
    $list = @()
    foreach ($v in @($Explicit)) { $list += @("$v" -split '[,;\s]+') }
    if (-not ($list | Where-Object { $_ })) {
        foreach ($v in @($Settings.vCenterServers)) { $list += @("$v" -split '[,;\s]+') }
    }
    $list = @($list | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique)
    foreach ($v in $list) { if (-not (Test-CVHostName $v)) { throw "Invalid vCenter name '$v'." } }
    return , $list
}

function New-CVRunSettings {
    <#
      Writes a copy of settings.json with "vCenterServers" set to the given list, for one run only.
      The original cvtoolkit\config\settings.json is never modified.
    #>
    param([string]$SettingsPath, [string[]]$List, [string]$Destination)
    $raw = [IO.File]::ReadAllText($SettingsPath)
    $json = '[ ' + ((@($List) | ForEach-Object { '"' + ($_ -replace '["\\]', '') + '"' }) -join ', ') + ' ]'
    $rx = '"vCenterServers"\s*:\s*\[[^\]]*\]'
    if ($raw -match $rx) { $raw = [regex]::Replace($raw, $rx, ('"vCenterServers": ' + $json)) }
    else { $raw = ([regex]'^\s*\{').Replace($raw, ("{`r`n  `"vCenterServers`": $json,"), 1) }
    $null = $raw | ConvertFrom-Json   # never hand the toolkit a broken file
    [IO.File]::WriteAllText($Destination, $raw, (New-Object Text.UTF8Encoding($false)))
    return $Destination
}

function Get-CVUserStateDir {
    # Per-user folder for remembered choices (always writable, outside the extracted toolkit folder).
    $base = $env:LOCALAPPDATA
    if (-not $base) { $base = $env:TEMP }
    if (-not $base) { $base = [IO.Path]::GetTempPath() }
    return (Join-Path $base 'PreCheck_Automation')
}

function Get-CVSavedVCenter {
    $f = Join-Path (Get-CVUserStateDir) 'vcenter.txt'
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return @() }
    try { return @(Get-Content -LiteralPath $f -ErrorAction Stop | ForEach-Object { "$_".Trim() } | Where-Object { $_ -and (Test-CVHostName $_) }) } catch { return @() }
}

function Save-CVSavedVCenter {
    # Best effort: returns $true when saved, otherwise the error text. Never stops the run.
    param([string[]]$List)
    try {
        $d = Get-CVUserStateDir
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force -ErrorAction Stop | Out-Null }
        $f = Join-Path $d 'vcenter.txt'
        if (Test-Path -LiteralPath $f) { try { (Get-Item -LiteralPath $f -Force).IsReadOnly = $false } catch { } }
        [IO.File]::WriteAllLines($f, [string[]]@($List))
        return $true
    } catch { return $_.Exception.Message }
}

function Test-CVWritableDir {
    # $true if a file can be created and deleted in $Path (creating the folder if needed).
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null }
        $t = Join-Path $Path ('.write-test-' + [guid]::NewGuid().ToString('N') + '.tmp')
        [IO.File]::WriteAllText($t, 'x')
        Remove-Item -LiteralPath $t -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

# --------------------------------------------------------------------------------- settings
function Read-CVSettings {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Settings file not found: $Path" }
    try { $s = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "Settings file $Path is not valid JSON: $($_.Exception.Message)" }
    return $s
}

function Test-CVSettings {
    <#
      Returns a list of problems (empty = OK). -ForInstall adds the checks that only matter when
      the toolkit is about to change a guest.
    #>
    param($Settings, [switch]$ForInstall, [string[]]$OSList = @('Windows', 'Linux'), [string]$ToolkitRoot)
    $err = New-Object System.Collections.ArrayList
    $s = $Settings
    if (-not $s.Proxy) { [void]$err.Add('Proxy section missing') }
    else {
        if (-not (Test-CVHostName ([string]$s.Proxy.Name))) { [void]$err.Add("Proxy.Name '$($s.Proxy.Name)' is not a valid host name") }
        if (-not (Test-CVIPv4 ([string]$s.Proxy.IP))) { [void]$err.Add("Proxy.IP '$($s.Proxy.IP)' is not a valid IPv4 address") }
        $port = 0
        if (-not [int]::TryParse("$($s.Proxy.Port)", [ref]$port) -or $port -lt 1 -or $port -gt 65535) { [void]$err.Add("Proxy.Port '$($s.Proxy.Port)' must be 1-65535") }
    }
    $min = 0
    if (-not [int]::TryParse("$($s.MinFreeSpaceMB)", [ref]$min) -or $min -lt 0) { [void]$err.Add("MinFreeSpaceMB '$($s.MinFreeSpaceMB)' must be a positive integer") }
    $t = 0
    if ($null -ne $s.GuestCommandTimeoutSeconds -and (-not [int]::TryParse("$($s.GuestCommandTimeoutSeconds)", [ref]$t) -or $t -lt 60)) { [void]$err.Add('GuestCommandTimeoutSeconds must be an integer >= 60') }
    if (@('AnswerFile', 'SIMCallWrapper') -notcontains [string]$s.RegistrationMode) { [void]$err.Add("RegistrationMode must be AnswerFile or SIMCallWrapper (got '$($s.RegistrationMode)')") }

    if ($OSList -contains 'Windows') {
        if (-not (Test-CVSafeGuestDir ([string]$s.Windows.GuestToolkitDir) 'Windows')) { [void]$err.Add("Windows.GuestToolkitDir '$($s.Windows.GuestToolkitDir)' is not a safe dedicated folder (e.g. C:\CVToolkit)") }
        if (-not (Test-CVSafeGuestDir ([string]$s.Windows.GuestStagingDir) 'Windows')) { [void]$err.Add("Windows.GuestStagingDir '$($s.Windows.GuestStagingDir)' is not a safe dedicated folder (e.g. C:\CVInstall)") }
        if ([string]$s.Windows.PowerShellPath -notmatch '^[A-Za-z]:\\.+\.exe$') { [void]$err.Add('Windows.PowerShellPath must be a full path to powershell.exe') }
    }
    if ($OSList -contains 'Linux') {
        if (-not (Test-CVSafeGuestDir ([string]$s.Linux.GuestToolkitDir) 'Linux')) { [void]$err.Add("Linux.GuestToolkitDir '$($s.Linux.GuestToolkitDir)' is not a safe dedicated folder (e.g. /tmp/cvtoolkit)") }
        if (-not (Test-CVSafeGuestDir ([string]$s.Linux.GuestStagingDir) 'Linux')) { [void]$err.Add("Linux.GuestStagingDir '$($s.Linux.GuestStagingDir)' is not a safe dedicated folder (e.g. /opt/cvinstall_stage)") }
        if (@('CIFS', 'URL', 'Staged') -notcontains [string]$s.Linux.PackageSource) { [void]$err.Add("Linux.PackageSource must be CIFS, URL or Staged (got '$($s.Linux.PackageSource)')") }
    }

    if ($ForInstall) {
        foreach ($k in @('ClientName', 'HostName')) {
            $v = [string]$s.CommServe.$k
            if (-not $v -or $v -like 'CHANGE_ME*') { [void]$err.Add("CommServe.$k is not set (still '$v') - required to fill the answer file / registration") }
        }
        if (-not $s.ClientGroup) { [void]$err.Add('ClientGroup is empty') }
        if ($OSList -contains 'Windows') {
            if ([string]$s.Windows.PackageUNC -notmatch '^\\\\[^\\]+\\[^\\]+') { [void]$err.Add("Windows.PackageUNC '$($s.Windows.PackageUNC)' must be a UNC path (\\server\share\...)") }
        }
        if ($OSList -contains 'Linux') {
            switch ([string]$s.Linux.PackageSource) {
                'CIFS' { if ([string]$s.Linux.CifsShare -notmatch '^//[^/]+/[^/]+') { [void]$err.Add("Linux.CifsShare '$($s.Linux.CifsShare)' must look like //server/share/...") } }
                'URL'  { if ([string]$s.Linux.PackageURL -notmatch '^https?://') { [void]$err.Add('Linux.PackageURL must be an http(s) URL when PackageSource=URL') } }
            }
        }
        if ($ToolkitRoot) {
            foreach ($os in $OSList) {
                $af = [string]$s.$os.AnswerFile
                if (-not $af) { [void]$err.Add("$os.AnswerFile is not set"); continue }
                if (-not [IO.Path]::IsPathRooted($af)) { $af = Join-Path $ToolkitRoot $af }
                if (-not (Test-Path -LiteralPath $af -PathType Leaf)) { [void]$err.Add("$os answer file not found: $af (README section 4)") }
            }
        }
    }
    return , $err.ToArray()
}

# --------------------------------------------------------------------------------- inventory
function Read-CVInventory {
    <#
      Reads vm_list.csv, keeps enabled rows, validates them. Throws with every problem listed.
    #>
    param([string]$Path, [string[]]$VMName, [string[]]$NamesFromFile, [string]$ProxyIP, [hashtable]$DefaultRoute)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Inventory file not found: $Path" }
    $rows = @(Import-Csv -LiteralPath $Path)
    $required = @('VMName', 'OS')
    if ($rows.Count) {
        $cols = @($rows[0].PSObject.Properties.Name)
        foreach ($c in $required) { if ($cols -notcontains $c) { throw "Inventory $Path is missing column '$c'" } }
    }
    $rows = @($rows | Where-Object { "$($_.VMName)".Trim() -and ("$($_.Enabled)".Trim() -match '^(?i:yes|y|true|1|)$') })
    foreach ($r in $rows) { $r.VMName = "$($r.VMName)".Trim() }
    $filter = @(@($VMName) + @($NamesFromFile) | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($filter.Count) {
        $missing = @($filter | Where-Object { $rows.VMName -notcontains $_ })
        if ($missing.Count) { throw "Requested VM(s) not in enabled inventory rows of ${Path}: $($missing -join ', ')" }
        $rows = @($rows | Where-Object { $filter -contains $_.VMName })
    }
    $problems = New-Object System.Collections.ArrayList
    $dupes = @($rows | Group-Object VMName | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if ($dupes.Count) { [void]$problems.Add("Duplicate VMName rows: $($dupes -join ', ')") }
    foreach ($r in $rows) {
        $os = "$($r.OS)".Trim()
        if (@('Windows', 'Linux') -notcontains $os) { [void]$problems.Add("$($r.VMName): OS must be Windows or Linux (got '$($r.OS)')") }
        else { $r.OS = (Get-Culture).TextInfo.ToTitleCase($os.ToLower()) }
        if ($DefaultRoute) {
            # Blank route columns take the common default (same gateway for every VM); a value in the row overrides it.
            foreach ($k in @('RouteNetwork', 'RouteMask', 'RouteGateway')) {
                if ($r.PSObject.Properties.Name -notcontains $k) { $r | Add-Member -NotePropertyName $k -NotePropertyValue '' }
                if (-not "$($r.$k)".Trim() -and $DefaultRoute[$k]) { $r.$k = [string]$DefaultRoute[$k] }
            }
        }
        $net = "$($r.RouteNetwork)".Trim(); $mask = "$($r.RouteMask)".Trim(); $gw = "$($r.RouteGateway)".Trim()
        $anyRoute = ($net -or $mask -or ($gw -and $gw -notlike 'CHANGE_ME*'))
        if ($anyRoute) {
            if (-not (Test-CVIPv4 $net)) { [void]$problems.Add("$($r.VMName): RouteNetwork '$net' is not a valid IPv4 address") }
            if (-not (Test-CVNetmask $mask)) { [void]$problems.Add("$($r.VMName): RouteMask '$mask' is not a valid netmask") }
            if (-not (Test-CVIPv4 $gw)) { [void]$problems.Add("$($r.VMName): RouteGateway '$gw' is not a valid IPv4 address") }
        }
        $prof = "$($r.GuestCredProfile)".Trim()
        if ($prof -and -not (Test-CVProfileName $prof)) { [void]$problems.Add("$($r.VMName): GuestCredProfile '$prof' may only contain letters, digits, _ . -") }
    }
    if ($problems.Count) { throw ("Inventory validation failed:`n  - " + ($problems -join "`n  - ")) }
    return , $rows
}

function Get-CVGuestProfileName {
    param($Row)
    $p = "$($Row.GuestCredProfile)".Trim()
    if ($p) { return $p }
    if ("$($Row.OS)" -eq 'Windows') { return 'win_local' }
    return 'linux_root'
}

# --------------------------------------------------------------------------------- credentials
function Import-CVCredential {
    <# Returns the stored PSCredential or $null when missing / not decryptable by this user+machine. #>
    param([string]$CredDir, [string]$ProfileName)
    if (-not (Test-CVProfileName $ProfileName)) { throw "Invalid credential profile name '$ProfileName'" }
    $file = Join-Path $CredDir "$ProfileName.xml"
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try {
        $c = Import-Clixml -LiteralPath $file -ErrorAction Stop
        if ($c -isnot [System.Management.Automation.PSCredential]) { return $null }
        $null = $c.GetNetworkCredential().Password   # forces DPAPI decryption
        return $c
    } catch { return $null }
}

function Save-CVCredentialFile {
    param([string]$CredDir, [string]$ProfileName, [System.Management.Automation.PSCredential]$Credential)
    if (-not (Test-CVProfileName $ProfileName)) { throw "Invalid credential profile name '$ProfileName'" }
    New-Item -ItemType Directory -Path $CredDir -Force | Out-Null
    $file = Join-Path $CredDir "$ProfileName.xml"
    if (Test-Path -LiteralPath $file) { try { (Get-Item -LiteralPath $file -Force).IsReadOnly = $false } catch { } }
    try { $Credential | Export-Clixml -LiteralPath $file -Force -ErrorAction Stop }
    catch { throw "Cannot save credential file $file ($($_.Exception.Message)). Run as the same Windows user that saved it, or delete that file and run again." }
    # Best effort: restrict the file to the current user (the content is DPAPI-encrypted anyway).
    try {
        if ($IsWindows -or $env:OS -eq 'Windows_NT') {
            $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            & icacls.exe $file /inheritance:r /grant:r "${me}:(F)" 2>&1 | Out-Null
        }
    } catch { }
    return $file
}

function Get-CVCredential {
    <#
      Load a stored credential; if missing/undecryptable and -Prompt, ask once and save it.
      Never writes passwords to logs.
    #>
    param([string]$CredDir, [string]$ProfileName, [string]$Message, [switch]$Prompt, [scriptblock]$Log)
    $c = Import-CVCredential -CredDir $CredDir -ProfileName $ProfileName
    if ($c) { return $c }
    if (Test-Path -LiteralPath (Join-Path $CredDir "$ProfileName.xml")) {
        if ($Log) { & $Log ("Saved credential '{0}' cannot be decrypted by {1} on {2} (DPAPI is per user + machine) - re-enter it." -f $ProfileName, [Environment]::UserName, [Environment]::MachineName) }
    }
    if (-not $Prompt) { return $null }
    $c = Get-Credential -Message "$Message  [profile: $ProfileName]"
    if (-not $c) { throw "No credential supplied for profile '$ProfileName'" }
    $f = Save-CVCredentialFile -CredDir $CredDir -ProfileName $ProfileName -Credential $c
    if ($Log) { & $Log "Credential '$ProfileName' saved to $f (DPAPI, current user only)" }
    return $c
}
