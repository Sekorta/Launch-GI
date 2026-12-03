@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-server.ps1"
if errorlevel 1 goto error
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-client.ps1"
goto :eof

:error
echo.
echo Server start failed.
pause
endlocal
