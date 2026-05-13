from flask import Flask, jsonify
import hashlib

app = Flask(__name__)

PRODUCT_NAMES = [
    "Azure VM Scale Set Guide", "Kubernetes Cookbook", "Cloud Architecture Patterns",
    "DevOps Handbook", "Site Reliability Engineering", "Database Internals",
    "Designing Data-Intensive Apps", "The Phoenix Project", "Accelerate",
    "Team Topologies", "Platform Engineering on K8s", "Cloud Native Patterns"
]

@app.route("/health")
def health():
    return jsonify({"status": "ok", "service": "recommendation-svc"})

@app.route("/recommend/<product_id>")
def recommend(product_id):
    # Deterministic recommendations based on product ID hash
    h = int(hashlib.md5(product_id.encode()).hexdigest(), 16)
    indices = [(h + i * 37) % len(PRODUCT_NAMES) for i in range(3)]
    recommendations = [{"name": PRODUCT_NAMES[i], "score": round(0.6 + (i * 0.1), 2)} for i in indices]
    return jsonify({"productId": product_id, "recommendations": recommendations})

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5003)
