# Zava Sports Store — Azure SRE Agent Demo

A production-grade e-commerce application on Azure demonstrating Azure SRE Agent capabilities across 12+ interconnected services (PaaS, IaaS, AKS). The application uses AKS for API, worker, and microservices, a VM for legacy fulfillment, and Private Endpoints for MCAP security compliance.

**GitHub:** `mcaps-microsoft/zava-azure-sre-agent`

## Architecture

![Azure SRE Agent for Zava Sports Store](docs/Azure-SRE-Agent-for-Zava-Sports-Store.png)

## Order Processing Flow (v2.0)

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

### Order Lifecycle Flow

```
1. BROWSE    User → Web App (HTTPS) → proxy → AKS API → Cosmos DB (products)

2. PRICE     AKS API → AKS pricing-svc (discount + tax)           [REQUIRED]

3. STOCK     AKS API → AKS inventory-svc (availability check)     [REQUIRED]

4. CREATE    AKS API → PostgreSQL (status: created)                [via PE]

5. SUBMIT    AKS API → Service Bus (status: submitted)             [via IP fw]

6. ACCEPT    AKS worker ← Service Bus → PG (status: accepted)

7. FULFILL   AKS worker → VM fulfillment engine (status: fulfilling)

8. SHIP      AKS worker → AKS shipping-svc (status: shipped)

9. COMPLETE  AKS worker → Storage (receipt) + Event Hub (event)
             AKS worker → PostgreSQL (status: completed)
```

### Components

| Service | Resource Name | Purpose |
|---------|--------------|---------|
| API Management | `apim-orders-{suffix}` | API gateway (deployed, not wired) |
| App Service (Web) | `app-orders-web-{suffix}` | Flask frontend — HTTPS proxy to AKS API |
| **AKS** | `aks-orders-01` | API + worker + 3 microservices (in VNet, workload identity) |
| **ACR** | `acrorders{suffix}` | Container images: orders-api, order-worker, pricing/inventory/shipping |
| **VM** | `vm-orders-fulfill` | Fulfillment engine — legacy backend service (port 8080) |
| PostgreSQL Flexible | `pg-orders-{suffix}` | Orders + customers — Private Endpoint |
| Cosmos DB | `cosmos-orders-{suffix}` | Product catalog — VNet SE + Private Endpoint |
| Service Bus | `sb-orders-{suffix}` | `orders-new` queue — IP firewall + identity auth |
| Event Hub | `eh-orders-{suffix}` | `order-events` hub — VNet SE + identity auth |
| Storage Account | `storders{suffix}` | `order-receipts` container — VNet SE, no key access |
| Key Vault | `kv-orders-{suffix}` | Connection strings — VNet SE, public disabled |
| Application Insights | `ai-orders-01` | APM — via AMPLS Private Endpoint |
| Log Analytics | `law-orders-01` | Central logs — via AMPLS Private Endpoint |
| VNet | `vnet-orders` | Subnets: snet-aks (/22), snet-app, snet-vm, snet-pe |
| Managed Identity | `id-orders-app` | User-assigned MI + AKS workload identity |

### AKS Workloads

| Deployment | Replicas | Service Type | Role |
|-----------|----------|-------------|------|
| `orders-api` | 2 | LoadBalancer (public) | REST API |
| `order-worker` | 1 | none | SB queue processor → fulfill → ship → complete |
| `pricing-svc` | 2 | LoadBalancer (internal) | Discount + tax calculation |
| `inventory-svc` | 2 | LoadBalancer (internal) | Stock availability check |
| `shipping-svc` | 2 | LoadBalancer (internal) | Tracking # + delivery estimate |

### Data Flow

1. **User** browses products through **Web App** (HTTPS) → proxy → **AKS API** → **Cosmos DB** (products)
2. User adds to cart → AKS API calls **pricing-svc** (discount + tax) and **inventory-svc** (stock check) — both REQUIRED
3. User places order → API writes to **PostgreSQL** (status: created) via PE, sends to **Service Bus** (status: submitted)
4. **AKS worker** picks up from SB → updates PG (accepted) → calls **VM fulfillment** (fulfilling) → calls **shipping-svc** (shipped) → saves receipt to **Storage** → publishes to **Event Hub** → updates PG (completed)
5. Event Hub → **Fabric Workspace** for sales analytics [NOT YET IMPLEMENTED]

### Intentional Gaps (For SRE Agent to Discover)

The infrastructure includes deliberate misconfigurations that the SRE agent should flag:

| Gap | What's Wrong | WAF Pillar |
|-----|-------------|------------|
| Storage LRS | No geo-redundancy, single region only | Reliability |
| PostgreSQL no HA | Single instance, no zone-redundant HA | Reliability |
| AKS single zone | Nodes only in zone 1+2, not 3-zone spread | Reliability |
| AKS no autoscaler | Fixed node count, can't handle load spikes | Performance |
| shipping-svc no probes | No liveness/readiness, no resource limits, no PDB | Reliability |
| VM no backup | No Azure Backup configured on fulfillment VM | Reliability |
| VM no redundancy | Single VM, no scale set or availability set | Reliability |
| APIM not wired | API gateway deployed but not in traffic path | Security |
| No resource locks | Production resources can be accidentally deleted | Operations |
| Event Hub → Fabric gap | Analytics pipeline not implemented | Operations |

---

## Quick Start

### Prerequisites

- Azure CLI (`az`) — logged in with Contributor access
- PowerShell 7+
- `kubectl` — connected to AKS cluster
- Docker or Azure ACR for container builds

### Verify the Running App

```powershell
# Set subscription
az account set --subscription f0d2c784-7d0e-4782-b092-cfe836ad97e5

# Check all services
$suffix = "r6gb4a3yeuz6y"
kubectl get pods                                                    # AKS workloads
az postgres flexible-server show -n "pg-orders-$suffix" -g rg-order-processing-app --query state -o tsv
az vm show -g rg-order-processing-app -n vm-orders-fulfill -d --query powerState -o tsv

# Test E2E
Invoke-RestMethod "http://172.168.38.203/health"                    # API health
Invoke-RestMethod "http://172.168.38.203/api/products"              # Products from Cosmos
```

### Web App URL

```
https://app-orders-web-r6gb4a3yeuz6y.azurewebsites.net
```

### Rebuild & Deploy (after code changes)

```powershell
# Rebuild a service image
az acr build --registry acrordersr6gb4a3y --image orders-api:latest app/api/ -g rg-order-processing-app

# Restart the AKS deployment
kubectl rollout restart deployment/orders-api

# Rebuild web app
Compress-Archive -Path app/web/* -DestinationPath web.zip -Force
az webapp deploy -n "app-orders-web-r6gb4a3yeuz6y" -g rg-order-processing-app --src-path web.zip --type zip
```

---

## SRE Agent Setup

1. Create agent at `sre.azure.com` → name: `sre-agent-orders` (in `rg-sre-agent-orders`)
2. Add `rg-order-processing-app` as managed resource
3. Connect Azure Monitor as incident platform
4. Add connectors: Teams Channel, MS Outlook, GitHub
5. Upload knowledge source: `config/inventory.json`
6. Import skill plugin from GitHub repo: `mcaps-microsoft/zava-azure-sre-agent`

### Demo Use Cases

| # | Prompt | What Agent Does |
|---|--------|-----------------|
| 1 | "Run a health check on the Zava Store app" | Checks all services: AKS pods, PG, Cosmos, SB, EH, VM, Storage |
| 2 | "The API is responding slowly — investigate" | Traces App Insights → dependency calls → identifies slow service |
| 3 | "Investigate orders stuck in pending status" | Checks SB queue depth, worker logs, VM health |
| 4 | "Run a resiliency and security assessment" | Finds intentional gaps: AKS single-zone, PG no HA, VM no backup |
| 5 | "Show order processing trends" | Queries App Insights for request rates, error rates, volumes |

### Break/Fix Scripts

```powershell
# Break: AKS pricing down → orders fail with 503
kubectl scale deploy pricing-svc --replicas=0

# Break: VM fulfillment down → orders stuck at "accepted"
az vm run-command invoke -g rg-order-processing-app -n vm-orders-fulfill --command-id RunShellScript --scripts "sudo systemctl stop order-fulfill"

# Break: Worker stopped → orders stuck at "submitted"
kubectl scale deploy order-worker --replicas=0

# Fix all:
kubectl scale deploy pricing-svc --replicas=2
kubectl scale deploy order-worker --replicas=1
az vm run-command invoke -g rg-order-processing-app -n vm-orders-fulfill --command-id RunShellScript --scripts "sudo systemctl start order-fulfill"
```

See [docs/manual-testing-guide.md](docs/manual-testing-guide.md) for a portal-based walkthrough.

---

## Git

| Remote | URL | Purpose |
|--------|-----|---------|
| `mcaps` | `https://github.com/mcaps-microsoft/zava-azure-sre-agent.git` | Primary org repo |
| `origin` | `https://github.com/abmir_microsoft/order-processing-app.git` | Dev repo |

| Tag | Description |
|-----|-------------|
| `v1.0-pre-redesign` | Baseline before AKS migration (App Service API, Function App, Redis) |
| `v2.0-redesign` | Current: AKS-native API+worker, VM, PEs, no Redis/FuncApp |

---

## Documentation

- [docs/lessons-learned.md](docs/lessons-learned.md) — Full lessons learned (v1.0 + v2.0 redesign)
- [docs/deployment-lessons.md](docs/deployment-lessons.md) — Identity auth patterns, deployment gotchas
- [docs/manual-testing-guide.md](docs/manual-testing-guide.md) — Portal-based testing walkthrough
- [config/inventory.json](config/inventory.json) — System inventory for SRE Agent knowledge source

---

## Repo Structure

```
order-processing-app/
├── app/
│   ├── api/                       Flask REST API (App Service)
│   │   ├── app.py                 Routes: products, orders, health
│   │   ├── requirements.txt       Flask, psycopg2, azure-cosmos, redis, etc.
│   │   ├── openapi.json           OpenAPI 3.0 spec for APIM import
│   │   └── startup.txt            Gunicorn startup command
│   ├── web/                       Flask Web Frontend (App Service)
│   │   ├── app.py                 Serves index.html with API_URL
│   │   ├── templates/index.html   SPA: product catalog + order placement
│   │   └── requirements.txt       Flask, gunicorn
│   ├── functions/                 Order Processor (Function App)
│   │   ├── function_app.py        SB trigger → PG + Blob + EH
│   │   ├── host.json              Functions v4 config
│   │   └── requirements.txt       azure-functions, azure-identity, etc.
│   ├── services/                  AKS Microservices
│   │   ├── pricing/               Dynamic pricing by time of day
│   │   ├── inventory/             Stock level simulation
│   │   ├── recommendation/        Product recommendations (intentionally no probes)
│   │   └── k8s/deployments.yaml   Kubernetes manifests
│   ├── db/                        Database
│   │   ├── schema.sql             PostgreSQL DDL
│   │   └── seed.py                Seed PG + Cosmos DB
│   └── infra/                     Infrastructure
│       ├── main.bicep             All 16 resources (500+ lines)
│       ├── deploy.ps1             Deployment orchestrator
│       └── configure.ps1          Post-deploy: RBAC, settings, seeding
├── tests/
│   └── e2e-test.ps1               End-to-end validation script
├── docs/
│   ├── architecture.png           Architecture diagram
│   ├── manual-testing-guide.md    Portal-based testing walkthrough
│   └── deployment-lessons.md      Issues encountered and fixes
├── skills/
│   └── azure-reliability-check/   Azure Advisor reliability check + supplemental ARG queries
├── knowledge/
│   └── our-standards.md           WAF standards + org thresholds
├── config/
│   └── inventory.json             System inventory for agent
├── onboarding/
│   └── team-onboarding.md         SRE agent setup playbook
├── .github/
│   └── copilot-instructions.md    Repo context for Copilot
├── plugin.json                    SRE Agent plugin manifest
└── README.md                      This file
```
