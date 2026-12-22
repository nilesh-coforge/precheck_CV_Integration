# PreCheck + Commvault Agent Toolkit

PowerShell toolkit for VMware environments. From one Windows jump host it:

- runs a **25-point migration precheck** on VMs (read-only), and
- runs a **Commvault File System agent precheck, install and post-check** on Windows and Linux VMs, using only the
  vCenter guest-operations API (the jump host never connects to ESXi).

Current version: **3.0.6** (see [CHANGELOG.md](CHANGELOG.md)).

## Safety rules built in
- Every mode that changes a VM lists the VMs and routes and waits until you type `EXECUTE`.
- VMs that already have a Commvault agent are never reinstalled, upgraded or downgraded. Only the missing static route
  is added to them.
- Nothing in the toolkit reboots a VM (`forceReboot="0"`, a 3010 exit code is only logged).
- Guest helper files are removed after each run.

## Requirements
- Windows PowerShell 5.1 (or PowerShell 7), run as Administrator on the jump host
- VMware PowerCLI
- TCP 443 from the jump host to vCenter
- A guest account per OS (domain account with local admin for Windows, root or sudo user for Linux)

## Quick start
```powershell
git clone <repo-url> PreCheck_Automation
cd PreCheck_Automation
Set-ExecutionPolicy -Scope Process Bypass -Force
Get-ChildItem . -Recurse | Unblock-File

# 1. create your local config files from the templates (they are git-ignored)
.\tools\Initialize-LocalConfig.ps1
# 2. edit cvtoolkit\config\settings.json, vm_list.csv and cvtoolkit\packages\windows\install.xml
#    (see docs\CONFIGURATION.md)
# 3. run the menu
& ".\INVOKE PRECHECK SCRIPT.ps1"
```

| Menu | `-Mode` | Does | Changes VMs? |
|---|---|---|---|
| 1 | `MigrationPrecheck` | 25-point migration precheck | No |
| 2 | `CVPreCheck` | Commvault PreCheck only | No |
| 3 | `DryRun` | 25-point + Commvault PreCheck | No |
| 4 | `CVInstall` | Commvault Install + PostCheck (read-only PreCheck runs first) | Yes |
| 5 | `CVPreCheckInstall` | PreCheck, then Install + PostCheck where it passed | Yes |
| 6 | `Execution` | 25-point + option 5 | Yes |

Full instructions: [docs/RUN_GUIDE.md](docs/RUN_GUIDE.md). Toolkit internals: [cvtoolkit/README.md](cvtoolkit/README.md).

## Repository layout
```
INVOKE PRECHECK SCRIPT.ps1     launcher (menu, vCenter, credentials, EXECUTE confirmation, run summary)
25-Point-Precheck.ps1          25-point VMware migration precheck
lib/Launcher.Common.ps1        launcher helpers (credential store, validation)
cvtoolkit/                     Commvault agent toolkit (vCenter-only transport)
  Invoke-CVAgentDeploy.ps1       PreCheck | Install | PostCheck | RouteFix
  Save-CVCredential.ps1          save DPAPI credentials
  config/*.example.*             templates for settings.json and vm_list.csv
  packages/windows/install.example.xml   template for the Commvault answer file
  guest/windows, guest/linux     scripts uploaded to and run inside the guest
  creds/, output/                local only (git-ignored)
tools/                         Initialize-LocalConfig.ps1, Test-NoSecrets.ps1
tests/                         Pester tests (no vCenter needed)
docs/                          run guide, configuration, push steps
```
The layout is kept exactly as the scripts expect it (relative paths), so do not move the script folders.

## What is never committed
`settings.json`, `vm_list.csv`, `install.xml`, everything in `cvtoolkit/creds` and `cvtoolkit/output`, run reports and
logs are in `.gitignore`. Before every push run:
```powershell
.\tools\Test-NoSecrets.ps1
```
It fails on private IP addresses, password values, credential files and any word you list in a local
`.secret-denylist.txt` (git-ignored, one word per line: put your real host names, domains and account names there).

## Development
```powershell
Invoke-ScriptAnalyzer -Path . -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
Invoke-Pester -Path .\tests -Output Detailed
```
GitHub Actions runs the secret scan, PSScriptAnalyzer, Pester and a Windows PowerShell 5.1 parse check on every push
and pull request (`.github/workflows/ci.yml`).

## License
Internal use only. No license has been chosen yet; do not publish this repository.
