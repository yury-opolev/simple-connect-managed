#Requires -Version 7.0
<#
.SYNOPSIS
    Shared Azure CLI / Graph helpers used by setup.ps1, kept in a separate,
    dot-sourceable file so they are independently testable (see
    infra/tests/AzureSetupGuard.Tests.ps1) without triggering setup.ps1's
    interactive prompts or needing a real Azure connection.
#>

# ---------- Azure CLI helpers: fail closed on ambiguous errors ---------------
function Invoke-AzQuerySafe {
    <#
    Runs `az <Arguments> --query <Query> -o tsv` and classifies the result:
      Found=$true   -> the resource/query returned a value
      Found=$false  -> the resource is confirmed absent (az reported a
                        ResourceNotFound/ResourceGroupNotFound style error)
      throws        -> any other az CLI error (ambiguous outcome). This is the
                        fail-closed path: we never silently assume "does not
                        exist" when we can't actually tell, since that could
                        lead to recreating/overwriting a live resource.
    #>
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments,

        [string]$Query
    )

    $allArgs = $Arguments + @("--output", "tsv")
    if ($Query) { $allArgs += @("--query", $Query) }

    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $output = & az @allArgs 2>$errFile
        $exitCode = $LASTEXITCODE
        $errText = Get-Content -Path $errFile -Raw -ErrorAction SilentlyContinue
    }
    finally {
        Remove-Item $errFile -Force -ErrorAction SilentlyContinue
    }

    if ($exitCode -eq 0) {
        return [PSCustomObject]@{ Found = $true; Output = $output }
    }
    if ($errText -match "ResourceNotFound|ResourceGroupNotFound|could not be found|was not found") {
        return [PSCustomObject]@{ Found = $false; Output = $null }
    }
    throw "Azure CLI command failed ambiguously (az $($Arguments -join ' ')): $errText"
}

function Test-AzureResourceExists([string]$ResourceType, [string]$Name, [string]$ResourceGroupName) {
    $result = Invoke-AzQuerySafe -Arguments @("resource", "show", "--resource-group", $ResourceGroupName, "--resource-type", $ResourceType, "--name", $Name) -Query "id"
    return $result.Found
}

function Get-ExistingFunctionAppPlanTier([string]$FunctionAppName, [string]$ResourceGroupName) {
    # Returns $null if the function app does not exist, "legacy-windows" if it
    # exists but is not a Linux app (pre-Flex Windows/Consumption Y1), or the
    # plan's sku.tier (e.g. "FlexConsumption") otherwise.
    $site = Invoke-AzQuerySafe -Arguments @("functionapp", "show", "--name", $FunctionAppName, "--resource-group", $ResourceGroupName) -Query "kind"
    if (-not $site.Found) { return $null }
    if ($site.Output -notmatch "linux") { return "legacy-windows" }

    $plan = Invoke-AzQuerySafe -Arguments @("functionapp", "show", "--name", $FunctionAppName, "--resource-group", $ResourceGroupName) -Query "appServicePlanId"
    if (-not $plan.Found -or [string]::IsNullOrWhiteSpace($plan.Output)) { return $null }

    $tier = Invoke-AzQuerySafe -Arguments @("resource", "show", "--ids", $plan.Output) -Query "sku.tier"
    if (-not $tier.Found) { return $null }
    return $tier.Output
}

function Get-DependencyResourceNames([string]$ProjectName, [string]$Environment) {
    <#
    Computes the ARM-template-derived names for the resources that a
    fresh (non-reuse) deployment would create, matching the naming
    expressions in azuredeploy.json's variables block.
    #>
    $baseName = "$ProjectName-$Environment"
    $storageAccountName = ("$ProjectName$Environment" + "stg").ToLowerInvariant()
    if ($storageAccountName.Length -gt 24) { $storageAccountName = $storageAccountName.Substring(0, 24) }
    $keyVaultName = "$baseName-kv"
    if ($keyVaultName.Length -gt 24) { $keyVaultName = $keyVaultName.Substring(0, 24) }

    return [PSCustomObject]@{
        AcsName            = "$baseName-acs"
        StorageAccountName = $storageAccountName
        KeyVaultName       = $keyVaultName
        JwtSecretName       = "$keyVaultName/JwtSecret"
        AppInsightsName    = "$baseName-ai"
    }
}

function Test-PartialInstallConflicts {
    <#
    .SYNOPSIS
        Guards a fresh (non-reuse) deployment against clobbering a partial
        prior install.

    .DESCRIPTION
        When a deployment is about to run with reuseExistingResources=false,
        confirms none of the ACS resource, storage account, Key Vault, JWT
        secret or Application Insights already exist in the resource group
        (e.g. left over from an interrupted earlier run) before letting the
        ARM template (re)create them, which would otherwise silently rotate
        the JWT secret or reset resources already in live use.

        Every check goes through the ARM management plane only
        (`az resource show`), including the JWT secret check (resource type
        Microsoft.KeyVault/vaults/secrets returns ARM metadata, never the
        secret value) -- no Key Vault data-plane permissions (get/list on an
        access policy or RBAC data role) are required to run this check.

    .OUTPUTS
        string[] of human-readable descriptions of each conflicting
        resource found; empty when there is no conflict.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$ProjectName,

        [Parameter(Mandatory)]
        [string]$Environment,

        [Parameter(Mandatory)]
        [string]$ResourceGroupName
    )

    $names = Get-DependencyResourceNames -ProjectName $ProjectName -Environment $Environment

    $checks = @(
        @{ Type = "Microsoft.Communication/communicationServices"; Name = $names.AcsName; Label = "ACS resource '$($names.AcsName)'" }
        @{ Type = "Microsoft.Storage/storageAccounts"; Name = $names.StorageAccountName; Label = "storage account '$($names.StorageAccountName)'" }
        @{ Type = "Microsoft.KeyVault/vaults"; Name = $names.KeyVaultName; Label = "Key Vault '$($names.KeyVaultName)'" }
        @{ Type = "Microsoft.KeyVault/vaults/secrets"; Name = $names.JwtSecretName; Label = "JWT secret '$($names.JwtSecretName)'" }
        @{ Type = "Microsoft.Insights/components"; Name = $names.AppInsightsName; Label = "Application Insights '$($names.AppInsightsName)'" }
    )

    $conflicts = @()
    foreach ($check in $checks) {
        if (Test-AzureResourceExists -ResourceType $check.Type -Name $check.Name -ResourceGroupName $ResourceGroupName) {
            $conflicts += $check.Label
        }
    }
    return $conflicts
}

# ---------- Microsoft Graph helpers ------------------------------------------
function Invoke-GraphPatch {
    <#
    .SYNOPSIS
        Issues a Microsoft Graph PATCH via `az rest` and fails closed.

    .DESCRIPTION
        Any `az rest` failure (bad JSON body, insufficient Graph permission,
        throttling, etc.) throws a terminating error carrying the captured
        stderr, instead of being silently discarded. Earlier this redirected
        stderr to $null and never checked the exit code, so a failed Entra
        app update (e.g. a dropped redirect URI write or a missing
        access_as_user scope) would be swallowed and the script would carry
        on as if it had succeeded.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$AppObjectId,

        [Parameter(Mandatory)]
        [hashtable]$Body
    )

    $bodyFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $Body | ConvertTo-Json -Depth 5 | Set-Content -Path $bodyFile -Encoding UTF8
        az rest --method PATCH `
            --uri "https://graph.microsoft.com/v1.0/applications/$AppObjectId" `
            --headers "Content-Type=application/json" `
            --body "@$bodyFile" --output none 2>$errFile
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0) {
            $errText = Get-Content -Path $errFile -Raw -ErrorAction SilentlyContinue
            throw "Graph PATCH failed for applications/$AppObjectId (az rest exit code $exitCode): $errText"
        }
    }
    finally {
        Remove-Item $bodyFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

function Update-EntraRedirectUris {
    <#
    Merges $RequiredRedirects into the app's existing spa.redirectUris
    (preserving any redirect URI added outside this script, e.g. manually in
    the portal or for another deployed environment) and only issues the PATCH
    write when the merged set actually differs from what's already there.

    When the app has no SPA redirect URIs configured yet, `az ad app show
    --query spa.redirectUris -o json` prints the literal text "null" (valid
    JSON, not an empty string). ConvertFrom-Json on that returns $null, and
    wrapping a lone $null in @(...) previously produced a one-element array
    containing a null entry rather than an empty array -- polluting the
    merged set with a null that would then be PATCHed back into Graph. This
    coalesces that case (and any other null/absent response) to an empty
    array before merging.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$AppObjectId,

        [Parameter(Mandatory)]
        [string[]]$RequiredRedirects
    )

    $currentJson = (az ad app show --id $AppObjectId --query "spa.redirectUris" -o json) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "Cannot read existing SPA redirects; refusing to replace them." }
    $current = @()
    if (-not [string]::IsNullOrWhiteSpace($currentJson) -and $currentJson.Trim() -ne "null") {
        $parsed = ConvertFrom-Json $currentJson
        if ($null -ne $parsed) { $current = @($parsed) }
    }

    $merged = @($current + $RequiredRedirects | Select-Object -Unique)

    $unchanged = ($merged.Count -eq $current.Count) -and (-not (Compare-Object $current $merged))
    if ($unchanged) {
        Write-Host "  Redirect URIs already up to date (no write needed): $($current -join ', ')"
        return $current
    }

    Invoke-GraphPatch -AppObjectId $AppObjectId -Body @{ spa = @{ redirectUris = $merged } }
    Write-Host "  Redirect URIs updated: $($merged -join ', ')"
    return $merged
}
