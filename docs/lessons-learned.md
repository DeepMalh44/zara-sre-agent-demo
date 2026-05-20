# Zava Sports Store (Order Processing App) — Lessons Learned

Compiled from all development, deployment, and SRE Agent integration sessions (May 2026).

**v2.0 Redesign (May 20, 2026)**: Major architecture change — API and worker moved from App Service/Function App to AKS. Redis removed. VM fulfillment engine added. Private Endpoints for Cosmos DB and PostgreSQL. Shopping cart UI with AKS pricing labels.

---

## Table of Contents

1. [Architecture Decisions](#1-architecture-decisions)
2. [MCAP Subscription Policy Enforcement](#2-mcap-subscription-policy-enforcement)
3. [Function App Deployment (Legacy)](#3-function-app-deployment)
4. [Networking & Security Hardening](#4-networking--security-hardening)
5. [Service-Specific Auth Patterns](#5-service-specific-auth-patterns)
6. [AKS Microservices](#6-aks-microservices)
7. [SRE Agent Integration](#7-sre-agent-integration)
8. [Skills Strategy](#8-skills-strategy)
9. [Demo & Testing](#9-demo--testing)
10. [Cost Management](#10-cost-management)
11. [Git & Branching Strategy](#11-git--branching-strategy)
12. [Deployment Script Design](#12-deployment-script-design)
13. [Operational Scripts](#13-operational-scripts)
14. [v2.0 Redesign Lessons](#14-v20-redesign-lessons)

---

## 1. Architecture Decisions

### v2.0 Architecture (Current)

| Component | Service | Role |
|-----------|---------|------|
| Web Frontend | App Service (S1) | Flask UI, proxies API calls for HTTPS |
| API | AKS (public LB) | REST API, workload identity |
| Worker | AKS pod | SB polling, order processing pipeline |
| pricing-svc | AKS (internal LB) | Discounts + tax calculation |
| inventory-svc | AKS (internal LB) | Stock checks |
| shipping-svc | AKS (internal LB) | Tracking numbers |
| Fulfillment | VM (B2s) | Legacy backend service |
| Database | PostgreSQL Flex (PE) | Order records |
| Catalog | Cosmos DB (VNet SE + PE) | Product catalog |
| Queue | Service Bus Standard | Order queue (IP firewall) |
| Events | Event Hub Standard | Order completion events |
| Storage | Storage Account | Receipt PDFs |
| Secrets | Key Vault | Connection strings |
| Monitoring | App Insights + LAW | Telemetry via AMPLS PE |
| Registry | ACR Basic | Container images |

### Previous Architecture (v1.0 — pre-redesign, see tag `v1.0-pre-redesign`)

| Layer | Service | Purpose |
|-------|---------|---------|
| Ingress | Azure API Management | API gateway (not wired in — intentional gap) |
| Frontend | App Service (Web) | Flask web UI — product catalog + order form |
| API | App Service (REST API) | Backend REST API — orders CRUD, product catalog |
| Database | PostgreSQL Flexible Server | Order records (ordersdb) |
| Catalog | Cosmos DB (NoSQL) | Product catalog |
| Cache | Azure Cache for Redis | Session + API cache (Basic C0 — intentional gap) |
| Workers | Azure Functions App | SB trigger — processes orders async |
| Queue | Service Bus (Standard) | Order message queue (`orders-new`) |
| Events | Event Hub | `order-events` — completed order telemetry |
| Storage | Storage Account | Ticket receipts / PDFs |
| Secrets | Key Vault | Connection strings + keys |
| Compute | AKS | Microservices: pricing, inventory, recommendation (stubs) |
| Analytics | Event Hub → Fabric | Sales analytics pipeline (NOT YET implemented) |
| Monitoring | App Insights + LAW | Telemetry, logs, metrics |

### Order Lifecycle Flow

1. **User → Web App** → loads products from API (Redis cache hit or Cosmos/PG miss)
2. **Click Order → API** → writes order to PostgreSQL (status: `created`) + sends message to Service Bus
3. **Function App** picks up SB message → updates PG status to `completed` + saves receipt blob to Storage + sends event to Event Hub
4. **Web App** shows order status transition: `created` → `pending` → `completed`

### Key Architecture Decision: Function App → Container Apps Migration (SAP SRE Proxy)

- Function App with VNet integration repeatedly failed during deployment — `func publish` blocked when VNet integration is active
- SCM endpoint unreachable through VNet = can't deploy code
- Decision: migrated SRE proxy from Azure Functions to **FastAPI on Container Apps** for the SAP project
- Order processing app kept Function Apps but with lessons below

### Why Container Apps Over Function Apps (for proxy-type workloads)

| Factor | Function App | Container App |
|--------|-------------|---------------|
| Deploy w/ VNet | Must remove VNet → publish → re-add VNet | Docker push to ACR → restart (VNet stays) |
| Cold start | Yes (Consumption plan) | Configurable min replicas |
| Auth model | Complex identity-based storage settings | Standard env vars |
| Complexity | `host.json` + bindings + Oryx build | Dockerfile + `az containerapp up` |

---

## 2. MCAP Subscription Policy Enforcement

**These hit us repeatedly. Every single one caused deployment failures.**

### Storage: `allowSharedKeyAccess = false`

- `BlobServiceClient.from_connection_string()` fails with `KeyBasedAuthenticationNotPermitted`
- `az functionapp deployment source config-zip` also fails because it uses storage keys internally
- Fix: `DefaultAzureCredential` + account URL, never connection strings

### Service Bus: `disableLocalAuth = true`

- Connection strings don't work
- SB trigger needs triple-underscore (`__`) pattern in app settings (see Section 5)

### Event Hub: `disableLocalAuth = true`

- Same as SB — `DefaultAzureCredential` required

### Cosmos DB: `disableLocalAuth = true`

- Account key in connection string rejected
- Fix: AAD auth via `DefaultAzureCredential`

### Key Vault: Public access denied

- Can't read secrets from local machine or non-VNet-integrated apps
- Fix: Put config values in App Settings directly, don't depend on KV for runtime config

### SecurityControl=Ignore Tag

- Emergency escape hatch: tag resources with `SecurityControl=Ignore` to get 14-day policy exception
- Use sparingly — policies re-enforce after 14 days

---

## 3. Function App Deployment

### Python Version Mismatch

- Local Python 3.13, Function App expects 3.11
- `func azure functionapp publish` warns about version mismatch
- Fix: Set Function App to Python 3.13 (`az functionapp config set --linux-fx-version "Python|3.13"`) or use `--build remote`

### `func publish` + VNet Integration = Deadlock

- With VNet integration enabled, SCM site becomes unreachable → `func publish` hangs
- Deployment gets stuck in "in progress" state, blocking subsequent deploys
- Fix sequence: Remove VNet integration → publish → re-add VNet integration
- Or use Kudu zipdeploy API with `SCM_DO_BUILD_DURING_DEPLOYMENT=true` header

### Oryx Remote Build Required

- Standard zip deploy does NOT run `pip install` — `.python_packages` gets wiped
- Function appears deployed but `az functionapp function list` returns empty
- Fix: Use Kudu zipdeploy with headers:
  ```
  SCM_DO_BUILD_DURING_DEPLOYMENT = true
  ENABLE_ORYX_BUILD = true
  ```

### psycopg2 Build Failure in Remote Build

- `psycopg2-binary` fails to build on the Oryx build server
- Fix: Use `psycopg2-binary` (not `psycopg2`) AND ensure `requirements.txt` pins a compatible version
- Alternative: Use `pg8000` (pure Python, no C compilation needed)

### Identity-Based Storage for Function Runtime

- Function runtime itself needs storage access (for leases, triggers)
- Must use `AzureWebJobsStorage__accountName`, `AzureWebJobsStorage__credential=managedidentity`, `AzureWebJobsStorage__clientId` instead of `AzureWebJobsStorage` connection string
- Remove the old `AzureWebJobsStorage` setting after switching

### Stuck Deployments

- Failed deployments leave a lock — subsequent deploys fail with "deployment in progress"
- Fix: `az webapp deployment cancel` + wait 30s, or use REST API to clear stuck deployment

### VNETFailure Cycling

- Function App container starts/stops every ~20 seconds showing stale `VNETFailure` error
- Root cause: container orchestration issue during transition
- Fix: Wait 5 minutes, then `az functionapp restart`

---

## 4. Networking & Security Hardening

### VNet Topology (deployed)

| Subnet | CIDR | Purpose |
|--------|------|---------|
| `snet-aks` | 10.0.0.0/22 | AKS node pool |
| `snet-app` | 10.0.4.0/24 | App Service VNet integration (API + Web) |
| `snet-func` | 10.0.5.0/24 | Function App VNet integration |
| `snet-pe` | 10.0.6.0/24 | Private endpoints (AMPLS) |

### NAT Gateway Is Required

- Without NAT gateway, VNet-integrated apps have no stable outbound IP
- Service Bus IP firewall, Redis firewall, PostgreSQL firewall all need to allowlist a known IP
- NAT Gateway IP: `172.168.157.94` — all outbound from VNet-integrated apps goes through this

### `vnetRouteAllEnabled` Must Be `true`

- Default is `false` — app traffic to Azure services goes via public internet, NOT through VNet
- Found this was `false` on API app — Redis connections failed because traffic came from shared App Service IPs instead of NAT Gateway IP
- Fix: `az webapp config set --vnet-route-all-enabled true`

### Service Bus: No Service Endpoint Support (Standard tier)

- Service Endpoints for SB require **Premium tier** ($670+/month)
- Standard tier only supports IP firewall rules
- Decision: Use IP firewall with NAT Gateway IP + `enableTrustedServiceAccess`
- Bicep explicitly excludes SB from service endpoint list in subnet config

### Service Bus Firewall for SRE Agent

- SRE Agent runs in Microsoft's tenant isolation (Container Apps) — its outbound IP is NOT the customer NAT Gateway IP
- If SB firewall is locked to NAT Gateway only, SRE Agent can't resubmit DLQ messages
- Temporary fix during demo: open SB firewall, then re-close after

### Redis Firewall

- Redis Basic/Standard uses IP firewall rules (no service endpoints, no private endpoints)
- Must allowlist NAT Gateway IP + developer IP
- Azure Managed Redis is an alternative but more expensive

### PostgreSQL Firewall

- Watch for leftover `TempAllowAll` (0.0.0.0-255.255.255.255) firewall rules from debugging
- Bicep only defines `AllowNatGateway` — clean up any ad-hoc rules

### AMPLS (Azure Monitor Private Link Scope)

- Created with **Open mode** — VNet apps get a private telemetry path, everything else still works via public
- 5 private DNS zones required: `privatelink.monitor.azure.com`, `privatelink.oms.opinsights.azure.com`, `privatelink.ods.opinsights.azure.com`, `privatelink.agentsvc.azure-automation.net`, `privatelink.blob.core.windows.net`
- Scoped resources: link App Insights + LAW to AMPLS
- AMPLS linking can take 10-30 minutes — CLI may hang/timeout, but the operation completes in the background
- Private Endpoint for AMPLS created in `snet-pe`

### AKS API Server

- Locked to specific IPs: developer IP (`99.45.2.46/32`) + NAT Gateway IP (`172.168.157.94/32`)
- SRE Agent IP varies — can't be pre-allowlisted (agent runs in Microsoft's tenant)

---

## 5. Service-Specific Auth Patterns

### Identity Auth Quick Reference

| Service | Setting Pattern | RBAC Role |
|---------|----------------|-----------|
| Service Bus (trigger) | `SB_CONNECTION_STRING__fullyQualifiedNamespace` | SB Data Receiver + Sender |
| Service Bus (code) | `DefaultAzureCredential` | SB Data Receiver + Sender |
| Storage (runtime) | `AzureWebJobsStorage__accountName` + `__credential` + `__clientId` | Blob Data Owner + Queue Contributor |
| Storage (blob code) | `DefaultAzureCredential` in code | Blob Data Owner |
| Event Hub | `DefaultAzureCredential` in code | EH Data Sender |
| Cosmos DB | `DefaultAzureCredential` in code | Cosmos DB Data Contributor (+ SQL role) |
| Key Vault | `DefaultAzureCredential` in code | Key Vault Secrets User |
| PostgreSQL | Password-based (pgAdmin) | N/A (PG admin user) |

### Service Bus Triple-Underscore Pattern

```
SB_CONNECTION_STRING__fullyQualifiedNamespace = sb-orders-{suffix}.servicebus.windows.net
SB_CONNECTION_STRING__credential = managedidentity  
SB_CONNECTION_STRING__clientId = {managed-identity-client-id}
```

In function code, reference as `connection="SB_CONNECTION_STRING"` — the runtime combines `__*` settings.

### psycopg2 JSONB Auto-Deserialization Gotcha

- PostgreSQL `JSONB` columns auto-deserialize to Python `dict`/`list`
- Calling `json.loads()` on already-deserialized data → `TypeError`
- Fix: `items = row[2] if isinstance(row[2], (list, dict)) else json.loads(row[2])`

### RBAC Propagation Delay

- After assigning roles, calls fail with `AuthorizationPermissionMismatch` for **up to 5 minutes**
- Don't panic — add retry loops with exponential backoff in automation

---

## 6. AKS Microservices

### Current State: Stubs

- 3 microservices deployed: `pricing-svc`, `inventory-svc`, `recommendation-svc`
- All are http-echo stubs (ClusterIP only) — not callable from App Service
- This is an **intentional gap** for demo: "AKS enrichment services unreachable — API gracefully degrades"

### AKS Cost

- AKS is the most expensive component — stop cluster when not in use
- Use `az aks stop` / `az aks start` to save costs
- Single-zone deployment (intentional gap for reliability assessment demo)

---

## 7. SRE Agent Integration

### Agent Setup

1. Create agent at `sre.azure.com` → name: `sre-agent-orders` (in `rg-sre-agent-orders`)
2. Add `rg-order-processing-app` as managed resource (the app RG, not the agent RG)
3. Connect Azure Monitor as incident platform
4. Add connectors: Teams Channel, MS Outlook, GitHub (via Connector tab, not team onboarding)
5. Import skill plugin from GitHub repo (if using custom skills)
6. Upload knowledge sources: `inventory.json`

### Subscription

- **Subscription**: `abmir-sub-02` (`f0d2c784-7d0e-4782-b092-cfe836ad97e5`)
- Both the SRE Agent and the application workload reside in the same subscription

### Two Resource Groups

| RG | Purpose |
|----|---------|
| `rg-sre-agent-orders` | SRE Agent instance (`sre-agent-orders`) |
| `rg-order-processing-app` | The monitored application (16 PaaS services) |

### SRE Agent MI Permissions

| Role | Scope |
|------|-------|
| Monitoring Contributor | rg-sre-agent-orders |
| Monitoring Reader | Subscription `abmir-sub-02` (`f0d2c784-7d0e-4782-b092-cfe836ad97e5`) |
| Monitoring Reader | rg-order-processing-app |
| Service Bus Data Sender | SB namespace (for DLQ resubmission) |
| Service Bus Data Receiver | SB namespace (for DLQ resubmission) |

### Agent Behavior Observations

- Agent auto-discovers resources via ARM API — doesn't need skills for PaaS
- Built-in tools (`QueryLogAnalyticsByWorkspaceId`, `GetArmResourceAsJson`, `RunAzCliReadCommands`) cover T1/T2 scenarios for PaaS services
- Agent has **two risk models**:
  - Code changes (GitHub) → edits files in repo, asks for PR approval
  - Infrastructure changes → asks for explicit approval before executing
- Agent uses UserAssigned MI (not SystemAssigned) for data plane operations — grant roles to the correct identity
- Agent sandbox does NOT have GitHub push credentials by default — needs GitHub connector with PAT that has write permissions

### SRE Agent Network Access Limitations

- SRE Agent runs in Microsoft's tenant isolation (Azure Container Apps)
- Its outbound IP is NOT the customer's NAT Gateway IP
- Resources with IP-based firewalls (SB, Redis, PG) may block agent data-plane operations
- Control-plane operations (ARM API) always work
- For demo: temporarily open firewalls during T3 self-healing scenarios

---

## 8. Skills Strategy

### For PaaS-Only Workloads: Minimize Custom Skills

- **Key insight**: PaaS services expose everything through standard Azure APIs
- SRE Agent's built-in tools + general knowledge handle most scenarios without custom skills
- Only create a skill when built-in capabilities can't solve the problem
- Contrast with SAP: 15+ custom skills needed because SAP has HANA configs in blobs, VM-level run-commands, non-standard telemetry

### Skills Decision: What Stayed vs. What Was Removed

| Skill | Disposition | Reason |
|-------|------------|--------|
| `azure-reliability-check` | Kept (borderline) | Adds 3 supplemental checks not in Advisor + structured output |
| `network-connectivity-troubleshoot` | Removed | 100% overlap with SRE Agent built-in |
| `application-gateway-troubleshoot` | Removed | 100% overlap with SRE Agent built-in |
| `load-balancer-troubleshoot` | Removed | 100% overlap with SRE Agent built-in |
| `network-topology-mapper` | Removed | 100% overlap with SRE Agent built-in |

### Skill Naming

- Started as `resiliency-assessment` → renamed to `azure-reliability-check`
- Advisor categories (Cost, Security, Performance, OpEx) are single CLI commands — agent figures them out without skills
- Don't create skills "for the sake of creating them"

---

## 9. Demo & Testing

### T1-T4 Operational Model (tested and validated)

| Tier | Scenario | Demo Prompt | What Agent Does |
|------|----------|-------------|-----------------|
| T1 | Health Check | "Run a health check on the orders app" | Checks all 8 layers: API, Cache, DB×2, Frontend, Logs, Messaging, Workers |
| T1 | Resource Utilization | "Show resource utilization for orders app" | CPU, memory, DTU, connection counts |
| T2 | Incident RCA | "Investigate the 3 dead-lettered messages" | Finds SB DLQ, identifies root cause, proposes fix |
| T2 | Networking Assessment | "Run a networking assessment — check firewall rules, NSGs, VNet config" | Audits all firewall rules, NSGs, VNet integration, PE |
| T2 | Security Assessment | "Run identity and security assessment" | RBAC audit, firewall rules, TLS, auth config |
| T3 | Self-Healing (DLQ) | "Fix the dead-lettered messages" | Resubmits DLQ messages back to main queue |
| T3 | Alert-Driven RCA | Break Redis → Alert fires → Agent auto-investigates | Traces 5xx → Redis unreachable → recommends firewall fix |

### Demo Best Practices

- **Same chat session** for related scenarios — shows agent's conversational memory and context chaining
- **Short, natural prompts** — 1-2 sentences max, not scripted paragraphs
- Use built-in skills for order processing (networking, security) — they work out of the box
- **Health check first** — always run T1 health check before any T2/T3 demo to establish baseline
- Agent: `sre-agent-orders` in `rg-sre-agent-orders`, monitoring `rg-order-processing-app`

### Induced Failure Scenario: Redis Connectivity

1. Create alert rule: HTTP 5xx > 0 on API app, 1-min evaluation, Sev0
2. Create incident response plan in SRE Agent: "API 5xx Error Investigation"
3. Break Redis: `az redis firewall-rules delete` (removes NAT Gateway IP allowlist)
4. Hit API to generate 500s
5. Alert fires → Agent auto-triggers RCA → finds Redis unreachable → recommends fix
6. Fix Redis → agent confirms resolution

### 10 Intentional WAF Gaps (for demo discovery)

1. Redis Basic C0 (no HA, no SLA)
2. Storage LRS (no geo-redundancy)
3. No PostgreSQL HA replica
4. AKS single availability zone
5. No APIM integration (API exposed directly)
6. Service Bus Standard (no VNet service endpoints)
7. AKS microservices as stubs (ClusterIP only)
8. Event Hub → Fabric pipeline not implemented
9. No PostgreSQL backup verification
10. Function App single-region

### End-to-End Testing via Web Browser

- Web UI: `https://app-orders-web-{suffix}.azurewebsites.net`
- Product catalog with "Order" buttons + Recent Orders panel
- Orders transition: `created` → `pending` → `completed` (Function App processes via SB)
- API seed endpoint: `POST /api/seed` — populates sporting goods catalog in PG + Cosmos

---

## 10. Cost Management

### Cost-Saving Decisions Made

| Decision | Rationale |
|----------|-----------|
| SB Standard (not Premium) | Premium ($670+/month) only needed for VNet service endpoints |
| Redis Basic C0 | Demo-grade — no HA, but $13/month vs $200+ for Standard |
| AKS — stop when not in use | AKS is the single largest cost item |
| Security exception tag vs Premium upgrades | 14-day exception is free; Premium SB/EH upgrades are not |
| AMPLS Open mode | No need for Closed mode — saves complexity |

### Running Cost Estimate

- **With AKS running**: ~$XX/day (AKS dominates)
- **With AKS stopped**: much lower — PaaS services on low tiers
- Always `az aks stop` after demos

---

## 11. Git & Branching Strategy

### Repo

- GitHub: `abmir_microsoft/order-processing-app` (not under `mcaps-microsoft`)
- Plugin.json points to `skills/` directory — auto-discovers new skill folders

### Branching

- `main` — current production/demo state (Function App architecture)
- `dev` — development branch for changes
- Changes flow: `dev` → PR → `main`
- No `main-backup` branch — use `git revert` or `git reset` for rollbacks
- Container Apps migration was planned for `dev` branch

### Key Files Changed Across Sessions

| File | What Changed |
|------|-------------|
| `config/inventory.json` | Updated all resource names with suffix, added subnet CIDRs, NAT Gateway IP |
| `onboarding/team-onboarding.md` | Plugin repo, data flow description, GitHub connector instructions |
| `app/infra/main.bicep` | Added AMPLS, AKS API restrictions, VNet hardening, private DNS zones |
| `app/infra/deploy.ps1` | Rewritten for reliable end-to-end deployment |
| `sre-agent-team-onboarding.md` | 11-section grounding doc with full architecture, VNet topology, RBAC, gaps |
| `skills/azure-reliability-check/SKILL.md` | Rewritten from custom checks to Advisor API + 3 supplemental ARG queries |

---

## 12. Deployment Script Design

### Original Pain: "Tried 50 Times, Something Breaks Every Time"

Root causes of repeated failures:
1. VNet integration blocks `func publish` → deploy order matters
2. MCAP policies reject key-based auth mid-deploy
3. RBAC propagation delays cause transient `AuthorizationPermissionMismatch`
4. Stuck deployments block subsequent attempts
5. Storage key access silently disabled by policy

### Correct Deploy Order

1. Create RG + deploy Bicep (all infra, NO VNet integration on compute yet)
2. Deploy app code (API via `az webapp up`, Web via `az webapp up`, Function via Kudu zipdeploy)
3. Wait for RBAC propagation (~3 minutes)
4. Enable VNet integration on all compute
5. Set `vnetRouteAllEnabled = true` on all App Services
6. Seed databases
7. Verify all services

### Key Principle: Deploy Code BEFORE VNet Integration

- VNet integration blocks SCM access = can't publish code
- Always: infra → code → VNet → verify

---

## 13. Operational Scripts

### Health Check Script

Check all services before demo:
- PostgreSQL state, AKS state, API/Web/Function app state
- Redis provisioning state + firewall rules
- Service Bus queue status (active + DLQ message counts)
- Event Hub status
- Cosmos DB status
- Storage account status

### Service Start Script

Bring up stopped services:
- `az aks start` (takes 3-5 minutes)
- `az webapp start` for API, Web
- `az functionapp start`
- Verify all healthy after start

### Key Operational Notes

- AKS cluster must be started manually — it's stopped by default to save cost
- After starting AKS, wait 3-5 min for nodes to be Ready
- Redis Basic C0 can't be stopped — always running
- Function App may show `VNETFailure` after restart — wait 5 minutes

---

## Summary: Top 10 Things To Remember

1. **MCAP policies block all key-based auth** — always use Managed Identity + RBAC
2. **App Service VNet integration is unreliable for Python apps** — moved API to AKS in v2.0
3. **AKS must be in your VNet** — `--vnet-subnet-id` required; without it, internal LBs are unreachable
4. **AKS serviceCidr must NOT overlap with VNet** — use `10.1.0.0/16` when VNet is `10.0.0.0/16`
5. **NAT Gateway on ALL subnets** — snet-app, snet-func, AND snet-aks need it for SB IP firewall
6. **Cosmos DB PE needs regional DNS record** — `cosmos-name-centralus.privatelink.documents.azure.com`
7. **SFI #12 sets publicNetworkAccess=Disabled** — need PE for Cosmos/KV/Storage (VNet SE alone won't work)
8. **SB Standard supports IP firewall but NOT PE** — only Premium has PE; IP firewall with NAT GW is sufficient
9. **Redis Basic can't comply with SFI #16** — must remove; no Entra auth support at Basic/Standard tier
10. **CostControl=Ignore tag on PG, AKS, VM** — prevents MCAP midnight deallocation
11. **`az webapp up` silently downgrades plan to B1** — always verify plan SKU after deployment
12. **Workload Identity needs pod label `azure.workload.identity/use: "true"`** — without it, token injection fails

---

## 14. v2.0 Redesign Lessons

### Why We Moved API from App Service to AKS
- App Service VNet integration repeatedly failed to route traffic to VNet resources (PG PE, Cosmos PE, AKS internal LB)
- `az webapp up` silently changed plan from S1 to B1 (Basic doesn't support VNet integration)
- `az webapp deploy --type static` for single file corrupted the Oryx deployment
- Container startup took 156+ seconds with frequent VNETFailure cycling
- Same class of issues that forced SAP SRE proxy migration from Function App to Container App
- **Lesson**: For Python apps that need VNet connectivity, use AKS or Container Apps — not App Service

### Why We Removed Redis
- Redis Basic/Standard has NO VNet SE, NO PE support — only IP firewall
- MCAP SFI #16 requires disabling local auth (Entra-only) — Basic tier can't do this
- 12-product catalog doesn't benefit from distributed cache — Cosmos is fast enough
- **Lesson**: Don't add infrastructure that can't meet security requirements

### Why We Kept Service Bus Standard (Not Premium)
- MCAP SFI #14 only requires `disableLocalAuth: true` — no network access requirement
- SFI #12 "Secure PaaS Resources" does NOT list Service Bus
- IP firewall with NAT Gateway IP + `defaultAction: Deny` is sufficient
- Premium ($670/mo) saved — Standard with IP rules works fine

### AKS Network Configuration
- **Must specify `--vnet-subnet-id`** when creating AKS — without it, AKS creates its own managed VNet
- **serviceCidr must NOT overlap** with VNet address space (use `10.1.0.0/16` for services when VNet is `10.0.0.0/16`)
- **snet-aks needs /22 minimum** for Azure CNI (256 IPs per /24 is too tight with 2 nodes)
- **NAT Gateway on snet-aks** — required for SB IP firewall (AKS pods egress through NAT GW)
- **Service endpoints on snet-aks** — add Microsoft.Storage, Microsoft.KeyVault, Microsoft.EventHub, Microsoft.AzureCosmosDB

### Workload Identity Setup
1. Enable OIDC issuer + workload identity on AKS: `az aks create --enable-oidc-issuer --enable-workload-identity`
2. Create federated credential: `az identity federated-credential create --issuer <oidc-url> --subject system:serviceaccount:default:<sa-name>`
3. Create K8s ServiceAccount with annotation `azure.workload.identity/client-id` and label `azure.workload.identity/use: "true"`
4. Pod template MUST have label `azure.workload.identity/use: "true"` — not just the ServiceAccount
5. Pod MUST reference `serviceAccountName` in spec

### Web App Proxy Pattern (HTTPS)
- Browser on HTTPS can't call API on HTTP (mixed content blocked)
- Solution: Flask web app proxies `/proxy/*` requests to AKS API server-side
- No CORS issues, no mixed content, single HTTPS origin
- Web App doesn't need VNet integration — it calls API over HTTP internally

### MCAP Cost Control Gotchas
- MCAP automation stops PG, AKS, VMs at midnight — use `CostControl=Ignore` tag
- MCAP resizes App Service plans to lowest SKU — `az webapp up` defaults to B1
- MCAP deallocates idle VMs — tag with `CostControl=Ignore`

### Break/Fix Demo Scenarios (v2.0)
| Break | Command | Effect | SRE Agent Diagnosis |
|-------|---------|--------|---------------------|
| AKS pricing down | `kubectl scale deploy pricing-svc --replicas=0` | Orders fail (503) | API dependency failure → pod 0/1 |
| VM fulfillment down | `az vm run-command invoke --scripts "sudo systemctl stop order-fulfill"` | Orders stuck at "accepted" | SB queue growing, worker exceptions |
| Worker stopped | `kubectl scale deploy order-worker --replicas=0` | Orders stuck at "submitted" | SB active count rising |
| PG stopped | `az postgres flexible-server stop` | Everything fails (503) | Cascading DB failure |
| AKS inventory down | `kubectl scale deploy inventory-svc --replicas=0` | All orders "out of stock" | Inventory service unreachable |
