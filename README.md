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
$MY_IP = (Invoke-RestMethod ifconfig.me).Trim()
$NAT_IP = az network public-ip show -n pip-nat-orders -g $RG --query ipAddress -o tsv

az aks update -n aks-orders-01 -g $RG `
    --api-server-authorized-ip-ranges "$MY_IP/32,$NAT_IP/32" `
    -o none
```

Generate K8s manifests with your environment values:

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

```powershell
# Break: scale pricing-svc to 0
kubectl scale deploy pricing-svc --replicas=0

# Agent prompt: "Orders are failing — investigate"
# Agent traces failure to pricing-svc being down

# Fix: restore
kubectl scale deploy pricing-svc --replicas=2
```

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
| `kubectl` returns `Unauthorized` | Add your IP to AKS authorized ranges (see [1.9](#19-deploy-aks-workloads)) |
| VM run-command fails with "command line too long" | Use base64 encode/decode approach (see [1.7](#17-create-fulfillment-vm)) |
| Orders stuck at "fulfilling" | Check VM: `az vm run-command invoke -g $RG -n vm-orders-fulfill --command-id RunShellScript --scripts "systemctl status order-fulfill"` |
| Web App shows 502 | Verify API_URL: `az webapp config appsettings list -n "app-orders-web-$SUFFIX" -g $RG --query "[?name=='API_URL'].value" -o tsv` |
| Pods in `ImagePullBackOff` | Attach ACR: `az aks update -n aks-orders-01 -g $RG --attach-acr "acrorders$SUFFIX"` |
| SB/EH auth failures | These use `disableLocalAuth=true` — connection strings won't work. App must use Managed Identity. |

---

## Lessons Learned

### Deployment

- **Resource providers** must be registered before Bicep deployment — `Microsoft.OperationsManagement` is commonly missing and causes AKS monitoring addon failures
- **AKS + Redis** take 10-15 minutes each — total Bicep deployment is 15-25 minutes
- **VM run-command** has a ~4KB output buffer and command-line length limits — use base64 for long scripts
- **ACR must be attached to AKS** before deploying K8s manifests (`az aks update --attach-acr`)
- **AKS authorized IP ranges** must include your workstation IP AND the NAT Gateway IP
- **deployments.yaml** has hardcoded values from the original deployment — must substitute suffix, MI client ID, ACR name before applying

### MCAP Subscription Policies

- **No storage account keys** — `allowSharedKeyAccess: false`; use Managed Identity + RBAC
- **No Cosmos DB / Service Bus / Event Hub local auth** — `disableLocalAuth: true`; use identity-based auth only
- **No Key Vault public access** — put config in App Settings directly, don't depend on KV for runtime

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
