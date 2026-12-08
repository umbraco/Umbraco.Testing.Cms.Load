#requires -Version 7.3

# Build, publish, and zip-deploy a fresh Umbraco CMS project to the target App
# Service, then poll the seeder status endpoint until seeding completes.
# Invoked from terraform's null_resource.deploy_umbraco local-exec; expects SP
# credentials in env vars (ARM_CLIENT_ID + ARM_TENANT_ID + one of
# ARM_CLIENT_SECRET / ARM_OIDC_TOKEN). Stops the App Service when done so the
# load-test step can start cleanly later.
#
# A failure of this one case (build, deploy, seeder failed or timed out) is
# written to the seeder result file. In the pipeline (TF_BUILD set) the script
# then exits 0, so Terraform carries on with the other cases and the load-test
# stage skips this one; run locally it exits 1 as before. A missing input that
# would fail every case (credentials, seeder-versions.json) always exits 1.

[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)] [string]$ResourceGroupName,
    [Parameter(Mandatory = $true)] [string]$AppServiceName,
    [Parameter(Mandatory = $true)] [string]$AppServiceHostname,
    [Parameter(Mandatory = $true)] [string]$UmbracoVersion,
    [Parameter(Mandatory = $true)] [string]$Scenario,
    [Parameter(Mandatory = $true)] [string]$SeederPreset,
    # File the script writes once the seeder finishes — the load-test job
    # reads it to surface seeder_duration_seconds in the published metrics.
    # On Skipped/Failed seeder, duration_seconds is written as null.
    [Parameter(Mandatory = $true)] [string]$SeederResultPath,
    # The site's runtime as App Service names it ('v10.0'). When given, the
    # build is pinned to an installed SDK of that major: a build agent holding
    # two SDKs (one build testing versions on two runtimes) would otherwise
    # build every site with the newest one.
    [string]$DotnetVersion = ''
)

$ErrorActionPreference = "Stop"

# Make native commands (dotnet, az, Compress-Archive interop) honour $ErrorActionPreference
# so a non-zero exit fails the script instead of silently continuing past a broken build
# or deploy. Requires pwsh 7.3+. Without this, $LASTEXITCODE has to be checked after every
# native command.
$PSNativeCommandUseErrorActionPreference = $true

# ARM_CLIENT_ID + ARM_TENANT_ID are always required; one of ARM_CLIENT_SECRET
# (client-secret auth) or ARM_OIDC_TOKEN (WIF) must also be set.
foreach ($name in @('ARM_CLIENT_ID', 'ARM_TENANT_ID')) {
    if (-not [Environment]::GetEnvironmentVariable($name)) {
        Write-Error "Required env var $name is not set."
        exit 1
    }
}
if (-not $env:ARM_CLIENT_SECRET -and -not $env:ARM_OIDC_TOKEN) {
    Write-Error "Either ARM_CLIENT_SECRET (client-secret auth) or ARM_OIDC_TOKEN (WIF) must be set."
    exit 1
}

# Captured before Set-Location so finally{} can restore cwd on failure, and so
# the seeder-versions.json lookup below can find the repo root regardless of
# where this script is invoked from.
$terraformCwd = (Get-Location).Path

# Umbraco.Cms.TestDataSeeder package version per Umbraco major. Single source
# of truth shared with resolve-run-config.ps1 (queue-time validation reads the
# same file) - update scripts/seeder-versions.json when a new seeder build
# ships, not a copy in this script. A major with no entry has no published
# seeder build yet and fails fast below.
$seederVersionsPath = Join-Path $terraformCwd "../scripts/seeder-versions.json"
if (-not (Test-Path -LiteralPath $seederVersionsPath)) {
    Write-Error "Couldn't find seeder-versions.json at '$seederVersionsPath' (expected at <repo-root>/scripts/seeder-versions.json, resolved relative to this script's working directory)."
    exit 1
}
$seederPackageVersions = Get-Content -LiteralPath $seederVersionsPath -Raw | ConvertFrom-Json -AsHashtable

$umbracoMajor = [int](($UmbracoVersion -split '\.')[0])
$seederPackageVersion = $seederPackageVersions["$umbracoMajor"]
if (-not $seederPackageVersion) {
    Write-Error "No Umbraco.Cms.TestDataSeeder version mapped for Umbraco $UmbracoVersion (major $umbracoMajor). Add an entry to scripts/seeder-versions.json when the package ships for that major."
    exit 1
}
# True whenever a major borrows another major's seeder build. The borrowed
# seeder's own Umbraco.Cms.Core dependency range (>= $seederMajor.0.0 &&
# < ($seederMajor+1).0.0) is then fully disjoint from the range the main
# project needs (>= $UmbracoVersion && < ($umbracoMajor+1).0.0) - no single
# Core version satisfies both, so NuGet hard-fails with NU1107 instead of
# resolving (unlike an overlapping-range conflict, which just downgrades to a
# NU1608 warning). Handled below by pinning Core directly once the project
# exists.
$seederMajor = [int](($seederPackageVersion -split '\.')[0])

$updatedVersionName = $UmbracoVersion.Replace('.', '')
$pathToApp          = "./NewUmbracoProject$updatedVersionName"
$nameToApp          = "NewUmbracoProject$updatedVersionName"
# Keyed on AppServiceName too, not just version: a local `terraform apply`
# (default parallelism 10) can run this local-exec for two test cases that
# share an Umbraco version concurrently on the same build agent - version-only
# naming would race two processes on one directory. The pipeline is safe only
# because provision.yml pins -parallelism=1.
$buildDirName       = "$updatedVersionName-$AppServiceName"
$absoluteBuildDir   = Join-Path $terraformCwd $buildDirName

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Deploying Umbraco $UmbracoVersion ($Scenario)" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan

# Always build from scratch — the local/shared build cache was removed because
# the time saving didn't materialise in practice. Each pipeline run pays the
# ~5-8 minute build cost once per (version, scenario) the first time it's
# touched. Cleanup happens in the finally{} block regardless of outcome.

# Log in as the pipeline's service principal. Called before the deploy and
# again before every stop: on the Large and Massive presets the seeder wait
# runs 60-120 minutes, past the access token's lifetime, and under workload
# identity federation az cannot refresh it from the long-expired job-start
# assertion (AADSTS700024). WIF (federated token) takes priority over
# client-secret auth when both are set.
function Connect-Azure {
    Write-Host "Authenticating to Azure..."
    if ($env:ARM_OIDC_TOKEN) {
        # Job-start ARM_OIDC_TOKEN can expire before later serial cases get here
        # (AADSTS700024) — mint a fresh idToken at point of use when possible.
        $oidcToken = $env:ARM_OIDC_TOKEN
        if ($env:ARM_OIDC_REQUEST_URI -and $env:ARM_SERVICE_CONNECTION_ID -and $env:SYSTEM_ACCESSTOKEN) {
            try {
                $oidcUri = "$($env:ARM_OIDC_REQUEST_URI)?api-version=7.1&serviceConnectionId=$($env:ARM_SERVICE_CONNECTION_ID)"
                $fresh = Invoke-RestMethod -Method Post -Uri $oidcUri -ContentType 'application/json' `
                    -Headers @{ Authorization = "Bearer $($env:SYSTEM_ACCESSTOKEN)" }
                if ($fresh.oidcToken) {
                    Write-Host "Using freshly minted OIDC token."
                    $oidcToken = $fresh.oidcToken
                }
            } catch {
                Write-Warning "Fresh OIDC token request failed ($($_.Exception.Message)); falling back to job-start token."
            }
        }
        az login --service-principal --username $env:ARM_CLIENT_ID --tenant $env:ARM_TENANT_ID --federated-token $oidcToken | Out-Null
    } else {
        az login --service-principal --username $env:ARM_CLIENT_ID --password $env:ARM_CLIENT_SECRET --tenant $env:ARM_TENANT_ID | Out-Null
    }

    # Pin the subscription explicitly — `az login` defaults to whichever sub the SP
    # happens to land on, which for multi-sub SPs is not necessarily the one Terraform
    # just provisioned the App Service in. ARM_SUBSCRIPTION_ID is set by the pipeline
    # and inherits into this local-exec process.
    if ($env:ARM_SUBSCRIPTION_ID) {
        az account set --subscription $env:ARM_SUBSCRIPTION_ID
    } else {
        Write-Warning "ARM_SUBSCRIPTION_ID not set; deploy will target the SP's default subscription."
    }
}

# Runs $Action, and again after 15 and 45 s if it throws (a native command's
# non-zero exit throws here, see $PSNativeCommandUseErrorActionPreference).
function Invoke-WithRetry {
    param([Parameter(Mandatory)] [string]$What, [Parameter(Mandatory)] [scriptblock]$Action)
    $delays = @(15, 45)
    for ($i = 0; ; $i++) {
        try { return (& $Action) }
        catch {
            if ($i -ge $delays.Count) { throw }
            Write-Host "  $What failed ($($_.Exception.Message.Split([Environment]::NewLine)[0])); retrying in $($delays[$i]) s..."
            Start-Sleep -Seconds $delays[$i]
        }
    }
}
# Clean any leftover from a previous failed run, otherwise dotnet new would fail.
if (Test-Path -LiteralPath $buildDirName) {
    Write-Host "Cleaning leftover build dir: $buildDirName"
    Remove-Item -Recurse -Force -LiteralPath $buildDirName
}

# ProductVersion of a DLL ("<version>+<commit>"), or $null when it is missing
# or unreadable. Never throws: it only feeds a recorded field.
function Get-ProductVersion([string]$Path) {
    try {
        if (Test-Path -LiteralPath $Path) {
            $v = [System.Diagnostics.FileVersionInfo]::GetVersionInfo((Resolve-Path -LiteralPath $Path).Path).ProductVersion
            if ($v) { return $v }
        }
    } catch { }
    return $null
}

$script:buildInfo = $null

try {
    New-Item -ItemType Directory -Path $buildDirName -Force | Out-Null
    Set-Location -LiteralPath $buildDirName

    # Pin this build to the SDK of the site's own runtime. Written before
    # `dotnet new install`, which keeps installed templates per SDK version -
    # the install and the `dotnet new umbraco` after it must see the same SDK.
    # global.json applies to this folder and the project folder under it.
    if ($DotnetVersion -match '^v(\d+)\.') {
        $sdkMajor = $Matches[1]
        $installedSdks = @(dotnet --list-sdks | ForEach-Object { ($_ -split ' ')[0] })
        $pinnedSdk = $installedSdks |
            Where-Object { $_ -match "^$sdkMajor\." } |
            Sort-Object { [System.Management.Automation.SemanticVersion]$_ } |
            Select-Object -Last 1
        if ($pinnedSdk) {
            @{ sdk = @{ version = $pinnedSdk; rollForward = 'disable' } } | ConvertTo-Json | Set-Content -LiteralPath 'global.json' -Encoding utf8
            Write-Host "Building with .NET SDK $pinnedSdk (pinned in global.json; installed: $($installedSdks -join ', '))"
        } else {
            Write-Warning "No installed .NET SDK matches $DotnetVersion (installed: $($installedSdks -join ', ')); building with the default SDK."
        }
    }

    # Prerelease and nightly feeds — needed for Umbraco versions not yet on nuget.org.
    # `dotnet nuget add source` returns non-zero when the source name already
    # exists, which would throw under $PSNativeCommandUseErrorActionPreference.
    # Wrap so a re-run on a warm agent (or local-dev re-apply) is a no-op, but
    # warn rather than swallow silently - the only other realistic failure here
    # is a config/argument problem in this script itself, worth surfacing.
    # Prerelease versions only: NuGet queries every source for every package,
    # and an unreachable feed fails the restore (NU1301) even when nuget.org
    # has the package - a stable version must not depend on MyGet being up.
    if ($UmbracoVersion -match '-') {
        try { dotnet nuget add source "https://www.myget.org/F/umbracoprereleases/api/v3/index.json" -n "Umbraco Prereleases" 2>$null | Out-Null } catch { Write-Warning "Adding 'Umbraco Prereleases' nuget source failed (may already exist): $($_.Exception.Message)" }
        try { dotnet nuget add source "https://www.myget.org/F/umbraconightly/api/v3/index.json" -n "Umbraco Nightly" 2>$null | Out-Null } catch { Write-Warning "Adding 'Umbraco Nightly' nuget source failed (may already exist): $($_.Exception.Message)" }
    }

    # The version separator depends on the SDK that runs here (the pinned one):
    # '@' replaces the deprecated '::', but SDK 8 does not know '@' and exits
    # 106 with "Umbraco.Templates@<version> is not supported" (build 306831,
    # Umbraco 13 on SDK 8.0.428). '::' still works on 9 and later, with a
    # deprecation notice, so it is kept for SDK 8 and older only.
    $activeSdkMajor = [int]((dotnet --version) -split '\.')[0]
    $templateSeparator = if ($activeSdkMajor -ge 9) { '@' } else { '::' }
    $templatePackage = "Umbraco.Templates$templateSeparator$UmbracoVersion"

    Write-Host "Installing $templatePackage..."
    # --force makes this idempotent. Multi-case runs (2+ tiers) execute this
    # script repeatedly on the SAME build agent: the first case installs the
    # template, and the second case's plain install exits 106 ("already
    # installed - use --force"), which throws under
    # $PSNativeCommandUseErrorActionPreference and fails the whole apply.
    # Same warm-agent hazard as the nuget-source adds above.
    dotnet new install $templatePackage --force

    Write-Host "Creating new Umbraco project: $nameToApp..."
    dotnet new umbraco -n $nameToApp

    Set-Location -LiteralPath $nameToApp

    Write-Host "Adding Umbraco.Cms.TestDataSeeder $seederPackageVersion..."
    # $PSNativeCommandUseErrorActionPreference already makes a nonzero exit here
    # throw before any post-hoc $LASTEXITCODE check would run - catch it instead
    # so this failure gets its own diagnostic rather than a generic native-
    # command error, then rethrow to keep the usual outer try/finally cleanup.
    try {
        dotnet add package Umbraco.Cms.TestDataSeeder --version $seederPackageVersion
    } catch {
        throw "dotnet add package Umbraco.Cms.TestDataSeeder failed: $($_.Exception.Message)"
    }

    if ($seederMajor -ne $umbracoMajor) {
        # A borrowed-major seeder's Core dependency is transitive-only, so it
        # can't win a disjoint-range conflict against the main project's own
        # Core requirement - NuGet's own NU1107 text names the fix ("Install/
        # reference Umbraco.Cms.Core $UmbracoVersion directly..."): a direct
        # top-level reference is authoritative over a transitive range, so this
        # resolves to $UmbracoVersion outright instead of hard-failing restore.
        Write-Host "Pinning Umbraco.Cms.Core to $UmbracoVersion directly (seeder major $seederMajor borrowed for target major $umbracoMajor would otherwise hard-conflict on restore)..."
        try {
            dotnet add package Umbraco.Cms.Core --version $UmbracoVersion
        } catch {
            throw "dotnet add package Umbraco.Cms.Core failed: $($_.Exception.Message)"
        }
    }

    # A scenario's scenario.yaml can name one other scenario whose code overlay
    # is applied first ("includeOverlayFrom: Heartbeat"), so a scenario that
    # adds to another's site does not carry a copy of its files. Code files
    # only: the other scenario's appsettings.json is not used. The scenario's
    # own files are copied after, so on the same path its own file wins.
    # prepare-test-cases.ps1 checks the named scenario has an AdditionalSetup
    # folder, and Terraform's overlay hash (versions/main.tf) reads the same
    # line so an edit to either scenario's files redeploys the site.
    $overlayScenarios = New-Object System.Collections.Generic.List[string]
    $scenarioYamlPath = Join-Path $terraformCwd "../loadtests/scenarios/$Scenario/scenario.yaml"
    if (Test-Path -LiteralPath $scenarioYamlPath) {
        foreach ($yamlLine in (Get-Content -LiteralPath $scenarioYamlPath)) {
            if ($yamlLine -match '^includeOverlayFrom\s*:\s*([A-Za-z0-9][-A-Za-z0-9]*)\s*(#.*)?$') {
                $overlayScenarios.Add($Matches[1])
                break
            }
        }
    }
    $overlayScenarios.Add($Scenario)

    foreach ($overlayScenario in $overlayScenarios) {
        # Copy scenario code overlay (everything except appsettings.json) into the project tree.
        $additionalSetupCandidate = Join-Path $terraformCwd "../loadtests/scenarios/$overlayScenario/AdditionalSetup"
        $resolvedAdditional = $null
        if (Test-Path -LiteralPath $additionalSetupCandidate) {
            $resolvedAdditional = (Resolve-Path -LiteralPath $additionalSetupCandidate).Path
        } elseif ($overlayScenario -ne $Scenario) {
            throw "Scenario '$Scenario' includes the code overlay of '$overlayScenario', which has no AdditionalSetup folder."
        }

        if ($resolvedAdditional) {
            $overlayFiles = @(Get-ChildItem -Path $resolvedAdditional -Recurse -File |
                Where-Object { $_.Name -ne 'appsettings.json' })

            if ($overlayFiles.Count -gt 0) {
                Write-Host ""
                Write-Host "Applying scenario '$overlayScenario' code overlay ($($overlayFiles.Count) file(s))..." -ForegroundColor Cyan
                $projectRoot = (Get-Location).Path
                foreach ($f in $overlayFiles) {
                    $rel = $f.FullName.Substring($resolvedAdditional.Length).TrimStart([IO.Path]::DirectorySeparatorChar, '/', '\')
                    $dest = Join-Path $projectRoot $rel
                    $destDir = Split-Path -Parent $dest
                    if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
                        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                    }
                    Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
                    Write-Host "  + $rel"
                }
            } else {
                Write-Host "Scenario '$overlayScenario' has no code-overlay files."
            }
        }
        else {
            Write-Host "Scenario '$overlayScenario' has no AdditionalSetup folder - skipping code overlay."
        }
    }

    Write-Host "Building project..."
    dotnet build --configuration Release

    Set-Location -LiteralPath ..

    Write-Host "Publishing application..."
    dotnet publish $pathToApp -c Release -o $pathToApp/publish

    # The exact builds that were deployed, with their commits, as the DLLs
    # carry them (e.g. "17.8.2+6085291"). The version string alone does not
    # say which nightly or which SDK built the site; these go into the result
    # file below and from there onto every published row.
    $script:buildInfo = [ordered]@{
        umbraco_build = Get-ProductVersion "$pathToApp/publish/Umbraco.Core.dll"
        seeder_build  = Get-ProductVersion "$pathToApp/publish/Umbraco.Cms.TestDataSeeder.dll"
        sdk_version   = [string](dotnet --version)
    }
    Write-Host "Built: Umbraco $($script:buildInfo.umbraco_build), seeder $($script:buildInfo.seeder_build), SDK $($script:buildInfo.sdk_version)"

    Write-Host "Creating deployment package..."
    Compress-Archive -Path $pathToApp/publish/* -DestinationPath $pathToApp/publish.zip -Force

    # Auth + deploy happen INSIDE the try block so publish.zip is still present
    # (the finally cleanup below removes the whole build dir). Previously the
    # build cache kept a copy of the zip outside the build dir; without the
    # cache, we must complete the deploy before tearing down the build tree.
    Set-Location -LiteralPath $terraformCwd

    Connect-Azure

    # Ensure the app is running before deploy/poll (idempotent - no-op if
    # already running). A local re-apply against the SAME existing App Service
    # (only null_resource.deploy_umbraco's triggers changed, not the web app
    # resource itself, so Terraform doesn't recreate it) can find it Stopped
    # from this same script's own end-of-run stop on a prior local run —
    # without this, the seeder-status poll below fails for the full timeout
    # window even though the redeploy succeeded.
    Invoke-WithRetry -What 'az webapp start' -Action { az webapp start -n $AppServiceName -g $ResourceGroupName | Out-Null }

    $deployZip = Join-Path $absoluteBuildDir "$nameToApp/publish.zip"
    Write-Host "Deploying to App Service: $AppServiceName..."
    # The SCM site of a just-created app can answer a transient 502/409;
    # deploying the same zip again is safe.
    Invoke-WithRetry -What 'zip deploy' -Action { az webapp deployment source config-zip --src $deployZip -n $AppServiceName -g $ResourceGroupName }
}
catch {
    # Handled below, once the helpers exist: this case fails, not the build.
    # The full error first, as an uncaught one would have shown it.
    Write-Host ($_ | Out-String)
    $installError = $_.Exception.Message.Split([Environment]::NewLine)[0]
}
finally {
    # Restore cwd and clean the build dir on every path (success and failure).
    Set-Location -LiteralPath $terraformCwd -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $absoluteBuildDir) {
        Write-Host "Cleaning up build artifacts..."
        Remove-Item -Recurse -Force -LiteralPath $absoluteBuildDir -ErrorAction SilentlyContinue
    }
}

function Write-SeederResult {
    param(
        [Parameter(Mandatory)] [string]$Status,
        [Nullable[double]]$DurationSeconds = $null,
        [string]$Reason = ''
    )
    $payload = [ordered]@{
        status           = $Status
        duration_seconds = $DurationSeconds
    }
    if ($Reason) { $payload.reason = $Reason }
    if ($script:buildInfo) {
        foreach ($key in $script:buildInfo.Keys) { $payload[$key] = $script:buildInfo[$key] }
    }
    $dir = Split-Path -Parent $SeederResultPath
    if ($dir -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $payload | ConvertTo-Json -Compress | Set-Content -Path $SeederResultPath -Encoding utf8
}

# Best-effort `az webapp stop` with retries. Azure's management API can return
# a transient 503 ('Service Unavailable') right after a deployment finishes,
# even though the resource is healthy. Retrying with short backoff handles the
# common case; if all retries fail, log a warning and continue — the App
# Service stays running but the load-test stage's `az webapp start` is
# idempotent, so nothing functional breaks downstream.
function Stop-AppServiceBestEffort {
    param([Parameter(Mandatory)] [string]$Name, [Parameter(Mandatory)] [string]$ResourceGroup)
    try { Connect-Azure } catch { Write-Warning "Azure login before the stop failed: $($_.Exception.Message.Split([Environment]::NewLine)[0])" }
    $delays = @(5, 10, 20)
    for ($i = 0; $i -lt $delays.Count; $i++) {
        $prevPref = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
        try {
            az webapp stop -n $Name -g $ResourceGroup
            $exit = $LASTEXITCODE
        } finally {
            $PSNativeCommandUseErrorActionPreference = $prevPref
        }
        if ($exit -eq 0) { return $true }
        $isLast = ($i -eq $delays.Count - 1)
        if ($isLast) {
            Write-Host "##vso[task.logissue type=warning]az webapp stop failed after $($delays.Count) attempts (last exit $exit). App Service stays running until the load-test stage starts it."
            return $false
        }
        Write-Host "  az webapp stop exit $exit; retrying in $($delays[$i])s..."
        Start-Sleep -Seconds $delays[$i]
    }
    return $false
}

# This case failed: record why, stop its site, and end the script. In the
# pipeline the exit is 0 so Terraform carries on with the other cases; the
# load-test job reads the status and skips this case (templates/load-test-job.yml).
function Exit-CaseFailed {
    param([Parameter(Mandatory)] [string]$Status, [Parameter(Mandatory)] [string]$Reason)
    if (-not (Test-Path -LiteralPath $SeederResultPath)) { Write-SeederResult -Status $Status -Reason $Reason }
    Write-Host ""
    Write-Host "##vso[task.logissue type=error]Umbraco $UmbracoVersion on $AppServiceName failed ($Status): $Reason"
    Stop-AppServiceBestEffort -Name $AppServiceName -ResourceGroup $ResourceGroupName | Out-Null
    if ($env:TF_BUILD) {
        Write-Host "Continuing with the other cases; the load test skips this one." -ForegroundColor Red
        exit 0
    }
    exit 1
}

if ($installError) {
    Exit-CaseFailed -Status 'InstallFailed' -Reason $installError
}

# Wait for the data seeder to finish. The polling doubles as App Service warm-up.
$seederStatusUrl = "https://$AppServiceHostname/umbraco/api/seederstatus/status"
$maxAttemptsByPreset = @{ Small = 60; Medium = 180; Large = 360; Massive = 720 }   # 10/30/60/120 min at 10s cadence
$maxAttempts = $maxAttemptsByPreset[$SeederPreset] ?? 360
Write-Host "Seeder timeout for preset '$SeederPreset': $($maxAttempts * 10 / 60) minutes."
$attempt = 0
# By the clock, not by attempts: each attempt is a 10 s sleep plus a request of
# up to 30 s, so a cold or hung site stretched "30 minutes" towards two hours.
$seederDeadline = (Get-Date).AddSeconds($maxAttempts * 10)
$seederComplete = $false
$seederSuccess  = $false
# A plain IIS 404 on the status URL means the worker is not running the
# deployed app at all. Build 307367 (13.13.1 on Standard): the files were
# deployed correctly, but the worker that had been serving the placeholder
# page since the site was created kept answering as a static site (404.0 on
# this URL, 403.14 on /) for the whole 30 minutes and the app never started.
# One restart makes the worker read the deployed web.config.
$consecutive404  = 0
$restartAfter404 = 12   # 2 minutes at the 10 s cadence
$restartedOnce   = $false

Write-Host ""
Write-Host "Waiting for data seeder to complete..." -ForegroundColor Yellow

while ((Get-Date) -lt $seederDeadline -and -not $seederComplete) {
    Start-Sleep -Seconds 10
    $attempt++

    try {
        # -SkipHttpErrorCheck so 503 lands here, not in catch{}.
        $response = Invoke-WebRequest -Uri $seederStatusUrl -UseBasicParsing -TimeoutSec 30 -SkipHttpErrorCheck
        $seederStatusCode = $response.StatusCode

        # Parse the body in its own guard. A non-JSON 5xx (App Service warmup
        # HTML, gateway error page) would otherwise fall into the outer catch
        # and get misreported as "Waiting for seeder endpoint..." for the full
        # timeout budget — hiding the real failure for up to 120 minutes on
        # the Massive preset.
        try {
            $responseBody = $response.Content | ConvertFrom-Json
        } catch {
            Write-Host "  [$attempt/$maxAttempts] HTTP $seederStatusCode (non-JSON body); retrying..."
            $consecutive404 = if ($seederStatusCode -eq 404) { $consecutive404 + 1 } else { 0 }
            if ($consecutive404 -ge $restartAfter404 -and -not $restartedOnce) {
                $restartedOnce = $true
                Write-Host "##vso[task.logissue type=warning]$AppServiceName answered 404 on the seeder status URL $consecutive404 times in a row after a successful deploy - the worker is not running the deployed app. Restarting the App Service once."
                try {
                    az webapp restart -n $AppServiceName -g $ResourceGroupName | Out-Null
                } catch {
                    Write-Warning "az webapp restart failed: $($_.Exception.Message.Split([Environment]::NewLine)[0])"
                }
            }
            continue
        }

        # Terminal-OK states: Completed, CompletedWithErrors, Skipped.
        if ($seederStatusCode -eq 200 -and $responseBody.Status -in @("Completed", "CompletedWithErrors", "Skipped")) {
            Write-Host ""
            if ($responseBody.Status -eq "Skipped") {
                Write-Host "Data seeder was disabled in scenario config - skipping wait." -ForegroundColor Green
                Write-SeederResult -Status "Skipped"
            } else {
                $elapsedSeconds = [math]::Round($responseBody.ElapsedMs / 1000, 2)
                $verb = ($responseBody.Status -eq "CompletedWithErrors") ? "completed with errors" : "completed successfully"
                Write-Host "Data seeder $verb!" -ForegroundColor Green
                Write-Host "  Duration: $elapsedSeconds seconds"
                Write-Host "  Executed: $($responseBody.ExecutedCount)"
                Write-Host "  Failed: $($responseBody.FailedCount)"
                # CompletedWithErrors is treated as terminal-OK so the run proceeds,
                # but a partially-seeded DB skews the load test. Surface it loudly
                # rather than letting a green run hide a half-populated environment.
                if ($responseBody.Status -eq "CompletedWithErrors") {
                    Write-Host "##vso[task.logissue type=warning]Seeder reported $($responseBody.FailedCount) failure(s) (CompletedWithErrors) - load-test data may be incomplete for this run."
                }
                Write-SeederResult -Status $responseBody.Status -DurationSeconds $elapsedSeconds
            }
            $seederComplete = $true
            $seederSuccess = $true
        }
        # Status as well as the 503: a 200 carrying Status="Failed" otherwise
        # looks like "still working" for the whole timeout budget.
        # A 503 with an empty body comes from the front end or the ASP.NET Core
        # module while the app starts or restarts ('' | ConvertFrom-Json is
        # $null, not an error), not from the seeder: keep waiting.
        elseif ($seederStatusCode -eq 503 -and $null -eq $responseBody) {
            Write-Host "  [$attempt/$maxAttempts] HTTP 503 with no body (app starting); retrying..."
        }
        elseif ($seederStatusCode -eq 503 -or $responseBody.Status -eq "Failed") {
            Write-Host ""
            Write-Host "ERROR: Seeder reported failure (HTTP $seederStatusCode, Status=$($responseBody.Status)) - $($responseBody.ErrorMessage)" -ForegroundColor Red
            Write-SeederResult -Status "Failed" -Reason "the data seeder reported failure (HTTP $seederStatusCode): $($responseBody.ErrorMessage)"
            $seederComplete = $true
        }
        else {
            $status = if ($responseBody.CurrentSeeder) { $responseBody.CurrentSeeder } else { $responseBody.Status }
            Write-Host "  [$attempt/$maxAttempts] Status: $status"
        }
    }
    catch {
        # With the reason: a bare "waiting" made a DNS or TLS failure look like
        # normal polling for the whole timeout. First line only.
        $reason = $_.Exception.Message.Split([Environment]::NewLine)[0]
        Write-Host "  [$attempt/$maxAttempts] Waiting for seeder endpoint... ($reason)"
    }
}

if (-not $seederSuccess) {
    if (Test-Path -LiteralPath $SeederResultPath) {
        # The seeder reported failure; its result file already says why.
        $written = Get-Content -LiteralPath $SeederResultPath -Raw | ConvertFrom-Json
        Exit-CaseFailed -Status $written.status -Reason $written.reason
    }
    Exit-CaseFailed -Status 'TimedOut' -Reason "the data seeder did not finish within $($maxAttempts * 10 / 60) minutes"
}

# Stop the app service until the load-test step starts it again.
Write-Host ""
Write-Host "Stopping App Service until load test..." -ForegroundColor Cyan
Stop-AppServiceBestEffort -Name $AppServiceName -ResourceGroup $ResourceGroupName | Out-Null

Write-Host ""
Write-Host "========================================" -ForegroundColor Green
Write-Host "Deployment complete: $UmbracoVersion" -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Green
