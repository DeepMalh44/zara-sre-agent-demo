---
name: resiliency-assessment
description: "Structured best-practice resiliency checklist for any Azure workload. Evaluates availability zone coverage, backup status, resource locks, HA architecture, load balancer redundancy, DR readiness, and single points of failure. Scored pass/fail per check with remediation guidance."
tools:
    - ExecutePythonCode
    - GetCurrentUtcTime
    - SearchMemory
    - SearchIncidentKnowledge
    - MCP-MSLearnDocs_microsoft_docs_search
    - MCP-MSLearnDocs_microsoft_docs_fetch
    - GetArmResourceAsJson
    - RunAzCliReadCommands
    - CheckIfResourceExists
    - PlotBarChart
---

## Environment Configuration

All environment-specific values (subscription ID, resource groups) are provided via the Team Onboarding instructions and Knowledge Sources. The agent reads these from the onboarding context at runtime. Do not hardcode environment values in this skill.

**Authentication**: Use the agent's built-in tools (RunAzCliReadCommands, GetArmResourceAsJson) for Azure API calls. These authenticate automatically via the agent's Managed Identity.

**Data Reuse**: Before calling any API, check if the data was already retrieved earlier in this conversation. Reuse resource lists, VM properties, and backup status from context.

## When to Use

- "Run resiliency assessment" / "Resiliency check"
- "Can we survive a zone failure?"
- "Are backups enabled on all resources?"
- "Any single points of failure?"
- "Are resource locks in place?"
- "DR readiness check"

## Scope

Works for **any Azure workload** — VMs, AKS clusters, SQL databases, App Services, PaaS services. The agent reads the inventory from Knowledge Sources to determine which resources to assess, or discovers resources from managed resource groups using ARG.

## Authentication

```python
import requests, json

# SUB_ID: Use subscription_id from Team Onboarding

def get_mi_token(resource):
    resp = requests.get("http://169.254.169.254/metadata/identity/oauth2/token",
        params={"api-version": "2019-08-01", "resource": resource},
        headers={"Metadata": "true"}, timeout=10)
    resp.raise_for_status()
    return resp.json()["access_token"]

def arm_get(path, api_version="2023-09-01"):
    token = get_mi_token("https://management.azure.com/")
    url = f"https://management.azure.com{path}?api-version={api_version}"
    resp = requests.get(url, headers={"Authorization": f"Bearer {token}"}, timeout=60)
    resp.raise_for_status()
    return resp.json()
```

## Resiliency Checks (12 total)

Run all checks for each system/resource group. Report per-system with pass/fail scoring.

| ID | Check | Source | PASS | FAIL | Applies To |
|----|-------|--------|------|------|-----------|
| RES-01 | Resources deployed in availability zones | ARM `zones` property | All zonal resources have zones set | Any resource missing zone | VMs, AKS node pools, LBs |
| RES-02 | Zone distribution across >=2 zones | ARM `zones` property | Resources spread across 2+ zones | All in single zone | VMs, AKS node pools |
| RES-03 | HA pairs in different zones | ARM + inventory roles | Primary/secondary in different zones | Same zone for HA pair | VMs (DB HA), AKS multi-zone |
| RES-04 | Load balancer zone redundancy | ARM LB `sku.name` + `zones` | Standard LB, zone-redundant | Basic LB or single-zone | Resources with LB |
| RES-05 | Backup enabled on all data resources | ARG query for backup items | All DBs/VMs protected, last backup <24h | Unprotected resources or stale backup | PostgreSQL, SQL, VMs, Cosmos (PITR) |
| RES-06 | Resource locks on production resources | ARM `locks` API | CanNotDelete lock on critical resources | Missing lock on production resource | All resource types |
| RES-07 | Managed disks in same zone as VM | ARM Disk `zones` vs VM `zones` | Zone alignment | Mismatch | VMs with managed disks |
| RES-08 | No single point of failure | Resource count analysis | Critical roles have >=2 instances | Single instance for critical service | App Service (instance count), AKS (node count), Redis (replicas) |
| RES-09 | DR strategy configured | ARM replication/ASR properties | Cross-region replication or geo-backup | No DR mechanism | PostgreSQL (replica), Cosmos (multi-region), Storage (GRS) |
| RES-10 | Azure Monitor alerts configured | ARM alert rules | At least 1 alert rule per critical resource | No alerting configured | All resource types |
| RES-11 | Accelerated networking enabled | ARM NIC `enableAcceleratedNetworking` | Enabled on all applicable NICs | Disabled on supported SKUs | VMs, AKS nodes |
| RES-12 | Diagnostic settings configured | ARM diagnostic settings | Logs flowing to Log Analytics | No diagnostic settings | All PaaS resources |

## Execution Steps

### Step 1: Discover Resources
Use ARG to find all resources in the target resource group(s). If inventory exists in Knowledge Sources, cross-reference for criticality tiers.

```
RunAzCliReadCommands: az graph query -q "Resources | where resourceGroup =~ 'rg-order-processing-app' | project name, type, location, zones, sku"
```

### Step 2: Run Checks Per Resource
For each resource:
1. Query ARM API for properties (zones, SKU, locks, backup items, diagnostic settings)
2. Evaluate each check against criteria above
3. Score: PASS / FAIL / N/A (if check doesn't apply to this resource type)

### Step 3: Output
```
rg-order-processing-app — Resiliency Score: 7/12 (58%)

  ✅ RES-01: AKS system pool in zones [1,2] — zonal deployment
  ❌ RES-02: AKS user pool in zone [1] only — no zone redundancy
  ⚪ RES-03: N/A — no HA VM pairs
  ⚪ RES-04: N/A — no load balancers
  ✅ RES-05: PostgreSQL PITR enabled (7-day retention), Cosmos continuous backup
  ❌ RES-06: No CanNotDelete locks on any resources
  ⚪ RES-07: N/A — no VM managed disks
  ❌ RES-08: Redis Basic C0 — single instance, no SLA
  ❌ RES-09: Storage LRS — no geo-redundancy. PostgreSQL no read replica.
  ❌ RES-10: No alert rules configured on any resources
  ✅ RES-11: AKS nodes have accelerated networking
  ✅ RES-12: App Insights + Log Analytics connected for App Service + AKS

  TOP GAPS:
  1. No resource locks — accidental deletion risk
  2. Redis Basic — no SLA, no replication
  3. Storage LRS — region failure = data loss
  4. No alert rules — issues go undetected

  REMEDIATION:
  1. az lock create --name protect-orders --resource-group rg-order-processing-app --lock-type CanNotDelete
  2. az redis update -n redis-orders-01 -g rg-order-processing-app --sku Standard
  3. az storage account update -n storders01 -g rg-order-processing-app --sku Standard_GRS
  4. Create alert rules: az monitor metrics alert create ...
```

### Step 4: Summary Bar Chart
Generate a bar chart showing PASS/FAIL/N-A distribution across all 12 checks.

## References
- [Azure Well-Architected Framework — Reliability](https://learn.microsoft.com/en-us/azure/well-architected/reliability/)
- [Availability zone support](https://learn.microsoft.com/en-us/azure/reliability/availability-zones-overview)
