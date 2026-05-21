---
name: zava-e2e-synthetic-test
description: "Proactive end-to-end synthetic test for the Zava Sports Store. Places a real order through the full pipeline and validates each step completes: product catalog → pricing → inventory → order creation → SB queue → worker processing → VM fulfillment → shipping → receipt → completion. Reports pass/fail with timing per step."
tools:
    - ExecutePythonCode
    - RunAzCliReadCommands
    - RunKubectlReadCommand
    - QueryAppInsightsByResourceId
    - GetCurrentUtcTime
    - PlotBarChart
---

## When to Use

- "Test the order flow" / "synthetic test" / "smoke test"
- "Is the app working?" / "validate pipeline"
- "Run a health test" / "proactive check"
- "Can I place orders right now?"
- Scheduled task: "Every 15 minutes, run a synthetic test"
- Before a demo: "Make sure everything works"

## Architecture Context

The test validates the full 10-step order lifecycle:
1. **Product catalog** — Cosmos DB via AKS API
2. **Pricing** — AKS pricing-svc (REQUIRED)
3. **Inventory** — AKS inventory-svc (REQUIRED)
4. **Order creation** — PostgreSQL via Private Endpoint
5. **Queue submission** — Service Bus (IP firewall)
6-10. **Async processing** — Worker → VM → Shipping → Storage → Event Hub → PG completed

**API endpoint:** `http://172.168.38.203` (AKS public LoadBalancer)
**Expected E2E time:** 8-12 seconds (3s placement + 6s worker with step delays)
**Timeout threshold:** 30 seconds

## Execution Steps

### Step 1: Run the synthetic test

```
ExecutePythonCode:
import requests, time, json

API = "http://172.168.38.203"
results = []
overall_start = time.time()

def step(name, fn):
    t0 = time.time()
    try:
        result = fn()
        elapsed = (time.time() - t0) * 1000
        results.append({"step": name, "status": "PASS", "ms": f"{elapsed:.0f}", "detail": str(result)[:100]})
        print(f"  ✅ {name}: {elapsed:.0f}ms — {str(result)[:80]}")
        return result
    except Exception as e:
        elapsed = (time.time() - t0) * 1000
        results.append({"step": name, "status": "FAIL", "ms": f"{elapsed:.0f}", "detail": str(e)[:100]})
        print(f"  ❌ {name}: {elapsed:.0f}ms — {e}")
        return None

# Phase 1: API Health
print("── Phase 1: API Health ──")
step("API /health", lambda: requests.get(f"{API}/health", timeout=10).json())

# Phase 2: Product Catalog (tests Cosmos DB)
print("\n── Phase 2: Product Catalog ──")
products = step("GET /api/products", lambda: requests.get(f"{API}/api/products", timeout=15).json())
if products:
    print(f"    {len(products.get('products',[]))} products from {products.get('source','unknown')}")

# Phase 3: Single Product with Pricing (tests pricing-svc)
print("\n── Phase 3: Live Pricing ──")
step("GET /api/products/prod-001", lambda: requests.get(f"{API}/api/products/prod-001", timeout=10).json())

# Phase 4: Place Order (tests pricing + inventory + PG + SB)
print("\n── Phase 4: Place Order ──")
order_body = {
    "customerId": "synthetic-test",
    "region": "US",
    "items": [{"productId": "prod-test-synthetic", "name": "Synthetic Test Item", "price": 0.01, "quantity": 1}]
}
order = step("POST /api/orders", lambda: requests.post(f"{API}/api/orders", json=order_body, timeout=30).json())

if not order or 'orderId' not in (order or {}):
    print("\n❌ SYNTHETIC TEST FAILED — could not place order")
    print(f"   Order response: {order}")
else:
    order_id = order['orderId']
    print(f"    Order: {order_id[:8]}... total=${order.get('total', '?')}")

    # Phase 5: Track Pipeline Progression
    print("\n── Phase 5: Pipeline Tracking ──")
    seen = []
    final_status = "unknown"
    for i in range(30):  # 30 seconds max
        time.sleep(1)
        try:
            r = requests.get(f"{API}/api/orders/{order_id}", timeout=10)
            status = r.json().get('status', 'unknown')
            if status not in seen:
                seen.append(status)
                elapsed = (time.time() - overall_start) * 1000
                print(f"    [{elapsed/1000:.1f}s] {status}")
            final_status = status
            if status == 'completed':
                break
        except:
            pass

    total_time = (time.time() - overall_start) * 1000
    print(f"\n{'═' * 50}")
    if final_status == 'completed':
        results.append({"step": "E2E Pipeline", "status": "PASS", "ms": f"{total_time:.0f}", "detail": f"Pipeline: {' → '.join(seen)}"})
        print(f"  ✅ SYNTHETIC TEST PASSED — {total_time/1000:.1f}s")
        print(f"  Pipeline: {' → '.join(seen)}")
    else:
        results.append({"step": "E2E Pipeline", "status": "FAIL", "ms": f"{total_time:.0f}", "detail": f"Stuck at: {final_status}"})
        print(f"  ❌ SYNTHETIC TEST FAILED — stuck at '{final_status}' after {total_time/1000:.1f}s")
        print(f"  Saw: {' → '.join(seen)}")
        # Diagnosis
        stuck_step = {
            'created': 'Service Bus send failed (check SB auth/connectivity)',
            'submitted': 'Worker not picking up (check order-worker pod)',
            'accepted': 'VM fulfillment down (check vm-orders-fulfill)',
            'fulfilling': 'Shipping service down (check shipping-svc pods)',
            'shipped': 'Storage or Event Hub issue (check receipts/events)',
        }
        print(f"  Diagnosis: {stuck_step.get(final_status, 'Unknown failure point')}")

print(f"\n{'═' * 50}")
print("Step Summary:")
for r in results:
    icon = "✅" if r['status'] == 'PASS' else "❌"
    print(f"  {icon} {r['step']}: {r['ms']}ms")
```

### Step 2: If test fails, investigate the failing step

Based on which step failed:
- **API /health fails** → Check AKS orders-api pods: `RunKubectlReadCommand: kubectl get pods -l app=orders-api`
- **Products fails** → Check Cosmos DB connectivity: `RunAzCliReadCommands: az cosmosdb show -n cosmos-orders-r6gb4a3yeuz6y -g rg-order-processing-app --query documentEndpoint -o tsv`
- **Live Pricing fails** → Check pricing-svc: `RunKubectlReadCommand: kubectl get pods -l app=pricing-svc`
- **Place Order fails** → Check inventory-svc, PG, SB (use zava-order-pipeline-health skill)
- **Pipeline stuck** → Use the stuck status diagnosis from the output above

### Step 3: Generate timing chart

Use PlotBarChart to visualize step timings:
- X-axis: Test steps (Health, Products, Pricing, Place Order, Pipeline)
- Y-axis: Time in milliseconds
- Highlight failed steps in red

## Scheduled Task Integration

This skill works well as a scheduled task:
```
"Every 15 minutes, run a synthetic test on the Zava Store and alert me on Teams if any step fails"
```

The agent will run this skill on schedule and only notify if there's a failure.
