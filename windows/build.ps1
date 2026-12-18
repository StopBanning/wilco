# build.ps1: builds Wilco for Windows and puts ears.exe, vd.exe and Wilco.exe next to hear.py (build.sh's twin).
# Needs Rust (rustup, with the MSVC toolchain and Visual Studio's C++ build tools):
#   powershell -NoProfile -ExecutionPolicy Bypass -File windows\build.ps1
$ErrorActionPreference = 'Stop'
$Crate = $PSScriptRoot
$Top = Split-Path $Crate -Parent
cargo build --release --manifest-path (Join-Path $Crate 'Cargo.toml')
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$Out = Join-Path $Crate 'target\release'
foreach ($p in @(@('ears.exe', 'ears.exe'), @('vd.exe', 'vd.exe'), @('wilco.exe', 'Wilco.exe'))) {
    # Windows will not replace a program that is running: copy beside it, then swap, or say what to do.
    $new = Join-Path $Top ($p[1] + '.new')
    Copy-Item -Force (Join-Path $Out $p[0]) $new
    try { Move-Item -Force $new (Join-Path $Top $p[1]) }
    catch { Write-Output "Could not replace $($p[1]): quit Wilco (and any talk.ps1) first, then build again."; exit 1 }
}
Write-Output 'built: ears.exe, vd.exe, Wilco.exe'
