#!/bin/bash
# Setup script for the fulfillment VM — run once after VM creation
set -e

echo "=== Installing dependencies ==="
sudo apt-get update -qq
sudo apt-get install -y -qq python3 python3-pip python3-venv > /dev/null

echo "=== Setting up fulfillment service ==="
sudo mkdir -p /opt/fulfillment
sudo cp /tmp/fulfillment-service.py /opt/fulfillment/
sudo pip3 install flask gunicorn --break-system-packages -q

echo "=== Installing systemd service ==="
sudo cp /tmp/order-fulfill.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable order-fulfill
sudo systemctl start order-fulfill

echo "=== Verifying ==="
sleep 3
curl -s http://localhost:8080/health | python3 -m json.tool
echo "Fulfillment service is running!"
