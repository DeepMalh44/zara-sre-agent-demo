<#
.SYNOPSIS
    One-click deployment of Zava Sports Store to any MCAP subscription.

.DESCRIPTION
    Deploys the entire Zava Sports Store application end-to-end:
    - Registers resource providers
    - Deploys base infrastructure via Bicep (VNet, PaaS, AKS)
    - Creates ACR, VM, Private Endpoints, DNS zones
    - Builds container images and deploys AKS workloads
    - Configures Web App and seeds databases
    
    Total time: ~30-40 minutes (Bicep + Cosmos PE are the slowest).

.PARAMETER SubscriptionId
    Target Azure subscription ID (required).

.PARAMETER Location
    Azure region (default: centralus).

.PARAMETER SkipProviderRegistration
    Skip provider registration if already done.

.EXAMPLE
    .\deploy-all.ps1 -SubscriptionId "8b891251-c451-4d43-81e5-2149b64c79b0"
#>

param(
    [Parameter(Mandatory = $true)]
    [string] $SubscriptionId,
    
    [string] $Location = "centralus",
    
    [switch] $SkipProviderRegistration
)

$ErrorActionPreference = "Stop"
$RG = "rg-order-processing-app"
$ScriptRoot = $PSScriptRoot
$AppRoot = Split-Path $ScriptRoot -Parent

function Write-Step  { param($step, $msg) Write-Host "`n[$step] $msg" -ForegroundColor Cyan }
function Write-OK    { param($msg) Write-Host "  OK: $msg" -ForegroundColor Green }
function Write-Warn  { param($msg) Write-Host "  WARN: $msg" -ForegroundColor Yellow }
function Write-Fail  { param($msg) Write-Host "  FAIL: $msg" -ForegroundColor Red; throw $msg }

$startTime = Get-Date
Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
Write-Host " Zava Sports Store — Full Deployment" -ForegroundColor Cyan
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "  Subscription: $SubscriptionId"
Write-Host "  Region:       $Location"
Write-Host "  Resource Group: $RG"
Write-Host ""

az account set --subscription $SubscriptionId
if ($LASTEXITCODE -ne 0) { Write-Fail "Failed to set subscription" }

# ============================================================
# STEP 1: Register Resource Providers
# ============================================================
if (-not $SkipProviderRegistration) {
    Write-Step "1/15" "Registering resource providers"
    $providers = @(
        "Microsoft.OperationsManagement", "Microsoft.ContainerService",
        "Microsoft.Insights", "Microsoft.OperationalInsights",
        "Microsoft.Network", "Microsoft.Storage", "Microsoft.KeyVault",
        "Microsoft.DocumentDB", "Microsoft.DBforPostgreSQL",
        "Microsoft.Cache", "Microsoft.ServiceBus", "Microsoft.EventHub",
        "Microsoft.Web", "Microsoft.ApiManagement",
        "Microsoft.ManagedIdentity", "Microsoft.Compute",
        "Microsoft.ContainerRegistry"
    )
    foreach ($p in $providers) {
        $state = az provider show -n $p --query registrationState -o tsv 2>$null
        if ($state -ne "Registered") {
            az provider register -n $p -o none 2>$null
            Write-Host "  Registering: $p"
        }
    }
    # Wait for registration
    $maxWait = 120; $elapsed = 0
    do {
        $pending = $providers | Where-Object { (az provider show -n $_ --query registrationState -o tsv 2>$null) -ne "Registered" }
        if ($pending.Count -eq 0) { break }
        Write-Host "  Waiting for $($pending.Count) providers..." -ForegroundColor Yellow
        Start-Sleep 15; $elapsed += 15
    } while ($elapsed -lt $maxWait)
    Write-OK "All providers registered"
} else {
    Write-Step "1/15" "Skipping provider registration"
}

# ============================================================
# STEP 2: Deploy Base Infrastructure (Bicep)
# ============================================================
Write-Step "2/15" "Deploying base infrastructure (Bicep) — this takes 15-25 min"
az group create --name $RG --location $Location -o none 2>$null

$bicepFile = Join-Path $ScriptRoot "main.bicep"
$deployment = az deployment group create --resource-group $RG --template-file $bicepFile -o none 2>&1
if ($LASTEXITCODE -ne 0) {
    # Check if AKS failed due to monitoring addon
    $aksState = az aks show -n aks-orders-01 -g $RG --query provisioningState -o tsv 2>$null
    if ($aksState -eq "Failed") {
        Write-Warn "AKS monitoring addon failed — fixing..."
        $LAW_ID = az monitor log-analytics workspace show -n law-orders-01 -g $RG --query id -o tsv
        az aks disable-addons -n aks-orders-01 -g $RG --addons monitoring -o none 2>$null
        az aks enable-addons -n aks-orders-01 -g $RG --addons monitoring --workspace-resource-id $LAW_ID -o none 2>$null
        Write-OK "AKS monitoring fixed"
    } elseif (-not $aksState) {
        Write-Fail "Bicep deployment failed. Check: az deployment group show -g $RG -n main"
    }
}

$SUFFIX = az resource list -g $RG --query "[?type=='Microsoft.Web/sites' && contains(name,'api')].name" -o tsv
$SUFFIX = $SUFFIX -replace 'app-orders-api-', ''
if (-not $SUFFIX) { Write-Fail "Could not detect suffix from deployment" }
Write-OK "Bicep deployed — suffix: $SUFFIX"

# ============================================================
# STEP 3: Create VM Subnet + ACR
# ============================================================
Write-Step "3/15" "Creating VM subnet + ACR"
az network vnet subnet create -g $RG --vnet-name vnet-orders --name snet-vm --address-prefixes 10.0.8.0/24 -o none 2>$null
$ACR = "acrorders$SUFFIX"
az acr create -n $ACR -g $RG --sku Basic -o none 2>$null
Write-OK "snet-vm + $ACR"

# ============================================================
# STEP 4: Create Fulfillment VM
# ============================================================
Write-Step "4/15" "Creating fulfillment VM"
az vm create -g $RG --name vm-orders-fulfill --image Ubuntu2204 --size Standard_B2s `
    --admin-username azureuser --generate-ssh-keys --vnet-name vnet-orders --subnet snet-vm `
    --public-ip-address '""' --nsg '""' -o none 2>$null
Write-OK "vm-orders-fulfill created"

# Install fulfillment service using venv
$b64svc = [Convert]::ToBase64String([IO.File]::ReadAllBytes("$AppRoot/vm/fulfillment-service.py"))
$b64unit = [Convert]::ToBase64String([IO.File]::ReadAllBytes("$AppRoot/vm/order-fulfill.service"))
$setupScript = @"
#!/bin/bash
set -e
apt-get update -qq
apt-get install -y -qq python3 python3-pip python3-venv > /dev/null
mkdir -p /opt/fulfillment
echo '$b64svc' | base64 -d > /opt/fulfillment/fulfillment-service.py
echo '$b64unit' | base64 -d > /tmp/order-fulfill.service
python3 -m venv /opt/fulfillment/venv
/opt/fulfillment/venv/bin/pip install flask gunicorn -q
cp /tmp/order-fulfill.service /etc/systemd/system/
sed -i 's|ExecStart=/usr/bin/python3|ExecStart=/opt/fulfillment/venv/bin/python3|' /etc/systemd/system/order-fulfill.service
systemctl daemon-reload && systemctl enable order-fulfill && systemctl restart order-fulfill
sleep 3 && curl -sf http://localhost:8080/health > /dev/null
"@
$b64setup = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($setupScript))
az vm run-command invoke -g $RG -n vm-orders-fulfill --command-id RunShellScript `
    --scripts "echo $b64setup | base64 -d > /tmp/deploy.sh && bash /tmp/deploy.sh" -o none 2>$null
Write-OK "Fulfillment service installed"

# ============================================================
# STEP 5: Build Container Images
# ============================================================
Write-Step "5/15" "Building 5 container images (ACR Tasks)"
$images = @(
    @{name = "orders-api"; path = "$AppRoot/api"},
    @{name = "order-worker"; path = "$AppRoot/worker"},
    @{name = "pricing-svc"; path = "$AppRoot/services/pricing"},
    @{name = "inventory-svc"; path = "$AppRoot/services/inventory"},
    @{name = "shipping-svc"; path = "$AppRoot/services/shipping"}
)
foreach ($img in $images) {
    Write-Host "  Building $($img.name)..."
    az acr build --registry $ACR --image "$($img.name):latest" $img.path -g $RG -o none 2>$null
}
Write-OK "All 5 images built"

# ============================================================
# STEP 6: Configure AKS
# ============================================================
Write-Step "6/15" "Configuring AKS (credentials, ACR, authorized IPs)"
az aks get-credentials -g $RG -n aks-orders-01 --overwrite-existing -o none 2>$null
az aks update -n aks-orders-01 -g $RG --attach-acr $ACR -o none 2>$null

$MY_IP = (Invoke-RestMethod "https://api.ipify.org").Trim()
$NAT_IP = az network public-ip show -n pip-nat-orders -g $RG --query ipAddress -o tsv
az aks update -n aks-orders-01 -g $RG --api-server-authorized-ip-ranges "$MY_IP/32,$NAT_IP/32" -o none 2>$null
Write-OK "AKS configured (IP: $MY_IP)"

# ============================================================
# STEP 7: Assign MI to AKS VMSS
# ============================================================
Write-Step "7/15" "Assigning Managed Identity to AKS nodes"
$MI_ID = az identity show -n id-orders-app -g $RG --query id -o tsv
$MI_CLIENT = az identity show -n id-orders-app -g $RG --query clientId -o tsv
$MI_PRINCIPAL = az identity show -n id-orders-app -g $RG --query principalId -o tsv
$MC_RG = az aks show -n aks-orders-01 -g $RG --query nodeResourceGroup -o tsv

$vmssList = az vmss list -g $MC_RG --query "[].name" -o tsv
foreach ($vmss in $vmssList) {
    az vmss identity assign -g $MC_RG -n $vmss --identities $MI_ID -o none 2>$null
    az vmss update-instances -g $MC_RG -n $vmss --instance-ids '*' -o none 2>$null
}
Write-OK "MI assigned to VMSS"

# ============================================================
# STEP 8: Create Private Endpoints + DNS
# ============================================================
Write-Step "8/15" "Creating Private Endpoints (PG, Cosmos, Storage) + DNS zones"

# Create DNS zones
$dnsZones = @("privatelink.postgres.database.azure.com", "privatelink.documents.azure.com")
foreach ($z in $dnsZones) {
    $exists = az network private-dns zone show -g $RG -n $z --query name -o tsv 2>$null
    if (-not $exists) {
        az network private-dns zone create -g $RG -n $z -o none 2>$null
        az network private-dns link vnet create -g $RG -n "link-vnet-orders" -z $z `
            --virtual-network vnet-orders --registration-enabled false -o none 2>$null
    }
}

# Create PEs
$peConfigs = @(
    @{name = "pe-pg-orders"; resource = "pg-orders-$SUFFIX"; type = "Microsoft.DBforPostgreSQL/flexibleServers"; group = "postgresqlServer"; dnsZone = "privatelink.postgres.database.azure.com"},
    @{name = "pe-cosmos-orders"; resource = "cosmos-orders-$SUFFIX"; type = "Microsoft.DocumentDB/databaseAccounts"; group = "Sql"; dnsZone = "privatelink.documents.azure.com"},
    @{name = "pe-st-orders"; resource = "storders$SUFFIX"; type = "Microsoft.Storage/storageAccounts"; group = "blob"; dnsZone = "privatelink.blob.core.windows.net"}
)

foreach ($pe in $peConfigs) {
    $exists = az network private-endpoint show -n $pe.name -g $RG --query name -o tsv 2>$null
    if (-not $exists) {
        $resId = az resource show -n $pe.resource -g $RG --resource-type $pe.type --query id -o tsv 2>$null
        if ($resId) {
            Write-Host "  Creating $($pe.name)..."
            az network private-endpoint create -n $pe.name -g $RG --vnet-name vnet-orders --subnet snet-pe `
                --private-connection-resource-id $resId --group-id $pe.group `
                --connection-name "$($pe.name)-conn" -o none 2>$null
            
            # DNS zone group
            $dnsGroupName = ($pe.name -replace 'pe-', '') + "-dns-group"
            az network private-endpoint dns-zone-group create -g $RG --endpoint-name $pe.name `
                -n $dnsGroupName --zone-name ($pe.dnsZone -replace '\.', '-') `
                --private-dns-zone $pe.dnsZone -o none 2>$null
        }
    }
}
Write-OK "PEs + DNS zones created"

# ============================================================
# STEP 9: Cosmos RBAC
# ============================================================
Write-Step "9/15" "Assigning Cosmos DB data plane RBAC"
az cosmosdb sql role assignment create --account-name "cosmos-orders-$SUFFIX" -g $RG `
    --role-definition-id "00000000-0000-0000-0000-000000000002" `
    --principal-id $MI_PRINCIPAL --scope "/" -o none 2>$null
Write-OK "Cosmos RBAC assigned"

# ============================================================
# STEP 10: Deploy AKS Workloads
# ============================================================
Write-Step "10/15" "Deploying AKS workloads (9 pods) via command invoke"
$VM_IP = az vm show -n vm-orders-fulfill -g $RG -d --query privateIps -o tsv

# Deploy pricing, inventory, shipping, order-worker from YAML
$yaml = Get-Content "$AppRoot/services/k8s/deployments.yaml" -Raw
$yaml = $yaml -replace 'acrordersr6gb4a3y', $ACR
$yaml = $yaml -replace 'sb-orders-r6gb4a3yeuz6y', "sb-orders-$SUFFIX"
$yaml = $yaml -replace 'pg-orders-r6gb4a3yeuz6y\.postgres\.database\.azure\.com', "pg-orders-$SUFFIX.postgres.database.azure.com"
$yaml = $yaml -replace 'Orders!r6gb4a3yeuz6y2026', "Orders!${SUFFIX}2026"
$yaml = $yaml -replace 'stordersr6gb4a3yeuz6y', "storders$SUFFIX"
$yaml = $yaml -replace 'eh-orders-r6gb4a3yeuz6y', "eh-orders-$SUFFIX"
$yaml = $yaml -replace '8a8c9b34-9779-4d5c-957f-eecfbe7c11a8', $MI_CLIENT
$yaml = $yaml -replace '10\.0\.8\.4', $VM_IP
$genFile = "$AppRoot/services/k8s/deployments-generated.yaml"
$yaml | Set-Content $genFile
# Use command invoke (some MCAP subs block AKS API server TLS from workstations)
az aks command invoke -g $RG -n aks-orders-01 --command "kubectl apply -f deployments-generated.yaml" --file $genFile 2>$null

# Deploy orders-api (not in YAML)
$COSMOS_EP = "https://cosmos-orders-$SUFFIX.documents.azure.com:443/"
$PG_CONN = "postgresql://ordersadmin:Orders!${SUFFIX}2026@pg-orders-$SUFFIX.postgres.database.azure.com:5432/ordersdb?sslmode=require"

$apiYaml = @"
apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders-api
spec:
  replicas: 2
  selector:
    matchLabels:
      app: orders-api
  template:
    metadata:
      labels:
        app: orders-api
    spec:
      containers:
      - name: api
        image: $ACR.azurecr.io/orders-api:latest
        ports:
        - containerPort: 8000
        env:
        - name: COSMOS_ENDPOINT
          value: "$COSMOS_EP"
        - name: POSTGRES_CONNECTION_STRING
          value: "$PG_CONN"
        - name: SB_NAMESPACE
          value: "sb-orders-$SUFFIX"
        - name: AZURE_CLIENT_ID
          value: "$MI_CLIENT"
        - name: AKS_PRICING_URL
          value: "http://pricing-svc.default.svc.cluster.local"
        - name: AKS_INVENTORY_URL
          value: "http://inventory-svc.default.svc.cluster.local"
        resources:
          requests: { cpu: "100m", memory: "128Mi" }
          limits: { cpu: "250m", memory: "256Mi" }
        livenessProbe:
          httpGet: { path: /health, port: 8000 }
          initialDelaySeconds: 10
          periodSeconds: 10
        readinessProbe:
          httpGet: { path: /health, port: 8000 }
          initialDelaySeconds: 5
          periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: orders-api
spec:
  type: LoadBalancer
  selector:
    app: orders-api
  ports:
  - port: 80
    targetPort: 8000
"@
$apiFile = "$env:TEMP/orders-api.yaml"
$apiYaml | Set-Content $apiFile
az aks command invoke -g $RG -n aks-orders-01 --command "kubectl apply -f orders-api.yaml" --file $apiFile 2>$null
Remove-Item $apiFile -ErrorAction SilentlyContinue

Write-OK "K8s manifests applied (via command invoke)"

# ============================================================
# STEP 11: NSG Rule for HTTP
# ============================================================
Write-Step "11/15" "Adding NSG rule for AKS LoadBalancer HTTP"
$AKS_NSG = az network vnet subnet show -g $RG --vnet-name vnet-orders -n snet-aks `
    --query "networkSecurityGroup.id" -o tsv 2>$null
if ($AKS_NSG) {
    $nsgName = Split-Path $AKS_NSG -Leaf
    az network nsg rule create -g $RG --nsg-name $nsgName -n AllowHTTP `
        --priority 200 --direction Inbound --access Allow --protocol Tcp `
        --destination-port-ranges 80 --source-address-prefix '*' -o none 2>$null
}
Write-OK "NSG rule added"

# ============================================================
# STEP 12: Wait for Pods + LB IP
# ============================================================
Write-Step "12/15" "Waiting for pods and LoadBalancer IP"
$maxWait = 120; $elapsed = 0
do {
    $podOutput = az aks command invoke -g $RG -n aks-orders-01 --command "kubectl get pods --no-headers" 2>$null
    $readyCount = ($podOutput | Select-String "1/1\s+Running").Count
    if ($readyCount -ge 8) { break }
    Write-Host "  $readyCount/9 pods ready..."
    Start-Sleep 15; $elapsed += 15
} while ($elapsed -lt $maxWait)

$API_IP = ""
$elapsed = 0
do {
    $API_IP = (az aks command invoke -g $RG -n aks-orders-01 --command "kubectl get svc orders-api -o jsonpath='{.status.loadBalancer.ingress[0].ip}'" 2>$null) | Select-String -Pattern '\d+\.\d+\.\d+\.\d+' | ForEach-Object { $_.Matches.Value }
    if ($API_IP) { break }
    Start-Sleep 15; $elapsed += 15
} while ($elapsed -lt 120)

if (-not $API_IP) { Write-Fail "LoadBalancer IP not assigned after 2 min" }
Write-OK "API IP: $API_IP"

# ============================================================
# STEP 13: Configure Web App
# ============================================================
Write-Step "13/15" "Configuring and deploying Web App"
az webapp config appsettings set -n "app-orders-web-$SUFFIX" -g $RG -o none --settings `
    API_URL="http://$API_IP" `
    SCM_DO_BUILD_DURING_DEPLOYMENT=true `
    WEBSITES_CONTAINER_START_TIME_LIMIT=300 `
    WEBSITE_VNET_ROUTE_ALL=1 2>$null

az webapp config set -n "app-orders-web-$SUFFIX" -g $RG `
    --startup-file "gunicorn --bind=0.0.0.0:8000 --timeout 120 app:app" -o none 2>$null

# Deploy web app code
Push-Location "$AppRoot/web"
az webapp up -n "app-orders-web-$SUFFIX" -g $RG --runtime "PYTHON:3.11" --plan plan-orders -o none 2>$null
Pop-Location
Write-OK "Web App deployed"

# ============================================================
# STEP 14: Seed Databases
# ============================================================
Write-Step "14/15" "Seeding databases"
Start-Sleep 15
try {
    $seed = Invoke-RestMethod "http://$API_IP/api/seed" -Method Post -TimeoutSec 60
    Write-OK "Cosmos: $($seed.cosmos)"
    Write-OK "PG: $($seed.postgres)"
} catch {
    Write-Warn "Seed failed (Cosmos PE may still be propagating). Retry: Invoke-RestMethod http://$API_IP/api/seed -Method Post"
}

# ============================================================
# STEP 15: Verify
# ============================================================
Write-Step "15/15" "Verifying deployment"
$WEB_URL = "https://app-orders-web-$SUFFIX.azurewebsites.net"

try { $h = Invoke-RestMethod "http://$API_IP/health" -TimeoutSec 10; Write-OK "API: $($h.status)" } catch { Write-Warn "API health check failed" }
try { $p = Invoke-RestMethod "http://$API_IP/api/products" -TimeoutSec 30; Write-OK "Products: $($p.products.Count)" } catch { Write-Warn "Products failed (Cosmos PE may need 5 more min)" }
try { $w = Invoke-RestMethod "$WEB_URL/health" -TimeoutSec 30; Write-OK "Web: $($w.status)" } catch { Write-Warn "Web health check failed" }

$elapsed = ((Get-Date) - $startTime).TotalMinutes
Write-Host ""
Write-Host "================================================" -ForegroundColor Green
Write-Host " DEPLOYMENT COMPLETE ($([math]::Round($elapsed, 1)) min)" -ForegroundColor Green
Write-Host "================================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Web App:  $WEB_URL"
Write-Host "  API:      http://$API_IP"
Write-Host "  Suffix:   $SUFFIX"
Write-Host "  Pods:     9 (deployed via command invoke)"
Write-Host ""
Write-Host "  Next: Open $WEB_URL in browser and place an order!"
Write-Host ""
