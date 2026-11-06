# Real-adapter self-test of flux_tun's Windows backend (Wintun). Run elevated
# (the Windows service runs flux_tun as SYSTEM; CI runners are admin):
#   1. fetch wintun.dll (0.14.1, the zip checked against its published
#      SHA-256; never committed) and put it next to flux_tun.exe;
#   2. allow inbound ICMP echo (the test's radio -> host direction);
#   3. drive flux_tun: create the adapter 10.250.0.1 with a route to
#      10.250.0.2, read the host's datagram to 10.250.0.2 from it, and get the
#      OS's echo reply to an injected echo request.
# Usage: pwsh sidecar/flux_tun/tests/windows-wintun-selftest.ps1 <flux_tun.exe>
param([Parameter(Mandatory = $true)][string]$Exe)
$ErrorActionPreference = "Stop"
$sha = "07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51"
$work = Join-Path ([IO.Path]::GetTempPath()) "fluxtun-wintun"
New-Item -ItemType Directory -Force $work | Out-Null
$zip = Join-Path $work "wintun-0.14.1.zip"
Invoke-WebRequest "https://www.wintun.net/builds/wintun-0.14.1.zip" -OutFile $zip
$got = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
if ($got -ne $sha) { throw "wintun-0.14.1.zip has SHA-256 $got, expected $sha" }
Expand-Archive $zip -DestinationPath $work -Force
$arch = if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq "Arm64") { "arm64" } else { "amd64" }
$exeDir = Split-Path (Resolve-Path $Exe)
Copy-Item (Join-Path $work "wintun\bin\$arch\wintun.dll") $exeDir -Force

netsh advfirewall firewall add rule name=fluxtun-selftest-echo dir=in action=allow protocol=icmpv4:8,any | Out-Null
try {
  python -I (Join-Path $PSScriptRoot "tun_driver.py") windows (Resolve-Path $Exe) FluxNetTest
  if ($LASTEXITCODE -ne 0) { throw "self-test failed ($LASTEXITCODE)" }
} finally {
  netsh advfirewall firewall delete rule name=fluxtun-selftest-echo | Out-Null
}
Write-Output "flux_tun Windows self-test (Wintun): OK"
