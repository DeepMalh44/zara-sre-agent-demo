from flask import Flask, jsonify
import random

app = Flask(__name__)

@app.route("/health")
def health():
    return jsonify({"status": "ok", "service": "inventory-svc"})

@app.route("/stock/<product_id>")
def check_stock(product_id):
    # Simulate inventory — most products available, some out of stock
    stock = random.randint(0, 100)
    return jsonify({
        "productId": product_id,
        "stock": stock,
        "available": stock > 0,
        "warehouse": "centralus-01"
    })

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5002)
