#requires -Version 7.3

# Idempotently ensure the long-lived "monitoring" infra exists: a Log Analytics
# workspace, a custom table for load-test summary rows, a Data Collection
# Endpoint + Rule for the Logs Ingestion API, and a role assignment so the
# pipeline service principal can POST rows.
#
# First run creates; subsequent runs no-op (or reconcile drift on the table /
# DCR JSON). Mirrors the ensure-history-infra.ps1 pattern.
#
# Outputs at the end (also written to the named env-vars when -EmitPipelineVars
# is set, so an Azure DevOps task can hand them to publish-load-test-results.ps1):
#   - DceUri
#   - DcrImmutableId
#   - StreamName  (Custom-LoadTestSummary_CL)
#
# Prereqs:
#   - az CLI logged in
#   - History RG already exists (created by ensure-history-infra.ps1)
#   - The pipeline service principal's object ID (-IngestPrincipalId)

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$HistoryResourceGroup,
    [Parameter(Mandatory = $true)] [string]$HistoryLocation,
    [Parameter(Mandatory = $true)] [string]$WorkspaceName,
    [Parameter(Mandatory = $true)] [string]$DceName,
    [Parameter(Mandatory = $true)] [string]$DcrName,
    [Parameter(Mandatory = $true)] [string]$IngestPrincipalId,
    [string]$TableName = "LoadTestSummary_CL",
    # Companion table for per-minute resource-pressure time series. One row per
    # (run × metric × minute) — populated by publish-load-test-results.ps1 from
    # the raw Azure Monitor datapoints that Get-MetricSummary today averages
    # away. The dashboard's per-run drill-down reads from this.
    [string]$SeriesTableName = "LoadTestSeries_CL",
    # Client-side perceived-latency table (Playwright workload). Semantically
    # distinct from the throughput tables, so it gets its own table + stream
    # rather than overloading LoadTestSummary_CL.
    [string]$ClientTableName = "ClientMeasurement_CL",
    # Days the custom tables retain data. LA includes 31 days free; beyond
    # that is ~$0.12/GB/month. At our row size + cadence this is fractions
    # of a cent per year for 365-day retention. Bumping >2y requires Sentinel
    # or an Auxiliary Logs tier — out of scope here.
    [int]$RetentionDays = 365,
    [switch]$EmitPipelineVars
)

$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $true

. "$PSScriptRoot/_helpers.ps1"

$tags = @("project=umbraco-loadtest", "managed_by=ensure-script")

# Schema shared between the custom table and the DCR's stream declaration. Keep
# in sync with the field set produced by publish-load-test-results.ps1's
# $metadata + per-sampler row construction. Columns added here without a
# matching field in the publisher are tolerated (ingest as null); fields added
# in the publisher without a matching column here are dropped at ingestion.
$columns = @(
    @{ name = "TimeGenerated";                          type = "datetime" }
    # Same wall-clock value as TimeGenerated today (both sourced from
    # $(System.PipelineStartTime)) but kept distinct so the original run
    # time survives any future re-ingest or backfill that would otherwise
    # overwrite TimeGenerated with the ingest moment.
    @{ name = "run_started_at";                         type = "datetime" }
    @{ name = "run_id";                                 type = "string"   }
    @{ name = "test_case_id";                           type = "string"   }
    @{ name = "commit";                                 type = "string"   }
    @{ name = "branch";                                 type = "string"   }
    @{ name = "umbraco_version";                        type = "string"   }
    @{ name = "dotnet_version";                         type = "string"   }
    @{ name = "app_service_sku";                        type = "string"   }
    @{ name = "sql_sku";                                type = "string"   }
    # pool_dtu_max replaces sql_sku in the Elastic Pool model (per-DB DTU cap).
    # sql_sku is kept as a column so any historical rows from before the rename
    # remain queryable; new rows write pool_dtu_max and leave sql_sku empty.
    @{ name = "pool_dtu_max";                           type = "int"      }
    @{ name = "seeder_preset";                          type = "string"   }
    @{ name = "seeder_duration_seconds";                type = "real"     }
    # Umbraco.Cms.TestDataSeeder package build the run installed (from
    # scripts/seeder-versions.json). Part of the "same setup" key that medians
    # and regression baselines group by - majors have changed seeder build.
    @{ name = "seeder_package_version";                 type = "string"   }
    # The processor the site ran on (Heartbeat runs only; empty otherwise).
    # Part of the setup key medians and baselines group by (Get-ProcessorKey
    # in _history-helpers.ps1); an empty value is a setup of its own.
    @{ name = "processor";                              type = "string"   }
    # What the seeder actually created, from /umbraco/api/seederstatus/inventory
    # at warm-up. Lets a cross-version comparison check the sites held the same
    # content instead of assuming each major's seeder build produced it. Null
    # when warm-up was skipped or the inventory probe failed.
    @{ name = "seeded_content_total";                   type = "int"      }
    @{ name = "seeded_root_sections";                   type = "int"      }
    @{ name = "seeded_media_images";                    type = "int"      }
    @{ name = "seeded_media_files";                     type = "int"      }
    # Whole-site pauses in the run (Get-StallWindows): how many, and their
    # total length. Run-level, repeated on every row of the run.
    @{ name = "stall_count";                            type = "int"      }
    @{ name = "stall_seconds";                          type = "real"     }
    # Shorter whole-site slow spells the pause count does not see
    # (Get-SlowSeconds), the share of requests taking 1 s or more, and all
    # successful requests of the run pooled into one distribution. Run-level.
    @{ name = "slow_seconds";                           type = "int"      }
    @{ name = "requests_over_1s_pct";                   type = "real"     }
    @{ name = "pooled_p50_ms";                          type = "int"      }
    @{ name = "pooled_p95_ms";                          type = "int"      }
    @{ name = "pooled_p99_ms";                          type = "int"      }
    # What the samples cover and what was left out before them (a run cut
    # short keeps its configured duration_seconds), the profile by name, and
    # how the seeder ended at provision time.
    @{ name = "observed_span_seconds";                  type = "real"     }
    @{ name = "excluded_seconds";                       type = "int"      }
    @{ name = "load_profile";                           type = "string"   }
    @{ name = "seeder_status";                          type = "string"   }
    # The exact builds deployed ("17.8.2+6085291") and the SDK that built the
    # site, from the install script. Null before this field existed.
    @{ name = "umbraco_build";                          type = "string"   }
    @{ name = "seeder_build";                           type = "string"   }
    @{ name = "sdk_version";                            type = "string"   }
    # Region of the site ("westeurope"), from its App Service plan.
    @{ name = "region";                                 type = "string"   }
    # Per sampler: mean response size of the successful requests.
    @{ name = "avg_bytes";                              type = "real"     }
    @{ name = "infra_tier";                             type = "string"   }
    @{ name = "scenario";                               type = "string"   }
    @{ name = "scenario_name";                          type = "string"   }
    # Backoffice JMeter mode emits one publish per .jmx file (ViewHomePage,
    # MemberLogin, SaveContent, ...). jmeter_test_name carries the .jmx stem
    # so the dashboard can split per-test results within a single (version ×
    # tier) run. Empty for Locust runs and for backoffice runs that pre-date
    # the multi-.jmx loop.
    @{ name = "jmeter_test_name";                       type = "string"   }
    @{ name = "request_type";                           type = "string"   }
    @{ name = "parse_status";                           type = "string"   }
    # Bumped whenever a change alters HOW the published numbers are computed
    # (not the product code under test) - e.g. excluding the VU ramp-up window
    # from percentile/error/throughput stats. check-regression.ps1 only draws
    # baseline candidates from prior runs with a matching version, so a
    # methodology change reads as "insufficient history" for a few runs
    # instead of a misleading regression/improvement verdict. Absent on rows
    # published before this column existed - never matches an explicit version.
    @{ name = "methodology_version";                    type = "int"      }
    @{ name = "user_count";                             type = "int"      }
    @{ name = "spawn_rate";                             type = "int"      }
    @{ name = "duration_seconds";                       type = "int"      }
    @{ name = "cold_start";                             type = "boolean"  }
    @{ name = "request_count";                          type = "int"      }
    @{ name = "failure_count";                          type = "int"      }
    @{ name = "engine_count";                           type = "int"      }
    @{ name = "error_rate";                             type = "real"     }
    @{ name = "avg_ms";                                 type = "real"     }
    @{ name = "p50_ms";                                 type = "real"     }
    @{ name = "p90_ms";                                 type = "real"     }
    @{ name = "p95_ms";                                 type = "real"     }
    @{ name = "p99_ms";                                 type = "real"     }
    @{ name = "min_ms";                                 type = "real"     }
    @{ name = "max_ms";                                 type = "real"     }
    @{ name = "requests_per_sec";                       type = "real"     }
    @{ name = "plan_CpuPercentage_avg";                 type = "real"     }
    @{ name = "plan_CpuPercentage_max";                 type = "real"     }
    @{ name = "plan_MemoryPercentage_avg";              type = "real"     }
    @{ name = "plan_MemoryPercentage_max";              type = "real"     }
    @{ name = "sql_dtu_consumption_percent_avg";        type = "real"     }
    @{ name = "sql_dtu_consumption_percent_max";        type = "real"     }
    @{ name = "sql_cpu_percent_avg";                    type = "real"     }
    @{ name = "sql_cpu_percent_max";                    type = "real"     }
    @{ name = "sql_log_write_percent_avg";              type = "real"     }
    @{ name = "sql_log_write_percent_max";              type = "real"     }
    @{ name = "sql_physical_data_read_percent_avg";     type = "real"     }
    @{ name = "sql_physical_data_read_percent_max";     type = "real"     }
    @{ name = "app_Http5xx_avg";                        type = "real"     }
    @{ name = "app_Http5xx_max";                        type = "real"     }
    @{ name = "app_Http4xx_avg";                        type = "real"     }
    @{ name = "app_Http4xx_max";                        type = "real"     }
    # Regression-check status fields. Populated by check-regression.ps1 in the
    # regressionCheck stage AFTER the load test completes. Rows with these
    # fields have parse_status='regression_check' as the row-type marker so
    # the Workbook can filter them in/out of summary queries cleanly.
    @{ name = "regression_status";                      type = "string"   }
    @{ name = "regressed_samplers";                     type = "string"   }
    @{ name = "regressed_count";                        type = "int"      }
)

# Per-minute time-series schema. Long, narrow, additive — one row per
# (run × metric × minute). Joined back to LoadTestSummary_CL by run_id when the
# workbook needs run-level context (scenario / version / tier already replicated
# here so the panel can render without a join for the common single-run drill).
$seriesColumns = @(
    @{ name = "TimeGenerated";    type = "datetime" }
    @{ name = "run_id";           type = "string"   }
    @{ name = "scenario";         type = "string"   }
    @{ name = "umbraco_version";  type = "string"   }
    @{ name = "infra_tier";       type = "string"   }
    # Per-.jmx tag (matches LoadTestSummary_CL's jmeter_test_name column).
    # Empty for Locust runs; populated for backoffice (JMeter) runs so the
    # dashboard can filter per-minute metrics to one .jmx file's execution
    # phase. Without this, the per-run drill-down chart shows all 6 .jmx
    # iterations concatenated on the time axis with no way to slice.
    @{ name = "jmeter_test_name"; type = "string"   }
    @{ name = "metric_name";      type = "string"   }
    @{ name = "value";            type = "real"     }
)

# Client-measurement schema, one row per (run × metric): run metadata + the
# emitter's summary stats + segment medians (null outside time_to_first_edit).
$clientColumns = @(
    @{ name = "TimeGenerated";          type = "datetime" }
    @{ name = "run_id";                 type = "string"   }
    @{ name = "commit";                 type = "string"   }
    @{ name = "branch";                 type = "string"   }
    @{ name = "umbraco_version";        type = "string"   }
    @{ name = "app_service_sku";        type = "string"   }
    @{ name = "pool_dtu_max";           type = "int"      }
    @{ name = "seeder_preset";          type = "string"   }
    @{ name = "seeder_package_version"; type = "string"   }
    @{ name = "infra_tier";             type = "string"   }
    @{ name = "scenario";               type = "string"   }
    @{ name = "metric";                 type = "string"   }
    @{ name = "count";                  type = "int"      }
    @{ name = "median_ms";              type = "real"     }
    @{ name = "p75_ms";                 type = "real"     }
    @{ name = "p95_ms";                 type = "real"     }
    @{ name = "min_ms";                 type = "real"     }
    @{ name = "max_ms";                 type = "real"     }
    @{ name = "stddev_ms";              type = "real"     }
    @{ name = "ttfb_ms";                type = "real"     }
    @{ name = "dcl_ms";                 type = "real"     }
    @{ name = "load_ms";                type = "real"     }
    @{ name = "lcp_ms";                 type = "real"     }
    @{ name = "seg_login_ms";           type = "real"     }
    @{ name = "seg_navigate_ms";        type = "real"     }
    @{ name = "seg_editor_ready_ms";    type = "real"     }
    @{ name = "seg_keystroke_ms";       type = "real"     }
    # Regression-check status fields, mirroring LoadTestSummary_CL's regression_*
    # columns. Populated by check-client-regression.ps1 after the client run
    # completes. Rows with these fields have metric='regression_check' as the
    # row-type marker (ClientMeasurement_CL has no parse_status column to
    # overload the way LoadTestSummary_CL does).
    @{ name = "regression_status";      type = "string"   }
    @{ name = "regressed_metrics";      type = "string"   }
    @{ name = "regressed_count";        type = "int"      }
)

$streamName       = "Custom-$TableName"
$seriesStreamName = "Custom-$SeriesTableName"
$clientStreamName = "Custom-$ClientTableName"

Write-Host "=== Ensuring monitoring infrastructure ==="
Write-Host "  RG:               $HistoryResourceGroup"
Write-Host "  Location:         $HistoryLocation"
Write-Host "  Workspace:        $WorkspaceName"
Write-Host "  Custom tables:    $TableName, $SeriesTableName, $ClientTableName (retention $RetentionDays days)"
Write-Host "  DCE / DCR:        $DceName / $DcrName"
Write-Host "  Ingest principal: $IngestPrincipalId"
Write-Host ""

function Test-AzResource([scriptblock] $Probe) {
    try { return [bool](& $Probe 2>$null) } catch { return $false }
}

# Resource group (history RG should already exist; create defensively).
Write-Host "-> Resource group"
if ((az group exists -n $HistoryResourceGroup) -eq 'true') {
    Write-Host "   already exists"
}
else {
    az group create -n $HistoryResourceGroup -l $HistoryLocation --tags $tags | Out-Null
    Write-Host "   created"
}

$subId = az account show --query id -o tsv

# Log Analytics workspace
Write-Host "-> Log Analytics workspace"
if (Test-AzResource { az monitor log-analytics workspace show -n $WorkspaceName -g $HistoryResourceGroup }) {
    Write-Host "   already exists"
}
else {
    az monitor log-analytics workspace create `
        -n $WorkspaceName `
        -g $HistoryResourceGroup `
        -l $HistoryLocation `
        --tags $tags | Out-Null
    Write-Host "   created"
}
$workspaceId = az monitor log-analytics workspace show -n $WorkspaceName -g $HistoryResourceGroup --query id -o tsv

# Custom tables. The az CLI's `monitor log-analytics workspace table create` doesn't
# expose the DCR-based custom-log path, so call the REST API directly. PUT is
# idempotent — re-running with the same schema is a no-op; adding columns is
# accepted as an in-place schema update.
function Set-CustomTable {
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [object[]]$Columns
    )
    Write-Host "-> Custom table $Name"
    $body = @{
        properties = @{
            retentionInDays = $RetentionDays
            schema = @{
                name    = $Name
                columns = $Columns
            }
        }
    } | ConvertTo-Json -Depth 6 -Compress
    $path = "/subscriptions/$subId/resourceGroups/$HistoryResourceGroup/providers/Microsoft.OperationalInsights/workspaces/$WorkspaceName/tables/${Name}?api-version=2022-10-01"
    $bodyFile = Join-Path ([IO.Path]::GetTempPath()) "loadtest-table-$([Guid]::NewGuid()).json"
    try {
        $body | Out-File -FilePath $bodyFile -Encoding utf8 -NoNewline
        az rest --method put --url "https://management.azure.com$path" --body "@$bodyFile" --headers "Content-Type=application/json" | Out-Null
        Write-Host "   created/updated"
    }
    finally {
        Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue
    }
}

Set-CustomTable -Name $TableName       -Columns $columns
Set-CustomTable -Name $SeriesTableName -Columns $seriesColumns
Set-CustomTable -Name $ClientTableName -Columns $clientColumns

# Data Collection Endpoint
Write-Host "-> Data Collection Endpoint"
if (Test-AzResource { az monitor data-collection endpoint show -n $DceName -g $HistoryResourceGroup }) {
    Write-Host "   already exists"
}
else {
    az monitor data-collection endpoint create `
        -n $DceName `
        -g $HistoryResourceGroup `
        -l $HistoryLocation `
        --public-network-access Enabled `
        --tags $tags | Out-Null
    Write-Host "   created"
}
$dceShow = az monitor data-collection endpoint show -n $DceName -g $HistoryResourceGroup -o json | ConvertFrom-Json
$dceId   = $dceShow.id
$dceUri  = $dceShow.logsIngestion.endpoint

# Data Collection Rule. Same idempotency story as the table — PUT through REST
# because the az CLI's DCR commands don't cover the Logs-Ingestion-API direct
# stream shape.
Write-Host "-> Data Collection Rule"
$dcrPath = "/subscriptions/$subId/resourceGroups/$HistoryResourceGroup/providers/Microsoft.Insights/dataCollectionRules/${DcrName}?api-version=2022-06-01"

# This DCR is SHARED with the load-test pipeline. A full-replace PUT drops any
# stream this script doesn't declare — so a load-test run from a branch without
# the client stream silently removes Custom-ClientMeasurement_CL, which then 400s
# as InvalidStream on the next client publish (and vice-versa). So MERGE: preserve
# foreign streams/dataFlows, own ours, and skip the PUT when nothing changed (a
# needless re-PUT triggers data-plane re-propagation that can briefly 400 a
# concurrent publish). NOTE: this merge logic must also live on whatever branch
# the load-test pipeline runs from, or that pipeline will still clobber.
$desiredStreams = @{
    $streamName       = @{ columns = $columns }
    $seriesStreamName = @{ columns = $seriesColumns }
    $clientStreamName = @{ columns = $clientColumns }
}
$ownStreamNames = @($desiredStreams.Keys)
$desiredFlows = $ownStreamNames | ForEach-Object {
    @{ streams = @($_); destinations = @("loadtest-workspace"); outputStream = $_; transformKql = "source" }
}

# Existing DCR (if any) — drives both the merge and the skip decision.
#
# The PUT below is a full replace, so "can't see the current streams" must never
# look like "there are none" - that's the clobber the merge logic prevents.
# Existence is therefore a name-filtered list, not a parsed error string, so the
# first-run path doesn't depend on az's wording: 0 matches = create, 1 match =
# GET it and treat any failure as fatal, list failure = refuse to PUT.
$existingDcr = $null

$dcrCount = az monitor data-collection rule list `
    --resource-group $HistoryResourceGroup `
    --query "length([?name=='$DcrName'])" -o tsv

if ($dcrCount -eq '0') {
    Write-Host "   no existing DCR (first run) - will create"
}
else {
    # It exists, so let the native-command preference throw on a failed read.
    $dcrGetRaw = az rest --method get --url "https://management.azure.com$dcrPath"
    try {
        $existingDcr = $dcrGetRaw | ConvertFrom-Json
    }
    catch {
        Write-PipelineError "Read the Data Collection Rule '$DcrName' but its body did not parse as JSON, so the existing stream set is unknown and a full-replace PUT would risk dropping streams owned by the other pipeline. Detail: $($_.Exception.Message)"
    }
    if (-not $existingDcr.properties) {
        Write-PipelineError "Data Collection Rule '$DcrName' exists but returned no 'properties', so its stream set is unknown and a full-replace PUT is unsafe."
    }
}

# Foreign streams/flows (owned by the other pipeline) are carried over untouched.
$mergedStreams = @{}
if ($existingDcr -and $existingDcr.properties.streamDeclarations) {
    foreach ($p in $existingDcr.properties.streamDeclarations.PSObject.Properties) {
        if ($ownStreamNames -notcontains $p.Name) { $mergedStreams[$p.Name] = $p.Value }
    }
}
foreach ($k in $desiredStreams.Keys) { $mergedStreams[$k] = $desiredStreams[$k] }
$foreignFlows = @()
if ($existingDcr -and $existingDcr.properties.dataFlows) {
    $foreignFlows = @($existingDcr.properties.dataFlows | Where-Object { $ownStreamNames -notcontains $_.outputStream })
}
$mergedFlows = @($foreignFlows) + @($desiredFlows)

# Preserve foreign destinations too: a carried-over foreign dataFlow may target a
# destination other than our 'loadtest-workspace' — of ANY kind (logAnalytics,
# azureMonitorMetrics, ...) — and the PUT must declare every destination its
# flows reference or ARM rejects it (400). Carry every foreign destination kind
# through verbatim, then add/replace our own logAnalytics entry.
$mergedDestinations = @{ logAnalytics = @() }
if ($existingDcr -and $existingDcr.properties.destinations) {
    foreach ($kind in $existingDcr.properties.destinations.PSObject.Properties) {
        if ($kind.Name -eq "logAnalytics") {
            foreach ($d in @($kind.Value)) {
                if ($d.name -ne "loadtest-workspace") {
                    $mergedDestinations.logAnalytics += @{ name = $d.name; workspaceResourceId = $d.workspaceResourceId }
                }
            }
        } else {
            # Non-logAnalytics kinds (e.g. azureMonitorMetrics) round-trip as-is.
            $mergedDestinations[$kind.Name] = $kind.Value
        }
    }
}
$mergedDestinations.logAnalytics += @{ name = "loadtest-workspace"; workspaceResourceId = $workspaceId }

# Steady-state skip: every owned stream already present with the same columns.
# Compares name AND type (sorted) so a type change with an unchanged name set
# (e.g. pool_dtu_max int->string) still forces a PUT rather than skipping it.
function Test-StreamUpToDate($existing, $name, $desiredCols) {
    $decl = $existing.properties.streamDeclarations.$name
    if (-not $decl) { return $false }
    $have = @($decl.columns  | ForEach-Object { "$($_.name):$($_.type)" } | Sort-Object) -join ','
    $want = @($desiredCols   | ForEach-Object { "$($_.name):$($_.type)" } | Sort-Object) -join ','
    return ($have -eq $want)
}
# A matching stream declaration isn't enough — a stream with no dataFlow routing
# it ingests nothing (400 InvalidStream). Require both before skipping the PUT.
function Test-FlowPresent($existing, $name) {
    if (-not $existing.properties.dataFlows) { return $false }
    return @($existing.properties.dataFlows | Where-Object { $_.outputStream -eq $name }).Count -gt 0
}
$upToDate = [bool]$existingDcr -and
    (Test-StreamUpToDate $existingDcr $streamName       $columns)       -and (Test-FlowPresent $existingDcr $streamName) -and
    (Test-StreamUpToDate $existingDcr $seriesStreamName $seriesColumns) -and (Test-FlowPresent $existingDcr $seriesStreamName) -and
    (Test-StreamUpToDate $existingDcr $clientStreamName $clientColumns) -and (Test-FlowPresent $existingDcr $clientStreamName)

if ($upToDate) {
    Write-Host "   all streams present with matching schema — skipping PUT (no churn)"
}
else {
    $dcrBody = @{
        location   = $HistoryLocation
        tags       = @{ project = "umbraco-loadtest"; managed_by = "ensure-script" }
        properties = @{
            dataCollectionEndpointId = $dceId
            streamDeclarations       = $mergedStreams
            destinations             = $mergedDestinations
            dataFlows                = $mergedFlows
        }
    } | ConvertTo-Json -Depth 8 -Compress
    $dcrBodyFile = Join-Path ([IO.Path]::GetTempPath()) "loadtest-dcr-$([Guid]::NewGuid()).json"
    try {
        $dcrBody | Out-File -FilePath $dcrBodyFile -Encoding utf8 -NoNewline
        az rest --method put --url "https://management.azure.com$dcrPath" --body "@$dcrBodyFile" --headers "Content-Type=application/json" | Out-Null
        Write-Host "   created/updated (merged $($mergedStreams.Count) stream(s): $($mergedStreams.Keys -join ', '))"
    }
    finally {
        Remove-Item $dcrBodyFile -Force -ErrorAction SilentlyContinue
    }
}
$dcrShow         = az rest --method get --url "https://management.azure.com$dcrPath" -o json | ConvertFrom-Json
$dcrId           = $dcrShow.id
$dcrImmutableId  = $dcrShow.properties.immutableId

# Role assignment: Monitoring Metrics Publisher on the DCR. Built-in role GUID
# is stable across tenants. Skip if an assignment for this principal already
# exists at this scope (re-running shouldn't accumulate duplicates).
Write-Host "-> Role assignment (Monitoring Metrics Publisher)"
$roleId = "3913510d-42f4-4e42-8a64-420c390055eb"
# @() forces array semantics: ConvertFrom-Json on '[]' returns $null in PS, so a
# bare $existing.Count would be missing instead of 0.
$existing = @(az role assignment list --assignee $IngestPrincipalId --scope $dcrId --role $roleId -o json | ConvertFrom-Json)
if ($existing.Count -gt 0) {
    Write-Host "   already assigned"
}
else {
    # Locally disable the throw-on-nonzero-exit preference so we can inspect
    # $LASTEXITCODE and print a useful remediation if the caller lacks
    # Microsoft.Authorization/roleAssignments/write at the DCR scope. The raw
    # NativeCommandExitException with the AuthorizationFailed payload buried
    # in the stack trace is unhelpful — the next person to fork this and hit
    # it would have to reverse-engineer what's needed.
    $prevPref = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        $createOutput = & az role assignment create `
            --assignee-object-id $IngestPrincipalId `
            --assignee-principal-type ServicePrincipal `
            --role $roleId `
            --scope $dcrId 2>&1
        $createExit = $LASTEXITCODE
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $prevPref
    }

    if ($createExit -eq 0) {
        Write-Host "   assigned"
    }
    elseif (($createOutput | Out-String) -match "AuthorizationFailed") {
        Write-Host ""
        Write-Host "=========================================================================="
        Write-Host "  Cannot auto-grant Monitoring Metrics Publisher on the DCR."
        Write-Host "  The principal running this script lacks"
        Write-Host "  Microsoft.Authorization/roleAssignments/write at the DCR scope."
        Write-Host ""
        Write-Host "  One-time fix — pick CLI or portal, then re-queue the pipeline."
        Write-Host ""
        Write-Host "  CLI (as a User Access Administrator on the RG):"
        Write-Host ""
        # PowerShell line-continuation char as a [char] literal — avoids all the
        # escape-in-string ambiguity around printing trailing backticks.
        $bt = [char]96
        Write-Host "    az role assignment create $bt"
        Write-Host "      --assignee-object-id $IngestPrincipalId $bt"
        Write-Host "      --assignee-principal-type ServicePrincipal $bt"
        Write-Host "      --role 'Monitoring Metrics Publisher' $bt"
        Write-Host "      --scope $dcrId"
        Write-Host ""
        Write-Host "  Portal: open the DCR (RG '$HistoryResourceGroup', resource '$DcrName')"
        Write-Host "          -> Access control (IAM) -> Add role assignment"
        Write-Host "    Role:   Monitoring Metrics Publisher"
        Write-Host "    Member: paste object ID  $IngestPrincipalId"
        Write-Host ""
        Write-Host "  The existence check above will see the grant on the next run and skip"
        Write-Host "  this step entirely."
        Write-Host "=========================================================================="
        Write-Host ""
        throw "Monitoring Metrics Publisher role grant requires a one-time manual setup. See remediation above."
    }
    else {
        # Anything else — quota, transient, network — surface the raw output.
        throw "az role assignment create failed (exit $createExit): $($createOutput | Out-String)"
    }
}

Write-Host ""
Write-Host "Monitoring infrastructure ready."
Write-Host ""
Write-Host "Wire these into publish-load-test-results.ps1 (or pass via pipeline variables):"
Write-Host "  DceUri:             $dceUri"
Write-Host "  DcrImmutableId:     $dcrImmutableId"
Write-Host "  StreamName:         $streamName"
Write-Host "  SeriesStreamName:   $seriesStreamName"
Write-Host "  ClientStreamName:   $clientStreamName"

if ($EmitPipelineVars) {
    # Azure DevOps logging-command output. isOutput=true is required for these
    # to cross stages (the publishing step lives in a later stage that depends
    # on the one running this script).
    Write-Host "##vso[task.setvariable variable=MonitoringDceUri;isOutput=true]$dceUri"
    Write-Host "##vso[task.setvariable variable=MonitoringDcrImmutableId;isOutput=true]$dcrImmutableId"
    Write-Host "##vso[task.setvariable variable=MonitoringStreamName;isOutput=true]$streamName"
    Write-Host "##vso[task.setvariable variable=MonitoringSeriesStreamName;isOutput=true]$seriesStreamName"
    Write-Host "##vso[task.setvariable variable=MonitoringClientStreamName;isOutput=true]$clientStreamName"
}
