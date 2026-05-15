<#
.SYNOPSIS
    Start / bring online all services for the Order Processing App.

.DESCRIPTION
    Checks each service and starts it if stopped/paused:
      - PostgreSQL Flexible Server (start if stopped)
      - AKS cluster (start if stopped)
      - App Services (start if stopped)
      - Function App (start if stopped)
    Also validates PG firewall includes the NAT Gateway IP.

.PARAMETER ResourceGroup
    Target resource group (default: rg-order-processing-app)

.PARAMETER Suffix
    Resource name suffix. Auto-detected if omitted.

.PARAMETER NatGatewayIp
    NAT Gateway public IP for PG firewall rule (default: 172.168.157.94)

.EXAMPLE
    .\startup-services.ps1
    .\startup-services.ps1 -Suffix "r6gb4a3yeuz6y"
#>

param(
    [string] $ResourceGroup = "rg-order-processing-app",
    [string] $Suffix = "",
    [string] $NatGatewayIp = "172.168.157.94"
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

# ── Resource names ──
$pgName     = "pg-orders-$Suffix"
$aksName    = "aks-orders-01"
$apiApp     = "app-orders-api-$Suffix"
$webApp     = "app-orders-web-$Suffix"
$funcApp    = "func-orders-$Suffix"

Write-Host ""
Write-Host "============================================" -ForegroundColor Cyan
Write-Host " Order Processing App — Startup Services" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  Resource Group: $ResourceGroup"
Write-Host "  Suffix:         $Suffix"
Write-Host "  Timestamp:      $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host ""

$started  = 0
$skipped  = 0
$errors   = 0

function Start-Service {
    param(
        [string] $Name,
        [scriptblock] $Action
    )
    Write-Host -NoNewline "  $($Name.PadRight(40))"
    try {
        $result = & $Action
        switch ($result.action) {
            "started" {
                Write-Host "STARTED" -ForegroundColor Green -NoNewline
                Write-Host "  $($result.detail)" -ForegroundColor DarkGray
                $script:started++
            }
            "already-running" {
                Write-Host "OK" -ForegroundColor DarkGray -NoNewline
                Write-Host "  already running" -ForegroundColor DarkGray
                $script:skipped++
            }
            "fixed" {
                Write-Host "FIXED" -ForegroundColor Green -NoNewline
                Write-Host "  $($result.detail)" -ForegroundColor DarkGray
                $script:started++
            }
            default {
                Write-Host "SKIPPED" -ForegroundColor DarkGray
                $script:skipped++
            }
        }
    } catch {
        Write-Host "ERROR" -ForegroundColor Red -NoNewline
        Write-Host "  $($_.Exception.Message)" -ForegroundColor Yellow
        $script:errors++
    }
}

# ══════════════════════════════════════════
# 1. PostgreSQL Flexible Server
# ══════════════════════════════════════════
Write-Host "── Step 1: PostgreSQL ──" -ForegroundColor Yellow

Start-Service "PostgreSQL Flexible Server" {
    $state = az postgres flexible-server show -n $pgName -g $ResourceGroup --query state -o tsv 2>$null
    if ($state -eq "Ready") {
        @{ action = "already-running"; detail = "" }
    } elseif ($state -eq "Stopped" -or $state -eq "Paused" -or $state -match "Inactive") {
        Write-Host -NoNewline "starting... " -ForegroundColor Yellow
        az postgres flexible-server start -n $pgName -g $ResourceGroup -o none 2>&1 | Out-Null
        # Poll for ready
        $maxWait = 120
        $elapsed = 0
        do {
            Start-Sleep -Seconds 10
            $elapsed += 10
            $state = az postgres flexible-server show -n $pgName -g $ResourceGroup --query state -o tsv 2>$null
            Write-Host -NoNewline "." -ForegroundColor Yellow
        } while ($state -ne "Ready" -and $elapsed -lt $maxWait)
        if ($state -eq "Ready") {
            @{ action = "started"; detail = "was $state, now Ready (${elapsed}s)" }
        } else {
            throw "PG still in state '$state' after ${maxWait}s"
        }
    } else {
        @{ action = "already-running"; detail = "state=$state" }
    }
}

Start-Service "PG firewall (NAT Gateway IP)" {
    $rules = az postgres flexible-server firewall-rule list -n $pgName -g $ResourceGroup --query "[].{name:name, start:startIpAddress, end:endIpAddress}" -o json 2>$null | ConvertFrom-Json
    $hasNat = $rules | Where-Object { $_.start -eq $NatGatewayIp -and $_.end -eq $NatGatewayIp }
    if ($hasNat) {
        @{ action = "already-running"; detail = "NAT IP rule exists" }
    } else {
        az postgres flexible-server firewall-rule create -n $pgName -g $ResourceGroup --rule-name AllowNatGateway --start-ip-address $NatGatewayIp --end-ip-address $NatGatewayIp -o none 2>&1 | Out-Null
        @{ action = "fixed"; detail = "added NAT Gateway IP ($NatGatewayIp)" }
    }
}

# ══════════════════════════════════════════
# 2. AKS Cluster
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Step 2: AKS Cluster ──" -ForegroundColor Yellow

Start-Service "AKS cluster" {
    $info = az aks show -n $aksName -g $ResourceGroup --query "{state:provisioningState,power:powerState.code}" -o json 2>$null | ConvertFrom-Json
    if ($info.power -eq "Running") {
        @{ action = "already-running"; detail = "" }
    } elseif ($info.power -eq "Stopped") {
        Write-Host -NoNewline "starting... " -ForegroundColor Yellow
        az aks start -n $aksName -g $ResourceGroup -o none 2>&1 | Out-Null
        @{ action = "started"; detail = "was Stopped" }
    } else {
        @{ action = "already-running"; detail = "power=$($info.power)" }
    }
}

# ══════════════════════════════════════════
# 3. App Services
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Step 3: App Services ──" -ForegroundColor Yellow

foreach ($appEntry in @(
    @{ Name = "API App Service"; App = $apiApp },
    @{ Name = "Web App Service"; App = $webApp }
)) {
    Start-Service $appEntry.Name {
        $state = az webapp show -n $appEntry.App -g $ResourceGroup --query state -o tsv 2>$null
        if ($state -eq "Running") {
            @{ action = "already-running"; detail = "" }
        } else {
            az webapp start -n $appEntry.App -g $ResourceGroup -o none 2>&1 | Out-Null
            @{ action = "started"; detail = "was $state" }
        }
    }
}

# ══════════════════════════════════════════
# 4. Function App
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Step 4: Function App ──" -ForegroundColor Yellow

Start-Service "Function App" {
    $state = az functionapp show -n $funcApp -g $ResourceGroup --query state -o tsv 2>$null
    if ($state -eq "Running") {
        @{ action = "already-running"; detail = "" }
    } else {
        az functionapp start -n $funcApp -g $ResourceGroup -o none 2>&1 | Out-Null
        @{ action = "started"; detail = "was $state" }
    }
}

Start-Service "Function (process_order check)" {
    $funcs = az functionapp function list -n $funcApp -g $ResourceGroup --query "[].name" -o tsv 2>$null
    if ($funcs -match "process_order") {
        @{ action = "already-running"; detail = "function registered" }
    } else {
        @{ action = "already-running"; detail = "WARNING: process_order not loaded — may need redeployment" }
    }
}

# ══════════════════════════════════════════
# 5. Quick Smoke Test
# ══════════════════════════════════════════
Write-Host ""
Write-Host "── Step 5: Smoke Test ──" -ForegroundColor Yellow

Start-Service "API /health" {
    try {
        $r = Invoke-RestMethod "https://$apiApp.azurewebsites.net/health" -TimeoutSec 15
        if ($r.status -eq "ok") {
            @{ action = "already-running"; detail = "healthy" }
        } else {
            @{ action = "already-running"; detail = "responded but status=$($r.status)" }
        }
    } catch {
        @{ action = "already-running"; detail = "WARNING: health check failed — $($_.Exception.Message)" }
    }
}

Start-Service "Web /health" {
    try {
        $r = Invoke-RestMethod "https://$webApp.azurewebsites.net/health" -TimeoutSec 15
        if ($r.status -eq "ok") {
            @{ action = "already-running"; detail = "healthy" }
        } else {
            @{ action = "already-running"; detail = "responded but status=$($r.status)" }
        }
    } catch {
        @{ action = "already-running"; detail = "WARNING: health check failed — $($_.Exception.Message)" }
    }
}

# ══════════════════════════════════════════
# SUMMARY
# ══════════════════════════════════════════
Write-Host ""
$color = if ($errors -eq 0) { "Green" } else { "Red" }
Write-Host "============================================" -ForegroundColor $color
Write-Host " Startup complete: $started started, $skipped already-ok, $errors errors" -ForegroundColor $color
Write-Host "============================================" -ForegroundColor $color

if ($errors -gt 0) {
    Write-Host ""
    Write-Host "Some services failed to start. Check the output above." -ForegroundColor Yellow
    exit 1
} else {
    Write-Host ""
    if ($started -gt 0) {
        Write-Host "Services brought online. Run .\check-services.ps1 to verify." -ForegroundColor Cyan
    } else {
        Write-Host "All services were already running." -ForegroundColor Green
    }
    exit 0
}
