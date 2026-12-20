#!/usr/bin/env bash
# Targeted, dependency-free checks for the Azure CLI / Graph setup guard
# functions. No real Azure calls -- `az` is shadowed by a local function in
# each test block so behavior can be asserted deterministically.
# Run: bash infra/tests/azure_setup_guard_test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/azure_setup_guard.sh
source "$SCRIPT_DIR/../lib/azure_setup_guard.sh"

failures=0
assert_true() {
  local condition="$1" message="$2"
  if [[ "$condition" == "0" ]]; then
    echo "PASS: $message"
  else
    echo "FAIL: $message"
    failures=$((failures + 1))
  fi
}

# ---- graph_patch fails closed when `az rest` fails -------------------------
az() { echo "ERROR: Insufficient privileges to complete the operation." >&2; return 1; }
graph_patch_rc=0
graph_patch "fake-object-id" '{"spa":{"redirectUris":["https://example.test"]}}' >/dev/null 2>&1 || graph_patch_rc=$?
assert_true "$([[ "$graph_patch_rc" -ne 0 ]]; echo $?)" "graph_patch returns non-zero (fails closed) when az rest fails"

# ---- graph_patch succeeds silently when az rest succeeds -------------------
az() { return 0; }
graph_patch "fake-object-id" '{"spa":{"redirectUris":["https://example.test"]}}' >/dev/null 2>&1
assert_true "$?" "graph_patch succeeds when az rest succeeds"

# ---- update_entra_redirect_uris: a "null" spa.redirectUris response must not
#      pollute the merged set with a null entry
az() {
  if [[ "$1 $2 $3" == "ad app show" ]]; then
    echo "null"
    return 0
  fi
  if [[ "$1" == "rest" ]]; then
    return 0
  fi
}
output=$(update_entra_redirect_uris "fake-object-id" "https://example.test/callback" 2>&1)
assert_true "$([[ "$output" != *null* ]]; echo $?)" "update_entra_redirect_uris treats a 'null' spa.redirectUris response as empty (no null entry merged)"

# ---- check_partial_install_conflicts: reports existing dependency resources
az() {
  local joined="$*"
  if [[ "$joined" == *"Microsoft.KeyVault/vaults/secrets"* ]]; then
    echo "/subscriptions/x/.../secrets/JwtSecret"
    return 0
  fi
  if [[ "$joined" == *"Microsoft.KeyVault/vaults "* ]]; then
    echo "/subscriptions/x/.../vaults/simcon-staging-kv"
    return 0
  fi
  echo "ResourceNotFound: the resource could not be found." >&2
  return 1
}
conflicts="$(check_partial_install_conflicts "simcon" "staging" "rg-simcon-staging")"
assert_true "$([[ "$conflicts" == *"Key Vault"* ]]; echo $?)" "check_partial_install_conflicts flags an existing Key Vault"
assert_true "$([[ "$conflicts" == *"JWT secret"* ]]; echo $?)" "check_partial_install_conflicts flags an existing JWT secret via the ARM management plane (no vault data-plane call)"
assert_true "$([[ "$conflicts" != *"ACS"* ]]; echo $?)" "check_partial_install_conflicts does not flag ACS when it is confirmed absent"

# ---- check_partial_install_conflicts: empty when nothing exists -----------
az() {
  echo "ResourceGroupNotFound: the Resource group could not be found." >&2
  return 1
}
conflicts="$(check_partial_install_conflicts "simcon" "staging" "rg-simcon-staging")"
assert_true "$([[ -z "$conflicts" ]]; echo $?)" "check_partial_install_conflicts reports no conflicts for a brand-new resource group"

unset -f az

if [[ $failures -gt 0 ]]; then
  echo ""
  echo "$failures check(s) FAILED"
  exit 1
fi
echo ""
echo "All Azure setup guard checks passed"
exit 0
