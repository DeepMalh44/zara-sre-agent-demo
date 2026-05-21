---
name: zava-order-pipeline-health
description: "Diagnose the Zava Sports Store 10-step order pipeline. Traces order flow across AKS API, pricing/inventory microservices, PostgreSQL, Service Bus, worker pod, VM fulfillment engine, shipping-svc, Storage, and Event Hub. Identifies which pipeline step is broken when orders fail or get stuck."
tools:
    - RunAzCliReadCommands
    - RunKubectlReadCommand
    - QueryAppInsightsByResourceId
    - QueryLogAnalyticsByResourceId
    - ExecutePythonCode
    - GetArmResourceAsJson
    - PlotBarChart
    - GetCurrentUtcTime
---

## When to Use

- "Orders are stuck" / "orders not completing"
- "Why are orders failing?" / "order pipeline health"
- "Orders stuck at submitted/fulfilling/accepted"
- "Service Bus queue is growing"
- "503 errors on order placement"
- "Order processing is slow"
- "Check the order pipeline"

## Architecture Context

The Zava Sports Store order pipeline has 10 steps spanning 7+ Azure services:

```
Step  Status       Service            Failure Mode
────  ──────       ───────            ────────────
1     —            Web App → proxy    Web App down or proxy timeout
2     —            pricing-svc (AKS)  503 → orders can't be created
3     —            inventory-svc      503 → orders can't be created
4     created      PostgreSQL (PE)    DB connection failure
5     submitted    Service Bus        SB auth failure → stays at "created"
6     accepted     order-worker (AKS) Worker pod down → stays at "submitted"
7     fulfilling   VM (10.0.8.4)      VM/service down → stays at "accepted"
8     shipped      shipping-svc (AKS) Shipping down → stays at "fulfilling"
9     —            Storage + EH       Non-fatal — order still completes
10    completed    PostgreSQL         Final status update
```

**REQUIRED services** (order creation fails without them): pricing-svc, inventory-svc
**Critical path** (order processing stalls without them): order-worker, VM fulfillment, shipping-svc

## Execution Steps

### Step 1: Check for stuck orders in PostgreSQL

Query PostgreSQL via the AKS API to find orders in intermediate states:

```
RunAzCliReadCommands: az postgres flexible-server execute -n pg-orders-r6gb4a3yeuz6y -g rg-order-processing-app -d ordersdb --querytext "SELECT status, count(*) as cnt, max(created_at) as latest FROM orders WHERE status NOT IN ('completed') GROUP BY status ORDER BY cnt DESC" -o json
```

If this fails (private endpoint), use the AKS API instead:
```
ExecutePythonCode:
import requests
r = requests.get("http://172.168.38.203/api/orders", timeout=15)
orders = r.json()
stuck = [o for o in orders if o['status'] not in ('completed',)]
by_status = {}
for o in stuck:
    by_status.setdefault(o['status'], []).append(o)
for status, items in by_status.items():
    print(f"{status}: {len(items)} orders")
    for o in items[:3]:
        print(f"  {o['orderId'][:8]}... total=${o['total']} created={o['createdAt']}")
if not stuck:
    print("No stuck orders — all orders are completed")
```

**Interpretation:**
- Orders stuck at `created` → Service Bus send failed (check SB auth/connectivity)
- Orders stuck at `submitted` → Worker not picking up (check order-worker pod)
- Orders stuck at `accepted` → VM fulfillment down (check vm-orders-fulfill)
- Orders stuck at `fulfilling` → Shipping service down (check shipping-svc pods)

### Step 2: Check AKS workload health

```
RunKubectlReadCommand: kubectl get pods -o wide
```

Verify these deployments are healthy:
- `orders-api` — 2 replicas, Running, Ready
- `order-worker` — 1 replica, Running, Ready
- `pricing-svc` — 2 replicas, Running, Ready
- `inventory-svc` — 2 replicas, Running, Ready
- `shipping-svc` — 2 replicas, Running, Ready

If any pod shows CrashLoopBackOff, check logs:
```
RunKubectlReadCommand: kubectl logs deployment/<DEPLOYMENT_NAME> --tail=30
```

### Step 3: Check Service Bus queue depth

```
RunAzCliReadCommands: az servicebus queue show -n orders-new --namespace-name sb-orders-r6gb4a3yeuz6y -g rg-order-processing-app --query "{active:messageCount,deadLetter:countDetails.deadLetterMessageCount,scheduled:countDetails.scheduledMessageCount}" -o json
```

**Interpretation:**
- `active > 0` + worker running → Worker is slow (check worker logs for errors)
- `active > 0` + worker NOT running → Worker pod is down (Step 2)
- `deadLetter > 0` → Messages are failing repeatedly (poison messages)
- `active = 0` + orders stuck at `created` → SB send is failing (auth issue)

### Step 4: Check VM fulfillment service

```
RunAzCliReadCommands: az vm show -g rg-order-processing-app -n vm-orders-fulfill -d --query "{powerState:powerState, privateIp:privateIps}" -o json
```

If VM is running, check the fulfillment service on port 8080:
```
RunKubectlReadCommand: kubectl run -i --rm health-check --image=curlimages/curl --restart=Never -- curl -s -w "\nHTTP %{http_code}\n" http://10.0.8.4:8080/health
```

**Interpretation:**
- VM deallocated → Cost control stopped it (tag: CostControl=Ignore missing)
- VM running but service not responding → `order-fulfill` systemd service stopped
- VM running + service healthy → Fulfillment is fine, check next step

### Step 5: Check worker logs for errors

```
RunKubectlReadCommand: kubectl logs deployment/order-worker --tail=50 --since=10m
```

Look for:
- `Fulfillment failed` → VM service is down or unreachable
- `Shipping service failed` → shipping-svc pods are unhealthy
- `SB receiver error` → Service Bus connectivity issue
- `Receipt save failed` → Storage auth issue (non-fatal)
- `Event publish failed` → Event Hub auth/network issue (non-fatal)
- `Processing order` + `fully processed` → Pipeline is working normally

### Step 6: Check API response (order creation path)

```
ExecutePythonCode:
import requests, time
results = {}
# Health
t0 = time.time()
try:
    r = requests.get("http://172.168.38.203/health", timeout=10)
    results['api_health'] = f"OK ({(time.time()-t0)*1000:.0f}ms)"
except Exception as e:
    results['api_health'] = f"FAIL: {e}"

# Products (tests Cosmos)
t0 = time.time()
try:
    r = requests.get("http://172.168.38.203/api/products", timeout=15)
    results['products'] = f"{len(r.json().get('products',[]))} products ({(time.time()-t0)*1000:.0f}ms)"
except Exception as e:
    results['products'] = f"FAIL: {e}"

for k, v in results.items():
    print(f"{k}: {v}")
```

### Step 7: Produce diagnosis

Based on findings from Steps 1-6, produce a diagnosis:

```
╔══════════════════════════════════════════════════════╗
║  Zava Order Pipeline — Health Report                 ║
╠══════════════════════════════════════════════════════╣

  Pipeline Step          Status    Details
  ─────────────          ──────    ───────
  1. API Health          ✅/❌     <response time or error>
  2. Pricing Service     ✅/❌     <pod count, health>
  3. Inventory Service   ✅/❌     <pod count, health>
  4. PostgreSQL          ✅/❌     <connection status>
  5. Service Bus         ✅/❌     <queue depth, dead-letter>
  6. Order Worker        ✅/❌     <pod status, recent errors>
  7. VM Fulfillment      ✅/❌     <power state, service health>
  8. Shipping Service    ✅/❌     <pod count, health>
  9. Storage + Event Hub ✅/⚠️     <non-fatal status>
  10. Order Completion   ✅/❌     <stuck order count>

  STUCK ORDERS: <count by status>
  ROOT CAUSE: <identified step that's broken>
  RECOMMENDATION: <specific fix action>

╚══════════════════════════════════════════════════════╝
```

### Step 8: Generate pipeline status chart

Use PlotBarChart to show:
- X-axis: Pipeline steps (API, Pricing, Inventory, PG, SB, Worker, VM, Shipping, Storage/EH)
- Y-axis: Status (1=healthy, 0=unhealthy)
- Color: Green for healthy, Red for unhealthy
