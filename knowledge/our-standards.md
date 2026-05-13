# Our Standards — Order Processing Platform

Standards and thresholds for the Azure SRE Agent to evaluate our environment against.
The agent searches this document automatically when assessing health, security, performance, cost, or operational practices.

---

## Reliability

### Availability & Recovery
- Production SLA target: 99.9% (43 min downtime/month)
- RPO (data loss tolerance): 1 hour
- RTO (recovery time): 4 hours
- All production databases: Automated backup with PITR >= 7 days
- All stateful services: Geo-redundant storage or cross-region replication preferred

### Zone Requirements
- AKS node pools: MUST span >=2 availability zones for production
- All PaaS services: Use zone-redundant SKUs where available
- Single-zone deployment = resiliency gap (flag as WARN)

### Replication Thresholds
- PostgreSQL read replica lag: WARN at 10 seconds, CRITICAL at 60 seconds
- Cosmos DB multi-region replication: WARN if single-region for production
- Redis: Basic SKU = no SLA, no replication (flag as FAIL for production)

### Alerting
- Every critical resource MUST have at least 1 Azure Monitor alert rule
- CPU/memory >85% = warning, >95% = critical
- HTTP 5xx error rate >1% of requests = critical
- Service Bus dead-letter queue depth >100 = warning, >1000 = critical
- Event Hub throttled requests >0 = warning

---

## Security

### Network
- All PaaS databases: Private endpoints REQUIRED, public access DISABLED
- Redis: Private endpoint preferred, firewall rules as minimum
- Key Vault: Network ACLs — allow only VNet subnets
- NSGs: No 0.0.0.0/0 inbound rules on any port (flag as CRITICAL)
- AKS: Private cluster or API server authorized IP ranges

### Encryption
- All storage accounts: TLS 1.2 minimum
- All databases: SSL/TLS enforcement ON
- Key Vault: Soft delete and purge protection ENABLED
- Storage: Infrastructure encryption enabled

### Identity
- All services: Managed Identity for authentication (no connection string secrets in app settings)
- Key Vault: RBAC mode (not access policies)
- AKS: Azure RBAC for Kubernetes enabled
- No local admin accounts on AKS

### Secrets
- All connection strings stored in Key Vault (not in App Settings directly)
- Certificate expiry: WARN at 30 days, CRITICAL at 7 days
- Secret rotation: Every 90 days for production

---

## Cost

### Budget
- Monthly target: <$300 for this demo/test environment
- Flag any resource with >$50/month as "review for rightsizing"
- AKS: Stop cluster when not actively testing to save ~$140/month

### Rightsizing
- App Service CPU avg <20% over 7 days → consider downscale
- AKS node CPU avg <30% over 7 days → consider fewer/smaller nodes
- Redis: If hit rate >95% and usage <50MB, Basic C0 is adequate
- Cosmos DB: If RU consumption avg <100 RU/s, serverless is correct choice

### Waste Detection
- Stopped/deallocated AKS clusters still incur disk costs
- Unattached public IPs → delete
- Storage blobs with no access >90 days → move to Cool tier

---

## Performance

### Latency SLAs
- Web frontend response: P50 <500ms, P99 <2s
- REST API response: P50 <200ms, P99 <1s
- AKS microservice calls (pricing, inventory, recommendation): P50 <100ms, P99 <500ms
- Database queries: P50 <50ms, P99 <200ms

### Database
- PostgreSQL shared_buffers: 25% of server memory
- PostgreSQL work_mem: 4-16MB for this workload
- PostgreSQL max_connections: >=100 for B1ms SKU
- Cosmos DB: RU consumption avg should be <70% of provisioned (or use serverless)

### Caching
- Redis cache hit ratio: target >80%
- API responses for product catalog: cache TTL 5 minutes
- Session data: cache TTL 30 minutes

### Scaling
- AKS: Cluster autoscaler enabled on user node pools
- App Service: Consider autoscale if CPU avg >70% for 10 minutes

---

## Operational Excellence

### Tagging
All resources SHOULD have:
- `Environment`: Development / Staging / Production
- `Application`: order-processing-app
- `Owner`: platform-team

### Monitoring
- App Service + Function App: Application Insights connected
- AKS: Container Insights enabled with Log Analytics workspace
- All PaaS services: Diagnostic settings sending to Log Analytics
- Service Bus + Event Hub: Operational logs to Log Analytics

### Deployment
- All changes through CI/CD (GitHub Actions)
- Infrastructure as Code: Bicep templates in `app/infra/`

### Naming Convention
- Resources: `{type}-orders-{qualifier}` (e.g., `pg-orders-01`, `redis-orders-01`)
- Resource group: `rg-order-processing-app`
- VNet: `vnet-orders`, subnets: `snet-{purpose}`
