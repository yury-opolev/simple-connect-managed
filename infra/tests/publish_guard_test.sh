#!/usr/bin/env bash
# Targeted, dependency-free checks for the publish/zip guard functions.
# No Azure calls. Run: bash infra/tests/publish_guard_test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/publish_guard.sh
source "$SCRIPT_DIR/../lib/publish_guard.sh"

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

work="$(mktemp -d)"
cleanup() { rm -rf "$work"; }
trap cleanup EXIT

# ---- verify_functions_publish_output: missing host.json / .azurefunctions fails
incomplete="$work/incomplete"
mkdir -p "$incomplete"
verify_functions_publish_output "$incomplete" >/dev/null 2>&1
assert_true "$([[ $? -ne 0 ]]; echo $?)" "verify_functions_publish_output rejects a dir missing host.json and .azurefunctions"

# ---- verify_functions_publish_output: complete output passes
complete="$work/complete"
mkdir -p "$complete/.azurefunctions"
echo '{}' > "$complete/host.json"
echo '{}' > "$complete/.azurefunctions/function.deps.json"
echo 'x' > "$complete/SimpleConnect.Functions.dll"
verify_functions_publish_output "$complete" >/dev/null 2>&1
assert_true "$?" "verify_functions_publish_output accepts a complete publish dir"

# ---- make_functions_deploy_zip includes host.json and .azurefunctions/* hidden content
if command -v zip >/dev/null 2>&1; then
  zip_path="$work/deploy.zip"
  make_functions_deploy_zip "$complete" "$zip_path" >/dev/null 2>&1
  assert_true "$?" "make_functions_deploy_zip succeeds for a complete publish dir"
  unzip -Z1 "$zip_path" | grep -qx "host.json"
  assert_true "$?" "Deploy zip contains host.json at root"
  unzip -Z1 "$zip_path" | grep -q "^\.azurefunctions/"
  assert_true "$?" "Deploy zip contains .azurefunctions/* entries"
else
  echo "SKIP: zip not installed; make_functions_deploy_zip checks skipped (verified via PublishGuard.Tests.ps1 instead)"
fi

# ---- verify_deploy_zip_contents rejects a zip missing the guarded entries
if command -v zip >/dev/null 2>&1; then
  bad_zip="$work/bad.zip"
  ( cd "$complete" && zip -q "$bad_zip" SimpleConnect.Functions.dll )
  verify_deploy_zip_contents "$bad_zip" >/dev/null 2>&1
  assert_true "$([[ $? -ne 0 ]]; echo $?)" "verify_deploy_zip_contents rejects a zip missing host.json/.azurefunctions"
fi

# ---- make_functions_deploy_zip resolves a relative zip_path against the caller's cwd,
#      not against publish_dir (regression test for the CI relative-path bug)
if command -v zip >/dev/null 2>&1; then
  caller_cwd="$work/caller"
  mkdir -p "$caller_cwd"
  (
    cd "$caller_cwd"
    make_functions_deploy_zip "$complete" "out/relative-deploy.zip" >/dev/null 2>&1
  )
  assert_true "$([[ -f "$caller_cwd/out/relative-deploy.zip" ]]; echo $?)" \
    "make_functions_deploy_zip resolves a relative zip_path against the caller's cwd"
  assert_true "$([[ ! -e "$complete/out" ]]; echo $?)" \
    "make_functions_deploy_zip does not create the zip under publish_dir for a relative zip_path"
fi

# ---- deploy_zip_with_retry defaults to 10 attempts / 30s delay
grep -q 'max_attempts="\${4:-10}" delay_seconds="\${5:-30}"' "$SCRIPT_DIR/../lib/publish_guard.sh"
assert_true "$?" "deploy_zip_with_retry defaults to 10 attempts / 30s delay"

if [[ $failures -gt 0 ]]; then
  echo ""
  echo "$failures check(s) FAILED"
  exit 1
fi
echo ""
echo "All publish guard checks passed"
exit 0
