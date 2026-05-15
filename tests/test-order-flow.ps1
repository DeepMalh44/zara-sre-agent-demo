<#
.SYNOPSIS
    Run an end-to-end order creation and processing test.

.DESCRIPTION
    Executes the full order lifecycle:
      1. Seed data (PostgreSQL customers + Cosmos DB products)
      2. Verify product catalog (Cosmos → Redis cache)
      3. Create an order (PostgreSQL + Service Bus)
      4. Wait for Function App processing (SB trigger → PG update + Blob + Event Hub)
      5. Verify order completed + receipt blob exists

    This script focuses on the data flow. Use check-services.ps1 first to verify
    infrastructure health, and startup-services.ps1 to bring services online.

.PARAMETER ResourceGroup
    Target resource group (default: rg-order-processing-app)

.PARAMETER Suffix
    Resource name suffix. Auto-detected if omitted.

.PARAMETER WaitSeconds
    Seconds to wait for async function processing (default: 30)

.PARAMETER SkipSeed
    Skip the seed step if data was already seeded.

.EXAMPLE
    .\test-order-flow.ps1
    .\test-order-flow.ps1 -SkipSeed -WaitSeconds 45
#>

param(
    [string] $ResourceGroup = "rg-order-processing-app",
    [string] $Suffix = "",
    [int]    $WaitSeconds = 30,
    [switch] $SkipSeed
)

$ErrorActionPreference = "Continue"

# ── Auto-detect suffix ──
if (-not $Suffix) {
    $Suffix = az resource list -g $ResourceGroup --query "[?type=='Microsoft.Web/sites' && contains(name,'api')].name" -o tsv 2>$null |
        ForEach-Object { $_ -replace 'app-orders-api-', '' }
    if (-not $Suffix) {
        Write-Host "ERROR: Could not detect suffix. Pass -Suffix parameter." -ForegroundColor Red
        exit 1
    }
}

$ApiUrl      = "https://app-orders-api-$Suffix.azurewebsites.net"
$SbNs        = "sb-orders-$Suffix"
$StorageAcct = "storders$($Suffix -replace '-','')"

Write-Host ""
Write-Host "============================================" -ForegroundColor Cyan
Write-Host " Order Processing App — E2E Order Flow Test" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  API:       $ApiUrl"
Write-Host "  Suffix:    $Suffix"
Write-Host "  Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host ""

$step   = 0
$passed = 0
$failed = 0

function Test-Step {
    param(
        [string] $Name,
        [scriptblock] $Test
    )
    $script:step++
    Write-Host -NoNewline "  [$script:step] $Name... "
    try {
        $result = & $Test
        if ($result) {
            Write-Host "PASS" -ForegroundColor Green
            $script:passed++
            return $true
        } else {
            Write-Host "FAIL" -ForegroundColor Red
            $script:failed++
            return $false
        }
    } catch {
        Write-Host "FAIL [$($_.Exception.Message)]" -ForegroundColor Red
        $script:failed++
        return $false
    }
}

# ══════════════════════════════════════════
# STEP 1: Seed Data
# ══════════════════════════════════════════
Write-Host "── Step 1: Seed Data ──" -ForegroundColor Yellow

if ($SkipSeed) {
    Write-Host "  [SKIP] -SkipSeed flag set" -ForegroundColor DarkGray
} else {
    Test-Step "POST /api/seed (PG customers + Cosmos products)" {
        $r = Invoke-RestMethod "$ApiUrl/api/seed" -Method Post -TimeoutSec 90
        $pgOk = $r.postgres -match "^OK"
        $cosmosOk = $r.cosmos -match "^OK"
        if (-not $pgOk)     { Write-Host -NoNewline "(postgres: $($r.postgres)) " -ForegroundColor Yellow }
        if (-not $cosmosOk) { Write-Host -NoNewline "(cosmos: $($r.cosmos)) " -ForegroundColor Yellow }
        $pgOk -and $cosmosOk
    }
}

# ══════════════════════════════════════════
# STEP 2: Verify Product Catalog
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Step 2: Product Catalog ──" -ForegroundColor Yellow

$productId = $null

Test-Step "GET /api/products returns products" {
    $r = Invoke-RestMethod "$ApiUrl/api/products" -TimeoutSec 15
    $products = if ($r.products) { $r.products } else { $r }
    $count = @($products).Count
    Write-Host -NoNewline "(count=$count, source=$($r.source)) " -ForegroundColor DarkGray
    $script:productId = $products[0].id
    $count -gt 0
}

Test-Step "GET /api/products (2nd call = cached)" {
    $r = Invoke-RestMethod "$ApiUrl/api/products" -TimeoutSec 15
    $source = $r.source
    Write-Host -NoNewline "(source=$source) " -ForegroundColor DarkGray
    $source -eq "cache"
}

Test-Step "GET /api/products/{id} single product" {
    if (-not $script:productId) { return $false }
    $p = Invoke-RestMethod "$ApiUrl/api/products/$($script:productId)" -TimeoutSec 15
    Write-Host -NoNewline "(id=$($p.id), price=$($p.currentPrice)) " -ForegroundColor DarkGray
    $p.id -eq $script:productId
}

# ══════════════════════════════════════════
# STEP 3: Create Order
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Step 3: Create Order ──" -ForegroundColor Yellow

# Capture SB state before
$sbActiveBefore = 0
try {
    $sbActiveBefore = [int](az servicebus queue show --namespace-name $SbNs -g $ResourceGroup --name orders-new --query "countDetails.activeMessageCount" -o tsv 2>$null)
    $sbDlBefore = [int](az servicebus queue show --namespace-name $SbNs -g $ResourceGroup --name orders-new --query "countDetails.deadLetterMessageCount" -o tsv 2>$null)
} catch {}

$orderId = $null
$orderTotal = 0

Test-Step "POST /api/orders creates order (pending)" {
    $body = @{
        customerId = "cust-001"
        items = @(
            @{ productId = "prod-001"; name = "Azure VM Scale Set Guide"; price = 49.99; quantity = 2 },
            @{ productId = "prod-006"; name = "Azure Certification Voucher"; price = 165.00; quantity = 1 }
        )
    } | ConvertTo-Json -Depth 3
    $r = Invoke-RestMethod "$ApiUrl/api/orders" -Method Post -Body $body -ContentType "application/json" -TimeoutSec 15
    $script:orderId = $r.orderId
    $script:orderTotal = $r.total
    Write-Host -NoNewline "(orderId=$($r.orderId), total=$($r.total)) " -ForegroundColor DarkGray
    $r.status -eq "pending" -and $r.total -gt 0
}

Test-Step "GET /api/orders/{id} returns pending order" {
    if (-not $script:orderId) { return $false }
    $r = Invoke-RestMethod "$ApiUrl/api/orders/$($script:orderId)" -TimeoutSec 10
    Write-Host -NoNewline "(status=$($r.status)) " -ForegroundColor DarkGray
    $r.orderId -eq $script:orderId -and $r.status -eq "pending"
}

Test-Step "GET /api/orders lists orders" {
    $r = Invoke-RestMethod "$ApiUrl/api/orders" -TimeoutSec 10
    $count = @($r).Count
    Write-Host -NoNewline "(count=$count) " -ForegroundColor DarkGray
    $count -gt 0
}

# ══════════════════════════════════════════
# STEP 4: Wait for Function Processing
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Step 4: Async Processing (Function App) ──" -ForegroundColor Yellow
Write-Host "  Waiting $WaitSeconds seconds for Service Bus → Function → PG + Blob + EventHub..." -ForegroundColor DarkGray

# Poll for completion instead of flat sleep
$pollInterval = 5
$elapsed = 0
$orderCompleted = $false
while ($elapsed -lt $WaitSeconds) {
    Start-Sleep -Seconds $pollInterval
    $elapsed += $pollInterval
    try {
        $check = Invoke-RestMethod "$ApiUrl/api/orders/$orderId" -TimeoutSec 10 -ErrorAction Stop
        if ($check.status -eq "completed") {
            $orderCompleted = $true
            Write-Host "  Order completed after ${elapsed}s" -ForegroundColor Green
            break
        }
    } catch {}
    Write-Host -NoNewline "." -ForegroundColor DarkGray
}
if (-not $orderCompleted) {
    Write-Host ""
    Write-Host "  Order not yet completed after ${WaitSeconds}s — will check anyway" -ForegroundColor Yellow
}

Test-Step "SB queue drained (active messages = 0)" {
    $active = [int](az servicebus queue show --namespace-name $SbNs -g $ResourceGroup --name orders-new --query "countDetails.activeMessageCount" -o tsv 2>$null)
    Write-Host -NoNewline "(active=$active) " -ForegroundColor DarkGray
    $active -eq 0
}

Test-Step "No new dead-letter messages" {
    $dlAfter = [int](az servicebus queue show --namespace-name $SbNs -g $ResourceGroup --name orders-new --query "countDetails.deadLetterMessageCount" -o tsv 2>$null)
    Write-Host -NoNewline "(dl=$dlAfter, before=$sbDlBefore) " -ForegroundColor DarkGray
    $dlAfter -le $sbDlBefore
}

Test-Step "Order status = completed" {
    if (-not $script:orderId) { return $false }
    $r = Invoke-RestMethod "$ApiUrl/api/orders/$($script:orderId)" -TimeoutSec 10
    Write-Host -NoNewline "(status=$($r.status)) " -ForegroundColor DarkGray
    $r.status -eq "completed"
}

# ══════════════════════════════════════════
# STEP 5: Verify Receipt Blob
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Step 5: Receipt Blob ──" -ForegroundColor Yellow

Test-Step "Receipt blob exists in storage" {
    if (-not $script:orderId) { return $false }
    $blobName = "$($script:orderId).json"
    $exists = az storage blob exists --account-name $StorageAcct --container-name order-receipts --name $blobName --auth-mode login --query exists -o tsv 2>$null
    Write-Host -NoNewline "(blob=$blobName, exists=$exists) " -ForegroundColor DarkGray
    $exists -eq "true"
}

# ══════════════════════════════════════════
# RESULTS
# ══════════════════════════════════════════
Write-Host ""
$color = if ($failed -eq 0) { "Green" } else { "Red" }
Write-Host "============================================" -ForegroundColor $color
Write-Host " Results: $passed/$step passed, $failed failed" -ForegroundColor $color
Write-Host "============================================" -ForegroundColor $color

if ($script:orderId) {
    Write-Host ""
    Write-Host "  Order ID:    $($script:orderId)" -ForegroundColor DarkGray
    Write-Host "  Order Total: `$$($script:orderTotal)" -ForegroundColor DarkGray
}

Write-Host ""
if ($failed -gt 0) {
    Write-Host "Some tests failed. Run .\check-services.ps1 to diagnose." -ForegroundColor Yellow
    exit 1
} else {
    Write-Host "Full order lifecycle completed successfully!" -ForegroundColor Green
    exit 0
}
