$ErrorActionPreference = "Stop"
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\common.ps1"

Set-Location $ServerDir
Write-Step "Остановка контейнеров (данные сохраняются)"
docker compose --profile donotstart stop
Write-Ok "Сервер остановлен. Запуск снова: start-server.bat"
