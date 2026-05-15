# Manual Testing Guide — Azure Portal Walkthrough

This guide walks you through testing the Order Processing App using the Azure Portal UI. 
Use this when demonstrating the app to colleagues or verifying each component visually.

> **Prerequisite**: Run `deploy.ps1` and `configure.ps1` first, or use the automated `tests/e2e-test.ps1`.

---

## 1. Browse the Web Frontend

1. Portal → **Resource Groups** → `rg-order-processing-app`
2. Open **app-orders-web-{suffix}** → click **Default domain** URL
3. You should see the order entry form
4. Create an order:
   - Select a customer
   - Add 1-2 products from the catalog
   - Click **Submit Order**
5. Note the **Order ID** shown after submission

---

## 2. Verify Order in PostgreSQL

1. Portal → open **pg-orders-{suffix}** (PostgreSQL Flexible Server)
2. Left nav → **Server parameters** → verify `require_secure_transport = ON`
3. Option A — **Connect** blade (Portal query editor):
   - Database: `ordersdb`, user: `ordersadmin`
   - Run: `SELECT id, status, total, created_at FROM orders ORDER BY created_at DESC LIMIT 5;`
   - Your order should show `status = pending` initially
4. Option B — Use psql from Cloud Shell:
   ```bash
   psql "postgresql://ordersadmin:Orders!{suffix}2026@pg-orders-{suffix}.postgres.database.azure.com:5432/ordersdb?sslmode=require"
   SELECT * FROM orders ORDER BY created_at DESC LIMIT 5;
   ```

---

## 3. Watch Service Bus Queue

1. Portal → open **sb-orders-{suffix}** (Service Bus Namespace)
2. Left nav → **Queues** → click **orders-new**
3. Check **Active message count** — should increment after you submit an order
4. Click **Service Bus Explorer** → **Peek** tab
   - You'll see your order message as JSON (customer_id, items, total)
5. After the Function processes it, active count returns to **0**

> **Tip**: Refresh the queue overview every 10-15 seconds to watch the function drain messages.

---

## 4. Monitor Function App Invocations

1. Portal → open **func-orders-{suffix}** (Function App)
2. Left nav → **Functions** → click **process_order**
3. Click **Monitor** tab
   - You'll see invocations listed with timestamps and status (Success/Failure)
   - Click any row to see **Input**, **Output**, and **Logs**
4. Left nav → **Log stream** (for live logs)
   - Set to **File system logs** or **App Insights logs**
   - Submit an order in the web app — watch the function trigger in real-time

### What the function does:
- Reads order from Service Bus message
- Updates PostgreSQL order status → `completed`
- Writes a JSON receipt to Blob Storage
- Publishes `order-completed` event to Event Hub

---

## 5. Check Blob Storage Receipts

1. Portal → open **storders{suffix}** (Storage Account)
2. Left nav → **Containers** → open **order-receipts**
3. You'll see blobs named `{orderId}.json`
4. Click a blob → **Download** or **View** to see the receipt:
   ```json
   {
     "orderId": "abc-123",
     "customerId": "cust-001",
     "items": [...],
     "total": 42.00,
     "status": "completed",
     "processedAt": "2026-05-14T..."
   }
   ```

> **Note**: If you get "AuthorizationPermissionMismatch", you need the **Storage Blob Data Reader** 
> role on your user account (the storage account has `allowSharedKeyAccess = false`).

---

## 6. View Event Hub Event Stream

1. Portal → open **eh-orders-{suffix}** (Event Hubs Namespace)
2. Left nav → **Event Hubs** → click **order-events**
3. Check **Messages** chart — should show spikes when orders are processed
4. **Process Data** blade → select **Event Hub Data Explorer (preview)**
   - Choose consumer group `$Default`
   - Click **Start** to see events in real-time
   - Each event contains the completed order payload

---

## 7. Test API Endpoints (via curl / Portal)

### Direct API (no APIM)
```powershell
$api = "https://app-orders-api-{suffix}.azurewebsites.net"

# Health check
Invoke-RestMethod "$api/health"

# List products (from Cosmos DB, cached in Redis)
Invoke-RestMethod "$api/api/products"

# Create an order
$body = '{"customerId":"cust-001","items":[{"productId":"prod-001","name":"Widget","price":9.99,"quantity":2}]}'
Invoke-RestMethod "$api/api/orders" -Method Post -Body $body -ContentType "application/json"

# List orders
Invoke-RestMethod "$api/api/orders"

# Get specific order
Invoke-RestMethod "$api/api/orders/{orderId}"
```

### Via APIM (with subscription key)
```powershell
$apim = "https://apim-orders-{suffix}.azure-api.net/orders"

# Get subscription key
$subId = az account show --query id -o tsv
$key = az rest --method post `
  --uri "https://management.azure.com/subscriptions/$subId/resourceGroups/rg-order-processing-app/providers/Microsoft.ApiManagement/service/apim-orders-{suffix}/subscriptions/master/listSecrets?api-version=2022-08-01" `
  --query primaryKey -o tsv

$headers = @{ "Ocp-Apim-Subscription-Key" = $key }

Invoke-RestMethod "$apim/health" -Headers $headers
Invoke-RestMethod "$apim/api/products" -Headers $headers
Invoke-RestMethod "$apim/api/orders" -Headers $headers
```

---

## 8. Verify AKS Microservices

1. Portal → open **aks-orders-01** (AKS Cluster)
2. Left nav → **Workloads** → check **Deployments** tab:
   | Deployment | Replicas | Has Probes? |
   |-----------|----------|-------------|
   | pricing-service | 2/2 | Yes ✓ |
   | inventory-service | 2/2 | Yes ✓ |
   | recommendation-service | 1/1 | No ✗ (intentional gap) |
3. Left nav → **Services and ingresses** → verify ClusterIP services exist
4. To test internally (via kubectl):
   ```bash
   az aks get-credentials -g rg-order-processing-app -n aks-orders-01
   kubectl get pods -o wide
   kubectl logs deployment/pricing-service
   kubectl exec -it deployment/pricing-service -- curl http://inventory-service/health
   ```

---

## 9. Check Application Insights

1. Portal → open **ai-orders-01** (Application Insights)
2. Left nav → **Live Metrics** — shows real-time request rate and failures
3. Left nav → **Failures** — shows any HTTP 500s with stack traces
4. Left nav → **Transaction search** — search by order ID to trace the full flow
5. Left nav → **Application map** — visual dependency graph of all components

### Useful KQL queries (Logs blade):
```kusto
// Recent function invocations
requests
| where cloud_RoleName == "func-orders-*"
| order by timestamp desc
| take 20

// Failed requests with error details
requests
| where success == false
| order by timestamp desc
| take 10
| project timestamp, name, resultCode, duration, cloud_RoleName

// End-to-end trace for a specific order
traces
| where message contains "{orderId}"
| order by timestamp asc
```

---

## 10. Redis Cache Verification

1. Portal → open **redis-orders-{suffix}** (Azure Cache for Redis)
2. Left nav → **Console** → open Redis CLI
3. Run:
   ```
   KEYS *
   GET products:all
   ```
4. The products list is cached here from Cosmos DB
5. Left nav → **Metrics** → check Cache Hit/Miss ratio

> **Gap**: Redis is deployed as **Basic C0** (no SLA, no replication). 
> This is an intentional gap for the SRE agent to find.

---

## Troubleshooting Quick Reference

| Symptom | Check |
|---------|-------|
| Order stays `pending` | Function App → Monitor → check for errors |
| SB queue backlog growing | Function App → check if Running; check dead-letter queue |
| No blob receipts | Storage → check `order-receipts` container exists; check MI roles |
| No EH events | Event Hub → check metrics; check MI has Data Sender role |
| API returns 500 | App Insights → Failures blade; check PG connectivity |
| Products empty | Cosmos DB → Data Explorer → check `products` collection exists |
| APIM returns 401 | Check subscription key; APIM → Subscriptions blade |
| K8s pods crashing | AKS → Workloads → check pod logs |
