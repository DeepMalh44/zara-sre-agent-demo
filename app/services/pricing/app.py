from flask import Flask, jsonify
import random

app = Flask(__name__)

# Simple pricing engine: base price + time-based markup
MARKUPS = {"morning": 1.0, "afternoon": 1.05, "evening": 1.1, "night": 0.95}

@app.route("/health")
def health():
    return jsonify({"status": "ok", "service": "pricing-svc"})

@app.route("/price/<product_id>")
def get_price(product_id):
    from datetime import datetime
    hour = datetime.utcnow().hour
    period = "morning" if 6 <= hour < 12 else "afternoon" if 12 <= hour < 18 else "evening" if 18 <= hour < 22 else "night"
    markup = MARKUPS[period]
    # Simulate dynamic pricing with small random variance
    variance = random.uniform(0.98, 1.02)
    base = hash(product_id) % 100 + 10  # deterministic base from product ID
    price = round(base * markup * variance, 2)
    return jsonify({"productId": product_id, "price": price, "period": period, "markup": markup})

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5001)
