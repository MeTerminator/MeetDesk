# Embedded in the desktop client. Executable paths and arguments are passed as data.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
function Test-MeetDeskLogonTask($registered) {
    $definition = $registered.Definition
    if (!$registered.Enabled -or $definition.Actions.Count -ne 1 -or $definition.Triggers.Count -ne 1) {
        return $false
    }
    $action = $definition.Actions.Item(1)
    $trigger = $definition.Triggers.Item(1)
    return ($trigger.Type -eq 9 -and $trigger.Enabled -and $action.Type -eq 0 -and
        $definition.Principal.LogonType -eq 3 -and $action.Path -eq $env:MEETDESK_STARTUP_EXE -and
        $action.Arguments -cmatch '^(?:"--background"|--background)(?:\s|$)')
}

try {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $scheduler = New-Object -ComObject Schedule.Service
    $scheduler.Connect()
    $folder = $scheduler.GetFolder('\')
    $name = 'MeetDesk Logon ' + $sid
    switch ($env:MEETDESK_STARTUP_OPERATION) {
        'enable' {
            $task = $scheduler.NewTask(0)
            $task.Principal.UserId = $sid
            $task.Principal.LogonType = 3 # Interactive token
            $trigger = $task.Triggers.Create(9) # Logon, with no delay
            $trigger.UserId = $sid
            $action = $task.Actions.Create(0)
            $action.Path = $env:MEETDESK_STARTUP_EXE
            $action.Arguments = $env:MEETDESK_STARTUP_ARGS
            $action.WorkingDirectory = [IO.Path]::GetDirectoryName($action.Path)
            $task.Settings.DisallowStartIfOnBatteries = $false
            $task.Settings.StopIfGoingOnBatteries = $false
            $task.Settings.ExecutionTimeLimit = 'PT0S'
            $task.Settings.Priority = 5 # Normal task priority
            try {
                $registered = $folder.RegisterTaskDefinition($name, $task, 6, $sid, $null, 3)
            } catch {
                if ($_.Exception.HResult -ne -2147024891) { throw } # Access denied
                # Some accounts can write their Run entry but cannot create a logon task.
                try { $null = $folder.GetTask($name) } catch {
                    if ($_.Exception.HResult -eq -2147024894) { exit 2 }
                    throw
                }
                throw
            }
            if (!(Test-MeetDeskLogonTask $registered)) { throw 'Could not verify the MeetDesk logon task.' }
        }
        'query' {
            if (!(Test-MeetDeskLogonTask ($folder.GetTask($name)))) { exit 1 }
        }
        'disable' {
            $folder.DeleteTask($name, 0)
        }
    }
} catch {
    if ($env:MEETDESK_STARTUP_OPERATION -eq 'disable' -and
        $_.Exception.HResult -eq -2147024894) { exit 0 } # Already absent
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
