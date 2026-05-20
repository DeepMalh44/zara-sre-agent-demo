from flask import Flask, jsonify, request

app = Flask(__name__)

TAX_RATES = {"US": 0.08, "CA": 0.13, "UK": 0.20, "DE": 0.19, "default": 0.10}
PROMOTIONS = {
    "prod-001": 0.10,  # 10% off Nike Pegasus
    "prod-005": 0.15,  # 15% off golf balls
    "prod-010": 0.05,  # 5% off dumbbells
}

@app.route("/health")
def health():
    return jsonify({"status": "ok", "service": "pricing-svc"})

@app.route("/price/<product_id>")
def get_price(product_id):
    base_price = float(request.args.get("base_price", 0))
    region = request.args.get("region", "US")
    quantity = int(request.args.get("quantity", 1))

    discount = PROMOTIONS.get(product_id, 0)
    discounted = base_price * (1 - discount)
    tax_rate = TAX_RATES.get(region, TAX_RATES["default"])
    tax = discounted * tax_rate
    unit_price = round(discounted + tax, 2)
    total = round(unit_price * quantity, 2)

    return jsonify({
        "productId": product_id, "basePrice": base_price,
        "discount": f"{int(discount * 100)}%", "tax": round(tax, 2),
        "taxRate": f"{int(tax_rate * 100)}%", "unitPrice": unit_price,
        "quantity": quantity, "totalPrice": total
    })

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5001)
