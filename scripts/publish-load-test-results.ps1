#requires -Version 7.3

# Publish load test results to history storage:
#   {scenario}/{major}/{umbracoVersion}/{tier}/{yyyy-MM-dd}_{buildId}/summary.ndjson  (one row per Locust task)
#   {scenario}/{major}/{umbracoVersion}/{tier}/{yyyy-MM-dd}_{buildId}/raw/...         (full load test artifact dump)
#
# Scenario is top-level because it defines what's *comparable*: different scenarios
# hit different endpoints / seed different data, so their numbers can't be compared.
# Within a scenario, version and tier are the pivots you actually want to sweep.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$ResultsDir,
    [Parameter(Mandatory = $true)] [string]$HistoryResourceGroup,
    [Parameter(Mandatory = $true)] [string]$StorageAccountName,
    [Parameter(Mandatory = $true)] [string]$ContainerName,

    [Parameter(Mandatory = $true)] [string]$BuildId,
    [Parameter(Mandatory = $true)] [string]$Commit,
    [Parameter(Mandatory = $true)] [string]$Branch,
    [Parameter(Mandatory = $true)] [string]$RunStartedAt,

    [Parameter(Mandatory = $true)] [string]$UmbracoVersion,
    [Parameter(Mandatory = $true)] [string]$DotNetVersion,
    [Parameter(Mandatory = $true)] [string]$AppServiceSku,
    [Parameter(Mandatory = $true)] [int]$PoolDtuMax,
    [Parameter(Mandatory = $true)] [string]$SeederPreset,
    [Parameter(Mandatory = $true)] [string]$Tier,
    [Parameter(Mandatory = $true)] [string]$Scenario,
    [Parameter(Mandatory = $true)] [int]$UserCount,
    [Parameter(Mandatory = $true)] [int]$SpawnRate,
    [Parameter(Mandatory = $true)] [int]$DurationSeconds,
    [Parameter(Mandatory = $true)] [string]$SkipWarmup,
    [Parameter(Mandatory = $true)] [string]$TestCaseId,

    # Effective VU ramp-up window in seconds (prepare-test-cases.ps1's resolved
    # rampTime - already defaults to UserCount when the queue-time value was 0).
    # Excluded from percentile/error/throughput stats: during ramp-up, load is
    # below target so those samples are systematically easier than steady-state.
    # LoadProfile == 'ramp' disables the exclusion - that profile's whole point
    # is the climb, there's no separate steady state to isolate it from.
    [Parameter(Mandatory = $true)] [int]$RampTimeSeconds,
    [Parameter(Mandatory = $true)] [string]$LoadProfile,

    # Server-side metric query window + resource IDs. Queried via Azure Monitor
    # and injected into row metadata alongside the client-side latencies.
    # Empty is allowed for these three: a tier that failed before its load
    # test ran (warm-up, config generation) has no window and no resource id
    # yet, and still needs its no_results_dir placeholder row published - the
    # window guard below skips the metric queries when they're empty.
    [Parameter(Mandatory = $true)] [AllowEmptyString()] [string]$LoadTestStartTime,
    [Parameter(Mandatory = $true)] [AllowEmptyString()] [string]$LoadTestEndTime,
    [Parameter(Mandatory = $true)] [AllowEmptyString()] [string]$AppServiceResourceId,
    [Parameter(Mandatory = $true)] [string]$AppServicePlanResourceId,
    [Parameter(Mandatory = $true)] [string]$SqlDatabaseResourceId,

    # Seeder duration in seconds, captured by install-umbraco-cms-on-appservice.ps1
    # and surfaced via the load-test-job template. Optional — empty/blank means
    # the seeder didn't complete (Skipped, Failed, TimedOut, or pre-feature run);
    # the field is then omitted from the row instead of being written as 0.
    [string]$SeederDurationSeconds = "",

    # Counts from the seeder inventory (what the site actually holds), captured
    # by the warm-up step in load-test-job.yml. Optional - blank when warm-up
    # was skipped or the inventory probe failed; the fields are then null.
    [string]$SeededContentTotal = "",
    [string]$SeededRootSections = "",
    [string]$SeededMediaImages = "",
    [string]$SeededMediaFiles = "",

    # How the seeder ended at provision time (Completed, CompletedWithErrors,
    # ...), from the same result the duration comes from. Blank when unknown.
    [string]$SeederStatus = "",

    # The exact builds deployed, as the DLLs carry them ("17.8.2+6085291"),
    # and the SDK that built the site. From the install script's result file.
    # Blank when unknown.
    [string]$UmbracoBuild = "",
    [string]$SeederBuild = "",
    [string]$SdkVersion = "",

    # JMeter test plan stem (e.g. 'ViewHomePage', 'MemberLogin'). Empty for
    # frontend (Locust) runs and the single-.jmx legacy backoffice path. When
    # set, the publish step (a) suffixes the blob path with the .jmx stem so
    # parallel .jmx publishes in the same pipeline don't overwrite each other,
    # and (b) tags every LA row with jmeter_test_name so the dashboard can
    # separate per-.jmx samplers when (and if) the DCR column is added.
    [string]$JmeterTestName = "",

    # Optional Logs Ingestion API target. When DceUri + DcrImmutableId + the
    # SUMMARY stream name are provided, the script POSTs each summary row to
    # the Log Analytics custom table in addition to the blob upload (the
    # Workbook reads from there). Provisioned by ensure-monitoring-infra.ps1 —
    # that script prints all four values.
    [string]$LogAnalyticsDceUri,
    [string]$LogAnalyticsDcrImmutableId,
    [string]$LogAnalyticsStreamName,
    # When also set, per-minute Azure Monitor datapoints (plan CPU/memory, SQL
    # DTU/CPU/log-write/physical-reads, HTTP 4xx/5xx) are POSTed to a second LA
    # custom table (LoadTestSeries_CL) for the dashboard's per-run drill-down.
    # Empty (default) skips the series mirror but keeps the summary mirror.
    [string]$LogAnalyticsSeriesStreamName
)

$ErrorActionPreference = "Stop"

# Make native commands (az CLI) honour $ErrorActionPreference so a failed blob upload
# fails the publish step instead of silently exiting 0. Requires pwsh 7.3+.
$PSNativeCommandUseErrorActionPreference = $true

. "$PSScriptRoot/_helpers.ps1"

# Bump whenever a change alters HOW published numbers are computed (not the
# product code under test) - e.g. this value's introduction coincides with
# excluding the VU ramp-up window from percentile/error/throughput stats.
# check-regression.ps1 only baselines a candidate against prior runs with a
# matching value, so a methodology change reads as "insufficient history" for
# a few runs instead of a misleading regression/improvement verdict.
#   1 - VU ramp-up window excluded from percentile/error/throughput stats.
#   2 - frontend ramp derived from users/spawn (Locust's real ramp) instead of
#       rampTime, which is JMeter-only and up to 50x longer.
#   3 - frontend only: the settle-in period after the ramp is excluded too (the
#       first 60 s of the run, at most a quarter of it), and the result file's
#       timeStamp is read as the request's end, which it is for Locust runs.
#   4 (frontend) / 2 (backoffice) - not a change in computation: from here the
#       site runs on a 64-bit worker with Umbraco's recommended Azure Web Apps settings (Examine
#       indexes and temp files off the remote file share; see
#       Terraform/modules/umbraco/versions/main.tf). Every number is measured
#       on a different setup than before, and this is the one value that keeps
#       earlier runs out of the same medians and baselines.
#   5 (frontend) / 3 (backoffice) - again a change of setup, not of
#       computation: back to a 32-bit worker (the azurerm provider's default), keeping
#       the Azure Web Apps settings that came in with 4 / 2.
#   6 (frontend only) - latency statistics (percentiles, avg, min, max) are
#       taken over successful requests only; failures still count in
#       request_count, failure_count and error_rate. The load test now runs a
#       settle-in period before the measured window (Get-SettleInSeconds:
#       300 s for standard, 30 s for smoke, none for ramp or a
#       cold-start run) and duration_seconds is the measured window, where
#       before the first 60 s of the duration were left out; the standard
#       profile measures 600 s instead of 240 s. The plan_/sql_/app_ summary
#       columns cover the measured window only. Backoffice is unchanged and
#       stays at 3: its rows are Transaction Controllers, whose success flag
#       is not reliable enough to select samples by.
# Scoped per workload: 2 and 3 only changed how frontend numbers are computed,
# so backoffice rows skipped them and kept their baselines instead of reporting
# "insufficient history" for a change that never touched them.
$MethodologyVersion = if ($JmeterTestName) { 3 } else { 6 }

# $(System.PipelineStartTime) is space-separated ("2026-06-15 13:45:30+00:00");
# LA's Logs Ingestion API rejects that on a datetime column with a 400. Normalize
# once so run_started_at and the per-row TimeGenerated both ingest. (The blob date
# parse below tolerates ISO too.)
$RunStartedAt = ConvertTo-IsoUtc $RunStartedAt

# The seeder build this run installed: the same map, from the same commit, that
# install-umbraco-cms-on-appservice.ps1 read at provision time. Best-effort - a
# missing or unreadable map records 'unknown' rather than losing the run's rows.
# Not empty: an empty value reads as a row from before the column existed and
# is matched to that major's old seeder build ($LegacySeederBuilds in
# _history-helpers.ps1), which would compare this run with runs on other content.
$seederPackageVersion = 'unknown'
try {
    $seederMap = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'seeder-versions.json') -Raw | ConvertFrom-Json -AsHashtable
    # Plain split, not Get-UmbracoMajor: that one ends the script on a bad
    # version string, and this lookup must never cost the run its rows.
    $mapped = [string]$seederMap[($UmbracoVersion -split '\.')[0]]
    if ($mapped) { $seederPackageVersion = $mapped }
    else { Write-Warning "seeder-versions.json has no entry for Umbraco $UmbracoVersion; seeder_package_version will be 'unknown'." }
} catch {
    Write-Warning "Couldn't read the seeder build from seeder-versions.json: $($_.Exception.Message). seeder_package_version will be 'unknown'."
}

# The processor the site ran on, from the Heartbeat's start-up line in the
# Umbraco log the job saved beside the results (umbraco-logs/). The latest such
# line by its own timestamp is the process that served the load test: the log
# files are named UmbracoTraceLog.<machine>.<date>.json, so after a site moved
# to another worker the file sorting last by name can be the older machine's.
# Null for other scenarios, whose sites do not log it. Best-effort, like the
# seeder build above.
# The region the site ran in, from its App Service plan. Best-effort: null
# when it cannot be read (Get-RegionKey then assumes West Europe).
$region = $null
try {
    $location = az resource show --ids $AppServicePlanResourceId --query location -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $location) { $region = ([string]$location).Trim() }
} catch {
    $region = $null
}

$processor = $null
try {
    $logDir = Join-Path $ResultsDir 'umbraco-logs'
    if (Test-Path -LiteralPath $logDir) {
        $latestStart = [datetime]::MinValue
        foreach ($logFile in @(Get-ChildItem -LiteralPath $logDir -Filter 'UmbracoTraceLog*.json' -File)) {
            foreach ($line in [System.IO.File]::ReadLines($logFile.FullName)) {
                if (-not $line.Contains('LoadTestHeartbeat started:')) { continue }
                $entry = $line | ConvertFrom-Json
                $p = [string]$entry.Processor
                $at = ([datetime]$entry.'@t').ToUniversalTime()
                if ($p -and $at -ge $latestStart) { $processor = $p; $latestStart = $at }
            }
        }
    }
} catch {
    Write-Warning "Couldn't read the processor from the saved Umbraco log: $($_.Exception.Message). processor will be empty."
}

# Carried into every row so cross-run queries don't need joins.
$metadata = [ordered]@{
    run_id               = $BuildId
    methodology_version  = $MethodologyVersion
    test_case_id     = $TestCaseId
    commit           = $Commit
    branch           = $Branch
    run_started_at   = $RunStartedAt
    umbraco_version  = $UmbracoVersion
    dotnet_version   = $DotNetVersion
    app_service_sku  = $AppServiceSku
    pool_dtu_max     = $PoolDtuMax
    seeder_preset    = $SeederPreset
    seeder_package_version = $seederPackageVersion
    processor        = $processor
    region           = $region
    # Null when unknown. Anything but 'Completed' means the site may not hold
    # the content the seeded_* counts and the preset suggest.
    seeder_status    = if ([string]::IsNullOrWhiteSpace($SeederStatus)) { $null } else { $SeederStatus }
    # umbraco_version is what was asked for; these are what was deployed. A
    # nightly or a re-tagged release can only be told apart by them.
    umbraco_build    = if ([string]::IsNullOrWhiteSpace($UmbracoBuild)) { $null } else { $UmbracoBuild }
    seeder_build     = if ([string]::IsNullOrWhiteSpace($SeederBuild)) { $null } else { $SeederBuild }
    sdk_version      = if ([string]::IsNullOrWhiteSpace($SdkVersion)) { $null } else { $SdkVersion }
    # The profile by name. users/spawn/duration identify the load, but two
    # profiles can share a duration, and readers should not have to infer it.
    load_profile     = if ([string]::IsNullOrWhiteSpace($LoadProfile)) { $null } else { $LoadProfile }
    infra_tier       = $Tier
    # Null (rather than 0) when the seeder didn't complete (Skipped, Failed,
    # TimedOut, or pre-feature run) — KQL percentile/avg ignore nulls, so
    # Skipped/Failed runs don't drag the median toward 0. ConvertTo-DoubleOrNull
    # (_helpers) invariant-culture TryParses: empty/malformed (or a comma-decimal
    # agent locale) degrades to $null instead of throwing under -ErrorAction Stop
    # and killing the publish before any row is written.
    seeder_duration_seconds = ConvertTo-DoubleOrNull $SeederDurationSeconds
    # Null (not 0) when unknown, for the same reason as the duration above: a 0
    # would read as "seeded nothing" rather than "not captured".
    seeded_content_total = ConvertTo-IntOrNull $SeededContentTotal
    seeded_root_sections = ConvertTo-IntOrNull $SeededRootSections
    seeded_media_images  = ConvertTo-IntOrNull $SeededMediaImages
    seeded_media_files   = ConvertTo-IntOrNull $SeededMediaFiles
    scenario         = $Scenario
    user_count       = $UserCount
    spawn_rate       = $SpawnRate
    duration_seconds = $DurationSeconds
    # Schema name stays `cold_start` — it describes the test condition
    # (was warmup skipped, i.e. cold-start exercised). $SkipWarmup is the
    # procedural pipeline-side phrasing; both mean the same boolean.
    # Tolerant parse: the pipeline passes 'True'/'False', but any other/empty
    # value should degrade to $false, not hard-throw the whole publish before a
    # single row is emitted (which [bool]::Parse would do under -ErrorAction Stop).
    cold_start       = ($SkipWarmup -ieq 'true')
}

# Carry the .jmx stem on every row so future dashboard queries can split
# per-.jmx data. Stays empty for Locust runs — KQL `isnotempty()` filters
# pick out backoffice rows when needed.
if (-not [string]::IsNullOrWhiteSpace($JmeterTestName)) {
    $metadata.jmeter_test_name = $JmeterTestName
}

# Server-side metrics from Azure Monitor over the load-test window. Latency-only
# data can't tell you whether p99 regressed because of code, SQL DTU saturation,
# or App Service CPU pegging — these fields close that gap. When the metric
# query fails (network, missing role, no data points yet due to ingestion lag),
# warn and continue with client-side metrics only; don't fail the whole publish.
function Get-MetricSummary {
    param(
        [Parameter(Mandatory)] [string]$ResourceId,
        [Parameter(Mandatory)] [string[]]$Metrics,
        [Parameter(Mandatory)] [string]$StartTime,
        [Parameter(Mandatory)] [string]$EndTime,
        # Optional prefix on returned series metric_name (e.g. 'plan' →
        # 'plan_CpuPercentage'). Summary keys still come back unprefixed so the
        # caller does its own `plan_*` prefixing of $metadata, matching prior
        # behaviour and the DCR column names on LoadTestSummary_CL.
        [string]$Prefix = '',
        # Aggregation to request from Azure Monitor. CPU/DTU are gauges → Average
        # (the default). Count metrics like Http5xx/Http4xx are only meaningful as
        # Total: their Average is a near-zero per-minute mean and is inconsistent
        # with the ALT appComponents config, which registers them as Total. Azure
        # Monitor names the per-point property after the aggregation, so we read
        # $_.$aggProp rather than a hardcoded .average.
        [ValidateSet('Average', 'Total', 'Maximum', 'Minimum', 'Count')]
        [string]$Aggregation = 'Average',
        # For diagnostics nothing else depends on: an empty or failed query is
        # written to the log but does not raise a pipeline warning.
        [switch]$Optional,
        # PT1M by default (SQL DTU/CPU and HTTP error counts publish at that
        # resolution). Pass '' to omit --interval and let Azure Monitor pick the
        # metric's native granularity instead - needed for metrics whose native
        # resolution is coarser than 1 minute (e.g. serverfarms CpuPercentage/
        # MemoryPercentage, confirmed live: requesting PT1M got 12 data-point
        # slots back with errorCode=Success but every one's 'average' null,
        # because none of the 1-minute buckets aligned with the metric's actual
        # sampling interval).
        [string]$Interval = 'PT1M'
    )
    $aggProp = $Aggregation.ToLowerInvariant()
    $summary = @{}
    $series  = New-Object System.Collections.Generic.List[object]
    try {
        $intervalArgs = if ($Interval) { @('--interval', $Interval) } else { @() }
        $json = az monitor metrics list `
            --resource $ResourceId `
            --metric ($Metrics -join ',') `
            --aggregation $Aggregation `
            --start-time $StartTime `
            --end-time $EndTime `
            @intervalArgs `
            -o json
        $data = $json | ConvertFrom-Json
        foreach ($metric in $data.value) {
            $name = $metric.name.value
            $prefixedName = if ($Prefix) { "${Prefix}_${name}" } else { $name }
            # Flatten across every timeseries entry, not just [0]. Azure Monitor
            # emits one timeseries per dimensioned instance — e.g. a P1v3 plan
            # with worker_count > 1, or a SQL DB with read replicas — and reading
            # only [0] under-samples by (N-1)/N. _avg is the mean across all
            # (instance × minute) points; _max is the peak load on any instance
            # at any minute (the saturation lens).
            $points = @($metric.timeseries | ForEach-Object { $_.data } |
                Where-Object { $null -ne $_.$aggProp })
            if ($points.Count -eq 0) {
                $summary["${name}_avg"] = $null
                $summary["${name}_max"] = $null
                # Surface as a warning too — AzMon returning success + zero
                # datapoints is the silent failure mode (e.g. VM hadn't started
                # emitting yet, wrong time window). Without this the column
                # just shows blank in the dashboard with no clue why.
                #
                # errorCode/errormessage are per-metric fields in AzMon's response
                # (distinct from an empty-but-successful result) - capturing them,
                # plus whether any raw timeseries/data entries exist at all, turns
                # a recurring "0 datapoints" into a diagnosable signal instead of a
                # repeated guess: errorCode != Success is an API-level problem, a
                # non-empty timeseries with 0 usable points is an aggregation-name
                # mismatch, and truly empty timeseries is the only case that still
                # looks like propagation lag.
                $rawTimeseriesCount = @($metric.timeseries).Count
                $rawDataPointCount  = @($metric.timeseries | ForEach-Object { $_.data } | Where-Object { $_ }).Count
                $errorCode = if ($metric.errorCode) { [string]$metric.errorCode } else { "n/a" }
                $errorDetail = if ($metric.errormessage) { " errormessage=`"$($metric.errormessage)`"" } else { "" }
                $msg = "Azure Monitor returned 0 datapoints for $name on $ResourceId over [$StartTime, $EndTime] - column will be null. errorCode=$errorCode$errorDetail timeseries=$rawTimeseriesCount rawDataPoints=$rawDataPointCount (aggregation=$Aggregation)."
                if ($Optional) { Write-Host "(optional metric) $msg" }
                else {
                    Write-Warning $msg
                    Write-Host "##vso[task.logissue type=warning]$msg"
                }
                continue
            }
            # Per-minute points retained for LoadTestSeries_CL. The summary
            # scalars (avg/max) are still computed for LoadTestSummary_CL so
            # both views stay populated even on a series-ingest failure.
            foreach ($p in $points) {
                $series.Add([pscustomobject]@{
                    # ISO UTC, like the client latency points in the same
                    # table. A bare [string] cast gave the agent culture's
                    # 'MM/dd/yyyy HH:mm:ss' with no zone.
                    TimeGenerated = ([datetime]$p.timeStamp).ToUniversalTime().ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
                    metric_name   = $prefixedName
                    value         = [double]$p.$aggProp
                })
            }
            $values = @($points | ForEach-Object { [double]$_.$aggProp })
            $summary["${name}_avg"] = [math]::Round((($values | Measure-Object -Average).Average), 2)
            $summary["${name}_max"] = [math]::Round((($values | Measure-Object -Maximum).Maximum), 2)
        }
    } catch {
        # Surface to BOTH the task log AND the AzDO summary panel — silent
        # Write-Warning blends into the log and a partial-metrics gap (e.g.
        # plan_* missing while sql_*/app_* populate) drifts unnoticed for
        # multiple runs.
        $msg = "Azure Monitor query failed for $ResourceId : $($_.Exception.Message)"
        if ($Optional) { Write-Host "(optional metric) $msg" }
        else {
            Write-Warning $msg
            Write-Host "##vso[task.logissue type=warning]$msg"
        }
    }
    return @{ Summary = $summary; Series = $series }
}

# Parse the load-test window into a length in seconds. Returns 0 if either
# timestamp is missing or unparseable — callers compare against a minimum
# threshold to decide whether the window is usable for Azure Monitor queries.
# Tolerant by design: an ALT fast-failure produces empty timestamps; we want
# the caller's "window unusable" branch, not a hard throw.
function Get-WindowSeconds {
    param(
        # AllowEmptyString: PowerShell rejects "" for a mandatory string before
        # the body runs, so without it the "tolerant by design" try/catch below
        # was never reached for the very case it documents - an empty timestamp
        # threw a binding error and took the placeholder row with it.
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$StartTime,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$EndTime
    )
    try {
        $start = [datetime]::Parse($StartTime, [System.Globalization.CultureInfo]::InvariantCulture)
        $end   = [datetime]::Parse($EndTime,   [System.Globalization.CultureInfo]::InvariantCulture)
        return ($end - $start).TotalSeconds
    } catch {
        Write-Verbose "Failed to parse load-test window: $($_.Exception.Message)"
        return 0
    }
}

# Logs Ingestion API mirror. Used for both happy-path rows and the early-exit
# no_results_dir case below; keeping it as a function avoids duplicating the
# token/POST/error-handling boilerplate in two places.

# In the pipeline the Log Analytics target is always passed, so an empty one
# means the monitoring stage failed: the load tests still run (blob history is
# the record, and provisioning is not thrown away), but the gap must not be
# silent, or the build is simply missing from the workbook. Run locally without
# a target, this is expected and only noted.
function Write-NotSentToLogAnalytics([string]$What) {
    if ($env:TF_BUILD) {
        Write-Host "##vso[task.logissue type=warning]$What not sent to Log Analytics: no ingestion endpoint (did 'Ensure monitoring infrastructure' fail?). The run is in blob history; replay it with scripts/backfill-monitoring.ps1 once monitoring is fixed."
    } else {
        Write-Host "No Log Analytics target given - $What not sent."
    }
}

function Send-RowsToLogAnalytics {
    param([Parameter(Mandatory)] [object[]]$Rows)
    if (-not ($LogAnalyticsDceUri -and $LogAnalyticsDcrImmutableId -and $LogAnalyticsStreamName)) {
        Write-NotSentToLogAnalytics 'summary rows'
        return
    }
    Write-Host ""
    Write-Host "Posting $($Rows.Count) row(s) to Log Analytics ($LogAnalyticsStreamName)"
    try {
        $token = az account get-access-token --resource https://monitor.azure.com --query accessToken -o tsv
        # The DCR expects TimeGenerated on every row; carry the run start time so
        # all per-sampler rows of one run share a single point on the time axis.
        $ingestRows = $Rows | ForEach-Object {
            $row = $_ | Select-Object *
            $row | Add-Member -NotePropertyName TimeGenerated -NotePropertyValue $RunStartedAt -Force
            $row
        }
        # -AsArray forces array shape even for a single row; the Logs Ingestion API
        # rejects a bare JSON object.
        $body = ConvertTo-Json -InputObject @($ingestRows) -Depth 5 -Compress -AsArray
        $url  = "$LogAnalyticsDceUri/dataCollectionRules/$LogAnalyticsDcrImmutableId/streams/${LogAnalyticsStreamName}?api-version=2023-01-01"
        Invoke-RestMethod -Uri $url -Method Post -Body $body -ContentType "application/json" `
            -Headers @{ Authorization = "Bearer $token" } | Out-Null
        Write-Host "   ok"
    }
    catch {
        # Surface to BOTH the task log and the AzDO summary panel so a stretch
        # of silent partial-publish failures actually gets noticed before the
        # Workbook starts looking stale. Pipeline still succeeds (continueOnError
        # on the publish task) — the issue surfaces as a warning, not a fail.
        # $_.ErrorDetails.Message carries the API response body, which names the
        # rejected field (e.g. an invalid datetime) — the bare status line doesn't.
        $detail = if ($_.ErrorDetails.Message) { " Body: $($_.ErrorDetails.Message)" } else { "" }
        $msg = "Log Analytics ingestion failed: $($_.Exception.Message).$detail Blob upload (if any) remains the source of truth."
        Write-Warning $msg
        Write-Host "##vso[task.logissue type=warning]$msg"
    }
}

# Per-minute time-series sender. Posts one row per (metric × minute) to the
# companion LoadTestSeries_CL table for the workbook's per-run drill-down.
# Gated on $LogAnalyticsSeriesStreamName so the summary mirror can be enabled
# without forcing the series mirror (early adopters, ingestion-cost caution).
# Same defensive posture as Send-RowsToLogAnalytics: failure warns and continues;
# the summary scalars (plan_*/sql_*/app_* in LoadTestSummary_CL) remain
# authoritative for capacity verdicts.
function Send-SeriesToLogAnalytics {
    # AllowEmptyCollection because the window guard above legitimately produces
    # zero points when the test fast-failed — without this attribute,
    # PowerShell's strict array binding rejects empty arrays BEFORE the function
    # body's early-return can fire, crashing the publish step (Bug B from the
    # first end-to-end run, exposed when a downstream .jmx iteration had a
    # ~2-second unusable window after an ALT validation failure).
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Points)
    if (-not ($LogAnalyticsDceUri -and $LogAnalyticsDcrImmutableId -and $LogAnalyticsSeriesStreamName)) {
        Write-NotSentToLogAnalytics 'per-minute series'
        return
    }
    if ($Points.Count -eq 0) { return }
    Write-Host ""
    Write-Host "Posting $($Points.Count) per-minute series row(s) to Log Analytics ($LogAnalyticsSeriesStreamName)"
    try {
        $token = az account get-access-token --resource https://monitor.azure.com --query accessToken -o tsv
        # Hydrate each point with run-level context. TimeGenerated comes from
        # the Azure Monitor datapoint timestamp (not the run start) so the
        # workbook's time-series chart renders true minute-by-minute.
        $rows = $Points | ForEach-Object {
            [pscustomobject]@{
                TimeGenerated     = [string]$_.TimeGenerated
                run_id            = [string]$BuildId
                scenario          = [string]$Scenario
                umbraco_version   = [string]$UmbracoVersion
                infra_tier        = [string]$Tier
                # Keeps the per-minute table queryable by .jmx for backoffice
                # runs. Empty string for Locust runs and pre-feature backoffice
                # rows; KQL `isnotempty()` separates them.
                jmeter_test_name  = [string]$JmeterTestName
                metric_name       = [string]$_.metric_name
                value             = [double]$_.value
            }
        }
        $body = ConvertTo-Json -InputObject @($rows) -Depth 5 -Compress -AsArray
        $url  = "$LogAnalyticsDceUri/dataCollectionRules/$LogAnalyticsDcrImmutableId/streams/${LogAnalyticsSeriesStreamName}?api-version=2023-01-01"
        Invoke-RestMethod -Uri $url -Method Post -Body $body -ContentType "application/json" `
            -Headers @{ Authorization = "Bearer $token" } | Out-Null
        Write-Host "   ok"
    }
    catch {
        $detail = if ($_.ErrorDetails.Message) { " Body: $($_.ErrorDetails.Message)" } else { "" }
        $msg = "Log Analytics series ingestion failed: $($_.Exception.Message).$detail Summary scalars (plan_*/sql_*/app_*) are still in LoadTestSummary_CL."
        Write-Warning $msg
        Write-Host "##vso[task.logissue type=warning]$msg"
    }
}

# A missing results dir (e.g. AzureLoadTest@1 fast-failed before producing any
# artifacts) still needs a placeholder row published - Get-ChildItem below
# already tolerates a missing path via -ErrorAction SilentlyContinue and falls
# through to the "no engine_results.csv found" branch, which sets parse_status
# accordingly (see $resultsDirExists there). This used to exit right after
# posting a Log Analytics-only row, which made the failure invisible to every
# blob-storage-only consumer (Get-HistoryCells, compare-runs.ps1,
# show-trends.ps1) - the same failure this script already handles fine when a
# results dir exists but yields no engine_results.csv (parse_status
# "no_metrics", which DOES reach blob storage below). Tracked here so the raw-
# artifact upload near the end (which needs a real path) can be skipped.
$resultsDirExists = Test-Path $ResultsDir
if (-not $resultsDirExists) {
    Write-Warning "Results dir '$ResultsDir' not found - will emit a metadata-only placeholder row to Log Analytics AND blob history (parse_status 'no_results_dir'), instead of vanishing from history entirely."
}

# ALT emits engine{N}_results.csv (JMeter format) — raw per-request data, one
# row per HTTP call. Header: timeStamp, elapsed, label, responseCode,
# responseMessage, threadName, dataType, success, failureMessage, ...
# Multi-engine runs produce one CSV per engine; we aggregate across all of them.
# Get-Pct and Parse-JmeterCsv are provided by _helpers.ps1.

# Window guard. AzureLoadTest@1 has continueOnError: true; on a fast failure
# (engine provisioning, auth) the captured window is just seconds, and querying
# Azure Monitor over it yields null/near-zero metrics that pollute the Workbook
# trend lines. When the window is unusably short (or empty — start-capture step
# never ran), skip the metric query entirely so plan_/sql_/app_ fields stay
# absent from the row instead of present-but-null.
$windowSec    = Get-WindowSeconds -StartTime $LoadTestStartTime -EndTime $LoadTestEndTime
$minWindowSec = 30

# Initialised here so the post-loop Send-SeriesToLogAnalytics call always has
# something to enumerate, even when the window-guard branch skips the queries.
$seriesPoints = New-Object System.Collections.Generic.List[object]

Write-Host ""
if ($windowSec -ge $minWindowSec) {
    Write-Host "Querying Azure Monitor for server-side metrics over [$LoadTestStartTime, $LoadTestEndTime] ($([int]$windowSec)s)..."

    $planResult = Get-MetricSummary `
        -ResourceId $AppServicePlanResourceId `
        -Metrics @("CpuPercentage", "MemoryPercentage") `
        -StartTime $LoadTestStartTime -EndTime $LoadTestEndTime `
        -Prefix 'plan' `
        -Interval ''
    foreach ($k in $planResult.Summary.Keys) { $metadata["plan_$k"] = $planResult.Summary[$k] }
    foreach ($p in $planResult.Series) { $seriesPoints.Add($p) }

    $sqlResult = Get-MetricSummary `
        -ResourceId $SqlDatabaseResourceId `
        -Metrics @("dtu_consumption_percent", "cpu_percent", "log_write_percent", "physical_data_read_percent") `
        -StartTime $LoadTestStartTime -EndTime $LoadTestEndTime `
        -Prefix 'sql'
    foreach ($k in $sqlResult.Summary.Keys) { $metadata["sql_$k"] = $sqlResult.Summary[$k] }
    foreach ($p in $sqlResult.Series) { $seriesPoints.Add($p) }

    $appResult = Get-MetricSummary `
        -ResourceId $AppServiceResourceId `
        -Metrics @("Http5xx", "Http4xx") `
        -StartTime $LoadTestStartTime -EndTime $LoadTestEndTime `
        -Prefix 'app' `
        -Aggregation Total
    foreach ($k in $appResult.Summary.Keys) { $metadata["app_$k"] = $appResult.Summary[$k] }
    foreach ($p in $appResult.Series) { $seriesPoints.Add($p) }

    # Per-minute diagnostics of the worker process, for the series table only
    # (no summary columns): what the server was doing in a minute where the
    # client saw a stall. A whole-site pause of ~10 s was seen on Standard (run
    # 305559) with nothing recorded that could tell garbage collection from
    # queueing from the network. Separate queries, so a metric this app does
    # not emit cannot take the Http5xx/Http4xx columns above down with it.
    # Names and aggregations as listed for Microsoft.Web/sites:
    # https://learn.microsoft.com/azure/azure-monitor/reference/supported-metrics/microsoft-web-sites-metrics
    # Gen0/1/2Collections are deliberately not collected: build 305676 reported
    # 0 for every minute under ~1,400 requests a minute on both tiers, so they
    # say nothing about this app.
    foreach ($diag in @(
            @{ Aggregation = 'Average'; Metrics = @('HttpResponseTime', 'PrivateBytes', 'Threads', 'RequestsInApplicationQueue') },
            @{ Aggregation = 'Total';   Metrics = @('CpuTime', 'Requests') })) {
        $diagResult = Get-MetricSummary `
            -ResourceId $AppServiceResourceId `
            -Metrics $diag.Metrics `
            -StartTime $LoadTestStartTime -EndTime $LoadTestEndTime `
            -Prefix 'app' `
            -Aggregation $diag.Aggregation `
            -Optional
        foreach ($p in $diagResult.Series) { $seriesPoints.Add($p) }
    }

}
else {
    Write-Warning "Test window unusable ($([int]$windowSec)s; start='$LoadTestStartTime', end='$LoadTestEndTime') - skipping Azure Monitor metric query. Most likely cause: AzureLoadTest@1 fast-failed (e.g. engine provisioning, auth)."
}

# ALT emits engine{N}_results.csv (JMeter format) — raw per-request data, one
# row per HTTP call. Header: timeStamp, elapsed, label, responseCode,
# responseMessage, threadName, dataType, success, failureMessage, ...
# Multi-engine runs produce one CSV per engine; we aggregate across all of them.
# Get-Pct and Parse-JmeterCsv are provided by _helpers.ps1.

$rows = @()

# Azure Load Testing's task downloads run artifacts as results.zip (and
# report.zip) and doesn't unpack them. The engine*_results.csv we scan for
# below lives INSIDE results.zip, so without this expansion every run
# would silently fall through to parse_status="no_metrics" and produce a
# metadata-only NDJSON row with no latency data.
$resultsZips = @(Get-ChildItem -Path $ResultsDir -Recurse -Filter "results.zip" -File -ErrorAction SilentlyContinue)
foreach ($zip in $resultsZips) {
    $dest = Join-Path $zip.Directory.FullName ($zip.BaseName + "-extracted")
    if (-not (Test-Path $dest)) {
        Expand-Archive -Path $zip.FullName -DestinationPath $dest -Force
        Write-Host "Extracted $($zip.Name) to $dest"
    }
}

$engineFiles = @(Get-ChildItem -Path $ResultsDir -Recurse -Filter "engine*_results.csv" -File -ErrorAction SilentlyContinue)
if ($engineFiles.Count -gt 0) {
    Write-Host "Parsing $($engineFiles.Count) engine result file(s) (JMeter format):"
    $engineFiles | ForEach-Object { Write-Host "  - $($_.FullName)" }
    $metadata.parse_status = "ok"

    # Backoffice (JMeter) runs always set $JmeterTestName (the .jmx stem),
    # while frontend (Locust) runs leave it empty. Use that as the signal to
    # flip Parse-JmeterCsv into TC-only mode so the workbook shows the
    # "01. <step>" transaction-controller rows instead of the dozens of
    # underlying GET/POST sampler rows per .jmx.
    $onlyTC = -not [string]::IsNullOrWhiteSpace($JmeterTestName)

    # Ramp-up cutoff (epoch ms), passed to Parse-JmeterCsv so ramp-window samples
    # are excluded from every stat. Anchored to the engines' OWN first request
    # timestamp (discovered via an unfiltered first pass below), not the
    # pipeline's LoadTestStartTime - AzureLoadTest@1 still has to provision
    # engines and dispatch the test plan after that's captured, and that
    # dispatch lag (tens of seconds, plausibly the same order as the ramp
    # window itself) would otherwise misalign the cutoff against when the
    # engine's own ramp actually started. Skipped for the 'ramp' profile (the
    # climb is the point) and left disabled (0) if no engine file has a single
    # usable timestamp - same tolerant posture as Get-WindowSeconds: no
    # reference point means "can't judge the window", not "block publish".
    # rampTime is a JMeter thread-group setting (resolve-run-config.ps1 sets it to
    # the thread count and says so). Locust doesn't use it - it spawns at
    # LOCUST_SPAWN_RATE, so the frontend ramp is users/spawn, an order of
    # magnitude shorter: 5s for standard, not the 50s rampTime carries. Using
    # rampTime for frontend discarded up to half a run's steady-state samples,
    # which widens p99 spread - the opposite of what this exclusion is for.
    $effectiveRampSec = if ($JmeterTestName) {
        $RampTimeSeconds
    } elseif ($SpawnRate -gt 0) {
        [int][math]::Ceiling($UserCount / [double]$SpawnRate)
    } else {
        $RampTimeSeconds
    }

    # Locust result files carry each request's end time (see -TimestampIsEnd).
    $timestampIsEnd = -not $JmeterTestName

    # Frontend only: the settle-in period the load test ran before the measured
    # window (Get-SettleInSeconds in _helpers.ps1, the same value
    # generate-loadtest-config.ps1 added to the run time). Everything that
    # started in it is left out; $DurationSeconds is what remains.
    $settleSec = Get-SettleInSeconds -LoadProfile $LoadProfile -Frontend (-not $JmeterTestName) -ColdStart ($SkipWarmup -ieq 'true')
    $excludeSec = [int][math]::Max($effectiveRampSec, $settleSec)

    # [long]: it is compared with epoch milliseconds below, and a bare 0 is an
    # Int32 - [math]::Max(0, <epoch ms>) then binds to the Int32 overload and
    # throws on the timestamp (every ramp run, which excludes nothing).
    [long]$rampCutoffMs = 0
    if ($LoadProfile -ne 'ramp') {
        $discoveryMinTs = [long]::MaxValue
        foreach ($file in $engineFiles) {
            try {
                $probe = Parse-JmeterCsv -Path $file.FullName -OnlyTransactionControllers:$onlyTC -TimestampIsEnd:$timestampIsEnd
            } catch {
                continue  # Surfaced properly by the real parse pass below.
            }
            if ($null -ne $probe.MinTimestamp -and $probe.MinTimestamp -lt $discoveryMinTs) { $discoveryMinTs = $probe.MinTimestamp }
        }
        if ($discoveryMinTs -ne [long]::MaxValue) {
            $rampCutoffMs = $discoveryMinTs + ([long]$excludeSec * 1000)
        }
    }

    if ($rampCutoffMs -gt 0) {
        $rampBasis = if ($JmeterTestName) { "JMeter ramp_time" } else { "$UserCount VUs / $SpawnRate per s" }
        $settleNote = if ($excludeSec -gt $effectiveRampSec) { " plus settle-in, ${excludeSec}s in all" } else { '' }
        Write-Host "Excluding the first ${excludeSec}s (VU ramp-up ${effectiveRampSec}s: $rampBasis$settleNote, anchored to the engines' first request) from latency/error/throughput stats."
    } elseif ($LoadProfile -eq 'ramp') {
        Write-Host "LoadProfile=ramp - not excluding any ramp-up window (the climb is what this profile measures)."
    } else {
        Write-Warning "No usable sample timestamps in any engine file - can't anchor the ramp-up cutoff, including all samples."
    }

    # Parse each engine CSV via the shared parser (Parse-JmeterCsv in _helpers.ps1);
    # merge the per-label buckets across engines. Single-engine runs trivially
    # become one parse call; multi-engine runs concatenate samples per label.
    $byLabel = @{}
    # Per-minute samples across every engine file, for the latency series.
    $byMinute = @{}
    # Every kept sample's start and elapsed across every engine file, for the
    # whole-site pause count.
    $timelineStart   = New-Object 'System.Collections.Generic.List[long]'
    $timelineElapsed = New-Object 'System.Collections.Generic.List[int]'
    # Sample window across every engine file, for the throughput denominator.
    $spanMinTs = [long]::MaxValue
    $spanMaxTs = [long]::MinValue
    $parsedEngines = 0
    foreach ($file in $engineFiles) {
        # One unreadable/corrupt engine file (e.g. truncated mid-write) must not
        # abort the whole publish - skip it and keep the other engines' data.
        # The row is then marked 'partial_engines', not 'ok': its throughput
        # covers only the engines that were read (half, on a two-engine run),
        # and baselines take 'ok' rows only.
        try {
            $parsed = Parse-JmeterCsv -Path $file.FullName -OnlyTransactionControllers:$onlyTC -RampCutoffMs $rampCutoffMs -CollectPerMinute -CollectTimeline -TimestampIsEnd:$timestampIsEnd
        } catch {
            Write-Host "##vso[task.logissue type=warning]Couldn't parse $($file.Name): $($_.Exception.Message) - skipping it; the row is published as parse_status 'partial_engines' and left out of baselines."
            $metadata.parse_status = 'partial_engines'
            continue
        }
        $parsedEngines++
        foreach ($kv in $parsed.ByLabel.GetEnumerator()) {
            $merged = $byLabel[$kv.Key]
            if (-not $merged) {
                $merged = @{
                    Samples   = (New-Object 'System.Collections.Generic.List[int]')
                    OkSamples = (New-Object 'System.Collections.Generic.List[int]')
                    Errors    = 0
                    OkBytes   = [long]0
                }
                $byLabel[$kv.Key] = $merged
            }
            $merged.Samples.AddRange($kv.Value.Samples)
            $merged.OkSamples.AddRange($kv.Value.OkSamples)
            $merged.Errors  += $kv.Value.Errors
            $merged.OkBytes += $kv.Value.OkBytes
        }
        foreach ($kv in $parsed.ByMinute.GetEnumerator()) {
            if (-not $byMinute.ContainsKey($kv.Key)) {
                $byMinute[$kv.Key] = New-Object 'System.Collections.Generic.List[int]'
            }
            $byMinute[$kv.Key].AddRange($kv.Value)
        }
        $timelineStart.AddRange($parsed.TimelineStart)
        $timelineElapsed.AddRange($parsed.TimelineElapsed)
        if ($null -ne $parsed.MinTimestamp -and $parsed.MinTimestamp -lt $spanMinTs) { $spanMinTs = $parsed.MinTimestamp }
        if ($null -ne $parsed.MaxTimestamp -and $parsed.MaxTimestamp -gt $spanMaxTs) { $spanMaxTs = $parsed.MaxTimestamp }
    }

    # Whole-site pauses (Get-StallWindows in _helpers.ps1), recorded on every
    # row of the run so the reports can say which runs had them: they decide
    # p99 without being a property of the version. The published percentiles
    # still include them - this only counts.
    $stalls = Get-StallWindows -Start $timelineStart.ToArray() -Elapsed $timelineElapsed.ToArray()
    $metadata.stall_count   = $stalls.Count
    $metadata.stall_seconds = [math]::Round((($stalls | Measure-Object -Property Seconds -Sum).Sum), 1)
    if ($stalls.Count -gt 0) {
        $detail = (@($stalls | ForEach-Object { "$($_.Seconds)s at $([DateTimeOffset]::FromUnixTimeMilliseconds($_.StartMs).UtcDateTime.ToString('HH:mm:ss')) UTC ($($_.Requests) requests)" }) -join '; ')
        $msg = "$($stalls.Count) whole-site pause(s) in this run, $($metadata.stall_seconds)s in total: $detail. p99 and max mostly reflect these; see the per-minute server table on the workbook's Runs tab."
        Write-Warning $msg
        Write-Host "##vso[task.logissue type=warning]$msg"
    } else {
        Write-Host "No whole-site pauses detected."
    }

    # Shorter whole-site slow spells (Get-SlowSeconds in _helpers.ps1), which
    # the pause count above does not see, and the share of all requests that
    # took a second or more. Run-level like the pause fields.
    # Both are over ALL requests, failed ones included (a timeout is part of a
    # slow spell), as are the pause count and the per-minute latency series.
    # Frontend only: a backoffice row is a Transaction Controller, several
    # requests long, for which a second or more is ordinary.
    if ($JmeterTestName) {
        $metadata.slow_seconds = $null
        $metadata.requests_over_1s_pct = $null
    } else {
        $metadata.slow_seconds = Get-SlowSeconds -Start $timelineStart.ToArray() -Elapsed $timelineElapsed.ToArray()
        $overOneSecond = 0
        foreach ($e in $timelineElapsed) { if ($e -ge 1000) { $overOneSecond++ } }
        $metadata.requests_over_1s_pct = if ($timelineElapsed.Count -gt 0) { [math]::Round(100.0 * $overOneSecond / $timelineElapsed.Count, 2) } else { $null }
        Write-Host "Whole-site slow seconds: $($metadata.slow_seconds). Requests taking 1 s or more: $($metadata.requests_over_1s_pct)%."
    }

    # The server-side summary columns were computed above over the whole load
    # test step, which for a frontend run includes the settle-in the client
    # numbers leave out - a CPU peak while the site was still compiling would
    # sit on a row whose latencies exclude that period. Recompute them over the
    # measured window only: the per-minute points from the first full minute
    # after the cutoff (or after the first request, for a run with no cutoff)
    # to the last full minute before the last request. The step also runs on
    # after the load ends (AzureLoadTest@1 downloads its results first), and
    # those idle minutes would pull the averages down by a different amount on
    # every run; before the first request, a backoffice run's step is waiting
    # for its engines. A point's time is the start of its minute. The series
    # table keeps every minute for the drill-down. Left as they were when no
    # point falls in the window.
    $haveRequests = ($spanMinTs -ne [long]::MaxValue -and $spanMaxTs -ge $spanMinTs)
    if ($haveRequests) {
        $measuredFrom = [DateTimeOffset]::FromUnixTimeMilliseconds([math]::Max([long]$rampCutoffMs, [long]$spanMinTs)).UtcDateTime
        $measuredFrom = $measuredFrom.AddTicks(-($measuredFrom.Ticks % [TimeSpan]::TicksPerMinute)).AddMinutes(1)
        $measuredTo = [DateTimeOffset]::FromUnixTimeMilliseconds($spanMaxTs).UtcDateTime
        $measuredTo = $measuredTo.AddTicks(-($measuredTo.Ticks % [TimeSpan]::TicksPerMinute))
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        $recomputed = 0
        foreach ($result in @($planResult, $sqlResult, $appResult)) {
            if ($null -eq $result -or $null -eq $result.Series) { continue }
            foreach ($group in ($result.Series | Group-Object metric_name)) {
                $values = @($group.Group | Where-Object {
                        $minute = [datetime]::Parse([string]$_.TimeGenerated, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
                        $minute -ge $measuredFrom -and $minute -lt $measuredTo
                    } | ForEach-Object { [double]$_.value })
                if ($values.Count -eq 0) { continue }
                # metric_name is already prefixed ('plan_CpuPercentage'), which
                # is also the stem of its two summary columns.
                $metadata["$($group.Name)_avg"] = [math]::Round((($values | Measure-Object -Average).Average), 2)
                $metadata["$($group.Name)_max"] = [math]::Round((($values | Measure-Object -Maximum).Maximum), 2)
                $recomputed++
            }
        }
        if ($recomputed -gt 0) {
            Write-Host "Server-side summary columns: $recomputed metric(s) recomputed over the measured window ($($measuredFrom.ToString('HH:mm')) to $($measuredTo.ToString('HH:mm')) UTC)."
        } else {
            Write-Host "Server-side summary columns were not recomputed (no whole minute from $($measuredFrom.ToString('HH:mm')) to $($measuredTo.ToString('HH:mm')) UTC); where present they cover the whole load test step, settle-in included."
        }
    }

    # Throughput denominator: the span the samples cover, not the configured
    # duration - they diverge when ALT autoStops early or the run fast-fails,
    # and the configured value then understates the rate. Floored at 1s; falls
    # back to $DurationSeconds when no timestamp parsed. The span runs from the
    # first sample's START to the last one's, so the last sample's own latency
    # is deliberately not added.
    # > 0 (not >= 1s) is the real "did we get data" test - the old 1s floor
    # discarded genuinely valid short spans (e.g. a fast smoke run).
    $observedSpanSec = 0.0
    $haveSpan = ($spanMaxTs -ge $spanMinTs -and $spanMinTs -ne [long]::MaxValue)
    if ($haveSpan) {
        $observedSpanSec = [math]::Round(($spanMaxTs - $spanMinTs) / 1000.0, 3)
    }
    $testDurationSec = if ($haveSpan -and $observedSpanSec -gt 0) { $observedSpanSec } else { [double]$DurationSeconds }
    if ($haveSpan -and $observedSpanSec -gt 0) {
        Write-Host "Throughput window: observed sample span $observedSpanSec s (configured duration ${DurationSeconds}s)."
    } else {
        Write-Warning "No usable sample timestamps - falling back to the configured duration (${DurationSeconds}s) for requests_per_sec."
    }

    # What the samples cover and what was left out before them, so a run that
    # was cut short (autoStop, an aborted engine) can be told from a full one:
    # duration_seconds only ever carries the configured value.
    $metadata.observed_span_seconds = if ($haveSpan) { $observedSpanSec } else { $null }
    $metadata.excluded_seconds      = if ($rampCutoffMs -gt 0) { $excludeSec } else { 0 }
    # Frontend only: a backoffice span runs from the first to the last
    # Transaction Controller START after the ramp, and a controller can take
    # many seconds, so a complete short run can fall under the threshold.
    if ($haveSpan -and -not $JmeterTestName -and $LoadProfile -ne 'ramp' -and $observedSpanSec -lt 0.8 * $DurationSeconds) {
        $msg = "The samples cover only $observedSpanSec s of the configured ${DurationSeconds} s measured window - the run was cut short. Its rows are published, but it is not a full run."
        Write-Warning $msg
        Write-Host "##vso[task.logissue type=warning]$msg"
    }

    # All successful requests of the run in one distribution, regardless of
    # sampler. A sampler with 5% of the traffic has too few requests for a
    # steady p95 of its own; the pooled figure is the run's overall picture.
    # Run-level, repeated on every row. Samplers keep their own rows below.
    $pooled = New-Object 'System.Collections.Generic.List[int]'
    foreach ($label in $byLabel.Keys) {
        # Same basis as the sampler rows below: successes for frontend, every
        # Transaction Controller row for backoffice.
        if ($JmeterTestName) { $pooled.AddRange($byLabel[$label].Samples) } else { $pooled.AddRange($byLabel[$label].OkSamples) }
    }
    $pooled.Sort()
    $metadata.pooled_p50_ms = if ($pooled.Count -gt 0) { Get-Pct $pooled 50 } else { $null }
    $metadata.pooled_p95_ms = if ($pooled.Count -gt 0) { Get-Pct $pooled 95 } else { $null }
    $metadata.pooled_p99_ms = if ($pooled.Count -gt 0) { Get-Pct $pooled 99 } else { $null }

    foreach ($label in $byLabel.Keys) {
        $bucket = $byLabel[$label]
        # Frontend: latency over the successful requests. Only when nothing
        # succeeded are the failures' own times used, so the row is not empty -
        # its error_rate of 100% says what they are. Backoffice keeps every
        # row: a Transaction Controller can be flagged failed while each of its
        # requests returned 200 (see Parse-JmeterCsv), so its flag must not
        # decide which samples count.
        # Assigned, not returned from an if-expression: that would unroll the
        # list into an array the List constructor below cannot take.
        $latencySource = $bucket.Samples
        if (-not $JmeterTestName -and $bucket.OkSamples.Count -gt 0) { $latencySource = $bucket.OkSamples }
        $sorted = [System.Collections.Generic.List[int]]::new($latencySource)
        $sorted.Sort()

        $reqCount  = $bucket.Samples.Count
        $failCount = $bucket.Errors
        $errorRate = if ($reqCount -gt 0) { [math]::Round($failCount / $reqCount, 4) } else { 0 }
        $rps       = if ($testDurationSec -gt 0 -and $reqCount -gt 0) { [math]::Round($reqCount / $testDurationSec, 2) } else { 0 }
        # Round to match the DCR's "real" type on this column; the underlying
        # JMeter samples are int ms but the mean across them is fractional.
        $avg       = if ($sorted.Count -gt 0) { [math]::Round((($sorted | Measure-Object -Average).Average), 2) } else { 0 }

        $merged = [ordered]@{}
        foreach ($k in $metadata.Keys) { $merged[$k] = $metadata[$k] }
        # Backoffice runs iterate multiple .jmx files whose Transaction
        # Controllers share labels ("01. Open backoffice", "02. Login", ...).
        # The workbook groups the sampler dimension on scenario_name and does
        # not read jmeter_test_name, so without a discriminator the same-named
        # TCs from different .jmx merge into one cell. Prefix the .jmx stem for
        # backoffice (JmeterTestName set) to keep them distinct; frontend
        # (Locust) rows keep the bare label.
        $merged.scenario_name    = if ([string]::IsNullOrWhiteSpace($JmeterTestName)) { $label } else { "$JmeterTestName / $label" }
        $merged.request_type     = "HTTP"  # JMeter format doesn't carry the Locust task type
        $merged.request_count    = $reqCount
        $merged.failure_count    = $failCount
        $merged.error_rate       = $errorRate
        $merged.avg_ms           = $avg
        $merged.p50_ms           = Get-Pct $sorted 50
        $merged.p90_ms           = Get-Pct $sorted 90
        $merged.p95_ms           = Get-Pct $sorted 95
        $merged.p99_ms           = Get-Pct $sorted 99
        $merged.min_ms           = if ($sorted.Count -gt 0) { $sorted[0] } else { 0 }
        $merged.max_ms           = if ($sorted.Count -gt 0) { $sorted[$sorted.Count - 1] } else { 0 }
        # Mean response size of the successful requests. Two versions serving
        # the same URLs with different bytes are not serving the same content.
        $merged.avg_bytes        = if ($bucket.OkSamples.Count -gt 0 -and $bucket.OkBytes -gt 0) { [math]::Round($bucket.OkBytes / [double]$bucket.OkSamples.Count, 0) } else { $null }
        $merged.requests_per_sec = $rps
        $merged.engine_count     = $parsedEngines
        $rows += [pscustomobject]$merged
    }
    Write-Host "Parsed $($rows.Count) sampler row(s) from $parsedEngines of $($engineFiles.Count) engine file(s)."

    # Client-side latency per minute, into the same series table as the server
    # metrics so the drill-down can show both on one time axis.
    $latencyPoints = Get-PerMinuteLatencyPoints -ByMinute $byMinute
    foreach ($p in $latencyPoints) { $seriesPoints.Add($p) }
    Write-Host "Added $($latencyPoints.Count) per-minute latency point(s) to the series."
}
else {
    if ($resultsDirExists) {
        Write-Warning "No engine_results.csv found under '$ResultsDir' - emitting metadata-only record."
        $metadata.parse_status = "no_metrics"
    } else {
        $metadata.parse_status = "no_results_dir"
    }
}

# Always emit at least the metadata so the run is searchable. Downstream queries
# can filter on parse_status to distinguish real metric rows from placeholder rows.
# If a parser branch ran but produced zero rows (CSVs present but empty / malformed),
# downgrade parse_status so the fallback row doesn't claim "ok" with no data.
if ($rows.Count -eq 0) {
    if ($metadata.parse_status -eq "ok") { $metadata.parse_status = "ok_no_samples" }
    # Every engine file failed to parse: nothing was measured, so this is a
    # placeholder like 'no_metrics', not part of a run ('partial_engines').
    if ($metadata.parse_status -eq "partial_engines" -and $parsedEngines -eq 0) { $metadata.parse_status = "no_metrics" }
    $rows = @([pscustomobject]$metadata)
}

# AdjustToUniversal - plain Parse would otherwise read this already-UTC
# string as the agent's local time, shifting $datePart on a non-UTC agent.
$pipelineStarted = [DateTime]::Parse($RunStartedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
$datePart        = $pipelineStarted.ToString("yyyy-MM-dd", [System.Globalization.CultureInfo]::InvariantCulture)

# Major = first dot-segment (e.g. '17' for '17.0.0' and '17.0.0-rc.1').
$majorVersion = (Get-UmbracoMajor $UmbracoVersion).ToString()

# When backoffice mode iterates multiple .jmx files in one pipeline run, each
# .jmx must land at its own blob path or iteration N overwrites iteration N-1's
# raw/ artifacts. Frontend (Locust) runs keep the legacy prefix shape unchanged.
$blobPrefix = "$Scenario/$majorVersion/$UmbracoVersion/$Tier/${datePart}_$BuildId"
if (-not [string]::IsNullOrWhiteSpace($JmeterTestName)) {
    $blobPrefix = "$blobPrefix/$JmeterTestName"
}
# Write the summary OUTSIDE $ResultsDir so the upload-batch below (which uploads
# everything in $ResultsDir to /raw) doesn't end up duplicating it under raw/.
$summaryFile = Join-Path (Split-Path -Parent $ResultsDir) "summary.ndjson"

$rows | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 5 } |
    Out-File -FilePath $summaryFile -Encoding utf8

$storageKey = Get-StorageAccountKey -StorageAccountName $StorageAccountName -ResourceGroupName $HistoryResourceGroup

Write-Host ""
Write-Host "Uploading to https://$StorageAccountName.blob.core.windows.net/$ContainerName/$blobPrefix/"

az storage blob upload `
    --account-name $StorageAccountName --account-key $storageKey `
    --container-name $ContainerName `
    --file $summaryFile `
    --name "$blobPrefix/summary.ndjson" `
    --overwrite | Out-Null

# No results dir means no raw artifacts to trim or upload - az storage blob
# upload-batch would fail on a nonexistent --source, aborting the script after
# the summary row above already published successfully.
if ($resultsDirExists) {
    # Trim redundant artifacts before the raw upload (the history container has no
    # expiry beyond the lifecycle tier, so anything uploaded here is kept forever):
    #  - *-extracted working dirs: unpacked only to scan engine_results.csv; their
    #    contents already live inside results.zip, so keeping them doubles every CSV.
    #  - report.zip: ALT's generated HTML report. Nothing in this repo consumes it
    #    (the parser reads results.zip) and the same report is in the Azure portal
    #    run view, so archiving it here is pure bloat.
    # results.zip is deliberately kept — it carries the raw per-request data that
    # re-analysis may need beyond what summary.ndjson surfaces.
    Get-ChildItem -Path $ResultsDir -Recurse -Directory -Filter '*-extracted' -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    Get-ChildItem -Path $ResultsDir -Recurse -File -Filter 'report.zip' -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
    #  - dumps/: a stall dump from the Heartbeat site. It holds the site's
    #    memory, connection strings included, and is hundreds of MB; it stays
    #    in the build artifact (published before this step) and expires with it.
    Remove-Item -LiteralPath (Join-Path $ResultsDir 'dumps') -Recurse -Force -ErrorAction SilentlyContinue

    # Raw artifacts kept for analyses that need fields the summary doesn't surface.
    az storage blob upload-batch `
        --account-name $StorageAccountName --account-key $storageKey `
        --destination $ContainerName `
        --destination-path "$blobPrefix/raw" `
        --source $ResultsDir `
        --pattern "*" `
        --overwrite | Out-Null

    Write-Host "Published $($rows.Count) record(s) + raw artifacts."
} else {
    Write-Host "Published $($rows.Count) record(s) (no results dir - no raw artifacts to upload)."
}

# Mirror to Log Analytics. Same defensive posture as the Azure Monitor metric
# query above — failure warns and continues; the blob upload is the source of
# truth and recoverable via backfill-monitoring.ps1.
Send-RowsToLogAnalytics -Rows $rows
# Per-minute series mirror — additive to the summary, populates the table
# the workbook's per-run drill-down reads. Server metrics are absent when the
# test window was unusable above; latency points still go when samples parsed.
Send-SeriesToLogAnalytics -Points $seriesPoints
