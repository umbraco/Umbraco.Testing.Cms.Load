#requires -Version 7.3

# Compare one run for each (version, tier, sampler) cell against the median of
# the previous N runs and flag regressions exceeding configurable thresholds.
# Exits non-zero when any cell regresses (default), making this safe to wire
# into the pipeline as a post-load-test gate once baselines exist.
#
# Pass -RunId to pin which run is graded; the pipeline always does.
#
# A cell with fewer than -MinBaselineRuns prior runs is reported as "insufficient
# baseline" and never contributes to a fail — you can't regress against nothing.
#
# Usage (run `az login` first):
#   ./scripts/check-regression.ps1 -Scenario Default `
#       -HistoryResourceGroup umbraco-loadtest-history-rg `
#       -StorageAccountName loadtesthistory -ContainerName loadtest-history
#
#   # CI-friendly (non-zero exit on regression), gating a specific run:
#   ./scripts/check-regression.ps1 ... -RunId 12345 -OutputPath regression-report.md
#
#   # Tighter thresholds for a release-gate run:
#   ./scripts/check-regression.ps1 ... -P95Threshold 5 -P99Threshold 10

[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)] [string]$Scenario,
    [Parameter(Mandatory = $true)] [string]$HistoryResourceGroup,
    [Parameter(Mandatory = $true)] [string]$StorageAccountName,
    [Parameter(Mandatory = $true)] [string]$ContainerName,

    [string]$Major,
    [string]$Sampler,
    [string]$OutputPath,

    # Pins the run being gated. Unset = "newest row wins", which is a DIFFERENT
    # run whenever this one's publish failed (continueOnError) - fine for ad-hoc
    # analysis, wrong for a gate.
    [string]$RunId,

    # Percentage thresholds: latest > baseline-median * (1 + threshold/100) is a regression.
    # p99 gets a wider band because tail latency is noisier than p95 by nature.
    [double]$P95Threshold = 10,
    [double]$P99Threshold = 15,

    # Absolute percentage-point delta on error_rate. A jump from 0% to 0.5% is meaningful;
    # a jump from 5% to 5.4% is noise.
    [double]$ErrorAbsoluteThreshold = 0.5,

    # Number of prior runs required before a cell is gateable.
    [int]$MinBaselineRuns = 3,

    # Cap on how many prior runs feed the baseline median (keeps trend sensitive
    # to recent state — old runs from a different code era shouldn't anchor today).
    [int]$BaselineWindow = 5,

    # Smallest latency change, in ms, that can count as a regression or an
    # improvement. Latencies are whole milliseconds, so 6 ms -> 7 ms is +17%
    # and means nothing. The change must be MORE than this and more than the
    # baseline runs' own spread (Get-RobustSpread, which one outlier run
    # cannot inflate).
    [double]$MinLatencyDeltaMs = 1,

    # Fewest failed requests, above what the baseline rate predicts for the
    # candidate's request count, that can count as an error-rate regression.
    # One failure in 150 requests is +0.67pp.
    [double]$MinExcessFailures = 2,

    # Whole-site pauses (stall_seconds: their total length in the run). A run
    # whose pauses total at least this many seconds MORE than the worst
    # baseline run is a regression in its own right: a lock-up can leave p95
    # and the error rate untouched (p99 is not graded on such a run), and
    # build 311217's 17.8.2 lock-up would otherwise have passed. Measured
    # against the worst baseline run, so one infrastructure pause in the
    # baseline raises the bar instead of the run being flagged for it.
    [double]$MinPauseSeconds = 10,

    # Requests per second, percent. Locust and JMeter here are closed-loop: a
    # slow or stalled site is simply sent fewer requests, so a lock-up shows
    # as a throughput drop even where the latency of what did complete looks
    # normal. A drop of more than this, and more than the baseline runs' own
    # spread, is a regression.
    [double]$ThroughputThreshold = 10,

    # Mean response size of the successful requests, percent, either way. With
    # the seeder's fixed FakerSeed a version serves the same pages every run
    # (17.8.2 Standard, builds 308328-311237: Home and Section identical,
    # Page and Detail within 2%), so a change of more than this means the site
    # served something else: an error or fallback page with a 200, or content
    # the seeder did not create. Build 307879's Umbraco 13 served a 1172-byte
    # homepage instead of 3508 and nothing noticed.
    [double]$ResponseSizeThreshold = 10,

    # A baseline run whose error rate was above this (a fraction) is left out
    # of the baseline: a run that failed that much is not a reference for a
    # healthy one, and a 60 s timeout is not a latency sample.
    [double]$MaxBaselineErrorRate = 0.05,

    # Set the switch to render the report without failing the script even when
    # regressions are found (useful for "show me what would break"). The default
    # behaviour is to fail on regression; using a [switch] avoids a footgun where
    # passing -FailOnRegression "false" as a string is silently truthy.
    [switch]$NoFailOnRegression,

    # Optional Logs Ingestion API target. When all three are provided, the
    # script POSTs one status row per (run_id × scenario × version × tier) to
    # the same custom table that publish-load-test-results.ps1 writes to. The
    # Workbook joins these rows back to the load-test rows by run_id to surface
    # regression status alongside the run. Empty (default) skips the post.
    [string]$LogAnalyticsDceUri,
    [string]$LogAnalyticsDcrImmutableId,
    [string]$LogAnalyticsStreamName,

    # Optional Log Analytics workspace name, used only to QUERY (not post) rows
    # for -RunId. Get-HistoryCells only sees rows that reached blob storage —
    # a tier that fails before $ResultsDir ever exists (publish-load-test-results.ps1's
    # "no_results_dir" branch) posts its metadata-only row straight to Log Analytics
    # and exits without ever writing to blob storage, so it's invisible to the
    # blob-storage-only attempted-tier detection below. When set (alongside -RunId),
    # this closes that gap by cross-checking Log Analytics directly. Empty (default)
    # skips the cross-check — same blob-storage-only behaviour as before.
    [string]$WorkspaceName
)

$ErrorActionPreference = "Stop"

# Make native commands (az CLI) honour $ErrorActionPreference. Requires pwsh 7.3+.
$PSNativeCommandUseErrorActionPreference = $true

. "$PSScriptRoot/_history-helpers.ps1"

# --- Load history ---

$attemptedVersionTiers = @{}
$attemptedPlans = @{}
$cells = Get-HistoryCells `
    -Scenario $Scenario `
    -HistoryResourceGroup $HistoryResourceGroup `
    -StorageAccountName $StorageAccountName `
    -ContainerName $ContainerName `
    -Major $Major `
    -Sampler $Sampler `
    -RunId $RunId `
    -AttemptedVersionTiers ([ref]$attemptedVersionTiers) `
    -AttemptedPlans ([ref]$attemptedPlans) `
    -KeepPartialCandidate

# Cross-check Log Analytics for (version, tier) combos this run touched but
# blob storage never saw — the "no_results_dir" branch of
# publish-load-test-results.ps1 posts straight to Log Analytics and exits
# before writing anything to blob storage, so a tier that fails that early is
# otherwise indistinguishable from a tier this run never intended to cover.
# Best-effort: a query failure here must not turn an unrelated glitch into a
# regression-gate failure, so it only warns and falls back to blob-storage-only
# attempted-tier detection.
if ($RunId -and $WorkspaceName) {
    Write-Host "Cross-checking Log Analytics for run '$RunId' (version, tier) coverage blob storage can't see..."
    try {
        $workspaceCustomerId = Get-LogAnalyticsWorkspaceCustomerId -WorkspaceName $WorkspaceName -ResourceGroupName $HistoryResourceGroup
        if ([string]::IsNullOrWhiteSpace($workspaceCustomerId)) {
            Write-Warning "Couldn't resolve workspace '$WorkspaceName' customerId - skipping the Log Analytics attempted-tier cross-check."
        } else {
            # Scoped by scenario too, matching the blob-storage path (which is
            # rooted at the $Scenario/$Major/ prefix before any row is
            # considered) — a bare run_id filter would be fine today (one
            # scenario per Build.BuildId), but nothing enforces that, and this
            # keeps the two attempted-tier sources consistent if that ever changes.
            $escapedRunId    = $RunId -replace "'", "''"
            $escapedScenario = $Scenario -replace "'", "''"
            $attemptQuery = "LoadTestSummary_CL | where run_id == '$escapedRunId' and scenario == '$escapedScenario' and isnotempty(umbraco_version) and isnotempty(infra_tier) | distinct umbraco_version, infra_tier"
            $attemptRows = Invoke-LogAnalyticsQuery -WorkspaceCustomerId $workspaceCustomerId -Query $attemptQuery
            foreach ($row in $attemptRows) {
                if ($row.umbraco_version -and $row.infra_tier) {
                    $attemptedVersionTiers["$($row.umbraco_version)__$($row.infra_tier)"] = $true
                }
            }
            Write-Host "   $($attemptedVersionTiers.Count) (version, tier) combo(s) confirmed attempted (blob storage + Log Analytics)."
        }
    } catch {
        Write-Warning "Log Analytics attempted-tier cross-check failed ($($_.Exception.Message)) - falling back to blob-storage-only detection."
    }
}

if ($cells.Count -eq 0) {
    Write-Warning "No metric rows matched the filter - nothing to check."
    # No metric rows at all, yet this run left placeholder rows: every tier it
    # attempted fast-failed. On the first run of a scenario or major there is
    # no history to make that show up as "Candidate missing" further down, so
    # it is said here - otherwise the report reads "expected on the first run"
    # for a run that produced nothing. Warn, don't fail: same posture as the
    # dead-tier report below (a publish-side problem, not a perf verdict).
    # Not with -Sampler: an empty result then only says the filter matched nothing.
    $deadOnFirstRun = if ($RunId -and -not $Sampler) { @($attemptedVersionTiers.Keys | Sort-Object) } else { @() }
    $firstRunBody = if ($deadOnFirstRun.Count -gt 0) {
        $lines = @($deadOnFirstRun | ForEach-Object {
            $p = $_ -split '__', 2
            "- **$($p[0]) / $($p[1])**: attempted but published no metric rows - the tier fast-failed before Azure Load Testing produced results, or every row was filtered (a ``skipWarmup`` run is excluded as ``cold_start``). Check the loadTest and publish steps."
        })
        "**Candidate run:** ``$RunId```n`nNo metric rows in history for this scenario, and this run did not add any:`n`n$($lines -join "`n")"
    } else {
        "No history found for this scenario yet — nothing to compare against. This is`nexpected on the first run for a fresh scenario; subsequent runs will populate`nhistory and the gate will activate per cell as baselines accrue."
    }
    if ($OutputPath) {
        # Always write the file so the pipeline's PublishBuildArtifacts step has
        # something to upload — first-ever runs have no history to compare against.
        @"
# Regression check - scenario: $Scenario$(if ($Major) { " (major $Major)" })

$firstRunBody
"@ | Out-File -FilePath $OutputPath -Encoding utf8
    }
    if ($deadOnFirstRun.Count -gt 0) {
        Write-Host "##vso[task.logissue type=warning]Run '$RunId' published no metric rows for: $(($deadOnFirstRun | ForEach-Object { $_ -replace '__', '/' }) -join ', '). There is no history yet either, so nothing was graded. See the regression report."
    }
    exit 0
}

# Defensively drop rows whose run_started_at won't parse, using Get-RunDate
# from _history-helpers.ps1 (dot-sourced above). A single corrupt timestamp
# would otherwise throw under $ErrorActionPreference="Stop" during the
# Sort-Object below and brick every future regression check until the bad
# blob is manually pruned.
$droppedRows = 0
# Snapshot keys via @(...) so $cells.Remove() inside the loop doesn't mutate
# the enumerator we're iterating.
foreach ($cellKey in @($cells.Keys)) {
    $valid = @($cells[$cellKey] | Where-Object { $null -ne (Get-RunDate $_) })
    $droppedRows += ($cells[$cellKey].Count - $valid.Count)
    if ($valid.Count -eq 0) {
        $cells.Remove($cellKey)
    } else {
        $cells[$cellKey] = $valid
    }
}
if ($droppedRows -gt 0) {
    Write-Warning "Dropped $droppedRows row(s) with unparseable run_started_at from history (kept the rest)."
}
if ($cells.Count -eq 0) {
    # Don't fall through to the "PASS - 0 stable, 0 improvements" report; that
    # would silently green-light a run whose entire history is corrupt. Distinguish
    # from the empty-history case above (which exits 0) because that's a legitimate
    # first-ever-run state, but ALL rows failing to parse is data corruption.
    Write-PipelineError "Every history row failed to parse (dropped $droppedRows row(s)). Manual storage cleanup required before regression check can resume."
}

# --- Compare latest vs baseline-median per cell ---

$regressions  = @()
$improvements = @()
$stable       = @()
$insufficient = @()
$missing      = @()

# Reused by the Log Analytics block below, so it can't re-sort and disagree.
$candidateByCell = @{}
# Cells graded on a 'partial_engines' candidate: some of the run's engine files
# could not be read, so its numbers rest on the others. Graded (a slow run must
# not pass because one file was unreadable) and named in the report.
$partialCells = @()
# Cells whose candidate run was cut short (Test-RunCutShort): graded, and said so.
$cutShortCells = @()

foreach ($cellKey in $cells.Keys) {
    $sorted = @($cells[$cellKey] |
        Sort-Object { Get-RunDate $_ } -Descending)

    # Limit 3 so sampler names that legally contain '__' (e.g. a future
    # task like 'Backoffice__SavePublish') don't get truncated into a wrong
    # cell. _history-helpers.ps1's cellKey builder uses three fields and
    # Get-HistoryStats also splits with -split '__', 3 — match that.
    $parts   = $cellKey -split '__', 3
    $version = $parts[0]
    $tier    = $parts[1]
    $samp    = $parts[2]

    # Index, not just the row, so the baseline below can be "older than the
    # candidate" even when the candidate isn't the newest row.
    $candIndex = if ($RunId) { [array]::FindIndex([object[]]$sorted, [Predicate[object]]{ [string]$args[0].run_id -eq $RunId }) } else { 0 }
    if ($candIndex -lt 0) {
        # This run published nothing for this cell. Grading the newest OTHER row
        # would report a verdict for a run nobody asked about. Plan = the .jmx
        # stem, used below to tell a skipped plan from a partial publish.
        $missing += [pscustomobject]@{
            Version = $version; Tier = $tier; Sampler = $samp
            Plan    = Get-PlanName $samp
        }
        continue
    }
    $candidate = $sorted[$candIndex]
    $candidateByCell[$cellKey] = $candidate
    if ($candidate.parse_status -eq 'partial_engines') { $partialCells += "$version / $tier / $samp" }

    # Like-for-like baseline: a run only compares against PRIOR runs that drove
    # the SAME load — same VU count, spawn rate, and duration. This keeps a ramp
    # run (climbing 0->target, spawn 1) out of the steady baseline, AND stops a
    # 15-VU backoffice run from comparing against 50-VU history (same profile
    # name, different load = meaningless delta). A new load just yields
    # "insufficient history" until same-load baselines accrue — the correct
    # verdict, not a false regression. (Profile/load isn't a stored key; this
    # matches the actual published load params, which every metric row carries.)
    #
    # methodology_version is part of the same key for the same reason: a change
    # to HOW p95/p99/error_rate/throughput are computed (e.g. excluding the VU
    # ramp-up window) shifts every number without any change to the code under
    # test. Rows published before this column existed read as "" (absent), which
    # naturally forms its own bucket distinct from any explicit version - old
    # runs still baseline fine against each other, just never against a new-
    # methodology candidate.
    #
    # "Prior" = later in the descending sort, so a pinned candidate compares only
    # against runs older than itself.
    # Get-ComparisonKey = load + methodology + setup (SKU, DTU cap, seeder
    # preset and build, and processor): an override run is a different test,
    # not a data point, and a run that landed on another processor family is
    # not a regression of the code.
    $candKey       = Get-ComparisonKey $candidate
    $older         = @($sorted | Select-Object -Skip ($candIndex + 1))
    # A run that was cut short is published as 'ok' with a warning; it is no
    # baseline for a full run.
    $priorRuns     = @($older |
        Where-Object { (Get-ComparisonKey $_) -eq $candKey -and -not (Test-RunCutShort $_) -and [double](ConvertTo-DoubleOrNull $_.error_rate) -le $MaxBaselineErrorRate } |
        Select-Object -First $BaselineWindow)
    if (Test-RunCutShort $candidate) { $cutShortCells += "$version / $tier / $samp" }
    $priorRunCount = $priorRuns.Count

    if ($priorRunCount -lt $MinBaselineRuns) {
        $insufficient += [pscustomobject]@{
            Version       = $version
            Tier          = $tier
            Sampler       = $samp
            PriorRunCount = $priorRunCount
            Required      = $MinBaselineRuns
        }
        continue
    }

    $priorP95 = @($priorRuns | ForEach-Object { [double]$_.p95_ms })
    # p99 on a run with a whole-site pause mostly reflects the pause, which is
    # not a property of the version (publish-load-test-results.ps1 counts them
    # in stall_count). p99 is graded only against baseline runs without one,
    # and only when $MinBaselineRuns of them remain - a p99 baseline of one run
    # is no baseline. A candidate that had a pause is not graded on p99 either.
    $priorCalm = @($priorRuns | Where-Object { [int](ConvertTo-IntOrNull $_.stall_count) -le 0 })
    $p99HasBaseline = $priorCalm.Count -ge $MinBaselineRuns
    $priorP99  = @($(if ($p99HasBaseline) { $priorCalm } else { $priorRuns }) | ForEach-Object { [double]$_.p99_ms })
    $candStalls = [int](ConvertTo-IntOrNull $candidate.stall_count)
    $p99Note =
        if ($candStalls -gt 0)        { "not graded: $candStalls pause(s) in this run" }
        elseif (-not $p99HasBaseline) { "not graded: only $($priorCalm.Count) of $priorRunCount baseline run(s) without a pause" }
        else                          { '' }
    $basP95 = Get-Median $priorP95
    $basP99 = Get-Median $priorP99
    $basErr = Get-Median (@($priorRuns | ForEach-Object { [double]$_.error_rate }))
    # A row from before the pause columns counts as no pause.
    $candPauseSec    = [double](ConvertTo-DoubleOrNull $candidate.stall_seconds)
    $basPauseMaxSec  = [double](@($priorRuns | ForEach-Object { [double](ConvertTo-DoubleOrNull $_.stall_seconds) }) | Measure-Object -Maximum).Maximum
    $pauseRegression = $candPauseSec -ge $MinPauseSeconds -and ($candPauseSec - $basPauseMaxSec) -ge $MinPauseSeconds

    # Throughput and response size, graded only where the candidate and every
    # baseline run have the field (rows from before it carry none).
    $candRps = ConvertTo-DoubleOrNull $candidate.requests_per_sec
    $priorRps = @($priorRuns | ForEach-Object { ConvertTo-DoubleOrNull $_.requests_per_sec } | Where-Object { $null -ne $_ })
    $basRps = if ($null -ne $candRps -and $priorRps.Count -eq $priorRunCount) { Get-Median $priorRps } else { $null }
    $deltaRpsPct = if ($basRps -gt 0) { ($candRps - $basRps) / $basRps * 100 } else { $null }
    $throughputRegression = $null -ne $deltaRpsPct -and $deltaRpsPct -lt -$ThroughputThreshold -and
                            ($basRps - $candRps) -gt (Get-RobustSpread $priorRps)

    $candBytes = ConvertTo-DoubleOrNull $candidate.avg_bytes
    $priorBytes = @($priorRuns | ForEach-Object { ConvertTo-DoubleOrNull $_.avg_bytes } | Where-Object { $null -ne $_ })
    $basBytes = if ($null -ne $candBytes -and $priorBytes.Count -eq $priorRunCount) { Get-Median $priorBytes } else { $null }
    $deltaBytesPct = if ($basBytes -gt 0) { ($candBytes - $basBytes) / $basBytes * 100 } else { $null }
    $sizeRegression = $null -ne $deltaBytesPct -and [math]::Abs($deltaBytesPct) -gt $ResponseSizeThreshold -and
                      [math]::Abs($candBytes - $basBytes) -gt (Get-RobustSpread $priorBytes)

    $candP95 = [double]$candidate.p95_ms
    $candP99 = [double]$candidate.p99_ms
    $candErr = [double]$candidate.error_rate

    # Avoid divide-by-zero when baseline is 0; treat any positive candidate as +inf%.
    $deltaP95Pct = if ($basP95 -gt 0) { ($candP95 - $basP95) / $basP95 * 100 } elseif ($candP95 -gt 0) { [double]::PositiveInfinity } else { 0 }
    $deltaP99Pct = if ($basP99 -gt 0) { ($candP99 - $basP99) / $basP99 * 100 } elseif ($candP99 -gt 0) { [double]::PositiveInfinity } else { 0 }
    $deltaErrPP  = ($candErr - $basErr) * 100

    $cellReport = [pscustomobject]@{
        Version       = $version
        Tier          = $tier
        Sampler       = $samp
        PriorRunCount = $priorRunCount
        BaselineP95   = [int][math]::Round($basP95, 0)
        BaselineP99   = [int][math]::Round($basP99, 0)
        BaselineErr   = [math]::Round($basErr * 100, 2)
        CandidateP95  = [int][math]::Round($candP95, 0)
        CandidateP99  = [int][math]::Round($candP99, 0)
        CandidateErr  = [math]::Round($candErr * 100, 2)
        DeltaP95Pct   = [math]::Round($deltaP95Pct, 1)
        DeltaP99Pct   = [math]::Round($deltaP99Pct, 1)
        DeltaErrPP    = [math]::Round($deltaErrPP, 2)
        P99Note       = $p99Note
        PauseSec      = [math]::Round($candPauseSec, 0)
        BasePauseSec  = [math]::Round($basPauseMaxSec, 0)
        PauseNote     = if ($pauseRegression) { 'pauses' } else { '' }
        DeltaRpsPct   = $deltaRpsPct
        DeltaBytesPct = $deltaBytesPct
        Flags         = @($(if ($throughputRegression) { 'throughput' }), $(if ($sizeRegression) { 'response size' })) | Where-Object { $_ }
    }

    # Noise floor. A percentage alone fires on 1 ms and on one failed request:
    # a latency change must also be more than $MinLatencyDeltaMs and more than
    # the spread of the baseline runs themselves, and an error-rate change must
    # amount to $MinExcessFailures requests. A row without request_count
    # predates the column and is graded on the percentage alone.
    $noiseP95 = [math]::Max($MinLatencyDeltaMs, (Get-RobustSpread $priorP95))
    $noiseP99 = [math]::Max($MinLatencyDeltaMs, (Get-RobustSpread $priorP99))
    # Failures above what the baseline rate predicts for this many requests.
    # From the row's own failure_count when it has one: error_rate is rounded
    # to four decimals, so 2 failures in 150 requests (0.0133) multiply back to
    # 1.995. Without it, allow for that rounding.
    $candRequests   = ConvertTo-DoubleOrNull $candidate.request_count
    $candFailures   = ConvertTo-DoubleOrNull $candidate.failure_count
    $excessFailures =
        if ($null -eq $candRequests)     { [double]::PositiveInfinity }
        elseif ($null -ne $candFailures) { $candFailures - $basErr * $candRequests }
        else                             { ($candErr - $basErr + 0.00005) * $candRequests }

    $isRegression = (($deltaP95Pct -gt $P95Threshold) -and (($candP95 - $basP95) -gt $noiseP95)) -or
                    ((-not $p99Note) -and ($deltaP99Pct -gt $P99Threshold) -and (($candP99 - $basP99) -gt $noiseP99)) -or
                    (($deltaErrPP -gt $ErrorAbsoluteThreshold) -and ($excessFailures -ge $MinExcessFailures)) -or
                    $pauseRegression -or $throughputRegression -or $sizeRegression

    # An "improvement" is the mirror of a regression — significant negative delta on p95.
    # We don't try to be clever about p99 improvements (too noisy to call definitively).
    $isImprovement = ($deltaP95Pct -lt -$P95Threshold) -and (($basP95 - $candP95) -gt $noiseP95)

    if     ($isRegression)  { $regressions  += $cellReport }
    elseif ($isImprovement) { $improvements += $cellReport }
    else                    { $stable       += $cellReport }
}

# (version, tier) combos this run actually covers. Cells from any OTHER combo
# were never this run's to publish - a Starter-only run isn't "missing" every
# Standard cell in history - so they're dropped from $missing before it feeds
# the result count, $publishedNone, or the per-plan classification below.
# Scoping only the denominator (as $cellsPerPlan did) left an inflated numerator
# that pushed real partial-publish failures over the whole-plan threshold and
# reported them as expected.
#
# Built from $attemptedVersionTiers (every row matching -RunId, any parse_status),
# NOT from $candidateByCell (ok rows only): a tier that fails completely (zero ok
# rows) still has to show up here, or it gets silently dropped out of $missing
# instead of reported - exactly the silent-publish-failure case this script
# exists to catch. $attemptedVersionTiers still catches that case because
# publish-load-test-results.ps1 always writes a metadata-only placeholder row to
# history even when a tier totally fails to produce metrics.
if ($attemptedVersionTiers.Count -gt 0) {
    $missing = @($missing | Where-Object { $attemptedVersionTiers.ContainsKey("$($_.Version)__$($_.Tier)") })
}

# --- Render markdown report ---

$out = New-Object System.Text.StringBuilder
[void]$out.AppendLine("# Regression check - scenario: $Scenario$(if ($Major) { " (major $Major)" })")
[void]$out.AppendLine()
[void]$out.AppendLine("**Thresholds:** p95 +${P95Threshold}%, p99 +${P99Threshold}%, error_rate +${ErrorAbsoluteThreshold}pp absolute. A latency change must also be more than ${MinLatencyDeltaMs} ms and more than the baseline runs' own spread; an error-rate change must amount to at least ${MinExcessFailures} failed requests. Whole-site pauses totalling ${MinPauseSeconds} s or more beyond the worst baseline run are a regression, as are requests/s more than ${ThroughputThreshold}% down and a mean response size more than ${ResponseSizeThreshold}% off either way (each also beyond the baseline runs' spread). Baseline runs with an error rate above $($MaxBaselineErrorRate * 100)% are left out. Baseline window: last $BaselineWindow runs (min $MinBaselineRuns required).")
[void]$out.AppendLine()
# Name the graded run - a report that doesn't say which run it judged is no use.
if ($RunId) {
    [void]$out.AppendLine("**Candidate run:** ``$RunId`` (cells with no row for this run are listed under 'Candidate missing').")
} else {
    [void]$out.AppendLine("**Candidate run:** newest row per cell (no -RunId pinned - ad-hoc mode).")
}
[void]$out.AppendLine()
[void]$out.AppendLine("**Result:** $($regressions.Count) regressions, $($improvements.Count) improvements, $($stable.Count) stable, $($insufficient.Count) cells skipped (insufficient baseline), $($missing.Count) cells with no candidate row.")
[void]$out.AppendLine()
if ($partialCells.Count -gt 0) {
    [void]$out.AppendLine("> **Graded on part of the run:** some engine result files of this run could not be read (``parse_status = partial_engines``), so these cells rest on the engines that could: $($partialCells -join ', '). Their numbers come from fewer requests than usual; the run does not become a baseline for later runs.")
    [void]$out.AppendLine()
}

if ($cutShortCells.Count -gt 0) {
    [void]$out.AppendLine("> **Graded on a run that was cut short:** these cells' samples cover under 80% of the configured measured window, so their numbers are not those of a full run: $($cutShortCells -join ', '). The run is left out of later baselines.")
    [void]$out.AppendLine()
}

function Add-CellTable {
    param([System.Text.StringBuilder] $sb, [object[]] $rows, [string] $title)
    if ($rows.Count -eq 0) { return }
    [void]$sb.AppendLine("## $title")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine("| Version | Tier | Sampler | Baseline p95 / p99 / err (n) | Latest p95 / p99 / err | Delta p95 | Delta p99 | Delta err | Pauses (s): latest / worst baseline | Delta req/s, response size |")
    [void]$sb.AppendLine("|---|---|---|---|---|---|---|---|---|---|")
    $ordered = $rows | Sort-Object Sampler, Version, Tier
    foreach ($c in $ordered) {
        $bas  = "$($c.BaselineP95) / $($c.BaselineP99) / $($c.BaselineErr)% (n=$($c.PriorRunCount))"
        $cand = "$($c.CandidateP95) / $($c.CandidateP99) / $($c.CandidateErr)%"
        # PositiveInfinity (baseline 0, candidate positive) formats as a bogus
        # "8%" under the composite format string — render it as "new" instead.
        # Invariant culture: -f follows the machine's, and "+1,5%" beside the
        # invariant numbers in the same row reads as two different things.
        $inv  = [cultureinfo]::InvariantCulture
        $dp95 = if ([double]::IsInfinity($c.DeltaP95Pct)) { 'new' } else { ([double]$c.DeltaP95Pct).ToString('+0.0;-0.0;0.0', $inv) + '%' }
        $dp99 = if ([double]::IsInfinity($c.DeltaP99Pct)) { 'new' } else { ([double]$c.DeltaP99Pct).ToString('+0.0;-0.0;0.0', $inv) + '%' }
        if ($c.P99Note) { $dp99 += " ($($c.P99Note))" }
        $derr = ([double]$c.DeltaErrPP).ToString('+0.00;-0.00;0.00', $inv) + 'pp'
        $pause = "$($c.PauseSec) / $($c.BasePauseSec)$(if ($c.PauseNote) { ' (whole-site pauses)' })"
        $fmtPct = { param($v) if ($null -eq $v) { 'n/a' } else { ([double]$v).ToString('+0.0;-0.0;0.0', $inv) + '%' } }
        $other = "$(& $fmtPct $c.DeltaRpsPct) / $(& $fmtPct $c.DeltaBytesPct)$(if ($c.Flags) { " ($($c.Flags -join ', '))" })"
        [void]$sb.AppendLine("| $($c.Version) | $($c.Tier) | $($c.Sampler) | $bas | $cand | $dp95 | $dp99 | $derr | $pause | $other |")
    }
    [void]$sb.AppendLine()
}

Add-CellTable -sb $out -rows $regressions  -title "Regressions"
Add-CellTable -sb $out -rows $improvements -title "Improvements"
Add-CellTable -sb $out -rows $stable       -title "Stable (within thresholds)"

if ($insufficient.Count -gt 0) {
    [void]$out.AppendLine("## Insufficient baseline (need >= $MinBaselineRuns prior runs)")
    [void]$out.AppendLine()
    foreach ($c in ($insufficient | Sort-Object Sampler, Version, Tier)) {
        [void]$out.AppendLine("- $($c.Version) / $($c.Tier) / $($c.Sampler) (only $($c.PriorRunCount) prior run(s))")
    }
    [void]$out.AppendLine()
}

# A whole absent plan means it wasn't queued this run - backofficePlans trimmed
# it, or workload picked the other side (frontend XOR backoffice, never both,
# per azure-pipeline.yml) - expected, so it must not warn. A partial absence is
# the publish anomaly -RunId exists to catch.
$missingPartialPlans = @()

# A (version, tier) this run attempted but has NO graded cell for published
# nothing at all - it fast-failed (no_results_dir / no_metrics placeholder
# only). Every plan is absent there, so the whole-plan test below would call
# each one "didn't run - Expected" and hide the failure. Report those tiers
# once, up front, and keep them out of the per-plan totals so "Expected" only
# ever describes a plan absent on tiers that otherwise published. Computed
# outside the $missing guard: a dead tier with no history yet adds nothing to
# $missing and would otherwise never be mentioned at all.
$publishedVersionTiers = @{}
foreach ($k in $candidateByCell.Keys) {
    $p = $k -split '__', 3
    $publishedVersionTiers["$($p[0])__$($p[1])"] = $true
}
# Not with -Sampler: $attemptedVersionTiers ignores that filter while the cells
# honour it, so every tier that simply lacks the sampler would read as dead.
$deadVersionTiers = if ($Sampler) { @() } else { @($attemptedVersionTiers.Keys | Where-Object { -not $publishedVersionTiers.ContainsKey($_) } | Sort-Object) }
$deadSet = @{}
foreach ($vt in $deadVersionTiers) { $deadSet[$vt] = $true }
# (version, tier) pairs this run attempted but did not fully publish: the dead
# tiers plus those with a plan that failed or published only part of its cells.
# The status rows below report them as 'incomplete', never as 'pass'.
$incompleteVersionTiers = @{}
foreach ($vt in $deadVersionTiers) { $incompleteVersionTiers[$vt] = $true }

if ($missing.Count -gt 0 -or $deadVersionTiers.Count -gt 0) {
    # Same (version, tier) scope as $missing above, so numerator and denominator
    # describe the same population.
    $scopedCellCount = 0
    foreach ($k in $cells.Keys) {
        $parts = $k -split '__', 3
        if ($attemptedVersionTiers.Count -gt 0 -and -not $attemptedVersionTiers.ContainsKey("$($parts[0])__$($parts[1])")) { continue }
        $scopedCellCount++
    }
    $publishedNone = ($scopedCellCount -gt 0 -and $missing.Count -ge $scopedCellCount)

    [void]$out.AppendLine("## Candidate missing (no row for run ``$RunId``)")
    [void]$out.AppendLine()
    if ($publishedNone) {
        # Not necessarily a failure: Get-HistoryCells drops cold_start rows, so a
        # skipWarmup run has every row filtered out even though it published fine.
        [void]$out.AppendLine("**No rows from this run matched** any of the $scopedCellCount cell(s) in history for the version/tier it covers. Either the run published nothing (check the loadTest stage), or its rows were filtered out - a ``skipWarmup`` run is excluded from comparison because every row is flagged ``cold_start``.")
        [void]$out.AppendLine()
    }
    foreach ($vt in $deadVersionTiers) {
        $p = $vt -split '__', 2
        $deadCells = @($missing | Where-Object { $_.Version -eq $p[0] -and $_.Tier -eq $p[1] })
        $absent = if ($deadCells.Count -gt 0) { "$($deadCells.Count) cell(s) absent" } else { "no history for this tier yet" }
        [void]$out.AppendLine("- **$($p[0]) / $($p[1])**: attempted but published no metric rows ($absent) - the tier fast-failed before Azure Load Testing produced results, or every row was filtered. Check the loadTest and publish steps.")
        $missingPartialPlans += "$($p[0])/$($p[1])"
    }
    $liveMissing = @($missing | Where-Object { -not $deadSet.ContainsKey("$($_.Version)__$($_.Tier)") })
    $cellsPerPlan = @{}
    foreach ($k in $cells.Keys) {
        $parts = $k -split '__', 3
        $vt = "$($parts[0])__$($parts[1])"
        if ($attemptedVersionTiers.Count -gt 0 -and -not $attemptedVersionTiers.ContainsKey($vt)) { continue }
        if ($deadSet.ContainsKey($vt)) { continue }
        $cellsPerPlan[(Get-PlanName $parts[2])] = 1 + [int]$cellsPerPlan[(Get-PlanName $parts[2])]
    }

    # "version__tier__plan" where this run has at least one graded cell. A plan
    # counts as "ran and published nothing" on a version/tier only when it left
    # a row there ($attemptedPlans - metric rows name their plan too, not only
    # placeholders) AND none of its cells there has a candidate. One that
    # published part of its cells is reported below with the absent samplers.
    $plansWithCandidate = @{}
    foreach ($k in $candidateByCell.Keys) {
        $parts = $k -split '__', 3
        $plansWithCandidate["$($parts[0])__$($parts[1])__$(Get-PlanName $parts[2])"] = $true
    }

    foreach ($grp in ($liveMissing | Group-Object Plan | Sort-Object Name)) {
        $total = $cellsPerPlan[$grp.Name]
        # A plan this run left a row for but graded nothing of (its placeholder,
        # or rows that were all filtered) was queued and ran: absent cells there
        # are a failure, not a plan trimmed from backofficePlans.
        $isFailedOn = { param($c) $vtp = "$($c.Version)__$($c.Tier)__$($grp.Name)"; $attemptedPlans.ContainsKey($vtp) -and -not $plansWithCandidate.ContainsKey($vtp) }
        $failedCells = @($grp.Group | Where-Object { & $isFailedOn $_ })
        $restCells   = @($grp.Group | Where-Object { -not (& $isFailedOn $_) })
        if ($failedCells.Count -gt 0) {
            $failedOn = @($failedCells | ForEach-Object { "$($_.Version) / $($_.Tier)" } | Sort-Object -Unique)
            $missingPartialPlans += $grp.Name
            foreach ($c in $failedCells) { $incompleteVersionTiers["$($c.Version)__$($c.Tier)"] = $true }
            [void]$out.AppendLine("- **$($grp.Name)**: attempted on $($failedOn -join ', ') but published no metric rows there - the plan fast-failed or every row was filtered. Check its Load Test and publish steps.")
            if ($restCells.Count -eq 0) { continue }
        }
        $wholePlan = ($failedCells.Count -eq 0 -and $restCells.Count -ge $total)
        if ($wholePlan -and -not $publishedNone) {
            [void]$out.AppendLine("- **$($grp.Name)**: all $total cell(s) absent - this plan didn't run (trimmed from ``backofficePlans``, or no .jmx for this major). Expected.")
            continue
        }
        if ($missingPartialPlans -notcontains $grp.Name) { $missingPartialPlans += $grp.Name }
        foreach ($c in $restCells) { $incompleteVersionTiers["$($c.Version)__$($c.Tier)"] = $true }
        $why = if ($wholePlan) { "all $total" } else { "$($restCells.Count) of $total" }
        [void]$out.AppendLine("- **$($grp.Name)**: $why cell(s) absent - this run didn't publish them. Check the publish step.")
        foreach ($c in ($restCells | Sort-Object Sampler, Version, Tier)) {
            [void]$out.AppendLine("  - $($c.Version) / $($c.Tier) / $($c.Sampler)")
        }
    }
    [void]$out.AppendLine()
}

$report = $out.ToString()

if ($OutputPath) {
    $report | Out-File -FilePath $OutputPath -Encoding utf8
    Write-Host "Report written to: $OutputPath"
}

# Always print a one-line summary; print full report when there are regressions
# so CI logs surface the failure detail without needing to open the artifact.
if ($regressions.Count -gt 0) {
    Write-Host ""
    Write-Host $report
    Write-Host "##vso[task.logissue type=error]$($regressions.Count) regression(s) detected against baseline."
    $exitOnRegression = -not $NoFailOnRegression
} else {
    Write-Host ""
    # "PASS" only when something was graded: a run where every cell lacked a
    # baseline was not checked, and must not read as one that was.
    if ($stable.Count + $improvements.Count -gt 0) {
        Write-Host "PASS - no regressions ($($stable.Count) stable, $($improvements.Count) improvements, $($insufficient.Count) cells skipped for insufficient baseline)."
    } else {
        Write-Host "NOT GRADED - nothing was checked: $($insufficient.Count) cells skipped for insufficient baseline, $($missing.Count) cells with no row from this run."
    }
    $exitOnRegression = $false
}

# A pinned run that published nothing for cells with existing history is a
# publish-side problem, not a perf verdict — warn rather than fail, but don't let
# it pass silently (that silence is what made the un-pinned gate misleading).
# Partial absences only - see the classification above.
if ($partialCells.Count -gt 0) {
    Write-Host "##vso[task.logissue type=warning]Run '$RunId' was graded on part of its engine files for $($partialCells.Count) cell(s) (parse_status partial_engines). See the regression report."
}
if ($RunId -and $missingPartialPlans.Count -gt 0) {
    Write-Host "##vso[task.logissue type=warning]No comparable rows from run '$RunId' for: $($missingPartialPlans -join ', '). Either the publish step didn't land every cell, or the rows were filtered (a skipWarmup run is excluded as cold_start). See 'Candidate missing' in the report."
}
elseif ($RunId -and $missing.Count -gt 0) {
    Write-Host "$($missing.Count) cell(s) with history had no row for run '$RunId', all accounted for by plans that didn't run in this queue. See 'Candidate missing' in the report."
}

# Post regression-check status to Log Analytics. One row per (run_id × scenario
# × version × tier) — aggregated up from the per-sampler cell results so the
# Workbook can join them to load-test rows by run_id. parse_status =
# 'regression_check' marks the row type so the Workbook's load-test queries
# can filter it out cleanly.
#
# Same defensive posture as publish-load-test-results.ps1: failure here warns
# and continues (the gate's pass/fail and the build artifact remain authoritative;
# this is the queryable mirror).
if ($LogAnalyticsDceUri -and $LogAnalyticsDcrImmutableId -and $LogAnalyticsStreamName) {
    # Re-walk the cells with both their candidate run row and computed verdict.
    # $regressions / $improvements / $stable / $insufficient have summary fields
    # but not the candidate's run_id / scenario, so we look those up here.
    $regSet  = @{}
    $insufSet = @{}
    foreach ($r in $regressions)  { $regSet["$($r.Version)__$($r.Tier)__$($r.Sampler)"] = $true }
    foreach ($r in $insufficient) { $insufSet["$($r.Version)__$($r.Tier)__$($r.Sampler)"] = $true }

    $statusByGroup = @{}   # key: run_id|scenario|version|tier
    # The candidates the grading loop chose - re-deriving them here would both
    # re-sort every cell and risk disagreeing with the graded verdict.
    foreach ($cellKey in $candidateByCell.Keys) {
        $candidate = $candidateByCell[$cellKey]
        $parts     = $cellKey -split '__', 3
        $version   = $parts[0]
        $tier      = $parts[1]
        $samp      = $parts[2]

        $isReg   = $regSet.ContainsKey($cellKey)
        $isInsuf = $insufSet.ContainsKey($cellKey)

        $groupKey = "$($candidate.run_id)|$($candidate.scenario)|$version|$tier"
        if (-not $statusByGroup.ContainsKey($groupKey)) {
            $statusByGroup[$groupKey] = [pscustomobject]@{
                run_id              = $candidate.run_id
                scenario            = $candidate.scenario
                umbraco_version     = $version
                infra_tier          = $tier
                regressed_samplers  = New-Object System.Collections.Generic.List[string]
                insufficient_count  = 0
                checked_count       = 0
            }
        }
        $g = $statusByGroup[$groupKey]
        $g.checked_count++
        if ($isReg)   { $g.regressed_samplers.Add($samp) }
        if ($isInsuf) { $g.insufficient_count++ }
    }
    # A tier that published nothing has no candidate cell, so no group yet.
    if ($RunId) {
        foreach ($vt in $incompleteVersionTiers.Keys) {
            $p = $vt -split '__', 2
            $groupKey = "$RunId|$Scenario|$($p[0])|$($p[1])"
            if (-not $statusByGroup.ContainsKey($groupKey)) {
                $statusByGroup[$groupKey] = [pscustomobject]@{
                    run_id = $RunId; scenario = $Scenario; umbraco_version = $p[0]; infra_tier = $p[1]
                    regressed_samplers = New-Object System.Collections.Generic.List[string]
                    insufficient_count = 0; checked_count = 0
                }
            }
        }
    }

    if ($statusByGroup.Count -gt 0) {
        $now = (Get-Date).ToUniversalTime().ToString("o")
        $rows = foreach ($g in $statusByGroup.Values) {
            $regressedList = ($g.regressed_samplers -join ',')
            $verdict =
                if ($g.regressed_samplers.Count -gt 0) { 'regress' }
                # Before 'insufficient' and 'pass': cells this run should have
                # published are absent, so neither verdict would be true.
                elseif ($incompleteVersionTiers.ContainsKey("$($g.umbraco_version)__$($g.infra_tier)")) { 'incomplete' }
                elseif ($g.insufficient_count -eq $g.checked_count) { 'insufficient' }
                else { 'pass' }
            [pscustomobject]@{
                TimeGenerated      = $now
                run_id             = [string]$g.run_id
                scenario           = [string]$g.scenario
                umbraco_version    = [string]$g.umbraco_version
                infra_tier         = [string]$g.infra_tier
                parse_status       = 'regression_check'
                regression_status  = $verdict
                regressed_samplers = $regressedList
                regressed_count    = $g.regressed_samplers.Count
            }
        }

        Write-Host ""
        Write-Host "Posting $($rows.Count) regression-status row(s) to Log Analytics ($LogAnalyticsStreamName)"
        try {
            $token = az account get-access-token --resource https://monitor.azure.com --query accessToken -o tsv
            $body  = ConvertTo-Json -InputObject @($rows) -Depth 5 -Compress -AsArray
            $url   = "$LogAnalyticsDceUri/dataCollectionRules/$LogAnalyticsDcrImmutableId/streams/${LogAnalyticsStreamName}?api-version=2023-01-01"
            Invoke-RestMethod -Uri $url -Method Post -Body $body -ContentType "application/json" `
                -Headers @{ Authorization = "Bearer $token" } | Out-Null
            Write-Host "   ok"
        }
        catch {
            $msg = "Regression-status ingestion failed: $($_.Exception.Message). Build artifact ($OutputPath) remains authoritative."
            Write-Warning $msg
            Write-Host "##vso[task.logissue type=warning]$msg"
        }
    }
}

if ($exitOnRegression) { exit 1 }
