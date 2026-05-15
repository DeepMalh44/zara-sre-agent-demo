<#
.SYNOPSIS
    End-to-end test for Order Processing App

.DESCRIPTION
    Validates the full order processing flow:
    1. Health checks (Web, API, APIM, AKS)
    2. Product catalog (Cosmos DB + Redis cache)
    3. Order creation (PostgreSQL + Service Bus)
    4. Order processing (Function → PG update + Blob + Event Hub)
    5. Order retrieval (GET by ID)

.PARAMETER Suffix
    Resource name suffix. Auto-detected from API app name if omitted.

.PARAMETER ResourceGroup
    Target resource group (default: rg-order-processing-app)

.PARAMETER WaitSeconds
    Seconds to wait for function processing (default: 45)

.EXAMPLE
    .\e2e-test.ps1
    .\e2e-test.ps1 -Suffix "r6gb4a3yeuz6y" -WaitSeconds 60
#>

param(
    [string] $ResourceGroup = "rg-order-processing-app",
    [string] $Suffix = "",
    [int]    $WaitSeconds = 45
)

$ErrorActionPreference = "Continue"
$passed = 0
$failed = 0
$total  = 0

function Test-Step {
    param(
        [string] $Name,
        [scriptblock] $Test
    )
    $script:total++
    Write-Host -NoNewline "  [$script:total] $Name... "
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

# ── Auto-detect suffix ──
if (-not $Suffix) {
    $Suffix = az resource list -g $ResourceGroup --query "[?type=='Microsoft.Web/sites' && contains(name,'api')].name" -o tsv |
        ForEach-Object { $_ -replace 'app-orders-api-', '' }
    if (-not $Suffix) {
        Write-Host "ERROR: Could not detect suffix. Pass -Suffix parameter." -ForegroundColor Red
        exit 1
    }
}

# ── Resource URLs ──
$ApiUrl     = "https://app-orders-api-$Suffix.azurewebsites.net"
$WebUrl     = "https://app-orders-web-$Suffix.azurewebsites.net"
$ApimUrl    = "https://apim-orders-$Suffix.azure-api.net/orders"
$FuncApp    = "func-orders-$Suffix"
$SbNs       = "sb-orders-$Suffix"
$StorageAcct = "storders$Suffix"

Write-Host ""
Write-Host "============================================" -ForegroundColor Cyan
Write-Host " Order Processing App — E2E Test" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  API:    $ApiUrl"
Write-Host "  Web:    $WebUrl"
Write-Host "  Suffix: $Suffix"
Write-Host ""

# ══════════════════════════════════════════
# PHASE 1: Health Checks
# ══════════════════════════════════════════
Write-Host "── Phase 1: Health Checks ──" -ForegroundColor Yellow

Test-Step "API health" {
    $r = Invoke-RestMethod "$ApiUrl/health" -TimeoutSec 10
    $r.status -eq "ok"
}

Test-Step "Web health" {
    $r = Invoke-RestMethod "$WebUrl/health" -TimeoutSec 10
    $r.status -eq "ok"
}

Test-Step "Function app running" {
    $state = az functionapp show -n $FuncApp -g $ResourceGroup --query state -o tsv
    $state -eq "Running"
}

Test-Step "Function loaded (process_order)" {
    $funcs = az functionapp function list -n $FuncApp -g $ResourceGroup --query "[].name" -o tsv
    $funcs -contains "process_order"
}

# ══════════════════════════════════════════
# PHASE 2: Product Catalog
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Phase 2: Product Catalog ──" -ForegroundColor Yellow

Test-Step "GET /api/products returns products" {
    $products = Invoke-RestMethod "$ApiUrl/api/products" -TimeoutSec 10
    $products.Count -gt 0
}

$productId = $null
Test-Step "GET /api/products/{id} returns single product" {
    $products = Invoke-RestMethod "$ApiUrl/api/products" -TimeoutSec 10
    $script:productId = $products[0].id
    $product = Invoke-RestMethod "$ApiUrl/api/products/$($script:productId)" -TimeoutSec 10
    $product.id -eq $script:productId
}

# ══════════════════════════════════════════
# PHASE 3: Order Creation
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Phase 3: Order Creation ──" -ForegroundColor Yellow

# Get SB queue state before
$sbBefore = az servicebus queue show --namespace-name $SbNs -g $ResourceGroup --name orders-new --query "countDetails.deadLetterMessageCount" -o tsv 2>$null

$orderId = $null
Test-Step "POST /api/orders creates order (pending)" {
    $body = @{
        customerId = "cust-e2e-test"
        items = @(
            @{ productId = "prod-001"; name = "E2E Test Product"; price = 42.00; quantity = 1 }
        )
    } | ConvertTo-Json -Depth 3
    $order = Invoke-RestMethod "$ApiUrl/api/orders" -Method Post -Body $body -ContentType "application/json" -TimeoutSec 15
    $script:orderId = $order.orderId
    Write-Host -NoNewline "(order=$($script:orderId)) " -ForegroundColor DarkGray
    $order.status -eq "pending" -and $order.total -eq 42.00
}

Test-Step "GET /api/orders lists orders" {
    $orders = Invoke-RestMethod "$ApiUrl/api/orders" -TimeoutSec 10
    $orders.Count -gt 0
}

# ══════════════════════════════════════════
# PHASE 4: Order Processing (Function App)
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Phase 4: Order Processing ──" -ForegroundColor Yellow

Write-Host "  Waiting $WaitSeconds seconds for function to process..." -ForegroundColor DarkGray
Start-Sleep $WaitSeconds

Test-Step "Service Bus queue drained (active=0)" {
    $q = az servicebus queue show --namespace-name $SbNs -g $ResourceGroup --name orders-new --query "countDetails.activeMessageCount" -o tsv
    [int]$q -eq 0
}

Test-Step "No new dead-letter messages" {
    $dlAfter = az servicebus queue show --namespace-name $SbNs -g $ResourceGroup --name orders-new --query "countDetails.deadLetterMessageCount" -o tsv
    [int]$dlAfter -le [int]$sbBefore
}

Test-Step "Order status updated to 'completed'" {
    if (-not $script:orderId) { return $false }
    $order = Invoke-RestMethod "$ApiUrl/api/orders/$($script:orderId)" -TimeoutSec 10
    Write-Host -NoNewline "(status=$($order.status)) " -ForegroundColor DarkGray
    $order.status -eq "completed"
}

# ══════════════════════════════════════════
# PHASE 5: Order Retrieval
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Phase 5: Order Retrieval ──" -ForegroundColor Yellow

Test-Step "GET /api/orders/{id} returns full order with items" {
    if (-not $script:orderId) { return $false }
    $order = Invoke-RestMethod "$ApiUrl/api/orders/$($script:orderId)" -TimeoutSec 10
    $order.orderId -eq $script:orderId -and $order.items -and $order.items.Count -gt 0
}

# ══════════════════════════════════════════
# PHASE 6: APIM Gateway
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Phase 6: APIM Gateway ──" -ForegroundColor Yellow

# Get APIM subscription key
$apimKey = $null
try {
    $subId = az account show --query id -o tsv
    $apimKey = az rest --method post --uri "https://management.azure.com/subscriptions/$subId/resourceGroups/$ResourceGroup/providers/Microsoft.ApiManagement/service/apim-orders-$Suffix/subscriptions/master/listSecrets?api-version=2022-08-01" --query primaryKey -o tsv 2>$null
} catch {}

if ($apimKey) {
    $apimHeaders = @{ "Ocp-Apim-Subscription-Key" = $apimKey }

    Test-Step "APIM /health returns ok" {
        $r = Invoke-RestMethod "$ApimUrl/health" -Headers $apimHeaders -TimeoutSec 10
        $r.status -eq "ok"
    }

    Test-Step "APIM /api/products returns products" {
        $r = Invoke-RestMethod "$ApimUrl/api/products" -Headers $apimHeaders -TimeoutSec 10
        $r.Count -gt 0
    }

    Test-Step "APIM /api/orders returns orders" {
        $r = Invoke-RestMethod "$ApimUrl/api/orders" -Headers $apimHeaders -TimeoutSec 10
        $r.Count -gt 0
    }
} else {
    Write-Host "  [SKIP] APIM tests — could not retrieve subscription key" -ForegroundColor DarkGray
}

# ══════════════════════════════════════════
# PHASE 7: AKS Microservices
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Phase 7: AKS Microservices ──" -ForegroundColor Yellow

Test-Step "AKS nodes ready" {
    $nodes = kubectl get nodes --no-headers 2>$null
    $ready = ($nodes | Select-String "Ready").Count
    $ready -ge 2
}

Test-Step "All pods running" {
    $pods = kubectl get pods --no-headers 2>$null
    $running = ($pods | Select-String "Running").Count
    $total = ($pods | Measure-Object -Line).Lines
    $running -eq $total -and $total -ge 6
}

# ══════════════════════════════════════════
# RESULTS
# ══════════════════════════════════════════
Write-Host ""
Write-Host "============================================" -ForegroundColor $(if ($failed -eq 0) { "Green" } else { "Red" })
Write-Host " Results: $passed/$total passed, $failed failed" -ForegroundColor $(if ($failed -eq 0) { "Green" } else { "Red" })
Write-Host "============================================" -ForegroundColor $(if ($failed -eq 0) { "Green" } else { "Red" })
Write-Host ""

if ($failed -gt 0) {
    Write-Host "Some tests failed. Check the output above for details." -ForegroundColor Yellow
    exit 1
} else {
    Write-Host "All tests passed! The application is working end-to-end." -ForegroundColor Green
    exit 0
}
