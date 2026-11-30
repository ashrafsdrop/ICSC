#!/usr/bin/env pwsh
# health-check.ps1 - one-shot health probe; exit 0 = healthy, 1 = unhealthy.
$ErrorActionPreference = "Stop"
try {
    $r = Invoke-WebRequest -Uri "http://127.0.0.1:8000/healthcheck" -UseBasicParsing -TimeoutSec 8
    if ($r.StatusCode -eq 200) {
        Write-Host "HEALTH OK ($($r.StatusCode) $($r.Content))"
        exit 0
    }
    Write-Host "HEALTH FAIL: HTTP $($r.StatusCode) $($r.Content)" -ForegroundColor Red
    exit 1
} catch {
    Write-Host "HEALTH FAIL: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
