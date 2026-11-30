#!/usr/bin/env pwsh
# backup.ps1 - TiDB logical dump + optional uploads archive + sha256 manifest.
#
# Layout produced in backups/:
#   ctfd-<ts>-db.sql          mysqldump --databases (schema + data)
#   ctfd-<ts>-uploads.tar.gz  contents of /data/uploads (local stack only)
#   ctfd-<ts>.meta.json       sizes + sha256 + source host/db (no password)
#
# Retention: keeps the 7 newest ctfd-<ts> sets.
# Requires: Docker (the MySQL/CTFd client images are used so nothing needs to
# be installed on the host).
#
# Northflank has no uploads volume (challenge files live on Google Drive), so
# use -SkipUploads there to produce a database-only set:
#   scripts/backup.ps1 -SkipUploads
param([switch]$SkipUploads)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

function Fail([string]$Message) { Write-Host "ERROR: $Message" -ForegroundColor Red; exit 1 }

# --- read .env -------------------------------------------------------------
$envFile = Join-Path $Root ".env"
if (-not (Test-Path $envFile)) { Fail ".env not found. Run scripts/start.ps1 first." }
$line = Get-Content $envFile | Where-Object { $_ -match '^\s*DATABASE_URL=' } | Select-Object -First 1
if (-not $line) { Fail "DATABASE_URL missing from .env" }
$url = ($line -replace '^\s*DATABASE_URL\s*=\s*', '').Trim().Trim('"').Trim("'")

$m = [regex]::Match($url, '^mysql\+pymysql://(?<user>[^:/@]+)(?::(?<pass>[^@]*))?@(?<host>[^:/?]+)(?::(?<port>\d+))?/(?<db>[^?]+)')
if (-not $m.Success) { Fail "Cannot parse DATABASE_URL. Expected mysql+pymysql://user:pass@host:port/db?..." }
$dbUser = [System.Uri]::UnescapeDataString($m.Groups['user'].Value)
$dbPass = [System.Uri]::UnescapeDataString($m.Groups['pass'].Value)
$dbHost = $m.Groups['host'].Value
$dbPort = if ($m.Groups['port'].Success) { $m.Groups['port'].Value } else { "4000" }
$dbName = [System.Uri]::UnescapeDataString($m.Groups['db'].Value)
if ($dbName -notmatch '^[A-Za-z0-9_]+$') { Fail "Unsafe database name '$dbName' (only letters, digits, underscore)." }

$caFile = (Resolve-Path (Join-Path $Root "config\tidb-ca.pem")).Path
$backupDir = Join-Path $Root "backups"
New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
$backupDir = (Resolve-Path $backupDir).Path

$ts = Get-Date -Format "yyyyMMdd-HHmmss"
$dbNameOnDisk = "ctfd-$ts-db.sql"
$uplNameOnDisk = "ctfd-$ts-uploads.tar.gz"
$metaNameOnDisk = "ctfd-$ts.meta.json"
$dbOut = Join-Path $backupDir $dbNameOnDisk
$uplOut = Join-Path $backupDir $uplNameOnDisk
$metaOut = Join-Path $backupDir $metaNameOnDisk

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { Fail "docker not found on PATH" }
& docker info *> $null
if ($LASTEXITCODE -ne 0) { Fail "Docker daemon is not running. Start Docker Desktop and retry." }

# --- temp client config (keeps the password out of process arguments) ------
$cfgDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ctfd-backup-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
try {
    $cnf = @(
        "[client]",
        "host=$dbHost",
        "port=$dbPort",
        "protocol=TCP",
        "user=$dbUser",
        "password=$dbPass",
        "ssl-ca=/ca.pem",
        "ssl-mode=VERIFY_IDENTITY",
        "default-character-set=utf8mb4"
    ) -join "`n"
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $cfgDir "client.cnf"), $cnf, $utf8)

    Write-Host "[1/4] Dumping TiDB database '$dbName' at $dbHost`:$dbPort" -ForegroundColor Cyan
    & docker run --rm `
        -v "${cfgDir}:/cfg:ro" `
        -v "${backupDir}:/backup" `
        -v "${caFile}:/ca.pem:ro" `
        -e "DB_NAME=$dbName" `
        -e "OUT_FILE=$dbNameOnDisk" `
        mysql:8.0 `
        sh -c 'mysqldump --defaults-extra-file=/cfg/client.cnf --single-transaction --skip-lock-tables --set-gtid-purged=OFF --no-tablespaces --column-statistics=0 --hex-blob --skip-triggers --default-character-set=utf8mb4 --databases "$DB_NAME" > "/backup/$OUT_FILE"'
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $dbOut) -or (Get-Item $dbOut).Length -eq 0) {
        Fail "mysqldump failed or produced an empty file. Nothing usable was created."
    }

    Write-Host "[2/4] Archiving uploads from volume ctfd-data" -ForegroundColor Cyan
    $uplHash = $null
    $uplSize = 0
    if (-not $SkipUploads) {
        & docker run --rm `
            -v "ctfd-data:/data" `
            -v "${backupDir}:/backup" `
            -e "OUT_FILE=$uplNameOnDisk" `
            --entrypoint sh `
            ctfd/ctfd:3.8.9 `
            -c 'mkdir -p /data/uploads && tar -czf "/backup/$OUT_FILE" -C /data uploads'
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $uplOut) -or (Get-Item $uplOut).Length -eq 0) {
            Fail "uploads archive failed. Database dump is at $dbOut but this backup set is incomplete."
        }
        $uplHash = (Get-FileHash $uplOut -Algorithm SHA256).Hash
        $uplSize = (Get-Item $uplOut).Length
    } else {
        Write-Host "      Skipped (-SkipUploads): database-only backup, as on Northflank." -ForegroundColor Yellow
    }

    Write-Host "[3/4] Writing sha256 manifest" -ForegroundColor Cyan
    $dbHash = (Get-FileHash $dbOut -Algorithm SHA256).Hash
    $meta = [ordered]@{
        ts             = $ts
        created_utc    = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        engine         = "TiDB Cloud Serverless (MySQL protocol)"
        db_host        = $dbHost
        db_port        = $dbPort
        db_name        = $dbName
        db_file        = $dbNameOnDisk
        uploads_file   = if ($SkipUploads) { $null } else { $uplNameOnDisk }
        db_sha256      = $dbHash
        upl_sha256     = $uplHash
        db_size_bytes  = (Get-Item $dbOut).Length
        upl_size_bytes = $uplSize
        dump_tool      = "mysqldump (mysql:8.0 container)"
    }
    ($meta | ConvertTo-Json) | Set-Content -Path $metaOut -Encoding UTF8

    Write-Host "[4/4] Retention: keeping the 7 newest sets" -ForegroundColor Cyan
    $sets = Get-ChildItem $backupDir -Filter "ctfd-*-db.sql" | Sort-Object LastWriteTime -Descending
    $sets | Select-Object -Skip 7 | ForEach-Object {
        if ($_.Name -match '^ctfd-(.+)-db\.sql$') {
            $old = $Matches[1]
            Remove-Item (Join-Path $backupDir "ctfd-$old-db.sql")        -ErrorAction SilentlyContinue
            Remove-Item (Join-Path $backupDir "ctfd-$old-uploads.tar.gz") -ErrorAction SilentlyContinue
            Remove-Item (Join-Path $backupDir "ctfd-$old.meta.json")      -ErrorAction SilentlyContinue
        }
    }

    Write-Host "OK: backup set $ts" -ForegroundColor Green
    Write-Host "  DB      : $dbOut"
    Write-Host "            $((Get-Item $dbOut).Length) bytes, sha256 $($dbHash.Substring(0,16))..."
    if ($SkipUploads) {
        Write-Host "  Uploads : skipped (-SkipUploads)"
    } else {
        Write-Host "  Uploads : $uplOut"
        Write-Host "            $((Get-Item $uplOut).Length) bytes, sha256 $($uplHash.Substring(0,16))..."
    }
    Write-Host "  Manifest: $metaOut"
    Write-Host ""
    Write-Host "Copy backups/ to encrypted offline storage, then delete local copies."
    Write-Host "Restore with: scripts/restore.ps1 -Set $ts"
}
finally {
    # Remove the temporary credentials file no matter what happened.
    Remove-Item $cfgDir -Recurse -Force -ErrorAction SilentlyContinue
}
