import os, json, logging, uuid
from datetime import datetime, timezone
import azure.functions as func
from azure.identity import DefaultAzureCredential
from azure.keyvault.secrets import SecretClient
from azure.storage.blob import BlobServiceClient
from azure.eventhub import EventHubProducerClient, EventData
import psycopg2

app = func.FunctionApp()

KV_NAME = os.environ.get("KEY_VAULT_NAME", "")
_kv_client = None
_secret_cache = {}

def _get_kv_client():
    global _kv_client
    if _kv_client is None and KV_NAME:
        try:
            cred = DefaultAzureCredential(managed_identity_client_id=os.environ.get("AZURE_CLIENT_ID"))
            _kv_client = SecretClient(vault_url=f"https://{KV_NAME}.vault.azure.net", credential=cred)
        except Exception as e:
            logging.warning(f"Key Vault init failed: {e}")
    return _kv_client

def get_secret(name):
    if name in _secret_cache:
        return _secret_cache[name]
    client = _get_kv_client()
    if client:
        try:
            val = client.get_secret(name).value
            _secret_cache[name] = val
            return val
        except Exception as e:
            logging.warning(f"Secret {name} fetch failed: {e}")
    return os.environ.get(name.upper().replace("-", "_"), "")

@app.service_bus_queue_trigger(arg_name="msg", queue_name="orders-new", connection="SB_CONNECTION_STRING")
def process_order(msg: func.ServiceBusMessage):
    """Process an order: update status, generate receipt, publish event."""
    body = msg.get_body().decode("utf-8")
    order = json.loads(body)
    order_id = order.get("orderId", "unknown")

    logging.info(f"Processing order {order_id}")

    try:
        # 1. Update order status in PostgreSQL
        conn_str = get_secret("postgres-connection-string")
        if not conn_str:
            raise ConnectionError("PostgreSQL connection string not available")
        conn = psycopg2.connect(conn_str, connect_timeout=10)
        conn.autocommit = True
        with conn.cursor() as cur:
            cur.execute("UPDATE orders SET status = 'completed', completed_at = %s WHERE id = %s",
                       (datetime.now(timezone.utc), order_id))
        conn.close()
        logging.info(f"Order {order_id} status updated to completed")

        # 2. Generate receipt and save to blob storage
        receipt = {
            "receiptId": str(uuid.uuid4()),
            "orderId": order_id,
            "customerId": order.get("customerId"),
            "items": order.get("items", []),
            "total": order.get("total", 0),
            "processedAt": datetime.now(timezone.utc).isoformat(),
            "status": "completed"
        }

        storage_account = os.environ.get("STORAGE_ACCOUNT_NAME", "")
        if storage_account:
            cred = DefaultAzureCredential(managed_identity_client_id=os.environ.get("AZURE_CLIENT_ID"))
            blob_client = BlobServiceClient(account_url=f"https://{storage_account}.blob.core.windows.net", credential=cred)
            container = blob_client.get_container_client("order-receipts")
            try:
                container.create_container()
            except Exception:
                pass
            blob_name = f"{order_id}.json"
            container.upload_blob(blob_name, json.dumps(receipt, indent=2), overwrite=True)
            logging.info(f"Receipt saved: order-receipts/{blob_name}")

        # 3. Publish event to Event Hub
        eh_namespace = os.environ.get("EH_NAMESPACE", "")
        if eh_namespace:
            cred = DefaultAzureCredential(managed_identity_client_id=os.environ.get("AZURE_CLIENT_ID"))
            producer = EventHubProducerClient(fully_qualified_namespace=f"{eh_namespace}.servicebus.windows.net", eventhub_name="order-events", credential=cred)
            with producer:
                batch = producer.create_batch()
                batch.add(EventData(json.dumps({
                    "eventType": "OrderCompleted",
                    "orderId": order_id,
                    "total": order.get("total", 0),
                    "timestamp": datetime.now(timezone.utc).isoformat()
                })))
                producer.send_batch(batch)
            logging.info(f"Event published for order {order_id}")

    except Exception as e:
        logging.error(f"Failed to process order {order_id}: {e}")
        raise
