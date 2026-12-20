# Deployment

## Scripts

| Script | Purpose |
|--------|---------|
| `infra/setup.sh` / `setup.ps1` | First-time setup: creates Entra app, resource group, ARM deployment, builds and deploys code |
| `infra/build.sh` / `build.ps1` | Build only: JS interop, Blazor client, Functions, merged into `out/functions/` |
| `infra/deploy.sh` / `deploy.ps1` | Build + deploy: calls `build.sh` then zips and pushes to Azure |

### First-time setup (local)

```bash
az login
cd infra
./setup.sh        # prompts for environment, region, etc.
```

The setup script:
1. Verifies Azure CLI login
2. Auto-detects existing resources (Key Vault) and guards against an incompatible existing plan (see below)
3. Creates or reuses an Entra ID app registration (SPA redirect URIs configured automatically)
4. Gets your user Object ID for admin access
5. Creates the resource group
6. Deploys the ARM template (`azuredeploy.json`)
7. Saves all settings to `.env.{environment}` (gitignored -- never committed)
8. Updates Entra redirect URIs with the deployed URL
9. Calls `build.sh` and `deploy.sh` to build and deploy code

Use `--infra-only` to skip the build/deploy step.
By default the scripts auto-detect whether the environment's Key Vault
already exists (fails closed -- it aborts rather than guessing -- if the
Azure CLI check itself errors ambiguously) and reuse existing resources
automatically when it is found; pass `--reuse-existing-resources` /
`-ReuseExistingResources` or `--no-reuse-existing-resources` /
`-ReuseExistingResources:$false` to override the auto-detection explicitly.
Reuse mode skips writes to the existing ACS resource, storage account, Key
Vault, JWT secret and Application Insights, and only (re)applies the new
plan, the function app, the deployment container, the Key Vault
access-policy addition and the storage role assignment. Entra redirect URIs
are preserved and merged (existing URIs, including ones added outside this
script, are never dropped; the write is skipped entirely when nothing would
change).

Before deploying, the scripts also guard against an incompatible existing
plan: if a Function App with the same name already exists on a
Windows/Consumption (Y1) plan, the script aborts with instructions to delete
it first (`az functionapp delete`) -- ACS, storage, Key Vault and Application
Insights are untouched by this, so rerun afterwards (auto-detection will
pick up reuse mode once the Key Vault is confirmed to still exist).

When a *fresh* (non-reuse) deployment is about to run, the scripts also
refuse to proceed if the ACS resource, storage account, Key Vault, JWT
secret or Application Insights already exist under their computed names --
this catches a partial install left over from an earlier interrupted run,
which would otherwise have the ARM template silently (re)create these
resources, including generating a brand-new JWT secret value (see "JWT
secret rotation" below). Every check queries the ARM **management plane**
only (`az resource show`, including for the JWT secret, whose ARM resource
type exposes metadata, never the secret value) -- no Key Vault data-plane
(access policy or RBAC data role) permission is ever required to run setup.
Pass `--reuse-existing-resources` / `-ReuseExistingResources`, or delete the
partial resources, to get past this guard.

### JWT secret rotation and invite links

The JWT secret backing invite-token signing (`JwtSecret` in Key Vault) is
only ever generated once, on first (non-reuse) deployment, and is preserved
across every reuse-mode rerun and migration -- the vault secret resource is
gated by `reuseExistingResources` like the other first-time-only resources.
Rotating it manually (e.g. via the Azure Portal or `az keyvault secret set`)
immediately invalidates every outstanding invite link, since invite tokens
are HMAC-signed and validated with that same secret
(`InviteTokenService`): existing recipients would need a freshly generated
invite after a rotation.

### Auditing stale redirect URIs

The scripts only ever *add* redirect URIs to the Entra app registration
(merging, never removing) -- so an Entra Object ID or Function App that's
retired, or an environment renamed/redeployed under a new URL, leaves its
old redirect URI behind. Periodically review each environment's app
registration (Entra admin center > App registrations > Authentication) and
remove any redirect URI that no longer corresponds to a live deployment.

### Build only

```bash
cd infra
./build.sh --env staging
```

Reads `ENTRA_CLIENT_ID` from `.env.{environment}`, builds everything, injects config into the publish output. Produces `out/functions/` ready to deploy. No Azure credentials needed.

### Code-only redeployment

```bash
cd infra
./deploy.sh --env staging
```

Calls `build.sh` internally, then zips `out/functions/` and deploys via `az functionapp deployment source config-zip` with a bounded retry (10 attempts, 30s apart) -- the storage role assignment granted to the app's managed identity can take a few minutes to propagate after a fresh deployment.

## Settings Storage

### Local: `.env.{environment}` files

The setup script saves all deployment settings to `infra/.env.{environment}` (e.g., `.env.staging`). These files are **gitignored** and never committed. They contain:

- `ENTRA_CLIENT_ID` -- your Entra app registration ID
- `ADMIN_OBJECT_IDS` -- your Entra user Object IDs
- `RESOURCE_GROUP`, `LOCATION`, `PROJECT_NAME` -- Azure resource identifiers
- `FUNCTION_APP_NAME`, `FUNCTION_APP_URL`, `KEY_VAULT_NAME` -- deployed resource names

The build and deploy scripts read from these files automatically.

### GitHub: Secrets and Variables

For GitHub Actions deployments, the same settings are stored in **GitHub repo Settings > Environments**:

- **Secrets** (encrypted, not visible): `AZURE_CREDENTIALS`, `ADMIN_OBJECT_IDS`
- **Variables** (non-secret config): `ENTRA_CLIENT_ID`, `RESOURCE_GROUP`, `FUNCTION_APP_NAME`, `PROJECT_NAME`, `LOCATION`, `KEY_VAULT_NAME`

Both approaches keep sensitive values out of the repository.

## GitHub Actions

The `.github/workflows/deploy.yml` workflow enables code deployments from the GitHub **Actions** tab.

### One-time setup

1. **Run `setup.sh` locally first** to create the Entra app and Azure resources.

2. **Create a service principal** for GitHub Actions:
   ```bash
   az ad sp create-for-rbac \
     --name "github-simpleconnect" \
     --role contributor \
     --scopes /subscriptions/{SUBSCRIPTION_ID}/resourceGroups/{RESOURCE_GROUP} \
     --json-auth
   ```
   Copy the JSON output.

3. **Configure GitHub Environments** (repo Settings > Environments):

   Create environments `staging` and `prod`, then add:

   | Type | Name | Value |
   |------|------|-------|
   | Secret | `AZURE_CREDENTIALS` | The JSON from step 2 |
   | Secret | `ADMIN_OBJECT_IDS` | Your Entra Object IDs (comma-separated) |
   | Variable | `ENTRA_CLIENT_ID` | From `infra/.env.{env}` |
   | Variable | `RESOURCE_GROUP` | From `infra/.env.{env}` |
   | Variable | `FUNCTION_APP_NAME` | From `infra/.env.{env}` |
   | Variable | `PROJECT_NAME` | From `infra/.env.{env}` |
   | Variable | `LOCATION` | From `infra/.env.{env}` |
   | Variable | `KEY_VAULT_NAME` | From `infra/.env.{env}` |

### Deploying

1. Go to the **Actions** tab in your GitHub repo
2. Select the **Deploy** workflow
3. Click **Run workflow**
4. Choose the environment (staging / prod)
5. Click the green **Run workflow** button

The workflow builds the code and deploys to Azure. A summary with the deployment URL appears in the workflow run.

## Azure Resources

The ARM template (`infra/azuredeploy.json`) creates:

| Resource | SKU | Purpose |
|----------|-----|---------|
| Azure Communication Services | Free | Video/audio calling |
| Storage Account | Standard LRS | Functions runtime (identity-based) + JWT token tracking (Table Storage) + private deployment container |
| App Service Plan | FC1 FlexConsumption (Linux), 2048 MB, max 40 instances | Scales to zero when idle |
| Azure Functions App | .NET 10 Isolated, Linux Flex Consumption, system-assigned managed identity | API + static file hosting, deployed via managed-identity blob package |
| Key Vault | Standard | Stores the JWT signing secret |
| Application Insights | Free tier (5 GB/month) | Monitoring and telemetry (connection string, not instrumentation key) |

Naming convention: `{projectName}-{environment}-{suffix}` (e.g.,
`simcon-staging-func`, `simcon-staging-plan-flex`). The function app keeps its
classic name across the migration -- no uniqueString()-based hash is used
anywhere in the template.

### reuseExistingResources

The template parameter `reuseExistingResources` safely defaults to `true`:
applying the template directly (e.g. via `az deployment group create`)
without passing it explicitly will not create or overwrite the ACS resource,
storage account, Key Vault, JWT secret or Application Insights. Pass
`reuseExistingResources=false` explicitly to provision those resources for
the first time (the setup scripts do this automatically based on their
auto-detection and resource-group creation logic -- see above). This is safe
to rerun repeatedly: the new Flex Consumption plan, the function app, the
private deployment blob container, the Key Vault access-policy `/add` entry
and the storage `Storage Blob Data Owner` role assignment for the app's
managed identity are always (re)applied, nothing is ever deleted. The role
assignment is created by a nested incremental deployment so its GUID name
can incorporate the function app's system-assigned `principalId` (read back
via `reference(...).identity.principalId` after the site is created) without
introducing a separate identity resource. The JWT
secret (when created) uses a `newGuid()`-seeded `secureString` parameter
default, so it is a fresh random value per deployment call -- never a
deterministic hash of the resource group or subscription, and never recorded
in deployment operation history.

**Why `Storage Blob Data Owner` on the storage account, not Contributor or
Reader:** the Flex Consumption host needs both to read its own deployment
package blob and to write/manage the runtime's internal blob state
(`AzureWebJobsStorage`, identity-based). `Storage Blob Data Owner` grants
full data-plane blob access (read/write/delete, including POSIX ACL
management on hierarchical namespace accounts) scoped to this one storage
account only -- it does not grant control-plane rights over the account
itself (e.g. it cannot rotate keys, change network rules, or delete the
account), which a management-plane role like Contributor would. `Storage
Blob Data Reader` is insufficient because the runtime also needs to write.

## Parameters

Parameter files are at `infra/parameters.{environment}.json`:

| Parameter | Default | Description |
|-----------|---------|-------------|
| `projectName` | `simcon` | Resource name prefix |
| `environmentName` | _(required)_ | `staging` or `prod` |
| `acsDataLocation` | `Asia Pacific` | ACS data residency region |
| `tokenExpiryHours` | `24` | JWT invite token lifetime |
| `reuseExistingResources` | `true` | Safe default: skip ACS/storage/vault/secret/monitoring writes unless explicitly set to `false` |
| `jwtSecretSeed` | `[newGuid()]` (secureString) | Internal; seeds a fresh random JWT secret, never deterministic, kept out of deployment history |

The setup script also injects `entraTenantId`, `entraClientId`, and `adminObjectIds` at deploy time.

## Manual Deployment

If you prefer not to use the scripts:

```bash
# 1. Create resource group
az group create --name rg-simcon-staging --location southeastasia

# 2. Deploy ARM template
az deployment group create \
  --resource-group rg-simcon-staging \
  --template-file infra/azuredeploy.json \
  --parameters @infra/parameters.staging.json \
  --parameters entraTenantId="consumers" entraClientId="your-client-id" adminObjectIds="your-object-id" \
  --parameters reuseExistingResources=false

# 3. Build JS interop
cd src/SimpleConnect.JsInterop && npm install && npm run build && cd ../..

# 4. Publish Blazor client
dotnet publish src/SimpleConnect.Client -c Release -o out/client

# 5. Publish Functions
dotnet publish src/SimpleConnect.Functions -c Release -o out/functions

# 6. Merge Blazor output into Functions wwwroot
cp -r out/client/wwwroot/* out/functions/wwwroot/

# 7. Verify published assets, zip and deploy
source infra/lib/publish_guard.sh
make_functions_deploy_zip out/functions out/deploy.zip
az functionapp deployment source config-zip \
  --resource-group rg-simcon-staging \
  --name simcon-staging-func \
  --src out/deploy.zip
```

## Offline checks (no Azure calls)

```bash
pwsh -File infra/tests/ArmTemplate.Tests.ps1       # ARM template structure
pwsh -File infra/tests/PublishGuard.Tests.ps1      # publish/zip guard (PowerShell)
bash  infra/tests/publish_guard_test.sh            # publish/zip guard (bash)
pwsh -File infra/tests/AzureSetupGuard.Tests.ps1   # Graph fail-closed, null handling, partial-install guard (PowerShell)
bash  infra/tests/azure_setup_guard_test.sh        # same checks (bash)
```

## Cost Estimate

For family use (a few calls per week, 2-4 participants):

| Service | Cost |
|---------|------|
| Azure Communication Services | ~$0.004/participant/minute = $1-3/month |
| Azure Functions (Consumption) | Free tier (1M executions/month) |
| Azure Storage | Pennies/month |
| Application Insights | Free tier (5 GB/month) |
| **Total** | **~$1-3/month** |
