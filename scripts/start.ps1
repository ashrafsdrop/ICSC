#!/usr/bin/env pwsh
# start.ps1 - validate config, bootstrap the TiDB schema, start CTFd, health-check.
# Usage: powershell -ExecutionPolicy Bypass -File scripts/start.ps1
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

function Invoke-Compose {
    param([string[]]$ComposeArgs)
    & docker compose @ComposeArgs
    if ($LASTEXITCODE -ne 0) { throw "docker compose $($ComposeArgs -join ' ') failed" }
}

function New-Secret {
    $bytes = New-Object byte[] 64
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return [Convert]::ToBase64String($bytes)
}

function Write-Env([string]$Path, [string]$Text) {
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}

Write-Host "[1/4] Checking .env" -ForegroundColor Cyan
$envFile = Join-Path $Root ".env"
if (-not (Test-Path $envFile)) {
    Copy-Item (Join-Path $Root ".env.example") $envFile
    Write-Host "  Created .env from .env.example" -ForegroundColor Yellow
}
$raw = Get-Content $envFile -Raw
if ($raw -match "__SET_THIS_TO_A_RANDOM_128_CHAR_VALUE__") {
    $raw = $raw -replace "__SET_THIS_TO_A_RANDOM_128_CHAR_VALUE__", (New-Secret)
    Write-Env $envFile $raw
    Write-Host "  Generated a new SECRET_KEY in .env" -ForegroundColor Green
}
if ($raw -match "DATABASE_URL=.*(<PASSWORD>|<HOST>|<USER>)") {
    throw "DATABASE_URL in .env still has placeholders. Edit .env and re-run."
}
if ($raw -notmatch "DATABASE_URL=mysql\+pymysql://") {
    throw "DATABASE_URL in .env must start with mysql+pymysql:// (see .env.example)."
}

Invoke-Compose @("config", "--quiet")
Write-Host "  compose config valid" -ForegroundColor Green

Write-Host "[2/4] Bootstrapping TiDB schema (idempotent)" -ForegroundColor Cyan
# Creates all CTFd tables from the models and stamps the Alembic head.
# Exits immediately if the database is already initialised.
Invoke-Compose @("run", "--rm", "--no-deps", "--entrypoint", "python", "ctfd", "/opt/ctfd-bootstrap/bootstrap.py")

Write-Host "[3/4] Starting CTFd" -ForegroundColor Cyan
Invoke-Compose @("up", "-d")

Write-Host "[4/4] Waiting for /healthcheck (up to 180s)" -ForegroundColor Cyan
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
    Write-Host "  CTFd did not become healthy. Recent logs:" -ForegroundColor Red
    try { Invoke-Compose @("logs", "--tail=100", "ctfd") } catch { }
    throw "CTFd failed to start. Do not treat this as a successful deployment."
}

Write-Host "OK: CTFd is up on http://127.0.0.1:8000/" -ForegroundColor Green
Write-Host "    First visit: /setup to create the administrator account." -ForegroundColor Green
Write-Host "    Public access: put an HTTPS reverse proxy in front (docs/deployment.md)." -ForegroundColor Green
Invoke-Compose @("ps")
