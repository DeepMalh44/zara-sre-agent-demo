"""Order Fulfillment Service — runs on VM.
Validates orders, allocates warehouse inventory, generates shipping labels.
This is the "legacy backend" that the modern cloud-native app depends on.
"""
import os, json, uuid, logging
from datetime import datetime, timezone
from flask import Flask, request, jsonify

app = Flask(__name__)
logging.basicConfig(level=logging.INFO)

# Simulated warehouse inventory
WAREHOUSE_STOCK = {}

@app.route("/health")
def health():
    return jsonify({"status": "ok", "service": "fulfillment-engine", "host": os.uname().nodename})

@app.route("/fulfill/<order_id>", methods=["POST"])
def fulfill_order(order_id):
    """Validate and fulfill an order — allocate from warehouse, generate label."""
    data = request.json or {}
    items = data.get("items", [])
    customer_id = data.get("customerId", "unknown")

    # Simulate warehouse allocation (always succeeds unless items empty)
    if not items:
        return jsonify({"error": "No items to fulfill"}), 400

    allocations = []
    for item in items:
        alloc_id = f"ALLOC-{uuid.uuid4().hex[:8].upper()}"
        allocations.append({
            "productId": item.get("productId", "unknown"),
            "quantity": item.get("quantity", 1),
            "allocationId": alloc_id,
            "bin": f"BIN-{hash(item.get('productId', '')) % 500:04d}",
            "aisle": f"A{hash(item.get('productId', '')) % 20 + 1}"
        })

    label_url = f"https://storage/labels/{order_id}.pdf"

    return jsonify({
        "orderId": order_id,
        "customerId": customer_id,
        "status": "fulfilled",
        "allocations": allocations,
        "labelUrl": label_url,
        "fulfilledAt": datetime.now(timezone.utc).isoformat(),
        "warehouse": "centralus-wh-01"
    })

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
