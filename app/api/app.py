import os, json, logging, uuid
from datetime import datetime, timezone
from flask import Flask, request, jsonify
from azure.identity import DefaultAzureCredential
from azure.keyvault.secrets import SecretClient
import psycopg2
from azure.cosmos import CosmosClient
import redis
from azure.servicebus import ServiceBusClient, ServiceBusMessage

app = Flask(__name__)
logging.basicConfig(level=logging.INFO)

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
_redis_client = None
_sb_client = None

def get_pg():
    global _pg_conn
    if not _pg_conn or _pg_conn.closed:
        _pg_conn = psycopg2.connect(get_secret("postgres-connection-string"))
        _pg_conn.autocommit = True
    return _pg_conn

def get_cosmos():
    global _cosmos_client
    if not _cosmos_client:
        try:
            conn_str = get_secret("cosmos-connection-string")
            _cosmos_client = CosmosClient.from_connection_string(conn_str)
        except Exception:
            # Fallback to AAD auth (serverless Cosmos disables key-based auth)
            endpoint = os.environ.get("COSMOS_ENDPOINT", "")
            if not endpoint:
                endpoint = f"https://cosmos-orders-{os.environ.get('SUFFIX', 'unknown')}.documents.azure.com:443/"
            credential = DefaultAzureCredential(managed_identity_client_id=os.environ.get("AZURE_CLIENT_ID"))
            _cosmos_client = CosmosClient(endpoint, credential=credential)
    return _cosmos_client

def get_redis():
    global _redis_client
    if not _redis_client:
        conn_str = get_secret("redis-connection-string")
        parts = dict(p.split("=", 1) for p in conn_str.split(",") if "=" in p)
        host = conn_str.split(",")[0].split(":")[0]
        _redis_client = redis.Redis(host=host, port=6380, password=parts.get("password", ""), ssl=True)
    return _redis_client

def get_sb():
    global _sb_client
    if not _sb_client:
        _sb_client = ServiceBusClient.from_connection_string(get_secret("sb-connection-string"))
    return _sb_client

# --- AKS microservice calls ---
AKS_PRICING_URL = os.environ.get("AKS_PRICING_URL", "http://localhost:5001")
AKS_INVENTORY_URL = os.environ.get("AKS_INVENTORY_URL", "http://localhost:5002")
AKS_RECOMMENDATION_URL = os.environ.get("AKS_RECOMMENDATION_URL", "http://localhost:5003")

def call_aks_service(url, path, default=None):
    import requests as req
    try:
        resp = req.get(f"{url}{path}", timeout=5)
        return resp.json() if resp.status_code == 200 else default
    except Exception as e:
        logging.warning(f"AKS service call failed: {url}{path} — {e}")
        return default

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
            {"id": "prod-001", "name": "Azure VM Scale Set Guide", "category": "Books", "basePrice": 49.99, "categoryId": "cat-books"},
            {"id": "prod-002", "name": "Kubernetes Cookbook", "category": "Books", "basePrice": 39.99, "categoryId": "cat-books"},
            {"id": "prod-003", "name": "Cloud Architecture Patterns", "category": "Books", "basePrice": 54.99, "categoryId": "cat-books"},
            {"id": "prod-004", "name": "DevOps Handbook", "category": "Books", "basePrice": 44.99, "categoryId": "cat-books"},
            {"id": "prod-005", "name": "Site Reliability Engineering", "category": "Books", "basePrice": 59.99, "categoryId": "cat-books"},
            {"id": "prod-006", "name": "Azure Certification Voucher", "category": "Training", "basePrice": 165.00, "categoryId": "cat-training"},
            {"id": "prod-007", "name": "K8s Training Workshop", "category": "Training", "basePrice": 2500.00, "categoryId": "cat-training"},
            {"id": "prod-008", "name": "Cloud Migration Assessment", "category": "Services", "basePrice": 5000.00, "categoryId": "cat-services"},
            {"id": "prod-009", "name": "Well-Architected Review", "category": "Services", "basePrice": 3500.00, "categoryId": "cat-services"},
            {"id": "prod-010", "name": "SRE Agent Setup Package", "category": "Services", "basePrice": 7500.00, "categoryId": "cat-services"},
        ]
        for p in products:
            products_c.upsert_item(p)
        cats_c = db.get_container_client("categories")
        for cat in [
            {"id": "cat-books", "categoryId": "cat-books", "name": "Books"},
            {"id": "cat-training", "categoryId": "cat-training", "name": "Training"},
            {"id": "cat-services", "categoryId": "cat-services", "name": "Services"},
        ]:
            cats_c.upsert_item(cat)
        results["cosmos"] = f"OK — {len(products)} products, 3 categories"
    except Exception as e:
        results["cosmos"] = f"ERROR: {e}"

    return jsonify(results)

@app.route("/api/products", methods=["GET"])
def get_products():
    """Get products from Redis cache or Cosmos DB."""
    r = get_redis()
    cached = r.get("products:all")
    if cached:
        return jsonify({"source": "cache", "products": json.loads(cached)})

    db = get_cosmos().get_database_client("catalog")
    container = db.get_container_client("products")
    products = list(container.read_all_items())
    for p in products:
        p.pop("_rid", None); p.pop("_self", None); p.pop("_etag", None); p.pop("_attachments", None); p.pop("_ts", None)

    r.setex("products:all", 300, json.dumps(products))
    return jsonify({"source": "cosmos", "products": products})

@app.route("/api/products/<product_id>", methods=["GET"])
def get_product(product_id):
    """Get single product with pricing from AKS and recommendations."""
    db = get_cosmos().get_database_client("catalog")
    container = db.get_container_client("products")
    try:
        product = container.read_item(item=product_id, partition_key=product_id)
        for k in ["_rid", "_self", "_etag", "_attachments", "_ts"]:
            product.pop(k, None)
    except Exception:
        return jsonify({"error": "Product not found"}), 404

    pricing = call_aks_service(AKS_PRICING_URL, f"/price/{product_id}", {"price": product.get("basePrice", 0)})
    recommendations = call_aks_service(AKS_RECOMMENDATION_URL, f"/recommend/{product_id}", {"recommendations": []})

    product["currentPrice"] = pricing.get("price", product.get("basePrice", 0))
    product["recommendations"] = recommendations.get("recommendations", [])
    return jsonify(product)

@app.route("/api/orders", methods=["POST"])
def create_order():
    """Create an order: write to PostgreSQL + send to Service Bus."""
    data = request.json or {}
    order_id = str(uuid.uuid4())
    customer_id = data.get("customerId", "guest")
    items = data.get("items", [])
    total = sum(item.get("price", 0) * item.get("quantity", 1) for item in items)

    # Check inventory via AKS
    for item in items:
        inv = call_aks_service(AKS_INVENTORY_URL, f"/stock/{item.get('productId', '')}", {"available": True})
        if not inv.get("available", True):
            return jsonify({"error": f"Product {item.get('productId')} out of stock"}), 400

    # Write to PostgreSQL
    conn = get_pg()
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO orders (id, customer_id, items, total, status, created_at) VALUES (%s, %s, %s, %s, %s, %s)",
            (order_id, customer_id, json.dumps(items), total, "pending", datetime.now(timezone.utc))
        )

    # Send to Service Bus for async processing (non-blocking — order succeeds even if SB fails)
    try:
        sb = get_sb()
        with sb.get_queue_sender("orders-new") as sender:
            msg = ServiceBusMessage(json.dumps({
                "orderId": order_id, "customerId": customer_id,
                "items": items, "total": total
            }))
            sender.send_messages(msg)
        logging.info(f"Order {order_id} sent to Service Bus")
    except Exception as e:
        logging.warning(f"Service Bus send failed for order {order_id}: {e}")

    logging.info(f"Order {order_id} created — total: ${total:.2f}")
    return jsonify({"orderId": order_id, "status": "pending", "total": total}), 201

@app.route("/api/orders/<order_id>", methods=["GET"])
def get_order(order_id):
    """Get order status from PostgreSQL."""
    conn = get_pg()
    with conn.cursor() as cur:
        cur.execute("SELECT id, customer_id, items, total, status, created_at FROM orders WHERE id = %s", (order_id,))
        row = cur.fetchone()
        if not row:
            return jsonify({"error": "Order not found"}), 404
        return jsonify({
            "orderId": row[0], "customerId": row[1], "items": json.loads(row[2]),
            "total": float(row[3]), "status": row[4], "createdAt": row[5].isoformat()
        })

@app.route("/api/orders", methods=["GET"])
def list_orders():
    """List recent orders."""
    conn = get_pg()
    with conn.cursor() as cur:
        cur.execute("SELECT id, customer_id, total, status, created_at FROM orders ORDER BY created_at DESC LIMIT 20")
        rows = cur.fetchall()
        return jsonify([{
            "orderId": r[0], "customerId": r[1], "total": float(r[2]),
            "status": r[3], "createdAt": r[4].isoformat()
        } for r in rows])

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8000)
