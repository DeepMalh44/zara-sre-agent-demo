# Team Onboarding — Order Processing App SRE Agent

## Environment
- **subscription_id**: (abmir-sub-02)
- **resource_group**: rg-order-processing-app
- **region**: Central US

## Setup Checklist

### 1. Create SRE Agent (sre.azure.com)
- [ ] Create new agent
- [ ] Add `rg-order-processing-app` as managed resource
- [ ] Agent MI gets: Reader + Monitoring Contributor on the RG

### 2. Import Skill Plugin
- [ ] Builder → Plugins → Manage marketplaces → Add: `abmir_microsoft/order-processing-app`
- [ ] Install skill: `azure-reliability-check`

### 3. Upload Knowledge Sources
- [ ] Upload `config/inventory.json` (resource inventory with real names and architecture)

### 4. Add Connectors
- [ ] Log Analytics: `law-orders-01`
- [ ] Application Insights: `ai-orders-01`
- [ ] Teams channel (for notifications)

### 5. Create Scheduled Task
- [ ] "Every Monday at 9 AM, run resiliency assessment for rg-order-processing-app and post summary to Teams"

## Test Prompts
1. "Run resiliency assessment"
2. "Why is the web app slow?"
3. "Any errors in the last hour?"
4. "Is AKS healthy?"
5. "Check PostgreSQL performance"
6. "Security review for rg-order-processing-app"
7. "What's our cost this month?"
8. "Check Key Vault certificate expiration"
9. "Any Azure Advisor recommendations?"
10. "Show Service Bus queue depth"
