# Pester 5 tests. Run:  Invoke-Pester -Path .\tests -Output Detailed
# These tests need no vCenter, no PowerCLI and no credentials.

BeforeDiscovery {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    $script:psFiles = @(Get-ChildItem -LiteralPath $repoRoot -Recurse -File -Include *.ps1, *.psd1 |
        Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } |
        ForEach-Object { @{ Name = $_.FullName.Substring($repoRoot.Length + 1); Path = $_.FullName } })
    $script:shFiles = @(Get-ChildItem -LiteralPath $repoRoot -Recurse -File -Filter *.sh |
        ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
}

BeforeAll {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    $cfg = Join-Path $repoRoot 'cvtoolkit/config'
}

Describe 'PowerShell scripts' {
    It '<Name> parses without syntax errors' -TestCases $psFiles {
        param($Name, $Path)
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        $errors | Should -BeNullOrEmpty
    }
}

Describe 'Linux guest scripts' {
    It '<Name> uses LF line endings' -TestCases $shFiles {
        param($Name, $Path)
        [IO.File]::ReadAllText($Path) | Should -Not -Match "`r`n"
    }
    It '<Name> starts with a shebang' -TestCases $shFiles {
        param($Name, $Path)
        (Get-Content -LiteralPath $Path -TotalCount 1) | Should -Match '^#!'
    }
}

Describe 'Example configuration' {
    It 'settings.example.json is valid JSON with the keys the toolkit reads' {
        $s = Get-Content -Raw -LiteralPath (Join-Path $cfg 'settings.example.json') | ConvertFrom-Json
        foreach ($k in 'vCenterServers', 'Proxy', 'DefaultRoute', 'CommServe', 'ClientGroup', 'StoragePolicy', 'Windows', 'Linux', 'Report') {
            $s.PSObject.Properties.Name | Should -Contain $k
        }
        $s.Proxy.Port | Should -BeOfType [long] -Because 'Port must be a number'
    }

    It 'vm_list.example.csv has the expected columns' {
        $header = (Get-Content -LiteralPath (Join-Path $cfg 'vm_list.example.csv') -TotalCount 1).Trim()
        $header | Should -Be 'VMName,OS,ClientName,ClientHostName,RouteNetwork,RouteMask,RouteGateway,GuestCredProfile,Enabled'
    }

    It 'install.example.xml is valid XML and carries placeholders only' {
        $p = Join-Path $repoRoot 'cvtoolkit/packages/windows/install.example.xml'
        $raw = Get-Content -Raw -LiteralPath $p
        { [xml]$raw } | Should -Not -Throw
        $raw | Should -Match '@@COMMSERVE@@'
        ([xml]$raw).CVInstallManager_ClientSetup.ClientAuthentication.userAccountToLogin.password | Should -Match '^CHANGE_ME'
    }
}

Describe 'Repository hygiene' {
    It 'secret scan finds nothing' {
        $scan = Join-Path $repoRoot 'tools/Test-NoSecrets.ps1'
        $shell = (Get-Process -Id $PID).Path
        & $shell -NoProfile -File $scan -Path $repoRoot | Out-Null
        $LASTEXITCODE | Should -Be 0
    }

    It 'real config files are ignored by git' -Skip:(-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Push-Location $repoRoot
        try {
            foreach ($f in 'cvtoolkit/config/settings.json', 'cvtoolkit/config/vm_list.csv', 'cvtoolkit/packages/windows/install.xml', 'cvtoolkit/creds/vcenter.xml') {
                & git check-ignore -q $f
                $LASTEXITCODE | Should -Be 0 -Because "$f must stay local"
            }
        } finally { Pop-Location }
    }
}
