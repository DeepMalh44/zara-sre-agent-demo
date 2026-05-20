"""Order Processing Worker — Container App.
Polls Service Bus queue, processes orders through fulfillment pipeline.
Replaces the Function App for reliability.
"""
import os, json, logging, uuid, time
from datetime import datetime, timezone
from azure.identity import DefaultAzureCredential
from azure.servicebus import ServiceBusClient
from azure.storage.blob import BlobServiceClient
from azure.eventhub import EventHubProducerClient, EventData
import psycopg2
import requests as http_req

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
logger = logging.getLogger(__name__)
# Suppress noisy AMQP connection state logs
logging.getLogger("azure.servicebus._pyamqp").setLevel(logging.WARNING)
logging.getLogger("azure.eventhub._pyamqp").setLevel(logging.WARNING)
logging.getLogger("uamqp").setLevel(logging.WARNING)

# Config
MI_CLIENT_ID = os.environ.get("AZURE_CLIENT_ID", "")
SB_NAMESPACE = os.environ.get("SB_NAMESPACE", "")
PG_CONN_STR = os.environ.get("POSTGRES_CONNECTION_STRING", "")
STORAGE_ACCOUNT = os.environ.get("STORAGE_ACCOUNT_NAME", "")
EH_NAMESPACE = os.environ.get("EH_NAMESPACE", "")
FULFILL_URL = os.environ.get("FULFILL_URL", "http://10.0.8.4:8080")  # VM fulfillment service
SHIPPING_URL = os.environ.get("AKS_SHIPPING_URL", "http://shipping-svc.default.svc.cluster.local")

credential = DefaultAzureCredential(managed_identity_client_id=MI_CLIENT_ID) if MI_CLIENT_ID else DefaultAzureCredential()


def get_pg():
    conn = psycopg2.connect(PG_CONN_STR, connect_timeout=10)
    conn.autocommit = True
    return conn


def update_order_status(order_id, status):
    conn = get_pg()
    with conn.cursor() as cur:
        cur.execute("UPDATE orders SET status = %s, completed_at = %s WHERE id = %s",
                    (status, datetime.now(timezone.utc) if status == "completed" else None, order_id))
    conn.close()
    logger.info(f"Order {order_id} → {status}")


def process_order(order):
    order_id = order.get("orderId", "unknown")
    logger.info(f"Processing order {order_id}")

    # Step 1: Accept the order
    update_order_status(order_id, "accepted")
    time.sleep(1.5)  # realistic processing pause

    # Step 2: Call VM fulfillment service
    update_order_status(order_id, "fulfilling")
    try:
        resp = http_req.post(f"{FULFILL_URL}/fulfill/{order_id}",
                             json={"items": order.get("items", []), "customerId": order.get("customerId")},
                             timeout=30)
        resp.raise_for_status()
        fulfillment = resp.json()
        logger.info(f"Fulfillment OK: {fulfillment.get('labelUrl', 'no-label')}")
    except Exception as e:
        logger.error(f"Fulfillment failed for {order_id}: {e}")
        raise

    time.sleep(1.5)  # realistic processing pause

    # Step 3: Call AKS shipping service
    try:
        resp = http_req.post(f"{SHIPPING_URL}/ship/{order_id}",
                             json={"method": "standard"},
                             timeout=10)
        resp.raise_for_status()
        shipping = resp.json()
        tracking = shipping.get("trackingNumber", "N/A")
        update_order_status(order_id, "shipped")
        logger.info(f"Shipping OK: tracking={tracking}")
    except Exception as e:
        logger.error(f"Shipping service failed for {order_id}: {e}")
        raise

    time.sleep(1.5)  # realistic processing pause

    # Step 4: Save receipt to blob storage
    if STORAGE_ACCOUNT:
        try:
            blob_client = BlobServiceClient(
                account_url=f"https://{STORAGE_ACCOUNT}.blob.core.windows.net", credential=credential)
            container = blob_client.get_container_client("order-receipts")
            receipt = {
                "receiptId": str(uuid.uuid4()), "orderId": order_id,
                "customerId": order.get("customerId"), "items": order.get("items", []),
                "total": order.get("total", 0), "tracking": tracking,
                "processedAt": datetime.now(timezone.utc).isoformat(), "status": "completed"
            }
            container.upload_blob(f"{order_id}.json", json.dumps(receipt, indent=2), overwrite=True)
            logger.info(f"Receipt saved: order-receipts/{order_id}.json")
        except Exception as e:
            logger.warning(f"Receipt save failed (non-fatal): {e}")

    # Step 5: Publish event to Event Hub
    if EH_NAMESPACE:
        try:
            producer = EventHubProducerClient(
                fully_qualified_namespace=f"{EH_NAMESPACE}.servicebus.windows.net",
                eventhub_name="order-events", credential=credential,
                retry_total=0)  # fail fast — non-fatal step
            with producer:
                batch = producer.create_batch()
                batch.add(EventData(json.dumps({
                    "eventType": "OrderCompleted", "orderId": order_id,
                    "total": order.get("total", 0), "tracking": tracking,
                    "timestamp": datetime.now(timezone.utc).isoformat()
                })))
                producer.send_batch(batch)
            logger.info(f"Event published for {order_id}")
        except Exception as e:
            logger.warning(f"Event publish failed (non-fatal): {e}")

    # Step 6: Mark completed
    update_order_status(order_id, "completed")
    logger.info(f"Order {order_id} fully processed")


def main():
    logger.info(f"Worker starting — SB: {SB_NAMESPACE}, PG: {'set' if PG_CONN_STR else 'unset'}")

    sb_client = ServiceBusClient(
        fully_qualified_namespace=f"{SB_NAMESPACE}.servicebus.windows.net", credential=credential)

    logger.info("Listening on orders-new queue...")
    while True:
        try:
            with sb_client.get_queue_receiver("orders-new", max_wait_time=2) as receiver:
                while True:
                    messages = receiver.receive_messages(max_message_count=10, max_wait_time=2)
                    for msg in messages:
                        try:
                            body = str(msg)
                            order = json.loads(body)
                            process_order(order)
                            receiver.complete_message(msg)
                        except Exception as e:
                            logger.error(f"Failed to process message: {e}")
                            receiver.abandon_message(msg)
        except Exception as e:
            logger.error(f"SB receiver error: {e}")
            time.sleep(5)


if __name__ == "__main__":
    main()
