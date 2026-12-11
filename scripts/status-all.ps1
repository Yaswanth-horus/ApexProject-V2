
# =====================================================================
# APEX Pay - Environment and Service Status
# =====================================================================
# Usage:
#   .\scripts\status-all.ps1
#
# Displays:
#   1. Docker Compose containers
#   2. Local processes listening on APEX ports
#   3. Overall Docker status
#
# Read-only: Does not start or stop anything.
# =====================================================================

$root = Split-Path -Parent $PSScriptRoot
$composeFile = Join-Path $root "infra\docker-compose.yml"

$ports = @{
    8080 = "User Service"
    8000 = "Payment Service"
    5173 = "Customer Portal"
    5174 = "Admin Portal"
    5432 = "PostgreSQL"
    8081 = "Keycloak"
}

Write-Host "`n========================================" -ForegroundColor Cyan
Write-Host " APEX PAY - CURRENT STATUS" -ForegroundColor Cyan
Write-Host "========================================`n" -ForegroundColor Cyan

# 1. Docker Compose containers
Write-Host "[1] DOCKER COMPOSE CONTAINERS" -ForegroundColor Yellow

if (Test-Path $composeFile) {
    docker compose -f $composeFile --profile apps ps -a
} else {
    Write-Host "Compose file not found: $composeFile" -ForegroundColor Red
}

# 2. Local processes listening on application ports
Write-Host "`n[2] LOCAL PORT LISTENERS" -ForegroundColor Yellow

foreach ($port in ($ports.Keys | Sort-Object)) {

    $listeners = @(
        Get-NetTCPConnection -LocalPort $port -State Listen `
            -ErrorAction SilentlyContinue
    )

    if ($listeners.Count -eq 0) {
        Write-Host "$port ($($ports[$port])) : Not listening" `
            -ForegroundColor DarkGray
        continue
    }

    foreach ($listener in $listeners) {
        $processId = $listener.OwningProcess
        $process = Get-CimInstance Win32_Process `
            -Filter "ProcessId = $processId" `
            -ErrorAction SilentlyContinue

        $processName = if ($process) {
            Split-Path $process.ExecutablePath -Leaf
        } else {
            "Unknown"
        }

        Write-Host "$port ($($ports[$port])) : LISTENING | PID: $processId | $processName" `
            -ForegroundColor Green

        if ($process -and $process.CommandLine) {
            Write-Host "   Command: $($process.CommandLine)" `
                -ForegroundColor DarkGray
        }
    }
}

# 3. Docker engine status
Write-Host "`n[3] DOCKER ENGINE" -ForegroundColor Yellow

docker info --format "Docker Engine: {{.ServerVersion}}"

Write-Host "`n========================================" -ForegroundColor Cyan
Write-Host " STATUS CHECK COMPLETE" -ForegroundColor Cyan
Write-Host "========================================`n" -ForegroundColor Cyan
