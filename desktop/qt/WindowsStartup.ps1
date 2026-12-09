# Embedded in the desktop client. Executable paths and arguments are passed as data.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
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
                $null = $folder.RegisterTaskDefinition($name, $task, 6, $sid, $null, 3)
            } catch {
                if ($_.Exception.HResult -ne -2147024891) { throw } # Access denied
                # Some accounts can write their Run entry but cannot create a logon task.
                try { $null = $folder.GetTask($name) } catch {
                    if ($_.Exception.HResult -eq -2147024894) { exit 2 }
                    throw
                }
                throw
            }
        }
        'query' {
            if (!$folder.GetTask($name).Enabled) { exit 1 }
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
