@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0create-account.ps1" %*
echo.
pause
endlocal
