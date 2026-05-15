<#
.SYNOPSIS
    Post-deployment configuration for Order Processing App

.DESCRIPTION
    Runs after deploy.ps1 to configure RBAC, app settings, identity-based auth,
    deploy application code, seed databases, and import APIM API.

    This script handles everything that can't be done in Bicep or requires
    the resources to exist first.

.PARAMETER ResourceGroup
    Target resource group (default: rg-order-processing-app)

.PARAMETER Suffix
    Resource name suffix from Bicep deployment. Auto-detected if omitted.

.EXAMPLE
    .\configure.ps1
    .\configure.ps1 -ResourceGroup "rg-order-processing-app" -Suffix "r6gb4a3yeuz6y"
#>

param(
    [string] $ResourceGroup = "rg-order-processing-app",
    [string] $Suffix = ""
)

$ErrorActionPreference = "Stop"
$ScriptRoot = $PSScriptRoot
$AppRoot = Split-Path $ScriptRoot -Parent

function Write-Step  { param($msg) Write-Host "`n>> $msg" -ForegroundColor Cyan }
function Write-OK    { param($msg) Write-Host "   OK: $msg" -ForegroundColor Green }
function Write-Warn  { param($msg) Write-Host "   WARN: $msg" -ForegroundColor Yellow }
function Write-Fail  { param($msg) Write-Host "   FAIL: $msg" -ForegroundColor Red }

Write-Host ""
Write-Host "============================================" -ForegroundColor Cyan
Write-Host " Post-Deployment Configuration" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan

# ── Auto-detect suffix from existing resources ──
if (-not $Suffix) {
    Write-Step "Detecting resource suffix..."
    $Suffix = az resource list -g $ResourceGroup --query "[?type=='Microsoft.Web/sites' && contains(name,'api')].name" -o tsv |
        ForEach-Object { $_ -replace 'app-orders-api-', '' }
    if (-not $Suffix) {
        Write-Fail "Could not detect suffix. Run deploy.ps1 first or pass -Suffix."
        exit 1
    }
    Write-OK "Suffix: $Suffix"
}

# ── Resource names ──
$ApiApp      = "app-orders-api-$Suffix"
$WebApp      = "app-orders-web-$Suffix"
$FuncApp     = "func-orders-$Suffix"
$PgServer    = "pg-orders-$Suffix"
$CosmosAcct  = "cosmos-orders-$Suffix"
$RedisName   = "redis-orders-$Suffix"
$SbNamespace = "sb-orders-$Suffix"
$EhNamespace = "eh-orders-$Suffix"
$StorageAcct = "storders$Suffix"
$KvName      = "kv-orders-$Suffix"
$AksName     = "aks-orders-01"
$ApimName    = "apim-orders-$Suffix"
$MiName      = "id-orders-app"

Write-Host "  Resource Group: $ResourceGroup"
Write-Host "  Suffix:         $Suffix"

# ── Step 1: Get Managed Identity details ──
Write-Step "Step 1/8 — Managed Identity"
$miClientId = az identity show -n $MiName -g $ResourceGroup --query clientId -o tsv
$miPrincipalId = az identity show -n $MiName -g $ResourceGroup --query principalId -o tsv
$miResourceId = az identity show -n $MiName -g $ResourceGroup --query id -o tsv
Write-OK "MI Client ID: $miClientId"
Write-OK "MI Principal: $miPrincipalId"

# ── Step 2: Assign RBAC roles ──
Write-Step "Step 2/8 — RBAC Role Assignments"

$roles = @(
    # Service Bus (identity-based trigger + send)
    @{ role = "Azure Service Bus Data Receiver"; scope = "/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$ResourceGroup/providers/Microsoft.ServiceBus/namespaces/$SbNamespace" }
    @{ role = "Azure Service Bus Data Sender";   scope = "/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$ResourceGroup/providers/Microsoft.ServiceBus/namespaces/$SbNamespace" }
    # Event Hub (publish order-completed events)
    @{ role = "Azure Event Hubs Data Sender";    scope = "/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$ResourceGroup/providers/Microsoft.EventHub/namespaces/$EhNamespace" }
    # Storage (blob receipts + function runtime)
    @{ role = "Storage Blob Data Owner";         scope = "/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$ResourceGroup/providers/Microsoft.Storage/storageAccounts/$StorageAcct" }
    @{ role = "Storage Queue Data Contributor";  scope = "/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$ResourceGroup/providers/Microsoft.Storage/storageAccounts/$StorageAcct" }
    @{ role = "Storage Account Contributor";     scope = "/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$ResourceGroup/providers/Microsoft.Storage/storageAccounts/$StorageAcct" }
    @{ role = "Storage Table Data Contributor";  scope = "/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$ResourceGroup/providers/Microsoft.Storage/storageAccounts/$StorageAcct" }
    # Key Vault (read secrets)
    @{ role = "Key Vault Secrets User";          scope = "/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$ResourceGroup/providers/Microsoft.KeyVault/vaults/$KvName" }
)

foreach ($r in $roles) {
    az role assignment create --role $r.role --assignee-object-id $miPrincipalId --assignee-principal-type ServicePrincipal --scope $r.scope -o none 2>$null
    Write-OK "$($r.role)"
}

# ── Step 3: Assign identity to apps ──
Write-Step "Step 3/8 — Assign Managed Identity to Apps"
az webapp identity assign -n $ApiApp -g $ResourceGroup --identities $miResourceId -o none 2>$null
Write-OK "API App"
az webapp identity assign -n $WebApp -g $ResourceGroup --identities $miResourceId -o none 2>$null
Write-OK "Web App"
az functionapp identity assign -n $FuncApp -g $ResourceGroup --identities $miResourceId -o none 2>$null
Write-OK "Function App"

# ── Step 4: Configure App Settings ──
Write-Step "Step 4/8 — App Settings (identity-based auth)"

$pgConnStr = "postgresql://ordersadmin:Orders!${Suffix}2026@${PgServer}.postgres.database.azure.com:5432/ordersdb?sslmode=require"
$cosmosEndpoint = "https://${CosmosAcct}.documents.azure.com:443/"

# API app settings
az webapp config appsettings set -n $ApiApp -g $ResourceGroup -o none --settings `
    AZURE_CLIENT_ID=$miClientId `
    KEY_VAULT_NAME=$KvName `
    POSTGRES_CONNECTION_STRING=$pgConnStr `
    COSMOS_ENDPOINT=$cosmosEndpoint `
    REDIS_CONNECTION_STRING="${RedisName}.redis.cache.windows.net:6380,ssl=True,abortConnect=False" `
    SB_NAMESPACE=$SbNamespace `
    SCM_DO_BUILD_DURING_DEPLOYMENT=1 2>$null
Write-OK "API settings"

# Web app settings
$apiUrl = "https://${ApiApp}.azurewebsites.net"
az webapp config appsettings set -n $WebApp -g $ResourceGroup -o none --settings `
    API_URL=$apiUrl `
    SCM_DO_BUILD_DURING_DEPLOYMENT=1 2>$null
Write-OK "Web settings"

# Function app settings (identity-based SB, Storage, EH)
az functionapp config appsettings set -n $FuncApp -g $ResourceGroup -o none --settings `
    AZURE_CLIENT_ID=$miClientId `
    KEY_VAULT_NAME=$KvName `
    POSTGRES_CONNECTION_STRING=$pgConnStr `
    FUNCTIONS_WORKER_RUNTIME=python `
    FUNCTIONS_EXTENSION_VERSION="~4" `
    AzureWebJobsFeatureFlags=EnableWorkerIndexing `
    AzureWebJobsStorage__accountName=$StorageAcct `
    AzureWebJobsStorage__credential=managedidentity `
    AzureWebJobsStorage__clientId=$miClientId `
    SB_CONNECTION_STRING__fullyQualifiedNamespace="${SbNamespace}.servicebus.windows.net" `
    SB_CONNECTION_STRING__credential=managedidentity `
    SB_CONNECTION_STRING__clientId=$miClientId `
    EH_NAMESPACE=$EhNamespace `
    STORAGE_ACCOUNT_NAME=$StorageAcct `
    SCM_DO_BUILD_DURING_DEPLOYMENT=1 2>$null
Write-OK "Function settings"

# ── Step 5: Deploy Application Code ──
Write-Step "Step 5/8 — Deploy Application Code"

# Deploy API
$apiZip = Join-Path $env:TEMP "api-deploy.zip"
if (Test-Path $apiZip) { Remove-Item $apiZip }
Compress-Archive -Path "$AppRoot\api\*" -DestinationPath $apiZip -Force
az webapp deployment source config-zip -n $ApiApp -g $ResourceGroup --src $apiZip --timeout 600 -o none 2>$null
Write-OK "API deployed"

# Deploy Web
$webZip = Join-Path $env:TEMP "web-deploy.zip"
if (Test-Path $webZip) { Remove-Item $webZip }
Compress-Archive -Path "$AppRoot\web\*" -DestinationPath $webZip -Force
az webapp deployment source config-zip -n $WebApp -g $ResourceGroup --src $webZip --timeout 600 -o none 2>$null
Write-OK "Web deployed"

# Deploy Function (with Oryx remote build via Kudu API)
Write-Host "   Deploying Function App (remote build, takes 2-3 min)..."
$funcZip = Join-Path $env:TEMP "func-deploy.zip"
if (Test-Path $funcZip) { Remove-Item $funcZip }
# Only include function code files, not build artifacts
$funcFiles = @("$AppRoot\functions\function_app.py", "$AppRoot\functions\host.json", "$AppRoot\functions\requirements.txt")
Compress-Archive -Path $funcFiles -DestinationPath $funcZip -Force

$creds = az webapp deployment list-publishing-credentials -n $FuncApp -g $ResourceGroup -o json | ConvertFrom-Json
$b64 = [System.Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes("$($creds.publishingUserName):$($creds.publishingPassword)"))
$deployHeaders = @{
    Authorization = "Basic $b64"
    "Content-Type" = "application/zip"
    "SCM_DO_BUILD_DURING_DEPLOYMENT" = "true"
}
$zipBytes = [System.IO.File]::ReadAllBytes($funcZip)
Invoke-RestMethod "https://${FuncApp}.scm.azurewebsites.net/api/zipdeploy?isAsync=false" -Method Post -Headers $deployHeaders -Body $zipBytes -TimeoutSec 600 | Out-Null
Write-OK "Function deployed (with remote build)"

# ── Step 6: Deploy AKS Microservices ──
Write-Step "Step 6/8 — AKS Microservices"
az aks get-credentials -g $ResourceGroup -n $AksName --overwrite-existing -o none 2>$null
$k8sPath = "$AppRoot\services\k8s\deployments.yaml"
if (Test-Path $k8sPath) {
    kubectl apply -f $k8sPath 2>$null
    Write-OK "AKS microservices deployed"
} else {
    Write-Warn "K8s manifests not found at $k8sPath"
}

# ── Step 7: Seed Databases ──
Write-Step "Step 7/8 — Seed Databases"

# Create PostgreSQL database and schema
$pgHost = "${PgServer}.postgres.database.azure.com"
Write-Host "   Creating database and schema..."
# The seed.py script handles both PG and Cosmos seeding
$seedScript = "$AppRoot\db\seed.py"
if (Test-Path $seedScript) {
    python $seedScript --key-vault $KvName 2>$null
    Write-OK "Databases seeded"
} else {
    Write-Warn "Seed script not found. Seed manually: POST https://${ApiApp}.azurewebsites.net/api/seed"
}

# Also trigger the API seed endpoint as fallback
try {
    Invoke-RestMethod "https://${ApiApp}.azurewebsites.net/api/seed" -Method Post -TimeoutSec 30 | Out-Null
    Write-OK "API seed endpoint called"
} catch {
    Write-Warn "API seed failed (may need app to warm up first). Try: POST /api/seed"
}

# ── Step 8: Configure APIM ──
Write-Step "Step 8/8 — APIM API Import"
$openApiPath = "$AppRoot\api\openapi.json"
if (Test-Path $openApiPath) {
    az apim api import -g $ResourceGroup --service-name $ApimName `
        --api-id orders-api --path orders `
        --specification-format OpenApi --specification-path $openApiPath `
        --service-url "https://${ApiApp}.azurewebsites.net" -o none 2>$null
    Write-OK "APIM API imported"
} else {
    Write-Warn "OpenAPI spec not found"
}

# ── Summary ──
Write-Host ""
Write-Host "============================================" -ForegroundColor Green
Write-Host " CONFIGURATION COMPLETE" -ForegroundColor Green
Write-Host "============================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Web App:     https://${WebApp}.azurewebsites.net"
Write-Host "  API App:     https://${ApiApp}.azurewebsites.net"
Write-Host "  APIM:        https://${ApimName}.azure-api.net/orders"
Write-Host "  Function:    $FuncApp"
Write-Host "  AKS:         $AksName"
Write-Host ""
Write-Host "Next Steps:" -ForegroundColor Yellow
Write-Host "  1. Wait 2-3 min for RBAC propagation"
Write-Host "  2. Run: cd ../../tests; .\e2e-test.ps1"
Write-Host "  3. Browse: https://${WebApp}.azurewebsites.net"
Write-Host ""
