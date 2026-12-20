#!/usr/bin/env bash
# publish_guard.sh — shared guard functions that verify the Functions publish
# output and the deployment zip before anything is uploaded to Azure.
#
# Source this file from build.sh / deploy.sh / the GitHub Actions workflow.
# Kept separate so it can be exercised by infra/tests/publish_guard.bats-like
# checks without a real dotnet publish or an Azure connection.

verify_functions_publish_output() {
  local publish_dir="$1"

  if [[ ! -f "$publish_dir/host.json" ]]; then
    echo "Guard failed: host.json missing at publish root ($publish_dir/host.json)" >&2
    return 1
  fi

  if [[ ! -d "$publish_dir/.azurefunctions" ]]; then
    echo "Guard failed: .azurefunctions folder missing at publish root ($publish_dir/.azurefunctions)" >&2
    return 1
  fi

  return 0
}

make_functions_deploy_zip() {
  local publish_dir="$1"
  local zip_path="$2"

  verify_functions_publish_output "$publish_dir" || return 1

  # Resolve both paths to absolute before changing directory: the zip is
  # created from inside publish_dir (so dotfiles are archived without relying
  # on dotglob), but a caller-supplied relative zip_path would otherwise be
  # re-rooted under publish_dir instead of the caller's working directory
  # (e.g. "out/deploy.zip" from repo root would land at
  # "out/functions/out/deploy.zip").
  local publish_dir_abs zip_dir_abs zip_path_abs
  publish_dir_abs="$(cd "$publish_dir" && pwd)"
  mkdir -p "$(dirname "$zip_path")"
  zip_dir_abs="$(cd "$(dirname "$zip_path")" && pwd)"
  zip_path_abs="$zip_dir_abs/$(basename "$zip_path")"

  rm -f "$zip_path_abs"
  # `zip -r <dest> .` traverses directory entries directly (not shell glob
  # expansion), so dotfiles/dot-directories such as .azurefunctions are
  # included without needing dotglob.
  ( cd "$publish_dir_abs" && zip -r "$zip_path_abs" . --quiet )

  verify_deploy_zip_contents "$zip_path_abs"
}

verify_deploy_zip_contents() {
  local zip_path="$1"

  if [[ ! -f "$zip_path" ]]; then
    echo "Guard failed: deployment zip not found ($zip_path)" >&2
    return 1
  fi

  if ! unzip -Z1 "$zip_path" | grep -qx "host.json"; then
    echo "Guard failed: zip missing host.json at root" >&2
    return 1
  fi

  if ! unzip -Z1 "$zip_path" | grep -q "^\.azurefunctions/"; then
    echo "Guard failed: zip missing .azurefunctions contents" >&2
    return 1
  fi

  return 0
}

# Zip-deploys with a bounded retry: the storage role assignment granted to the
# function app's managed identity can take a few minutes to propagate, during
# which `az functionapp deployment source config-zip` may fail with an
# authorization error. Retries a fixed number of times (default 10) with a
# fixed delay (default 30s) between attempts, then gives up.
deploy_zip_with_retry() {
  local resource_group="$1" function_app_name="$2" zip_path="$3"
  local max_attempts="${4:-10}" delay_seconds="${5:-30}"
  local attempt=1

  while (( attempt <= max_attempts )); do
    if az functionapp deployment source config-zip \
         --resource-group "$resource_group" \
         --name "$function_app_name" \
         --src "$zip_path" \
         --output none; then
      return 0
    fi

    if (( attempt == max_attempts )); then
      echo "Guard failed: az functionapp deployment source config-zip failed after $max_attempts attempts. This can happen if the storage role assignment has not propagated yet; wait a few minutes and retry." >&2
      return 1
    fi

    echo "  Deploy attempt $attempt/$max_attempts failed - retrying in ${delay_seconds}s (RBAC propagation can take a few minutes)..." >&2
    sleep "$delay_seconds"
    attempt=$((attempt + 1))
  done
}
