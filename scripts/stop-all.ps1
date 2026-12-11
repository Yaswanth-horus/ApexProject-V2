# APEX Pay Stop Manager
# Usage:
#   .\stop-all.ps1             Stop local apps and remove APEX containers.
#   .\stop-all.ps1 -KeepInfra  Stop local apps and app containers; preserve PostgreSQL and Keycloak.
# Docker volumes are never removed.

[CmdletBinding()]
param([switch]$KeepInfra)

$ErrorActionPreference = 'Stop'
$Root = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot)).TrimEnd('\')
$ComposeFile = Join-Path $Root 'infra\docker-compose.yml'

$Apps = @(
    @{ Name = 'user-service';    Port = 8080; Folder = 'user-service' }
    @{ Name = 'payment-service'; Port = 8000; Folder = 'payment-service' }
    @{ Name = 'customer-portal'; Port = 5173; Folder = 'customer-portal' }
    @{ Name = 'admin-portal';    Port = 5174; Folder = 'admin-portal' }
)
$AppServices = @('user-service','payment-service','customer-portal','admin-portal')
$InfraServices = @('postgres','keycloak')

$StoppedLocal = [Collections.Generic.List[object]]::new()
$FailedLocal = [Collections.Generic.List[object]]::new()
$StoppedDocker = [Collections.Generic.List[string]]::new()
$FailedDocker = [Collections.Generic.List[string]]::new()

function Write-Section([string]$Text) {
    Write-Host "`n[$Text]" -ForegroundColor Cyan
}

function Invoke-Docker([string[]]$Arguments) {
    $oldEap = $ErrorActionPreference
    $nativePref = Get-Variable PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue
    $oldNativePref = if ($nativePref) { [bool]$nativePref.Value } else { $null }
    try {
        $ErrorActionPreference = 'Continue'
        if ($null -ne $nativePref) { $PSNativeCommandUseErrorActionPreference = $false }
        $lines = @(& docker @Arguments 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
        [pscustomobject]@{ ExitCode = $code; Output = $lines }
    }
    catch {
        [pscustomobject]@{ ExitCode = -1; Output = @($_.Exception.Message) }
    }
    finally {
        $ErrorActionPreference = $oldEap
        if ($null -ne $nativePref) { $PSNativeCommandUseErrorActionPreference = $oldNativePref }
    }
}

function Get-ComposeServices([string]$Status) {
    $args = @('compose','-f',$ComposeFile,'--profile','apps','ps')
    if ($Status) { $args += @('--status',$Status) } else { $args += '--all' }
    $args += '--services'
    $result = Invoke-Docker $args
    if ($result.ExitCode -ne 0) { throw "Docker Compose inspection failed: $($result.Output -join ' ')" }
    return @($result.Output | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-ProcessInventory {
    try {
        return @(Get-CimInstance Win32_Process -ErrorAction Stop |
            Select-Object ProcessId,ParentProcessId,Name,ExecutablePath,CommandLine,CreationDate)
    }
    catch { throw "Cannot inspect Windows processes: $($_.Exception.Message)" }
}

function Get-ProcessById([int]$Id) {
    Get-CimInstance Win32_Process -Filter "ProcessId = $Id" -ErrorAction SilentlyContinue
}

function Get-LocalListeners {
    $found = foreach ($app in $Apps) {
        foreach ($connection in @(Get-NetTCPConnection -LocalPort $app.Port -State Listen -ErrorAction SilentlyContinue)) {
            [pscustomobject]@{ Service = $app.Name; Port = $app.Port; ProcessId = [int]$connection.OwningProcess }
        }
    }
    return @($found)
}

function Get-ProcessTargets([object[]]$Inventory) {
    $targets = @{}
    $queue = [Collections.Generic.Queue[object]]::new()
    $shells = @('powershell.exe','pwsh.exe','cmd.exe','conhost.exe')

    foreach ($app in $Apps) {
        $path = [IO.Path]::GetFullPath((Join-Path $Root $app.Folder)).TrimEnd('\')
        foreach ($p in $Inventory) {
            if ($p.Name -in $shells) { continue }
            $identityText = "$($p.ExecutablePath) $($p.CommandLine)"
            if ($identityText.IndexOf($path,[StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            $id = [int]$p.ProcessId
            if (-not $targets.ContainsKey($id)) {
                $target = [pscustomobject]@{
                    ProcessId = $id; ParentProcessId = [int]$p.ParentProcessId
                    Name = $p.Name; Service = $app.Name; Depth = 0
                    CreationDate = $p.CreationDate; Detection = 'Application project path'
                }
                $targets[$id] = $target
                $queue.Enqueue($target)
            }
        }
    }

    while ($queue.Count) {
        $parent = $queue.Dequeue()
        foreach ($child in @($Inventory | Where-Object { [int]$_.ParentProcessId -eq $parent.ProcessId })) {
            if ($child.Name -in $shells) { continue }
            $id = [int]$child.ProcessId
            if ($targets.ContainsKey($id)) { continue }
            $target = [pscustomobject]@{
                ProcessId = $id; ParentProcessId = [int]$child.ParentProcessId
                Name = $child.Name; Service = $parent.Service; Depth = $parent.Depth + 1
                CreationDate = $child.CreationDate; Detection = 'Application child process'
            }
            $targets[$id] = $target
            $queue.Enqueue($target)
        }
    }
    return @($targets.Values)
}

function Get-OrphanedUvicornWorkers {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Inventory,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Listeners,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$ExistingTargets
    )
    $found = @()
    foreach ($listener in @($Listeners | Where-Object Service -eq 'payment-service')) {
        $parentId = [int]$listener.ProcessId
        if (@($Inventory | Where-Object { [int]$_.ProcessId -eq $parentId }).Count) { continue }

        $workers = @($Inventory | Where-Object {
            $_.Name -ieq 'python.exe' -and
            [int]$_.ParentProcessId -eq $parentId -and
            $_.CommandLine -match 'multiprocessing\.spawn.*spawn_main|spawn_main.*multiprocessing\.spawn'
        })
        if (-not $workers.Count) { continue }

        $isUvicorn = $false
        try {
            $response = Invoke-WebRequest -Uri 'http://127.0.0.1:8000/openapi.json' `
                -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
            $isUvicorn = ([int]$response.StatusCode -eq 200 -and $response.Headers['Server'] -match 'uvicorn')
        }
        catch { $isUvicorn = $false }

        if (-not $isUvicorn) { continue }
        foreach ($worker in $workers) {
            $id = [int]$worker.ProcessId
            if (@($ExistingTargets | Where-Object ProcessId -eq $id).Count) { continue }
            $found += [pscustomobject]@{
                ProcessId = $id; ParentProcessId = $parentId; Name = $worker.Name
                Service = 'payment-service'; Depth = 1; CreationDate = $worker.CreationDate
                Detection = 'Verified orphaned Uvicorn worker'
            }
        }
    }
    return @($found)
}

function Test-TargetIdentity($Target) {
    $current = Get-ProcessById ([int]$Target.ProcessId)
    if (-not $current) { return 'Missing' }
    if ($Target.CreationDate -and $current.CreationDate -and
        ([string]$Target.CreationDate -ne [string]$current.CreationDate)) {
        return 'IdentityChanged'
    }
    return 'Match'
}

function Stop-LocalTarget($Target) {
    $identity = Test-TargetIdentity $Target
    if ($identity -eq 'Missing') { return $true }
    if ($identity -eq 'IdentityChanged') {
        Write-Host "SKIPPED: PID $($Target.ProcessId) has been reused." -ForegroundColor Yellow
        return $false
    }
    try {
        Stop-Process -Id $Target.ProcessId -Force -ErrorAction Stop
        for ($i = 0; $i -lt 10; $i++) {
            Start-Sleep -Milliseconds 200
            if (-not (Get-ProcessById ([int]$Target.ProcessId))) { return $true }
        }
        return $false
    }
    catch {
        if (-not (Get-ProcessById ([int]$Target.ProcessId))) { return $true }
        Write-Host "Could not stop PID $($Target.ProcessId): $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

# 1. Header and prerequisites
Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "             APEX PAY STOP MANAGER" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
if ($KeepInfra) {
    Write-Host 'Mode: stop local apps and Docker application services; preserve PostgreSQL and Keycloak.' -ForegroundColor Yellow
} else {
    Write-Host 'Mode: stop local apps and remove all APEX Compose containers. Volumes are preserved.' -ForegroundColor Yellow
}

Write-Section '1. CHECKING PREREQUISITES'
if (-not (Test-Path $ComposeFile)) { throw "Compose file not found: $ComposeFile" }
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw 'Docker CLI is unavailable.' }
$dockerInfo = Invoke-Docker @('info','--format','{{.ServerVersion}}')
if ($dockerInfo.ExitCode -ne 0) { throw "Docker Engine is unavailable: $($dockerInfo.Output -join ' ')" }
Write-Host "Docker Engine: $($dockerInfo.Output -join '')" -ForegroundColor Green

# 2. Discover local processes and listeners
Write-Section '2. SCANNING LOCAL APEX PROCESSES'
$inventory = @(Get-ProcessInventory)
$localTargets = @(Get-ProcessTargets $inventory)
$localListeners = @(Get-LocalListeners)
$orphaned = @(Get-OrphanedUvicornWorkers -Inventory $inventory -Listeners $localListeners -ExistingTargets $localTargets)
$localTargets += $orphaned

foreach ($target in $localTargets) {
    Write-Host ("FOUND: {0} | {1} | PID {2} | {3}" -f $target.Service,$target.Name,$target.ProcessId,$target.Detection) -ForegroundColor Green
}
if (-not $localTargets.Count) { Write-Host 'No local APEX application processes found.' -ForegroundColor DarkGray }

# 3. Discover Docker containers
Write-Section '3. SCANNING DOCKER CONTAINERS'
$allServices = @(Get-ComposeServices)
$runningServices = @(Get-ComposeServices 'running')
foreach ($service in $allServices) {
    if ($service -in $runningServices) { Write-Host "RUNNING: $service" -ForegroundColor Green }
    else { Write-Host "STOPPED: $service" -ForegroundColor DarkGray }
}
if (-not $allServices.Count) { Write-Host 'No APEX Compose containers found.' -ForegroundColor DarkGray }

# 4. Unidentified listeners are reported, never killed by port alone
Write-Section '4. CHECKING PORT OWNERSHIP'
$unresolvedListeners = @()
foreach ($listener in $localListeners) {
    $known = @($localTargets | Where-Object ProcessId -eq $listener.ProcessId).Count -gt 0
    if (-not $known -and $listener.Service -notin $runningServices) {
        $unresolvedListeners += $listener
        Write-Host "UNRESOLVED: $($listener.Service) | Port $($listener.Port) | PID $($listener.ProcessId). Will not terminate it." -ForegroundColor Yellow
    }
}
if (-not $unresolvedListeners.Count) { Write-Host 'No unidentified application port listeners.' -ForegroundColor Green }

# 5. Plan
if ($KeepInfra) {
    $dockerTargets = @($runningServices | Where-Object { $_ -in $AppServices })
    $preserved = @($runningServices | Where-Object { $_ -in $InfraServices })
} else {
    $dockerTargets = @($allServices)
    $preserved = @()
}

Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host '               EXECUTION PLAN' -ForegroundColor Cyan
Write-Host '============================================' -ForegroundColor Cyan
Write-Host "`nLOCAL PROCESSES TO STOP:" -ForegroundColor Yellow
if ($localTargets.Count) {
    foreach ($p in $localTargets) { Write-Host "  - $($p.Service) | PID $($p.ProcessId) | $($p.Name)" }
} else { Write-Host '  None' }

Write-Host "`nDOCKER SERVICES TO STOP:" -ForegroundColor Yellow
if ($dockerTargets.Count) { $dockerTargets | ForEach-Object { Write-Host "  - $_" } }
else { Write-Host '  None' }

Write-Host "`nDOCKER SERVICES TO PRESERVE:" -ForegroundColor Green
if ($preserved.Count) { $preserved | ForEach-Object { Write-Host "  - $_" } }
elseif ($KeepInfra) { Write-Host '  None currently running' }
Write-Host "`nDocker volumes will NOT be deleted." -ForegroundColor Green

$confirmation = Read-Host "`nProceed with this stop operation? (Y/N)"
if ($confirmation -notmatch '^(Y|YES)$') {
    Write-Host 'Operation cancelled. Nothing was stopped.' -ForegroundColor Yellow
    return
}

# 6. Stop local processes, children before parents
Write-Section '5. STOPPING LOCAL PROCESSES'
foreach ($target in @($localTargets | Sort-Object Depth -Descending)) {
    if (Stop-LocalTarget $target) {
        $StoppedLocal.Add($target)
        Write-Host "STOPPED: $($target.Service) | PID $($target.ProcessId)" -ForegroundColor Green
    } else {
        $FailedLocal.Add($target)
        Write-Host "FAILED: $($target.Service) | PID $($target.ProcessId)" -ForegroundColor Red
    }
}
if (-not $localTargets.Count) { Write-Host 'No local processes required stopping.' }

# 7. Stop Docker services
Write-Section '6. STOPPING DOCKER SERVICES'
if ($KeepInfra) {
    if ($dockerTargets.Count) {
        $dockerArgs = @('compose','-f',$ComposeFile,'--profile','apps','stop') + $dockerTargets
        $dockerResult = Invoke-Docker $dockerArgs
        if ($dockerResult.ExitCode -eq 0) {
            foreach ($service in $dockerTargets) { $StoppedDocker.Add($service) }
            Write-Host 'Docker application services stopped.' -ForegroundColor Green
        } else {
            foreach ($service in $dockerTargets) { $FailedDocker.Add($service) }
            Write-Host "Docker stop failed: $($dockerResult.Output -join ' ')" -ForegroundColor Red
        }
    } else { Write-Host 'No running Docker application services to stop.' -ForegroundColor DarkGray }
} else {
    $dockerResult = Invoke-Docker @('compose','-f',$ComposeFile,'--profile','apps','down')
    if ($dockerResult.ExitCode -eq 0) {
        foreach ($service in $dockerTargets) { $StoppedDocker.Add($service) }
        Write-Host 'Docker Compose project stopped; containers and project network removed.' -ForegroundColor Green
    } else {
        foreach ($service in $dockerTargets) { $FailedDocker.Add($service) }
        Write-Host "Docker Compose shutdown failed: $($dockerResult.Output -join ' ')" -ForegroundColor Red
    }
}

# 8. Verify both local and Docker state independently
Write-Section '7. VERIFYING FINAL STATE'
Start-Sleep -Seconds 2
$localVerificationSucceeded = $true
$dockerVerificationSucceeded = $true
$remainingLocal = @()
$remainingListeners = @()
$remainingRunning = @()

try {
    $finalInventory = @(Get-ProcessInventory)
    $remainingLocal = @(Get-ProcessTargets $finalInventory)
    $finalListeners = @(Get-LocalListeners)
    $remainingLocal += @(Get-OrphanedUvicornWorkers -Inventory $finalInventory -Listeners $finalListeners -ExistingTargets $remainingLocal)
} catch {
    $localVerificationSucceeded = $false
    Write-Host "WARNING: Local verification failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

try { $remainingRunning = @(Get-ComposeServices 'running') }
catch {
    $dockerVerificationSucceeded = $false
    Write-Host "WARNING: Docker verification failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

if ($localVerificationSucceeded) {
    foreach ($listener in $finalListeners) {
        $known = @($remainingLocal | Where-Object ProcessId -eq $listener.ProcessId).Count -gt 0
        if (-not $known -and $listener.Service -notin $remainingRunning) { $remainingListeners += $listener }
    }
}

$unexpectedRunning = @($remainingRunning | Where-Object { -not ($KeepInfra -and $_ -in $InfraServices) })

Write-Host "`nLOCAL PROCESSES STILL RUNNING:" -ForegroundColor Yellow
if ($remainingLocal.Count) {
    foreach ($p in $remainingLocal) { Write-Host "  STILL RUNNING: $($p.Service) | PID $($p.ProcessId)" -ForegroundColor Red }
} elseif ($localVerificationSucceeded) { Write-Host '  None' -ForegroundColor Green }

if ($remainingListeners.Count) {
    foreach ($l in $remainingListeners) { Write-Host "  PORT STILL LISTENING: $($l.Service) | Port $($l.Port) | PID $($l.ProcessId)" -ForegroundColor Red }
} elseif ($localVerificationSucceeded) { Write-Host 'All monitored application ports are clear.' -ForegroundColor Green }

Write-Host "`nDOCKER SERVICES STILL RUNNING:" -ForegroundColor Yellow
if ($remainingRunning.Count) {
    foreach ($service in $remainingRunning) {
        if ($KeepInfra -and $service -in $InfraServices) { Write-Host "  [PRESERVED] $service" -ForegroundColor Green }
        else { Write-Host "  [UNEXPECTED] $service" -ForegroundColor Red }
    }
} elseif ($dockerVerificationSucceeded) { Write-Host '  None' -ForegroundColor Green }

# 9. Summary
Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host '                 STOP SUMMARY' -ForegroundColor Cyan
Write-Host '============================================' -ForegroundColor Cyan
Write-Host "`nLOCAL PROCESSES STOPPED: $($StoppedLocal.Count)" -ForegroundColor Green
Write-Host "LOCAL PROCESSES FAILED:  $($FailedLocal.Count)" -ForegroundColor $(if ($FailedLocal.Count) { 'Red' } else { 'Green' })
Write-Host "DOCKER SERVICES STOPPED: $($StoppedDocker.Count)" -ForegroundColor Green
Write-Host "DOCKER SERVICES FAILED:  $($FailedDocker.Count)" -ForegroundColor $(if ($FailedDocker.Count) { 'Red' } else { 'Green' })
Write-Host "UNRESOLVED PRE-STOP LISTENERS: $($unresolvedListeners.Count)" -ForegroundColor Yellow
Write-Host 'DATA PROTECTION: Docker volumes and database data were not deleted.' -ForegroundColor Green

$hasFailures = $FailedLocal.Count -gt 0 -or $FailedDocker.Count -gt 0 -or
    $remainingLocal.Count -gt 0 -or $remainingListeners.Count -gt 0 -or $unexpectedRunning.Count -gt 0

if (-not $localVerificationSucceeded -or -not $dockerVerificationSucceeded) {
    Write-Host "`nRESULT: VERIFICATION INCOMPLETE" -ForegroundColor Yellow
} elseif ($hasFailures) {
    Write-Host "`nRESULT: COMPLETED WITH WARNINGS OR FAILURES" -ForegroundColor Yellow
} else {
    Write-Host "`nRESULT: SUCCESS" -ForegroundColor Green
}
Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host '             STOP OPERATION FINISHED' -ForegroundColor Cyan
Write-Host '============================================' -ForegroundColor Cyan
