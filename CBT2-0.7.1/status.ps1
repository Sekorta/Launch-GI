$ErrorActionPreference = "SilentlyContinue"
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\common.ps1"

$key = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
$proxy = Get-ItemProperty $key

Write-Step "Системный прокси"
[pscustomobject]@{
    ProxyEnable  = $proxy.ProxyEnable
    ProxyServer  = $proxy.ProxyServer
    ProxyOverride = $proxy.ProxyOverride
    AutoConfigURL = $proxy.AutoConfigURL
} | Format-List

Write-Step "Порты"
[pscustomobject]@{
    "21000 TCP SDK/dispatch" = Test-TcpPort -Port 21000
    "21051 TCP MUIP"         = Test-TcpPort -Port 21051
    "21081 UDP gate"         = [bool](Get-NetUDPEndpoint -LocalPort 21081)
    "8081  TCP router"       = Test-TcpPort -Port 8081
    "29101 TCP agentr"       = Test-TcpPort -Port 29101
} | Format-List

Write-Step "Процессы"
Get-CimInstance Win32_Process |
    Where-Object { $_.CommandLine -match "Genshin\.exe|router_070\.py|agentr_server\.py|proxy_manager\.py" } |
    Select-Object ProcessId, Name, CommandLine |
    Format-List

Write-Step "Docker"
Set-Location $ServerDir
docker compose --profile donotstart ps
