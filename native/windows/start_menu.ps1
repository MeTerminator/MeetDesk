$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$shell = New-Object -ComObject Shell.Application
$folder = $shell.NameSpace('shell:AppsFolder')
if ($null -eq $folder) { throw 'AppsFolder unavailable' }
$hash = [Security.Cryptography.SHA256]::Create()
$request = $env:MEETDESK_START_MENU
$apps = foreach ($item in $folder.Items()) {
    $name = [string]$item.Name
    $path = [string]$item.Path
    if (!$name -or !$path) { continue }
    $id = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($path))).Replace('-', '').ToLowerInvariant()
    if ($request -eq 'list') {
        [PSCustomObject]@{ id = $id; name = $name }
    } elseif ($id -ceq $request) {
        $item.InvokeVerb()
        [Console]::Write('{"launched":true}')
        exit 0
    }
}
if ($request -ne 'list') { throw 'App unavailable' }
[Console]::Write((ConvertTo-Json -Depth 3 -Compress -InputObject @{apps = @($apps | Sort-Object name, id)}))
