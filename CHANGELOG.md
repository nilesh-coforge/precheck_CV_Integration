# Changelog

All notable changes to this toolkit. Newest first. Versions refer to the launcher (`INVOKE PRECHECK SCRIPT.ps1`).

## [3.0.8] - report layout, filters and PDF
- Related checks are grouped under headings (server and access, vCenter and VM configuration, storage, network, agents, guest OS
  state) and numbered 1-25 in that order. The checks CSV has a new `Group` column.
- Filter bar with checkbox dropdowns for VMs (with search) and check status, and a switch between per-VM and consolidated view.
- Export PDF prints only the VMs and checks that are shown (choose "Save as PDF"). Works offline.
- "VM Configuration" (was "VM Space & Configuration") is always INFO; low datastore space or old VMware Tools are notes only.
- An independent persistent disk is WARNING. Independent non-persistent and physical RDM stay FAIL.
- "Access Privileges Check" heading shortened.
- Ubuntu/Debian: installed Zabbix and RiverMeadow packages were never detected. Fixed. Netplan routes now show their gateway.

## [3.0.7] - report changes
- Point 3 (access privileges) is PASS when the guest login works and every other check could be run. The privilege level is still
  shown as a note. It stays WARNING/FAIL when a check could not be collected.
- Point 8 (DNS): forward lookup by hostname and reverse lookup by IP. On Linux the real DNS servers are asked directly. Before,
  Ubuntu answered from its own hosts file (127.0.1.1), which gave a false mismatch warning and could hide missing DNS records.
- Point 15 is now called "Disk Details".

## [3.0.6] - first run with a new credential
- The launcher stopped with "Cannot evaluate parameter 'LiteralPath'" right after a missing (or undecryptable) credential was
  entered and saved, so the first run on a new machine, Windows user or `GuestCredProfile` ended before any check. Fixed.

## [3.0.5] - 25-point precheck on Linux VMs
- Guest login: the 25-point precheck now uses the `GuestCredProfile` of each VM from `vm_list.csv`. Before, every Linux VM
  used the saved `linux_root` account, so VMs with their own account failed with a guest login error.
- Linux VMs are checked through the vCenter API only when the jump host cannot reach the ESXi host on 443 or the file copy
  fails (same technique as the Commvault toolkit). Before, all guest checks were UNVERIFIED unless Posh-SSH was installed.
- `DOMAIN\user`, `HOST\user`, `.\user` and `user@domain` are also tried as plain `user` on Linux.
- A rejected password is not repeated through the vCenter API, and the report shows Linux steps to fix it.
  In menu mode the precheck asks once per VM for another account.
- Option 6 no longer stops when the Linux (or Windows) answer file is missing: those VMs are checked, only the install is skipped.
- Tests: the whole precheck runs against a simulated Linux VM (`tests/LinuxGuest.Tests.ps1`, new Ubuntu CI job).

## [Unreleased] - repository preparation
- First version kept in Git. Script behaviour is the same as v3.0.4.
- Environment data removed from the code and docs: host names, domains, IP addresses, account names, customer and
  company names are replaced by placeholders (`example.local`, `192.0.2.x` / `198.51.100.x` documentation addresses,
  `CHANGE_ME_*`). The answer-file password value is removed.
- Real configuration is no longer in the repo: `settings.json`, `vm_list.csv` and `install.xml` ship as `*.example.*`
  templates and are listed in `.gitignore`. `tools/Initialize-LocalConfig.ps1` creates the local copies.
- Duplicate `cvtoolkit/guest/windows/install.xml` dropped (the toolkit uploads `packages/windows/install.xml` to the guest).
- Added: `README.md`, `docs/CONFIGURATION.md`, `docs/PUSH_TO_GITHUB.md`, `.gitignore`, `.gitattributes`
  (keeps `*.sh` as LF), `tools/Test-NoSecrets.ps1`, Pester tests in `tests/`, PSScriptAnalyzer settings and a GitHub Actions workflow.
- Run guide moved to `docs/RUN_GUIDE.md`.

## [3.0.4] - exact route
- Route check matches destination + mask + gateway. The exact route is added when missing, even if another route to the same
  destination exists via another gateway (that route is never touched). No forced metric on Windows; on Linux a higher metric is
  required to coexist. Report/log show the other route, its metric and which one the OS prefers. EXECUTE screen shows a NOTE.

## [3.0.3] - route-only fix + auto-open report
- VMs that already have Commvault: if the static route is missing, options 4-6 add ONLY that route (new toolkit mode `RouteFix`
  in Invoke-CVAgentDeploy.ps1 and both guest scripts). Windows: `route -p add`, verified in active + persistent tables. Linux: same
  persistence as the install path. Never removes/changes a route.
  No install, upgrade, hosts, service or reboot change. Listed separately on the EXECUTE screen.
- Route outcome per VM in the log and in the new Run-Summary.html / Run-Summary.csv.
- Run-Summary.html opens automatically at the end (`-NoOpenReport` to disable; path printed if it cannot open).

## [3.0.2] - production safety
- Install (option 4 too) always runs the read-only Commvault PreCheck first and installs only where ExistingAgent=PASS.
  Existing agent or unknown state = SKIPPED with a clear log line; the toolkit is not even started on those VMs for Install/PostCheck.

## [3.0.1] - fix for "Access to the path ...settings.json.bak is denied"
- The launcher no longer writes `cvtoolkit\config\settings.json` or a `.bak`. The vCenter is remembered per Windows user in
  `%LOCALAPPDATA%\PreCheck_Automation\vcenter.txt` (failure to save only warns) and passed to the toolkit through a per-run settings copy.
- Option 1 (migration precheck only) touches nothing in `cvtoolkit`.
- If the extracted folder is not writable, reports go to `%LOCALAPPDATA%`; unwritable `cvtoolkit\output` / `creds` stop the run early with a clear message.
- Saving a credential clears a read-only flag first and gives a clear message if the file belongs to another user.

## [3.0.0] - integrated launcher
- `cvtoolkit\` is the standalone Commvault toolkit, unchanged.
- New `INVOKE PRECHECK SCRIPT.ps1` v3.0 with a menu: precheck only, install only, precheck then install, plus 25-point combos.
- vCenter asked once and saved; saved / run-only / replace credentials; EXECUTE confirmation before any change.
- One route for all VMs: `DefaultRoute` in settings.json fills blank route columns in vm_list.csv; a row value overrides it.
- One run folder with log, transcript and all reports; exit code 0/1.
- `25-Point-Precheck.ps1` v4.6: exit codes, several vCenters, saved credentials, per-VM route.
