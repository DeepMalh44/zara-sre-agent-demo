import os
from flask import Flask, render_template

app = Flask(__name__, static_folder="static", template_folder="templates")
API_URL = os.environ.get("API_URL", "http://localhost:8000")

@app.route("/")
def index():
    return render_template("index.html", api_url=API_URL)

@app.route("/health")
def health():
    return {"status": "ok"}

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
