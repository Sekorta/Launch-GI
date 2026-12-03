param(
    [string]$Name,
    [string]$Password,
    [string]$Email,
    [switch]$List
)

$ErrorActionPreference = "Stop"
. "$PSScriptRoot\paths.ps1"
. "$PSScriptRoot\common.ps1"

function Read-PlainPassword {
    param([string]$Prompt)

    $secure = Read-Host $Prompt -AsSecureString
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
}

# Пароль в SDK хранится как bcrypt(sha256(password)), настройки берём из конфига.
$minLen = 8
$bcryptCost = 12
$configPath = Join-Path $ServerDir "sdk\data\config.json"
if (Test-Path $configPath) {
    try {
        $sdkConfig = Get-Content $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($sdkConfig.security.min_password_len) { $minLen = [int]$sdkConfig.security.min_password_len }
        if ($sdkConfig.security.bcrypt_cost)      { $bcryptCost = [int]$sdkConfig.security.bcrypt_cost }
    } catch { }
}

$pyCode = @'
import os, json, sqlite3, time, hashlib
try:
    import bcrypt
except Exception as err:
    print(json.dumps({"ok": False, "error": "bcrypt is not available: %s" % err}, ensure_ascii=True))
    raise SystemExit(1)

def emit(obj, code=0):
    print(json.dumps(obj, ensure_ascii=True))
    raise SystemExit(code)

action = os.environ.get("ACC_ACTION", "create")
conn = sqlite3.connect(os.environ.get("ACC_DB", "/data/sdk.db"), timeout=10)
conn.row_factory = sqlite3.Row
cur = conn.cursor()

try:
    if action == "list":
        rows = [dict(r) for r in cur.execute(
            "SELECT uid, name, email, type, epoch_created FROM accounts ORDER BY uid")]
        emit({"ok": True, "accounts": rows})

    name = (os.environ.get("ACC_NAME") or "").strip()
    email = (os.environ.get("ACC_EMAIL") or "").strip()
    password = os.environ.get("ACC_PASS") or ""
    cost = int(os.environ.get("ACC_COST") or "12")

    if not name or not password or not email:
        emit({"ok": False, "error": "name, email and password are required"})
    if cur.execute("SELECT 1 FROM accounts WHERE name = ?", (name,)).fetchone():
        emit({"ok": False, "error": "name_taken"})
    if cur.execute("SELECT 1 FROM accounts WHERE email = ?", (email,)).fetchone():
        emit({"ok": False, "error": "email_taken"})

    digest = hashlib.sha256(password.encode("utf-8")).hexdigest().encode("ascii")
    hashed = bcrypt.hashpw(digest, bcrypt.gensalt(rounds=cost)).decode("ascii")
    cur.execute(
        "INSERT INTO accounts (name, email, password, type, epoch_created) VALUES (?, ?, ?, 1, ?)",
        (name, email, hashed, int(time.time())))
    conn.commit()
    emit({"ok": True, "uid": cur.lastrowid, "name": name})
except SystemExit:
    raise
except Exception as err:
    emit({"ok": False, "error": "%s: %s" % (type(err).__name__, err)}, 1)
'@

if (-not $List) {
    Write-Step "Новая учётная запись"

    if (-not $Name) { $Name = Read-Host "Логин (латиница, 3-32 символа)" }
    $Name = $Name.Trim()
    if ($Name -notmatch '^[A-Za-z0-9_.-]{3,32}$') {
        throw "Логин должен быть 3-32 символа: латиница, цифры, точка, дефис или подчёркивание."
    }

    if (-not $Email) {
        $Email = Read-Host "Email (Enter — $Name@example.com)"
        if (-not $Email) { $Email = "$Name@example.com" }
    }
    $Email = $Email.Trim()
    if ($Email -notmatch '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$') {
        throw "Некорректный email: $Email"
    }

    if (-not $Password) {
        $Password = Read-PlainPassword "Пароль (минимум $minLen символов)"
        $again = Read-PlainPassword "Повторите пароль"
        if ($Password -ne $again) { throw "Пароли не совпадают." }
    }
    if ($Password.Length -lt $minLen) { throw "Пароль короче $minLen символов." }
}

$sdkData = Join-Path $ServerDir "sdk\data"
if (-not (Test-Path (Join-Path $sdkData "sdk.db"))) {
    throw "Не найден $sdkData\sdk.db — похоже, это не полный комплект."
}

docker info *> $null
if ($LASTEXITCODE -ne 0) {
    throw "Docker Desktop не запущен. Запустите его и повторите."
}

docker image inspect hk4e/sdk *> $null
if ($LASTEXITCODE -ne 0) {
    throw "Образ hk4e/sdk ещё не собран. Один раз запустите сервер (start-server.bat), потом повторите."
}

$env:ACC_ACTION = if ($List) { "list" } else { "create" }
$env:ACC_COST = "$bcryptCost"
$env:ACC_NAME = if ($List) { "" } else { $Name }
$env:ACC_EMAIL = if ($List) { "" } else { $Email }
$env:ACC_PASS = if ($List) { "" } else { $Password }

$runArgs = @(
    "run", "--rm", "-i",
    "-e", "ACC_DB=/data/sdk.db",
    "-e", "ACC_ACTION=$env:ACC_ACTION",
    "-e", "ACC_NAME=$env:ACC_NAME",
    "-e", "ACC_EMAIL=$env:ACC_EMAIL",
    "-e", "ACC_PASS=$env:ACC_PASS",
    "-e", "ACC_COST=$env:ACC_COST",
    "-v", "${sdkData}:/data",
    "hk4e/sdk", "python", "-"
)

try {
    if (-not $List) { Write-Host "  создаю учётку..." -ForegroundColor DarkGray }
    $raw = $pyCode | & docker @runArgs 2>$null
}
finally {
    $env:ACC_ACTION = $null
    $env:ACC_NAME = $null
    $env:ACC_EMAIL = $null
    $env:ACC_PASS = $null
    $env:ACC_COST = $null
}

$line = @($raw) | Where-Object { $_ -and $_.TrimStart().StartsWith("{") } | Select-Object -Last 1
if (-not $line) { throw "Docker не вернул результат. Проверьте, что Docker Desktop запущен." }
$result = $line | ConvertFrom-Json

if (-not $result.ok) {
    if ($List) { throw "Не удалось получить список учёток: $($result.error)" }
    switch ($result.error) {
        "name_taken"  { throw "Такая учётная запись уже есть. Выберите другой логин." }
        "email_taken" { throw "Этот email уже привязан к другой учётной записи." }
        default       { throw "Не удалось создать учётку: $($result.error)" }
    }
}

if ($List) {
    if (-not $result.accounts -or $result.accounts.Count -eq 0) {
        Write-Ok "Учётных записей пока нет."
        return
    }
    Write-Step "Учётные записи SDK"
    $result.accounts | ForEach-Object {
        $kind = if ($_.type -eq 1) { "обычная" } else { "гость" }
        $created = if ($_.epoch_created) {
            [DateTimeOffset]::FromUnixTimeSeconds([int64]$_.epoch_created).ToLocalTime().ToString("dd.MM.yyyy HH:mm")
        } else { "-" }
        [pscustomobject]@{
            UID      = $_.uid
            Логин    = if ($_.name) { $_.name } else { "(гость)" }
            Email    = if ($_.email) { $_.email } else { "-" }
            Тип      = $kind
            Создана  = $created
        }
    } | Format-Table -AutoSize
    return
}

Write-Ok "Учётка создана: $($result.name), uid $($result.uid)"
Write-Host "  Вход в игре: логин $($result.name), пароль — тот, что вы задали." -ForegroundColor DarkGray
Write-Host "  Игровой персонаж создастся при первом входе этим аккаунтом." -ForegroundColor DarkGray
