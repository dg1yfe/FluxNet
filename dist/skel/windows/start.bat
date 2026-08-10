@echo off
rem Start FluxNet. This folder is self-contained and relocatable: copy it
rem anywhere, edit station.toml, and run start.bat (or just double-click
rem flux_launcher.exe for the tray app). Config is the co-located station.toml
rem and state goes in .\data; override with FLUXNET_CONFIG / FLUXNET_DATA.
setlocal
set "HERE=%~dp0"
if not defined FLUXNET_CONFIG set "FLUXNET_CONFIG=%HERE%station.toml"
if not defined FLUXNET_DATA  set "FLUXNET_DATA=%HERE%data"
if not exist "%FLUXNET_DATA%" mkdir "%FLUXNET_DATA%"
echo FluxNet: config=%FLUXNET_CONFIG%  data=%FLUXNET_DATA%
call "%HERE%fluxnet\bin\fluxnet.bat" start %*
