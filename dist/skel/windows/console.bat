@echo off
rem Attach a remote IEx shell to the running station (does NOT stop it).
setlocal
set "HERE=%~dp0"
call "%HERE%fluxnet\bin\fluxnet.bat" remote
