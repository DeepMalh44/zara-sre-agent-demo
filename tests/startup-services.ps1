<#
.SYNOPSIS
    Start all Zava Sports Store services after overnight shutdown.
.DESCRIPTION
    Starts: PostgreSQL, AKS (verify), VM, Web App warmup, API warmup.
    Cost controls (#11, #26, #29) may stop PG/AKS/VM at midnight.
#>
param(
    [string]$ResourceGroup = "rg-order-processing-app",
    [string]$Suffix = "r6gb4a3yeuz6y"
)

$ErrorActionPreference = "Continue"
az account set --subscription f0d2c784-7d0e-4782-b092-cfe836ad97e5

Write-Host "`n╔══════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║  Zava Sports Store — Startup Services     ║" -ForegroundColor Cyan
Write-Host "╚══════════════════════════════════════════╝`n" -ForegroundColor Cyan

# 1. PostgreSQL
Write-Host "── Starting PostgreSQL ──" -ForegroundColor Yellow
az postgres flexible-server start -n "pg-orders-$Suffix" -g $ResourceGroup -o none 2>&1
Write-Host "  PG: $LASTEXITCODE" -ForegroundColor $(if($LASTEXITCODE -eq 0){"Green"}else{"Red"})

# 2. VM
Write-Host "`n── Starting VM ──" -ForegroundColor Yellow
az vm start -g $ResourceGroup -n vm-orders-fulfill -o none 2>&1
Write-Host "  VM: $LASTEXITCODE" -ForegroundColor $(if($LASTEXITCODE -eq 0){"Green"}else{"Red"})

# 3. AKS pods
Write-Host "`n── Checking AKS pods ──" -ForegroundColor Yellow
kubectl get pods -o wide 2>&1

# 4. Warm up API
Write-Host "`n── Warming up API ──" -ForegroundColor Yellow
try {
    $h = Invoke-RestMethod "http://172.168.38.203/health" -TimeoutSec 30
    Write-Host "  API health: $($h.status)" -ForegroundColor Green
} catch {
    Write-Host "  API not responding yet — pods may be starting" -ForegroundColor Yellow
}

# 5. Warm up Web App
Write-Host "`n── Warming up Web App ──" -ForegroundColor Yellow
try {
    $w = Invoke-RestMethod "https://app-orders-web-$Suffix.azurewebsites.net/health" -TimeoutSec 30
    Write-Host "  Web App: $($w.status)" -ForegroundColor Green
} catch {
    Write-Host "  Web App warming up..." -ForegroundColor Yellow
}

# 6. Ensure cost tags
Write-Host "`n── Ensuring CostControl=Ignore tags ──" -ForegroundColor Yellow
az postgres flexible-server update -n "pg-orders-$Suffix" -g $ResourceGroup --tags CostControl=Ignore -o none 2>&1
az aks update -n aks-orders-01 -g $ResourceGroup --tags CostControl=Ignore -o none 2>&1
Write-Host "  Tags applied" -ForegroundColor Green

Write-Host "`n✅ Startup complete. Run .\test-order-flow.ps1 to verify E2E." -ForegroundColor Green
