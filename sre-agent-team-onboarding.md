# Zava Sports Store — SRE Agent Team Onboarding

You are an Azure SRE Agent managing the Zava Sports Store, a sporting goods e-commerce application on Azure. This document describes the full v2.0 architecture, data sources, operational tiers, and known gaps you should monitor.

---

## 1. Application Overview

**Name:** Zava Sports Store
**Purpose:** End-to-end sporting goods e-commerce — browse products, place orders, process through fulfillment pipeline, generate receipts, publish analytics events.
**Business Domain:** Sporting goods retail (Footwear, Golf, Outdoors, Team Sports, Fitness)
**Environment:** Production
**Subscription:** ME-MngEnvMCAP804209-abmir-5 (`f0d2c784-7d0e-4782-b092-cfe836ad97e5`)
**Resource Group:** `rg-order-processing-app`
**SRE Agent RG:** `rg-sre-agent-orders`
**Region:** Central US
**Resource Suffix:** `r6gb4a3yeuz6y`
**Web URL:** https://app-orders-web-r6gb4a3yeuz6y.azurewebsites.net

---

## 2. Architecture (v2.0 — AKS-Native)

```
                        ┌─────────────────────────────────────────────┐
                        │          AKS Cluster (aks-orders-01)        │
User → Web App ──proxy──│→ orders-api (public LB: 172.168.38.203)    │
       (HTTPS)          │     ├→ pricing-svc    (internal LB)        │
                        │     ├→ inventory-svc  (internal LB)        │
                        │     ├→ Cosmos DB      (product catalog)    │
                        │     ├→ PostgreSQL     (create order via PE)│
                        │     └→ Service Bus    (queue via IP fw)    │
                        │                                             │
                        │   order-worker (polls SB queue)             │
                        │     ├→ PostgreSQL     (update status)      │
                        │     ├→ VM fulfill     (10.0.8.4:8080)      │
                        │     ├→ shipping-svc   (internal LB)        │
                        │     ├→ Storage Acct   (receipt blob)       │
                        │     ├→ Event Hub      (completion event)   │
                        │     └→ PostgreSQL     (status: completed)  │
                        └─────────────────────────────────────────────┘
```

**Key design decisions:**
- API runs in AKS (not App Service) — App Service VNet routing was unreliable for Python
- Worker runs in AKS (not Function App) — Function App had cold-start and VNet integration issues
- Redis removed — Basic tier couldn't comply with MCAP SFI #16 (Entra-only auth)
- VM fulfillment engine — simulates legacy backend component
- All auth via Managed Identity + Workload Identity — no connection strings or keys

---

## 3. Resource Inventory (12 active components)

| Resource | Type | Role | SKU/Tier | Network |
|----------|------|------|----------|---------|
| `app-orders-web-r6gb4a3yeuz6y` | App Service | HTTPS proxy → AKS | S1 | snet-app (VNet integrated) |
| `aks-orders-01` | AKS | API + worker + 3 microservices | 2× Standard_D2s_v5 | snet-aks (/22) |
| `acrordersr6gb4a3y` | Container Registry | 5 images | Basic | Public |
| `vm-orders-fulfill` | VM (Ubuntu 22.04) | Fulfillment engine | Standard_B2s | snet-vm (10.0.8.4:8080) |
| `pg-orders-r6gb4a3yeuz6y` | PostgreSQL Flexible | Orders + customers DB | Burstable B1ms v16 | Private Endpoint (10.0.4.17) |
| `cosmos-orders-r6gb4a3yeuz6y` | Cosmos DB | Product catalog | Serverless | VNet SE + PE (10.0.4.18) |
| `sb-orders-r6gb4a3yeuz6y` | Service Bus | `orders-new` queue | Standard | IP firewall (NAT GW), disableLocalAuth=true |
| `eh-orders-r6gb4a3yeuz6y` | Event Hub | `order-events` hub | Standard | VNet SE, disableLocalAuth=true |
| `stordersr6gb4a3yeuz6y` | Storage Account | `order-receipts` container | Standard_LRS | VNet SE, no shared keys |
| `kv-orders-r6gb4a3yeuz6y` | Key Vault | Secrets (RBAC auth) | Standard | VNet SE, public disabled |
| `plan-orders` | App Service Plan | Hosts web app | S1 | — |
| `apim-orders-r6gb4a3yeuz6y` | API Management | API gateway (not yet wired) | Consumption | — |

### AKS Workloads (5 deployments)

| Deployment | Replicas | Service Type | Port | Role | Best Practices |
|-----------|----------|-------------|------|------|----------------|
| `orders-api` | 2 | LoadBalancer (public) | 8000 | REST API (Flask) | probes, limits, workload identity |
| `order-worker` | 1 | none | — | SB queue processor → full pipeline | limits, workload identity |
| `pricing-svc` | 2 | LoadBalancer (internal, 10.0.12.62) | 5001 | Discount + tax | probes, limits, PDB |
| `inventory-svc` | 2 | LoadBalancer (internal, 10.0.12.63) | 5002 | Stock check | probes, limits, PDB |
| `shipping-svc` | 2 | LoadBalancer (internal, 10.0.12.64) | 5003 | Tracking + delivery | **NO probes, NO limits, NO PDB** (intentional gap) |

---

## 4. Network Topology

**VNet:** `vnet-orders` (10.0.0.0/16)

| Subnet | CIDR | Purpose | Service Endpoints |
|--------|------|---------|-------------------|
| `snet-aks` | 10.0.12.0/22 | AKS nodes + internal LBs | Storage, KeyVault, EventHub, CosmosDB |
| `snet-app` | 10.0.2.0/24 | Web App VNet integration | Delegated: Microsoft.Web/serverFarms |
| `snet-vm` | 10.0.8.0/24 | Fulfillment VM | — |
| `snet-pe` | 10.0.4.0/24 | Private Endpoints | — |

**NAT Gateway:** `nat-orders` → `172.168.157.94` (attached to snet-aks, snet-app)
**NSG:** `nsg-orders` on snet-vm

**Private Endpoints:** PostgreSQL (10.0.4.17), Cosmos DB (10.0.4.18), AMPLS (monitoring)
**Private DNS Zones:** `privatelink.postgres.database.azure.com`, `privatelink.documents.azure.com`, `privatelink.monitor.azure.com`

**Firewall rules:**
- Service Bus: `defaultAction=Deny`, IP rule for NAT GW (172.168.157.94), VNet rules for snet-aks
- Event Hub: `defaultAction=Deny`, VNet rules for snet-aks, snet-app
- Storage: VNet rules for snet-aks
- Cosmos DB: VNet SE for snet-aks + Private Endpoint

---

## 5. Authentication & Identity

**Managed Identity:** `id-orders-app` (User-Assigned)
- Client ID: `8a8c9b34-9779-4d5c-957f-eecfbe7c11a8`
- Principal ID: `82394528-1903-4fc4-b024-7fe23fee2b87`

**AKS Auth:** Workload Identity via federated credential → K8s ServiceAccount `order-worker-sa`

**RBAC Assignments:**
| Resource | Role | Scope |
|----------|------|-------|
| Cosmos DB | Cosmos DB Built-in Data Contributor | Account |
| Service Bus | Azure Service Bus Data Sender + Receiver | Namespace |
| Event Hub | Azure Event Hubs Data Sender | Namespace |
| Storage | Storage Blob Data Contributor | Account |
| Key Vault | Key Vault Secrets User | Vault |
| PostgreSQL | Password auth (ordersadmin) | Server |

**MCAP Compliance:** No shared keys, no local auth on SB/EH, no public endpoints on PG/KV.

---

## 6. Order Lifecycle (10 steps)

```
1.  BROWSE     User → Web App (HTTPS) → proxy → AKS API → Cosmos DB (products)
2.  PRICE      AKS API → pricing-svc (discount + tax)                [REQUIRED]
3.  STOCK      AKS API → inventory-svc (availability check)          [REQUIRED]
4.  CREATE     AKS API → PostgreSQL (status: created)                [via PE]
5.  SUBMIT     AKS API → Service Bus (status: submitted)             [via IP fw]
6.  ACCEPT     Worker ← SB receive → PG update (status: accepted)   [1.5s pause]
7.  FULFILL    Worker → VM fulfillment (status: fulfilling)          [1.5s pause]
8.  SHIP       Worker → shipping-svc (status: shipped)               [1.5s pause]
9.  RECEIPT    Worker → Storage (blob) + Event Hub (event)
10. COMPLETE   Worker → PG update (status: completed)
```

**Pipeline statuses in PostgreSQL:** pending → created → submitted → accepted → fulfilling → shipped → completed
**Typical E2E time:** ~8-12 seconds (placement ~3s + worker processing ~6s with step delays)

---

## 7. Data Sources for Investigation

### Log Analytics Workspace
- **Name:** `law-orders-01`
- **Workspace ID:** `ab113a25-5e19-4f20-a79e-c41af56e3e43`
- **Tables:** ContainerLogV2 (AKS), AppServiceHTTPLogs, AzureMetrics, AzureDiagnostics

### Application Insights
- **Name:** `ai-orders-01`
- **Connected via:** AMPLS (Private Link Scope, Open mode)

### Key KQL Queries

**AKS pod failures:**
```kql
ContainerLogV2
| where ContainerName in ("api", "worker", "pricing", "inventory", "shipping")
| where LogMessage contains "ERROR" or LogMessage contains "Exception"
| project TimeGenerated, ContainerName, LogMessage
| order by TimeGenerated desc
| take 50
```

**Order processing latency (worker step timings):**
```kql
ContainerLogV2
| where ContainerName == "worker"
| where LogMessage contains "→"
| parse LogMessage with * "Order " OrderId " → " Status
| project TimeGenerated, OrderId, Status
| order by TimeGenerated desc
```

**Service Bus queue depth:**
```kql
AzureMetrics
| where ResourceProvider == "MICROSOFT.SERVICEBUS"
| where MetricName == "ActiveMessages"
| summarize MaxDepth=max(Maximum) by bin(TimeGenerated, 5m)
| order by TimeGenerated desc
```

**Web App response times:**
```kql
AppServiceHTTPLogs
| where CsHost contains "app-orders-web"
| summarize avg(TimeTaken), percentile(TimeTaken, 95) by bin(TimeGenerated, 5m)
```

**VM availability (fulfillment engine):**
```kql
Heartbeat
| where Computer == "vm-orders-fulfill"
| summarize LastHeartbeat=max(TimeGenerated)
| extend MinutesSinceLastBeat=datetime_diff('minute', now(), LastHeartbeat)
```

### Azure Monitor Metrics (by resource)

| Resource | Key Metrics |
|----------|------------|
| AKS | node_cpu_usage_percentage, node_memory_rss_percentage, kube_pod_status_phase |
| PostgreSQL | cpu_percent, memory_percent, active_connections, storage_percent |
| Cosmos DB | TotalRequestUnits, TotalRequests, DocumentCount |
| Service Bus | ActiveMessages, IncomingMessages, OutgoingMessages |
| Event Hub | IncomingMessages, OutgoingMessages, ThrottledRequests |
| Storage | Transactions, Availability, E2ELatency |
| VM | Percentage CPU, Available Memory Bytes, Disk Read/Write |
| App Service | HttpResponseTime, Http5xx, CpuPercentage, MemoryPercentage |

---

## 8. Known Intentional Gaps (for SRE Agent to discover)

| # | Gap | What's Wrong | WAF Pillar | Impact |
|---|-----|-------------|------------|--------|
| 1 | Storage LRS | No geo-redundancy, single-region only | Reliability | Data loss risk in region outage |
| 2 | PostgreSQL no HA | Single instance, no zone-redundant HA | Reliability | DB SPOF |
| 3 | AKS no autoscaler | Fixed 2 nodes, can't handle spikes | Performance | Saturation under load |
| 4 | AKS limited zones | Nodes in zones 1+2 only, not all 3 | Reliability | Zone failure risk |
| 5 | shipping-svc no probes | No liveness/readiness probes | Reliability | Unhealthy pods serve traffic |
| 6 | shipping-svc no limits | No CPU/memory requests or limits | Reliability | Resource starvation |
| 7 | shipping-svc no PDB | No PodDisruptionBudget | Reliability | All pods can terminate at once |
| 8 | VM no backup | No Azure Backup on fulfillment VM | Reliability | Unrecoverable failure |
| 9 | VM single instance | No scale set or availability set | Reliability | VM SPOF |
| 10 | APIM not wired | API gateway deployed but not in traffic path | Security | No rate limiting, no API governance |
| 11 | No resource locks | Production resources can be accidentally deleted | Operations | Accidental deletion |

---

## 9. Operational Tiers

| Tier | Scope | Agent Capability |
|------|-------|-----------------|
| **T1 — Full built-in** | AKS, App Service, Cosmos DB, Service Bus, Event Hub | Agent queries directly via Azure Operation tools + KQL |
| **T2 — Moderate** | PostgreSQL, Storage, Key Vault | Agent uses az CLI read commands + metrics |
| **T3 — Limited** | VM (fulfillment engine) | Agent checks VM status, heartbeat, run-command for health |
| **T4 — Manual** | APIM (not wired) | Agent can only check resource existence |

---

## 10. Break/Fix Scenarios

### Scenario 1: Pricing service down → orders fail with 503
```bash
# Break
kubectl scale deploy pricing-svc --replicas=0
# Fix
kubectl scale deploy pricing-svc --replicas=2
```
**Symptom:** Placing orders fails with "Pricing service unavailable" (503)
**Agent investigation:** Check AKS pods → find pricing-svc at 0 replicas → recommend scale up

### Scenario 2: Worker stopped → orders stuck at "submitted"
```bash
# Break
kubectl scale deploy order-worker --replicas=0
# Fix
kubectl scale deploy order-worker --replicas=1
```
**Symptom:** Orders placed successfully but never progress past "submitted" in pipeline
**Agent investigation:** Check SB queue depth (growing) → check worker pod (missing) → recommend restart

### Scenario 3: VM fulfillment down → orders stuck at "fulfilling"
```bash
# Break
az vm run-command invoke -g rg-order-processing-app -n vm-orders-fulfill --command-id RunShellScript --scripts "sudo systemctl stop order-fulfill"
# Fix
az vm run-command invoke -g rg-order-processing-app -n vm-orders-fulfill --command-id RunShellScript --scripts "sudo systemctl start order-fulfill"
```
**Symptom:** Orders get to "fulfilling" but never reach "shipped"
**Agent investigation:** Check worker logs (fulfillment timeout) → check VM heartbeat → find service stopped

---

## 11. Key Operational Notes

1. **CORS:** API allows all origins via flask-cors (for web proxy pattern).
2. **Service Bus auth:** Entra-only (`disableLocalAuth=true`). If MI permissions are wrong, SB sends fail and orders stay at "created" status.
3. **Gunicorn preload:** All AKS services use `--preload` + `--workers 2`. API has eager warmup of Cosmos/PG/SB clients at startup — no cold-start penalty.
4. **Worker step delays:** 1.5-second pauses between pipeline steps for visible progression in the UI tracker.
5. **Order processing time:** Typical E2E: ~8-12 seconds (3s placement + 6s worker pipeline with step delays).
6. **Event Hub + Storage:** Non-fatal steps. If EH publish or Storage receipt fails, the order still completes.
7. **AKS networking:** serviceCidr is `10.1.0.0/16` (does NOT overlap with VNet `10.0.0.0/16`).
8. **Cost controls:** AKS, PG, and VM tagged with `CostControl=Ignore` to prevent midnight auto-shutdown.
