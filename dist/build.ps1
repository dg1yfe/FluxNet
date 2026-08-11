# Stage a self-contained FluxNet bundle for Windows into
#     dist\out\fluxnet-<version>-windows-<arch>\   (+ a matching .zip)
#
# The bundle is copy-and-run: it carries the BEAM release (bundled Erlang runtime
# + the native NIF), both Windows sidecars (flux_launcher.exe, flux_flexapi.exe),
# the config, run scripts and a service template. Copy the folder (or the .zip)
# to the target PC, edit station.toml, and double-click flux_launcher.exe (or run
# start.bat). Nothing else needs installing there.
#
# Run from the umbrella root in a shell where `mix` and `cargo` work.
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
$skel = 'dist\skel\windows'

Write-Host '==> BEAM release (bundles ERTS + the NIF)'
$env:MIX_ENV = 'prod'
mix release --overwrite | Out-Null

$vsn = (Get-ChildItem _build\prod\rel\fluxnet\releases -Directory |
        Where-Object Name -match '^\d' | Select-Object -First 1).Name
$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
$bundle = "fluxnet-$vsn-windows-$arch"
$out = "dist\out\$bundle"
if (Test-Path $out) { Remove-Item $out -Recurse -Force }
New-Item -ItemType Directory -Path "$out\service" | Out-Null

Copy-Item _build\prod\rel\fluxnet "$out\fluxnet" -Recurse

Write-Host '==> sidecars (flux_launcher, flux_flexapi)'
# Statically link the CRT so the standalone exes need no Visual C++ redistributable
# (the installer stays prerequisite-free). Scoped to the sidecars — the NIF above
# is already built, and a cdylib should not force a static CRT.
$env:RUSTFLAGS = '-C target-feature=+crt-static'
cargo build --release --manifest-path sidecar\flux_launcher\Cargo.toml | Out-Null
cargo build --release --manifest-path sidecar\flux_flexapi\Cargo.toml | Out-Null
$env:RUSTFLAGS = ''
Copy-Item sidecar\flux_launcher\target\release\flux_launcher.exe "$out\"
Copy-Item sidecar\flux_flexapi\target\release\flux_flexapi.exe    "$out\"

Write-Host '==> config, run scripts, service template, docs'
Copy-Item dist\station.toml.example "$out\station.toml"
Copy-Item "$skel\start.bat","$skel\stop.bat","$skel\console.bat","$skel\README.txt" "$out\"
Copy-Item deploy\windows\README.md "$out\service\README.md"

$stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mmZ')
"fluxnet $vsn (windows-$arch)  built $stamp" | Set-Content "$out\VERSION"

Write-Host '==> zip'
Compress-Archive -Path $out -DestinationPath "dist\out\$bundle.zip" -Force

Write-Host "==> staged: $out"
Write-Host "         + dist\out\$bundle.zip"
Get-ChildItem $out
