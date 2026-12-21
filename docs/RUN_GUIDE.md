# PreCheck + Commvault toolkit v3.0 - run guide

`cvtoolkit\` is your working standalone **CommVault_Agent_Deployment_VMWare_Toolkit_v2**, copied over unchanged
(same scripts, same `settings.json`, same `vm_list.csv`, same `install.xml`). The launcher only collects the vCenter,
credentials and VM selection, then runs `cvtoolkit\Invoke-CVAgentDeploy.ps1 -Mode PreCheck | Install | PostCheck`
exactly as you run it by hand. You can still run the toolkit on its own as before.

## 1. First run on the jump host (Windows PowerShell 5.1, Run as Administrator)
```powershell
cd "<folder where you cloned the repository>"
Set-ExecutionPolicy -Scope Process Bypass -Force
Get-ChildItem . -Recurse | Unblock-File
.\tools\Initialize-LocalConfig.ps1      # first time after cloning: creates settings.json, vm_list.csv, install.xml
& ".\INVOKE PRECHECK SCRIPT.ps1"
```
The menu asks what to run, then the vCenter (first run only, saved afterwards), then which credentials to use.

## 2. What you can run
| Menu | -Mode | Does | Changes VMs? |
|---|---|---|---|
| 1 | `MigrationPrecheck` | 25-point migration precheck | No |
| 2 | `CVPreCheck` | Commvault PreCheck only | No |
| 3 | `DryRun` | 25-point + Commvault PreCheck | No |
| 4 | `CVInstall` | Commvault Install + PostCheck (a read-only safety PreCheck always runs first) | Yes |
| 5 | `CVPreCheckInstall` | Commvault PreCheck, then Install + PostCheck only on VMs that passed | Yes |
| 6 | `Execution` | 25-point + option 5 | Yes |

Anything that changes VMs lists the VMs and routes and waits until you type `EXECUTE`. Anything else cancels.

**Servers that already have Commvault:** never reinstalled, upgraded, downgraded or changed. Every install first runs the
read-only Commvault PreCheck; only VMs where it shows `ExistingAgent` = PASS (no agent) are installed. An existing agent, or a VM
whose state could not be read, is logged as `SKIPPED`: no install, upgrade, hosts entry or service change.
`ForceReinstall=true` in settings.json is refused.

**Static route on servers that already have Commvault (options 4-6):** the PreCheck looks for the EXACT route
`192.0.2.10 mask 255.255.255.255 via 198.51.100.1` (destination + mask + gateway; `DefaultRoute` or the vm_list.csv row).
If that exact route is missing it is added, even when another route to 192.0.2.10 exists via a different gateway.
The EXECUTE screen lists the VM under **ROUTE ONLY** and shows a NOTE when another route exists.
- Windows: `route -p add` without a forced metric, verified in the active and persistent route tables.
- Linux: same persistence as the install path. Linux does not allow two routes to one destination with the same metric, so when
  another route exists the new one gets a higher metric (lower priority) instead of overriding it.
- The other route is never removed or changed. The report shows it with its metric and says which route the OS prefers
  (lowest metric wins), so you can see whether the new route is actually used or only a fallback.
- If Windows refuses the add (for example the gateway is not on a subnet of the VM), the result is `Failed` with the message.
- Nothing else changes on these servers: no install, upgrade, hosts entry, service change or reboot.
Read-only options (1-3) only report `Missing` and change nothing. **No reboot:** nothing in the toolkit reboots a VM and the answer file has
`forceReboot="0"`. On a new install, if Setup reports 3010 (reboot required) it is only logged as WARN; you choose when to reboot.
In option 5/6 a VM is installed only if `ExistingAgent` = PASS and no check FAILED. Proxy ping/DNS/TCP failures are
tolerated when the hosts entry or route is only missing (WARN), because Install adds them.

Examples without the menu:
```powershell
& ".\INVOKE PRECHECK SCRIPT.ps1" -Mode CVPreCheck -VMName TEST-VM01
& ".\INVOKE PRECHECK SCRIPT.ps1" -Mode CVPreCheckInstall -VMName VM1,VM2
& ".\INVOKE PRECHECK SCRIPT.ps1" -Mode CVInstall -VCenter vcenter02.example.local -VMName VM1
```
Without `-VMName` the launcher uses the enabled rows of `cvtoolkit\config\vm_list.csv`.

**Route:** one route is used for every VM: `DefaultRoute` in `cvtoolkit\config\settings.json`
(192.0.2.10 / 255.255.255.255 via 198.51.100.1). Leave `RouteNetwork`, `RouteMask` and `RouteGateway` blank in
`vm_list.csv` and the launcher fills them in. Put a value in a row only if that VM needs a different route.
A new VM therefore only needs `VMName,OS,,,,,,<profile>,Yes`. (If you run `cvtoolkit` on its own, without the launcher, the
route columns must be filled in as before.)
A VM you name must have a row in `vm_list.csv` (OS, route, credential profile), same as the toolkit.

## 3. vCenter
Asked once and remembered for your Windows user in `%LOCALAPPDATA%\PreCheck_Automation\vcenter.txt`
(first run offers the one in `cvtoolkit\config\settings.json`). Next run: press Enter to use it, or type another name.
`-VCenter <name>` uses and remembers another one; `-ChangeVCenter` asks again.
The launcher never writes into `cvtoolkit\config`. The Commvault toolkit gets the vCenter through a copy of settings.json in the
run folder (`cv-settings-this-run.json`).

If the extracted folder is not writable for your account, reports go to `%LOCALAPPDATA%\PreCheck_Automation\Integrated-Reports`,
and the launcher stops before doing anything if `cvtoolkit\output` or `cvtoolkit\creds` cannot be written (run as Administrator).

## 4. Credentials
Stored encrypted in `cvtoolkit\creds\<profile>.xml` (Windows DPAPI: only the same Windows user on the same jump host can read them).
These are the same files the toolkit uses: `vcenter`, `win_local` / `linux_root` (or the profile in `vm_list.csv`), `cvshare` (install).

| Menu | -Credentials | Behaviour |
|---|---|---|
| 1 (Enter) | `Saved` | Use saved ones, ask only for missing ones |
| 2 | `RunOnly` | Ask for different credentials, use them for this run only. Saved ones are not touched (Cancel keeps a saved one) |
| 3 | `Replace` | Ask for new credentials and overwrite the saved ones |

Passwords are never written in scripts, config or logs.

## 5. Reports
**Run-Summary.html** opens automatically when the run finishes (add `-NoOpenReport` to stop that). It lists every VM with
Commvault state, action taken and static route outcome (`Already present`, `Added`, `Missing`, `Conflict - not changed`,
`Failed`, `Not needed`), plus links to all detailed reports. The same data is in `Run-Summary.csv`.
Everything for one run is in `Integrated-Reports\Run-<timestamp>\`:
`Integration-*.log`, `Transcript-*.txt` (send this one if anything fails), `MigrationPrecheck\`, `CV-PreCheck\`, `CV-Install\`, `CV-PostCheck\`
(HTML report, `all_checks.csv`, `summary.csv`, per-VM logs). The toolkit also keeps its own copy under `cvtoolkit\output\`.
Exit code: 0 = OK, 1 = something failed.

## 6. Things kept exactly as in your working toolkit (review if needed)
- `packages\windows\install.xml` still has `@@COMMSERVE@@` and the Storage Accelerator component (ComponentId 54).
  Your reference PDF says to remove ComponentId 54; it was left in because this is the copy you said works.
- `settings.json` CommServe is still `CHANGE_ME` (only used when `RegistrationMode` = `SIMCallWrapper`).
