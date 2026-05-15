# Deployment Lessons Learned

Hard-won lessons from deploying the Order Processing App. If you hit an issue, check here first.

---

## 1. Azure Policy — `disableLocalAuth: true`

**Problem**: Azure Policy in this subscription enforces `disableLocalAuth: true` on:
- Storage Accounts (`allowSharedKeyAccess = false`)
- Service Bus Namespaces
- Event Hub Namespaces

This means **connection strings don't work** for these services. Any code that calls `from_connection_string()` will fail with `KeyBasedAuthenticationNotPermitted`.

**Solution**: Use identity-based auth (Managed Identity + `DefaultAzureCredential`) for all three. In Bicep, deploy a User-Assigned Managed Identity and assign RBAC roles.

---

## 2. Function App Python Deployment — Oryx Remote Build

**Problem**: `func azure functionapp publish` deploys a zip but does NOT install Python packages. The `.python_packages` directory gets wiped, and the function silently fails to load.

**Root Cause**: Standard zip deploy skips `pip install`. The function appears deployed but has zero loaded functions.

**Solution**: Deploy via Kudu zipdeploy API with the `SCM_DO_BUILD_DURING_DEPLOYMENT=true` header. This triggers Oryx remote build, which runs `pip install -r requirements.txt` on the server.

```powershell
$headers = @{
    Authorization = "Basic $base64"
    "Content-Type" = "application/zip"
    "SCM_DO_BUILD_DURING_DEPLOYMENT" = "true"
}
Invoke-RestMethod "https://$funcApp.scm.azurewebsites.net/api/zipdeploy?isAsync=false" `
    -Method Post -Headers $headers -Body $zipBytes -TimeoutSec 600
```

**How to verify**: After deploy, check `az functionapp function list -n $func -g $rg`. If it returns empty, the build didn't run.

---

## 3. Service Bus Trigger — Identity-Based Auth Pattern

**Problem**: The SB trigger binding expects either a connection string or a set of identity-based settings. The typical `connection` parameter in `host.json` won't work with `DefaultAzureCredential`.

**Solution**: Use the triple-underscore (`__`) pattern in app settings:

| Setting | Value |
|---------|-------|
| `SB_CONNECTION_STRING__fullyQualifiedNamespace` | `sb-orders-{suffix}.servicebus.windows.net` |
| `SB_CONNECTION_STRING__credential` | `managedidentity` |
| `SB_CONNECTION_STRING__clientId` | `{managed-identity-client-id}` |

In `function_app.py`, reference it as:
```python
@app.service_bus_queue_trigger(arg_name="msg", queue_name="orders-new", connection="SB_CONNECTION_STRING")
```

The runtime combines `SB_CONNECTION_STRING__*` settings into a credential object.

---

## 4. Storage Blob — Identity Auth vs Connection Strings

**Problem**: With `allowSharedKeyAccess = false`, `BlobServiceClient.from_connection_string()` fails.

**Solution**: Use account URL + `DefaultAzureCredential`:
```python
from azure.identity import DefaultAzureCredential
from azure.storage.blob import BlobServiceClient

credential = DefaultAzureCredential(managed_identity_client_id=client_id)
blob_client = BlobServiceClient(f"https://{account}.blob.core.windows.net", credential=credential)
```

**Required RBAC**: `Storage Blob Data Owner` (or `Contributor` for read/write, `Owner` for ACL management).

---

## 5. psycopg2 JSONB Auto-Deserialization

**Problem**: `GET /api/orders/{id}` returns HTTP 500. The code calls `json.loads(row[2])` on the items column, but psycopg2 auto-deserializes PostgreSQL `JSONB` columns to Python `dict`/`list`. Calling `json.loads()` on an already-deserialized object throws `TypeError`.

**Solution**: Check the type before parsing:
```python
items = row[2] if isinstance(row[2], (list, dict)) else json.loads(row[2])
```

---

## 6. RBAC Propagation Delays

**Problem**: After assigning RBAC roles, calls fail with `AuthorizationPermissionMismatch` for up to 5 minutes.

**Solution**: Wait 2-3 minutes after role assignments before testing. In automation, add a retry loop with exponential backoff. Don't panic if the first attempt fails.

---

## 7. VNETFailure Cycling

**Problem**: Function App container repeatedly starts and stops every ~20 seconds, showing a stale `VNETFailure` error in the portal.

**Root Cause**: Container orchestration issue during transition between deployments.

**Solution**: Wait 5 minutes. If it persists, restart the function app:
```powershell
az functionapp restart -n func-orders-{suffix} -g rg-order-processing-app
```

---

## 8. Dead Letter Queue Messages

**Problem**: Dead letter messages accumulate during initial setup when the function fails to process orders (missing packages, wrong auth config).

**What They Mean**: Each DL message is an order that was attempted 10 times and failed. They represent orders that will never be processed.

**Solution**: Don't worry about pre-existing DL messages. After fixing the function, all NEW messages process successfully. To verify, check that `activeMessageCount = 0` and `deadLetterMessageCount` is not increasing.

**To manually reprocess**: Service Bus Explorer → Dead Letter tab → Receive → re-send to main queue.

---

## 9. Event Hub Identity Auth

Same `disableLocalAuth` policy applies. Use `DefaultAzureCredential` with the `Azure Event Hubs Data Sender` role:
```python
from azure.eventhub import EventHubProducerClient
from azure.identity import DefaultAzureCredential

credential = DefaultAzureCredential(managed_identity_client_id=client_id)
producer = EventHubProducerClient(
    fully_qualified_namespace=f"{eh_namespace}.servicebus.windows.net",
    eventhub_name="order-events",
    credential=credential
)
```

---

## 10. Cosmos DB — Local Auth Disabled

**Problem**: Cosmos DB also has `disableLocalAuth: true` (same policy pattern). `CosmosClient` with connection string containing an account key will fail.

**Solution**: Use AAD auth:
```python
from azure.cosmos import CosmosClient
from azure.identity import DefaultAzureCredential

credential = DefaultAzureCredential(managed_identity_client_id=client_id)
client = CosmosClient(url=cosmos_endpoint, credential=credential)
```

---

## Quick Reference: Identity Auth Patterns

| Service | Setting Pattern | RBAC Role |
|---------|----------------|-----------|
| Service Bus (trigger) | `SB_CONNECTION_STRING__fullyQualifiedNamespace` | SB Data Receiver + Sender |
| Storage (runtime) | `AzureWebJobsStorage__accountName` | Blob Data Owner + Queue Contributor |
| Storage (blob code) | `DefaultAzureCredential` in code | Blob Data Owner |
| Event Hub | `DefaultAzureCredential` in code | EH Data Sender |
| Cosmos DB | `DefaultAzureCredential` in code | Cosmos DB Data Contributor |
| Key Vault | `DefaultAzureCredential` in code | Key Vault Secrets User |
