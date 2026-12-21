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

# The release's version (also a pre-release, e.g. 0.1.0-rc.1): start_erl.data
# holds "<erts version> <release version>" of the release just built.
$vsn = ((Get-Content _build\prod\rel\fluxnet\releases\start_erl.data -Raw).Trim() -split '\s+')[1]
$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
$bundle = "fluxnet-$vsn-windows-$arch"
$out = "dist\out\$bundle"
if (Test-Path $out) { Remove-Item $out -Recurse -Force }
New-Item -ItemType Directory -Path "$out\service" | Out-Null

Copy-Item _build\prod\rel\fluxnet "$out\fluxnet" -Recurse

Write-Host '==> MSVC runtime (app-local, so the ZIP is truly copy-and-run)'
# The prebuilt ERTS (beam.smp.dll) and every NIF — OTP's crypto/asn1/public_key
# AND our flux_native.dll — link the MSVC runtime dynamically; we cannot static-
# link a prebuilt runtime. On a clean target with no Visual C++ redistributable
# that fails with "VCRUNTIME140.dll was not found". Ship the runtime DLLs next to
# erl.exe/beam.smp.dll: erts\bin is the BEAM process image dir, which the loader
# searches FIRST, so it resolves the dependency for beam and for every later-loaded
# NIF. The NSIS installer packages this same staged tree, so it inherits the fix.
$ertsBin = Join-Path (Get-ChildItem "$out\fluxnet\erts-*" -Directory | Select-Object -First 1).FullName 'bin'
$sys32 = Join-Path $env:SystemRoot 'System32'
# UCRT (ucrtbase + api-ms-win-crt-*) is an OS component on Win10+, and OTP 26+
# needs Win10 1511 (build 10586) / Server 2016 anyway (its TTY layer's
# SetConsoleMode VT flags; erlang/otp#8427), so only the VC++ 2015-2022 CRT trio
# needs shipping.
foreach ($dll in 'VCRUNTIME140.dll', 'VCRUNTIME140_1.dll', 'MSVCP140.dll') {
  $src = Join-Path $sys32 $dll
  if (Test-Path $src) { Copy-Item $src $ertsBin }
  else { Write-Warning "MSVC runtime '$dll' not found in System32 — bundle may need the VC++ redist on the target" }
}

Write-Host '==> sidecars (flux_launcher, flux_flexapi, flux_as296, flux_tun)'
# Statically link the CRT so the standalone exes need no Visual C++ redistributable
# (the installer stays prerequisite-free). Scoped to the sidecars — the NIF above
# is already built, and a cdylib should not force a static CRT.
$env:RUSTFLAGS = '-C target-feature=+crt-static'
cargo build --release --manifest-path sidecar\flux_launcher\Cargo.toml | Out-Null
cargo build --release --manifest-path sidecar\flux_flexapi\Cargo.toml | Out-Null
# The AS296 modem sidecar: hidapi's pure-Rust windows-native backend (HID.DLL).
cargo build --release --manifest-path sidecar\flux_as296\Cargo.toml | Out-Null
Copy-Item sidecar\flux_launcher\target\release\flux_launcher.exe "$out\"
Copy-Item sidecar\flux_flexapi\target\release\flux_flexapi.exe    "$out\"
Copy-Item sidecar\flux_as296\target\release\flux_as296.exe        "$out\"

Write-Host '==> flux_tun (IP over AX.25, Wintun) + wintun.dll'
cargo build --release --manifest-path sidecar\flux_tun\Cargo.toml | Out-Null
Copy-Item sidecar\flux_tun\target\release\flux_tun.exe "$out\"
# The prebuilt, signed Wintun DLL (WireGuard LLC; never committed): fetched and
# checked against the SHA-256 published on wintun.net, shipped with its licence.
$wintunSha = '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51'
$wintunZip = Join-Path $env:TEMP 'wintun-0.14.1.zip'
Invoke-WebRequest 'https://www.wintun.net/builds/wintun-0.14.1.zip' -OutFile $wintunZip
$got = (Get-FileHash $wintunZip -Algorithm SHA256).Hash.ToLower()
if ($got -ne $wintunSha) { throw "wintun-0.14.1.zip has SHA-256 $got, expected $wintunSha" }
$wintunDir = Join-Path $env:TEMP 'wintun-0.14.1'
Expand-Archive $wintunZip -DestinationPath $wintunDir -Force
$wintunArch = if ($arch -eq 'arm64') { 'arm64' } else { 'amd64' }
Copy-Item (Join-Path $wintunDir "wintun\bin\$wintunArch\wintun.dll") "$out\"
Copy-Item (Join-Path $wintunDir 'wintun\LICENSE.txt') "$out\wintun-LICENSE.txt"

Write-Host '==> clean-room Flxapi32.dll (32-bit client shim for FlexNet apps, e.g. Paxon)'
# Must be 32-bit: it is LoadLibrary'd into 32-bit client apps (Paxon/flextalk/FLEXCTL).
# Static CRT keeps it self-contained inside the host process (no VC++ redist there).
rustup target add i686-pc-windows-msvc | Out-Null
cargo build --release --target i686-pc-windows-msvc --manifest-path sidecar\flxapi32\Cargo.toml | Out-Null
$env:RUSTFLAGS = ''
Copy-Item sidecar\flxapi32\target\i686-pc-windows-msvc\release\flxapi32.dll "$out\"

Write-Host '==> config, run scripts, service template, docs'
Copy-Item dist\station.toml.example "$out\station.toml"
Copy-Item "$skel\start.bat","$skel\stop.bat","$skel\console.bat","$skel\README.txt" "$out\"
Copy-Item THIRD-PARTY-NOTICES.md "$out\"
Copy-Item deploy\windows\README.md "$out\service\README.md"

$stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mmZ')
"fluxnet $vsn (windows-$arch)  built $stamp" | Set-Content "$out\VERSION"

Write-Host '==> zip'
Compress-Archive -Path $out -DestinationPath "dist\out\$bundle.zip" -Force

Write-Host "==> staged: $out"
Write-Host "         + dist\out\$bundle.zip"
Get-ChildItem $out
