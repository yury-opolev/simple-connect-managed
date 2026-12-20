#Requires -Version 7.0
<#
.SYNOPSIS
    Targeted, offline checks for infra/azuredeploy.json. No Azure calls -
    pure JSON structure assertions. Run: pwsh -File infra/tests/ArmTemplate.Tests.ps1
#>

$ErrorActionPreference = "Stop"
$templatePath = Join-Path $PSScriptRoot "../azuredeploy.json"
$template = Get-Content -Raw $templatePath | ConvertFrom-Json

$failures = 0
function Assert-True([bool]$condition, [string]$message) {
    if (-not $condition) {
        Write-Host "FAIL: $message" -ForegroundColor Red
        $script:failures++
    } else {
        Write-Host "PASS: $message" -ForegroundColor Green
    }
}

function Find-Resource($type) {
    return $template.resources | Where-Object { $_.type -eq $type }
}

$rawJson = Get-Content -Raw $templatePath

# ---- reuseExistingResources parameter exists and is a bool, safely defaulting true
$reuseParam = $template.parameters.reuseExistingResources
Assert-True ($null -ne $reuseParam) "parameter reuseExistingResources exists"
Assert-True ($reuseParam.type -eq "bool") "reuseExistingResources is type bool"
Assert-True ($reuseParam.defaultValue -eq $true) "reuseExistingResources safely defaults to true (no writes unless explicitly opted out)"

# ---- plan: new -plan-flex name, FC1/FlexConsumption, reserved (Linux)
$plan = Find-Resource "Microsoft.Web/serverfarms"
Assert-True ($null -ne $plan) "serverfarm resource present"
Assert-True ($template.variables.appServicePlanName -like "*-plan-flex*") "serverfarm name uses the new '-plan-flex' suffix"
Assert-True ($plan.sku.name -eq "FC1") "serverfarm sku name is FC1"
Assert-True ($plan.sku.tier -eq "FlexConsumption") "serverfarm sku tier is FlexConsumption"
Assert-True ($plan.properties.reserved -eq $true) "serverfarm is Linux (reserved=true)"

# ---- site: same classic name/hostname (no uniqueString-based hash anywhere)
$site = Find-Resource "Microsoft.Web/sites"
Assert-True ($null -ne $site) "function app (site) resource present"
Assert-True ($site.name -notmatch "uniqueString") "site name does not embed uniqueString(...)"
Assert-True ($rawJson -notmatch "uniqueString\(") "template contains no uniqueString(...) calls (no hash-based naming)"

# ---- Flex Consumption runtime / scale / deployment config
$cfg = $site.properties.functionAppConfig
Assert-True ($null -ne $cfg) "site has functionAppConfig"
Assert-True ($cfg.runtime.name -eq "dotnet-isolated") "runtime.name is dotnet-isolated"
Assert-True ($cfg.runtime.version -eq "10.0") "runtime.version is 10.0"
Assert-True ($cfg.scaleAndConcurrency.instanceMemoryMB -eq 2048) "instanceMemoryMB is 2048"
Assert-True ($cfg.scaleAndConcurrency.maximumInstanceCount -eq 40) "maximumInstanceCount is 40"
Assert-True ($cfg.deployment.storage.type -eq "blobContainer") "deployment.storage.type is blobContainer"
Assert-True ($cfg.deployment.storage.authentication.type -eq "SystemAssignedIdentity") "deployment uses SystemAssignedIdentity (managed identity deployment)"

# ---- disallowed Flex Consumption settings are absent
$settingNames = $site.properties.siteConfig.appSettings | ForEach-Object { $_.name }
foreach ($disallowed in @("FUNCTIONS_WORKER_RUNTIME", "FUNCTIONS_EXTENSION_VERSION", "WEBSITE_RUN_FROM_PACKAGE")) {
    Assert-True (-not ($settingNames -contains $disallowed)) "appSettings do not set $disallowed (unsupported on Flex Consumption)"
}
Assert-True ($null -eq $site.properties.siteConfig.linuxFxVersion) "siteConfig has no linuxFxVersion (unsupported on Flex Consumption)"
Assert-True ($settingNames -contains "APPLICATIONINSIGHTS_CONNECTION_STRING") "appSettings include APPLICATIONINSIGHTS_CONNECTION_STRING (Insights connection)"
Assert-True (-not ($settingNames -contains "APPINSIGHTS_INSTRUMENTATIONKEY")) "appSettings no longer use the legacy instrumentation key setting"

# ---- private deployment blob container
$container = Find-Resource "Microsoft.Storage/storageAccounts/blobServices/containers"
Assert-True ($null -ne $container) "deployment blob container resource present"
Assert-True ($container.properties.publicAccess -eq "None") "deployment blob container is private (publicAccess=None)"

# ---- storage role assignment for the function app's managed identity, deployed via a
#      nested incremental deployment so the role assignment GUID can incorporate the
#      site's system-assigned principalId without creating a new identity resource
$roleAssignmentDeployment = $template.resources | Where-Object {
    $_.type -eq "Microsoft.Resources/deployments" -and $_.name -match "storageRoleAssignment"
}
Assert-True ($null -ne $roleAssignmentDeployment) "nested storageRoleAssignment deployment resource present"
Assert-True ($roleAssignmentDeployment.properties.mode -eq "Incremental") "nested role assignment deployment mode is Incremental"
Assert-True ($roleAssignmentDeployment.properties.parameters.principalId.value -match "identity\.principalId") "nested deployment is passed the site's system-assigned principalId as a parameter"

$roleAssignment = $roleAssignmentDeployment.properties.template.resources | Where-Object {
    $_.type -eq "Microsoft.Storage/storageAccounts/providers/roleAssignments"
}
Assert-True ($null -ne $roleAssignment) "storage role assignment for the function app identity present inside the nested deployment"
Assert-True ($roleAssignment.name -match "parameters\('principalId'\)") "role assignment GUID name incorporates the principalId parameter"
Assert-True (-not ($template.resources | Where-Object { $_.type -eq "Microsoft.ManagedIdentity/userAssignedIdentities" })) "no new user-assigned identity resource was introduced"

# ---- reuseExistingResources gates ACS/storage account/vault/secret/monitoring writes
foreach ($type in @(
    "Microsoft.Communication/communicationServices",
    "Microsoft.Storage/storageAccounts",
    "Microsoft.Insights/components",
    "Microsoft.KeyVault/vaults",
    "Microsoft.KeyVault/vaults/secrets"
)) {
    $resource = Find-Resource $type
    Assert-True ($null -ne $resource) "$type resource present"
    Assert-True ($resource.condition -eq "[not(parameters('reuseExistingResources'))]") "$type is skipped when reuseExistingResources=true"
}

# ---- vault access policy addition and role assignment are NOT gated (always applied)
$policyAdd = $template.resources | Where-Object { $_.type -eq "Microsoft.KeyVault/vaults/accessPolicies" }
Assert-True ($null -ne $policyAdd) "Key Vault access policy '/add' resource present"
Assert-True ($policyAdd.name -match "/add'?\)?\]?$") "Key Vault access policy uses the additive '/add' name"
Assert-True ([string]::IsNullOrEmpty($policyAdd.condition)) "Key Vault access policy '/add' is always applied (not gated by reuseExistingResources)"
Assert-True ([string]::IsNullOrEmpty($roleAssignmentDeployment.condition)) "storage role assignment is always applied (not gated by reuseExistingResources)"
Assert-True ([string]::IsNullOrEmpty($plan.condition)) "the new plan is always deployed (not gated)"
Assert-True ([string]::IsNullOrEmpty($site.condition)) "the function app is always deployed (not gated)"
Assert-True ([string]::IsNullOrEmpty($container.condition)) "the deployment container is always ensured (not gated)"

# ---- JWT secret is not a deterministic hash of the resource group / subscription
$jwtSecret = Find-Resource "Microsoft.KeyVault/vaults/secrets"
Assert-True ($null -ne ($template.parameters.PSObject.Properties.Name | Where-Object { $_ -eq "jwtSecretSeed" })) "parameter jwtSecretSeed exists"
Assert-True ($template.parameters.jwtSecretSeed.type -eq "secureString") "jwtSecretSeed is type secureString (kept out of deployment operation history)"
Assert-True ($template.parameters.jwtSecretSeed.defaultValue -eq "[newGuid()]") "jwtSecretSeed default uses newGuid() (non-deterministic per deployment)"
Assert-True ($rawJson -notmatch "uniqueString\(resourceGroup") "no more resourceGroup-id-derived (deterministic) secret generation"

if ($failures -gt 0) {
    Write-Host "`n$failures check(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nAll ARM template checks passed" -ForegroundColor Green
exit 0
