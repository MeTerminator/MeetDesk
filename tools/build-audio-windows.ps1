param(
    [string]$KitRoot = "${env:ProgramFiles(x86)}\Windows Kits\10",
    [string]$SdkRoot = "${env:ProgramFiles(x86)}\Windows Kits\10",
    [string]$Version = "10.0.26100.0",
    [string]$Output = "$PSScriptRoot\..\bin\audio-driver"
)
# Run in the x64 Visual Studio developer shell. KitRoot may point to the
# extracted c/ directory of Microsoft's Windows.WDK.x64 NuGet package.
$ErrorActionPreference = 'Stop'
$driver = (Resolve-Path "$PSScriptRoot\..\native\windows\MeetDeskAudio").Path
$kit = (Resolve-Path $KitRoot).Path
$build = [IO.Path]::GetFullPath("$PSScriptRoot\..\.build\streaming-audio-driver")
$out = [IO.Path]::GetFullPath($Output)
New-Item -Type Directory -Force $out | Out-Null
$includes = @("$kit\Include\$Version\km","$kit\Include\$Version\km\crt","$kit\Include\$Version\shared","$kit\Include\wdf\kmdf\1.15","$SdkRoot\Include\$Version\shared","$SdkRoot\Include\$Version\ucrt")
$includes += 'Main','Filters','Utilities','Inc' | ForEach-Object { "$driver\$_" }
$clArgs = @('/nologo','/c','/O2','/GS','/kernel','/GR-','/Zp8','/std:c++17','/D_AMD64_','/DAMD64','/D_WIN64','/D_WIN32_WINNT=0x0A00','/DNTDDI_VERSION=0x0A00000B','/DUNICODE','/D_UNICODE','/D_USE_WAVERT_','/D_USE_IPortClsRuntimePower','/D_NEW_DELETE_OPERATORS_','/DPC_IMPLEMENTATION','/DKMDF_VERSION_MAJOR=1','/DKMDF_VERSION_MINOR=15')
$clArgs += $includes | ForEach-Object { "/I$_" }
$sources = (Get-ChildItem "$driver\Main","$driver\Utilities","$driver\Filters" -Filter *.cpp).FullName
foreach ($role in 'Speakers','Microphone') {
    $obj = "$build\$role"
    New-Item -Type Directory -Force $obj | Out-Null
    Push-Location $obj
    try {
        $argsForRole = $clArgs
        if ($role -eq 'Microphone') { $argsForRole += '/DMEETDESK_MICROPHONE' }
        & cl.exe @argsForRole @sources
        if ($LASTEXITCODE) { throw "Failed to compile $role" }
        $objects = $sources | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) + '.obj' }
        & link.exe /nologo /driver /subsystem:native /kernel /entry:FxDriverEntry /nodefaultlib /machine:x64 /integritycheck /opt:ref /opt:icf "/out:$out\MeetDesk$role.sys" "/libpath:$kit\Lib\$Version\km\x64" "/libpath:$kit\Lib\wdf\kmdf\x64\1.15" @objects WdfDriverEntry.lib WdfLdr.lib ntoskrnl.lib hal.lib portcls.lib stdunk.lib libcntpr.lib ksguid.lib wmilib.lib ntstrsafe.lib bufferoverflowfastfailk.lib
        if ($LASTEXITCODE) { throw "Failed to link $role" }
        Copy-Item "$driver\MeetDesk$role.inf" $out -Force
    } finally { Pop-Location }
}
& "$kit\bin\$Version\x86\Inf2Cat.exe" "/driver:$out" /os:10_X64 /uselocaltime
if ($LASTEXITCODE) { throw 'Failed to build driver catalogs' }

Push-Location $build
try {
    & cl.exe /nologo /O2 /MT /EHsc /utf-8 /std:c++17 "$driver\InstallAudio.cpp" /link /subsystem:windows "/out:$out\InstallAudio.exe" "/manifestuac:level='requireAdministrator' uiAccess='false'" setupapi.lib newdev.lib user32.lib
    if ($LASTEXITCODE) { throw 'Failed to build the audio installer' }
} finally { Pop-Location }