$ErrorActionPreference = "Stop"
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\common.ps1"

Write-Step "Подготовка прокси"
& "$PSScriptRoot\stop-proxy.ps1" -Quiet

Write-Host ""
Write-Host "Прокси 127.0.0.1:8081 включается." -ForegroundColor White
Write-Host "Закройте это окно или нажмите Ctrl+C — системный прокси выключится автоматически." -ForegroundColor DarkGray
Write-Host ""

$proxyArgs = @($Manager, "--no-game")
& $Python @proxyArgs
