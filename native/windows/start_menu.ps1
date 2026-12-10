$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$shell = New-Object -ComObject Shell.Application
$folder = $shell.NameSpace('shell:AppsFolder')
if ($null -eq $folder) { throw 'AppsFolder unavailable' }
$hash = [Security.Cryptography.SHA256]::Create()
$request = $env:MEETDESK_START_MENU
# AppsFolder exposes executable paths for desktop apps and shell IDs for packaged apps.
# Keep the directory usable if an icon is unavailable or slow to read.
$iconBudget = 768KB
if ($request -eq 'list') {
    try { Add-Type -AssemblyName System.Drawing } catch { $iconBudget = 0 }
    $iconTime = [Diagnostics.Stopwatch]::StartNew()
}
function Get-AppIcon($item, $path) {
    if ($path -notmatch '^[A-Za-z]:\\.*\.exe$') {
        $path = [string]$item.ExtendedProperty('System.Link.TargetParsingPath')
    }
    if ($path -notmatch '^[A-Za-z]:\\.*\.exe$') { return }
    $icon = $bitmap = $thumb = $stream = $null
    try {
        $icon = [Drawing.Icon]::ExtractAssociatedIcon($path)
        if (!$icon) { return }
        $bitmap = $icon.ToBitmap()
        $thumb = [Drawing.Bitmap]::new($bitmap, 32, 32)
        $stream = [IO.MemoryStream]::new()
        $thumb.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
        return [Convert]::ToBase64String($stream.ToArray())
    } finally {
        foreach ($resource in @($stream, $thumb, $bitmap, $icon)) {
            if ($resource) { $resource.Dispose() }
        }
    }
}
$apps = foreach ($item in $folder.Items()) {
    $name = [string]$item.Name
    $path = [string]$item.Path
    if (!$name -or !$path) { continue }
    $id = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($path))).Replace('-', '').ToLowerInvariant()
    if ($request -eq 'list') {
        $app = @{ id = $id; name = $name }
        if ($iconBudget -gt 0 -and $iconTime.Elapsed.TotalSeconds -lt 5) {
            try {
                $png = Get-AppIcon $item $path
                if ($png -and $png.Length -le $iconBudget) {
                    $app.icon = $png
                    $iconBudget -= $png.Length
                }
            } catch { }
        }
        [PSCustomObject]$app
    } elseif ($id -ceq $request) {
        $item.InvokeVerb()
        [Console]::Write('{"launched":true}')
        exit 0
    }
}
if ($request -ne 'list') { throw 'App unavailable' }
[Console]::Write((ConvertTo-Json -Depth 3 -Compress -InputObject @{apps = @($apps | Sort-Object name, id)}))
