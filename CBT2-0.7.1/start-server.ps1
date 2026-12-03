param(
    [switch]$WithAdmin
)

$ErrorActionPreference = "Stop"
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\common.ps1"

function Test-DockerReady {
    docker info *> $null
    return ($LASTEXITCODE -eq 0)
}

Write-Host "CBT2 0.7.1 server" -ForegroundColor White

if (-not (Test-DockerReady)) {
    $desktopCandidates = @(
        (Join-Path $env:ProgramFiles "Docker\Docker\Docker Desktop.exe"),
        (Join-Path $env:LOCALAPPDATA "Docker\Docker Desktop.exe")
    ) | Where-Object { Test-Path $_ }
    $desktop = $desktopCandidates | Select-Object -First 1
    if ($desktop) {
        Write-Step "Docker Desktop не запущен, запускаю"
        Start-Process $desktop
        for ($i = 0; $i -lt 90; $i++) {
            Start-Sleep -Seconds 2
            if (Test-DockerReady) { break }
        }
    }
}
if (-not (Test-DockerReady)) {
    throw "Docker Desktop не запущен. Запустите его вручную и повторите."
}

Set-Location $ServerDir
$envValues = Get-DotEnv (Join-Path $ServerDir ".env")
$mysqlPw = $envValues["MYSQL_ROOT_PASSWORD"]
if (-not $mysqlPw) { throw "MYSQL_ROOT_PASSWORD не найден в $ServerDir\.env" }

if (-not (Test-StackFromThisKit -SdkDir (Join-Path $ServerDir "sdk"))) {
    Write-Warn "Контейнеры созданы из другой папки комплекта — пересоздаю под эту (данные сохраняются)."
    docker compose --profile donotstart down --remove-orphans | Out-Host
}

# Разовая миграция после переименования проекта (cb2plus_live -> cbt2-0-7-1):
# старые контейнеры могут занимать те же порты. Данные в bind-mount'ах
# (server\mysql, redis, sdk) при этом сохраняются.
$legacy = @(docker ps -a --filter "name=cb2plus_live-" --format "{{.Names}}" 2>$null)
if ($legacy.Count -gt 0) {
    Write-Warn "Найдены контейнеры старого проекта cb2plus_live — удаляю (данные сохраняются)."
    docker compose -p cb2plus_live down --remove-orphans | Out-Host
}

Write-Step "MySQL и Redis"
docker compose up -d mysql redis | Out-Host
$mysqlReady = $false
for ($i = 0; $i -lt 60; $i++) {
    docker compose exec -T mysql mysql -uroot "--password=$mysqlPw" -N -e "SELECT 1" *> $null
    if ($LASTEXITCODE -eq 0) { $mysqlReady = $true; break }
    Start-Sleep -Seconds 2
}
if (-not $mysqlReady) { throw "MySQL не поднялся за 120 секунд" }
Write-Ok "MySQL готов"

$services = @(
    "sdk", "dispatch", "gateserver", "gameserver",
    "nodeserver", "dbgate", "muipserver", "multiserver"
)
if ($WithAdmin) { $services += @("adminer", "phpmyadmin") }

Write-Step "Игровые сервисы"
docker compose up -d $services | Out-Host
docker compose --profile donotstart up -d pathfindingserver | Out-Host

# Некоторые сервисы стартуют быстрее БД; повторный up поднимает упавшие.
Start-Sleep -Seconds 5
docker compose up -d $services | Out-Host

Write-Step "Проверка портов"
if (-not (Wait-TcpPort -Port 21000 -TimeoutSec 60)) { throw "SDK/dispatch 21000 не отвечает" }
Write-Ok "21000/tcp  dispatch + SDK"
if (-not (Wait-TcpPort -Port 21051 -TimeoutSec 60)) { throw "MUIP 21051 не отвечает" }
Write-Ok "21051/tcp  muipserver"
if (-not (Wait-UdpPort -Port 21081 -TimeoutSec 60)) { throw "Gate UDP 21081 не слушает" }
Write-Ok "21081/udp  gateserver"

Write-Step "Загрузка данных игры"
Write-Host "  gameserver разбирает таблицы данных; обычно 1-5 минут, на медленном диске дольше." -ForegroundColor DarkGray
if (Wait-GameServerReady -LogPath (Join-Path $ServerDir "server\gameserver\log\gameserver.log") -TimeoutSec 1200) {
    Write-Ok "gameserver готов принимать вход"
} else {
    Write-Warn "gameserver не подтвердил готовность за 20 минут. Вход может отбросить — смотрите логи gameserver."
}

Write-Step "Контейнеры"
docker compose --profile donotstart ps

Write-Host ""
Write-Ok "Сервер готов: dispatch http://127.0.0.1:21000, gate 127.0.0.1:21081/udp"
Write-Host "Дальше: start-client.bat"
