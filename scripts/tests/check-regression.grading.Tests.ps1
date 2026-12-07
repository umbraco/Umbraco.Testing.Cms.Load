# check-regression.ps1's grading, with `az` stubbed: what counts as a
# regression once a cell has a baseline. A percentage alone fires on 1 ms and
# on one failed request, grades a whole-site pause as a slow version, and reads
# a run where nothing was graded as a pass.
Describe 'check-regression: grading against a baseline' {
    BeforeAll {
        $script:work = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid()))
        $global:RegressionTestBlob = Join-Path $work 'summary.ndjson'

        function global:az {
            $a = $args -join ' '
            if ($a -like 'storage account keys list*') { return 'fake-key' }
            if ($a -like 'storage blob list*') { return '["Default/19/summary.ndjson"]' }
            if ($a -like 'storage blob download*') {
                Copy-Item -LiteralPath $global:RegressionTestBlob -Destination $args[[array]::IndexOf($args, '--file') + 1] -Force
                return
            }
            throw "unexpected az call in test: $a"
        }

        # One frontend metric row. -Extra overrides or adds fields.
        function script:New-Row {
            param([int]$RunId, [int]$Day, [int]$P95 = 100, [int]$P99 = 150, [double]$ErrorRate = 0, [hashtable]$Extra = @{})
            $row = [ordered]@{ run_id = "$RunId"; run_started_at = ('2026-11-{0:00}T10:00:00Z' -f $Day); umbraco_version = '19.0.0-rc1'
                               infra_tier = 'Starter'; scenario = 'Default'; scenario_name = 'Page'
                               parse_status = 'ok'; cold_start = $false; user_count = 50; spawn_rate = 10; duration_seconds = 600
                               methodology_version = 6; load_profile = 'standard'; observed_span_seconds = 598
                               request_count = 6000; failure_count = [int][math]::Round($ErrorRate * 6000); stall_count = 0
                               p95_ms = $P95; p99_ms = $P99; error_rate = $ErrorRate }
            foreach ($k in $Extra.Keys) { $row[$k] = $Extra[$k] }
            $row | ConvertTo-Json -Compress
        }

        # Three baseline runs (days 18-20) followed by the candidate, run 500.
        function script:Set-History([string[]]$Baseline, [string]$Candidate) {
            @($Baseline) + @($Candidate) | Set-Content -LiteralPath $global:RegressionTestBlob
        }
        function script:New-Baseline([int]$P95 = 100, [int]$P99 = 150, [double]$ErrorRate = 0, [hashtable]$Extra = @{}) {
            foreach ($d in 18..20) { New-Row -RunId (400 + $d) -Day $d -P95 $P95 -P99 $P99 -ErrorRate $ErrorRate -Extra $Extra }
        }

        $script:check = {
            param([string]$Report, [string]$Culture = 'en-US')
            # Child process: the script ends in `exit`, which would end the test run.
            $azBody = (Get-Item Function:\az).ScriptBlock.ToString()
            $cmd = "[cultureinfo]::CurrentCulture = '$Culture'; function global:az { $azBody }; `$global:RegressionTestBlob = '$($global:RegressionTestBlob)'; " +
                   "& '$PSScriptRoot/../check-regression.ps1' -Scenario Default -HistoryResourceGroup rg -StorageAccountName sa -ContainerName c -RunId 500 -OutputPath '$Report'; exit `$LASTEXITCODE"
            $log = pwsh -NoProfile -Command $cmd 2>&1 | Out-String
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Log = $log; Report = (Get-Content -LiteralPath $Report -Raw) }
        }
    }
    AfterAll {
        Remove-Item -Path Function:\az -ErrorAction SilentlyContinue
        Remove-Variable -Name RegressionTestBlob -Scope Global -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'flags a p95 that is slower by more than the threshold and the noise' {
        Set-History (New-Baseline) (New-Row -RunId 500 -Day 22 -P95 115)
        $r = & $check (Join-Path $work 'slow.md')
        $r.ExitCode | Should -Be 1
        $r.Report | Should -Match '\*\*Result:\*\* 1 regressions'
        $r.Report | Should -Match '\+15\.0%'
    }

    It 'does not flag a 1 ms change, whatever its percentage' {
        Set-History (New-Baseline -P95 6 -P99 9) (New-Row -RunId 500 -Day 22 -P95 7 -P99 9)
        $r = & $check (Join-Path $work 'onems.md')
        $r.ExitCode | Should -Be 0
        $r.Report | Should -Match '\*\*Result:\*\* 0 regressions, 0 improvements, 1 stable'
        $r.Log | Should -Match 'PASS - no regressions \(1 stable'
    }

    It 'does not flag a change inside the spread of the baseline runs' {
        # Baseline p95 80 / 100 / 120: median 100, spread about 16 ms. 112 is +12% and inside it.
        $baseline = @((New-Row -RunId 418 -Day 18 -P95 80), (New-Row -RunId 419 -Day 19 -P95 100), (New-Row -RunId 420 -Day 20 -P95 120))
        Set-History $baseline (New-Row -RunId 500 -Day 22 -P95 112)
        $r = & $check (Join-Path $work 'spread.md')
        $r.ExitCode | Should -Be 0
        $r.Report | Should -Match '\*\*Result:\*\* 0 regressions'
    }

    It 'does not flag an improvement of 1 ms either' {
        Set-History (New-Baseline -P95 7 -P99 9) (New-Row -RunId 500 -Day 22 -P95 6 -P99 9)
        $r = & $check (Join-Path $work 'onemsbetter.md')
        $r.Report | Should -Match '\*\*Result:\*\* 0 regressions, 0 improvements, 1 stable'
    }

    It 'still flags a regression when one baseline run was an outlier' {
        # 100 / 100 / 100 / 100 / 600: the median is 100, and one slow run must not widen the noise floor to 200 ms.
        $baseline = @(foreach ($d in 16..19) { New-Row -RunId (400 + $d) -Day $d }) + @(New-Row -RunId 420 -Day 20 -P95 600)
        Set-History $baseline (New-Row -RunId 500 -Day 22 -P95 280)
        $r = & $check (Join-Path $work 'outlier.md')
        $r.ExitCode | Should -Be 1
        $r.Report | Should -Match '\+180\.0%'
    }

    It 'does not flag one failed request as an error-rate regression' {
        # 1 failure in 150 requests is +0.67pp, over the 0.5pp threshold.
        Set-History (New-Baseline -Extra @{ request_count = 150; failure_count = 0 }) (New-Row -RunId 500 -Day 22 -ErrorRate 0.0067 -Extra @{ request_count = 150; failure_count = 1 })
        $r = & $check (Join-Path $work 'onefail.md')
        $r.ExitCode | Should -Be 0
        $r.Report | Should -Match '\*\*Result:\*\* 0 regressions'
    }

    It 'flags two failed requests, with or without failure_count on the row' {
        # error_rate is published rounded to four decimals: 2 in 150 is 0.0133, and 0.0133 x 150 is 1.995.
        Set-History (New-Baseline -Extra @{ request_count = 150; failure_count = 0 }) (New-Row -RunId 500 -Day 22 -ErrorRate 0.0133 -Extra @{ request_count = 150; failure_count = 2 })
        (& $check (Join-Path $work 'twofail.md')).ExitCode | Should -Be 1
        $old = (New-Row -RunId 500 -Day 22 -ErrorRate 0.0133 -Extra @{ request_count = 150 }) -replace ',"failure_count":\d+', ''
        Set-History (New-Baseline -Extra @{ request_count = 150 }) $old
        (& $check (Join-Path $work 'twofail-old.md')).ExitCode | Should -Be 1
    }

    It 'grades a row from before request_count existed on the percentage alone' {
        $old = (New-Row -RunId 500 -Day 22 -ErrorRate 0.01) -replace ',"request_count":\d+', '' -replace ',"failure_count":\d+', '' -replace ',"stall_count":\d+', ''
        Set-History (New-Baseline) $old
        (& $check (Join-Path $work 'legacy.md')).ExitCode | Should -Be 1
    }

    It 'flags an error rate that amounts to several failed requests' {
        Set-History (New-Baseline) (New-Row -RunId 500 -Day 22 -ErrorRate 0.01)
        $r = & $check (Join-Path $work 'errors.md')
        $r.ExitCode | Should -Be 1
        $r.Report | Should -Match '\+1\.00pp'
    }

    It 'does not grade p99 on a run that had a whole-site pause, and says so' {
        Set-History (New-Baseline) (New-Row -RunId 500 -Day 22 -P99 8500 -Extra @{ stall_count = 1 })
        $r = & $check (Join-Path $work 'pause.md')
        $r.ExitCode | Should -Be 0
        $r.Report | Should -Match 'not graded: 1 pause\(s\) in this run'
    }

    It 'flags a run whose pauses go well beyond the baseline, even when p95 and errors are unchanged' {
        # Build 311217: 17.8.2 locked up twice (211 s in total) at an unchanged p95.
        Set-History (New-Baseline -Extra @{ stall_seconds = 0 }) (New-Row -RunId 500 -Day 22 -P99 60000 -Extra @{ stall_count = 2; stall_seconds = 211.2 })
        $r = & $check (Join-Path $work 'lockup.md')
        $r.ExitCode | Should -Be 1
        $r.Report | Should -Match '\| 211 / 0 \(whole-site pauses\) \|'
    }

    It 'does not flag pauses no longer than the worst baseline run had' {
        $baseline = @((New-Row -RunId 418 -Day 18 -Extra @{ stall_count = 1; stall_seconds = 25 }),
                      (New-Row -RunId 419 -Day 19), (New-Row -RunId 420 -Day 20))
        Set-History $baseline (New-Row -RunId 500 -Day 22 -Extra @{ stall_count = 1; stall_seconds = 30 })
        $r = & $check (Join-Path $work 'infra-pause.md')
        $r.ExitCode | Should -Be 0
    }

    It 'flags a throughput drop: a stalled site is sent fewer requests' {
        Set-History (New-Baseline -Extra @{ requests_per_sec = 10.0 }) (New-Row -RunId 500 -Day 22 -Extra @{ requests_per_sec = 6.0 })
        $r = & $check (Join-Path $work 'rps.md')
        $r.ExitCode | Should -Be 1
        $r.Report | Should -Match '-40\.0% / n/a \(throughput\)'
    }

    It 'does not flag a throughput change within the threshold' {
        Set-History (New-Baseline -Extra @{ requests_per_sec = 10.0 }) (New-Row -RunId 500 -Day 22 -Extra @{ requests_per_sec = 9.5 })
        (& $check (Join-Path $work 'rps-ok.md')).ExitCode | Should -Be 0
    }

    It 'flags a response size that changed: the site served something else' {
        # Build 307879: Umbraco 13 served a 1172-byte homepage instead of 3508.
        Set-History (New-Baseline -Extra @{ avg_bytes = 3508 }) (New-Row -RunId 500 -Day 22 -Extra @{ avg_bytes = 1172 })
        $r = & $check (Join-Path $work 'size.md')
        $r.ExitCode | Should -Be 1
        $r.Report | Should -Match 'n/a / -66\.6% \(response size\)'
    }

    It 'does not flag the response size the same version varies by between runs' {
        # 17.8.2 Page, builds 308328-311237: 8921 to 9033 bytes.
        Set-History (New-Baseline -Extra @{ avg_bytes = 8921 }) (New-Row -RunId 500 -Day 22 -Extra @{ avg_bytes = 9033 })
        (& $check (Join-Path $work 'size-ok.md')).ExitCode | Should -Be 0
    }

    It 'leaves a baseline run with a high error rate out of the baseline' {
        $baseline = @((New-Row -RunId 418 -Day 18 -ErrorRate 0.3), (New-Row -RunId 419 -Day 19), (New-Row -RunId 420 -Day 20))
        Set-History $baseline (New-Row -RunId 500 -Day 22 -P95 200)
        $r = & $check (Join-Path $work 'errbase.md')
        $r.ExitCode | Should -Be 0
        $r.Log | Should -Match 'NOT GRADED'
    }

    It 'does not compare a run in another region with the West Europe baseline' {
        Set-History (New-Baseline) (New-Row -RunId 500 -Day 22 -P95 200 -Extra @{ region = 'eastus' })
        $r = & $check (Join-Path $work 'region.md')
        $r.ExitCode | Should -Be 0
        $r.Log | Should -Match 'NOT GRADED'
    }

    It 'reads a row without a region as West Europe' {
        Set-History (New-Baseline) (New-Row -RunId 500 -Day 22 -P95 200 -Extra @{ region = 'westeurope' })
        (& $check (Join-Path $work 'region-we.md')).ExitCode | Should -Be 1
    }

    It 'takes baseline p99 from the runs without a pause' {
        # Two of five baseline runs paused. Their p99 must not hide a real +40% on the candidate.
        $baseline = @((New-Row -RunId 416 -Day 16 -P99 9000 -Extra @{ stall_count = 2 }),
                      (New-Row -RunId 417 -Day 17 -P99 9000 -Extra @{ stall_count = 1 }),
                      (New-Row -RunId 418 -Day 18 -P99 150), (New-Row -RunId 419 -Day 19 -P99 150), (New-Row -RunId 420 -Day 20 -P99 150))
        Set-History $baseline (New-Row -RunId 500 -Day 22 -P99 210)
        $r = & $check (Join-Path $work 'calm.md')
        $r.ExitCode | Should -Be 1
        $r.Report | Should -Match '\+40\.0%'
    }

    It 'does not grade p99 against fewer calm baseline runs than the minimum' {
        # Only one of three baseline runs had no pause: a p99 baseline of one run is no baseline.
        $baseline = @((New-Row -RunId 418 -Day 18 -P99 9000 -Extra @{ stall_count = 2 }),
                      (New-Row -RunId 419 -Day 19 -P99 9000 -Extra @{ stall_count = 1 }),
                      (New-Row -RunId 420 -Day 20 -P99 150))
        Set-History $baseline (New-Row -RunId 500 -Day 22 -P99 175)
        $r = & $check (Join-Path $work 'fewcalm.md')
        $r.ExitCode | Should -Be 0
        $r.Report | Should -Match 'not graded: only 1 of 3 baseline run\(s\) without a pause'
    }

    It 'keeps a run that was cut short out of the baseline' {
        # Day 20 covered 120 s of 600 s. Without it only two runs remain: not enough to grade.
        $baseline = @((New-Row -RunId 418 -Day 18), (New-Row -RunId 419 -Day 19), (New-Row -RunId 420 -Day 20 -Extra @{ observed_span_seconds = 120 }))
        Set-History $baseline (New-Row -RunId 500 -Day 22 -P95 200)
        $r = & $check (Join-Path $work 'short.md')
        $r.ExitCode | Should -Be 0
        $r.Report | Should -Match 'only 2 prior run\(s\)'
    }

    It 'says when the graded run itself was cut short' {
        Set-History (New-Baseline) (New-Row -RunId 500 -Day 22 -Extra @{ observed_span_seconds = 120 })
        $r = & $check (Join-Path $work 'candshort.md')
        $r.Report | Should -Match 'Graded on a run that was cut short.*19\.0\.0-rc1 / Starter / Page'
    }

    It 'does not print PASS when no cell had a baseline' {
        Set-History @((New-Row -RunId 419 -Day 19)) (New-Row -RunId 500 -Day 22 -P95 400)
        $r = & $check (Join-Path $work 'nobaseline.md')
        $r.ExitCode | Should -Be 0
        $r.Log | Should -Match 'NOT GRADED - nothing was checked: 1 cells skipped for insufficient baseline'
        $r.Log | Should -Not -Match 'PASS'
    }

    It 'writes the deltas with a decimal point on a decimal-comma machine' {
        Set-History (New-Baseline) (New-Row -RunId 500 -Day 22 -P95 115 -ErrorRate 0.01)
        $r = & $check (Join-Path $work 'culture.md') 'da-DK'
        $r.Report | Should -Match '\+15\.0%'
        $r.Report | Should -Match '\+1\.00pp'
        $r.Report | Should -Not -Match '\d,\d+(%|pp)'
    }
}
