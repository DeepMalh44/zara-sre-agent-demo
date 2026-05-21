import os, json, logging, uuid
from datetime import datetime, timezone
from flask import Flask, request, jsonify
from azure.identity import DefaultAzureCredential
from azure.keyvault.secrets import SecretClient
import psycopg2
from azure.cosmos import CosmosClient
from azure.servicebus import ServiceBusClient, ServiceBusMessage
import requests as http_req
from flask_cors import CORS

app = Flask(__name__)
CORS(app)
logging.basicConfig(level=logging.INFO)
logging.getLogger("azure.servicebus._pyamqp").setLevel(logging.WARNING)

# --- Config from Key Vault (lazy init) ---
KV_NAME = os.environ.get("KEY_VAULT_NAME", "")
_kv_client = None
_secret_cache = {}

def _get_kv_client():
    global _kv_client
    if _kv_client is None and KV_NAME:
        try:
            credential = DefaultAzureCredential(managed_identity_client_id=os.environ.get("AZURE_CLIENT_ID"))
            _kv_client = SecretClient(vault_url=f"https://{KV_NAME}.vault.azure.net", credential=credential)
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

# --- Lazy connections ---
_pg_conn = None
_cosmos_client = None
_sb_client = None

def get_pg():
    global _pg_conn
    if not _pg_conn or _pg_conn.closed:
        conn_str = get_secret("postgres-connection-string")
        if not conn_str:
            raise ConnectionError("PostgreSQL connection string not available")
        _pg_conn = psycopg2.connect(conn_str, connect_timeout=10)
        _pg_conn.autocommit = True
    return _pg_conn

def get_cosmos():
    global _cosmos_client
    if not _cosmos_client:
        endpoint = os.environ.get("COSMOS_ENDPOINT", "")
        if not endpoint:
            endpoint = f"https://cosmos-orders-{os.environ.get('SUFFIX', 'unknown')}.documents.azure.com:443/"
        credential = DefaultAzureCredential(managed_identity_client_id=os.environ.get("AZURE_CLIENT_ID"))
        _cosmos_client = CosmosClient(endpoint, credential=credential)
    return _cosmos_client

def get_sb():
    global _sb_client
    if not _sb_client:
        namespace = os.environ.get("SB_NAMESPACE", "")
        if namespace:
            credential = DefaultAzureCredential(managed_identity_client_id=os.environ.get("AZURE_CLIENT_ID"))
            _sb_client = ServiceBusClient(fully_qualified_namespace=f"{namespace}.servicebus.windows.net", credential=credential)
    return _sb_client

_sb_sender = None

def get_sb_sender():
    global _sb_sender
    if not _sb_sender:
        sb = get_sb()
        if sb:
            _sb_sender = sb.get_queue_sender("orders-new")
    return _sb_sender

# --- AKS microservice calls (REQUIRED — no fallback) ---
AKS_PRICING_URL = os.environ.get("AKS_PRICING_URL", "http://pricing-svc.default.svc.cluster.local")
AKS_INVENTORY_URL = os.environ.get("AKS_INVENTORY_URL", "http://inventory-svc.default.svc.cluster.local")

def call_aks_service(url, path, params=None):
    """Call AKS microservice. Raises on failure — these are REQUIRED services."""
    resp = http_req.get(f"{url}{path}", params=params, timeout=10)
    resp.raise_for_status()
    return resp.json()

# ============================================================
# ROUTES
# ============================================================

@app.route("/health")
def health():
    return jsonify({"status": "ok", "timestamp": datetime.now(timezone.utc).isoformat()})

@app.route("/api/seed", methods=["POST"])
def seed_data():
    """Seed PostgreSQL customers + Cosmos DB products. Call once after deployment."""
    results = {}
    # Seed PostgreSQL
    try:
        conn = get_pg()
        with conn.cursor() as cur:
            cur.execute("""
                CREATE TABLE IF NOT EXISTS customers (
                    id VARCHAR(50) PRIMARY KEY, name VARCHAR(200) NOT NULL,
                    email VARCHAR(200) NOT NULL, created_at TIMESTAMPTZ DEFAULT NOW()
                );
                CREATE TABLE IF NOT EXISTS orders (
                    id VARCHAR(50) PRIMARY KEY, customer_id VARCHAR(50),
                    items JSONB NOT NULL, total DECIMAL(10,2) NOT NULL,
                    status VARCHAR(20) DEFAULT 'pending',
                    created_at TIMESTAMPTZ DEFAULT NOW(), completed_at TIMESTAMPTZ
                );
            """)
            customers = [
                ("cust-001", "Contoso Ltd", "orders@contoso.com"),
                ("cust-002", "Fabrikam Inc", "purchasing@fabrikam.com"),
                ("cust-003", "Northwind Traders", "supply@northwind.com"),
                ("cust-004", "Adventure Works", "ops@adventureworks.com"),
                ("cust-005", "Tailspin Toys", "orders@tailspin.com"),
            ]
            for c in customers:
                cur.execute("INSERT INTO customers (id, name, email) VALUES (%s,%s,%s) ON CONFLICT (id) DO NOTHING", c)
        results["postgres"] = f"OK — {len(customers)} customers"
    except Exception as e:
        results["postgres"] = f"ERROR: {e}"

    # Seed Cosmos DB
    try:
        db = get_cosmos().get_database_client("catalog")
        products_c = db.get_container_client("products")
        products = [
            {"id": "prod-001", "name": "Nike Air Zoom Pegasus 41", "category": "Footwear", "basePrice": 129.99, "categoryId": "cat-footwear"},
            {"id": "prod-002", "name": "Under Armour Curry 12 Basketball Shoes", "category": "Footwear", "basePrice": 159.99, "categoryId": "cat-footwear"},
            {"id": "prod-003", "name": "adidas Ultraboost Light Running Shoes", "category": "Footwear", "basePrice": 189.99, "categoryId": "cat-footwear"},
            {"id": "prod-004", "name": "Callaway Rogue ST Max Driver", "category": "Golf", "basePrice": 349.99, "categoryId": "cat-golf"},
            {"id": "prod-005", "name": "TaylorMade TP5x Golf Balls (Dozen)", "category": "Golf", "basePrice": 54.99, "categoryId": "cat-golf"},
            {"id": "prod-006", "name": "YETI Hopper M15 Soft Cooler", "category": "Outdoors", "basePrice": 249.99, "categoryId": "cat-outdoors"},
            {"id": "prod-007", "name": "The North Face Thermoball Eco Jacket", "category": "Outdoors", "basePrice": 199.99, "categoryId": "cat-outdoors"},
            {"id": "prod-008", "name": "Wilson NCAA Official Game Basketball", "category": "Team Sports", "basePrice": 79.99, "categoryId": "cat-team"},
            {"id": "prod-009", "name": "Bauer Vapor X3 Ice Hockey Skates", "category": "Team Sports", "basePrice": 299.99, "categoryId": "cat-team"},
            {"id": "prod-010", "name": "Bowflex SelectTech 552 Dumbbells (Pair)", "category": "Fitness", "basePrice": 429.99, "categoryId": "cat-fitness"},
            {"id": "prod-011", "name": "Garmin Forerunner 265 GPS Watch", "category": "Fitness", "basePrice": 349.99, "categoryId": "cat-fitness"},
            {"id": "prod-012", "name": "Columbia PFG Bahama II Fishing Shirt", "category": "Outdoors", "basePrice": 44.99, "categoryId": "cat-outdoors"},
            {"id": "prod-test-synthetic", "name": "Synthetic Test Item", "category": "Internal", "basePrice": 0.01, "categoryId": "cat-internal"},
        ]
        for p in products:
            products_c.upsert_item(p)
        cats_c = db.get_container_client("categories")
        for cat in [
            {"id": "cat-footwear", "categoryId": "cat-footwear", "name": "Footwear"},
            {"id": "cat-golf", "categoryId": "cat-golf", "name": "Golf"},
            {"id": "cat-outdoors", "categoryId": "cat-outdoors", "name": "Outdoors"},
            {"id": "cat-team", "categoryId": "cat-team", "name": "Team Sports"},
            {"id": "cat-fitness", "categoryId": "cat-fitness", "name": "Fitness"},
        ]:
            cats_c.upsert_item(cat)
        results["cosmos"] = f"OK — {len(products)} products, 3 categories"
    except Exception as e:
        results["cosmos"] = f"ERROR: {e}"

    return jsonify(results)

@app.route("/api/products", methods=["GET"])
def get_products():
    """Get products from Cosmos DB."""
    try:
        db = get_cosmos().get_database_client("catalog")
        container = db.get_container_client("products")
        products = list(container.read_all_items())
        for p in products:
            p.pop("_rid", None); p.pop("_self", None); p.pop("_etag", None); p.pop("_attachments", None); p.pop("_ts", None)
        products = [p for p in products if p.get("category") != "Internal"]
        return jsonify({"source": "cosmos", "products": products})
    except Exception as e:
        logging.error(f"Products failed: {e}")
        return jsonify({"error": str(e)}), 500

@app.route("/api/products/<product_id>", methods=["GET"])
def get_product(product_id):
    """Get single product with live pricing from AKS."""
    try:
        db = get_cosmos().get_database_client("catalog")
        container = db.get_container_client("products")
        product = container.read_item(item=product_id, partition_key=product_id)
        for k in ["_rid", "_self", "_etag", "_attachments", "_ts"]:
            product.pop(k, None)
    except Exception as e:
        logging.warning(f"Failed to get product {product_id}: {e}")
        return jsonify({"error": "Product not found"}), 404

    # Get live pricing from AKS (REQUIRED)
    try:
        pricing = call_aks_service(AKS_PRICING_URL, f"/price/{product_id}",
                                   params={"base_price": product.get("basePrice", 0)})
        product["currentPrice"] = pricing.get("unitPrice", product.get("basePrice", 0))
        product["discount"] = pricing.get("discount", "0%")
        product["tax"] = pricing.get("tax", 0)
    except Exception as e:
        logging.error(f"Pricing service unavailable: {e}")
        return jsonify({"error": "Pricing service unavailable — cannot display product price"}), 503

    return jsonify(product)

@app.route("/api/orders", methods=["POST"])
def create_order():
    """Create an order: price check → stock reserve → write to DB → queue for processing."""
    data = request.json or {}
    order_id = str(uuid.uuid4())
    customer_id = data.get("customerId", "guest")
    items = data.get("items", [])
    region = data.get("region", "US")

    # Step 1: Get live pricing from AKS (REQUIRED)
    priced_items = []
    total = 0
    for item in items:
        try:
            pricing = call_aks_service(AKS_PRICING_URL, f"/price/{item.get('productId', '')}",
                                       params={"base_price": item.get("price", 0),
                                               "quantity": item.get("quantity", 1),
                                               "region": region})
            item_total = pricing.get("totalPrice", item.get("price", 0) * item.get("quantity", 1))
            priced_items.append({**item, "finalPrice": pricing.get("unitPrice", item.get("price", 0)),
                                 "discount": pricing.get("discount", "0%"), "tax": pricing.get("tax", 0)})
            total += item_total
        except Exception as e:
            logging.error(f"Pricing service failed for {item.get('productId')}: {e}")
            return jsonify({"error": f"Pricing service unavailable — cannot process order"}), 503

    # Step 2: Reserve inventory via AKS (REQUIRED)
    for item in items:
        try:
            stock = call_aks_service(AKS_INVENTORY_URL, f"/stock/{item.get('productId', '')}")
            if not stock.get("available", False):
                return jsonify({"error": f"Product {item.get('productId')} is out of stock"}), 400
        except Exception as e:
            logging.error(f"Inventory service failed for {item.get('productId')}: {e}")
            return jsonify({"error": "Inventory service unavailable — cannot verify stock"}), 503

    # Step 3: Write to PostgreSQL (status: created)
    try:
        conn = get_pg()
        with conn.cursor() as cur:
            cur.execute(
                "INSERT INTO orders (id, customer_id, items, total, status, created_at) VALUES (%s, %s, %s, %s, %s, %s)",
                (order_id, customer_id, json.dumps(priced_items), round(total, 2), "created", datetime.now(timezone.utc))
            )
    except Exception as e:
        logging.error(f"Failed to create order {order_id}: {e}")
        return jsonify({"error": "Database unavailable — please try again later"}), 503

    # Step 4: Send to Service Bus for async processing
    submitted = False
    try:
        sender = get_sb_sender()
        if sender:
            msg = ServiceBusMessage(json.dumps({
                "orderId": order_id, "customerId": customer_id,
                "items": priced_items, "total": round(total, 2)
            }))
            sender.send_messages(msg)
            # Update status to submitted
            conn = get_pg()
            with conn.cursor() as cur:
                cur.execute("UPDATE orders SET status = 'submitted' WHERE id = %s", (order_id,))
            submitted = True
            logging.info(f"Order {order_id} submitted to Service Bus")
    except Exception as e:
        logging.warning(f"Service Bus send failed for order {order_id}: {e}")

    logging.info(f"Order {order_id} created — total: ${total:.2f}")
    return jsonify({"orderId": order_id, "status": "submitted" if submitted else "created",
                    "total": round(total, 2), "items": priced_items}), 201

@app.route("/api/orders/<order_id>", methods=["GET"])
def get_order(order_id):
    """Get order status from PostgreSQL."""
    try:
        conn = get_pg()
        with conn.cursor() as cur:
            cur.execute("SELECT id, customer_id, items, total, status, created_at FROM orders WHERE id = %s", (order_id,))
            row = cur.fetchone()
            if not row:
                return jsonify({"error": "Order not found"}), 404
            items = row[2] if isinstance(row[2], (list, dict)) else json.loads(row[2])
            return jsonify({
                "orderId": row[0], "customerId": row[1], "items": items,
                "total": float(row[3]), "status": row[4], "createdAt": row[5].isoformat()
            })
    except Exception as e:
        logging.error(f"Failed to get order {order_id}: {e}")
        return jsonify({"error": "Database unavailable"}), 503

@app.route("/api/orders", methods=["GET"])
def list_orders():
    """List recent orders."""
    try:
        conn = get_pg()
        with conn.cursor() as cur:
            cur.execute("SELECT id, customer_id, total, status, created_at FROM orders ORDER BY created_at DESC LIMIT 20")
            rows = cur.fetchall()
            return jsonify([{
                "orderId": r[0], "customerId": r[1], "total": float(r[2]),
                "status": r[3], "createdAt": r[4].isoformat()
            } for r in rows])
    except Exception as e:
        logging.error(f"Failed to list orders: {e}")
        return jsonify({"error": "Database unavailable"}), 503

# --- Eager warmup: initialize all clients at import time (before gunicorn forks) ---
def _warmup():
    """Pre-initialize Azure SDK clients so first request is fast."""
    try:
        get_cosmos()
        logging.info("Warmup: Cosmos client ready")
    except Exception as e:
        logging.warning(f"Warmup: Cosmos failed (will retry on demand): {e}")
    try:
        get_pg()
        logging.info("Warmup: PG connection ready")
    except Exception as e:
        logging.warning(f"Warmup: PG failed (will retry on demand): {e}")
    try:
        get_sb_sender()
        logging.info("Warmup: SB sender ready")
    except Exception as e:
        logging.warning(f"Warmup: SB failed (will retry on demand): {e}")

_warmup()

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8000)
