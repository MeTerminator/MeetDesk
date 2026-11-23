param(
    [string]$QtDir = $env:QT_DIR,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root '.build/desktop-windows'
if (-not $OutDir) {
    $OutDir = Join-Path $root 'bin/desktop'
}

function Invoke-BuildCommand {
    param([string]$Program)
    & $Program @args
    if ($LASTEXITCODE -ne 0) {
        throw "$Program failed with exit code $LASTEXITCODE"
    }
}

Push-Location $root
try {
    $cmakeArgs = @('-S', 'desktop/qt', '-B', "$build/qt", '-DCMAKE_BUILD_TYPE=Release')
    if ($QtDir) {
        $cmakeArgs += "-DCMAKE_PREFIX_PATH=$QtDir"
    }
    Invoke-BuildCommand cmake @cmakeArgs
    Invoke-BuildCommand cmake --build "$build/qt" --config Release --parallel
    Invoke-BuildCommand cargo build --locked --release --bin meetdesk --target-dir "$build/rust"
    Invoke-BuildCommand cmake --install "$build/qt" --config Release --prefix "$OutDir"
    Copy-Item "$build/rust/release/meetdesk.exe" (Join-Path $OutDir 'meetdesk-core.exe') -Force
} finally {
    Pop-Location
}
