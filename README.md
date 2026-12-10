# AD Onboarding & Offboarding Automation (PowerShell + AI)

A PowerShell script that takes a CSV of new hires or departures and handles the Active Directory side automatically: creates the account, puts it in the right OU and security group, sets a temporary password that must be changed at first login, and drafts a personalized welcome email with the Claude API. Offboarding disables the account, strips its group memberships, and moves it to a Disabled Users OU. Every action is written to a timestamped audit log.

Built and tested against the domain from [AD Home Lab #1](https://github.com/vincentnoelai/ad-home-lab-1) (Windows Server 2022 DC, `lab.local`) in VMware Workstation.

**Built:** Wed 12/9/2026, ~6:52 PM to 7:18 PM

---

## What it does

| Mode | Steps |
|---|---|
| `Onboard` | Reads each row of the CSV, builds a `first.last` username, creates the AD user with Title and Department filled in, places it in the department's OU, adds it to the department's security group, sets a random complexity-compliant temp password with **must change at next logon**, then calls the Claude API to write a welcome email saved as `WelcomeEmail_<username>.txt`. |
| `Offboard` | Finds each user, removes them from every group, disables the account, and moves it to `OU=Disabled Users`. |
| Both | Logs every action and every error to `ADUserAction_<Mode>_<timestamp>.log`. One bad row gets logged and skipped instead of stopping the whole run. |

Department to OU/group mapping used in the lab:

| CSV `Department` | OU | Security group |
|---|---|---|
| Sales | `OU=Sales Department,DC=lab,DC=local` | Sales |
| IT | `OU=IT Department,DC=lab,DC=local` | IT |
| Helpdesk | `OU=Helpdesk Department,DC=lab,DC=local` | Helpdesk |

## Usage

Run on the domain controller (or any machine with RSAT AD tools) in an elevated PowerShell window:

```powershell
# Optional: enables AI welcome emails. Lives only in this session, never in the script.
$env:ANTHROPIC_API_KEY = "sk-ant-..."

Set-ExecutionPolicy -Scope Process Bypass
.\Manage-ADUser.ps1 -Mode Onboard  -CsvPath .\new_hires.csv
.\Manage-ADUser.ps1 -Mode Offboard -CsvPath .\departures.csv
```

CSV format (see [`samples/`](samples)):

```csv
Name,Title,Department,StartDate
Priya Shah,Help Desk Technician,Helpdesk,2026-12-15
```

If no API key is set, onboarding still works and the script logs that it skipped the email step.

---

## Walkthrough

### 1. Prep the OU structure
The domain already had `Sales`, `IT`, and `Helpdesk` security groups from Lab #1, but only an `IT Department` OU. Created `Sales Department`, `Helpdesk Department`, and `Disabled Users` OUs with `New-ADOrganizationalUnit`, then confirmed them with `Get-ADOrganizationalUnit`.

![OU setup](screenshots/01_ou_setup.png)

### 2. Onboard a new hire
The CSV input is printed first, then the run: account created in the Sales Department OU, added to the Sales group, temp password set, welcome email drafted.

![Onboarding run](screenshots/02_onboard_run.png)

### 3. AI-generated welcome email
Generated from the hire's name, title, and department. Plain text, ready to paste into an email.

![Welcome email](screenshots/03_ai_welcome_email.png)

Full text: [`samples/sample_welcome_email.txt`](samples/sample_welcome_email.txt)

### 4. Audit log
Every run writes a timestamped log. The temp password is **never** written to the log or the console.

![Audit log](screenshots/04_audit_log.png)

### 5. Accounts landed in the right OUs (ADUC)

| Sales Department | Helpdesk Department | IT Department |
|---|---|---|
| ![Sales](screenshots/05_aduc_sales.png) | ![Helpdesk](screenshots/06_aduc_helpdesk.png) | ![IT](screenshots/07_aduc_it.png) |

The IT Department OU also holds the existing users from Lab #1, so the script works alongside accounts that were already there.

### 6. Duplicate account handling
Re-running a CSV for someone who already exists doesn't crash the script or create a second account. The error is caught, logged, and the run continues.

![Duplicate handling](screenshots/08_duplicate_handling.png)

### 7. Offboard a user
Offboarded Jordan Reyes, then verified with `Get-ADUser`: **Enabled = False**, now under `OU=Disabled Users`, and **MemberOf** is empty.

![Offboarding run](screenshots/09_offboard_run.png)

![Disabled Users OU](screenshots/10_aduc_disabled_users.png)

---

## Issues hit along the way

Real problems from the build, each one a normal admin-scripting gotcha:

- **Ran it on the wrong machine first.** `Get-ADDomain` wasn't recognized on the Windows 11 client because the ActiveDirectory module ships on the DC but needs RSAT on a workstation. Switched to the DC.
- **Character encoding broke the script.** The first version had a typographic dash inside a string. Windows PowerShell 5.1 reads a UTF-8 file without a BOM as ANSI, so the dash turned into garbage characters that ended the string early and caused a parse error. Fixed by keeping the script pure ASCII.
- **Single-row CSV showed a blank user count.** In PowerShell 5.1, `Import-Csv` returns a single object instead of an array when there's one row, so `.Count` came back empty. Fixed by wrapping it: `@(Import-Csv ...)`.
- **AI output came back with markdown.** The first welcome emails had `**Subject:**` formatting that looks wrong in a plain text file. Tightened the prompt to require plain text with a `Subject:` line.

## Security choices

- The API key is read from an environment variable and is never stored in the script or the repo.
- Temp passwords are random, always include upper, lower, digit, and symbol characters to pass domain complexity rules, and are never logged.
- Every new account is forced to change its password at first logon.
- Offboarding disables and quarantines accounts instead of deleting them, so access is cut immediately but the account can still be reviewed or restored.

## What I'd add next

- Run it from the Windows 11 client with RSAT instead of on the DC, which is how admins usually work
- A `-WhatIf` dry-run mode to preview changes before touching AD
- A secure way to hand the temp password to the new hire's manager
- Use the `StartDate` column to schedule account enablement for the hire's first day

## Stack

- PowerShell 5.1 + ActiveDirectory module
- Windows Server 2022 (Evaluation) domain controller, `lab.local`
- Claude API (Messages endpoint) via `Invoke-RestMethod`
- VMware Workstation
