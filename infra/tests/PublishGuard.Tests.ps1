#Requires -Version 7.0
<#
.SYNOPSIS
    Targeted, dependency-free checks for the publish/zip guard functions.
    No Azure calls. Run: pwsh -File infra/tests/PublishGuard.Tests.ps1
#>

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "../lib/PublishGuard.ps1")

$failures = 0
function Assert-True([bool]$condition, [string]$message) {
    if (-not $condition) {
        Write-Host "FAIL: $message" -ForegroundColor Red
        $script:failures++
    } else {
        Write-Host "PASS: $message" -ForegroundColor Green
    }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ([System.IO.Path]::GetRandomFileName())
New-Item -ItemType Directory -Path $work | Out-Null
try {
    # ---- Test-FunctionsPublishOutput: missing host.json / .azurefunctions fails
    $incomplete = Join-Path $work "incomplete"
    New-Item -ItemType Directory -Path $incomplete | Out-Null
    $threw = $false
    try { Test-FunctionsPublishOutput -PublishDir $incomplete | Out-Null } catch { $threw = $true }
    Assert-True $threw "Test-FunctionsPublishOutput rejects a dir missing host.json and .azurefunctions"

    # ---- Test-FunctionsPublishOutput: complete output passes
    $complete = Join-Path $work "complete"
    New-Item -ItemType Directory -Path (Join-Path $complete ".azurefunctions") -Force | Out-Null
    Set-Content -Path (Join-Path $complete "host.json") -Value "{}"
    Set-Content -Path (Join-Path $complete ".azurefunctions/function.deps.json") -Value "{}"
    Set-Content -Path (Join-Path $complete "SimpleConnect.Functions.dll") -Value "x"
    $passed = $false
    try { $passed = Test-FunctionsPublishOutput -PublishDir $complete } catch { $passed = $false }
    Assert-True ($passed -eq $true) "Test-FunctionsPublishOutput accepts a complete publish dir"

    # ---- New-FunctionsDeployZip includes host.json and .azurefunctions/* hidden content
    $zipPath = Join-Path $work "deploy.zip"
    New-FunctionsDeployZip -PublishDir $complete -ZipPath $zipPath | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    $names = $zip.Entries | ForEach-Object { $_.FullName }
    $zip.Dispose()
    Assert-True ($names -contains "host.json") "Deploy zip contains host.json at root"
    Assert-True (($names | Where-Object { $_ -like ".azurefunctions/*" }).Count -gt 0) "Deploy zip contains .azurefunctions/* entries"

    # ---- New-FunctionsDeployZip includes a file carrying the Windows Hidden
    #      attribute nested inside a subdirectory (regression test: Compress-
    #      Archive silently drops these during its own recursion, even when
    #      the top-level items are passed with -Force)
    $hiddenFile = Join-Path $complete ".azurefunctions/hidden.deps.json"
    Set-Content -Path $hiddenFile -Value "{}"
    (Get-Item -LiteralPath $hiddenFile).Attributes = 'Hidden'
    $hiddenZipPath = Join-Path $work "hidden-deploy.zip"
    New-FunctionsDeployZip -PublishDir $complete -ZipPath $hiddenZipPath | Out-Null
    $hiddenZip = [System.IO.Compression.ZipFile]::OpenRead($hiddenZipPath)
    $hiddenNames = $hiddenZip.Entries | ForEach-Object { $_.FullName }
    $hiddenZip.Dispose()
    Assert-True ($hiddenNames -contains ".azurefunctions/hidden.deps.json") "Deploy zip includes a hidden-attribute file nested in a subdirectory"

    # ---- Invoke-ZipDeployWithRetry defaults to 10 attempts / 30s delay
    $retrySource = Get-Content (Join-Path $PSScriptRoot "../lib/PublishGuard.ps1") -Raw
    Assert-True ($retrySource -match '\[int\]\$MaxAttempts = 10') "Invoke-ZipDeployWithRetry defaults MaxAttempts to 10"
    Assert-True ($retrySource -match '\[int\]\$DelaySeconds = 30') "Invoke-ZipDeployWithRetry defaults DelaySeconds to 30"

    # ---- New-FunctionsDeployZip resolves a relative ZipPath against the caller's cwd,
    #      not against PublishDir (parity regression test with the bash relative-path fix)
    $callerCwd = Join-Path $work "caller"
    New-Item -ItemType Directory -Path $callerCwd | Out-Null
    Push-Location $callerCwd
    try {
        New-FunctionsDeployZip -PublishDir $complete -ZipPath "out/relative-deploy.zip" | Out-Null
    } finally {
        Pop-Location
    }
    Assert-True (Test-Path (Join-Path $callerCwd "out/relative-deploy.zip")) "New-FunctionsDeployZip resolves a relative ZipPath against the caller's cwd"
    Assert-True (-not (Test-Path (Join-Path $complete "out"))) "New-FunctionsDeployZip does not create the zip under PublishDir for a relative ZipPath"

    # ---- Test-DeployZipContents rejects a zip missing the guarded entries
    $badZip = Join-Path $work "bad.zip"
    Compress-Archive -Path (Join-Path $complete "SimpleConnect.Functions.dll") -DestinationPath $badZip
    $threw = $false
    try { Test-DeployZipContents -ZipPath $badZip | Out-Null } catch { $threw = $true }
    Assert-True $threw "Test-DeployZipContents rejects a zip missing host.json/.azurefunctions"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    Write-Host "`n$failures check(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nAll publish guard checks passed" -ForegroundColor Green
exit 0
