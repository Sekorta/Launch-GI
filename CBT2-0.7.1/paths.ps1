$ErrorActionPreference = "Continue"

$BuildDir = $PSScriptRoot

# Сборки ищем сначала внутри комплекта (переносимый вариант),
# затем — в исходной раскладке D:\Games\CBT 1.3\_servers|_clients.
$LocalServer = Join-Path $BuildDir "server"
$LocalClient = Join-Path $BuildDir "client"

# Раскладка исходного дерева (D:\Games\CBT 1.3\_servers|_clients) — только
# запасной вариант; на диске, где нет двух уровней выше, просто берём BuildDir.
$parent1 = Split-Path $BuildDir -Parent
$RootDir = if ($parent1) { Split-Path $parent1 -Parent } else { "" }
if (-not $RootDir) { $RootDir = $BuildDir }

if (Test-Path (Join-Path $LocalServer "docker-compose.yml")) {
    $ServerDir = $LocalServer
} else {
    $ServerDir = Join-Path $RootDir "_servers\cb2plus_live\cb2plus_live"
}

if (Test-Path (Join-Path $LocalClient "Genshin.exe")) {
    $ClientDir = $LocalClient
} else {
    $ClientDir = Join-Path $RootDir "_clients\CBT2-0.7.1\client"
}

$ProxyDir = Join-Path $BuildDir "proxy"
$Manager  = Join-Path $ProxyDir "proxy_manager.py"
$LogsDir  = Join-Path $BuildDir "logs"

$pythonCandidates = @(
    (Get-Command python.exe -ErrorAction SilentlyContinue).Source,
    (Get-Command python3.exe -ErrorAction SilentlyContinue).Source,
    (Join-Path $env:LOCALAPPDATA "Programs\Python\Python313\python.exe"),
    (Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"),
    (Join-Path $env:LOCALAPPDATA "Programs\Python\Python311\python.exe"),
    (Join-Path $env:ProgramFiles "Python313\python.exe"),
    (Join-Path $env:ProgramFiles "Python312\python.exe"),
    (Join-Path $env:ProgramFiles "Python311\python.exe"),
    (Join-Path $env:ProgramFiles "Python310\python.exe"),
    (Join-Path $env:ProgramFiles "Python39\python.exe")
) | Where-Object { $_ -and (Test-Path $_) }

$Python = $pythonCandidates | Select-Object -First 1

if (-not (Test-Path $ServerDir)) { throw "Server build not found: $ServerDir. Put the server build there or edit paths.ps1." }
if (-not (Test-Path $ClientDir)) { throw "Client build not found: $ClientDir. Put the client build there or edit paths.ps1." }
if (-not $Python)                { throw "python.exe 3.9+ not found. Install Python or edit the pythonCandidates list in paths.ps1" }
if (-not (Test-Path $Manager))   { throw "proxy_manager.py not found: $Manager" }

# Имя комплекта — единственное место, которое меняется для новой версии.
# Docker разрешает в имени compose-проекта только строчные буквы, цифры,
# '-' и '_' (точки нельзя), поэтому "CBT2-0.7.1" -> "cbt2-0-7-1".
# От этого имени зависят контейнеры (<проект>-gameserver-1) и сеть
# (<проект>_default); данные в server\mysql, redis и sdk от него не зависят.
$KitName = "CBT2-0.7.1"
$ComposeProject = ($KitName.ToLowerInvariant() -replace '[^a-z0-9_-]', '-')
$env:COMPOSE_PROJECT_NAME = $ComposeProject

New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null
