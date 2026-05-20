# Zava Sports Store (Order Processing App) — Azure SRE Agent Demo

A production-grade order processing application on Azure demonstrating Azure SRE Agent capabilities across 15+ interconnected services (PaaS, IaaS, AKS). The application uses AKS for API, worker, and microservices, a VM for legacy fulfillment, and Private Endpoints for MCAP security compliance.

## Architecture (v2.0)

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
- Python 3.11+
- `kubectl` (for AKS microservices)
- Azure Functions Core Tools v4 (optional — can use zip deploy)

### Deploy Everything

```powershell
# Clone the repo
git clone <repo-url>
cd order-processing-app

# Deploy infrastructure + app code
cd app/infra
.\deploy.ps1 -SubscriptionId "<your-subscription-id>"

# Post-deployment: RBAC, app settings, identity-based auth
.\configure.ps1
```

### Validate

```powershell
# Run the E2E test suite
cd ../../tests
.\e2e-test.ps1
```

---

## Deployment Guide

### Step 1: Infrastructure (Bicep)

The `app/infra/main.bicep` template deploys all 16 services in a single resource group. Takes ~10-15 minutes.

### Step 2: Post-Deployment Configuration

`app/infra/configure.ps1` handles critical configuration that can't be done in Bicep:

- **RBAC role assignments** — SB Data Sender/Receiver, EH Data Sender, Storage Blob Data Owner/Contributor, KV Secrets User
- **App settings** — identity-based Service Bus/Storage/Event Hub connections (no connection strings)
- **Function deployment** — zip deploy with Oryx remote build for Python packages
- **Database seeding** — PostgreSQL schema + customers, Cosmos DB products + categories
- **APIM API import** — OpenAPI spec import and backend configuration

### Step 3: Validate

Run `tests/e2e-test.ps1` to verify the full order flow end-to-end.

---

## Manual Testing Guide

See [docs/manual-testing-guide.md](docs/manual-testing-guide.md) for a portal-based walkthrough covering:

1. Browsing the web frontend
2. Creating orders through the UI
3. Watching Service Bus queue metrics
4. Monitoring Function App invocations
5. Checking blob storage receipts
6. Viewing Event Hub event stream
7. Querying PostgreSQL for order status changes
8. Testing APIM with subscription keys

---

## SRE Agent Setup

### 1. Create SRE Agent at sre.azure.com
- Add `rg-order-processing-app` as managed resource
- Grant agent MI: Reader + Monitoring Contributor on the RG

### 2. Import Skill
From this repo → Plugins → install `azure-reliability-check`

### 3. Upload Knowledge Files
Upload to Knowledge Sources:
- `knowledge/our-standards.md` — WAF baselines and org thresholds
- `config/inventory.json` — System inventory

### 4. Add Connectors
- Log Analytics workspace (`law-orders-01`)
- Application Insights (`ai-orders-01`)
- Teams channel (for notifications)

### 5. Create Scheduled Task
*"Every Monday at 9 AM, run resiliency assessment for rg-order-processing-app and post summary to Teams"*

---

## SRE Agent Scenarios (T1–T4)

### T1: Monitoring & Detection
| # | Ask the Agent | What It Exercises |
|---|--------------|-------------------|
| 1 | *"Any errors in the last hour?"* | App Insights exceptions, KQL queries |
| 2 | *"Is AKS healthy? Any pod crashes?"* | kubectl, Container Insights |
| 3 | *"Check PostgreSQL connection count and CPU"* | Azure Monitor metrics |
| 4 | *"Show me Service Bus dead-letter messages"* | SB metrics, queue diagnostics |

### T2: Diagnostics & RCA
| # | Ask the Agent | What It Exercises |
|---|--------------|-------------------|
| 5 | *"Why is the web app slow?"* | App Insights traces, dependency correlation |
| 6 | *"Why are orders stuck in pending?"* | Cross-service RCA: API → SB → Function → PG |
| 7 | *"Function App is failing, diagnose"* | Function logs, DLQ analysis, identity issues |
| 8 | *"Redis cache hit ratio is low, investigate"* | Redis metrics, cache configuration |

### T3: Assessment & Compliance
| # | Ask the Agent | What It Exercises |
|---|--------------|-------------------|
| 9 | *"Run resiliency assessment"* | Custom skill — 12-point WAF checklist |
| 10 | *"Security review for rg-order-processing-app"* | ARM queries + knowledge file standards |
| 11 | *"Any Advisor recommendations?"* | Azure Advisor API |
| 12 | *"What's our cost this month?"* | Cost Management API |

### T4: Remediation & Action
| # | Ask the Agent | What It Exercises |
|---|--------------|-------------------|
| 13 | *"Upgrade Redis to Standard for SLA"* | Resource modification |
| 14 | *"Enable AKS autoscaler on user pool"* | AKS configuration change |
| 15 | *"Add resource lock to PostgreSQL"* | Lock management |
| 16 | *"Fix the recommendation pod — add probes"* | kubectl apply, deployment update |

### Induced Failure Scenarios (for Demo)
| Failure | How to Induce | What Agent Should Do |
|---------|--------------|---------------------|
| API 500 errors | Stop PostgreSQL: `az postgres flexible-server stop` | Detect errors, correlate to PG, suggest restart |
| Order processing stuck | Disable function: `az functionapp stop` | Find SB queue backup, dead letters, restart func |
| Slow responses | Scale AKS to 0 nodes: `az aks nodepool scale --node-count 0` | Detect pod pending, identify capacity issue |
| Cache miss storm | Flush Redis: `az redis force-reboot` | Detect latency spike, trace to Redis, verify recovery |
| Auth failures | Remove MI RBAC: `az role assignment delete` | Detect 403s, identify missing role, suggest fix |

---

## Deployment Lessons Learned

See [docs/deployment-lessons.md](docs/deployment-lessons.md) for the full writeup. Key takeaways:

1. **Azure Policy enforcement** — Subscription policies can enforce `disableLocalAuth: true` on Storage, Service Bus, and Event Hub. All auth MUST be identity-based (no connection strings).
2. **Function App Python deployment** — Must use Oryx remote build (`SCM_DO_BUILD_DURING_DEPLOYMENT=true` via Kudu zipdeploy header). Plain zip deploy wipes `.python_packages`.
3. **SB trigger identity-based auth** — Requires `__fullyQualifiedNamespace`, `__credential=managedidentity`, and `__clientId` app settings (triple-underscore pattern).
4. **psycopg2 JSONB auto-deserialization** — `row[n]` from JSONB columns returns Python dicts, not strings. Don't call `json.loads()` on them.
5. **Storage blob identity auth** — Use `BlobServiceClient(account_url=..., credential=DefaultAzureCredential(...))`, never `from_connection_string()`.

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
