# Test double for PowerCLI: one Linux VM whose "guest" is this machine. Used by tests/LinuxGuest.Tests.ps1 only.
# MOCK_GUEST_USER : the only account the guest accepts     MOCK_ESXI : ok | blocked (file copy through ESXi)
# MOCK_LOG        : every login attempt is appended here
Add-Type -TypeDefinition @'
namespace VMware.Vim {
  public class NamePasswordAuthentication { public string Username; public string Password; public bool InteractiveSession; }
  public class GuestProgramSpec { public string ProgramPath; public string Arguments; public string WorkingDirectory; }
}
'@
function Assert-Login([string]$Via, [string]$User) {
    Add-Content -LiteralPath $env:MOCK_LOG -Value "$Via $User"
    if ($User -cne $env:MOCK_GUEST_USER) { throw 'Failed to authenticate with the guest operating system using the supplied credentials.' }
}
function Invoke-GuestShell([string]$ArgumentLine, [string]$Program = '/bin/sh') {
    $psi = New-Object Diagnostics.ProcessStartInfo $Program, $ArgumentLine
    $p = [Diagnostics.Process]::Start($psi); $p.WaitForExit(); return $p.ExitCode
}
function Set-PowerCLIConfiguration { }
function Connect-VIServer { param($Server, $Credential) [pscustomobject]@{ Name = $Server; Version = '8.0.3'; Build = '1' } }
function Disconnect-VIServer { param($Server, [switch]$Confirm) }
function Get-VM {
    param($Name)
    $guest = [pscustomobject]@{ GuestFamily = 'linuxGuest'; HostName = 'linux01'; GuestFullName = 'Linux'; IpAddress = ''; ToolsRunningStatus = 'guestToolsRunning'; ToolsVersionStatus2 = 'guestToolsUnmanaged' }
    $cfg = [pscustomobject]@{ GuestId = 'rhel9_64Guest'; GuestFullName = 'Linux'; Hardware = [pscustomobject]@{ Device = @() } }
    [pscustomobject]@{
        Name = 'linux01'; Uid = '/VIServer=u@vc.example.local:443/VirtualMachine=vm-1/'; PowerState = 'PoweredOn'
        VMHost = [pscustomobject]@{ Name = $(if ($env:MOCK_ESXI -eq 'blocked') { 'esxi.invalid' } else { '127.0.0.1' }); ConnectionState = 'Connected' }
        ExtensionData = [pscustomobject]@{ MoRef = 'vm-1'; Guest = $guest; Config = $cfg }
    }
}
function Get-VMHostNetworkAdapter { }
function Get-Cluster { }
function Get-Datacenter { }
function Get-NetworkAdapter { }
function Get-HardDisk { if ($env:MOCK_DISK) { [pscustomobject]@{ Name = 'Hard disk 1'; CapacityGB = 10; Persistence = $env:MOCK_DISK; StorageFormat = 'Thin'; DiskType = 'Flat'; Filename = '[ds] a.vmdk'; ExtensionData = [pscustomobject]@{ ControllerKey = 1; UnitNumber = 0; Backing = $null } } } }
function Get-Snapshot { }
function Get-Datastore { }
function Get-AdvancedSetting { }
function Copy-VMGuestFile {
    [CmdletBinding()] param($Source, $Destination, $VM, [switch]$LocalToGuest, [switch]$GuestToLocal, $GuestCredential, [switch]$Force)
    Assert-Login 'tools' $GuestCredential.UserName
    Copy-Item -LiteralPath $Source -Destination $Destination -Force
}
function Invoke-VMScript {
    [CmdletBinding()] param($VM, $ScriptText, $ScriptType, $GuestCredential, $ToolsWaitSecs)
    Assert-Login 'tools' $GuestCredential.UserName
    [pscustomobject]@{ ExitCode = (Invoke-GuestShell "-c `"$ScriptText`""); ScriptOutput = '' }
}
function Get-View {
    [CmdletBinding()] param($Id, $Server)
    if ($Id -eq 'ServiceInstance') { return [pscustomobject]@{ Content = [pscustomobject]@{ GuestOperationsManager = 'gom' } } }
    if ($Id -eq 'gom') { return [pscustomobject]@{ ProcessManager = 'proc'; FileManager = 'file' } }
    $o = [pscustomobject]@{ Exit = 0 }
    if ($Id -eq 'proc') {
        $o | Add-Member ScriptMethod StartProgramInGuest { param($m, $a, $s) Assert-Login 'api' $a.Username; $this.Exit = Invoke-GuestShell $s.Arguments $s.ProgramPath; 42 }
        $o | Add-Member ScriptMethod ListProcessesInGuest { param($m, $a, $p) [pscustomobject]@{ EndTime = (Get-Date); ExitCode = $this.Exit } }
    } else {
        $o | Add-Member ScriptMethod ListFilesInGuest {
            param($m, $a, $dir, $index, $max, $rx)
            $all = @(Get-ChildItem -LiteralPath $dir | ForEach-Object { [pscustomobject]@{ Path = $_.Name } })
            $page = @($all | Select-Object -Skip $index -First $max)
            [pscustomobject]@{ Files = $page; Remaining = [Math]::Max(0, $all.Count - $index - $page.Count) }
        }
        $o | Add-Member ScriptMethod MakeDirectoryInGuest { param($m, $a, $dir, $parents) $null = New-Item -ItemType Directory -Path $dir -Force }
        $o | Add-Member ScriptMethod DeleteFileInGuest { param($m, $a, $f) Remove-Item -LiteralPath $f -Force }
        $o | Add-Member ScriptMethod DeleteDirectoryInGuest { param($m, $a, $dir, $rec) Remove-Item -LiteralPath $dir -Recurse -Force }
    }
    return $o
}
Export-ModuleMember -Function *
