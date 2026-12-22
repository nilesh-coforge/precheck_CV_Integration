# Runs the whole 25-point precheck against a simulated Linux VM (PowerCLI is mocked, the guest is this machine).
# Needs Linux:  pwsh -c "Invoke-Pester -Path ./tests/LinuxGuest.Tests.ps1 -Output Detailed"

Describe 'Linux guest login' -Skip:(-not $IsLinux) {
    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $script:oldModulePath = $env:PSModulePath; $script:oldTemp = $env:TEMP
        $env:PSModulePath = (Join-Path $PSScriptRoot 'mocks') + [IO.Path]::PathSeparator + $env:PSModulePath
        $env:TEMP = [IO.Path]::GetTempPath()
        $script:listener = $null
        try { $script:listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 443); $script:listener.Start() } catch { $script:listener = $null }

        function Invoke-Precheck {
            param([string]$GuestUser, [string]$Esxi = 'blocked', [hashtable]$Saved = @{ linux_root = 'root' }, [string]$CredProfile = '')
            $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $creds = Join-Path $dir 'creds'; $tmp = Join-Path $dir 'guest-tmp'
            $null = New-Item -ItemType Directory -Path $creds, $tmp -Force
            foreach ($n in @($Saved.Keys) + 'vcenter') {
                $u = 'vcuser'; if ($Saved[$n]) { $u = $Saved[$n] }
                [pscredential]::new($u, (ConvertTo-SecureString 'x' -AsPlainText -Force)) | Export-Clixml (Join-Path $creds "$n.xml")
            }
            $list = Join-Path $dir 'vms.csv'
            [pscustomobject]@{ VMName = 'linux01'; OSType = 'Linux'; GuestCredProfile = $CredProfile } | Export-Csv $list -NoTypeInformation
            $env:MOCK_GUEST_USER = $GuestUser; $env:MOCK_ESXI = $Esxi; $env:MOCK_LOG = Join-Path $dir 'logins.txt'
            $log = & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $repoRoot '25-Point-Precheck.ps1') -VCenter vc.example.local -VMListFile $list -CredentialStore $creds -OutputFolder (Join-Path $dir 'out') -LinuxGuestTemp $tmp -SkipSSH -NoOpenReport 2>&1 | Out-String
            [pscustomobject]@{
                Log = $log; Logins = @(Get-Content $env:MOCK_LOG -ErrorAction SilentlyContinue); LeftBehind = @(Get-ChildItem $tmp)
                Checks = @(Import-Csv (Get-ChildItem (Join-Path $dir 'out') -Filter 'PreCheck-Checks-*.csv').FullName)
                Html = Get-Content -Raw (Get-ChildItem (Join-Path $dir 'out') -Filter '*.html').FullName
            }
        }
    }
    AfterAll {
        if ($script:listener) { $script:listener.Stop() }
        $env:PSModulePath = $script:oldModulePath; $env:TEMP = $script:oldTemp
        Remove-Item Env:MOCK_GUEST_USER, Env:MOCK_ESXI, Env:MOCK_LOG -ErrorAction SilentlyContinue
    }

    It 'collects all 25 checks through the vCenter API when the ESXi host is unreachable' {
        $r = Invoke-Precheck -GuestUser 'root'
        $r.Checks.Count | Should -Be 25 -Because $r.Log
        $r.Checks[0].GuestAccess | Should -Be 'OK (vCenter API)' -Because $r.Log
        ($r.Checks | Where-Object Check -EQ 'Kernel Version').Status | Should -Be 'PASS'
        ($r.Checks | Where-Object Check -EQ 'Pending Reboot').Details | Should -Match 'Uptime : \d'
        $r.LeftBehind | Should -BeNullOrEmpty
    }
    It 'still uses VMware Tools when the ESXi host is reachable' {
        if (-not $script:listener) { Set-ItResult -Skipped -Because 'port 443 cannot be opened here'; return }
        $r = Invoke-Precheck -GuestUser 'root' -Esxi 'ok'
        $r.Checks[0].GuestAccess | Should -Be 'OK (VMware Tools)' -Because $r.Log
        $r.LeftBehind | Should -BeNullOrEmpty
    }
    It 'uses the credential profile named in the VM list' {
        $r = Invoke-Precheck -GuestUser 'appadmin' -Saved @{ linux_root = 'root'; linux_app = 'appadmin' } -CredProfile 'linux_app'
        $r.Checks[0].GuestAccess | Should -Be 'OK (vCenter API)' -Because $r.Log
        ($r.Logins -join ';') | Should -Not -Match 'root'
    }
    It 'logs in as <Expected> when the saved name is <Typed>' -TestCases @(
        @{ Typed = 'EXAMPLE\svc'; Expected = 'svc' }, @{ Typed = '.\svc'; Expected = 'svc' }, @{ Typed = 'svc@example.local'; Expected = 'svc' }, @{ Typed = 'EXAMPLE\svc'; Expected = 'EXAMPLE\svc' }
    ) {
        param($Typed, $Expected)
        $r = Invoke-Precheck -GuestUser $Expected -Saved @{ linux_root = $Typed }
        $r.Checks[0].GuestAccess | Should -Be 'OK (vCenter API)' -Because $r.Log
    }
    It 'reports a rejected password once, with Linux steps to fix it (ESXi <Esxi>)' -TestCases @(@{ Esxi = 'ok' }, @{ Esxi = 'blocked' }) {
        param($Esxi)
        if ($Esxi -eq 'ok' -and -not $script:listener) { Set-ItResult -Skipped -Because 'port 443 cannot be opened here'; return }
        $r = Invoke-Precheck -GuestUser 'someone-else' -Esxi $Esxi
        ($r.Checks | Where-Object Check -EQ 'Access Privileges Check').Status | Should -Be 'FAIL'
        $r.Logins.Count | Should -Be 1 -Because 'repeating a rejected password can lock the account'
        $r.Html | Should -Match 'rejected the user name/password'
        $r.Html | Should -Not -Match 'HOSTNAME\\user'
    }
    Context 'report points' {
        BeforeAll {
            $script:oldPath = $env:PATH
            function Set-GuestCommand([hashtable]$Commands) {
                # commands in this folder win over the real ones inside the simulated guest
                $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path $bin
                foreach ($n in $Commands.Keys) { "#!/bin/sh`n$($Commands[$n])" | Set-Content "$bin/$n"; & chmod +x "$bin/$n" }
                $env:PATH = $bin + ':' + $script:oldPath
            }
        }
        AfterEach { $env:PATH = $script:oldPath }

        It 'point 3 is PASS for a non-root login that could run every other check' {
            Set-GuestCommand @{ id = 'echo 1000'; sudo = 'exit 1'; systemctl = 'exit 0' }
            $c = (Invoke-Precheck -GuestUser 'root').Checks | Where-Object Check -EQ 'Access Privileges Check'
            $c.Status | Should -Be 'PASS'
            $c.Details | Should -Match 'Note : Non-root user'
        }
        It 'point 3 stays WARNING when another check could not be collected' {
            Set-GuestCommand @{ id = 'echo 1000'; sudo = 'exit 1'; systemctl = 'exit 0'; uname = 'exit 0' }
            $c = (Invoke-Precheck -GuestUser 'root').Checks
            ($c | Where-Object Check -EQ 'Kernel Version').Status | Should -Be 'UNVERIFIED'
            ($c | Where-Object Check -EQ 'Access Privileges Check').Status | Should -Be 'WARNING'
        }
        It 'point 8 looks up the hostname and the IP in DNS' {
            Set-GuestCommand @{ ip = 'case "$*" in *get*) echo "8.8.8.8 via 192.0.2.1 src 192.0.2.44";; esac'; dig = 'case "$*" in *-x*192.0.2.44*) echo linux01.example.local.;; *-x*) ;; *) echo 192.0.2.44;; esac' }
            $c = (Invoke-Precheck -GuestUser 'root').Checks | Where-Object Check -EQ 'DNS Resolution'
            $c.Status | Should -Be 'PASS' -Because $c.Details
            $c.Details | Should -Match 'Forward : hostname \S+ -> 192\.0\.2\.44'
            $c.Details | Should -Match 'Reverse : IP 192\.0\.2\.44 -> linux01\.example\.local'
        }
        It 'point 15 is called Disk Details' {
            (Invoke-Precheck -GuestUser 'root').Checks.Check | Should -Contain 'Disk Details'
        }
        It 'groups related checks and numbers them 1 to 25 in that order' {
            $r = Invoke-Precheck -GuestUser 'root'
            ($r.Checks.No -join ',') | Should -Be ((1..25) -join ',')
            ($r.Checks.Check | Select-Object -Unique).Count | Should -Be 25
            @($r.Checks.Group | Select-Object -Unique).Count | Should -Be 6
            $prev = ''; $seen = @(); foreach ($g in $r.Checks.Group) { if ($g -ne $prev) { $seen | Should -Not -Contain $g; $seen += $g; $prev = $g } }
            $r.Html | Should -Match 'Export PDF'
        }
        It 'VM Configuration is INFO even with findings' {
            $c = (Invoke-Precheck -GuestUser 'root').Checks | Where-Object Check -EQ 'VM Configuration'
            $c.Status | Should -Be 'INFO'
            $c.Details | Should -Match 'Note : VMware Tools upgrade'
        }
        It 'disk mode <Mode> is <Status>' -TestCases @(@{ Mode = 'Persistent'; Status = 'PASS' }, @{ Mode = 'IndependentPersistent'; Status = 'WARNING' }, @{ Mode = 'IndependentNonPersistent'; Status = 'FAIL' }) {
            param($Mode, $Status)
            $env:MOCK_DISK = $Mode
            try { ((Invoke-Precheck -GuestUser 'root').Checks | Where-Object Check -EQ 'Disk Mode').Status | Should -Be $Status } finally { Remove-Item Env:MOCK_DISK }
        }
        It 'finds an installed Zabbix package on Debian/Ubuntu' {
            Set-GuestCommand @{ 'dpkg-query' = 'echo "zabbix-agent2 ii "' }
            ((Invoke-Precheck -GuestUser 'root').Checks | Where-Object Check -Like 'Zabbix*').Details | Should -Match 'Installation evidence: zabbix-agent2'
        }
    }
    It 'launcher asks for a missing GuestCredProfile once, saves it and finishes the precheck' {
        $kit = Join-Path $TestDrive 'kit'; $null = New-Item -ItemType Directory -Path $kit
        Get-ChildItem $repoRoot | Where-Object Name -NE 'tests' | Copy-Item -Destination $kit -Recurse
        Copy-Item "$kit/cvtoolkit/config/settings.example.json" "$kit/cvtoolkit/config/settings.json"
        "VMName,OS,GuestCredProfile,Enabled`nlinux01,Linux,Linux_local,Yes" | Set-Content "$kit/cvtoolkit/config/vm_list.csv"
        $env:MOCK_GUEST_USER = 'appadmin'; $env:MOCK_ESXI = 'blocked'; $env:MOCK_LOG = "$kit/logins.txt"
        $run = "function global:Get-Credential { param(`$Message) [pscredential]::new('appadmin', (ConvertTo-SecureString x -AsPlainText -Force)) }; `$env:LOCALAPPDATA = '$kit/state'; & '$kit/INVOKE PRECHECK SCRIPT.ps1' -Mode MigrationPrecheck -VCenter vc.example.local -SkipSSH -NoOpenReport; exit `$LASTEXITCODE"
        $log = & (Get-Process -Id $PID).Path -NoProfile -Command $run 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $log
        "$kit/cvtoolkit/creds/Linux_local.xml" | Should -Exist
        (Import-Csv (Get-ChildItem $kit -Recurse -Filter 'PreCheck-Checks-*.csv').FullName)[0].GuestAccess | Should -Be 'OK (vCenter API)'
    }
}
