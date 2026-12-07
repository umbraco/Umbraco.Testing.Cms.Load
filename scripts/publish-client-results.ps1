#requires -Version 7.3

# Publish client-measurement results to history storage + Log Analytics:
#   client/{major}/{umbracoVersion}/{tier}/{yyyy-MM-dd}_{buildId}/summary.ndjson
#   client/{major}/{umbracoVersion}/{tier}/{yyyy-MM-dd}_{buildId}/raw/...   (per-metric NDJSON)
#
# Mirrors publish-load-test-results.ps1 but for the Playwright `client` workload.
# Client perceived-latency rows go to their own table (ClientMeasurement_CL).

[CmdletBinding()]
param(
    [string]$ResultsDir,
    [string]$HistoryResourceGroup,
    [string]$StorageAccountName,
    [string]$ContainerName,
    [string]$BuildId,
    [string]$Commit,
    [string]$Branch,
    [string]$RunStartedAt,
    [string]$UmbracoVersion,
    [string]$AppServiceSku,
    [int]$PoolDtuMax,
    [string]$SeederPreset,
    [string]$Tier,
    [string]$Scenario,
    [string]$LogAnalyticsDceUri,
    [string]$LogAnalyticsDcrImmutableId,
    [string]$LogAnalyticsClientStreamName,
    # Lets the Pester test dot-source the file to test Build-ClientRows without running main.
    [switch]$DotSourceForTest
)

$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $true

. "$PSScriptRoot/_helpers.ps1"

# Transform the Playwright per-metric NDJSON into LA-shaped rows with full run
# metadata, so cross-run queries need no joins. Pure function — unit-tested.
function Build-ClientRows {
    param(
        [Parameter(Mandatory)] [string]$ResultsDir,
        [Parameter(Mandatory)] [string]$UmbracoVersion,
        [Parameter(Mandatory)] [string]$Tier,
        [Parameter(Mandatory)] [string]$Scenario,
        [Parameter(Mandatory)] [string]$AppServiceSku,
        [Parameter(Mandatory)] [int]$PoolDtuMax,
        [Parameter(Mandatory)] [string]$SeederPreset,
        [Parameter(Mandatory)] [string]$BuildId,
        [Parameter(Mandatory)] [string]$Commit,
        [Parameter(Mandatory)] [string]$Branch,
        [Parameter(Mandatory)] [string]$RunStartedAt,
        # The seeder build installed; part of what makes two runs comparable.
        [string]$SeederPackageVersion = ''
    )
    # LA's Logs Ingestion API rejects the space-separated $(System.PipelineStartTime)
    # on a datetime column with a 400 — normalize once to ISO-8601 for every row.
    $timeGenerated = ConvertTo-IsoUtc $RunStartedAt
    # List[object] for O(1) appends; += on PowerShell arrays is O(N^2).
    $rows = [System.Collections.Generic.List[object]]::new()
    $files = @(Get-ChildItem -Path $ResultsDir -Filter '*.ndjson' -File -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        foreach ($line in (Get-Content $f.FullName)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            # One truncated/corrupt line (e.g. the Playwright process killed
            # mid-write) must not abort the whole publish - skip just that line.
            try { $m = $line | ConvertFrom-Json } catch {
                Write-Warning "Couldn't parse a line in $($f.FullName): $($_.Exception.Message) - skipping it."
                continue
            }
            $rows.Add([pscustomobject][ordered]@{
                TimeGenerated       = $timeGenerated
                run_id              = $BuildId
                commit              = $Commit
                branch              = $Branch
                umbraco_version     = $UmbracoVersion
                app_service_sku     = $AppServiceSku
                pool_dtu_max        = $PoolDtuMax
                seeder_preset       = $SeederPreset
                seeder_package_version = $SeederPackageVersion
                infra_tier          = $Tier
                scenario            = $Scenario
                metric              = $m.metric
                count               = $m.count
                median_ms           = $m.median
                p75_ms              = $m.p75
                p95_ms              = $m.p95
                min_ms              = $m.min
                max_ms              = $m.max
                stddev_ms           = $m.stddev
                ttfb_ms             = $m.ttfb_ms
                dcl_ms              = $m.dcl_ms
                load_ms             = $m.load_ms
                lcp_ms              = $m.lcp_ms
                seg_login_ms        = $m.seg_login_median
                seg_navigate_ms     = $m.seg_navigate_median
                seg_editor_ready_ms = $m.seg_editor_ready_median
                seg_keystroke_ms    = $m.seg_keystroke_median
            })
        }
    }
    # Unary comma forces an array return even for a single row — otherwise a
    # 1-element array unrolls to a scalar and callers' $rows.Count would resolve
    # to the row's own `count` property instead of the array length.
    return ,$rows
}

# Logs Ingestion mirror — same shape as publish-load-test-results.ps1's sender.
function Send-ClientRowsToLogAnalytics {
    # AllowEmptyCollection: Build-ClientRows returns zero rows when every NDJSON
    # line failed to parse, and Mandatory alone rejects an empty array before the
    # early-return can fire. Same fix as Send-SeriesToLogAnalytics.
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Rows)
    if (-not ($LogAnalyticsDceUri -and $LogAnalyticsDcrImmutableId -and $LogAnalyticsClientStreamName)) { return }
    if ($Rows.Count -eq 0) {
        Write-Warning "No client rows to post to Log Analytics."
        return
    }
    Write-Host "Posting $($Rows.Count) client row(s) to Log Analytics ($LogAnalyticsClientStreamName)"
    try {
        $token = az account get-access-token --resource https://monitor.azure.com --query accessToken -o tsv
        $body  = ConvertTo-Json -InputObject @($Rows) -Depth 5 -Compress -AsArray
        $url   = "$LogAnalyticsDceUri/dataCollectionRules/$LogAnalyticsDcrImmutableId/streams/${LogAnalyticsClientStreamName}?api-version=2023-01-01"
        Invoke-RestMethod -Uri $url -Method Post -Body $body -ContentType "application/json" `
            -Headers @{ Authorization = "Bearer $token" } | Out-Null
        Write-Host "   ok"
    } catch {
        # $_.ErrorDetails.Message carries the API response body, which names the
        # rejected field (e.g. an invalid datetime) — the bare status line doesn't.
        $detail = if ($_.ErrorDetails.Message) { " Body: $($_.ErrorDetails.Message)" } else { "" }
        $msg = "Client Log Analytics ingestion failed: $($_.Exception.Message).$detail Blob upload remains source of truth."
        Write-Warning $msg
        Write-Host "##vso[task.logissue type=warning]$msg"
    }
}

if ($DotSourceForTest) { return }

if (-not (Test-Path $ResultsDir)) {
    Write-Warning "Results dir '$ResultsDir' not found - nothing to publish."
    exit 0
}

# The seeder build this run installed, from the same map the install script
# read at provision time (as publish-load-test-results.ps1 does). Best-effort:
# a missing map records 'unknown' rather than losing the run's rows - not
# empty, which reads as a row from before the column existed and is matched to
# that major's old seeder build ($LegacySeederBuilds in _history-helpers.ps1).
$seederPackageVersion = 'unknown'
try {
    $seederMap = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'seeder-versions.json') -Raw | ConvertFrom-Json -AsHashtable
    $mapped = [string]$seederMap[($UmbracoVersion -split '\.')[0]]
    if ($mapped) { $seederPackageVersion = $mapped }
    else { Write-Warning "seeder-versions.json has no entry for Umbraco $UmbracoVersion; seeder_package_version will be 'unknown'." }
} catch {
    Write-Warning "Couldn't read the seeder build from seeder-versions.json: $($_.Exception.Message). seeder_package_version will be 'unknown'."
}

$rows = Build-ClientRows -SeederPackageVersion $seederPackageVersion -ResultsDir $ResultsDir -UmbracoVersion $UmbracoVersion -Tier $Tier `
    -Scenario $Scenario -AppServiceSku $AppServiceSku -PoolDtuMax $PoolDtuMax -SeederPreset $SeederPreset `
    -BuildId $BuildId -Commit $Commit -Branch $Branch -RunStartedAt $RunStartedAt
if ($rows.Count -eq 0) { Write-Warning "No client metric rows parsed from $ResultsDir." }

# Blob path mirrors publish-load-test-results.ps1 with a 'client/' top-level prefix.
# Parse to UTC so the folder's calendar day matches the ingested row's TimeGenerated
# (also UTC-normalized) near midnight, and TryParse so a blank/malformed
# RunStartedAt degrades to "today (UTC)" instead of throwing and aborting the upload.
$pipelineStarted = [DateTime]::MinValue
if (-not [DateTime]::TryParse($RunStartedAt, [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$pipelineStarted)) {
    $pipelineStarted = (Get-Date).ToUniversalTime()
    Write-Warning "RunStartedAt '$RunStartedAt' unparseable - using current UTC date for the blob path."
}
$datePart        = $pipelineStarted.ToString("yyyy-MM-dd", [System.Globalization.CultureInfo]::InvariantCulture)
$majorVersion    = (Get-UmbracoMajor $UmbracoVersion).ToString()
$blobPrefix      = "client/$majorVersion/$UmbracoVersion/$Tier/${datePart}_$BuildId"

$summaryFile = Join-Path (Split-Path -Parent $ResultsDir) "client-summary.ndjson"
$rows | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 5 } | Out-File -FilePath $summaryFile -Encoding utf8

$storageKey = Get-StorageAccountKey -StorageAccountName $StorageAccountName -ResourceGroupName $HistoryResourceGroup
Write-Host "Uploading to https://$StorageAccountName.blob.core.windows.net/$ContainerName/$blobPrefix/"
az storage blob upload --account-name $StorageAccountName --account-key $storageKey `
    --container-name $ContainerName --file $summaryFile --name "$blobPrefix/summary.ndjson" --overwrite | Out-Null
az storage blob upload-batch --account-name $StorageAccountName --account-key $storageKey `
    --destination $ContainerName --destination-path "$blobPrefix/raw" --source $ResultsDir --pattern "*.ndjson" --overwrite | Out-Null

Send-ClientRowsToLogAnalytics -Rows $rows
Write-Host "Published $($rows.Count) client metric row(s)."
