# publish-load-test-results.ps1 on a ramp run, with `az` stubbed. The ramp
# profile excludes no settle-in, so its cutoff is 0 - and build 311217, the
# first ramp run after the measured-window recompute was added, crashed there:
# [math]::Max(0, <epoch ms>) bound to the Int32 overload and threw on the
# timestamp, after the load test had run and before any row was published.
Describe 'publish-load-test-results: ramp profile' {
    BeforeAll {
        $script:work = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid()))
        $script:tfBuild = $env:TF_BUILD
        $env:TF_BUILD = $null
        $global:PublishTestUploaded = Join-Path $work 'uploaded.ndjson'

        function global:az {
            $a = $args -join ' '
            if ($a -like 'storage account keys list*') { return 'fake-key' }
            # The raw engine files, saved beside the summary.
            if ($a -like 'storage blob upload-batch *') { return }
            if ($a -like 'storage blob upload *') {
                Copy-Item -LiteralPath $args[[array]::IndexOf($args, '--file') + 1] -Destination $global:PublishTestUploaded -Force
                return
            }
            throw "unexpected az call in test: $a"
        }

        # Three minutes of requests, one a second, from 07-12-2026 17:47:00 UTC
        # (1796665620000 ms - a timestamp no Int32 holds).
        $results = New-Item -ItemType Directory -Path (Join-Path $work 'results')
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add('timeStamp,elapsed,label,responseCode,responseMessage,threadName,dataType,success,failureMessage,bytes,sentBytes,grpThreads,allThreads,URL,Latency,IdleTime,Connect')
        foreach ($i in 0..179) {
            $lines.Add("$(1796665620000 + $i * 1000),$(10 + $i % 7),Page,200,OK,t-1,text,true,,2000,100,1,1,https://example.invalid/p,5,0,1")
        }
        $lines | Set-Content -LiteralPath (Join-Path $results 'engine1_results.csv')

        $script:publishError = $null
        try {
            & "$PSScriptRoot/../publish-load-test-results.ps1" `
                -ResultsDir $results.FullName `
                -HistoryResourceGroup rg -StorageAccountName sa -ContainerName c `
                -BuildId 4243 -Commit abcdef1234 -Branch test -RunStartedAt '2026-12-07 17:17:00+00:00' `
                -UmbracoVersion 17.8.2 -DotNetVersion v10.0 -AppServiceSku P1v3 -PoolDtuMax 50 -SeederPreset Medium `
                -Tier Standard -Scenario Heartbeat -UserCount 300 -SpawnRate 1 -DurationSeconds 600 -SkipWarmup False `
                -TestCaseId '17.8.2__Standard__Heartbeat' -RampTimeSeconds 0 -LoadProfile ramp `
                -LoadTestStartTime '' -LoadTestEndTime '2026-12-07T18:03:00.0000000Z' -AppServiceResourceId '' `
                -AppServicePlanResourceId '/subscriptions/x/plan' -SqlDatabaseResourceId '/subscriptions/x/db' `
                -LogAnalyticsDceUri '' -LogAnalyticsDcrImmutableId '' -LogAnalyticsStreamName '' -LogAnalyticsSeriesStreamName '' `
                6>$null 3>$null
        } catch { $script:publishError = $_ }
    }
    AfterAll {
        $env:TF_BUILD = $script:tfBuild
        Remove-Item -Path Function:\az -ErrorAction SilentlyContinue
        Remove-Variable -Name PublishTestUploaded -Scope Global -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'publishes the run instead of throwing on the epoch timestamps' {
        $script:publishError | Should -BeNullOrEmpty
        $global:PublishTestUploaded | Should -Exist
    }

    It 'publishes every request of the ramp, with nothing excluded' {
        $rows = @(Get-Content -LiteralPath $global:PublishTestUploaded | ForEach-Object { $_ | ConvertFrom-Json })
        $page = @($rows | Where-Object { $_.scenario_name -eq 'Page' })
        $page.Count | Should -Be 1
        $page[0].parse_status     | Should -Be 'ok'
        $page[0].load_profile     | Should -Be 'ramp'
        $page[0].request_count    | Should -Be 180
        $page[0].excluded_seconds | Should -Be 0
    }
}
