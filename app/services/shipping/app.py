"""Shipping Service — AKS microservice.
Calculates shipping cost, delivery estimate, and generates tracking numbers.
"""
import uuid
import hashlib
from datetime import datetime, timedelta, timezone
from flask import Flask, jsonify, request

app = Flask(__name__)

SHIPPING_RATES = {
    "standard": {"cost": 5.99, "days": 5},
    "express": {"cost": 12.99, "days": 2},
    "overnight": {"cost": 24.99, "days": 1},
}

WAREHOUSES = ["centralus-wh-01", "eastus-wh-02", "westus-wh-03"]

@app.route("/health")
def health():
    return jsonify({"status": "ok", "service": "shipping-svc"})

@app.route("/ship/<order_id>", methods=["POST"])
def create_shipment(order_id):
    """Create a shipment for an order — generates tracking number and estimate."""
    data = request.json or {}
    method = data.get("method", "standard")
    rate = SHIPPING_RATES.get(method, SHIPPING_RATES["standard"])

    tracking = f"TRK-{uuid.uuid4().hex[:12].upper()}"
    warehouse = WAREHOUSES[hash(order_id) % len(WAREHOUSES)]
    ship_date = datetime.now(timezone.utc)
    delivery_date = ship_date + timedelta(days=rate["days"])

    return jsonify({
        "orderId": order_id,
        "trackingNumber": tracking,
        "shippingMethod": method,
        "shippingCost": rate["cost"],
        "warehouse": warehouse,
        "shipDate": ship_date.isoformat(),
        "estimatedDelivery": delivery_date.isoformat(),
        "carrier": "Azure Express Logistics"
    })

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5003)
