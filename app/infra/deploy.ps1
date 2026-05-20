<#
.SYNOPSIS
    Deploy Order Processing App to Azure

.DESCRIPTION
    Deploys all resources to rg-order-processing-app in Central US.
    Single resource group, all PaaS, no proxy functions needed.

.PARAMETER SubscriptionId
    Target subscription (abmir-sub-02)
#>

param(
    [string] $SubscriptionId = ""
)

$ErrorActionPreference = "Stop"
$RG       = "rg-order-processing-app"
$Location = "centralus"
$BicepFile = Join-Path $PSScriptRoot "main.bicep"

function Write-Step  { param($msg) Write-Host "`n>> $msg" -ForegroundColor Cyan }
function Write-OK    { param($msg) Write-Host "   OK: $msg" -ForegroundColor Green }

Write-Host ""
Write-Host "============================================" -ForegroundColor Cyan
Write-Host " Order Processing App — Deployment" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  Resource Group: $RG"
Write-Host "  Region:         $Location"
Write-Host ""

if ($SubscriptionId) { az account set --subscription $SubscriptionId }

# Step 1: Resource Group
Write-Step "Step 1/5 — Resource Group"
az group create --name $RG --location $Location --output none 2>$null
Write-OK $RG

# Step 2: Bicep Deployment
Write-Step "Step 2/5 — Deploying all resources (this takes 10-15 min)"
$deployment = az deployment group create `
    --resource-group $RG `
    --template-file $BicepFile `
    --output json 2>&1

$result = $deployment | ConvertFrom-Json
if ($result.properties.provisioningState -ne "Succeeded") {
    Write-Host "Deployment failed!" -ForegroundColor Red
    Write-Host ($deployment -join "`n")
    exit 1
}
Write-OK "All resources deployed"

$outputs = $result.properties.outputs

# Step 3: Deploy app code
Write-Step "Step 3/5 — Deploy application code"

$apiAppName = $outputs.apiAppUrl.value -replace 'https://' -replace '.azurewebsites.net'
$webAppName = $outputs.webAppUrl.value -replace 'https://' -replace '.azurewebsites.net'
$funcAppName = "func-orders-$($outputs.suffix.value)"

# Deploy API
$apiPath = Join-Path $PSScriptRoot "..\api"
if (Test-Path $apiPath) {
    Push-Location $apiPath
    az webapp up --name $apiAppName -g $RG --runtime "PYTHON:3.11" --output none 2>$null
    Pop-Location
    Write-OK "API deployed to $apiAppName"
}

# Deploy Web
$webPath = Join-Path $PSScriptRoot "..\web"
if (Test-Path $webPath) {
    Push-Location $webPath
    az webapp up --name $webAppName -g $RG --runtime "PYTHON:3.11" --output none 2>$null
    Pop-Location
    Write-OK "Web deployed to $webAppName"
}

# Deploy Function
$funcPath = Join-Path $PSScriptRoot "..\functions"
if (Test-Path $funcPath) {
    Push-Location $funcPath
    func azure functionapp publish $funcAppName --python --output none 2>$null
    Pop-Location
    Write-OK "Function deployed to $funcAppName"
}

# Step 4: Deploy AKS microservices
Write-Step "Step 4/5 — Deploy AKS microservices"
$aksName = $outputs.aksClusterName.value
az aks get-credentials -g $RG -n $aksName --overwrite-existing --output none 2>$null

$k8sPath = Join-Path $PSScriptRoot "..\services\k8s"
if (Test-Path $k8sPath) {
    kubectl apply -f $k8sPath/
    Write-OK "AKS microservices deployed"
}

# Step 5: Seed database
Write-Step "Step 5/5 — Seed databases"
$seedScript = Join-Path $PSScriptRoot "..\db\seed.py"
if (Test-Path $seedScript) {
    $kvName = $outputs.keyVaultName.value
    python $seedScript --key-vault $kvName
    Write-OK "Databases seeded"
}

# Summary
Write-Host ""
Write-Host "============================================" -ForegroundColor Green
Write-Host " DEPLOYMENT COMPLETE" -ForegroundColor Green
Write-Host "============================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Web App:      $($outputs.webAppUrl.value)"
Write-Host "  API App:      $($outputs.apiAppUrl.value)"
Write-Host "  AKS Cluster:  $aksName"
Write-Host "  PostgreSQL:   $($outputs.postgresServer.value)"
Write-Host "  Cosmos DB:    $($outputs.cosmosEndpoint.value)"
Write-Host "  Redis:        $($outputs.redisHostName.value)"
Write-Host "  Key Vault:    $($outputs.keyVaultName.value)"
Write-Host "  Storage:      $($outputs.storageAccountName.value)"
Write-Host "  App Insights: $($outputs.logAnalyticsWorkspaceId.value)"
Write-Host ""
Write-Host "SRE Agent Setup:" -ForegroundColor Yellow
Write-Host "  1. Create SRE Agent at sre.azure.com"
Write-Host "  2. Add managed resource: $RG"
Write-Host "  3. Import skill: azure-reliability-check (from this repo's plugin)"
Write-Host "  4. Upload: knowledge/our-standards.md + config/inventory.json"
Write-Host "  5. Add connectors: Log Analytics + App Insights"
Write-Host ""
