---
name: zava-reliability-check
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
RunAzCliReadCommands: az advisor recommendation list --category HighAvailability -o json --subscription <SUBSCRIPTION_ID>
```

**Important:** Do NOT use `--query` JMESPath filters on this command — they fail in many agent tool environments. Instead, retrieve all results and filter to the target resource group in post-processing.

Filter results to `resourceGroup == '<RG_NAME>'`. **If the workload includes AKS**, also include the AKS managed resource group (`MC_<RG_NAME>_<CLUSTER_NAME>_<REGION>`) — Advisor returns critical VMSS node pool findings there (automatic repair, zone resilience, health monitoring).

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
- PASS: All VM-attached NICs have acceleratedNetworking enabled
- FAIL: Any VM-attached NIC with acceleratedNetworking = false on a supported VM SKU
- N/A: No VM-attached NICs in resource group (PaaS-only workload)

**Important:** Exclude Private Endpoint NICs (name pattern `pe-*.nic.*`) from this check — PE NICs do not support accelerated networking and are not relevant. Only evaluate NICs attached to VMs or VMSS instances. Also note that some VM SKUs (e.g., A-series, B-series) do not support accelerated networking; mark those as N/A rather than FAIL.

**SUP-03: Diagnostic Settings**

First, get the list of PaaS resources to check:
```
RunAzCliReadCommands: az graph query -q "Resources | where resourceGroup =~ '<RG_NAME>' and type !in ('microsoft.network/networkinterfaces','microsoft.compute/disks','microsoft.network/networkSecurityGroups/securityRules','microsoft.network/privatednszones','microsoft.network/privatednszones/virtualnetworklinks','microsoft.network/privateendpoints','microsoft.managedidentity/userassignedidentities','microsoft.insights/datacollectionrules','microsoft.insights/metricalerts','microsoft.insights/privatelinkscopes','microsoft.eventgrid/systemtopics','microsoft.compute/virtualmachines/extensions') | project name, type, id" --query "data" -o json
```

Then check diagnostic settings using the ARM REST API via `ExecutePythonCode` (the `az monitor diagnostic-settings list` command fails for most resource types in the agent tool environment):
```python
# For each resource, call:
# GET {resourceId}/providers/Microsoft.Insights/diagnosticSettings?api-version=2021-05-01-preview
# Check if the response has non-empty "value" array with a workspaceId target.
```
- PASS: Diagnostic settings exist with a Log Analytics workspace target
- FAIL: No diagnostic settings on PaaS resources

**AKS special case:** AKS Container Insights uses Data Collection Rules (DCR), not traditional diagnostic settings. If `diagnosticSettings` is empty for an AKS cluster, check for a DCR resource (type `microsoft.insights/datacollectionrules`) with a name matching `MSCI-*-<CLUSTER_NAME>` in the same resource group. If found, count AKS as PASS for monitoring coverage.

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
| Cosmos DB | Multi-region, service-managed failover, zone redundancy, continuous backup |
| Storage | Zone redundancy (ZRS), soft delete, geo-redundancy (GRS), backup |
| Load Balancer | Zone-redundant, Standard SKU, 2+ backend instances |
| Container Registry | Premium tier, geo-replication |
| Key Vault | API version currency |
| Service Bus | Geo-DR, Premium tier, zone redundancy |
| Event Hub | Geo-DR, zone redundancy, auto-inflate |
| SQL DB/MI | Zone redundancy, cross-region DR, failover groups |
| SAP VIS (via ACSS) | Pacemaker STONITH, corosync token, LB idle timeout, HA ports, fencing agent, zone placement |

## References
- [Azure Advisor Reliability Recommendations](https://learn.microsoft.com/en-us/azure/advisor/advisor-reference-reliability-recommendations)
- [Resiliency in Azure (Business Continuity Center)](https://learn.microsoft.com/en-us/azure/resiliency/resiliency-overview)
- [Azure Well-Architected Framework — Reliability](https://learn.microsoft.com/en-us/azure/well-architected/reliability/)
- [Availability zone support](https://learn.microsoft.com/en-us/azure/reliability/availability-zones-overview)
