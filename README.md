# Zava Sports Store — Azure SRE Agent Demo

A production-grade e-commerce application on Azure demonstrating Azure SRE Agent capabilities across 12+ interconnected services (PaaS, IaaS, AKS). The application uses AKS for API, worker, and microservices, a VM for legacy fulfillment, and Private Endpoints for MCAP security compliance.

**GitHub:** `mcaps-microsoft/zava-azure-sre-agent`

## Architecture

![Azure SRE Agent for Zava Sports Store](docs/Azure-SRE-Agent-for-Zava-Sports-Store.png)

### Order Processing Flow (v2.0)

```
                        ┌─────────────────────────────────────────────┐
                        │          AKS Cluster (aks-orders-01)        │
User → Web App ──proxy──│→ orders-api (public LB)                    │
       (HTTPS)          │     ├→ pricing-svc    (internal LB)        │
                        │     ├→ inventory-svc  (internal LB)        │
                        │     ├→ PostgreSQL     (via PE)             │
                        │     └→ Service Bus    (via IP firewall)    │
                        │                                             │
                        │   order-worker (polls SB)                   │
                        │     ├→ PostgreSQL     (update status)      │
                        │     ├→ VM fulfill     (10.0.8.4:8080)      │
                        │     ├→ shipping-svc   (internal LB)        │
                        │     ├→ Storage Acct   (receipt PDF)        │
                        │     ├→ Event Hub      (completion event)   │
                        │     └→ PostgreSQL     (status: completed)  │
                        └─────────────────────────────────────────────┘

  Cosmos DB ←── orders-api (product catalog)
  PostgreSQL ←── orders-api (create order) + worker (update status)
  Service Bus: orders-api writes → worker reads
  VM: only worker calls it
  Storage + Event Hub: only worker calls them
```

### Order Lifecycle

| Step | Action | Service(s) | Status |
|------|--------|-----------|--------|
| 1 | Browse products | Web App → AKS API → Cosmos DB | — |
| 2 | Get pricing | AKS API → pricing-svc | — |
| 3 | Check stock | AKS API → inventory-svc | — |
| 4 | Place order | AKS API → PostgreSQL | `created` |
| 5 | Queue order | AKS API → Service Bus | `submitted` |
| 6 | Worker picks up | order-worker ← Service Bus → PG | `accepted` |
| 7 | Fulfill | order-worker → VM (port 8080) | `fulfilling` |
| 8 | Ship | order-worker → shipping-svc | `shipped` |
| 9 | Complete | order-worker → Storage + Event Hub + PG | `completed` |

### Components

| Service | Resource Name | Purpose |
|---------|--------------|---------|
| App Service (Web) | `app-orders-web-{suffix}` | Flask frontend — HTTPS proxy to AKS API |
| **AKS** | `aks-orders-01` | API + worker + 3 microservices (in VNet) |
| **ACR** | `acrorders{suffix}` | Container images (5 services) |
| **VM** | `vm-orders-fulfill` | Fulfillment engine — legacy backend (port 8080) |
| PostgreSQL Flexible | `pg-orders-{suffix}` | Orders + customers — Private Endpoint |
| Cosmos DB | `cosmos-orders-{suffix}` | Product catalog — VNet SE + Private Endpoint |
| Service Bus | `sb-orders-{suffix}` | `orders-new` queue — identity auth |
| Event Hub | `eh-orders-{suffix}` | `order-events` hub — identity auth |
| Storage Account | `storders{suffix}` | `order-receipts` — VNet SE, no key access |
| Key Vault | `kv-orders-{suffix}` | Connection strings — VNet SE |
| Application Insights | `ai-orders-01` | APM — via AMPLS Private Endpoint |
| Log Analytics | `law-orders-01` | Central logs — via AMPLS Private Endpoint |
| API Management | `apim-orders-{suffix}` | API gateway (deployed, not wired) |
| Redis Cache | `redis-orders-{suffix}` | Cache (deployed, not wired in v2.0) |
| Managed Identity | `id-orders-app` | User-assigned MI for all services |

### AKS Workloads

| Deployment | Replicas | Service Type | Role |
|-----------|----------|-------------|------|
| `orders-api` | 2 | LoadBalancer (public) | REST API |
| `order-worker` | 1 | none | SB queue processor |
| `pricing-svc` | 2 | LoadBalancer (internal) | Discount + tax |
| `inventory-svc` | 2 | LoadBalancer (internal) | Stock check |
| `shipping-svc` | 2 | LoadBalancer (internal) | Tracking + delivery |

---

## Part 1: Deploy the Zava Sports Store

### 1.1 Prerequisites

- **Azure CLI** (`az`) v2.60+ — logged in with Contributor access
- **PowerShell 7+**
- **kubectl** — [install](https://kubernetes.io/docs/tasks/tools/)
- **Git** — to clone the repo
- An Azure subscription with **Contributor** role

### 1.2 Register Resource Providers

New subscriptions may not have all providers registered. Run this **once** per subscription:

```powershell
$providers = @(
    "Microsoft.OperationsManagement",
    "Microsoft.ContainerService",
    "Microsoft.Insights",
    "Microsoft.OperationalInsights",
    "Microsoft.Network",
    "Microsoft.Storage",
    "Microsoft.KeyVault",
    "Microsoft.DocumentDB",
    "Microsoft.DBforPostgreSQL",
    "Microsoft.Cache",
    "Microsoft.ServiceBus",
    "Microsoft.EventHub",
    "Microsoft.Web",
    "Microsoft.ApiManagement",
    "Microsoft.ManagedIdentity",
    "Microsoft.Compute",
    "Microsoft.ContainerRegistry"
)

foreach ($p in $providers) {
    az provider register -n $p -o none
    Write-Host "Registered: $p"
}
```

> **Note:** Provider registration can take 1-2 minutes. Verify all show `Registered` before deploying:
> ```powershell
> foreach ($p in $providers) {
>     $state = az provider show -n $p --query registrationState -o tsv
>     Write-Host "$p : $state"
> }
> ```

### 1.3 Set Variables

All commands below use these variables. Set them once per session:

```powershell
# Required: your subscription ID
$SUB_ID = "<YOUR_SUBSCRIPTION_ID>"

# Optional: change region if needed
$LOCATION = "centralus"
$RG = "rg-order-processing-app"

az account set --subscription $SUB_ID
```

### 1.4 Deploy Base Infrastructure (Bicep)

The Bicep template deploys 16 resources: VNet, NAT Gateway, NSG, Log Analytics, App Insights, AMPLS, Managed Identity, Key Vault, Storage, PostgreSQL, Cosmos DB, Redis, Service Bus, Event Hub, App Service (Web + API), AKS, and APIM.

```powershell
# Create resource group
az group create --name $RG --location $LOCATION -o none

# Deploy (takes 15-25 minutes — AKS + Redis are the slowest)
az deployment group create `
    --resource-group $RG `
    --template-file app/infra/main.bicep `
    -o json
```

Capture the auto-generated suffix for subsequent steps:

```powershell
$SUFFIX = az deployment group show -g $RG -n main `
    --query "properties.outputs.suffix.value" -o tsv
Write-Host "Suffix: $SUFFIX"
```

### 1.5 Add VM Subnet

The Bicep creates snet-aks, snet-app, snet-func, snet-pe. The fulfillment VM needs its own subnet:

```powershell
az network vnet subnet create `
    --resource-group $RG `
    --vnet-name vnet-orders `
    --name snet-vm `
    --address-prefixes 10.0.8.0/24 `
    -o none
```

### 1.6 Create Azure Container Registry

```powershell
$ACR_NAME = "acrorders$SUFFIX"
az acr create -n $ACR_NAME -g $RG --sku Basic -o none
```

### 1.7 Create Fulfillment VM

```powershell
az vm create `
    --resource-group $RG `
    --name vm-orders-fulfill `
    --image Ubuntu2204 `
    --size Standard_B2s `
    --admin-username azureuser `
    --generate-ssh-keys `
    --vnet-name vnet-orders `
    --subnet snet-vm `
    --public-ip-address "" `
    --nsg "" `
    -o none
```

Install the fulfillment service on the VM:

```powershell
# Upload and run setup using base64 (avoids run-command line-length limits)
$b64svc = [Convert]::ToBase64String([IO.File]::ReadAllBytes("app/vm/fulfillment-service.py"))
$b64unit = [Convert]::ToBase64String([IO.File]::ReadAllBytes("app/vm/order-fulfill.service"))
$b64setup = [Convert]::ToBase64String([IO.File]::ReadAllBytes("app/vm/setup.sh"))

az vm run-command invoke -g $RG -n vm-orders-fulfill --command-id RunShellScript `
    --scripts "echo $b64svc | base64 -d > /tmp/fulfillment-service.py && echo $b64unit | base64 -d > /tmp/order-fulfill.service && echo $b64setup | base64 -d > /tmp/setup.sh && bash /tmp/setup.sh" `
    -o none
```

Verify it's running:

```powershell
az vm run-command invoke -g $RG -n vm-orders-fulfill --command-id RunShellScript `
    --scripts "curl -s http://localhost:8080/health"
```

### 1.8 Build and Push Container Images

Build all 5 service images using ACR Tasks (no local Docker needed):

```powershell
$ACR_NAME = "acrorders$SUFFIX"

az acr build --registry $ACR_NAME --image orders-api:latest app/api/ -o none
az acr build --registry $ACR_NAME --image order-worker:latest app/worker/ -o none
az acr build --registry $ACR_NAME --image pricing-svc:latest app/services/pricing/ -o none
az acr build --registry $ACR_NAME --image inventory-svc:latest app/services/inventory/ -o none
az acr build --registry $ACR_NAME --image shipping-svc:latest app/services/shipping/ -o none
```

### 1.9 Deploy AKS Workloads

Connect to AKS and grant ACR pull access:

```powershell
az aks get-credentials -g $RG -n aks-orders-01 --overwrite-existing

# Attach ACR to AKS (so nodes can pull images)
az aks update -n aks-orders-01 -g $RG --attach-acr $ACR_NAME -o none
```

Add your IP to AKS authorized IP ranges:

```powershell
# Use api.ipify.org (not ifconfig.me — PowerShell gets HTML from ifconfig.me)
$MY_IP = (Invoke-RestMethod "https://api.ipify.org").Trim()
$NAT_IP = az network public-ip show -n pip-nat-orders -g $RG --query ipAddress -o tsv

az aks update -n aks-orders-01 -g $RG `
    --api-server-authorized-ip-ranges "$MY_IP/32,$NAT_IP/32" `
    -o none
```

Assign the Managed Identity to AKS VMSS nodes (required for pod authentication):

```powershell
$MI_ID = az identity show -n id-orders-app -g $RG --query id -o tsv
$MI_PRINCIPAL = az identity show -n id-orders-app -g $RG --query principalId -o tsv
$MC_RG = az aks show -n aks-orders-01 -g $RG --query nodeResourceGroup -o tsv

# Assign MI to each VMSS and propagate to instances
$VMSS_LIST = az vmss list -g $MC_RG --query "[].name" -o tsv
foreach ($vmss in $VMSS_LIST) {
    az vmss identity assign -g $MC_RG -n $vmss --identities $MI_ID -o none
    az vmss update-instances -g $MC_RG -n $vmss --instance-ids '*' -o none
    Write-Host "MI assigned to $vmss"
}
```

Add service endpoints and network access for AKS:

```powershell
# Add service endpoints to snet-aks (Bicep only sets them on snet-app/snet-func)
az network vnet subnet update -g $RG --vnet-name vnet-orders -n snet-aks `
    --service-endpoints Microsoft.Storage Microsoft.KeyVault Microsoft.EventHub Microsoft.AzureCosmosDB -o none

# Get AKS outbound IP (NOT the NAT GW — snet-aks doesn't use NAT GW)
$AKS_OUT_PIP_ID = az aks show -n aks-orders-01 -g $RG `
    --query "networkProfile.loadBalancerProfile.effectiveOutboundIPs[0].id" -o tsv
$AKS_OUT_IP = az network public-ip show --ids $AKS_OUT_PIP_ID --query ipAddress -o tsv
Write-Host "AKS Outbound IP: $AKS_OUT_IP"

$SNET_AKS_ID = az network vnet subnet show -g $RG --vnet-name vnet-orders -n snet-aks --query id -o tsv

# Cosmos: VNet rule + IP rule + data plane RBAC (all 3 required)
az cosmosdb network-rule add -g $RG -n "cosmos-orders-$SUFFIX" --subnet $SNET_AKS_ID -o none
az cosmosdb update -n "cosmos-orders-$SUFFIX" -g $RG --ip-range-filter "$AKS_OUT_IP" -o none
az cosmosdb sql role assignment create --account-name "cosmos-orders-$SUFFIX" -g $RG `
    --role-definition-id "00000000-0000-0000-0000-000000000002" `
    --principal-id $MI_PRINCIPAL --scope "/" -o none

# Storage + Event Hub: add snet-aks VNet rules
az storage account network-rule add -g $RG --account-name "storders$SUFFIX" --subnet $SNET_AKS_ID -o none
az eventhubs namespace network-rule-set update -g $RG -n "eh-orders-$SUFFIX" `
    --enable-trusted-service-access true --default-action Deny --public-network-access Enabled -o none

# PostgreSQL: add AKS outbound IP to firewall (PG uses IP rules, not VNet SE)
# Note: PG Burstable may auto-stop. Start it first if needed.
az postgres flexible-server firewall-rule create -g $RG -n "pg-orders-$SUFFIX" `
    --rule-name AllowAKSOutbound --start-ip-address $AKS_OUT_IP --end-ip-address $AKS_OUT_IP -o none

# Service Bus: add AKS outbound IP
az servicebus namespace network-rule-set ip-rule add -g $RG `
    --namespace-name "sb-orders-$SUFFIX" `
    --ip-rule ip-address="$AKS_OUT_IP" action=Allow -o none
```

> **Note:** Cosmos updates take 5-15 minutes. Wait for `Succeeded` before testing:
> `az cosmosdb show -n "cosmos-orders-$SUFFIX" -g $RG --query provisioningState -o tsv`

Generate K8s manifests with your environment values:

> **Note:** `deployments.yaml` does not include the `orders-api` deployment — it must be deployed separately (see below). Also, all hardcoded values in the YAML (ACR name, suffix, MI client ID) must be substituted before applying.

```powershell
$MI_CLIENT_ID = az identity show -n id-orders-app -g $RG --query clientId -o tsv
$VM_IP = az vm show -n vm-orders-fulfill -g $RG -d --query privateIps -o tsv

# Replace hardcoded values in deployments.yaml
$yaml = Get-Content app/services/k8s/deployments.yaml -Raw
$yaml = $yaml -replace 'acrordersr6gb4a3y', $ACR_NAME
$yaml = $yaml -replace 'sb-orders-r6gb4a3yeuz6y', "sb-orders-$SUFFIX"
$yaml = $yaml -replace 'pg-orders-r6gb4a3yeuz6y\.postgres\.database\.azure\.com', "pg-orders-$SUFFIX.postgres.database.azure.com"
$yaml = $yaml -replace 'Orders!r6gb4a3yeuz6y2026', "Orders!${SUFFIX}2026"
$yaml = $yaml -replace 'stordersr6gb4a3yeuz6y', "storders$SUFFIX"
$yaml = $yaml -replace 'eh-orders-r6gb4a3yeuz6y', "eh-orders-$SUFFIX"
$yaml = $yaml -replace '8a8c9b34-9779-4d5c-957f-eecfbe7c11a8', $MI_CLIENT_ID
$yaml = $yaml -replace '10\.0\.8\.4', $VM_IP
$yaml | Set-Content app/services/k8s/deployments-generated.yaml

kubectl apply -f app/services/k8s/deployments-generated.yaml
```

Deploy `orders-api` (not included in deployments.yaml):

```powershell
$COSMOS_EP = "https://cosmos-orders-$SUFFIX.documents.azure.com:443/"
$PG_CONN = "postgresql://ordersadmin:Orders!${SUFFIX}2026@pg-orders-$SUFFIX.postgres.database.azure.com:5432/ordersdb?sslmode=require"

@"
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
        image: $ACR_NAME.azurecr.io/orders-api:latest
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
          value: "$MI_CLIENT_ID"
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
"@ | kubectl apply -f -
```

Add NSG rule to allow HTTP traffic to the AKS LoadBalancer (AKS creates its own NSG on the subnet):

```powershell
$AKS_NSG = az network vnet subnet show -g $RG --vnet-name vnet-orders -n snet-aks `
    --query "networkSecurityGroup.id" -o tsv | Split-Path -Leaf
az network nsg rule create -g $RG --nsg-name $AKS_NSG -n AllowHTTP `
    --priority 200 --direction Inbound --access Allow --protocol Tcp `
    --destination-port-ranges 80 --source-address-prefix '*' -o none
```

Wait for all pods to be ready:

```powershell
kubectl get pods -w
# Wait until all 9 pods show 1/1 Running (Ctrl+C to exit)
```

### 1.10 Configure and Deploy Web App

```powershell
# Wait for the AKS LoadBalancer to get an external IP (1-2 minutes)
$API_IP = kubectl get svc orders-api -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
Write-Host "AKS API IP: $API_IP"

# Set Web App API URL
az webapp config appsettings set `
    -n "app-orders-web-$SUFFIX" -g $RG `
    --settings API_URL="http://$API_IP" -o none

# Deploy Web App code
Compress-Archive -Path app/web/* -DestinationPath web.zip -Force
az webapp deploy -n "app-orders-web-$SUFFIX" -g $RG --src-path web.zip --type zip -o none
Remove-Item web.zip
```

### 1.11 Seed Databases

```powershell
# Wait for API pods to be ready
Start-Sleep 30

$API_IP = kubectl get svc orders-api -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
Invoke-RestMethod "http://$API_IP/api/seed" -Method Post
```

Expected output:
```json
{"cosmos": "OK — 13 products, 3 categories", "postgres": "OK — 5 customers"}
```

### 1.12 Verify Deployment

```powershell
$WEB_URL = "https://app-orders-web-$SUFFIX.azurewebsites.net"
Write-Host "Web App: $WEB_URL"

# API health
Invoke-RestMethod "http://$API_IP/health"

# Product count (should be 12)
(Invoke-RestMethod "http://$API_IP/api/products").products.Count

# All 9 pods running
kubectl get pods

# Open in browser
Start-Process $WEB_URL
```

---

## Part 2: Set Up Azure SRE Agent

The SRE Agent at [sre.azure.com](https://sre.azure.com) monitors and investigates the Zava Sports Store workload.

### 2.1 Create the Agent

1. Go to [sre.azure.com](https://sre.azure.com)
2. Click **Create Agent**
3. Name: `zava-sre-agent` (or any name you prefer)
4. Resource Group: create a new one (e.g., `rg-zava-sre-agent`) — keep it separate from the app RG
5. Region: any (East US 2 recommended)

### 2.2 Configure Managed Resources

Under **Manage** → **Resources**:

1. Select your subscription
2. Add resource group: `rg-order-processing-app`

### 2.3 Add Knowledge Sources

Under **Build** → **Knowledge**:

1. Upload `config/inventory.json` — system inventory with all components, networking, identity

> **Important:** Before uploading, update `config/inventory.json` with your deployment's values:
> - Replace `subscription_id`, `subscription_name` with your subscription
> - Replace all resource names containing the suffix (e.g., `r6gb4a3yeuz6y`) with your `$SUFFIX`
> - Update `web_url`, `api_url`, MI `clientId`/`principalId`, and `natGatewayIp`
> - Same for `sre-agent-team-onboarding.md` — update subscription, web URL, and resource names

### 2.4 Add Code Access

Under **Build** → **Code**:

1. Connect GitHub → select repo: `mcaps-microsoft/zava-azure-sre-agent` (or your fork)
2. The agent reads `plugin.json` to discover the 4 custom skills

### 2.5 Add Connectors

Under **Manage** → **Connectors**:

| Connector | Purpose |
|-----------|---------|
| **Outlook** | Email notifications for incidents |
| **Teams** | Channel notifications + collaboration |
| **MCP MS Learn Docs** | Search Microsoft documentation |
| **Log Analytics Workspace** | Connect `law-orders-01` for log queries |
| **Application Insights** | Connect `ai-orders-01` for APM data |

### 2.6 Configure Incident Management

Under **Manage** → **Incident Management**:

1. Set **Azure Monitor** as the alert source
2. Create an **Automated Response Plan**:
   - **Name:** `Order Pipeline Failure RCA`
   - **Severity:** Sev-0
   - **Alert title contains:** `5xx`
   - **Mode:** Review (agent drafts investigation, human approves)
   - **Investigation depth:** Deep investigation
   - **Cooldown:** 24 hours

### 2.7 Set Up Agent Instructions (Team Onboarding)

Under **Build** → **Agent Instructions**:

1. Upload `sre-agent-team-onboarding.md` from the repo root
2. This gives the agent context about architecture, SLOs, component criticality, and escalation contacts

### 2.8 Select Built-in Tools

Under **Capabilities** → **Tools** → **Built-in Tools**:

Key tools to enable:
- `RunAzCliReadCommands` — run read-only Azure CLI
- `GetArmResourceAsJson` — read ARM resources
- `ExecutePythonCode` — run analysis scripts
- `CheckIfResourceExists` — verify resources
- `PlotBarChart` — generate visualizations
- `GetCurrentUtcTime` — timestamp operations
- `SearchMemory` / `SearchIncidentKnowledge` — leverage past investigations

### 2.9 Select Built-in Skills

Under **Capabilities** → **Skills** → **Built-in Skills**:

Select skills relevant to the workload:
- Azure Kubernetes Service diagnostics
- App Service diagnostics
- Virtual Machine diagnostics
- Network diagnostics
- Database diagnostics

### 2.10 Custom Skills

Under **Build** → **Skills**:

The repo contains 4 custom skills loaded via `plugin.json`:

| Skill | Purpose |
|-------|---------|
| `zava-reliability-check` | Advisor-based resiliency assessment + 3 supplemental checks |
| `zava-order-pipeline-health` | 10-step pipeline diagnosis across 7 services |
| `zava-e2e-synthetic-test` | Proactive synthetic order test using `prod-test-synthetic` |
| `zava-deployment-validation` | Post-deploy checks for all AKS workloads + backing services |

These load automatically when you add the GitHub repo under Code Access.

### 2.11 Assign RBAC Roles to Agent MI

Get the agent MI name from the agent's overview page, then assign roles:

```powershell
$AGENT_MI_NAME = "<your-agent-mi-name>"      # e.g., zava-sre-agent-7i2f67bwdogg4
$AGENT_RG = "<your-agent-rg>"                # e.g., rg-zava-sre-agent
$MI_PRINCIPAL = az identity show -n $AGENT_MI_NAME -g $AGENT_RG --query principalId -o tsv
$SUB_SCOPE = "/subscriptions/$SUB_ID"
$RG_SCOPE = "$SUB_SCOPE/resourceGroups/$RG"

# Subscription-level roles
az role assignment create --assignee-object-id $MI_PRINCIPAL --assignee-principal-type ServicePrincipal `
    --role "Reader" --scope $SUB_SCOPE -o none
az role assignment create --assignee-object-id $MI_PRINCIPAL --assignee-principal-type ServicePrincipal `
    --role "Monitoring Contributor" --scope $SUB_SCOPE -o none

# Resource group roles
$rgRoles = @(
    "Azure Kubernetes Service RBAC Reader",
    "Azure Kubernetes Service Cluster User Role",
    "Monitoring Reader",
    "Log Analytics Reader",
    "Storage Blob Data Reader",
    "API Management Service Reader Role",
    "API Management Workspace Reader"
)

foreach ($role in $rgRoles) {
    az role assignment create --assignee-object-id $MI_PRINCIPAL `
        --assignee-principal-type ServicePrincipal `
        --role $role --scope $RG_SCOPE -o none
    Write-Host "Assigned: $role"
}
```

---

## Part 3: Verify Everything

### 3.1 Quick Health Check

```powershell
kubectl get pods
$API_IP = kubectl get svc orders-api -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
Invoke-RestMethod "http://$API_IP/health"
```

### 3.2 Place a Test Order

Open the Web App URL in a browser and place an order. Watch the pipeline tracker — all 9 steps should complete in ~8-12 seconds.

### 3.3 SRE Agent Demo Prompts

| # | Prompt | What Agent Does |
|---|--------|-----------------|
| 1 | "Run a health check on the Zava Store app" | Checks all services: AKS pods, PG, Cosmos, SB, EH, VM, Storage |
| 2 | "Run a resiliency assessment" | Advisor findings + supplemental checks (locks, diag settings) |
| 3 | "Run an E2E synthetic test" | Places a $0.01 test order, validates all 9 pipeline steps |
| 4 | "Run a network and security assessment" | PE coverage, NSG rules, VNet integration, identity auth |
| 5 | "Pricing service is down — investigate" | RCA across AKS pods, dependencies, service status |

### 3.4 Break/Fix Demo

Use this script to simulate a live outage and demonstrate the SRE agent's RCA capabilities.

**Pre-requisites** — run once to connect to your AKS cluster:

```powershell
az account set --subscription $SUB_ID
az aks get-credentials -n aks-orders-01 -g rg-order-processing-app
kubectl get pods    # Verify all 9 pods are Running
```

**Step 1: Break** — scale pricing-svc to 0 replicas:

```powershell
kubectl scale deploy pricing-svc --replicas=0
```

This causes all new orders to fail at the pricing step (HTTP 500). Existing orders in the pipeline are unaffected.

**Step 2: Verify the break** — place an order in the Web App. It should fail with an error at checkout.

**Step 3: Ask the SRE Agent** — use one of these prompts:

- "Orders are failing — investigate"
- "Pricing service is down — what happened?"
- "Run an order pipeline health check"

The agent will trace the failure to `pricing-svc` having 0 replicas and recommend scaling it back up.

**Step 4: Fix** — restore pricing-svc:

```powershell
kubectl scale deploy pricing-svc --replicas=2
```

**Step 5: Verify the fix** — place another order. It should complete successfully through all 9 pipeline steps.

---

## Rebuild & Deploy (After Code Changes)

```powershell
# Rebuild a single service
az acr build --registry "acrorders$SUFFIX" --image orders-api:latest app/api/ -g $RG
kubectl rollout restart deployment/orders-api

# Rebuild web app
Compress-Archive -Path app/web/* -DestinationPath web.zip -Force
az webapp deploy -n "app-orders-web-$SUFFIX" -g $RG --src-path web.zip --type zip
Remove-Item web.zip
```

---

## Troubleshooting

| Problem | Fix |
|---------|-----|
| Bicep fails with `MissingSubscriptionRegistration` | Register the provider: `az provider register -n Microsoft.OperationsManagement` (see [1.2](#12-register-resource-providers)) |
| AKS state = `Failed` but cluster is running | Monitoring addon failed. Disable then re-enable: `az aks disable-addons -a monitoring` then `az aks enable-addons -a monitoring --workspace-resource-id <LAW_ID>` |
| Bicep re-deploy fails with preflight errors | Don't re-run Bicep after partial success. Check what exists with `az resource list -g $RG` and proceed with post-deploy steps |
| `kubectl` returns `Unauthorized` | Add your IP to AKS authorized ranges. Use `api.ipify.org` not `ifconfig.me`: `$MY_IP = (Invoke-RestMethod "https://api.ipify.org").Trim()` |
| Cosmos returns `Forbidden` — RBAC error | Assign data plane role: `az cosmosdb sql role assignment create --role-definition-id "00000000-0000-0000-0000-000000000002" --principal-id <MI_PRINCIPAL> --scope "/"` |
| Cosmos returns `Forbidden` — IP blocked | AKS outbound IP differs from NAT GW IP. Add AKS LB IP to Cosmos: `az cosmosdb update --ip-range-filter "<AKS_OUTBOUND_IP>"` |
| PG connection timeout from AKS | AKS outbound goes through LB (not NAT GW). Get AKS IP: `az aks show --query "networkProfile.loadBalancerProfile.effectiveOutboundIPs"`, add to PG firewall |
| PG firewall change fails with `InactiveServerState` | PG Burstable auto-stops. Run `az postgres flexible-server start` first |
| MI auth fails in AKS pods (`Identity not found`) | MI must be assigned to VMSS nodes AND instances updated. See [1.9](#19-deploy-aks-workloads) |
| Pods in `ImagePullBackOff` | Attach ACR: `az aks update -n aks-orders-01 -g $RG --attach-acr "acrorders$SUFFIX"` |
| Web App shows 502 or fails to start | Must set `SCM_DO_BUILD_DURING_DEPLOYMENT=1` BEFORE deploying, plus startup command. Verify API_URL points to AKS LB IP. |
| VM `setup.sh` fails with `--break-system-packages` | Ubuntu 22.04 pip doesn't support this flag. Use Python venv instead (see [1.7](#17-create-fulfillment-vm)) |
| SB/EH auth failures | These use `disableLocalAuth=true`. App must use Managed Identity. Also add AKS outbound IP to SB/EH IP rules. |
| `Invoke-RestMethod ifconfig.me` returns HTML | Use `Invoke-RestMethod "https://api.ipify.org"` instead — returns plain text |
| Cosmos VNet rule update takes forever | Cosmos account updates take 5-15 minutes. Be patient, or use IP firewall rules instead of VNet rules. |
| orders-api pods missing after K8s deploy | The `deployments.yaml` doesn't include orders-api. Deploy it separately or add to the YAML. |

---

## Lessons Learned

### Infrastructure & Networking (Critical)

- **Resource providers** must be registered before Bicep — `Microsoft.OperationsManagement` and `Microsoft.ContainerRegistry` are commonly missing in new MCAP subscriptions
- **AKS monitoring addon** fails silently if `Microsoft.OperationsManagement` not registered — cluster shows `Failed` but is actually running. Fix: disable/re-enable addon after registering the provider
- **snet-aks needs service endpoints** — Bicep only adds them to snet-app/snet-func. AKS pods can't reach Cosmos/Storage/EH/KV via VNet without service endpoints on their subnet
- **AKS outbound IP ≠ NAT Gateway IP** — snet-aks doesn't have NAT Gateway. AKS pods egress through the AKS load balancer public IP, not the NAT GW. All firewall rules (PG, SB, Cosmos IP filter) must use the AKS LB outbound IP
- **Cosmos VNet rule updates take 5-15 minutes** — don't re-run commands while it's `Updating`. Use IP firewall rules as a faster alternative
- **PostgreSQL Burstable auto-stops** — after ~10 min of no traffic, B1ms tier stops the server. Must `az postgres flexible-server start` before adding firewall rules

### Identity & Auth (Critical)

- **MI must be assigned to AKS VMSS** — creating the MI in Bicep isn't enough. Must: (1) assign MI to each VMSS in MC_ RG, (2) run `az vmss update-instances --instance-ids '*'` to propagate
- **Cosmos DB data plane RBAC** is separate from ARM RBAC — must assign `00000000-0000-0000-0000-000000000002` (Built-in Data Contributor) via `az cosmosdb sql role assignment create`
- **MCAP policies**: No storage keys (`allowSharedKeyAccess=false`), no Cosmos/SB/EH local auth (`disableLocalAuth=true`). Everything must use Managed Identity + RBAC.

### Deployment Process

- **Bicep takes 15-25 minutes** (AKS + Redis are slowest). Don't interrupt or re-run on partial failure.
- **deployments.yaml has hardcoded values** — ACR name, suffix, MI client ID, connection strings must all be substituted before applying. orders-api deployment is missing and must be added.
- **Web App deployment** requires: (1) `SCM_DO_BUILD_DURING_DEPLOYMENT=1` app setting, (2) startup command `gunicorn -b 0.0.0.0:8000 ...`, (3) `API_URL` pointing to AKS LB IP — all set BEFORE zip deploy
- **VM setup.sh** must use Python venv (not `pip3 install --break-system-packages`). Also must update systemd ExecStart to point to venv python.
- **ACR must be attached to AKS** (`az aks update --attach-acr`) before K8s deploy or pods get `ImagePullBackOff`
- **Use `api.ipify.org`** to get your IP in PowerShell, not `ifconfig.me` (returns HTML)

### Application

- **Cold starts**: gunicorn `--preload` + `_warmup()` at import time reduces first request from 10-15s to 0.6s
- **Worker SB polling**: use long-lived `for msg in receiver:` iterator, not reconnect loops
- **Pipeline visibility**: 1.5s `time.sleep()` between worker steps makes progression visible in the UI
- **AMQP log noise**: suppress `uamqp` and `azure.eventhub` loggers to WARNING level

### SRE Agent Skills

- **Advisor JMESPath**: `--query` filters fail in the agent tool environment — filter in post-processing
- **AKS managed RG**: Advisor returns VMSS findings in `MC_*` resource group — skills must include it
- **PE NIC exclusion**: PE NICs don't support accelerated networking — exclude `pe-*.nic.*`
- **Diagnostic settings API**: `az monitor diagnostic-settings list` fails for most resource types in the agent — use ARM REST API via ExecutePythonCode
- **AKS monitoring**: AKS uses DCR, not diagnostic settings — check for `MSCI-*` DCR resources
- **Spoiler prevention**: Don't put known gaps or break/fix answers in agent-accessible files — move to local-only docs

---

## Git

| Remote | URL | Purpose |
|--------|-----|---------|
| `mcaps` | `https://github.com/mcaps-microsoft/zava-azure-sre-agent.git` | Primary org repo |
| `origin` | `https://github.com/abmir_microsoft/order-processing-app.git` | Dev repo |

| Tag | Description |
|-----|-------------|
| `v1.0-pre-redesign` | Baseline before AKS migration |
| `v2.0-redesign` | AKS-native API+worker, VM, PEs |
| `v2.1-stable` | Stable app + 4 custom SRE skills |
| `v2.1-pre-readme-rewrite` | Before comprehensive README rewrite |

---

## Repo Structure

```
zava-azure-sre-agent/
├── app/
│   ├── api/                       Flask REST API (runs in AKS)
│   │   ├── app.py                 Routes: products, orders, health, seed
│   │   ├── Dockerfile             Python 3.11 + gunicorn --preload
│   │   └── requirements.txt       Flask, azure-cosmos, azure-servicebus, etc.
│   ├── web/                       Flask Web Frontend (App Service)
│   │   ├── app.py                 HTTPS proxy to AKS API
│   │   └── templates/index.html   Zava Sports Store SPA
│   ├── worker/                    Order Worker (runs in AKS)
│   │   ├── app.py                 SB queue → fulfill → ship → complete
│   │   └── Dockerfile             Python 3.11 + gunicorn --preload
│   ├── services/                  AKS Microservices
│   │   ├── pricing/               Discount + tax calculation
│   │   ├── inventory/             Stock level simulation
│   │   ├── shipping/              Tracking # + delivery estimate
│   │   └── k8s/deployments.yaml   K8s manifests (needs suffix substitution)
│   ├── vm/                        Fulfillment VM
│   │   ├── fulfillment-service.py Flask app on port 8080
│   │   ├── order-fulfill.service  systemd unit file
│   │   └── setup.sh               VM bootstrap script
│   ├── db/                        Database seeds
│   └── infra/                     Infrastructure
│       ├── main.bicep             Base resources (VNet, PaaS, AKS)
│       ├── deploy.ps1             Deployment orchestrator
│       └── configure.ps1          Post-deploy configuration
├── skills/
│   ├── zava-reliability-check/    Advisor + supplemental resiliency checks
│   ├── zava-order-pipeline-health/ 10-step pipeline diagnosis
│   ├── zava-e2e-synthetic-test/   Proactive synthetic order test
│   └── zava-deployment-validation/ Post-deploy validation
├── config/
│   └── inventory.json             System inventory (SRE agent knowledge source)
├── sre-agent-team-onboarding.md   Agent instructions (architecture, SLOs, escalation)
├── plugin.json                    SRE Agent skill plugin manifest
├── tests/                         Validation scripts
└── README.md                      This file
```
