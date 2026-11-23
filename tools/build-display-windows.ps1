param([ValidateSet("x64","ARM64")][string]$Platform = "x64")
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $root ".build/display-driver/$Platform"
$project = Join-Path $root "native/windows/MeetDeskDisplay/MeetDeskDisplay.vcxproj"
& msbuild $project /t:Build /p:Configuration=Release "/p:Platform=$Platform" "/p:OutDir=$out/" "/p:IntDir=$out/obj/" /p:SignMode=Off
if ($LASTEXITCODE -ne 0) { throw "MeetDesk display driver build failed" }
Write-Output "Submit the driver package in $out for Windows hardware signing. Stage the signed INF, DLL and CAT in bin/display-driver for packaging."
