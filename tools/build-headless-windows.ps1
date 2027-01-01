# Run in a Visual Studio Developer PowerShell with the Rust MSVC toolchain.
[CmdletBinding()]
param([string]$NativeBin = $env:MEETDESK_NATIVE_BIN)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root '.build/headless-windows'
$out = Join-Path $root 'bin/windows-headless'
$archive = Join-Path $root 'dist/MeetDesk-Headless-windows.zip'

Push-Location $root
try {
    $release = if ($env:CARGO_BUILD_TARGET) { "$env:CARGO_BUILD_TARGET/release" } else { "release" }
    # Both executables use the same static MSVC runtime as the RustDesk libraries.
    cargo --config vendor/rustdesk/.cargo/config.toml build --locked --release --no-default-features --features headless `
        --bin meetdesk-headless --target-dir "$build/core"
    if ($LASTEXITCODE) { throw 'Failed to build meetdesk-headless' }

    if (!$NativeBin) {
        $staged = python tools/stage-meetdesk.py client
        if ($LASTEXITCODE) { throw 'Failed to prepare the native engine' }
        # Cargo discovers .cargo/config.toml from its working directory.
        Push-Location -LiteralPath $staged
        try {
            cargo build --locked --release --features inline --bin meetdesk-native --target-dir "$build/native"
            if ($LASTEXITCODE) { throw 'Failed to build meetdesk-native' }
        } finally {
            Pop-Location
        }
        $NativeBin = "$build/native/$release/meetdesk-native.exe"
    }

    New-Item -ItemType Directory -Force $out, (Split-Path -Parent $archive) | Out-Null
    Copy-Item -LiteralPath "$build/core/$release/meetdesk-headless.exe" -Destination $out -Force
    Copy-Item -LiteralPath $NativeBin -Destination "$out/meetdesk-native.exe" -Force
    Copy-Item -LiteralPath 'windows/Manage-MeetDeskHeadless.ps1' -Destination $out -Force

    # Package only these files, even if the output directory was used for testing.
    $stage = Join-Path $build ([Guid]::NewGuid().ToString())
    $bundle = Join-Path $stage 'MeetDesk-Headless'
    New-Item -ItemType Directory -Path $bundle -Force | Out-Null
    try {
        Copy-Item -LiteralPath "$out/meetdesk-headless.exe", "$out/meetdesk-native.exe", `
            "$out/Manage-MeetDeskHeadless.ps1", 'README.md', 'LICENSE', 'THIRD_PARTY_NOTICES.md' `
            -Destination $bundle
        Copy-Item -LiteralPath 'vendor/rustdesk/LICENCE' -Destination "$bundle/RustDesk-LICENCE.txt"
        Compress-Archive -LiteralPath $bundle -DestinationPath $archive -Force
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
    Write-Output $archive
} finally {
    Pop-Location
}
