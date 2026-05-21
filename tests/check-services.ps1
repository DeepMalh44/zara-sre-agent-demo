<#
.SYNOPSIS
    Check health of all Zava Sports Store Azure services.
.DESCRIPTION
    Validates: AKS pods, PostgreSQL, Cosmos DB, Service Bus, Event Hub,
    Storage, Key Vault, VM, Web App, App Service Plan.
#>
param(
    [string]$ResourceGroup = "rg-order-processing-app",
    [string]$Suffix = "r6gb4a3yeuz6y"
)

$ErrorActionPreference = "Continue"
az account set --subscription f0d2c784-7d0e-4782-b092-cfe836ad97e5

Write-Host "`n╔══════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║  Zava Sports Store — Service Health Check ║" -ForegroundColor Cyan
Write-Host "╚══════════════════════════════════════════╝`n" -ForegroundColor Cyan

$pass = 0; $fail = 0

function Test-Service($name, $check) {
    try {
        $result = & $check
        if ($LASTEXITCODE -eq 0 -or $result) {
            Write-Host "  ✅ $name" -ForegroundColor Green
            $script:pass++
        } else { throw "failed" }
    } catch {
        Write-Host "  ❌ $name — $($_.Exception.Message)" -ForegroundColor Red
        $script:fail++
    }
}

# AKS Pods
Write-Host "── AKS (aks-orders-01) ──" -ForegroundColor Yellow
$pods = kubectl get pods -o json 2>&1 | ConvertFrom-Json
$pods.items | ForEach-Object {
    $ready = $_.status.containerStatuses[0].ready
    $name = $_.metadata.name
    if ($ready) { Write-Host "  ✅ $name" -ForegroundColor Green; $pass++ }
    else { Write-Host "  ❌ $name — not ready" -ForegroundColor Red; $fail++ }
}

# PostgreSQL
Write-Host "`n── PostgreSQL ──" -ForegroundColor Yellow
Test-Service "pg-orders-$Suffix" { az postgres flexible-server show -n "pg-orders-$Suffix" -g $ResourceGroup --query state -o tsv 2>&1 }

# Cosmos DB
Write-Host "`n── Cosmos DB ──" -ForegroundColor Yellow
Test-Service "cosmos-orders-$Suffix" { az cosmosdb show -n "cosmos-orders-$Suffix" -g $ResourceGroup --query documentEndpoint -o tsv 2>&1 }

# Service Bus
Write-Host "`n── Service Bus ──" -ForegroundColor Yellow
Test-Service "sb-orders-$Suffix" { az servicebus namespace show -n "sb-orders-$Suffix" -g $ResourceGroup --query status -o tsv 2>&1 }

# Event Hub
Write-Host "`n── Event Hub ──" -ForegroundColor Yellow
Test-Service "eh-orders-$Suffix" { az eventhubs namespace show -n "eh-orders-$Suffix" -g $ResourceGroup --query status -o tsv 2>&1 }

# Storage
Write-Host "`n── Storage ──" -ForegroundColor Yellow
Test-Service "storders$Suffix" { az storage account show -n "storders$Suffix" -g $ResourceGroup --query statusOfPrimary -o tsv 2>&1 }

# Key Vault
Write-Host "`n── Key Vault ──" -ForegroundColor Yellow
Test-Service "kv-orders-$Suffix" { az keyvault show -n "kv-orders-$Suffix" -g $ResourceGroup --query "properties.provisioningState" -o tsv 2>&1 }

# VM
Write-Host "`n── VM (fulfillment) ──" -ForegroundColor Yellow
Test-Service "vm-orders-fulfill" { az vm show -g $ResourceGroup -n vm-orders-fulfill -d --query powerState -o tsv 2>&1 }

# Web App
Write-Host "`n── Web App ──" -ForegroundColor Yellow
Test-Service "app-orders-web-$Suffix" { az webapp show -n "app-orders-web-$Suffix" -g $ResourceGroup --query state -o tsv 2>&1 }

# API health
Write-Host "`n── API (AKS) ──" -ForegroundColor Yellow
Test-Service "orders-api /health" { (Invoke-RestMethod "http://172.168.38.203/health" -TimeoutSec 10).status }

Write-Host "`n══════════════════════════════════════════" -ForegroundColor Cyan
Write-Host "  Results: $pass passed, $fail failed" -ForegroundColor $(if($fail -eq 0){"Green"}else{"Red"})
