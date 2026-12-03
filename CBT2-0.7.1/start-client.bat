@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-client.ps1" %*
endlocal
