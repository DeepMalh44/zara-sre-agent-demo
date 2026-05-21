<#
.SYNOPSIS
    E2E order flow test for Zava Sports Store.
.DESCRIPTION
    Places an order through the web proxy and tracks pipeline progression:
    submitted → accepted → fulfilling → shipped → completed
.PARAMETER Direct
    If set, calls AKS API directly (bypasses web proxy).
#>
param(
    [switch]$Direct
)

$ErrorActionPreference = "Stop"
$suffix = "r6gb4a3yeuz6y"
$apiBase = if ($Direct) { "http://172.168.38.203" } else { "https://app-orders-web-$suffix.azurewebsites.net/proxy" }

Write-Host "`n╔══════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║  Zava Sports Store — E2E Order Flow Test  ║" -ForegroundColor Cyan
Write-Host "╚══════════════════════════════════════════╝`n" -ForegroundColor Cyan
Write-Host "  API: $apiBase" -ForegroundColor Gray

# 1. Products
Write-Host "`n── Phase 1: Product Catalog ──" -ForegroundColor Yellow
$products = Invoke-RestMethod "$apiBase/api/products" -TimeoutSec 30
Write-Host "  Products: $($products.products.Count) from $($products.source)" -ForegroundColor Green

# 2. Place order
Write-Host "`n── Phase 2: Place Order ──" -ForegroundColor Yellow
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$body = @{
    customerId = "demo-user"
    region = "US"
    items = @(@{ productId = "prod-001"; name = "Nike Shoes"; price = 129.99; quantity = 1 })
} | ConvertTo-Json

$order = Invoke-RestMethod "$apiBase/api/orders" -Method Post -Body $body -ContentType "application/json" -TimeoutSec 60
Write-Host "  Order: $($order.orderId.Substring(0,8))... total=$($order.total) ($($sw.ElapsedMilliseconds)ms)" -ForegroundColor Green

# 3. Track pipeline
Write-Host "`n── Phase 3: Pipeline Tracking ──" -ForegroundColor Yellow
$seenStatuses = @()
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep 1
    try {
        $status = (Invoke-RestMethod "$apiBase/api/orders/$($order.orderId)" -TimeoutSec 10).status
        if ($status -notin $seenStatuses) {
            $seenStatuses += $status
            $elapsed = [math]::Round($sw.ElapsedMilliseconds / 1000, 1)
            $color = if ($status -eq "completed") { "Green" } else { "Yellow" }
            Write-Host "  [$($elapsed)s] $status" -ForegroundColor $color
        }
        if ($status -eq "completed") { break }
    } catch { }
}
$sw.Stop()

# 4. Summary
Write-Host "`n══════════════════════════════════════════" -ForegroundColor Cyan
if ("completed" -in $seenStatuses) {
    Write-Host "  ✅ Order completed in $([math]::Round($sw.ElapsedMilliseconds/1000, 1))s" -ForegroundColor Green
    Write-Host "  Pipeline: $($seenStatuses -join ' → ')" -ForegroundColor Gray
} else {
    Write-Host "  ❌ Order did NOT complete. Last status: $($seenStatuses[-1])" -ForegroundColor Red
}
