#Requires -Version 7.0
<#
.SYNOPSIS
    Targeted, dependency-free checks for the Azure CLI / Graph setup guard
    functions. No real Azure calls -- `az` is shadowed by a local function in
    each test so behavior can be asserted deterministically.
    Run: pwsh -File infra/tests/AzureSetupGuard.Tests.ps1
#>

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "../lib/AzureSetupGuard.ps1")

$failures = 0
function Assert-True([bool]$condition, [string]$message) {
    if (-not $condition) {
        Write-Host "FAIL: $message" -ForegroundColor Red
        $script:failures++
    } else {
        Write-Host "PASS: $message" -ForegroundColor Green
    }
}

# ---- Invoke-GraphPatch fails closed when `az rest` fails -------------------
# A PowerShell function named `az` shadows the real executable for command
# resolution, so this never touches the network.
function az {
    $global:LASTEXITCODE = 1
    Write-Error "ERROR: Insufficient privileges to complete the operation." -ErrorAction Continue
}
$threw = $false
$errorMessage = ""
try {
    Invoke-GraphPatch -AppObjectId "fake-object-id" -Body @{ spa = @{ redirectUris = @("https://example.test") } }
} catch {
    $threw = $true
    $errorMessage = $_.Exception.Message
}
Assert-True $threw "Invoke-GraphPatch throws (fails closed) when az rest fails instead of silently swallowing the error"
Assert-True ($errorMessage -match "Insufficient privileges") "Invoke-GraphPatch surfaces the captured az rest stderr in the thrown error"

# ---- Invoke-GraphPatch succeeds silently when az rest succeeds -------------
function az { $global:LASTEXITCODE = 0 }
$threw = $false
try {
    Invoke-GraphPatch -AppObjectId "fake-object-id" -Body @{ spa = @{ redirectUris = @("https://example.test") } }
} catch {
    $threw = $true
}
Assert-True (-not $threw) "Invoke-GraphPatch does not throw when az rest succeeds"

# ---- Update-EntraRedirectUris: a "null" spa.redirectUris response (no SPA --
#      redirect URIs configured yet) must not pollute the merged set with a
#      null entry (regression test: @(ConvertFrom-Json "null") previously
#      produced a one-element array containing $null)
$script:patchedBody = $null
function az {
    param()
    if ($args[0] -eq "ad" -and $args[1] -eq "app" -and $args[2] -eq "show") {
        return "null"
    }
    if ($args[0] -eq "rest") {
        $bodyArgIndex = [array]::IndexOf($args, "--body")
        $bodyFileArg = $args[$bodyArgIndex + 1] -replace '^@', ''
        $script:patchedBody = Get-Content -Path $bodyFileArg -Raw | ConvertFrom-Json
        $global:LASTEXITCODE = 0
        return
    }
}
$result = Update-EntraRedirectUris -AppObjectId "fake-object-id" -RequiredRedirects @("https://example.test/callback")
Assert-True ($result.Count -eq 1) "Update-EntraRedirectUris treats a 'null' spa.redirectUris response as empty (no null entry merged)"
Assert-True ($null -eq $script:patchedBody -or -not ($script:patchedBody.spa.redirectUris -contains $null)) "Update-EntraRedirectUris never PATCHes a null entry into redirectUris"

function az {
    $global:LASTEXITCODE = 0
    if ($args[0] -ne 'ad') { throw 'Unexpected write' }
    '['
    '  "https://example.test/callback",'
    '  "https://other.test/callback"'
    ']'
}
$result = Update-EntraRedirectUris -AppObjectId "fake-object-id" -RequiredRedirects @("https://example.test/callback")
Assert-True ($result.Count -eq 2) "Keep other callbacks from multiline CLI output without writing to Graph"

# ---- Test-PartialInstallConflicts: reports every dependency resource found -
function az {
    param()
    # Simulate: Key Vault and the JWT secret already exist; everything else
    # (ACS/storage/Insights) is confirmed absent.
    if (($args -join ' ') -match 'Microsoft\.KeyVault/vaults/secrets') {
        $global:LASTEXITCODE = 0
        return "/subscriptions/x/.../secrets/JwtSecret"
    }
    if (($args -join ' ') -match "Microsoft\.KeyVault/vaults ") {
        $global:LASTEXITCODE = 0
        return "/subscriptions/x/.../vaults/simcon-staging-kv"
    }
    $global:LASTEXITCODE = 1
    Write-Error "ResourceNotFound: the resource could not be found." -ErrorAction Continue
}
$conflicts = Test-PartialInstallConflicts -ProjectName "simcon" -Environment "staging" -ResourceGroupName "rg-simcon-staging"
Assert-True ($conflicts.Count -eq 2) "Test-PartialInstallConflicts reports exactly the resources confirmed to exist"
Assert-True (($conflicts -join '|') -match "Key Vault") "Test-PartialInstallConflicts flags an existing Key Vault"
Assert-True (($conflicts -join '|') -match "JWT secret") "Test-PartialInstallConflicts flags an existing JWT secret via the ARM management plane (no vault data-plane call)"

# ---- Test-PartialInstallConflicts: empty when nothing exists --------------
function az {
    param()
    $global:LASTEXITCODE = 1
    Write-Error "ResourceGroupNotFound: the Resource group could not be found." -ErrorAction Continue
}
$conflicts = Test-PartialInstallConflicts -ProjectName "simcon" -Environment "staging" -ResourceGroupName "rg-simcon-staging"
Assert-True ($conflicts.Count -eq 0) "Test-PartialInstallConflicts reports no conflicts for a brand-new resource group"

Remove-Item Function:\az -ErrorAction SilentlyContinue

if ($failures -gt 0) {
    Write-Host "`n$failures check(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nAll Azure setup guard checks passed" -ForegroundColor Green
exit 0
