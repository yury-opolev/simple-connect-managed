#Requires -Version 7.0
<#
.SYNOPSIS
    Shared guard functions that verify the Functions publish output and the
    deployment zip before anything is uploaded to Azure.

.DESCRIPTION
    Dot-source this file from build.ps1 / deploy.ps1. Keeping the checks here
    (instead of inline) makes them independently testable (see
    infra/tests/PublishGuard.Tests.ps1) without needing a real dotnet publish
    or an Azure connection.
#>

function Test-FunctionsPublishOutput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$PublishDir
    )

    if (-not (Test-Path -LiteralPath $PublishDir)) {
        throw "Guard failed: publish output not found ($PublishDir)"
    }

    $hostJson = Join-Path $PublishDir "host.json"
    if (-not (Test-Path -LiteralPath $hostJson)) {
        throw "Guard failed: host.json missing at publish root ($hostJson)"
    }

    $azureFunctionsDir = Join-Path $PublishDir ".azurefunctions"
    if (-not (Test-Path -LiteralPath $azureFunctionsDir)) {
        throw "Guard failed: .azurefunctions folder missing at publish root ($azureFunctionsDir)"
    }

    return $true
}

function New-FunctionsDeployZip {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$PublishDir,

        [Parameter(Mandatory)]
        [string]$ZipPath
    )

    Test-FunctionsPublishOutput -PublishDir $PublishDir | Out-Null

    $zipDir = Split-Path -Path $ZipPath -Parent
    if ($zipDir -and -not (Test-Path -LiteralPath $zipDir)) {
        New-Item -ItemType Directory -Path $zipDir -Force | Out-Null
    }

    if (Test-Path -LiteralPath $ZipPath) {
        Remove-Item -LiteralPath $ZipPath -Force
    }

    # -Force on Get-ChildItem ensures hidden items (e.g. .azurefunctions on
    # some platforms) are not silently dropped from the archive.
    $items = Get-ChildItem -LiteralPath $PublishDir -Force
    Compress-Archive -Path $items.FullName -DestinationPath $ZipPath

    Test-DeployZipContents -ZipPath $ZipPath | Out-Null
    return $ZipPath
}

function Test-DeployZipContents {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ZipPath
    )

    if (-not (Test-Path -LiteralPath $ZipPath)) {
        throw "Guard failed: deployment zip not found ($ZipPath)"
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $ZipPath))
    try {
        $names = $zip.Entries | ForEach-Object { $_.FullName }

        if (-not ($names -contains "host.json")) {
            throw "Guard failed: zip missing host.json at root"
        }

        if (-not ($names | Where-Object { $_ -like ".azurefunctions/*" })) {
            throw "Guard failed: zip missing .azurefunctions contents"
        }
    }
    finally {
        $zip.Dispose()
    }

    return $true
}

<#
.SYNOPSIS
    Zip-deploys with a bounded retry.

.DESCRIPTION
    The storage role assignment granted to the function app's managed
    identity can take a few minutes to propagate, during which
    `az functionapp deployment source config-zip` may fail with an
    authorization error. Retries a fixed number of times (default 5) with a
    fixed delay (default 15s) between attempts, then throws.
#>
function Invoke-ZipDeployWithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ResourceGroup,

        [Parameter(Mandatory)]
        [string]$FunctionAppName,

        [Parameter(Mandatory)]
        [string]$ZipPath,

        [int]$MaxAttempts = 5,

        [int]$DelaySeconds = 15
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        az functionapp deployment source config-zip `
            --resource-group $ResourceGroup `
            --name $FunctionAppName `
            --src $ZipPath `
            --output none
        if ($LASTEXITCODE -eq 0) { return }

        if ($attempt -eq $MaxAttempts) {
            throw "az functionapp deployment source config-zip failed after $MaxAttempts attempts (exit code $LASTEXITCODE). This can happen if the storage role assignment has not propagated yet; wait a few minutes and retry."
        }
        Write-Host "  Deploy attempt $attempt/$MaxAttempts failed (exit code $LASTEXITCODE) - retrying in ${DelaySeconds}s (RBAC propagation can take a few minutes)..." -ForegroundColor Yellow
        Start-Sleep -Seconds $DelaySeconds
    }
}
