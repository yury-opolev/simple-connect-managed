#Requires -Version 7.0
<#
.SYNOPSIS
    Full setup and deployment for SimpleConnect.

.DESCRIPTION
    Handles everything from scratch: Entra app registration, resource group,
    ARM deployment, build, deploy, and redirect URI configuration.
    Persists all settings to .env.{environment} for future runs.

.PARAMETER Environment
    Deployment environment: staging or prod. Prompted if not provided.

.PARAMETER InfraOnly
    Deploy only the ARM template (no code build/deploy).

.PARAMETER ReuseExistingResources
    Skip creating/overwriting the ACS resource, storage account, Key Vault,
    JWT secret and Application Insights (use when these already exist, e.g.
    migrating the same app to a new Flex Consumption plan). Only the new
    plan, the function app, the deployment container, the vault access
    policy addition and the storage role assignment are applied. Safe to
    rerun. When not passed explicitly, the script auto-detects whether the
    environment's Key Vault already exists and chooses this for you; if the
    Azure CLI check itself fails ambiguously, the script fails closed (stops
    rather than guessing) so it never risks overwriting existing resources.

.EXAMPLE
    ./setup.ps1
    ./setup.ps1 -Environment staging
    ./setup.ps1 -Environment staging -InfraOnly
    ./setup.ps1 -Environment staging -ReuseExistingResources
#>

[CmdletBinding()]
param(
    [ValidateSet("staging", "prod")]
    [string]$Environment,

    [string]$ResourceGroup,
    [string]$Location,
    [string]$ProjectName,

    [switch]$InfraOnly,

    [switch]$ReuseExistingResources
)

$ErrorActionPreference = "Stop"

# Tracks whether the caller explicitly passed -ReuseExistingResources (as
# opposed to relying on auto-detection below). Must be read before any
# defaulting logic touches $ReuseExistingResources.
$reuseExplicitlySet = $PSBoundParameters.ContainsKey('ReuseExistingResources')

$scriptDir = $PSScriptRoot
$projectRoot = Split-Path $scriptDir -Parent
$appName = "SimpleConnect"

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

# ---------- load persisted settings ------------------------------------------
function Load-EnvFile([string]$envFile) {
    $settings = @{}
    if (Test-Path $envFile) {
        Write-Host ">>> Loading persisted settings from $envFile"
        Get-Content $envFile | ForEach-Object {
            if ($_ -match '^\s*([A-Z_]+)\s*=\s*"(.*)"\s*$') {
                $settings[$Matches[1]] = $Matches[2]
            }
        }
    }
    return $settings
}

function Save-EnvFile([string]$envFile, [hashtable]$values) {
    $lines = @(
        "# SimpleConnect persisted settings"
        "# Auto-generated by setup.ps1 - do not commit to source control"
    )
    foreach ($key in ($values.Keys | Sort-Object)) {
        $lines += "$key=`"$($values[$key])`""
    }
    Set-Content -Path $envFile -Value ($lines -join "`n") -Encoding UTF8
    Write-Host "  Saved to $envFile"
}

function Invoke-GraphPatch([string]$appObjectId, [hashtable]$body) {
    $bodyFile = [System.IO.Path]::GetTempFileName()
    try {
        $body | ConvertTo-Json -Depth 5 | Set-Content -Path $bodyFile -Encoding UTF8
        az rest --method PATCH `
            --uri "https://graph.microsoft.com/v1.0/applications/$appObjectId" `
            --headers "Content-Type=application/json" `
            --body "@$bodyFile" --output none 2>$null
    }
    finally {
        Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue
    }
}

function Update-EntraRedirectUris([string]$appObjectId, [string[]]$requiredRedirects) {
    <#
    Merges $requiredRedirects into the app's existing spa.redirectUris
    (preserving any redirect URI added outside this script, e.g. manually in
    the portal or for another deployed environment) and only issues the PATCH
    write when the merged set actually differs from what's already there.
    #>
    $currentJson = az ad app show --id $appObjectId --query "spa.redirectUris" -o json 2>$null
    $current = @()
    if (-not [string]::IsNullOrWhiteSpace($currentJson)) {
        $current = @(ConvertFrom-Json $currentJson)
    }

    $merged = @($current + $requiredRedirects | Select-Object -Unique)

    $unchanged = ($merged.Count -eq $current.Count) -and (-not (Compare-Object $current $merged))
    if ($unchanged) {
        Write-Host "  Redirect URIs already up to date (no write needed): $($current -join ', ')"
        return $current
    }

    Invoke-GraphPatch $appObjectId @{ spa = @{ redirectUris = $merged } }
    Write-Host "  Redirect URIs updated: $($merged -join ', ')"
    return $merged
}

# ---------- interactive prompts for missing values ---------------------------
if ([string]::IsNullOrWhiteSpace($Environment)) {
    $Environment = Read-Host "Environment (staging/prod)"
    if ($Environment -notin @("staging", "prod")) {
        throw "Environment must be 'staging' or 'prod'"
    }
}

$envFile = Join-Path $scriptDir ".env.$Environment"
$persisted = Load-EnvFile $envFile

if ([string]::IsNullOrWhiteSpace($ResourceGroup)) {
    $default = if ($persisted["RESOURCE_GROUP"]) { $persisted["RESOURCE_GROUP"] } else { "rg-simcon-$Environment" }
    $input = Read-Host "Resource group name [$default]"
    $ResourceGroup = if ([string]::IsNullOrWhiteSpace($input)) { $default } else { $input }
}

if ([string]::IsNullOrWhiteSpace($Location)) {
    $default = if ($persisted["LOCATION"]) { $persisted["LOCATION"] } else { "southeastasia" }
    Write-Host ""
    Write-Host "  Available regions (common):"
    Write-Host "    southeastasia  - Singapore"
    Write-Host "    eastasia       - Hong Kong"
    Write-Host "    japaneast      - Tokyo"
    Write-Host "    koreacentral   - Seoul"
    Write-Host "    northeurope    - Ireland"
    Write-Host "    westeurope     - Netherlands"
    Write-Host ""
    $input = Read-Host "Azure region [$default]"
    $Location = if ([string]::IsNullOrWhiteSpace($input)) { $default } else { $input }
}

if ([string]::IsNullOrWhiteSpace($ProjectName)) {
    if ($persisted["PROJECT_NAME"]) {
        $default = $persisted["PROJECT_NAME"]
    } else {
        # First run — generate a random suffix so Azure names don't collide
        $randomSuffix = -join ((0x30..0x39) + (0x61..0x66) | Get-Random -Count 4 | ForEach-Object { [char]$_ })
        $default = "simcon-$randomSuffix"
    }
    Write-Host ""
    Write-Host "  Project name is used for Azure resource naming (must be globally unique)."
    $input = Read-Host "Project name prefix [$default]"
    $ProjectName = if ([string]::IsNullOrWhiteSpace($input)) { $default } else { $input }
}

$templateFile = Join-Path $scriptDir "azuredeploy.json"
$parametersFile = Join-Path $scriptDir "parameters.$Environment.json"

if (-not (Test-Path $templateFile)) { throw "ARM template not found at $templateFile" }
if (-not (Test-Path $parametersFile)) { throw "Parameter file not found at $parametersFile" }

$entraClientId = $persisted["ENTRA_CLIENT_ID"]
$adminObjectId = $persisted["ADMIN_OBJECT_IDS"]

Write-Host ""
Write-Host "============================================================"
Write-Host " SimpleConnect - Setup ($Environment)$(if ($InfraOnly) { ' [Infra Only]' })$(if ($reuseExplicitlySet) { " [ReuseExistingResources=$($ReuseExistingResources.IsPresent)]" })"
Write-Host "============================================================"
Write-Host " Resource Group : $ResourceGroup"
Write-Host " Location       : $Location"
Write-Host " Project Name   : $ProjectName"
Write-Host "============================================================"

# ---------- 1. Check Azure CLI login ----------------------------------------
Write-Host ""
Write-Host ">>> Checking Azure CLI login..."
try {
    $account = az account show --output json 2>$null | ConvertFrom-Json
    Write-Host "  Subscription: $($account.name) ($($account.id))"
}
catch {
    throw "Not logged in to Azure CLI. Run 'az login' first."
}

# ---------- 1b. Auto-detect existing resources / guard against an old plan --
$baseNameCandidate = "$ProjectName-$Environment"
$keyVaultNameCandidate = "$baseNameCandidate-kv"
if ($keyVaultNameCandidate.Length -gt 24) { $keyVaultNameCandidate = $keyVaultNameCandidate.Substring(0, 24) }
$functionAppNameCandidate = "$baseNameCandidate-func"

$effectiveReuse = $ReuseExistingResources.IsPresent
if ($reuseExplicitlySet) {
    Write-Host ""
    Write-Host ">>> -ReuseExistingResources explicitly set to $effectiveReuse (skipping auto-detection)"
}
else {
    Write-Host ""
    Write-Host ">>> Auto-detecting whether Key Vault '$keyVaultNameCandidate' already exists..."
    $effectiveReuse = Test-AzureResourceExists -ResourceType "Microsoft.KeyVault/vaults" -Name $keyVaultNameCandidate -ResourceGroupName $ResourceGroup
    if ($effectiveReuse) {
        Write-Host "  Found existing Key Vault - defaulting to reuse-existing-resources"
    }
    else {
        Write-Host "  No existing Key Vault found - this looks like a first-time deployment"
    }
}

Write-Host ""
Write-Host ">>> Checking for an existing Function App on an incompatible (non-Flex) plan..."
$existingPlanTier = Get-ExistingFunctionAppPlanTier -FunctionAppName $functionAppNameCandidate -ResourceGroupName $ResourceGroup
if ($null -ne $existingPlanTier -and $existingPlanTier -ne "FlexConsumption") {
    throw "Function App '$functionAppNameCandidate' already exists on an incompatible plan (tier: $existingPlanTier). Flex Consumption cannot be migrated to in-place: delete it first with 'az functionapp delete --name $functionAppNameCandidate --resource-group $ResourceGroup' (ACS, storage, Key Vault and Application Insights are untouched), then rerun this script with -ReuseExistingResources."
}
Write-Host "  No incompatible existing plan detected"

# ---------- 2. Get signed-in user's Object ID -------------------------------
if ([string]::IsNullOrWhiteSpace($adminObjectId)) {
    Write-Host ""
    Write-Host ">>> Getting your user Object ID..."
    $adminObjectId = az ad signed-in-user show --query "id" -o tsv 2>$null

    if ([string]::IsNullOrWhiteSpace($adminObjectId)) {
        Write-Host "  Could not auto-detect Object ID (personal accounts may not support this)."
        $adminObjectId = Read-Host "  Enter your Entra Object ID manually"
        if ([string]::IsNullOrWhiteSpace($adminObjectId)) {
            throw "Admin Object ID is required."
        }
    }
}
else {
    Write-Host ""
    Write-Host ">>> Using persisted Admin Object ID: $adminObjectId"
}
Write-Host "  Admin Object ID: $adminObjectId"

# ---------- 3. Register or update Entra ID app ------------------------------
Write-Host ""
Write-Host ">>> Registering Entra ID application..."

$entraAppDisplayName = "$appName-$Environment"
$localhostRedirect = "http://localhost:7071/authentication/login-callback"

if (-not [string]::IsNullOrWhiteSpace($entraClientId)) {
    Write-Host "  Using persisted app registration: $entraClientId"
}
else {
    $existingAppId = az ad app list `
        --display-name $entraAppDisplayName `
        --query "[0].appId" -o tsv 2>$null

    if (-not [string]::IsNullOrWhiteSpace($existingAppId) -and $existingAppId -ne "None") {
        Write-Host "  App registration found: $existingAppId"
        $entraClientId = $existingAppId
    }
    else {
        Write-Host "  Creating new app registration: $entraAppDisplayName"

        $entraClientId = az ad app create `
            --display-name $entraAppDisplayName `
            --sign-in-audience "AzureADandPersonalMicrosoftAccount" `
            --enable-id-token-issuance true `
            --web-redirect-uris $localhostRedirect `
            --query "appId" -o tsv

        Write-Host "  Created app: $entraClientId"

        $appObjectId = az ad app show --id $entraClientId --query "id" -o tsv
        Update-EntraRedirectUris $appObjectId @($localhostRedirect) | Out-Null
        Write-Host "  Configured SPA redirect URI: $localhostRedirect"
    }
}
Write-Host "  Entra Client ID: $entraClientId"

# ---------- 3b. Configure API scope ------------------------------------------
Write-Host ""
Write-Host ">>> Configuring API scope..."

$appObjectId = az ad app show --id $entraClientId --query "id" -o tsv

# Set Application ID URI if not already set
$identifierUri = az ad app show --id $entraClientId --query "identifierUris[0]" -o tsv 2>$null
if ([string]::IsNullOrWhiteSpace($identifierUri) -or $identifierUri -eq "None") {
    az ad app update --id $entraClientId --identifier-uris "api://$entraClientId"
    Write-Host "  Set Application ID URI: api://$entraClientId"
} else {
    Write-Host "  Application ID URI already set: $identifierUri"
}

# Add access_as_user scope if not present
$hasScope = az ad app show --id $entraClientId `
    --query "api.oauth2PermissionScopes[?value=='access_as_user'].value" -o tsv 2>$null
if ([string]::IsNullOrWhiteSpace($hasScope)) {
    $scopeId = [guid]::NewGuid().ToString()
    Invoke-GraphPatch $appObjectId @{
        api = @{
            oauth2PermissionScopes = @(
                @{
                    adminConsentDescription = "Access SimpleConnect as the signed-in user"
                    adminConsentDisplayName  = "Access SimpleConnect"
                    id                      = $scopeId
                    isEnabled               = $true
                    type                    = "User"
                    userConsentDescription  = "Access SimpleConnect on your behalf"
                    userConsentDisplayName  = "Access SimpleConnect"
                    value                   = "access_as_user"
                }
            )
        }
    }
    Write-Host "  Added scope: api://$entraClientId/access_as_user"
} else {
    Write-Host "  Scope access_as_user already configured"
}

# ---------- 4. Create resource group -----------------------------------------
Write-Host ""
Write-Host ">>> Creating resource group (if it does not exist)..."
az group create --name $ResourceGroup --location $Location --output none
Write-Host "  Resource group ready: $ResourceGroup ($Location)"

# ---------- 5. Deploy ARM template -------------------------------------------
Write-Host ""
Write-Host ">>> Deploying ARM template..."
$deploymentOutput = az deployment group create `
    --resource-group $ResourceGroup `
    --template-file $templateFile `
    --parameters "@$parametersFile" `
    --parameters `
        projectName=$ProjectName `
        entraTenantId="consumers" `
        entraClientId=$entraClientId `
        adminObjectIds=$adminObjectId `
        reuseExistingResources=$($effectiveReuse.ToString().ToLower()) `
    --output json | ConvertFrom-Json

$functionAppName = $deploymentOutput.properties.outputs.functionAppName.value
$functionAppUrl = $deploymentOutput.properties.outputs.functionAppUrl.value
$keyVaultName = $deploymentOutput.properties.outputs.keyVaultName.value

Write-Host "  Function App : $functionAppName"
Write-Host "  Function URL : $functionAppUrl"
Write-Host "  Key Vault    : $keyVaultName"

# ---------- 6. Persist settings -----------------------------------------------
Write-Host ""
Write-Host ">>> Persisting settings..."
Save-EnvFile $envFile @{
    ENTRA_CLIENT_ID  = $entraClientId
    ADMIN_OBJECT_IDS = $adminObjectId
    RESOURCE_GROUP   = $ResourceGroup
    LOCATION         = $Location
    PROJECT_NAME     = $ProjectName
    FUNCTION_APP_NAME = $functionAppName
    FUNCTION_APP_URL = $functionAppUrl
    KEY_VAULT_NAME   = $keyVaultName
}

# ---------- 7. Update Entra app redirect URIs ---------------------------------
Write-Host ""
Write-Host ">>> Updating Entra app redirect URIs..."

$deployedRedirect = "$functionAppUrl/authentication/login-callback"
$appObjectId = az ad app show --id $entraClientId --query "id" -o tsv

$allRedirects = Update-EntraRedirectUris $appObjectId @($localhostRedirect, $deployedRedirect)

Write-Host "  Redirect URIs: $($allRedirects -join ', ')"

# ---------- 8. Build and deploy code ------------------------------------------
if ($InfraOnly) {
    Write-Host ""
    Write-Host "============================================================"
    Write-Host " Infrastructure deployment complete!"
    Write-Host "============================================================"
    Write-Host " Environment    : $Environment"
    Write-Host " Function App   : $functionAppUrl"
    Write-Host " Entra Client ID: $entraClientId"
    Write-Host " Key Vault      : $keyVaultName"
    Write-Host " Settings saved : $envFile"
    Write-Host ""
    Write-Host " Run without -InfraOnly to also build and deploy code:"
    Write-Host "   ./build.ps1 -Environment $Environment"
    Write-Host "   ./deploy.ps1 -Environment $Environment"
    Write-Host "============================================================"
    exit 0
}

Write-Host ""
Write-Host ">>> Building and deploying code..."
& "$scriptDir/build.ps1" -Environment $Environment
& "$scriptDir/deploy.ps1" -Environment $Environment

# ---------- done ---------------------------------------------------------------
Write-Host ""
Write-Host "============================================================"
Write-Host " Setup complete!"
Write-Host "============================================================"
Write-Host " Environment    : $Environment"
Write-Host " Function App   : $functionAppUrl"
Write-Host " Entra Client ID: $entraClientId"
Write-Host " Admin Object ID: $adminObjectId"
Write-Host " Key Vault      : $keyVaultName"
Write-Host " Settings saved : $envFile"
Write-Host ""
Write-Host " Next steps:"
Write-Host "   1. Open $functionAppUrl in your browser"
Write-Host "   2. Sign in with your Microsoft account"
Write-Host "   3. Create a room and share the invite link"
Write-Host ""
Write-Host " For subsequent deploys:"
Write-Host "   ./deploy.ps1 -Environment $Environment"
Write-Host "============================================================"
