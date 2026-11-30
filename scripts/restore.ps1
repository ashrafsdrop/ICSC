#!/usr/bin/env pwsh
# restore.ps1 - restore a backup set created by scripts/backup.ps1.
#
# Usage:
#   scripts/restore.ps1                     # restore the newest set in backups/
#   scripts/restore.ps1 -Set 20261201-101500
#   scripts/restore.ps1 -SkipUploads        # database-only, keep local service control
#   scripts/restore.ps1 -Remote             # database-only and skip docker compose
#                                           # start/stop (Northflank production DB)
#
# Safety: takes a fresh pre-restore dump first and aborts if that dump fails.
# The current database is dropped and recreated, so stop writing to the CTF
# before running this. Uploads are replaced as well unless -SkipUploads is
# used or the set was created database-only.
param([string]$Set, [switch]$SkipUploads, [switch]$Remote)
if ($Remote) { $SkipUploads = $true }
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

function Fail([string]$Message) { Write-Host "ERROR: $Message" -ForegroundColor Red; exit 1 }

# --- read .env -------------------------------------------------------------
$envFile = Join-Path $Root ".env"
if (-not (Test-Path $envFile)) { Fail ".env not found." }
$line = Get-Content $envFile | Where-Object { $_ -match '^\s*DATABASE_URL=' } | Select-Object -First 1
if (-not $line) { Fail "DATABASE_URL missing from .env" }
$url = ($line -replace '^\s*DATABASE_URL\s*=\s*', '').Trim().Trim('"').Trim("'")
$m = [regex]::Match($url, '^mysql\+pymysql://(?<user>[^:/@]+)(?::(?<pass>[^@]*))?@(?<host>[^:/?]+)(?::(?<port>\d+))?/(?<db>[^?]+)')
if (-not $m.Success) { Fail "Cannot parse DATABASE_URL." }
$dbUser = [System.Uri]::UnescapeDataString($m.Groups['user'].Value)
$dbPass = [System.Uri]::UnescapeDataString($m.Groups['pass'].Value)
$dbHost = $m.Groups['host'].Value
$dbPort = if ($m.Groups['port'].Success) { $m.Groups['port'].Value } else { "4000" }
$dbName = [System.Uri]::UnescapeDataString($m.Groups['db'].Value)
if ($dbName -notmatch '^[A-Za-z0-9_]+$') { Fail "Unsafe database name '$dbName'." }

$backupDir = Join-Path $Root "backups"
if (-not (Test-Path $backupDir)) { Fail "backups/ not found. Run scripts/backup.ps1 first." }
$backupDir = (Resolve-Path $backupDir).Path

if (-not $Set) {
    $latest = Get-ChildItem $backupDir -Filter "ctfd-*-db.sql" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) { Fail "no backup sets found in backups/" }
    if ($latest.Name -match '^ctfd-(.+)-db\.sql$') { $Set = $Matches[1] } else { Fail "cannot parse backup filename" }
    Write-Host "Restoring newest set: $Set" -ForegroundColor Cyan
}

$dbNameOnDisk = "ctfd-$Set-db.sql"
$uplNameOnDisk = "ctfd-$Set-uploads.tar.gz"
$metaNameOnDisk = "ctfd-$Set.meta.json"
$dbFile = Join-Path $backupDir $dbNameOnDisk
$uplFile = Join-Path $backupDir $uplNameOnDisk
$metaFile = Join-Path $backupDir $metaNameOnDisk
if (-not (Test-Path $dbFile)) { Fail "backup set $Set is missing $dbNameOnDisk" }

$meta = $null
if (Test-Path $metaFile) { $meta = Get-Content $metaFile -Raw | ConvertFrom-Json }

$restoreUploads = -not $SkipUploads
if ($restoreUploads -and $meta -and $null -eq $meta.uploads_file) {
    Write-Host "This set is database-only; uploads will be skipped." -ForegroundColor Yellow
    $restoreUploads = $false
}
if ($restoreUploads -and -not (Test-Path $uplFile)) {
    Fail "backup set $Set is incomplete (missing uploads.tar.gz). Use -SkipUploads for a database-only restore."
}

# --- integrity check -------------------------------------------------------
if ($meta) {
    $actualDb = (Get-FileHash $dbFile -Algorithm SHA256).Hash
    if ($actualDb.ToUpperInvariant() -ne ([string]$meta.db_sha256).ToUpperInvariant()) {
        Fail "database dump sha256 mismatch - refusing to restore a corrupted file"
    }
    if ($restoreUploads) {
        $actualUpl = (Get-FileHash $uplFile -Algorithm SHA256).Hash
        if ($actualUpl.ToUpperInvariant() -ne ([string]$meta.upl_sha256).ToUpperInvariant()) {
            Fail "uploads archive sha256 mismatch - refusing to restore a corrupted file"
        }
    }
    Write-Host "Integrity checks passed (sha256 matches manifest)." -ForegroundColor Green
} else {
    Write-Host "WARNING: no .meta.json for this set; skipping sha256 verification." -ForegroundColor Yellow
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { Fail "docker not found on PATH" }
& docker info *> $null
if ($LASTEXITCODE -ne 0) { Fail "Docker daemon is not running." }

$caFile = (Resolve-Path (Join-Path $Root "config\tidb-ca.pem")).Path
$cfgDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ctfd-restore-" + [guid]::NewGuid().ToString("N"))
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

    $ts = Get-Date -Format "yyyyMMdd-HHmmss"
    $preName = "pre-restore-$ts-db.sql"
    $total = 3
    if (-not $Remote) { $total += 2 }
    if ($restoreUploads) { $total += 1 }
    $step = 1

    Write-Host "[$step/$total] Safety dump of current database -> backups/$preName" -ForegroundColor Cyan
    & docker run --rm `
        -v "${cfgDir}:/cfg:ro" `
        -v "${backupDir}:/backup" `
        -v "${caFile}:/ca.pem:ro" `
        -e "DB_NAME=$dbName" -e "OUT_FILE=$preName" `
        mysql:8.0 `
        sh -c 'mysqldump --defaults-extra-file=/cfg/client.cnf --single-transaction --skip-lock-tables --set-gtid-purged=OFF --no-tablespaces --column-statistics=0 --hex-blob --skip-triggers --default-character-set=utf8mb4 --databases "$DB_NAME" > "/backup/$OUT_FILE"'
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path (Join-Path $backupDir $preName))) {
        Fail "pre-restore safety dump failed. Aborting without touching the database."
    }
    $step++

    if (-not $Remote) {
        Write-Host "[$step/$total] Stopping CTFd" -ForegroundColor Cyan
        & docker compose stop ctfd
        if ($LASTEXITCODE -ne 0) { Fail "docker compose stop failed" }
        $step++
    } else {
        Write-Host "      Remote mode: pause the Northflank service before the drop if it is live." -ForegroundColor Yellow
    }

    Write-Host "[$step/$total] Recreating database '$dbName' (empty, utf8mb4)" -ForegroundColor Cyan
    & docker run --rm `
        -v "${cfgDir}:/cfg:ro" `
        -e "DB_NAME=$dbName" `
        mysql:8.0 `
        sh -c 'mysql --defaults-extra-file=/cfg/client.cnf -e "DROP DATABASE IF EXISTS $DB_NAME; CREATE DATABASE $DB_NAME CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"'
    if ($LASTEXITCODE -ne 0) { Fail "could not drop/recreate database $dbName" }
    $step++

    Write-Host "[$step/$total] Importing dump $dbNameOnDisk" -ForegroundColor Cyan
    & docker run --rm `
        -v "${cfgDir}:/cfg:ro" `
        -v "${backupDir}:/backup" `
        -e "IN_FILE=$dbNameOnDisk" `
        mysql:8.0 `
        sh -c 'mysql --defaults-extra-file=/cfg/client.cnf < "/backup/$IN_FILE"'
    if ($LASTEXITCODE -ne 0) { Fail "database import failed. Current data is in backups/$preName" }
    $step++

    $headOut = & docker run --rm `
        -v "${cfgDir}:/cfg:ro" `
        -e "DB_NAME=$dbName" `
        mysql:8.0 `
        sh -c 'mysql --defaults-extra-file=/cfg/client.cnf -N -D "$DB_NAME" -e "SELECT version_num FROM alembic_version"'
    if ($LASTEXITCODE -ne 0) { Fail "post-import check failed (alembic_version not readable)" }
    $head = ($headOut | Select-Object -First 1)
    Write-Host "      Alembic revision now: $head" -ForegroundColor Gray

    if ($restoreUploads) {
        Write-Host "[$step/$total] Restoring uploads" -ForegroundColor Cyan
        & docker run --rm `
            -v "ctfd-data:/data" `
            -v "${backupDir}:/backup" `
            -e "IN_FILE=$uplNameOnDisk" `
            --entrypoint sh ctfd/ctfd:3.8.9 `
            -c 'rm -rf /data/uploads && mkdir -p /data && tar -xzf "/backup/$IN_FILE" -C /data'
        if ($LASTEXITCODE -ne 0) { Fail "uploads restore failed. Database was restored; pre-restore dump is at backups/$preName" }
        $step++
    } else {
        Write-Host "      Uploads skipped (database-only restore)." -ForegroundColor Yellow
    }

    if ($Remote) {
        Write-Host "DATABASE RESTORED (remote mode). Uploads were skipped." -ForegroundColor Green
        Write-Host "Resume/redeploy the Northflank service, then verify /healthcheck and admin login." -ForegroundColor Green
    } else {
        Write-Host "[$step/$total] Starting CTFd" -ForegroundColor Cyan
        & docker compose up -d
        if ($LASTEXITCODE -ne 0) { Fail "docker compose up failed" }

        $deadline = (Get-Date).AddSeconds(180)
        $ok = $false
        while ($deadline -gt (Get-Date)) {
            try {
                $r = Invoke-WebRequest -Uri "http://127.0.0.1:8000/healthcheck" -UseBasicParsing -TimeoutSec 5
                if ($r.StatusCode -eq 200) { $ok = $true; break }
            } catch { }
            Start-Sleep -Seconds 3
        }
        if (-not $ok) {
            Write-Host "Restore completed but /healthcheck did not return 200. Logs:" -ForegroundColor Red
            try { & docker compose logs --tail=100 ctfd } catch { }
            Fail "restore finished but the application is unhealthy. Do not treat this as success."
        }

        if ($restoreUploads) {
            Write-Host "RESTORE OK: database and uploads restored; /healthcheck is green." -ForegroundColor Green
        } else {
            Write-Host "RESTORE OK: database restored (uploads skipped); /healthcheck is green." -ForegroundColor Green
        }
    }
    Write-Host "Safety dump from before the restore: backups/$preName" -ForegroundColor Gray
    if ($head -and ($head -ne "48d8250d19bd")) {
        Write-Host "NOTE: expected Alembic head 48d8250d19bd for CTFd 3.8.9, found '$head'. The dump may come from another CTFd version." -ForegroundColor Yellow
    }
}
finally {
    Remove-Item $cfgDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item variable:preName -ErrorAction SilentlyContinue
}
