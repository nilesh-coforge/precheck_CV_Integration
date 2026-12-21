# Push this repository to a private GitHub repository

## 1. Create the repository (GitHub web)
1. Open your organization on GitHub, **Repositories > New repository**.
2. Owner: your organization. Name: e.g. `precheck-commvault-toolkit`.
3. Visibility: **Private**.
4. Leave "Add a README", ".gitignore" and "license" **unchecked** (this folder already has them).

## 2. Push from your machine (Git for Windows)
```powershell
cd "<folder where you extracted precheck-commvault-toolkit>"

# optional but recommended: add your real names so the scan catches them
notepad .secret-denylist.txt

.\tools\Test-NoSecrets.ps1            # must say "Secret scan passed"

git init -b main
git add .
git status                            # check: no settings.json, vm_list.csv, install.xml, creds\*.xml
git commit -m "Initial import of PreCheck + Commvault toolkit v3.0.4"
git remote add origin https://github.com/<your-org>/precheck-commvault-toolkit.git
git push -u origin main
```
If the folder already contains a `.git` folder (from the zip), skip `git init` and only add the remote and push.

## 3. After the first push (GitHub web, repository Settings)
- **Actions**: the CI workflow runs on the push. Check the Actions tab is green.
- **Branches**: add a rule (or ruleset) for `main`: require a pull request and require the `checks` status check.
- **Security**: turn on secret scanning and push protection if your organization plan offers it.
- **Collaborators and teams**: give access only to the people who run the toolkit.

## 4. Use it on the jump host
```powershell
git clone https://github.com/<your-org>/precheck-commvault-toolkit.git PreCheck_Automation
cd PreCheck_Automation
.\tools\Initialize-LocalConfig.ps1
# copy in your real settings.json, vm_list.csv and install.xml (or edit the new ones)
```
Your saved credentials (`cvtoolkit\creds`) and the remembered vCenter (`%LOCALAPPDATA%\PreCheck_Automation`) stay on the
jump host and are never pushed.

## Never do
- Never `git add -f` a file that `.gitignore` excludes.
- Never commit an old zip of the toolkit: older zips contain real names, IP addresses and an answer-file password.
- If a secret is ever pushed, change that password first. Removing it from Git history alone is not enough.
