#!/usr/bin/env pwsh
# stop.ps1 - stop CTFd. Uploads/logs on the ctfd-data volume and TiDB data survive.
$ErrorActionPreference = "Stop"
Set-Location (Split-Path -Parent $PSScriptRoot)
docker compose down
if ($LASTEXITCODE -ne 0) { throw "docker compose down failed" }
Write-Host "CTFd stopped. Named volume 'ctfd-data' and the TiDB database are intact."
Write-Host "Verify with: docker volume inspect ctfd-data"
