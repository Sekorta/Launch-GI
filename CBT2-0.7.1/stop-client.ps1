$ErrorActionPreference = "SilentlyContinue"
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\common.ps1"

Write-Step "Остановка игры"
Get-Process -Name Genshin,UnityCrashHandler64,UnityCrashHandler32 -ErrorAction SilentlyContinue |
    ForEach-Object {
        Write-Host "   kill $($_.Id) $($_.ProcessName)" -ForegroundColor DarkGray
        Stop-Process -Id $_.Id -Force
    }

Write-Step "Остановка прокси"
& "$PSScriptRoot\stop-proxy.ps1"
