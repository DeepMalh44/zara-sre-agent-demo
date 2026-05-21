# Team Onboarding — Zava Sports Store SRE Agent

**Last updated: 2026-05-20 (v2.0)**

## Environment
- **Application**: Zava Sports Store
- **Subscription**: ME-MngEnvMCAP804209-abmir-5 (f0d2c784-7d0e-4782-b092-cfe836ad97e5)
- **Resource Group**: rg-order-processing-app
- **SRE Agent RG**: rg-sre-agent-orders
- **Region**: Central US
- **Web URL**: https://app-orders-web-r6gb4a3yeuz6y.azurewebsites.net

## Architecture (v2.0)

AKS-native order processing platform with 12 Azure services:

- **AKS** (aks-orders-01): orders-api, order-worker, pricing-svc, inventory-svc, shipping-svc
- **VM** (vm-orders-fulfill): Legacy fulfillment engine at 10.0.8.4:8080
- **PostgreSQL** (pg-orders-r6gb4a3yeuz6y): Order database — Private Endpoint
- **Cosmos DB** (cosmos-orders-r6gb4a3yeuz6y): Product catalog — Serverless, VNet SE + PE
- **Service Bus** (sb-orders-r6gb4a3yeuz6y): Order queue — IP firewall, Entra-only auth
- **Event Hub** (eh-orders-r6gb4a3yeuz6y): Analytics events — VNet SE, Entra-only auth
- **Storage** (stordersr6gb4a3yeuz6y): Order receipts — VNet SE, no shared keys
- **Web App** (app-orders-web-r6gb4a3yeuz6y): HTTPS frontend proxy
- **Key Vault**, **ACR**, **NAT Gateway**, **App Service Plan**

## Setup Checklist

### 1. Create SRE Agent (sre.azure.com)
- [x] Agent: `sre-agent-orders` in `rg-sre-agent-orders`
- [x] Managed resource: `rg-order-processing-app`
- [x] Agent MI: Reader + Monitoring Contributor on the RG

### 2. Tools Configuration
- [x] Core: 17/17 (system-managed)
- [x] Azure Operation: 4/4
- [x] Knowledge Base: 4/4
- [x] Log Query: 4/5 (skip KustoClient — no ADX cluster)
- [x] Other: 7/7, Utility: 10/10, Visualization: 5/5
- [ ] DevOps: enable all 5 tools (AKS container diagnostics)

### 3. Knowledge Sources
- [x] Upload `config/inventory.json` (v2.0 — 12 components, Zava Sports Store)

### 4. Connectors
- [x] Teams channel
- [x] Office 365
- [ ] Log Analytics: `law-orders-01`
- [ ] Application Insights: `ai-orders-01`

## Demo Prompts

| # | Prompt | What Agent Does |
|---|--------|-----------------|
| 1 | "Run a health check on the Zava Store app" | Checks AKS pods, PG, Cosmos, SB, EH, VM, Storage |
| 2 | "Orders are failing with 503 — investigate" | Traces pricing-svc down → orders can't price → 503 |
| 3 | "Orders stuck in submitted status" | Checks SB queue depth, worker pod status |
| 4 | "Orders stuck at fulfilling — not completing" | Finds VM fulfillment service stopped |
| 5 | "Run resiliency assessment" | Finds: PG no HA, AKS no autoscaler, VM no backup, shipping-svc no probes |
| 6 | "Security review" | Finds: APIM not wired, no resource locks, shipping-svc no limits |

## Break/Fix Scripts

### Break: Pricing service down (orders fail 503)
```powershell
kubectl scale deploy pricing-svc --replicas=0
```

### Break: Worker stopped (orders stuck at submitted)
```powershell
kubectl scale deploy order-worker --replicas=0
```

### Break: VM fulfillment down (orders stuck at fulfilling)
```powershell
az vm run-command invoke -g rg-order-processing-app -n vm-orders-fulfill --command-id RunShellScript --scripts "sudo systemctl stop order-fulfill"
```

### Fix all
```powershell
kubectl scale deploy pricing-svc --replicas=2
kubectl scale deploy order-worker --replicas=1
az vm run-command invoke -g rg-order-processing-app -n vm-orders-fulfill --command-id RunShellScript --scripts "sudo systemctl start order-fulfill"
```

## Intentional Gaps (for SRE Agent to discover)

| Gap | What's Wrong | WAF Pillar |
|-----|-------------|------------|
| Storage LRS | No geo-redundancy | Reliability |
| PostgreSQL no HA | Single instance, no zone-redundant HA | Reliability |
| AKS no autoscaler | Fixed 2 nodes | Performance |
| shipping-svc no probes | No liveness/readiness, no limits, no PDB | Reliability |
| VM no backup | No Azure Backup on fulfillment VM | Reliability |
| VM single instance | No scale set or availability set | Reliability |
| APIM not wired | API gateway deployed but not in traffic path | Security |
| No resource locks | Production resources unprotected | Operations |
