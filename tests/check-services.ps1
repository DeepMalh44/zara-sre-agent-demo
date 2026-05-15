<#
.SYNOPSIS
    Check if all Azure services for the Order Processing App are active/ready.

.DESCRIPTION
    Queries every backing service and reports status:
      PostgreSQL Flexible Server, Cosmos DB, Redis Cache, Service Bus,
      Event Hub, Storage Account, Key Vault, App Service (API + Web),
      Function App, AKS cluster, APIM, Application Insights, Log Analytics,
      NAT Gateway, VNet/NSG.

.PARAMETER ResourceGroup
    Target resource group (default: rg-order-processing-app)

.PARAMETER Suffix
    Resource name suffix. Auto-detected if omitted.

.EXAMPLE
    .\check-services.ps1
    .\check-services.ps1 -Suffix "r6gb4a3yeuz6y"
#>

param(
    [string] $ResourceGroup = "rg-order-processing-app",
    [string] $Suffix = ""
)

$ErrorActionPreference = "Continue"

# ── Auto-detect suffix ──
if (-not $Suffix) {
    $Suffix = az resource list -g $ResourceGroup --query "[?type=='Microsoft.Web/sites' && contains(name,'api')].name" -o tsv 2>$null |
        ForEach-Object { $_ -replace 'app-orders-api-', '' }
    if (-not $Suffix) {
        Write-Host "ERROR: Could not detect suffix. Pass -Suffix parameter." -ForegroundColor Red
        exit 1
    }
}

# ── Resource names ──
$resources = @{
    PostgreSQL      = "pg-orders-$Suffix"
    CosmosDB        = "cosmos-orders-$Suffix"
    Redis           = "redis-orders-$Suffix"
    ServiceBus      = "sb-orders-$Suffix"
    EventHub        = "eh-orders-$Suffix"
    Storage         = "storders$($Suffix -replace '-','')"
    KeyVault        = "kv-orders-$Suffix"
    ApiApp          = "app-orders-api-$Suffix"
    WebApp          = "app-orders-web-$Suffix"
    FunctionApp     = "func-orders-$Suffix"
    AKS             = "aks-orders-01"
    APIM            = "apim-orders-$Suffix"
    AppInsights     = "ai-orders-01"
    LogAnalytics    = "law-orders-01"
    VNet            = "vnet-orders"
    NSG             = "nsg-orders"
    NATGateway      = "nat-orders"
}

$ApiUrl = "https://app-orders-api-$Suffix.azurewebsites.net"
$WebUrl = "https://app-orders-web-$Suffix.azurewebsites.net"

Write-Host ""
Write-Host "============================================" -ForegroundColor Cyan
Write-Host " Order Processing App — Service Health Check" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  Resource Group: $ResourceGroup"
Write-Host "  Suffix:         $Suffix"
Write-Host "  Timestamp:      $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host ""

$checks  = 0
$healthy = 0
$issues  = @()

function Check-Service {
    param(
        [string] $Name,
        [scriptblock] $Test
    )
    $script:checks++
    Write-Host -NoNewline "  [$script:checks] $($Name.PadRight(35))"
    try {
        $result = & $Test
        if ($result.ok) {
            Write-Host "OK" -ForegroundColor Green -NoNewline
            Write-Host "  $($result.detail)" -ForegroundColor DarkGray
            $script:healthy++
        } else {
            Write-Host "DOWN" -ForegroundColor Red -NoNewline
            Write-Host "  $($result.detail)" -ForegroundColor Yellow
            $script:issues += @{ Service = $Name; Detail = $result.detail }
        }
    } catch {
        Write-Host "ERROR" -ForegroundColor Red -NoNewline
        Write-Host "  $($_.Exception.Message)" -ForegroundColor Yellow
        $script:issues += @{ Service = $Name; Detail = $_.Exception.Message }
    }
}

# ══════════════════════════════════════════
# Compute & App Services
# ══════════════════════════════════════════
Write-Host "── Compute & App Services ──" -ForegroundColor Yellow

Check-Service "API App Service" {
    $state = az webapp show -n $resources.ApiApp -g $ResourceGroup --query state -o tsv 2>$null
    @{ ok = ($state -eq "Running"); detail = "state=$state" }
}

Check-Service "Web App Service" {
    $state = az webapp show -n $resources.WebApp -g $ResourceGroup --query state -o tsv 2>$null
    @{ ok = ($state -eq "Running"); detail = "state=$state" }
}

Check-Service "Function App" {
    $state = az functionapp show -n $resources.FunctionApp -g $ResourceGroup --query state -o tsv 2>$null
    @{ ok = ($state -eq "Running"); detail = "state=$state" }
}

Check-Service "Function (process_order loaded)" {
    $funcs = az functionapp function list -n $resources.FunctionApp -g $ResourceGroup --query "[].name" -o tsv 2>$null
    $loaded = ($funcs -match "process_order")
    @{ ok = [bool]$loaded; detail = if ($loaded) { "function registered" } else { "NOT loaded — functions: $funcs" } }
}

Check-Service "API health endpoint" {
    try {
        $r = Invoke-RestMethod "$ApiUrl/health" -TimeoutSec 10
        @{ ok = ($r.status -eq "ok"); detail = "status=$($r.status)" }
    } catch {
        @{ ok = $false; detail = $_.Exception.Message }
    }
}

Check-Service "Web health endpoint" {
    try {
        $r = Invoke-RestMethod "$WebUrl/health" -TimeoutSec 10
        @{ ok = ($r.status -eq "ok"); detail = "status=$($r.status)" }
    } catch {
        @{ ok = $false; detail = $_.Exception.Message }
    }
}

Check-Service "AKS cluster" {
    $info = az aks show -n $resources.AKS -g $ResourceGroup --query "{state:provisioningState,power:powerState.code}" -o json 2>$null | ConvertFrom-Json
    $ok = ($info.state -eq "Succeeded" -and $info.power -eq "Running")
    @{ ok = $ok; detail = "provisioning=$($info.state), power=$($info.power)" }
}

Check-Service "APIM" {
    $info = az apim show -n $resources.APIM -g $ResourceGroup --query "{state:provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

# ══════════════════════════════════════════
# Databases
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Databases ──" -ForegroundColor Yellow

Check-Service "PostgreSQL Flexible Server" {
    $info = az postgres flexible-server show -n $resources.PostgreSQL -g $ResourceGroup --query "{state:state}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Ready"); detail = "state=$($info.state)" }
}

Check-Service "Cosmos DB" {
    $info = az cosmosdb show -n $resources.CosmosDB -g $ResourceGroup --query "{state:provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

Check-Service "Redis Cache" {
    $info = az redis show -n $resources.Redis -g $ResourceGroup --query "{state:provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

# ══════════════════════════════════════════
# Messaging
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Messaging ──" -ForegroundColor Yellow

Check-Service "Service Bus namespace" {
    $info = az servicebus namespace show -n $resources.ServiceBus -g $ResourceGroup --query "{state:provisioningState,status:status}" -o json 2>$null | ConvertFrom-Json
    $ok = ($info.state -eq "Succeeded" -and $info.status -eq "Active")
    @{ ok = $ok; detail = "provisioning=$($info.state), status=$($info.status)" }
}

Check-Service "Service Bus queue (orders-new)" {
    $info = az servicebus queue show --namespace-name $resources.ServiceBus -g $ResourceGroup --name orders-new --query "{status:status,active:countDetails.activeMessageCount,dl:countDetails.deadLetterMessageCount}" -o json 2>$null | ConvertFrom-Json
    $ok = ($info.status -eq "Active")
    @{ ok = $ok; detail = "status=$($info.status), active=$($info.active), deadLetter=$($info.dl)" }
}

Check-Service "Event Hub namespace" {
    $info = az eventhubs namespace show -n $resources.EventHub -g $ResourceGroup --query "{state:provisioningState,status:status}" -o json 2>$null | ConvertFrom-Json
    $ok = ($info.state -eq "Succeeded" -and $info.status -eq "Active")
    @{ ok = $ok; detail = "provisioning=$($info.state), status=$($info.status)" }
}

# ══════════════════════════════════════════
# Storage & Secrets
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Storage & Secrets ──" -ForegroundColor Yellow

Check-Service "Storage Account" {
    $info = az storage account show -n $resources.Storage -g $ResourceGroup --query "{state:provisioningState,status:statusOfPrimary}" -o json 2>$null | ConvertFrom-Json
    $ok = ($info.state -eq "Succeeded" -and $info.status -eq "available")
    @{ ok = $ok; detail = "provisioning=$($info.state), primary=$($info.status)" }
}

Check-Service "Key Vault" {
    $info = az keyvault show -n $resources.KeyVault -g $ResourceGroup --query "{state:properties.provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

# ══════════════════════════════════════════
# Networking
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Networking ──" -ForegroundColor Yellow

Check-Service "VNet" {
    $info = az network vnet show -n $resources.VNet -g $ResourceGroup --query "{state:provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

Check-Service "NSG" {
    $info = az network nsg show -n $resources.NSG -g $ResourceGroup --query "{state:provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

Check-Service "NAT Gateway" {
    $info = az network nat gateway show -n $resources.NATGateway -g $ResourceGroup --query "{state:provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

# ══════════════════════════════════════════
# Monitoring
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Monitoring ──" -ForegroundColor Yellow

Check-Service "Application Insights" {
    $info = az monitor app-insights component show --app $resources.AppInsights -g $ResourceGroup --query "{state:provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

Check-Service "Log Analytics Workspace" {
    $info = az monitor log-analytics workspace show -n $resources.LogAnalytics -g $ResourceGroup --query "{state:provisioningState}" -o json 2>$null | ConvertFrom-Json
    @{ ok = ($info.state -eq "Succeeded"); detail = "provisioning=$($info.state)" }
}

# ══════════════════════════════════════════
# RESULTS
# ══════════════════════════════════════════
Write-Host ""
$color = if ($issues.Count -eq 0) { "Green" } else { "Red" }
Write-Host "============================================" -ForegroundColor $color
Write-Host " Results: $healthy/$checks healthy" -ForegroundColor $color
Write-Host "============================================" -ForegroundColor $color

if ($issues.Count -gt 0) {
    Write-Host ""
    Write-Host "Issues found:" -ForegroundColor Yellow
    foreach ($i in $issues) {
        Write-Host "  - $($i.Service): $($i.Detail)" -ForegroundColor Red
    }
    Write-Host ""
    Write-Host "Run .\startup-services.ps1 to bring down services back online." -ForegroundColor Cyan
    exit 1
} else {
    Write-Host ""
    Write-Host "All services are healthy and ready." -ForegroundColor Green
    exit 0
}
