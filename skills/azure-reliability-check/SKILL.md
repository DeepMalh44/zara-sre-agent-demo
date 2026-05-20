---
name: azure-reliability-check
description: "Reliability check for any Azure workload. Uses Azure Advisor HighAvailability recommendations as primary data source, supplemented by ARG queries for resource locks, accelerated networking, and diagnostic settings. Resource-type-agnostic — Advisor automatically applies the right checks per resource type."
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

**Data Reuse**: Before calling any API, check if the data was already retrieved earlier in this conversation. Reuse resource lists, Advisor recommendations, and ARG results from context.

## When to Use

- "Run resiliency assessment" / "Resiliency check"
- "Can we survive a zone failure?"
- "Are backups enabled on all resources?"
- "Any single points of failure?"
- "Are resource locks in place?"
- "DR readiness check"

## Scope

Works for **any Azure workload** — VMs, AKS clusters, SQL databases, App Services, PaaS services, SAP VIS instances. The skill is resource-type-agnostic: Azure Advisor knows which reliability checks apply to each resource type and only returns relevant recommendations.

## How It Works

The skill combines three data sources:

1. **Azure Advisor HighAvailability recommendations** (primary) — Covers zone redundancy, backup, HA configuration, DR, single points of failure, autoscaling, health probes, soft delete, TLS, SDK currency, and resource-type-specific best practices. Advisor automatically applies the right checks per resource type (e.g., Redis gets zone-redundancy + geo-replication checks, AKS gets system pool sizing + AZ deployment, PostgreSQL gets HA + geo-backup, SAP VIS gets Pacemaker/STONITH/corosync checks via ACSS).

2. **ARG gap-fill queries** (3 supplemental checks) — Resource locks, accelerated networking, and diagnostic settings are not covered by Advisor.

3. **Resource inventory** (context) — ARG query to list all resources in scope, used to calculate coverage and identify resources with zero Advisor recommendations (compliant).

## Execution Steps

### Step 1: Get Advisor Reliability Recommendations

```
RunAzCliReadCommands: az advisor recommendation list --category HighAvailability --query "[?resourceGroup=='<RG_NAME>'].{resource:impactedValue, impact:impact, problem:shortDescription.problem, solution:shortDescription.solution, category:category}" -o json
```

If the resource group filter returns nothing, try subscription-wide and filter:
```
RunAzCliReadCommands: az advisor recommendation list --category HighAvailability --query "[].{resource:impactedValue, resourceGroup:resourceGroup, impact:impact, problem:shortDescription.problem, solution:shortDescription.solution}" -o json
```

### Step 2: Get Resource Inventory

```
RunAzCliReadCommands: az graph query -q "Resources | where resourceGroup =~ '<RG_NAME>' | project name, type, location, zones, sku" --query "data" -o json
```

### Step 3: Run Supplemental ARG Checks

These three checks are NOT covered by Advisor and must be queried separately.

**SUP-01: Resource Locks**
```
RunAzCliReadCommands: az lock list --resource-group <RG_NAME> --query "[].{name:name, level:level, resource:resourceId}" -o json
```
- PASS: CanNotDelete lock exists on the resource group or on critical resources
- FAIL: No locks found

**SUP-02: Accelerated Networking**
```
RunAzCliReadCommands: az graph query -q "Resources | where resourceGroup =~ '<RG_NAME>' and type == 'microsoft.network/networkinterfaces' | extend accelNet = properties.enableAcceleratedNetworking | project name, accelNet" --query "data" -o json
```
- PASS: All NICs have acceleratedNetworking enabled
- FAIL: Any NIC with acceleratedNetworking = false on a supported VM SKU
- N/A: No NICs in resource group (PaaS-only workload)

**SUP-03: Diagnostic Settings**
```
RunAzCliReadCommands: az graph query -q "Resources | where resourceGroup =~ '<RG_NAME>' and type !in ('microsoft.network/networkinterfaces','microsoft.compute/disks','microsoft.network/networkSecurityGroups/securityRules') | project name, type, id" --query "data" -o json
```
Then for each critical resource, check:
```
RunAzCliReadCommands: az monitor diagnostic-settings list --resource <RESOURCE_ID> --query "[].{name:name, workspace:workspaceId}" -o json
```
- PASS: Diagnostic settings exist with a Log Analytics workspace target
- FAIL: No diagnostic settings on PaaS resources

### Step 4: Output

Group findings by **impact level** (High → Medium → Low), then by resource.

```
<RG_NAME> — Resiliency Assessment

══════════════════════════════════════════
ADVISOR FINDINGS: <N> recommendations
══════════════════════════════════════════

🔴 HIGH IMPACT (<count>)
  • <resource> — <problem>
    Fix: <solution>
  • <resource> — <problem>
    Fix: <solution>

🟡 MEDIUM IMPACT (<count>)
  • <resource> — <problem>
    Fix: <solution>

══════════════════════════════════════════
SUPPLEMENTAL CHECKS
══════════════════════════════════════════

  ❌ SUP-01: No CanNotDelete locks on resource group
  ✅ SUP-02: All NICs have accelerated networking enabled
  ❌ SUP-03: 3 of 5 PaaS resources missing diagnostic settings

══════════════════════════════════════════
COMPLIANT RESOURCES (no Advisor findings)
══════════════════════════════════════════

  ✅ <resource1> (<type>) — no reliability recommendations
  ✅ <resource2> (<type>) — no reliability recommendations

══════════════════════════════════════════
SUMMARY
══════════════════════════════════════════

  Advisor findings:  <N> total (<H> high, <M> medium, <L> low)
  Supplemental:      <P>/3 pass
  Resources in scope: <total>
  Compliant:          <compliant> (<pct>%)
```

### Step 5: Summary Bar Chart
Generate a bar chart with two series:
- Advisor findings by impact level (High / Medium / Low)
- Supplemental checks (Pass / Fail)

## What Advisor Covers (no custom logic needed)

Advisor automatically evaluates these per resource type — do NOT reimplement:

| Resource Type | Example Checks |
|---|---|
| VMs | AZ deployment, disk-zone alignment, managed disks, ASR replication, backup, deprecated images |
| AKS | AZ deployment, system pool sizing (2+ nodes), autoscaling, dedicated system pool, B-series warning |
| App Service | Zone-redundant plan, 2+ instances, health check, deployment slots, Standard+ tier |
| PostgreSQL | HA with zone redundancy, geo-backup, read replicas, PITR |
| Redis | Zone redundancy, geo-replication, fragmentation memory |
| Cosmos DB | Multi-region, service-managed failover, zone redundancy, continuous backup |
| Storage | Zone redundancy (ZRS), soft delete, geo-redundancy (GRS), backup |
| Load Balancer | Zone-redundant, Standard SKU, 2+ backend instances |
| SQL DB/MI | Zone redundancy, cross-region DR, failover groups |
| SAP VIS (via ACSS) | Pacemaker STONITH, corosync token, LB idle timeout, HA ports, fencing agent, zone placement |
| Container Registry | Premium tier, geo-replication |
| Key Vault | API version currency |
| Subscription | Service Health alerts |

## References
- [Azure Advisor Reliability Recommendations](https://learn.microsoft.com/en-us/azure/advisor/advisor-reference-reliability-recommendations)
- [Resiliency in Azure (Business Continuity Center)](https://learn.microsoft.com/en-us/azure/resiliency/resiliency-overview)
- [Azure Well-Architected Framework — Reliability](https://learn.microsoft.com/en-us/azure/well-architected/reliability/)
- [Availability zone support](https://learn.microsoft.com/en-us/azure/reliability/availability-zones-overview)
