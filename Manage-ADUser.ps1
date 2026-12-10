<#
.SYNOPSIS
    Bulk AD user onboarding/offboarding automation, with AI-generated welcome emails.

.DESCRIPTION
    Reads a CSV of users and either provisions (onboard) or deprovisions (offboard) them
    in Active Directory, based on -Mode. Onboarding sets the right OU/group by department,
    generates a temp password, forces a reset at next logon, and calls the Claude API to
    draft a welcome email from the person's name/title/department. Offboarding disables the
    account, strips group membership, and moves it to the Disabled Users OU. Every action is
    logged to a timestamped log file.

.PARAMETER Mode
    "Onboard" or "Offboard"

.PARAMETER CsvPath
    Path to the input CSV. Expected columns: Name,Title,Department,StartDate
    Name format: "First Last"

.EXAMPLE
    .\Manage-ADUser.ps1 -Mode Onboard -CsvPath .\new_hires.csv
    .\Manage-ADUser.ps1 -Mode Offboard -CsvPath .\departures.csv

.NOTES
    Requires the ActiveDirectory PowerShell module (RSAT) and an AD environment matching
    the $DeptMap OU/group assignments below - edit $DeptMap to match your lab's actual
    OU and group names before running.

    Set your Claude API key as an environment variable before running onboarding:
        $env:ANTHROPIC_API_KEY = "sk-ant-..."
    If it's not set, the script skips email generation and logs a note instead of failing.
#>

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Onboard", "Offboard")]
    [string]$Mode,

    [Parameter(Mandatory = $true)]
    [string]$CsvPath
)

Import-Module ActiveDirectory

# ---- Config: edit these to match your lab's actual AD structure ----
$DomainBase   = "DC=lab,DC=local"          # change to your lab's actual domain components
$DisabledOU   = "OU=Disabled Users,$DomainBase"

$DeptMap = @{
    "Sales"     = @{ OU = "OU=Sales Department,$DomainBase";     Group = "Sales" }
    "IT"        = @{ OU = "OU=IT Department,$DomainBase";        Group = "IT" }
    "Helpdesk"  = @{ OU = "OU=Helpdesk Department,$DomainBase";  Group = "Helpdesk" }
}
# ----------------------------------------------------------------------

$LogFile = "ADUserAction_{0}_{1}.log" -f $Mode, (Get-Date -Format "yyyyMMdd_HHmmss")

function Write-Log {
    param([string]$Message)
    $line = "{0} - {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    Add-Content -Path $LogFile -Value $line
    Write-Host $line
}

function New-TempPassword {
    # Temp password that always meets AD complexity: at least one upper, lower, digit, and symbol
    $upper  = "ABCDEFGHJKMNPQRSTUVWXYZ"
    $lower  = "abcdefghijkmnpqrstuvwxyz"
    $digits = "23456789"
    $symbol = '!@#%*?'
    $all    = $upper + $lower + $digits + $symbol

    $pw = @(
        $upper[(Get-Random -Maximum $upper.Length)]
        $lower[(Get-Random -Maximum $lower.Length)]
        $digits[(Get-Random -Maximum $digits.Length)]
        $symbol[(Get-Random -Maximum $symbol.Length)]
    )
    $pw += (1..10) | ForEach-Object { $all[(Get-Random -Maximum $all.Length)] }

    # Shuffle so the guaranteed characters aren't always in the same spots
    -join ($pw | Sort-Object { Get-Random })
}

function Get-WelcomeEmailFromAI {
    param(
        [string]$FirstName,
        [string]$LastName,
        [string]$Title,
        [string]$Department
    )

    $apiKey = $env:ANTHROPIC_API_KEY
    if (-not $apiKey) {
        Write-Log "No ANTHROPIC_API_KEY set - skipping AI welcome email generation."
        return "[AI email generation skipped - no API key set]"
    }

    $prompt = "Write a short, friendly internal IT welcome email (under 120 words) for a new " +
              "hire. Name: $FirstName $LastName. Title: $Title. Department: $Department. " +
              "Mention their account is ready, they'll be prompted to set a new password at " +
              "first login, and to contact the IT Helpdesk with any issues. Sign it from 'IT Helpdesk'. " +
              "Plain text only, no markdown or asterisks. Start with a line 'Subject: ...' then a blank line, then the body."

    $body = @{
        model      = "claude-sonnet-5-5"
        max_tokens = 300
        messages   = @(@{ role = "user"; content = $prompt })
    } | ConvertTo-Json -Depth 5

    try {
        $response = Invoke-RestMethod -Uri "https://api.anthropic.com/v1/messages" `
            -Method Post `
            -Headers @{
                "x-api-key"         = $apiKey
                "anthropic-version" = "2023-06-01"
                "content-type"      = "application/json"
            } `
            -Body $body

        return $response.content[0].text
    }
    catch {
        Write-Log "AI email generation failed: $($_.Exception.Message)"
        return "[AI email generation failed - see log]"
    }
}

function Invoke-Onboard {
    param($User)

    $nameParts = $User.Name.Trim() -split '\s+', 2
    $first = $nameParts[0]
    $last  = if ($nameParts.Count -gt 1) { $nameParts[1] } else { "" }
    $sam   = ("{0}.{1}" -f $first, $last).ToLower() -replace '[^a-z0-9.]', ''

    $dept = $User.Department.Trim()
    if (-not $DeptMap.ContainsKey($dept)) {
        Write-Log "SKIP: $($User.Name) - unknown department '$dept', no OU/group mapping."
        return
    }

    $ouPath = $DeptMap[$dept].OU
    $group  = $DeptMap[$dept].Group
    $tempPw = New-TempPassword
    $securePw = ConvertTo-SecureString $tempPw -AsPlainText -Force

    try {
        New-ADUser -Name $User.Name `
            -SamAccountName $sam `
            -GivenName $first `
            -Surname $last `
            -DisplayName $User.Name `
            -Title $User.Title `
            -Department $dept `
            -Path $ouPath `
            -AccountPassword $securePw `
            -Enabled $true `
            -ChangePasswordAtLogon $true `
            -ErrorAction Stop

        Add-ADGroupMember -Identity $group -Members $sam -ErrorAction Stop

        Write-Log "CREATED: $($User.Name) ($sam) -> OU '$ouPath', group '$group', temp pw set, must-change-at-logon."

        $email = Get-WelcomeEmailFromAI -FirstName $first -LastName $last -Title $User.Title -Department $dept
        $emailFile = "WelcomeEmail_$sam.txt"
        Set-Content -Path $emailFile -Value $email
        Write-Log "Welcome email drafted -> $emailFile"
    }
    catch {
        Write-Log "ERROR creating $($User.Name): $($_.Exception.Message)"
    }
}

function Invoke-Offboard {
    param($User)

    $nameParts = $User.Name.Trim() -split '\s+', 2
    $first = $nameParts[0]
    $last  = if ($nameParts.Count -gt 1) { $nameParts[1] } else { "" }
    $sam   = ("{0}.{1}" -f $first, $last).ToLower() -replace '[^a-z0-9.]', ''

    try {
        $adUser = Get-ADUser -Identity $sam -Properties MemberOf -ErrorAction Stop

        foreach ($groupDN in $adUser.MemberOf) {
            Remove-ADGroupMember -Identity $groupDN -Members $sam -Confirm:$false -ErrorAction SilentlyContinue
        }

        Disable-ADAccount -Identity $sam -ErrorAction Stop
        Move-ADObject -Identity $adUser.DistinguishedName -TargetPath $DisabledOU -ErrorAction Stop

        Write-Log "DISABLED: $($User.Name) ($sam) -> groups stripped, account disabled, moved to '$DisabledOU'."
    }
    catch {
        Write-Log "ERROR offboarding $($User.Name): $($_.Exception.Message)"
    }
}

# ---- Main ----
if (-not (Test-Path $CsvPath)) {
    Write-Error "CSV not found: $CsvPath"
    exit 1
}

$users = @(Import-Csv -Path $CsvPath)  # @() forces an array so .Count works even with one row
Write-Log "Starting $Mode run on $($users.Count) user(s) from $CsvPath"

foreach ($u in $users) {
    if ($Mode -eq "Onboard") {
        Invoke-Onboard -User $u
    }
    else {
        Invoke-Offboard -User $u
    }
}

Write-Log "$Mode run complete."
