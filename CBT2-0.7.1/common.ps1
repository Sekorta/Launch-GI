try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

function Write-Step {
    param([string]$Text)
    Write-Host ""
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Text)
    Write-Host "   $Text" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Text)
    Write-Host "   $Text" -ForegroundColor Yellow
}

function Test-TcpPort {
    param(
        [string]$ComputerName = "127.0.0.1",
        [int]$Port,
        [int]$TimeoutMs = 600
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect($ComputerName, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($async)
        return $true
    }
    catch { return $false }
    finally { $client.Close() }
}

function Wait-TcpPort {
    param(
        [int]$Port,
        [int]$TimeoutSec = 30,
        [string]$ComputerName = "127.0.0.1"
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-TcpPort -ComputerName $ComputerName -Port $Port) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Wait-UdpPort {
    param(
        [int]$Port,
        [int]$TimeoutSec = 30
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Get-NetUDPEndpoint -LocalPort $Port -ErrorAction SilentlyContinue) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Get-DotEnv {
    param([string]$Path)
    $values = @{}
    if (-not (Test-Path $Path)) { return $values }
    Get-Content $Path -Encoding UTF8 | ForEach-Object {
        if ($_ -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $values[$matches[1]] = $matches[2].Trim()
        }
    }
    return $values
}

# Контейнеры проекта переиспользуются, если compose-конфиг совпадает. При
# запуске комплекта из другой папки (копия, перенос) bind-mount'ы остались бы
# от прежней папки, поэтому проверяем источник данных и при расхождении
# пересоздаём контейнеры (данные в bind-mount'ах сохраняются).
function Get-CanonicalPath {
    param([string]$Path)

    if (-not $Path) { return "" }
    $full = [IO.Path]::GetFullPath($Path)
    for ($i = 0; $i -lt 3; $i++) {
        $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType -eq "Junction" -and $item.Target) {
            $full = [IO.Path]::GetFullPath(($item.Target | Select-Object -First 1))
            continue
        }
        $parent = Split-Path $full -Parent
        if (-not $parent) { break }
        $parentItem = Get-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue
        if ($parentItem -and $parentItem.LinkType -eq "Junction" -and $parentItem.Target) {
            $full = [IO.Path]::GetFullPath((Join-Path ($parentItem.Target | Select-Object -First 1) (Split-Path $full -Leaf)))
            continue
        }
        break
    }
    return $full.TrimEnd('\').ToLowerInvariant()
}

function Test-StackFromThisKit {
    param(
        [string]$SdkDir
    )

    $sdkId = (docker compose ps -q sdk 2>$null | Select-Object -First 1)
    if (-not $sdkId) { return $true }

    $mounts = docker inspect $sdkId --format '{{range .Mounts}}{{.Destination}}|{{.Source}};{{end}}' 2>$null
    $src = $null
    foreach ($entry in ("$mounts" -split ";")) {
        if ($entry -match '^/app\|(.+)$') { $src = $Matches[1].Trim() }
    }
    if (-not $src) { return $true }

    return ((Get-CanonicalPath $src) -eq (Get-CanonicalPath $SdkDir))
}

# Gameserver открывает порт раньше, чем прочитает таблицы данных. Вход в этот
# момент отбрасывает игрока обратно на титульный экран, поэтому ждём отметку
# об окончании загрузки конфигов, появившуюся после старта контейнера.
function Wait-GameServerReady {
    param(
        [string]$LogPath,
        [int]$TimeoutSec = 1200,
        [int]$SettleSec = 5
    )

    if (-not $LogPath) { throw "Wait-GameServerReady: не указан LogPath" }

    $startedAt = $null
    $container = (docker compose ps -q gameserver 2>$null | Select-Object -First 1)
    if (-not $container) {
        $project = if ($ComposeProject) { $ComposeProject } else { "cbt2-0-7-1" }
        $container = "$project-gameserver-1"
    }
    $raw = docker inspect $container --format "{{.State.StartedAt}}" 2>$null
    if ($raw -match '^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})') {
        $startedAt = "$($Matches[1]) $($Matches[2])"
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $nextNotice = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path $LogPath) {
            try {
                $tail = Get-Content $LogPath -Tail 200 -Encoding UTF8 -ErrorAction Stop
            } catch {
                $tail = @()
            }
            foreach ($line in $tail) {
                if ($line -notmatch "reload config succ") { continue }
                if ($line -match '^LOG_\w+\s+(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
                    if (-not $startedAt -or $Matches[1] -ge $startedAt) {
                        # Гейт подключается к gameserver сразу после загрузки.
                        Start-Sleep -Seconds $SettleSec
                        return $true
                    }
                }
            }
        }
        if ((Get-Date) -ge $nextNotice) {
            Write-Host "  ... gameserver ещё читает конфиги, ждём" -ForegroundColor DarkGray
            $nextNotice = (Get-Date).AddSeconds(30)
        }
        Start-Sleep -Seconds 10
    }
    return $false
}
