# Order Processing App — Azure SRE Agent Demo

A functioning order processing application on Azure that demonstrates Azure SRE Agent capabilities across 15+ interconnected PaaS services. No proxy functions, no IaaS — pure PaaS architecture where the agent's built-in capabilities handle observability, RCA, cost, security, and performance natively.

## Architecture

```
User → APIM → App Service (Web Frontend)
                    ↓
              App Service (REST API)
                    ↓
         ┌─────────┼─────────────┬──────────────┐
         ↓         ↓             ↓              ↓
    PostgreSQL  Cosmos DB    Redis Cache    AKS Cluster
    (orders)   (product     (session +     (microservices)
               catalog)     API cache)     ├── pricing-svc
                                           ├── inventory-svc
                                           └── recommendation-svc
         ↓
    Service Bus ──→ Function App ──→ Storage Account
    (order queue)   (order processor)  (order receipts)
                         ↓
                    Event Hub
                    (order-completed events)
                         ↓
                    Fabric Workspace
                    (eventstream → sales analytics)
```

## Deployment

**Subscription**: abmir-sub-02
**Resource Group**: rg-order-processing-app
**Region**: Central US

All resources deployed in a single resource group including VNet, subnets, private endpoints, and all application services.

```powershell
cd app/infra
.\deploy.ps1
```

## SRE Agent Setup

### 1. Create SRE Agent at sre.azure.com
- Add `rg-order-processing-app` as managed resource
- Grant agent MI: Reader + Monitoring Contributor on the RG

### 2. Import Skill
From this repo → Plugins → install `resiliency-assessment`

### 3. Upload Knowledge Files
Upload to Knowledge Sources:
- `knowledge/our-standards.md` — WAF baselines and org thresholds
- `config/inventory.json` — System inventory

### 4. Add Connectors
- Log Analytics workspace (law-orders)
- Application Insights (ai-orders)
- Teams channel (for notifications)

### 5. Create Scheduled Task
*"Every Monday at 9 AM, run resiliency assessment for rg-order-processing-app and post summary to Teams"*

## Test Scenarios

| # | Ask the Agent | What It Exercises |
|---|--------------|-------------------|
| 1 | *"Run resiliency assessment"* | Skill — 12-point scored checklist |
| 2 | *"Why is the web app slow?"* | Built-in — App Insights traces, dependency correlation |
| 3 | *"Any errors in the last hour?"* | Built-in — App Insights exceptions, KQL |
| 4 | *"Is AKS healthy?"* | Built-in — kubectl, Container Insights |
| 5 | *"Check PostgreSQL replication lag"* | Built-in — Azure Monitor metrics + knowledge file thresholds |
| 6 | *"Security review for rg-order-processing-app"* | Built-in — ARM queries + knowledge file standards |
| 7 | *"What's our cost this month?"* | Built-in — Cost Management API |
| 8 | *"Any Advisor recommendations?"* | Built-in — Azure Advisor API |
| 9 | *"Check Key Vault certificate expiration"* | Built-in — Key Vault diagnostics |
| 10 | *"NSG blocking any traffic?"* | Built-in — connectivity checks, NSG effective rules |

## Repo Structure

```
order-processing-app/
├── skills/
│   └── resiliency-assessment/     12-point WAF reliability checklist
├── knowledge/
│   └── our-standards.md           Combined WAF standards + org thresholds
├── config/
│   └── inventory.json             System inventory for agent knowledge
├── onboarding/
│   └── team-onboarding.md         SRE agent setup playbook
├── app/                           The actual application
│   ├── web/                       Frontend (App Service)
│   ├── api/                       REST API (App Service)
│   ├── functions/                 Order processor (Function App)
│   ├── services/                  AKS microservices
│   ├── db/                        Database schemas + seed data
│   └── infra/                     Bicep deployment
├── .github/
│   └── copilot-instructions.md
├── plugin.json                    SRE Agent plugin manifest
└── README.md
```
