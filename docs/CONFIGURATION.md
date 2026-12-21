# Configuration

The repository contains templates only. Real values live in local files that git ignores.

```powershell
.\tools\Initialize-LocalConfig.ps1     # creates the three local files below if they do not exist
```

| Local file (git-ignored) | Template in the repo |
|---|---|
| `cvtoolkit\config\settings.json` | `cvtoolkit\config\settings.example.json` |
| `cvtoolkit\config\vm_list.csv` | `cvtoolkit\config\vm_list.example.csv` |
| `cvtoolkit\packages\windows\install.xml` | `cvtoolkit\packages\windows\install.example.xml` |
| `cvtoolkit\packages\linux\install.xml` | none yet: record it from the Linux package (see `cvtoolkit\README.md` section 4) |
| `cvtoolkit\creds\*.xml` | created by the launcher or `Save-CVCredential.ps1` (DPAPI, same Windows user + machine only) |

## settings.json - values to replace
| Key | Template value | Put here |
|---|---|---|
| `vCenterServers` | `vcenter01.example.local` | your vCenter FQDN(s); the launcher can also ask and remember it |
| `Proxy.Name` / `Proxy.IP` / `Proxy.Port` | `cvproxy01` / `192.0.2.10` / `8452` | Commvault proxy / network gateway |
| `DefaultRoute.Network` / `Mask` / `Gateway` | `192.0.2.10` / `255.255.255.255` / `198.51.100.1` | static route every VM needs to reach the proxy |
| `CommServe.ClientName` / `HostName` | `CHANGE_ME_...` | CommServe client and host name |
| `ClientGroup` | `CHANGE_ME_ClientGroup` | Commvault client group |
| `StoragePolicy` | `CHANGE_ME_StoragePolicy` | storage policy |
| `Windows.PackageUNC` | `\\cvproxy01\CV_Packages\...` | UNC path of the Windows FS package |
| `Linux.CifsShare` | `//cvproxy01/CV_Packages/...` | share of the Linux FS package |
| `Report.Brand` / `PreparedBy` | `YourCompany` / `Your Name` | shown in the HTML report |

## install.xml - values to replace
The template is the recorded Windows answer file with environment values removed.
- `networkGateway="cvproxy01:8452"` and `proxyInfo hostName="cvproxy01"`: your proxy.
- `@@COMMSERVE@@`: leave as is. The toolkit fills it from `settings.json` at run time.
- `userAccountToLogin password="CHANGE_ME_ENCRYPTED_PASSWORD" userName="cv_register_user"`: the encrypted
  password and user name exactly as the Commvault custom-package recorder wrote them.
- `storagePolicyName`, `clientGroupName`: same values as in settings.json.

## Placeholders used in the repository
| Placeholder | Meaning |
|---|---|
| `*.example.local` | host names / domain |
| `192.0.2.10` | Commvault proxy IP (documentation range, RFC 5737) |
| `198.51.100.x`, `203.0.113.x` | gateways / VM addresses in examples (documentation ranges) |
| `cv_share_user` | account for the package share |
| `cv_register_user` | Commvault registration account |
| `EXAMPLE-VM01`, `TEST-VM01` | VM names in examples |
| `Customer` | default `-Customer` label in reports (override with `-Customer <name>`) |

## Keep real names out of commits
Create `.secret-denylist.txt` in the repo root (it is git-ignored) with one word per line: your real vCenter names,
domain, proxy name, account names and company name. `tools\Test-NoSecrets.ps1` then fails if any of them appears in a
file that would be committed.
