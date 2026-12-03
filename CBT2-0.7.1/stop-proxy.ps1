param(
    [switch]$Quiet
)

$ErrorActionPreference = "SilentlyContinue"
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\common.ps1"

if (-not $Quiet) { Write-Step "Остановка прокси и восстановление системных настроек" }

& $Python $Manager --restore | Out-Host
Start-Sleep -Milliseconds 300

# Добиваем всё, что могло остаться от аварийного запуска.
Get-CimInstance Win32_Process |
    Where-Object {
        $_.ProcessId -ne $PID -and
        $_.CommandLine -and
        $_.CommandLine -match "router_070\.py|agentr_server\.py|proxy_manager\.py"
    } |
    ForEach-Object {
        Write-Host "   kill $($_.ProcessId) $($_.Name)" -ForegroundColor DarkGray
        Stop-Process -Id $_.ProcessId -Force
    }

if (-not $Quiet) {
    $key = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
    $proxy = Get-ItemProperty $key
    Write-Ok "ProxyEnable=$($proxy.ProxyEnable), ProxyServer='$($proxy.ProxyServer)'"
}
