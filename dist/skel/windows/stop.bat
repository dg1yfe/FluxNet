@echo off
rem Stop a running FluxNet station.
setlocal
set "HERE=%~dp0"
call "%HERE%fluxnet\bin\fluxnet.bat" stop
