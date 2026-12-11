
# =====================================================================
# APEX Pay - Start Application
# =====================================================================
#
# Usage:
#   .\scripts\start-all.ps1
#
# Starts:
#   Infrastructure : PostgreSQL + Keycloak (Docker)
#   Applications   : Local PowerShell windows
#
# Features:
#   - Displays execution plan.
#   - Checks Docker Desktop.
#   - Checks application ports.
#   - Identifies existing port owners.
#   - Requests confirmation.
#   - Starts infrastructure and waits for Keycloak.
#   - Launches applications in separate windows.
#   - Reports launched, skipped and failed services.
#   - Checks final port availability.
#
# Does not delete Docker volumes or existing application data.
# =====================================================================

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$composeFile = Join-Path $root "infra\docker-compose.yml"

$discovery = 'http://localhost:8081/realms/apexpay/.well-known/openid-configuration'

$apps = @(
    @{
        Name    = 'user-service'
        Port    = 8080
        Folder  = 'user-service'
        Title   = 'user-service :8080'
        Command = 'mvn spring-boot:run'
    },
    @{
        Name    = 'payment-service'
        Port    = 8000
        Folder  = 'payment-service'
        Title   = 'payment-service :8000'
        Command = 'if (-not (Test-Path .venv)) { python -m venv .venv }; .\.venv\Scripts\python.exe -m pip install -r requirements.txt; .\.venv\Scripts\python.exe -m uvicorn app.main:app --reload --port 8000'
    },
    @{
        Name    = 'customer-portal'
        Port    = 5173
        Folder  = 'customer-portal'
        Title   = 'customer-portal :5173'
        Command = 'if (-not (Test-Path .env)) { Copy-Item .env.example .env }; if (-not (Test-Path node_modules)) { npm install }; npm run dev'
    },
    @{
        Name    = 'admin-portal'
        Port    = 5174
        Folder  = 'admin-portal'
        Title   = 'admin-portal :5174'
        Command = 'if (-not (Test-Path .env)) { Copy-Item .env.example .env }; if (-not (Test-Path node_modules)) { npm install }; npm run dev'
    }
)

$infraServices = @('postgres', 'keycloak')

$startedApps = @()
$skippedApps = @()
$failedApps = @()
$launchedWindows = @()

# ---------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------

function Get-PortListeners([int]$port) {

    return @(
        Get-NetTCPConnection -LocalPort $port -State Listen `
            -ErrorAction SilentlyContinue
    )
}

function Get-PortOwner([int]$port) {

    $listeners = Get-PortListeners $port

    foreach ($listener in $listeners) {

        $processId = $listener.OwningProcess

        $process = Get-CimInstance Win32_Process `
            -Filter "ProcessId = $processId" `
            -ErrorAction SilentlyContinue

        if ($process) {

            $name = Split-Path $process.ExecutablePath -Leaf

            [PSCustomObject]@{
                PID         = $processId
                Name        = $name
                CommandLine = $process.CommandLine
            }
        }
    }
}

function Start-AppWindow(
    [string]$title,
    [string]$folder,
    [string]$command
) {

    $safeTitle = $title.Replace("'", "''")
    $safeFolder = $folder.Replace("'", "''")

    $script = "`$Host.UI.RawUI.WindowTitle = '$safeTitle'; Set-Location -LiteralPath '$safeFolder'; $command"

    return Start-Process powershell.exe `
        -ArgumentList @(
            '-NoExit',
            '-ExecutionPolicy',
            'Bypass',
            '-Command',
            $script
        ) `
        -PassThru `
        -ErrorAction Stop
}

# ---------------------------------------------------------------------
# 1. Header and execution mode
# ---------------------------------------------------------------------

Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "          APEX PAY START MANAGER" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan

Write-Host "`nExecution mode: LOCAL APPLICATIONS + DOCKER INFRASTRUCTURE" `
    -ForegroundColor Green

Write-Host "`nInfrastructure:"
Write-Host "  - PostgreSQL (Docker)"
Write-Host "  - Keycloak (Docker)"

Write-Host "`nApplications:"
Write-Host "  - User Service (Local)"
Write-Host "  - Payment Service (Local)"
Write-Host "  - Customer Portal (Local)"
Write-Host "  - Admin Portal (Local)"

# ---------------------------------------------------------------------
# 2. Check prerequisites
# ---------------------------------------------------------------------

Write-Host "`n[1] CHECKING PREREQUISITES" -ForegroundColor Cyan

if (-not (Test-Path $composeFile)) {
    Write-Host "FAILED: Docker Compose file not found." -ForegroundColor Red
    exit 1
}

try {
    $null = Get-Command docker -ErrorAction Stop
} catch {
    Write-Host "FAILED: Docker CLI is not installed or not in PATH." `
        -ForegroundColor Red
    exit 1
}

$ErrorActionPreference = 'Continue'
docker info --format "Docker Engine: {{.ServerVersion}}" 2>$null
$dockerExitCode = $LASTEXITCODE
$ErrorActionPreference = 'Stop'

if ($dockerExitCode -ne 0) {
    Write-Host "FAILED: Docker Desktop is not running." -ForegroundColor Red
    exit 1
}

Write-Host "Docker Desktop is available." -ForegroundColor Green

# ---------------------------------------------------------------------
# 3. Inspect existing infrastructure
# ---------------------------------------------------------------------

Write-Host "`n[2] CHECKING INFRASTRUCTURE" -ForegroundColor Cyan

$ErrorActionPreference = 'Continue'
$existingInfra = @(
    docker compose -f $composeFile ps --status running --services 2>$null
) | Where-Object { $_ }
$ErrorActionPreference = 'Stop'

foreach ($service in $infraServices) {

    if ($service -in $existingInfra) {
        Write-Host "RUNNING: $service" -ForegroundColor Green
    } else {
        Write-Host "NOT RUNNING: $service (will be started)" `
            -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------------
# 4. Inspect application ports
# ---------------------------------------------------------------------

Write-Host "`n[3] CHECKING APPLICATION PORTS" -ForegroundColor Cyan

$appPlan = @()

foreach ($app in $apps) {

    $owners = @(Get-PortOwner $app.Port)

    if ($owners.Count -gt 0) {

        Write-Host "`nSKIP: $($app.Name) | Port $($app.Port) is occupied" `
            -ForegroundColor Yellow

        foreach ($owner in $owners) {
            Write-Host "  Owner: $($owner.Name) | PID: $($owner.PID)" `
                -ForegroundColor DarkGray
        }

        $appPlan += [PSCustomObject]@{
            Name   = $app.Name
            Port   = $app.Port
            Action = 'Skip - Port occupied'
        }

    } else {

        Write-Host "AVAILABLE: $($app.Name) | Port $($app.Port)" `
            -ForegroundColor Green

        $appPlan += [PSCustomObject]@{
            Name   = $app.Name
            Port   = $app.Port
            Action = 'Start locally'
        }
    }
}

# ---------------------------------------------------------------------
# 5. Display execution plan
# ---------------------------------------------------------------------

Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "              START EXECUTION PLAN" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan

Write-Host "`nINFRASTRUCTURE TO START:" -ForegroundColor Yellow

foreach ($service in $infraServices) {
    if ($service -notin $existingInfra) {
        Write-Host "  - $service"
    } else {
        Write-Host "  - $service (already running)"
    }
}

Write-Host "`nAPPLICATION EXECUTION PLAN:" -ForegroundColor Yellow

foreach ($item in $appPlan) {

    if ($item.Action -eq 'Start locally') {
        Write-Host "  [START] $($item.Name) | Port $($item.Port)" `
            -ForegroundColor Green
    } else {
        Write-Host "  [SKIP]  $($item.Name) | Port $($item.Port)" `
            -ForegroundColor Yellow
    }
}

Write-Host "`nEach application will open in a separate PowerShell window."
Write-Host "Existing port owners will not be terminated."
Write-Host "Docker application containers will not be started by this script."

# ---------------------------------------------------------------------
# 6. Confirmation
# ---------------------------------------------------------------------

Write-Host "`n============================================" -ForegroundColor Cyan

$confirmation = Read-Host "Proceed with starting APEX Pay? (Y/N)"

if ($confirmation -notmatch '^(Y|YES)$') {

    Write-Host "`nOperation cancelled. Nothing was started." `
        -ForegroundColor Yellow
    exit 0
}

# ---------------------------------------------------------------------
# 7. Start infrastructure
# ---------------------------------------------------------------------

Write-Host "`n[4] STARTING DOCKER INFRASTRUCTURE" -ForegroundColor Cyan

$ErrorActionPreference = 'Continue'
docker compose -f $composeFile up -d
$composeExitCode = $LASTEXITCODE
$ErrorActionPreference = 'Stop'

if ($composeExitCode -ne 0) {

    Write-Host "FAILED: Docker Compose could not start infrastructure." `
        -ForegroundColor Red
    exit 1
}

Write-Host "Docker Compose command completed." -ForegroundColor Green

# ---------------------------------------------------------------------
# 8. Wait for Keycloak
# ---------------------------------------------------------------------

Write-Host "`n[5] WAITING FOR KEYCLOAK" -ForegroundColor Cyan

$deadline = (Get-Date).AddMinutes(3)
$keycloakReady = $false

while ((Get-Date) -lt $deadline) {

    try {

        Invoke-WebRequest -UseBasicParsing `
            -Uri $discovery `
            -TimeoutSec 3 | Out-Null

        $keycloakReady = $true
        break

    } catch {

        Start-Sleep -Seconds 3
    }
}

if ($keycloakReady) {

    Write-Host "READY: Keycloak discovery endpoint responded." `
        -ForegroundColor Green

} else {

    Write-Host "FAILED: Keycloak did not become ready within 3 minutes." `
        -ForegroundColor Red
    Write-Host "Check: docker logs apexpay-keycloak" -ForegroundColor Yellow
    exit 1
}

# ---------------------------------------------------------------------
# 9. Start local applications
# ---------------------------------------------------------------------

Write-Host "`n[6] STARTING APPLICATIONS" -ForegroundColor Cyan

foreach ($app in $apps) {

    $owners = @(Get-PortOwner $app.Port)

    if ($owners.Count -gt 0) {

        $skippedApps += $app.Name

        Write-Host "SKIPPED: $($app.Name) - port $($app.Port) is occupied." `
            -ForegroundColor Yellow

        continue
    }

    $folder = Join-Path $root $app.Folder

    if (-not (Test-Path $folder)) {

        $failedApps += $app.Name

        Write-Host "FAILED: $($app.Name) - directory not found." `
            -ForegroundColor Red

        continue
    }

    try {

        $window = Start-AppWindow `
            -title $app.Title `
            -folder $folder `
            -command $app.Command

        $startedApps += $app.Name

        $launchedWindows += [PSCustomObject]@{
            Name = $app.Name
            PID  = $window.Id
            Port = $app.Port
        }

        Write-Host "LAUNCHED: $($app.Name) | Window PID: $($window.Id)" `
            -ForegroundColor Green

    } catch {

        $failedApps += $app.Name

        Write-Host "FAILED: $($app.Name) - $($_.Exception.Message)" `
            -ForegroundColor Red
    }
}

# ---------------------------------------------------------------------
# 10. Final port verification
# ---------------------------------------------------------------------

Write-Host "`n[7] VERIFYING APPLICATION PORTS" -ForegroundColor Cyan

foreach ($app in $apps) {

    $deadline = (Get-Date).AddSeconds(45)
    $isListening = $false

    while ((Get-Date) -lt $deadline) {

        if ((Get-PortListeners $app.Port).Count -gt 0) {
            $isListening = $true
            break
        }

        Start-Sleep -Seconds 2
    }

    if ($isListening) {

        Write-Host "LISTENING: $($app.Name) | Port $($app.Port)" `
            -ForegroundColor Green

    } else {

        Write-Host "NOT LISTENING: $($app.Name) | Port $($app.Port)" `
            -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------------
# 11. Final execution report
# ---------------------------------------------------------------------

Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "              START SUMMARY" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan

Write-Host "`nAPPLICATION WINDOWS LAUNCHED:" -ForegroundColor Yellow

if ($launchedWindows.Count -gt 0) {

    foreach ($item in $launchedWindows) {
        Write-Host "  [LAUNCHED] $($item.Name) | PID: $($item.PID) | Port: $($item.Port)" `
            -ForegroundColor Green
    }

} else {
    Write-Host "  None"
}

Write-Host "`nAPPLICATIONS SKIPPED:" -ForegroundColor Yellow

if ($skippedApps.Count -gt 0) {
    foreach ($name in $skippedApps) {
        Write-Host "  [SKIPPED] $name" -ForegroundColor Yellow
    }
} else {
    Write-Host "  None"
}

Write-Host "`nAPPLICATIONS FAILED TO LAUNCH:" -ForegroundColor Yellow

if ($failedApps.Count -gt 0) {
    foreach ($name in $failedApps) {
        Write-Host "  [FAILED] $name" -ForegroundColor Red
    }
} else {
    Write-Host "  None"
}

Write-Host "`nAPPLICATION URLS:" -ForegroundColor Cyan
Write-Host "  Customer Portal : http://localhost:5173"
Write-Host "  Admin Portal    : http://localhost:5174"
Write-Host "  User Service    : http://localhost:8080/actuator/health"
Write-Host "  Payment Service : http://localhost:8000/docs"
Write-Host "  Keycloak Admin  : http://localhost:8081/admin"

Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "             START OPERATION COMPLETE" -ForegroundColor Cyan
Write-Host "============================================`n" -ForegroundColor Cyan

Write-Host "Note: LAUNCHED means a PowerShell window was opened." `
    -ForegroundColor DarkGray
Write-Host "LISTENING confirms a process owns the port, not full application health." `
    -ForegroundColor DarkGray
