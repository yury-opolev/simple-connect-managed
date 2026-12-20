#!/usr/bin/env bash
# azure_setup_guard.sh — shared Azure CLI / Graph helpers used by setup.sh,
# kept separate so they are independently testable (see
# infra/tests/azure_setup_guard_test.sh) without triggering setup.sh's
# interactive prompts or needing a real Azure connection.

# ---------- Azure CLI helpers: fail closed on ambiguous errors ---------------
# az_query_safe <az args...>
# Sets AZ_QUERY_FOUND=true/false and AZ_QUERY_OUTPUT. Treats a confirmed
# "not found" az error as Found=false, but aborts (fail closed) on any other
# az CLI error instead of silently guessing - an ambiguous result must never
# be treated as "the resource does not exist", since that risks recreating or
# overwriting a live resource.
az_query_safe() {
  local err_file
  err_file="$(mktemp)"
  AZ_QUERY_OUTPUT=""
  AZ_QUERY_FOUND=false
  if AZ_QUERY_OUTPUT="$(az "$@" --output tsv 2>"$err_file")"; then
    AZ_QUERY_FOUND=true
    rm -f "$err_file"
    return 0
  fi
  local err_text
  err_text="$(cat "$err_file")"
  rm -f "$err_file"
  if [[ "$err_text" =~ (ResourceNotFound|ResourceGroupNotFound|could not be found|was not found) ]]; then
    AZ_QUERY_FOUND=false
    return 0
  fi
  echo "ERROR: Azure CLI command failed ambiguously (az $*): $err_text" >&2
  exit 1
}

resource_exists() {
  local resource_type="$1" name="$2" resource_group="$3"
  az_query_safe resource show --resource-group "$resource_group" --resource-type "$resource_type" --name "$name" --query "id"
  [[ "$AZ_QUERY_FOUND" == "true" ]]
}

# Echoes "" (not found), "legacy-windows", or the plan's sku.tier.
get_existing_function_app_plan_tier() {
  local function_app_name="$1" resource_group="$2"
  az_query_safe functionapp show --name "$function_app_name" --resource-group "$resource_group" --query "kind"
  if [[ "$AZ_QUERY_FOUND" != "true" ]]; then
    echo ""
    return 0
  fi
  if [[ "$AZ_QUERY_OUTPUT" != *linux* ]]; then
    echo "legacy-windows"
    return 0
  fi

  az_query_safe functionapp show --name "$function_app_name" --resource-group "$resource_group" --query "appServicePlanId"
  if [[ "$AZ_QUERY_FOUND" != "true" || -z "$AZ_QUERY_OUTPUT" ]]; then
    echo ""
    return 0
  fi
  local plan_id="$AZ_QUERY_OUTPUT"

  az_query_safe resource show --ids "$plan_id" --query "sku.tier"
  if [[ "$AZ_QUERY_FOUND" != "true" ]]; then
    echo ""
    return 0
  fi
  echo "$AZ_QUERY_OUTPUT"
}

# Computes the ARM-template-derived dependency resource names, matching the
# naming expressions in azuredeploy.json's variables block. Sets
# DEP_ACS_NAME, DEP_STORAGE_ACCOUNT_NAME, DEP_KEY_VAULT_NAME,
# DEP_JWT_SECRET_NAME, DEP_APP_INSIGHTS_NAME.
compute_dependency_resource_names() {
  local project_name="$1" environment="$2"
  local base_name="${project_name}-${environment}"
  local storage_account_name
  storage_account_name="$(echo "${project_name}${environment}stg" | tr '[:upper:]' '[:lower:]')"
  storage_account_name="${storage_account_name:0:24}"
  local key_vault_name="${base_name}-kv"
  key_vault_name="${key_vault_name:0:24}"

  DEP_ACS_NAME="${base_name}-acs"
  DEP_STORAGE_ACCOUNT_NAME="$storage_account_name"
  DEP_KEY_VAULT_NAME="$key_vault_name"
  DEP_JWT_SECRET_NAME="${key_vault_name}/JwtSecret"
  DEP_APP_INSIGHTS_NAME="${base_name}-ai"
}

# Guards a fresh (non-reuse) deployment against clobbering a partial prior
# install: confirms none of the ACS resource, storage account, Key Vault,
# JWT secret or Application Insights already exist in the resource group
# before letting the ARM template (re)create them, which would otherwise
# silently rotate the JWT secret or reset resources already in live use.
# Every check goes through the ARM management plane only (`az resource
# show`), including the JWT secret check (resource type
# Microsoft.KeyVault/vaults/secrets returns ARM metadata, never the secret
# value) - no Key Vault data-plane permissions are required.
# Echoes a "; "-joined list of conflict descriptions (empty if none found).
check_partial_install_conflicts() {
  local project_name="$1" environment="$2" resource_group="$3"
  compute_dependency_resource_names "$project_name" "$environment"

  local conflicts=()
  resource_exists "Microsoft.Communication/communicationServices" "$DEP_ACS_NAME" "$resource_group" \
    && conflicts+=("ACS resource '$DEP_ACS_NAME'")
  resource_exists "Microsoft.Storage/storageAccounts" "$DEP_STORAGE_ACCOUNT_NAME" "$resource_group" \
    && conflicts+=("storage account '$DEP_STORAGE_ACCOUNT_NAME'")
  resource_exists "Microsoft.KeyVault/vaults" "$DEP_KEY_VAULT_NAME" "$resource_group" \
    && conflicts+=("Key Vault '$DEP_KEY_VAULT_NAME'")
  resource_exists "Microsoft.KeyVault/vaults/secrets" "$DEP_JWT_SECRET_NAME" "$resource_group" \
    && conflicts+=("JWT secret '$DEP_JWT_SECRET_NAME'")
  resource_exists "Microsoft.Insights/components" "$DEP_APP_INSIGHTS_NAME" "$resource_group" \
    && conflicts+=("Application Insights '$DEP_APP_INSIGHTS_NAME'")

  local IFS='; '
  echo "${conflicts[*]}"
}

# ---------- Microsoft Graph helpers ------------------------------------------
# Issues a Microsoft Graph PATCH via `az rest` and fails closed: any `az
# rest` failure aborts the script (via `set -e`, already in force in
# setup.sh) with the captured stderr instead of continuing silently.
graph_patch() {
  local app_object_id="$1" body_json="$2"
  local err_file
  err_file="$(mktemp)"
  if ! az rest --method PATCH \
       --uri "https://graph.microsoft.com/v1.0/applications/$app_object_id" \
       --headers "Content-Type=application/json" \
       --body "$body_json" \
       --output none 2>"$err_file"; then
    echo "ERROR: Graph PATCH failed for applications/$app_object_id: $(cat "$err_file")" >&2
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
}

# Merges $2.. into the app's existing spa.redirectUris (preserving any
# redirect URI added outside this script, e.g. manually in the portal or for
# another deployed environment) and only issues the PATCH write when the
# merged set actually differs from what's already there.
update_entra_redirect_uris() {
  local app_object_id="$1"; shift
  local required_json
  required_json=$(printf '%s\n' "$@" | jq -R . | jq -s .)

  local current_json
  current_json=$(az ad app show --id "$app_object_id" --query "spa.redirectUris" -o json 2>/dev/null || echo 'null')
  [[ -z "$current_json" || "$current_json" == "null" ]] && current_json='[]'

  local merged_json
  merged_json=$(jq -n --argjson a "$current_json" --argjson b "$required_json" '($a + $b) | unique')

  if [[ "$(echo "$merged_json" | jq -cS .)" == "$(echo "$current_json" | jq -cS .)" ]]; then
    echo "  Redirect URIs already up to date (no write needed): $(echo "$current_json" | jq -r 'join(", ")')"
  else
    graph_patch "$app_object_id" "{\"spa\":{\"redirectUris\":$merged_json}}"
    echo "  Redirect URIs updated: $(echo "$merged_json" | jq -r 'join(", ")')"
  fi
}
