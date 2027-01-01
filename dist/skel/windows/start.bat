@echo off
rem Start FluxNet. This folder is self-contained and relocatable: copy it
rem anywhere, edit station.toml, and run start.bat (or just double-click
rem flux_launcher.exe for the tray app). Config is the co-located station.toml
rem and state goes in .\data; where that cannot be written (under Program Files)
rem in %LOCALAPPDATA%\FluxNet\data. Override with FLUXNET_CONFIG / FLUXNET_DATA.
setlocal
set "HERE=%~dp0"
if not defined FLUXNET_CONFIG set "FLUXNET_CONFIG=%HERE%station.toml"
if defined FLUXNET_DATA goto have_data
rem data\ next to this file if a file can be written there, else the user's own
rem folder. Tried rather than looked up: permissions decide, not the path.
set "FLUXNET_DATA=%HERE%data"
if not exist "%HERE%data" mkdir "%HERE%data" 2>nul
set "PROBE=%HERE%data\write-test-%RANDOM%.tmp"
(type nul > "%PROBE%") 2>nul
if not exist "%PROBE%" set "FLUXNET_DATA=%LOCALAPPDATA%\FluxNet\data"
if exist "%PROBE%" del "%PROBE%"

:have_data
if not exist "%FLUXNET_DATA%" mkdir "%FLUXNET_DATA%"
echo FluxNet: config=%FLUXNET_CONFIG%  data=%FLUXNET_DATA%
call "%HERE%fluxnet\bin\fluxnet.bat" start %*
