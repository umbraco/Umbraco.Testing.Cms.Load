# publish-load-test-results.ps1 on a standard frontend run, with `az` stubbed:
# the main publish path, which had no test of its own. A standard run is
# driven for a 300 s settle-in before its measured window; what started in
# the settle-in is left out, failed requests count as failures but are no
# latency sample, and a run whose samples cover too little of the measured
# window is published with a warning.
Describe 'publish-load-test-results: standard frontend run' {
    BeforeAll {
        $script:work = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid()))
        $script:tfBuild = $env:TF_BUILD
        $env:TF_BUILD = $null

        function global:az {
            $a = $args -join ' '
            if ($a -like 'storage account keys list*') { return 'fake-key' }
            if ($a -like 'storage blob upload-batch *') { return }
            if ($a -like 'storage blob upload *') {
                Copy-Item -LiteralPath $args[[array]::IndexOf($args, '--file') + 1] -Destination $global:PublishTestUploaded -Force
                return
            }
            throw "unexpected az call in test: $a"
        }

        # 300 s of settle-in (slow, 5 s each) then $MeasuredSeconds of one
        # request a second, from 07-12-2026 17:47:00 UTC. Two measured requests
        # fail after 60 s (a client timeout), stamped, as Locust does, when they
        # end - late enough that they also started in the measured window.
        function script:Invoke-Publish([string]$Name, [int]$MeasuredSeconds, [int]$DurationSeconds) {
            $global:PublishTestUploaded = Join-Path $work "$Name.ndjson"
            $results = New-Item -ItemType Directory -Path (Join-Path $work $Name)
            $lines = [System.Collections.Generic.List[string]]::new()
            $lines.Add('timeStamp,elapsed,label,responseCode,responseMessage,threadName,dataType,success,failureMessage,bytes,sentBytes,grpThreads,allThreads,URL,Latency,IdleTime,Connect')
            $t0 = 1796665620000
            foreach ($i in 0..299) {
                $lines.Add("$($t0 + $i * 1000),5000,Page,200,OK,t-1,text,true,,2000,100,1,1,https://example.invalid/p,5000,0,1")
            }
            foreach ($i in 0..($MeasuredSeconds - 1)) {
                $ts = $t0 + (300 + $i) * 1000
                if ($i -in 80, 90) {
                    $lines.Add("$ts,60000,Page,RetriesExceeded,timeout,t-1,text,false,timeout,0,100,1,1,https://example.invalid/p,0,0,1")
                } else {
                    $lines.Add("$ts,$(10 + $i % 7),Page,200,OK,t-1,text,true,,2000,100,1,1,https://example.invalid/p,5,0,1")
                }
            }
            $lines | Set-Content -LiteralPath (Join-Path $results 'engine1_results.csv')
            $err = $null
            $warnings = & "$PSScriptRoot/../publish-load-test-results.ps1" `
                -ResultsDir $results.FullName `
                -HistoryResourceGroup rg -StorageAccountName sa -ContainerName c `
                -BuildId 4244 -Commit abcdef1234 -Branch test -RunStartedAt '2026-12-07 17:17:00+00:00' `
                -UmbracoVersion 17.8.2 -DotNetVersion v10.0 -AppServiceSku P1v3 -PoolDtuMax 50 -SeederPreset Medium `
                -Tier Standard -Scenario Default -UserCount 50 -SpawnRate 1 -DurationSeconds $DurationSeconds -SkipWarmup False `
                -TestCaseId '17.8.2__Standard__Default' -RampTimeSeconds 0 -LoadProfile standard `
                -LoadTestStartTime '' -LoadTestEndTime '2026-12-07T18:03:00.0000000Z' -AppServiceResourceId '' `
                -AppServicePlanResourceId '/subscriptions/x/plan' -SqlDatabaseResourceId '/subscriptions/x/db' `
                -UmbracoBuild '17.8.2+6085291' -SeederBuild '17.0.0.26-beta.3+98f3fe8' -SdkVersion '10.0.101' `
                -LogAnalyticsDceUri '' -LogAnalyticsDcrImmutableId '' -LogAnalyticsStreamName '' -LogAnalyticsSeriesStreamName '' `
                6>$null 3>&1 2>$null
            $rows = @(Get-Content -LiteralPath $global:PublishTestUploaded | ForEach-Object { $_ | ConvertFrom-Json })
            [pscustomobject]@{ Page = @($rows | Where-Object { $_.scenario_name -eq 'Page' })[0]; Warnings = ($warnings | Out-String) }
        }

        $script:full = Invoke-Publish -Name 'full' -MeasuredSeconds 120 -DurationSeconds 120
        $script:short = Invoke-Publish -Name 'short' -MeasuredSeconds 120 -DurationSeconds 600
    }
    AfterAll {
        $env:TF_BUILD = $script:tfBuild
        Remove-Item -Path Function:\az -ErrorAction SilentlyContinue
        Remove-Variable -Name PublishTestUploaded -Scope Global -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'leaves the 300 s settle-in out' {
        $full.Page.excluded_seconds | Should -Be 300
        $full.Page.request_count    | Should -Be 120
    }

    It 'counts the timeouts as failures but not as latency samples' {
        $full.Page.failure_count | Should -Be 2
        $full.Page.p99_ms        | Should -BeLessThan 100
        $full.Page.max_ms        | Should -BeLessThan 100
    }

    It 'publishes the deployed builds and the mean response size of the successful requests' {
        $full.Page.umbraco_build | Should -Be '17.8.2+6085291'
        $full.Page.seeder_build  | Should -Be '17.0.0.26-beta.3+98f3fe8'
        $full.Page.sdk_version   | Should -Be '10.0.101'
        $full.Page.avg_bytes     | Should -Be 2000
    }

    It 'does not call a full run cut short' {
        $full.Warnings | Should -Not -Match 'cut short'
    }

    It 'publishes a run that was cut short, and says so' {
        $short.Page.request_count | Should -Be 120
        [double]$short.Page.observed_span_seconds | Should -BeLessThan 480
        $short.Warnings | Should -Match 'cut short'
    }
}
