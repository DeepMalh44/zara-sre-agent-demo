import os
from flask import Flask, render_template, request, Response
import requests as http_req

app = Flask(__name__, static_folder="static", template_folder="templates")
API_URL = os.environ.get("API_URL", "http://localhost:8000")

@app.route("/")
def index():
    return render_template("index.html")

@app.route("/health")
def health():
    return {"status": "ok"}

@app.route("/proxy/<path:path>", methods=["GET", "POST", "PUT", "DELETE"])
def proxy(path):
    """Proxy API calls to the backend AKS API — avoids mixed content issues."""
    url = f"{API_URL}/{path}"
    headers = {k: v for k, v in request.headers if k.lower() not in ("host", "content-length")}
    try:
        resp = http_req.request(request.method, url, headers=headers,
                                data=request.get_data(), params=request.args, timeout=30)
        return Response(resp.content, status=resp.status_code,
                        content_type=resp.headers.get("Content-Type", "application/json"))
    except Exception as e:
        return {"error": str(e)}, 502

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
