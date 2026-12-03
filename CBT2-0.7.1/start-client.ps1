param(
    [switch]$SkipServerCheck
)

$ErrorActionPreference = "Stop"
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\common.ps1"

$exe = Join-Path $ClientDir "Genshin.exe"
if (-not (Test-Path $exe)) { throw "Genshin.exe не найден: $exe" }

if (-not $SkipServerCheck) {
    if (-not (Test-TcpPort -Port 21000 -TimeoutMs 800)) {
        Write-Step "Сервер не отвечает, запускаю"
        & "$PSScriptRoot\start-server.ps1"
    }
    if (-not (Wait-TcpPort -Port 21000 -TimeoutSec 30)) {
        throw "Dispatch/SDK 21000 не отвечает. Сначала запустите start-server.bat"
    }

    # Порт открывается раньше, чем gameserver дочитает данные. Если войти в
    # этот момент, игру отбросит на титульный экран — лучше подождать.
    $gsLog = Join-Path $ServerDir "server\gameserver\log\gameserver.log"
    if ((Test-Path $gsLog) -and -not (Wait-GameServerReady -LogPath $gsLog -TimeoutSec 3)) {
        Write-Step "Сервер ещё грузит данные игры"
        Write-Host "Сейчас вход отбросит на титульный экран, ждём готовности." -ForegroundColor DarkGray
        if (-not (Wait-GameServerReady -LogPath $gsLog -TimeoutSec 1200)) {
            Write-Warn "gameserver не подтвердил готовность за 20 минут — запускаю игру как есть."
        }
    }
}

Write-Step "Очистка старых прокси-процессов"
& "$PSScriptRoot\stop-proxy.ps1" -Quiet

Write-Step "Запуск клиента 0.7.1"
Write-Host "Прокси включится автоматически и выключится после закрытия игры." -ForegroundColor DarkGray

$launcherArgs = @(
    $Manager,
    "--game", $exe,
    "--workdir", $ClientDir,
    "--game-log", (Join-Path $ClientDir "run-launcher.log"),
    "--width", "1280",
    "--height", "720"
)
& $Python @launcherArgs
$code = $LASTEXITCODE

if ($code -ne 0) {
    Write-Warn "Лаунчер завершился с кодом $code. Смотрите logs\proxy-manager.log"
}
else {
    Write-Ok "Игра закрыта, прокси выключен."
}
