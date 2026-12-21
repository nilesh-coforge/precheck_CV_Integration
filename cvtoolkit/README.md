# Commvault (CV) Agent Toolkit v2 — vCenter-only (no ESXi connection)

Installs and validates the Commvault File System agent on **Windows and Linux VMs on VMware**, using
**only the vCenter API**. The jump host never connects to an ESXi host.

## 1. Why v2
PowerCLI `Invoke-VMScript` / `Copy-VMGuestFile` send the file transfers **directly to the ESXi host**
(`https://<esxi>:443/guestFile...`). If the jump host can't resolve or reach ESXi, you get:
`The requested name is valid, but no data of the requested type was found (iaas01.example.local:443)`.

v2 doesn't use those cmdlets. Every action is a vCenter API call (vSphere *GuestOperationsManager*):

| Need | vCenter API used | How |
|---|---|---|
| Log in to the guest | `StartProgramInGuest` with `NamePasswordAuthentication` | Guest username/password sent through vCenter |
| Run commands / get exit code | `StartProgramInGuest` + `ListProcessesInGuest` | Runs the program and polls until it exits |
| Upload a file | `StartProgramInGuest` | File → base64 → appended in 7 KB chunks → decoded in the guest |
| Download results | `ListFilesInGuest` | A guest helper encodes the file as hex inside empty **file names**; the jump host reads the directory listing |
| Folders / cleanup | `MakeDirectoryInGuest`, `DeleteFileInGuest`, `DeleteDirectoryInGuest` | |

vCenter talks to ESXi internally (vpxa), which already works in your environment.

**Jump host needs:** PowerShell 5.1/7 + VMware PowerCLI, and **TCP 443 to vCenter only**.

## 2. Modes
| Mode | Action | Changes VM? |
|---|---|---|
| `PreCheck` | Guest login, OS, elevation, disk, hosts entry, route, ping, DNS, TCP 8452 to proxy, TCP 445 (Windows), existing agent | No |
| `Install` | Hosts entry, persistent route, package, silent install (answer file), optional SIMCallWrapper registration, post-checks, cleanup | Yes |
| `PostCheck` | Agent registry, services, proxy port | Starts stopped CV services only |

## 3. Prerequisites
- **vCenter account** with: *Virtual machine › Guest operations › Guest operation modifications / program execution / queries* (plus read).
- **VM:** powered on, VMware Tools running (`guestToolsSupportedOld` is fine).
- **Guest account:** Windows = built-in Administrator or domain admin (other local admins are UAC-filtered); Linux = root, or a sudo user with NOPASSWD and `Linux.UseSudo = true`.
- **Guest → proxy** `cvproxy01` (192.0.2.10): TCP **8452**; Windows also TCP **445** to pull `CV_Packages`.
- **Linux package source** (v2 can't push the large package through vCenter):
  - `CIFS` (default): the guest mounts `//cvproxy01/CV_Packages/...` and needs `cifs-utils`.
  - `URL`: the guest downloads a tar.gz with curl/wget (for example, from an IIS/HTTP share).
  - `Staged`: the tar.gz is already copied to `GuestStagingDir` (for example, by WinSCP).

## 4. One-time: answer files (`install.xml`)
1. **Windows:** run `Setup.exe` from `\\cvproxy01\CV_Packages\Commvault_V11_SP42_FSWin\WinX64` → **Create a custom package** → File System Core + File System, gateway `cvproxy01:8452`, client group/policy, registration account, and **record the answer file**. Save it as `packages\windows\install.xml`.
2. **Linux:** run `./cvpkgadd` from the Linux FS package and record the custom-package answer file the same way. Save it as `packages\linux\install.xml`.
3. **Remove the reference server's hostname, client name and IP from each `install.xml`**, otherwise every VM registers as the same client. Alternatively, set `RegistrationMode = SIMCallWrapper`.

## 5. Quick start
```powershell
cd C:\Automation\01-VMware\Prod\CV_Agent_Toolkit_v2
Unblock-File -Path .\*.ps1, .\guest\windows\*.ps1
Set-ExecutionPolicy -Scope Process Bypass

# 1. credentials (once, as the same Windows user that runs the toolkit)
.\Save-CVCredential.ps1 -Name vcenter        # e.g. administrator@vsphere.local
.\Save-CVCredential.ps1 -Name win_local      # Windows guest admin
.\Save-CVCredential.ps1 -Name linux_root     # Linux root
.\Save-CVCredential.ps1 -Name cvshare        # cvproxy01\cv_share_user  (not .\cv_share_user)

# 2. edit config\settings.json and config\vm_list.csv

# 3. run
.\Invoke-CVAgentDeploy.ps1 -Mode PreCheck  -VMName EXAMPLE-VM01 -OpenReport
.\Invoke-CVAgentDeploy.ps1 -Mode Install   -VMName EXAMPLE-VM01
.\Invoke-CVAgentDeploy.ps1 -Mode PostCheck -OpenReport
```
If a credential file is missing or can't be decrypted, the toolkit prompts for it and saves it again.

### vm_list.csv
```csv
VMName,OS,ClientName,ClientHostName,RouteNetwork,RouteMask,RouteGateway,GuestCredProfile,Enabled
EXAMPLE-VM01,Windows,,,192.0.2.10,255.255.255.255,198.51.100.1,win_local,Yes
LINUX-VM-01,Linux,,,192.0.2.10,255.255.255.255,198.51.100.1,linux_root,Yes
```
- `VMName` must match vCenter exactly; `OS` = Windows/Linux.
- Leave the route columns blank (or `CHANGE_ME`) to skip the static route.
- `GuestCredProfile` = any saved credential name, so different VMs can use different accounts.

## 6. Output — `output\<timestamp>_<Mode>\`
- `CV_Agent_<Mode>_Report_<stamp>.html` — interactive report (PASS/WARN/FAIL filters, search, expandable evidence)
- `summary.csv`, `all_checks.csv`, `run.log`
- `<VM>\cv_result.txt`, `<VM>\cv_install.log` (last 64 KB) — pulled from the guest through vCenter

## 7. Troubleshooting
| Check | Meaning / action |
|---|---|
| `GuestLogin` FAIL *InvalidGuestLogin* | Wrong guest username/password — re-save the profile |
| `GuestLogin` FAIL *NoPermission* | vCenter account lacks the Guest operations privileges |
| `GuestOpsReady` FAIL | Restart the VMware Tools service in the guest |
| `Elevation` FAIL | Windows: use built-in Administrator/domain admin. Linux: root or `UseSudo=true` |
| `TcpProxyPort` FAIL | Guest can't reach the proxy on 8452 — route/VRF/firewall |
| `ShareAccess` / `PackageCopy` FAIL | TCP 445 or share credential (`proxy\user` format); Linux: install `cifs-utils` or use URL/Staged |
| `AnswerFile` FAIL | Add `packages\<os>\install.xml` |
| Slow first run | Each upload chunk is one vCenter call (about 1–2 s); expect about 30–60 s of staging per VM |

## 8. Notes and testing status
- Secrets are base64-encoded in a temporary guest file that the guest script deletes on read; the orchestrator deletes it again afterward. While being written, the chunks are briefly visible in the guest process list.
- **Tested:** Linux guest script end to end (precheck/install/postcheck) against a mock package; Linux upload (base64 chunks) and download (file-name encoding) round-trips, including large and binary files.
- **Not executed:** the PowerShell files — no PowerShell/vCenter in the build environment. Only syntax balance was verified. **Pilot on one Windows and one Linux VM first.**
