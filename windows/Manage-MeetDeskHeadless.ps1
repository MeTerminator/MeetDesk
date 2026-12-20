#Requires -Version 5.1
#Requires -RunAsAdministrator
# Run from the deployed directory. Login/logout belong to the Windows account
# that will run the host. This script manages only its Task Scheduler entry.
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Install', 'Start', 'Stop', 'Status', 'Uninstall')]
    [string]$Action,
    [string]$User
)

$ErrorActionPreference = 'Stop'
$name = 'MeetDesk Headless'
$exe = Join-Path $PSScriptRoot 'meetdesk-headless.exe'
$task = Get-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction SilentlyContinue
if ($task) {
    if ($task.Actions.Count -ne 1 -or $task.Actions[0].Execute -ne $exe -or
        $task.Actions[0].Arguments -ne 'run') {
        throw "A different task named '$name' already exists. Check its installation directory."
    }
} elseif ($Action -ne 'Install') {
    if ($Action -eq 'Uninstall') { return }
    throw "'$name' is not installed."
}

switch ($Action) {
    'Install' {
        if (!$User) { throw 'Use -User COMPUTER\username for the account that ran meetdesk-headless login.' }
        if ($User.StartsWith('.\')) { $User = "$env:COMPUTERNAME\$($User.Substring(2))" }
        $sid = [Security.Principal.NTAccount]::new($User).Translate([Security.Principal.SecurityIdentifier])
        if (!$sid.AccountDomainSid) { throw 'Specify a regular Windows account with a password.' }
        if ($task.State -eq 'Running') { throw "Stop '$name' before reinstalling." }
        foreach ($file in @($exe, (Join-Path $PSScriptRoot 'meetdesk-native.exe'))) {
            if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing $file" }
        }
        $launch = New-ScheduledTaskAction -Execute $exe -Argument 'run' -WorkingDirectory $PSScriptRoot
        $trigger = New-ScheduledTaskTrigger -AtStartup
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartInterval (New-TimeSpan -Minutes 1) `
            -RestartCount 999 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

        # Password logon loads the user's DPAPI profile before interactive logon.
        # Prompt in the terminal and hand the password only to Task Scheduler.
        $password = Read-Host "Windows password for $User (stored by Task Scheduler)" -AsSecureString
        try {
            if (!$password.Length) { throw 'A Windows password is required.' }
            $credential = [PSCredential]::new($User, $password)
            Register-ScheduledTask -TaskName $name -TaskPath '\' -User $User -RunLevel Limited `
                -Password $credential.GetNetworkCredential().Password -Action $launch `
                -Trigger $trigger -Settings $settings -Force `
                -Description 'MeetDesk account access to files, remote terminal and port forwarding.' | Out-Null
        } finally {
            $password.Dispose()
        }
        Start-ScheduledTask -TaskPath '\' -TaskName $name
    }
    'Start' {
        Enable-ScheduledTask -InputObject $task | Out-Null
        Start-ScheduledTask -InputObject $task
    }
    'Stop' {
        Disable-ScheduledTask -InputObject $task | Out-Null
        Stop-ScheduledTask -InputObject $task
    }
    'Uninstall' {
        Disable-ScheduledTask -InputObject $task | Out-Null
        Stop-ScheduledTask -InputObject $task
        Unregister-ScheduledTask -InputObject $task -Confirm:$false
        Write-Output 'Task removed. To remove saved login data, run meetdesk-headless logout as the host user.'
        return
    }
}

$task = Get-ScheduledTask -TaskPath '\' -TaskName $name
$info = Get-ScheduledTaskInfo -InputObject $task
[pscustomobject]@{
    TaskName = $task.TaskName
    State = $task.State
    User = $task.Principal.UserId
    LastRunTime = $info.LastRunTime
    LastTaskResult = $info.LastTaskResult
}
