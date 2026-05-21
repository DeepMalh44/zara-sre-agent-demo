---
name: zava-deployment-validation
description: "Post-deployment validation for the Zava Sports Store. After AKS image builds or infrastructure changes, validates all 5 AKS deployments, internal/external LoadBalancers, PostgreSQL connections, Service Bus queue, VM fulfillment engine, and Web App frontend. Runs a quick smoke test to confirm orders can be placed and processed."
tools:
    - RunKubectlReadCommand
    - RunAzCliReadCommands
    - ExecutePythonCode
    - GetArmResourceAsJson
    - QueryAppInsightsByResourceId
    - PlotBarChart
    - GetCurrentUtcTime
---

## When to Use

- "Post-deploy check" / "deployment validation"
- "Did the deploy break anything?"
- "Verify deployment" / "rollout status"
- After running `kubectl rollout restart` or `az acr build`
- After infrastructure changes (VNet rules, RBAC, firewall)
- "I just deployed new images — is everything healthy?"

## Architecture Context

**AKS Deployments (5):**
| Deployment | Replicas | Image | Service Type |
|-----------|----------|-------|-------------|
| orders-api | 2 | acrordersr6gb4a3y.azurecr.io/orders-api:latest | Public LB (172.168.38.203) |
| order-worker | 1 | acrordersr6gb4a3y.azurecr.io/order-worker:latest | none |
| pricing-svc | 2 | acrordersr6gb4a3y.azurecr.io/pricing-svc:latest | Internal LB (10.0.12.62) |
| inventory-svc | 2 | acrordersr6gb4a3y.azurecr.io/inventory-svc:latest | Internal LB (10.0.12.63) |
| shipping-svc | 2 | acrordersr6gb4a3y.azurecr.io/shipping-svc:latest | Internal LB (10.0.12.64) |

**External dependencies:** PostgreSQL (PE), Cosmos DB (VNet SE+PE), Service Bus (IP fw), Event Hub (VNet SE), Storage (VNet SE), VM (10.0.8.4:8080)

## Execution Steps

### Step 1: Check AKS deployment rollout status

```
RunKubectlReadCommand: kubectl get deployments -o wide
```

Verify for each deployment:
- READY matches DESIRED (e.g., 2/2, not 1/2)
- UP-TO-DATE matches DESIRED
- AVAILABLE matches DESIRED
- No pods in Pending, CrashLoopBackOff, or ImagePullBackOff

If any deployment is unhealthy:
```
RunKubectlReadCommand: kubectl describe deployment <NAME>
```

### Step 2: Check pod health details

```
RunKubectlReadCommand: kubectl get pods -o json
```

For each pod, verify:
- Phase: Running
- Ready: true
- RestartCount: low (< 5 in last hour)
- No recent OOMKilled or Error states

If pods are restarting:
```
RunKubectlReadCommand: kubectl logs deployment/<NAME> --tail=20 --previous
```

### Step 3: Check ACR image versions

```
RunAzCliReadCommands: az acr repository show-tags -n acrordersr6gb4a3y --repository orders-api --orderby time_desc --top 3 -o json
```

Repeat for: order-worker, pricing-svc, inventory-svc, shipping-svc

Compare with running pod images:
```
RunKubectlReadCommand: kubectl get pods -o jsonpath="{range .items[*]}{.metadata.labels.app}: {.spec.containers[0].image}{'\n'}{end}"
```

### Step 4: Validate service endpoints

```
ExecutePythonCode:
import requests, time

endpoints = {
    "API (public LB)": "http://172.168.38.203/health",
}
print("── External Endpoints ──")
for name, url in endpoints.items():
    t0 = time.time()
    try:
        r = requests.get(url, timeout=10)
        ms = (time.time() - t0) * 1000
        print(f"  ✅ {name}: {r.status_code} ({ms:.0f}ms)")
    except Exception as e:
        print(f"  ❌ {name}: {e}")
```

Check internal LBs from within the cluster:
```
RunKubectlReadCommand: kubectl run -i --rm lb-check --image=curlimages/curl --restart=Never -- sh -c "echo 'pricing:'; curl -s -w '%{http_code}\n' http://10.0.12.62/health -o /dev/null; echo 'inventory:'; curl -s -w '%{http_code}\n' http://10.0.12.63/health -o /dev/null; echo 'shipping:'; curl -s -w '%{http_code}\n' http://10.0.12.64/health -o /dev/null"
```

### Step 5: Check backing services

```
RunAzCliReadCommands: az postgres flexible-server show -n pg-orders-r6gb4a3yeuz6y -g rg-order-processing-app --query "{state:state, version:version, sku:sku.name}" -o json
```

```
RunAzCliReadCommands: az servicebus queue show -n orders-new --namespace-name sb-orders-r6gb4a3yeuz6y -g rg-order-processing-app --query "{active:messageCount, deadLetter:countDetails.deadLetterMessageCount}" -o json
```

```
RunAzCliReadCommands: az vm show -g rg-order-processing-app -n vm-orders-fulfill -d --query "{powerState:powerState, privateIp:privateIps}" -o json
```

```
ExecutePythonCode:
import requests
try:
    r = requests.get("https://app-orders-web-r6gb4a3yeuz6y.azurewebsites.net/health", timeout=15)
    print(f"Web App: {r.status_code} — {r.json()}")
except Exception as e:
    print(f"Web App: FAIL — {e}")
```

### Step 6: Check API warmup status

The API uses `--preload` and eager warmup of Cosmos/PG/SB clients. Verify warmup completed:

```
RunKubectlReadCommand: kubectl logs deployment/orders-api --tail=10 | grep -i "warmup\|Booting\|ready"
```

Expected output should show:
- `Warmup: Cosmos client ready`
- `Warmup: PG connection ready`
- `Warmup: SB sender ready`
- `Booting worker with pid`

### Step 7: Quick smoke test (place one order)

```
ExecutePythonCode:
import requests, time

API = "http://172.168.38.203"
print("── Smoke Test: Place Order ──")
t0 = time.time()
try:
    order = requests.post(f"{API}/api/orders", json={
        "customerId": "deploy-validation",
        "region": "US",
        "items": [{"productId": "prod-test-synthetic", "name": "Synthetic Test Item", "price": 0.01, "quantity": 1}]
    }, timeout=30).json()

    if 'orderId' not in order:
        print(f"  ❌ Order creation failed: {order}")
    else:
        oid = order['orderId']
        print(f"  Order placed: {oid[:8]}... ({(time.time()-t0)*1000:.0f}ms)")

        # Wait for completion
        for i in range(20):
            time.sleep(1)
            try:
                status = requests.get(f"{API}/api/orders/{oid}", timeout=10).json().get('status')
                if status == 'completed':
                    total = (time.time() - t0) * 1000
                    print(f"  ✅ Completed in {total/1000:.1f}s")
                    break
            except:
                pass
        else:
            print(f"  ❌ Order did not complete within 20s (last status: {status})")
except Exception as e:
    print(f"  ❌ Order placement failed: {e}")
```

### Step 8: Generate validation report

```
╔══════════════════════════════════════════════════════╗
║  Zava Sports Store — Deployment Validation Report    ║
╠══════════════════════════════════════════════════════╣

  Component              Status    Details
  ─────────              ──────    ───────
  AKS Deployments        ✅/❌    5/5 healthy, all replicas ready
  Pod Health             ✅/❌    9 pods, 0 restarts, no errors
  ACR Image Sync         ✅/❌    All pods running :latest
  Public API (LB)        ✅/❌    200 OK, <response_time>ms
  Internal LBs           ✅/❌    pricing/inventory/shipping responding
  PostgreSQL             ✅/❌    Ready, <active_connections> connections
  Service Bus            ✅/❌    <active_msgs> active, <dl_msgs> dead-letter
  VM Fulfillment         ✅/❌    Running, service healthy on :8080
  Web Frontend           ✅/❌    200 OK
  API Warmup             ✅/❌    Cosmos/PG/SB pre-initialized
  Smoke Test             ✅/❌    Order completed in <time>s

  VERDICT: ✅ DEPLOYMENT HEALTHY / ❌ ISSUES FOUND
  
╚══════════════════════════════════════════════════════╝
```
