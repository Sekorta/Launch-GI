@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-proxy.ps1" %*
endlocal
