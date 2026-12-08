# Umbraco Load Testing Infrastructure

A starting point for load testing Umbraco CMS on Azure using Terraform, Locust, and Azure Load Testing. The focus is establishing CMS performance baselines, but the infrastructure, pipeline, and test framework are designed to be reusable — other teams (Cloud, DXP, Workflow, Commerce, …) can fork the repo, add their own packages and configuration, and build team-specific scenarios on top of the same foundation.

## Goals

Establish repeatable CMS performance baselines across Umbraco versions, infrastructure tiers (Cloud-aligned `P0v3 → P3v3` apps × `20/50/100/200` DTU SQL), and scenarios — and ship a reusable pipeline + harness other teams can extend without rebuilding infra. Pipeline-failing thresholds are deferred until baselines exist (the regression-check stage will activate per-cell as ≥3 stable runs accrue).

## Overview

This project provisions isolated Azure environments for arbitrary combinations of **(Umbraco version × infrastructure tier × scenario × workload)**, seeds them with test data using [Umbraco.Cms.TestDataSeeder](https://www.nuget.org/packages/Umbraco.Cms.TestDataSeeder/), and runs load tests via Azure Load Testing service. Three workload modes ship: **frontend** (Locust — anonymous reads + contact-form submissions against rendered pages and the Delivery API), **backoffice** (JMeter — authenticated backoffice writes: SaveContent, PublishContent, SaveDocumentType, MemberLogin), and **client** (Playwright — browser-perceived backoffice load/edit timings, run on the pipeline agent via the separate `azure-pipeline-client.yml`). See "Workload modes" below.

**Supported Umbraco versions: v13–v19 (subject to seeder availability).** Each major maps to a specific .NET runtime (see [Umbraco-major → .NET-runtime map](#umbraco-major--net-runtime-map) below). Today **v13, v17, v18, and v19** have a published `Umbraco.Cms.TestDataSeeder` build; v14–v16 queues fail at validation with a clear message until the seeder ships for those majors. The version-per-major map lives in `scripts/seeder-versions.json` — a single file read by both `scripts/resolve-run-config.ps1` (validator-side) and `Terraform/modules/umbraco/scripts/install-umbraco-cms-on-appservice.ps1` (install-side); add an entry there when a new seeder version ships.

The `DeliveryApi` scenario is **v17+ only** — its `Program.cs` overlay uses v17's builder shape. The validator rejects the `DeliveryApi` + < v17 combination before provisioning. Use the `Default` scenario for older majors.

Locust (frontend) and JMeter (backoffice) tests both execute on Azure Load Testing's managed infrastructure (dedicated Standard_D4d_v4 VMs), not on the pipeline agent. This ensures consistent, reliable performance measurements.

A pipeline run is parameterised by a list of **test cases**. Each case picks:

- **Umbraco/.NET version pair** (e.g. `17.0.0` on `v10.0`)
- **Infrastructure tier** — `Starter` / `Standard` / `Pro` / `Enterprise`, defined in [`loadtests/tiers.json`](loadtests/tiers.json) (App Service Plan SKU + per-DB DTU cap inside a Standard-tier Elastic Pool)
- **Scenario** — a folder under `loadtests/scenarios/` containing the Umbraco `appsettings.json` overlay for that scenario plus optional `scenario.yaml` load-profile overrides

Cases on the same tier in one run share an App Service Plan; cases on different tiers each get their own. Tests within a run run sequentially (one App Service hot at a time) so each measurement gets the full plan capacity.

## Prerequisites

- Azure subscription with appropriate permissions. The pipeline service principal needs:
  - Standard create/manage rights on the ephemeral and history resource groups (Contributor is enough for resources). Both groups are created by the run itself, so in practice this is granted on the subscription.
  - **`Microsoft.Storage/storageAccounts/listKeys/action`** on the history storage account — Storage Account Contributor (or any role that includes `listKeys/action`) is enough. Downstream scripts (`publish-load-test-results.ps1`, `_history-helpers.ps1`) fetch the account key at runtime and authenticate with `--account-key`. RBAC + `--auth-mode login` would be a stricter alternative but requires `Microsoft.Authorization/roleAssignments/write` for the SP, which is a heavier permissions ask.
  - **`Microsoft.Authorization/roleAssignments/write`** on the history resource group (or specifically on the Data Collection Rule once it exists) — `ensure-monitoring-infra.ps1` grants the same SP "Monitoring Metrics Publisher" on the DCR so it can POST to the Logs Ingestion API. User Access Administrator on the history RG is sufficient.
  - **Directory read** in Microsoft Entra ID — the pipeline calls `az ad sp show` to resolve its own object ID for the role grant above. Default tenants allow this for any authenticated principal; locked-down tenants may need an explicit `Directory Readers` role assignment on the SP.
- Azure DevOps organization with:
  - Service connection to Azure (`terraform-umbraco-load-testing-az-connection`)
  - Variable group `umbraco-loadtest-history` with at minimum: `historyResourceGroup`, `historyLocation`, `historyLoadTestName`, `historyStorageAccount` (override the placeholder `loadtestchangeme` with a globally-unique 3-24 lowercase alphanumeric value), `historyContainer`.
  - These Marketplace extensions installed in the organization, for the tasks the pipelines use: a Terraform extension providing `TerraformInstaller@1` and `TerraformTaskV4@4`, and Azure Load Testing (`AzureLoadTest@1`). The SBOM pipeline additionally uses `upload-bom-dtrack@1`.
  - A paid Microsoft-hosted parallel job (or a self-hosted agent). Provisioning and each load-test case are jobs with `timeoutInMinutes: 360`; the free grant stops a job long before that.
- Terraform 1.13.3 in CI (the pipelines install it via `TerraformInstaller@1`; `Terraform/main.tf` itself accepts >= 1.3.9)
- PowerShell Core (pwsh) 7.3+ — earlier versions silently swallow native command failures (`dotnet build` errors etc.) because `$ErrorActionPreference = "Stop"` doesn't apply to native exit codes; 7.3 introduced `$PSNativeCommandUseErrorActionPreference` which the install script sets.

## First-time setup

A new team forking this project should:

1. **Pick a globally-unique storage account name** (3-24 lowercase alphanumeric chars). This will host the long-lived run history. Override `historyStorageAccount` in the variable group with this value — the placeholder `loadtestchangeme` is rejected by `ensure-history-infra.ps1`.
2. **Create the AzDO variable group** `umbraco-loadtest-history` with the five history variables above.
3. **Configure the service principal** with the permissions listed in Prerequisites. Contributor on the subscription covers the resources but **not** the role assignment: without `Microsoft.Authorization/roleAssignments/write` the first run fails in `ensureMonitoringInfra` and prints the one command an Owner has to run once (granting the principal "Monitoring Metrics Publisher" on the Data Collection Rule). After that one-time grant, Contributor is enough.
4. **Queue the pipeline once.** The first run creates the long-lived history infra (RG, ALT resource, storage account, container) **and the monitoring infra** (Log Analytics workspace, custom table, DCR, Workbook) alongside the per-case provisioning. The Workbook URL is printed in the `ensureMonitoringInfra` stage log — pin it to your Azure portal dashboard.
5. **(Local-dev users)** `az login` and verify you can list keys for the history storage account — `show-trends.ps1` / `check-regression.ps1` / `compare-runs.ps1` (history mode) run locally need the same `listKeys/action` the pipeline SP uses:
   ```bash
   az storage account keys list -n <your-history-storage-account> -g umbraco-loadtest-history-rg --query "[0].keyName" -o tsv
   ```
   If that command works, the analysis tools will work. If it fails with "AuthorizationFailed", grant yourself Storage Account Contributor (or higher) on the SA scope.
6. **Queue 3-5 baseline runs** with the same configuration to populate history (see "Establishing a baseline" below). Until cells have ≥ 3 prior runs, the pipeline's regression-check stage reports "insufficient baseline" and exits 0 — it's safe to enable from day one.

> ⚠️ Before queueing your first non-default run, skim the [Pitfalls](#pitfalls) section — security, name-length, overlay-precedence, and cleanup gotchas live there.

**History storage scales sub-linearly thanks to a lifecycle policy.** `ensure-history-infra.ps1` tiers blobs from Hot → Cool after 30 days (override via `-LifecycleCoolAfterDays`). Cool tier is ~3× cheaper than Hot for storage, retrieval is still instant, and the per-read cost is negligible at PS-tool / Workbook query frequency.

Archive tier transition is **disabled by default** (`-LifecycleArchiveAfterDays = 0`) because the policy filter is coarse — it applies to every blob in the container, including the small `summary.ndjson` files the PS analysis tools read. Archive saves another ~3× on storage but takes **hours** to rehydrate; reads against year-old `summary.ndjson` would fail with HTTP 409 until rehydration completes. Enable Archive only if you've segregated raw zips into a separate prefix and tightened the policy filter, or you're OK with the rehydration delay.

## Project Structure

```
├── azure-pipeline.yml           # Load test pipeline — Locust/JMeter (manual queue)
├── azure-pipeline-client.yml    # Client measurement pipeline — Playwright (manual queue)
├── azure-pipeline-sbom.yml      # SBOM + licence gate — npm client and Terraform providers (main + PRs)
├── README.md
│
├── dashboards/
│   └── loadtest.workbook.json   # Azure Workbook over LoadTestSummary_CL (+ "Client measurements" tab over ClientMeasurement_CL)
│
├── templates/
│   ├── load-test-job.yml        # Per-case load test job (Locust/JMeter)
│   ├── jobs/
│   │   └── client-measure-job.yml   # Per-tier Playwright client-measure job
│   └── stages/
│       ├── provision.yml        # Shared validate → ensureHistory → ensureMonitoring → provision stages
│       └── cleanup.yml          # Shared cleanup stage (both pipelines consume these two)
│
├── scripts/
│   ├── resolve-run-config.ps1          # Pipeline entry: resolves queue-time params + invokes validator
│   ├── prepare-test-cases.ps1          # Validator: validates testCases, flattens scenario appsettings,
│   │                                   #            resolves load profile, emits testCasesJson + resolvedTestCases
│   ├── ensure-history-infra.ps1        # Idempotently provisions long-lived RG, Azure Load Testing, storage
│   ├── ensure-monitoring-infra.ps1     # Idempotently provisions Log Analytics + custom tables + DCR/DCE
│   ├── deploy-workbook.ps1             # Idempotently deploys/updates the Azure Workbook from JSON
│   ├── backfill-monitoring.ps1         # Replay older blob-storage summary.ndjson into Log Analytics
│   ├── generate-loadtest-config.ps1    # Per-case ALT YAML config (testId, appComponents, failureCriteria)
│   ├── stop-all-app-services.ps1       # Pre-test and end-of-run sweep: stop App Services in the case set
│   ├── publish-load-test-results.ps1   # Exports per-test NDJSON + raw artifacts to history storage
│   ├── compare-runs.ps1                # Markdown delta report: two runs (CSV/history) or several versions
│   ├── show-trends.ps1                 # (version × tier) p95/p99/error% matrix from history NDJSON
│   ├── check-regression.ps1            # Compare latest run vs baseline-median; non-zero exit on regression (gate)
│   ├── publish-client-results.ps1      # Client measurement NDJSON → history blob (client/ prefix) + ClientMeasurement_CL
│   ├── check-client-regression.ps1     # Client measurement regression gate (median-of-last-N; report-only)
│   ├── parameterize-jmx.js             # One-time rewriter: convert hardcoded JMeter Arguments to ${__P()} refs
│   ├── _helpers.ps1                    # Shared helpers dot-sourced by other scripts (Get-Pct, Get-StorageAccountKey, …)
│   └── _history-helpers.ps1            # Shared helpers for the history-NDJSON consumers (dot-sourced)
│
├── loadtests/
│   ├── _helpers.py              # Shared workload mixin + inventory/Delivery API probes used by scenario locustfiles
│   ├── scenarios/<Name>/locustfile.py  # Scenario-specific workload, imports from _helpers
│   ├── tiers.json               # Tier catalog (Starter / Standard / Pro / Enterprise → SKUs + DTU caps)
│   └── scenarios/
│       ├── Default/
│       │   ├── AdditionalSetup/
│       │   │   └── appsettings.json     # {} — identity overlay
│       │   ├── jmeter/                  # backoffice workload (JMeter) — see "Workload modes" below
│       │   │   ├── v13/                 # one .jmx file per backoffice test (ViewHomePage, SaveContent, …)
│       │   │   └── v17/                 # v18 reuses v17/ via fallback (v19 too, unverified)
│       │   ├── locustfile.py            # frontend workload (Locust)
│       │   ├── client/                  # client workload (Playwright): lib/, fixtures/, measurements/, playwright.config.ts
│       │   └── scenario.yaml
│       └── DeliveryApi/
│           ├── AdditionalSetup/
│           │   ├── appsettings.json     # enables Umbraco:CMS:DeliveryApi
│           │   └── Program.cs           # registers .AddDeliveryApi() in builder chain
│           ├── locustfile.py
│           └── scenario.yaml
│
└── Terraform/
    ├── main.tf                  # Root module
    ├── variables.tf             # Input variables (testCases-shaped test_cases)
    ├── output.tf                # test_case_outputs map keyed by testCaseId
    ├── terraform.tfvars.example # Example configuration
    │
    └── modules/umbraco/
        ├── main.tf              # Reads tiers.json; for_each App Service Plan over tiers in use
        ├── variables.tf
        ├── output.tf
        │
        ├── scripts/
        │   └── install-umbraco-cms-on-appservice.ps1
        │
        └── versions/            # Per-case resources
            ├── main.tf          # SQL Server, Database, App Service (merges overlay into app_settings)
            ├── variables.tf
            └── output.tf
```

## Configuration

### Pipeline Parameters

The queue UI splits into three concerns: **what to test**, **which tiers to test it on**, and **how hard to test**. Each lives on its own knob so you can mix freely (e.g. "ramp profile against Standard only" or "smoke profile against all four tiers").

**What to test:**

| Parameter | Description | Default | Options |
|-----------|-------------|---------|---------|
| `umbracoVersion` | Umbraco CMS version. Free-text — accepts prereleases (`17.0.0-rc.1`, `17.1.0-beta.2`). Give several, comma-separated (`17.8.2,19.0.0`), to test them in one build — see [Several versions in one build](#several-versions-in-one-build). The validator accepts v13, v17, v18, v19 today (the majors with a published `Umbraco.Cms.TestDataSeeder` build - see `scripts/seeder-versions.json`); v14/v15/v16 fail validation with a "seeder hasn't shipped" message. Also checked against the package feeds the install uses for it: nuget.org plus the Umbraco prerelease and nightly MyGet feeds for a prerelease, so nightly tags like `18.2.0--rc.preview.84.g7df92f1` pass, and nuget.org only for a stable version, so one that is on MyGet but not yet released fails here; a version string that doesn't resolve on any of them (typo, or not published yet) fails validation with a clear message instead of surfacing 10+ minutes into provisioning. The major segment maps to the .NET runtime automatically (see table below). | 17.0.0 | free text |
| `scenario` | Scenario folder name (must match a folder under `loadtests/scenarios/`) | Default | extend the `values` list when adding scenarios |
| `workload` | Which workload to run. `frontend` runs the scenario's `locustfile.py` (anonymous reads + contact form). `backoffice` runs every `.jmx` under `scenarios/{scenario}/jmeter/v{major}/` sequentially (authenticated backoffice writes). See "Workload modes" below. The validator rejects backoffice when the chosen scenario has no `jmeter/v{major}/` folder. | frontend | `frontend`, `backoffice` |
| `backofficePlans` | Backoffice only: which JMeter plans to run. Delete entries at queue time to skip a plan (e.g. `SaveDocumentType`). Ignored for frontend; a plan with no `.jmx` for the resolved major is skipped anyway. | all six | edit the list at queue time |

**Which tiers:**

| Parameter | Description | Default |
|-----------|-------------|---------|
| `runStarter` | Run the Starter tier (P0v3 app, 20 DTU SQL) | true |
| `runStandard` | Run the Standard tier (P1v3 app, 50 DTU SQL) | false |
| `runPro` | Run the Pro tier (P2v3 app, 100 DTU SQL) | false |
| `runEnterprise` | Run the Enterprise tier (P3v3 app, 200 DTU SQL) | false |

At least one tier must be selected — the validator fails the run if all are unchecked.

**Load profile (intensity):**

| Profile | Seeder preset | VUs (frontend) | Spawn rate | Duration | Engines |
|---|---|---|---|---|---|
| `smoke` | Small | 20 | 10/s | 60s | 1 |
| `standard` | Medium | 50 | 10/s | 600s (backoffice: 300s per plan) | 1 |
| `ramp` | Medium | 0→300 | 1/s (linear) | 600s | 1 |

**Backoffice runs use lower VU counts.** A backoffice VU holds a full authenticated editor session (login → navigate → save/publish) — far heavier per VU than a frontend page-view, so the same count saturates much sooner (50 backoffice VUs peg even Standard's App CPU). Backoffice resolves to **smoke 5, standard 15, ramp 0→60**, single engine. See the backoffice override in `scripts/resolve-run-config.ps1`.

**The `ramp` profile** climbs load from 0 to the target across the whole run (Locust spawns at 1 VU/s; the JMeter thread group ramps over the full duration) to find the **saturation knee** — read it off the per-minute resource/error charts on the workbook's Runs tab (or the ALT portal's response-time-over-time). Ramp runs deliberately drive into saturation, so they relax the absolute failure criteria.

**Duration is the measured window.** A frontend run first drives a **settle-in** period that is not measured: 300 s for `standard`, 30 s for `smoke`, none for `ramp` or for a cold-start run (`skipWarmup`), which exists to measure that period (one rule, `Get-SettleInSeconds` in `scripts/_helpers.ps1`, read by both the load test config and the publish step). So a frontend `standard` run loads the site for 15 minutes per tier and measures the last 10. Backoffice (JMeter) runs have no settle-in.

The profile only encodes load intensity — the same profile can drive any combination of tiers. Tuning a profile is a single-place edit to the `switch` in `scripts/resolve-run-config.ps1`.

**.NET runtime is derived, not selected.** The prep step maps the Umbraco major version → required .NET runtime; the pipeline installs the matching SDK and Terraform sets the App Service runtime accordingly. Extend the map in `scripts/resolve-run-config.ps1` (and the seeder build per major in `scripts/seeder-versions.json`) when a new Umbraco major ships.

#### Umbraco-major → .NET-runtime map

| Umbraco major | App Service runtime | SDK installed by pipeline |
|---:|:---:|:---:|
| 13 | `v8.0` | `8.x` |
| 14 | `v8.0` | `8.x` |
| 15 | `v9.0` | `9.x` |
| 16 | `v9.0` | `9.x` |
| 17 | `v10.0` | `10.x` |
| 18 | `v10.0` | `10.x` |
| 19 | `v11.0` | `11.x` |

> **v19 note:** a Windows App Service on `v11.0` needs `azurerm` 5.15.0 or later, which is what `Terraform/.terraform.lock.hcl` pins (the provider validates `dotnet_version` against a fixed list; `v11.0` was added in [#33870](https://github.com/hashicorp/terraform-provider-azurerm/pull/33870), released in 5.15.0 on 24-11-2026, and `terraform validate` accepts it). When bumping the lock with `terraform init -upgrade -backend=false`, keep the `null`/`random` pins — `-upgrade` moves them too. Not yet confirmed by a pipeline run on this provider: that the App Service workers serve an 11.x runtime (`az webapp list-runtimes --os windows` listed `dotnet:11` on 20-11-2026).

**Multi-version comparisons:** give the versions comma-separated in one build (see [Several versions in one build](#several-versions-in-one-build)), or queue one build per version. ALT's Compare runs view aggregates across pipeline runs (testId is per-scenario, not per-pipeline-run).

**Run configuration (orthogonal knobs):**

| Parameter | Description | Default | Options |
|-----------|-------------|---------|---------|
| `azureRegion` | Azure region | West Europe | West Europe, North Europe, East US, West US 2 |
| `resourcePrefix` | Resource name prefix (max 16 chars) | umbraco-loadtest | — |
| `skipWarmup` | Skip warmup (test cold-start / cache warm-up behaviour) | false | true, false |
| `validationTimeoutMinutes` | How long resources stay alive after tests. Resume deletes the RG; Reject keeps it; timeout deletes | 60 | 15, 30, 60, 120, 240 |
| `poolDtuOverride` | Force every case onto a specific per-DB DTU cap (decouples DB sizing from tier) | Auto | Auto, 10, 20, 50, 100, 200 |
| `appSkuOverride` | Force every case onto a specific App Service Plan SKU (decouples app sizing from tier) | Auto | Auto, P0v3, P1v3, P2v3, P3v3 |
| `seederPresetOverride` | Force every case onto a specific TestDataSeeder preset (decouples content size from load profile) | Auto | Auto, Small, Medium, Large, Massive |

**Pool DTU override.** When set to a value other than `Auto`, every test case in the run uses the same per-DB DTU cap regardless of the tier's default — useful for "is SQL actually the bottleneck?" experiments. Default caps are Starter→20, Standard→50, Pro→100, Enterprise→200 (see `tiers.json`). The Elastic Pool's eDTU capacity is sized automatically to the smallest valid Standard pool that can hold a DB at the chosen cap.

**App SKU override.** Counterpart to `poolDtuOverride` on the app side. When set to a value other than `Auto`, every test case uses the same App Service Plan SKU regardless of the tier's default — useful for "is the app actually the bottleneck?" experiments. Default SKUs are Starter→P0v3, Standard→P1v3, Pro→P2v3, Enterprise→P3v3.

**Seeder preset override.** Decouples content size from the load profile. `Auto` keeps the existing coupling (smoke→Small; standard, ramp→Medium — Large currently hangs the seeder, see below); explicit values unlock off-diagonal combinations like Massive content + smoke load or Small content + ramp load, and are the only way to reach the Massive preset. Approximate seeder times: Small ~10 min, Medium ~3 min (re-verified 2026-08-22 at 178.62s post-logging-fix, was ~30 min before the Serilog quieting — Small/Large/Massive not yet re-verified and may also be faster than shown), Large ~60 min, Massive ~120 min.

**Fail on regression.** `failOnRegression` (default `false`) arms the regression gate for this run. Off = report-only: the stage still produces the full report and the Log Analytics status rows, it just never fails the pipeline. See [Regression gating](#regression-gating) for when to turn it on.

The validator (`scripts/prepare-test-cases.ps1`) catches typos, missing scenario folders, and duplicate `(umbraco, tier, scenario)` triples *before* any Azure resource is provisioned. It also enforces sensible ranges on the load profile values the profile resolver hands it (`userAmount` 1–1000, `spawnRate` 1–100, `testDuration` 30–7200 seconds), and charset-validates the free-text Umbraco version (letters, digits, dots, hyphens; max 100 chars) — that string becomes part of Azure resource names and is passed to the deploy script, so anything else is rejected at minute 0 rather than surfacing as a generic Azure 400 mid-apply.

### Several versions in one build

`umbracoVersion` takes up to four versions separated by commas, e.g. `17.8.2,19.0.0`. Each version gets its own site and database on every selected tier, and each is tested in turn, in the order given, with the other sites stopped.

Why use it: two versions on one tier share that tier's App Service plan, so they run on the same machine. Separate builds can land on different processors (we have seen both Intel and AMD on the same SKU), which makes processor time and response time per request differ for reasons that have nothing to do with the version. The processor each site ran on is in the Heartbeat scenario's `LoadTestHeartbeat started` log line — check that it matches before comparing times.

What to know:

- The second version on a tier always runs later than the first. To rule out an order effect, queue a second build with the versions swapped.
- Versions on different runtimes (17 on .NET 10, 19 on .NET 11) work: the agent installs both SDKs and each site's build is pinned to its own. At most two different SDKs per build.
- Each version adds an install and a full test per tier, so two versions take about twice as long. Each case runs in its own job, one after the other, and a case that fails does not stop the ones after it. A Microsoft-hosted agent stops a job at 360 minutes, so validation refuses a load profile whose single case is estimated above 320 minutes, and only warns when the whole build is long (the resource group, and its bill, lives until the end).
- The regression check reads the whole scenario when the versions span several majors; each version is still compared with its own history.
- The browser pipeline (`azure-pipeline-client.yml`) takes one version per build. Its tiers run as one job each, one after the other, like the load-test cases: a tier that fails does not stop the ones after it, and the client regression check still runs.

## Tiers

`loadtests/tiers.json` is the **single source of truth** for tier names + SKUs. Both Terraform (provisioning) and the PowerShell validator read this same file:

```json
{
  "tiers": {
    "Starter":    { "app_sku": "P0v3", "dtu_max": 20  },
    "Standard":   { "app_sku": "P1v3", "dtu_max": 50  },
    "Pro":        { "app_sku": "P2v3", "dtu_max": 100 },
    "Enterprise": { "app_sku": "P3v3", "dtu_max": 200 }
  }
}
```

`dtu_max` is the per-DB DTU cap inside the tier's Elastic Pool. Terraform computes the pool's eDTU capacity from this cap (smallest valid Standard pool size that can hold a DB at the cap).

Add a tier by adding a key here. Both the validator and Terraform will pick it up automatically — but to make a new tier queueable from the pipeline UI you also need to add a matching `run{Name}` boolean parameter in `azure-pipeline.yml` and a corresponding `if eq(parameters.run{Name}, true)` block in the tier-expansion list.

A pipeline run only provisions plans + pools for tiers actually referenced by its resolved test cases — an all-Standard run creates one App Service Plan + one SQL server + one Elastic Pool; a mixed-tier run creates one per distinct tier in use.

**SKU choice — why each tier gets a dedicated P-SKU.** Umbraco Cloud differentiates plans via dedicated App Service Plan SKUs (P0v3 / P1v3 / P2v3 / P3v3 across the four tiers), not via per-site quotas on a shared pool — so we provision one dedicated plan per tier in use with the same SKU progression. SQL side mirrors Cloud exactly: Standard-tier Elastic Pools with per-DB DTU caps of 20 / 50 / 100 / 200 DTUs for Starter / Standard / Pro / Enterprise. The two `*Override` queue-time parameters let an operator decouple app sizing from SQL sizing for bottleneck diagnosis (e.g. "P3v3 app + 20 DTU SQL" isolates the SQL contribution).

## Scenarios

A **scenario** is an Umbraco-side configuration variant. The layout mirrors how Umbraco's own [acceptance test repo](https://github.com/umbraco/Umbraco-CMS) organises tests — a folder per scenario, optionally with an `AdditionalSetup/appsettings.json` carrying the configuration overlay. A scenario with no Umbraco config to override (like `Default`) can either omit `AdditionalSetup/` entirely or ship an empty `{}`:

```
loadtests/scenarios/
  Default/
    AdditionalSetup/
      appsettings.json     # {} — identity overlay
    locustfile.py
    scenario.yaml          # description; no profile overrides
  DeliveryApi/             # ships in the repo
    AdditionalSetup/
      appsettings.json     # enables Umbraco:CMS:DeliveryApi (PublicAccess on)
      Program.cs           # code overlay: registers .AddDeliveryApi()
    locustfile.py
    scenario.yaml
  HeavyPage/               # ships in the repo
    AdditionalSetup/
      appsettings.json     # same settings as Heartbeat
      LoadTestHeavyPage.cs # code overlay: the /loadtest-heavy test page
    locustfile.py          # Heartbeat traffic + the heavy page at ~5%
    scenario.yaml          # includeOverlayFrom: Heartbeat
  RedisCache/              # add when needed
    AdditionalSetup/
      appsettings.json     # Redis-specific Umbraco keys
    locustfile.py
    scenario.yaml          # optional load profile overrides
```

The shipped scenarios are **`Default`** (traditional customer — rendered pages + media + write path) and **`DeliveryApi`** (headless customer — Content Delivery API + media + write path, no rendered-page traffic). A third, **`Heartbeat`**, is for diagnosing pauses and for comparing what versions cost per request (its once-a-minute cost lines, summed by `scripts/cost-report.ps1`; read its "CPU per request without those minutes" line, which leaves out a minute that compiled 3,000 or more methods: an hourly Umbraco job that uses Entity Framework Core first runs about 61 minutes after the site first started, compiles some 6,500 methods in one go, and lands in some runs' windows and not others depending on the case order), not for response times to quote: it runs the Default traffic against a site that also carries `AdditionalSetup/LoadTestHeartbeat.cs`, a hosted service that beats once a second on its own thread and times a garbage-collection pause, a thread-pool wait, a write to the site's file share, a write to local temp and a SQL round trip. Queue it when the publish step reports whole-site pauses, keep the site alive at the cleanup prompt, and read the `LoadTestHeartbeat` lines in `umbraco/Logs/UmbracoTraceLog.*.json` for the seconds of the pause: the header of the `.cs` file says how to read them. It also writes one line for every request that spent 100 ms or more inside the app (`LoadTestHeartbeat slow request`: path, time in the app, SQL commands and SQL time), and its site has App Service's HTTP log switched on, saved with the run as `http-logs/`: compare both with the load test's own time for the same request to see whether a slow request was slow inside Umbraco or outside it. `LoadTest:MinWorkerThreads` in its `AdditionalSetup/appsettings.json` raises the thread pool's minimum worker threads (0 leaves the .NET default of one per core); it is there to test whether page requests wait for a thread while form submits hold them, and a run with it above 0 is not a normal site. Its results are published under scenario `Heartbeat`, so they never mix with `Default` history in the scripts or on the workbook's Versions tab. Each run's Umbraco log is saved with the run (`umbraco-logs/` in the pipeline artifact and under `raw/` in history storage), so the site does not have to be kept alive to read it. Each scenario ships its own `locustfile.py` next to its `AdditionalSetup/` and declares its tasks explicitly, so the workload that runs for a given scenario is fully visible in that one file. Shared building blocks (inventory probe, Delivery API probe, `pick_url` helper) live in `loadtests/_helpers.py` and are imported by each scenario's locustfile.

A fourth, **`HeavyPage`**, is for comparing what versions cost on a page that makes Umbraco work hard, the way many real templates do: the Heartbeat scenario's traffic plus `/loadtest-heavy` at about 5% of requests (weight 6 of 119). That page (`AdditionalSetup/LoadTestHeavyPage.cs`) builds a two-level navigation menu from the published roots, then lists 100 published items depth-first from the first root, each with its breadcrumb, its URL and every property value read through Umbraco's value converters. Nothing in it is slow on purpose: its time goes into Umbraco's published-content cache, tree navigation, URL provider and value converters, so a change in those between versions shows on it, where a page slowed down by its own code would mostly measure that code. The work is fixed (same walk, same caps, same seeded content), and the page ends with `nodes=… urls=… values=…`, which should match between versions. It uses only calls that exist from Umbraco 13 to 19 (the template extensions `Children()` and `Ancestors()`, `IPublishedUrlProvider.GetUrl`, `IPublishedProperty.GetValue`) and skips unpublished roots, whose lookup by id is the path that locked 17.8.2 up. Its site also runs the Heartbeat's code (`includeOverlayFrom: Heartbeat` in its `scenario.yaml`), so `scripts/cost-report.ps1` shows the page as its own kind of request, `Heavy` (or `HeavyLoaded` when it ran SQL); the other kinds keep the Heartbeat scenario's weights. Read the `Heavy` line and the per-kind lines, not the whole-process CPU and memory per request: those include the heavy page and are not comparable with a Heartbeat run's. Results are published under scenario `HeavyPage`.

### Naming convention

Name scenarios after **what they configure**, not what they test. Examples that fit the convention: `Default`, `RedisCache`, `LuceneDisabled`, `BackofficeOnly`. Examples that don't: `BulkPublishTest`, `PerfRun3` — those are tests, not configs.

This matches Umbraco's pattern (`ContentSettingConfig`, `DeliveryApi`, `SMTP` …) and means future per-scenario test plans will live naturally inside the same folder.

### Naming constraints

Scenario names participate in Azure resource names (App Service is capped at 60 chars), so the validator enforces:

- **≤ 15 characters** (e.g. `RedisCache` ✓, `BackofficeOnly` ✓, `ContentDeliveryApi` ✗)
- **alphanumeric + hyphens only** (no underscores, dots, spaces). Folder names are matched case-strictly on every agent (the validator enumerates the actual folders and rejects mismatches with a "did you mean 'X'?" hint).

The `resource_name_prefix` Terraform variable is similarly capped at **16 chars** (validated). Default is `umbraco-loadtest`. The App Service name itself is `${prefix}-appservice-${hash}`, where `${hash}` is a fixed-length (12-char) hash of the full `test_case_id` (version + tier + scenario) — not the literal version/tier/scenario strings. This decouples the 60-char Azure cap from Umbraco version length entirely; a long nightly/prerelease tag (`18.2.0--rc.preview.84.g7df92f1`) is exactly as safe as `17.0.0`. The full `test_case_id` still lands in resource tags and the SQL database name (which stays literal — Azure SQL's 128-char cap has enough headroom that hashing isn't worth the readability loss there). See [Pitfalls › Name length](#name-length-long-umbraco-prereleases-break-the-60-char-app-service-cap).

### Sampler naming

A **sampler** is one operation within a scenario — a `@task` method in a Locust file, or an HTTP Request label in a JMeter `.jmx`. The workbook keys cells by `(scenario × umbraco_version × infra_tier × scenario_name)` and treats sampler names as opaque strings. Two consequences:

- A renamed sampler spawns a new cell. Historical baseline for the old name doesn't transfer — the regression gate restarts at zero for the new name.
- Two scenarios that share a sampler name (e.g. `BackofficeV13` and `BackofficeV17` both with a `Login` sampler) line up in the Compare tab's per-sampler delta view. Different names for the same operation (`Login` vs `BackofficeLogin`) won't.

Reserved character: sampler names **must not contain `__`** — that's the cell-key delimiter parsed by `check-regression.ps1` and `_history-helpers.ps1`.

For cross-version test plans where the same operation is implemented against two different APIs (the obvious case is backoffice — v13's `/umbraco/backoffice/UmbracoApi/...` vs v17+'s `/umbraco/management/api/v1/...`), agreeing on sampler labels up front is the cheapest discipline. A suggested canonical set for authenticated / backoffice flows:

| Sampler | Operation |
|---|---|
| `Login` | Authenticate (any flavour — session cookie, OAuth token, etc.) |
| `ContentList` | List or page through the content tree |
| `ContentRead` | Read one content item by id |
| `ContentSave` | Save (unpublished) one content item |
| `ContentPublish` | Publish one content item |
| `ContentUnpublish` | Unpublish one content item |
| `MediaList` | List media folders or items |
| `MediaUpload` | Upload one media file |
| `UserList` | List users (admin-only) |
| `Search` | Full-text search query |

Front-end (anonymous) scenarios continue to use the existing convention from `Default` / `DeliveryApi` (`Homepage`, `Section`, `Category`, `Page`, `Detail`, `Media`, `ContactFormSubmit`, `DeliveryApiList`, `DeliveryApiItem`).

Locust takes the sampler name from the method name (or the `name=` kwarg on `client.get/post`); JMeter takes it from the HTTP Request element's name. Same string lands in `LoadTestSummary_CL.scenario_name` either way — and from there into every workbook surface that filters or groups by sampler.

### `appsettings.json` overlay

The contents of a scenario's `AdditionalSetup/appsettings.json` are **flattened** by the validator to App Service envvar form (`Section:Sub:Key` → `Section__Sub__Key`) and **merged into the base `app_settings` block** of the deployed App Service. Overlay keys win over base keys.

Example — `loadtests/scenarios/RedisCache/AdditionalSetup/appsettings.json`:

```json
{
  "Umbraco": {
    "CMS": {
      "DistributedLockingMechanism": "RedisDistributedLockingMechanism"
    }
  },
  "ConnectionStrings": {
    "Redis": {
      "ConnectionString": "redis://..."
    }
  }
}
```

Becomes (in the App Service `app_settings`):

```
Umbraco__CMS__DistributedLockingMechanism = RedisDistributedLockingMechanism
ConnectionStrings__Redis__ConnectionString = redis://...
```

Overlay keys win over base keys — see [Pitfalls › Overlay precedence](#overlay-precedence-a-scenario-can-clobber-base-settings) for what that can clobber if you're not deliberate.

### Code overlays (`*.cs`, `*.cshtml`, `App_Plugins/`, …)

Some Umbraco features can't be flipped via `appsettings.json` alone — they need source-code changes (custom composers, builder-chain extensions, backoffice extensions). Mirroring how Umbraco's acceptance tests handle this, **any file in `AdditionalSetup/` other than `appsettings.json` is treated as a code overlay**: copied into the dotnet project tree before `dotnet build`, preserving relative paths.

(The shipped `DeliveryApi` scenario is itself an example: it needs *both* an `appsettings.json` overlay to enable the feature *and* a `Program.cs` overlay calling `.AddDeliveryApi()` in the builder chain to register the API's DI services. Without the code overlay, hitting `/umbraco/delivery/api/v2/content` returns 500 with `Unable to resolve service for type 'IRequestSegmentService'`.)

Another example — a hypothetical `CustomComposer` scenario that adds an event handler via composer:

```
loadtests/scenarios/CustomComposer/
  AdditionalSetup/
    appsettings.json                  # any related config
    Composers/MyComposer.cs           # custom Umbraco composer
```

When the install script deploys the scenario:

1. `dotnet new umbraco -n …` creates the project (with a default `Program.cs`).
2. The seeder package is added (`dotnet add package …`).
3. **Code overlay is applied**: every non-`appsettings.json` file under `AdditionalSetup/` is copied to the same relative path under the project root (e.g. `AdditionalSetup/Composers/MyComposer.cs` → `<project>/Composers/MyComposer.cs`, `AdditionalSetup/Program.cs` → `<project>/Program.cs` overwriting the template-generated one).
4. `dotnet build` picks up the overlay automatically.

Convention notes:
- Mirror the dotnet project structure inside `AdditionalSetup/`. A file at `AdditionalSetup/Composers/MyComposer.cs` lands at `<project>/Composers/MyComposer.cs`.
- For Umbraco 14+ backoffice extensions, drop your built JS/TS into `AdditionalSetup/wwwroot/App_Plugins/{Name}/`.
- Scenarios with broken C# will fail `dotnet build` — the install script propagates the failure to the pipeline run.
- An empty `AdditionalSetup/` (or one containing only `appsettings.json`, like `Default`) just skips the overlay step.
- A scenario that adds to another scenario's site can name it in its `scenario.yaml` as `includeOverlayFrom: <Scenario>` (one name). The install script then copies that scenario's code files first and this scenario's own after them, so on the same path its own file wins. The other scenario's `appsettings.json` is not used: give this scenario its own. The validator checks the named folder exists, and Terraform hashes both scenarios' files, so an edit to either redeploys the site. `HeavyPage` uses this to carry the Heartbeat's code without a copy.

### `scenario.yaml` schema

Optional load profile overrides:

```yaml
description: "Free-text description (folder-level docs only; not read by code)"   # optional
loadProfile:                                                                       # optional whole block
  users:     200    # overrides the profile's user count    when present
  spawnRate:  20    # overrides the profile's spawn rate    when present
  duration:  600    # overrides the profile's duration (s)  when present
includeOverlayFrom: Heartbeat   # optional: also apply that scenario's code overlay, first (see Code overlays)
```

All fields optional. The validator reads `loadProfile.*` and `includeOverlayFrom`; `description` is a folder-level docs note and isn't consumed anywhere. A missing `scenario.yaml` (or an empty `loadProfile` block) means the case uses the queue-time pipeline-level defaults. Override resolution happens once in the validator — every downstream consumer (Terraform, Azure Load Testing, NDJSON publisher) sees the resolved values, not the override logic.

### Adding a new scenario

1. If your scenario needs an Umbraco config overlay, create `loadtests/scenarios/{Name}/AdditionalSetup/appsettings.json` (and any code overlay files alongside, e.g. `Program.cs`). A scenario with no overlay either omits the folder or ships `AdditionalSetup/appsettings.json` with `{}` (the validator handles both).
2. Create `loadtests/scenarios/{Name}/locustfile.py` declaring the scenario's workload (import probes / `pick_url` from `_helpers.py` as needed).
3. Optionally add `loadtests/scenarios/{Name}/scenario.yaml` with description + load profile overrides.
4. Add `{Name}` to the `scenario` parameter's `values:` list in `azure-pipeline.yml` so it appears in the queue-time dropdown.

The validator (`scripts/prepare-test-cases.ps1`) is the source-of-truth check — it enumerates the folders on every run, prints the available list at the top of its log, and rejects unknown names with a "did you mean?" hint. The dropdown is a queue-time discovery aid; no HCL or downstream-pipeline edits are needed.

### Load Pattern

Every test follows a **ramp-up → steady-state → ramp-down** shape so the measurement window reflects sustained behaviour, not arrival shock:

- **Ramp-up** — Locust spawns VUs at the profile's `spawn rate` until all `users` are active (e.g. `standard` profile = 50 VUs at 10/s ≈ 5 s ramp).
- **Steady-state** — all VUs run their weighted task mix for the profile's `duration` (the metric window).
- **Ramp-down** — Azure Load Testing terminates VUs when the duration expires.

When comparing runs, only the steady-state samples are meaningful — ramp-up samples skew tail latency easier than steady-state actually is. `publish-load-test-results.ps1` now does this automatically: it excludes samples before `(the engines' own first-request timestamp) + ramp` from every published stat (p95/p99/avg/error_rate/requests_per_sec), where `ramp` is JMeter's `rampTime` for backoffice runs and `ceil(users / spawn_rate)` (Locust's real ramp) for frontend runs, for every profile except `ramp` itself (where the climb is the point). Frontend runs also leave out a settle-in period that the load test drives before the measured window (see the profile table above). The site is started only a minute or two before the load and keeps compiling and filling caches under traffic for several minutes: across eleven Starter runs the share of slow reads halved between the first and the fourth minute, and with only the first 60 s left out (methodology 3-5) two builds compared 40% apart or level depending on that cutoff alone. The result files Azure Load Testing writes for Locust runs stamp each request with its **end** time (verified on run 305559), so for frontend runs the start is taken as `timeStamp - elapsed` before the cutoff and the per-minute buckets are applied. Both arrived as frontend `methodology_version` 3. Frontend 4 and backoffice 2 mark a change of setup rather than of computation: from those versions the site runs on a 64-bit worker (it was 32-bit, the Terraform provider's default, which caps the process at 4 GB) and with [Umbraco's recommended Azure Web Apps settings](https://docs.umbraco.com/umbraco-cms/run-in-production/infrastructure-and-ops/server-setup/azure-web-apps) (`MainDomLock = FileSystemMainDomLock`, `LocalTempStorageLocation = EnvironmentTemp`, `LuceneDirectoryFactory = SyncedTempFileSystemDirectoryFactory`), so runs from before are not mixed into the same medians. Frontend 5 and backoffice 3 are a second change of setup: back to a 32-bit worker, which is the Terraform provider's default (`use_32_bit_worker`; Microsoft's documentation does not state a default for new Windows apps), with the Azure Web Apps settings kept. Only builds 305781, 305802 and 305823 ran 64-bit. Frontend 6 changes the computation again (backoffice stays at 3): latency statistics are taken over successful requests only (failures still count in `request_count`, `failure_count` and `error_rate`), runs measure a full `duration` after the settle-in instead of the duration minus its first 60 s, and the `plan_*` / `sql_*` / `app_*` summary columns cover the measured window only. Backoffice rows are Transaction Controllers, whose success flag is not reliable enough to select samples by, so they keep every row. The pause count, `slow_seconds`, `requests_over_1s_pct` and the per-minute latency series are over all requests, failed ones included; the two slow-spell fields are empty on backoffice rows. From these versions every row also carries run-level fields next to the pause count: `slow_seconds` (seconds in which nearly every request started took a second or more - the short spells the pause count misses), `requests_over_1s_pct`, `pooled_p50_ms` / `pooled_p95_ms` / `pooled_p99_ms` (all successful requests of the run in one distribution, steadier than a small sampler's own percentile), `observed_span_seconds` and `excluded_seconds` (a run that was cut short keeps its configured `duration_seconds`), `load_profile`, `seeder_status`, and per sampler `avg_bytes`. The cutoff is anchored to the engines' own clock, not the pipeline's — `AzureLoadTest@1`'s provisioning/dispatch lag after the pipeline captures its start time would otherwise misalign it. Ramp-down isn't filtered — Azure Load Testing hard-stops VUs at duration expiry rather than tapering off, so there's no equivalent lower-concurrency window to exclude, though in-flight requests aborted at that exact moment are a known, unconfirmed source of tail noise worth revisiting if it turns out to matter.

The **`ramp` profile** is the deliberate exception: instead of a quick ramp-to-steady, it ramps load continuously from 0 to the target across the *entire* run to locate the saturation knee. For a ramp run the steady-state assumption above doesn't hold — its whole-run aggregate is a blur of light + saturated load, so read it from the per-minute charts (Runs tab) rather than the Trends/Tiers numbers, and use the **Profile** picker to keep ramp runs out of your steady comparisons.

### Workload distribution

Each scenario's locustfile declares its `@task` methods explicitly, so the workload that runs for a given scenario is fully visible in that one file. The Default scenario (traditional content-browsing customer) uses **weighted Locust tasks** so virtual users don't all hammer the same flow — they distribute across the seeded site the way real traffic would. Current weights (sum to 113):

| Task | Weight | Path pattern |
|---|---:|---|
| `homepage` | 5 | `/` |
| `section` | 10 | seeded section roots |
| `category` | 20 | seeded category pages |
| `page` | 30 | seeded content pages |
| `detail` | 35 | seeded detail/leaf pages |
| `media` | 5 | media URLs |
| `submit_contact_form` | 8 | `POST /umbraco/api/contactform/submit` (write path) |

The non-homepage tasks are **inventory-driven**: at test start, locust calls `/umbraco/api/seederstatus/inventory` to discover the actual URLs the seeder generated, so the same test code works against any seeder preset without per-run config. Tasks raise (visible as a 100%-error task in the report) when a bucket is empty — no silent fallbacks, so a broken seeder or misconfigured scenario surfaces loudly instead of distorting the workload. Adjust weights in a scenario's own `locustfile.py` to change that scenario's traffic mix; the DeliveryApi scenario is structured the same way but exercises the Content Delivery API endpoints instead of rendered pages.

### Deterministic URL selection

`loadtests/_helpers.py` seeds Python's `random` at module import (fixed seed `42` by default), so `random.choice()` over the seeded URL inventory follows the same sequence across runs. Cell-to-cell variance from "this run happened to hit Detail-7 a lot, that run hit Detail-23" drops out — leaving infrastructure jitter as the dominant signal in run-to-run deltas (which is the comparison you actually want for regression checks). Set the `LOCUST_RANDOM_SEED` env var to a different integer if you specifically want randomised content selection (e.g. to validate that the harness ISN'T sensitive to URL choice). Caveat: each Locust engine/worker process re-seeds at import, so full request-by-request reproducibility isn't promised; the aggregate URL distribution per run is what stays stable.

### Workload modes: frontend (Locust) vs backoffice (JMeter)

The `workload` queue-time parameter on the load-test pipeline (`azure-pipeline.yml`) selects which load harness runs against the provisioned App Service: **frontend** or **backoffice**. These two are intentionally separate — they exercise different code paths (rendering pipeline vs management API), have different auth models (anonymous vs OAuth/PKCE), and produce different perf signatures that aren't meaningfully comparable head-to-head. The third mode, **client** (Playwright), is browser-perceived rather than load-generating and runs from its own pipeline (`azure-pipeline-client.yml`) — see "Client measurement (Playwright)" below.

**Frontend (`workload: frontend`, default).** Single Locust test plan (`loadtests/scenarios/{scenario}/locustfile.py`) runs against the App Service. Mix is weighted `@task` methods (Homepage / Section / Category / Page / Detail / Media / submit_contact_form). One ALT testId per scenario (`umbraco-lt-{scenario}`); one TestRun per (version × tier) pipeline run.

**Backoffice (`workload: backoffice`).** For each `.jmx` under `loadtests/scenarios/{scenario}/jmeter/v{major}/`, the pipeline runs a separate ALT test sequentially on the same warm App Service. v18 deployments fall back to `jmeter/v17/` (confirmed live). v19 is mapped the same way but that reuse has **not** been verified against a v19 deployment (v19 itself provisions and runs: frontend builds have). On the first v19 backoffice run, watch the warm-up route check on the first backoffice run and copy `jmeter/v17/` to `jmeter/v19/` if routes have drifted. Default shipped backoffice tests:

| .jmx | Hits | Auth |
|---|---|---|
| `ViewHomePage` | `GET /` | none (sanity / baseline) |
| `MemberLogin` | `POST /umbraco/api/memberlogin/login` (frontend member endpoint) | form + anti-forgery token (extracted from the login page and sent) |
| `SaveContent` | `/umbraco/management/api/v1/.../authorize` then `POST /content/PostSave` | OAuth + PKCE (admin) |
| `SaveAndPublishContent` | same as SaveContent + publish step | same |
| `SaveDocumentType` | schema mutation API | same |
| `PublishContent` (v17+ only) | publish flow | same |

Each `.jmx` gets its own ALT testId (`umbraco-lt-{scenario}-bo-{jmxStem}`), its own metric-capture window, its own blob path (`{scenario}/{major}/{version}/{tier}/{date}_{buildId}/{JmxName}/`), and its own row in `LoadTestSummary_CL` tagged with `jmeter_test_name`. Iterations are sequential within one tier-job and skip cleanly when a `.jmx` isn't present for the resolved major (e.g. `PublishContent` on v13).

**Selecting which plans run.** The `backofficePlans` queue parameter lists the plans to run; delete entries at queue time to skip them (e.g. drop `SaveDocumentType` when you don't want it tanking a run — see below — or keep only the write plans). It's ignored for the frontend workload, and a plan with no `.jmx` for the resolved major is skipped regardless. All plans share the resolved backoffice VU count — there's no per-plan VU knob (that would sacrifice cross-plan comparability); scope a run by *which* plans it includes, not by per-plan concurrency.

**`SaveDocumentType` is a known outlier, not a v18-specific issue.** Confirmed live on v17.6.1 (Starter/Standard/Pro): its "Update name and save document type" step shows a severe, consistent tail latency (~60-230s p95/p99 depending on tier) and high error rates (30-40%+), tied to real `SqlException: Lock request time out period exceeded` errors server-side. The mechanism: this step PUTs a randomly-selected document type from the seeded pool, and — unlike content operations, which pick from Medium's ~500 seeded documents — the document-type pool is small and fixed regardless of seeder preset (~4-5 types; see the content model above). 15 concurrent backoffice VUs against ~4-5 document types collide often; scaling the App Service tier (tested through Pro) reduces the fast-path latency but doesn't move the tail, which is pinned near a fixed lock/command timeout rather than compute capacity. The load-test's absolute latency gate is relaxed for this one plan (`generate-loadtest-config.ps1`'s `$heavyWriteJmx`) for this reason; drop it from `backofficePlans` if you want a clean run without it.

**State across the loop is intentionally shared.** Iterations run against the same warm App Service without re-seeding between them. SaveContent.jmx creates content; SaveDocumentType.jmx modifies schema; PublishContent.jmx runs against the cumulative state. This mirrors mixed-workload backoffice use, but means later iterations don't measure clean isolated performance. To compare a single `.jmx` cleanly across runs, slice on the `Sampler` dimension — for backoffice that's `scenario_name`, prefixed with the `.jmx` stem (e.g. `SaveContent / 01. …`), which is what the workbook charts group on.

**Seeder member discovery.** Before the backoffice loop, the pipeline queries `GET /umbraco/api/seederstatus/inventory?includeMemberPassword=true` and extracts the actual seeded member count + password. These are written to the per-iteration `.properties` file as `totalOfMember` and `member_password` so MemberLogin.jmx's Groovy preprocessor picks an existing seeded member rather than guessing. Discovery falls back to defaults (`TestMember_`, count=30, `Test1234!`) if the endpoint is unreachable, so the loop still runs — just with degraded MemberLogin hit-rate. The discovered prefix is emitted as a pipeline variable (`seededMemberPrefix`) for log visibility but isn't consumed by the .properties file (the .jmx Groovy hardcodes the prefix; documented limitation below).

**Run cost / timing.** Each `.jmx` iteration ≈ test duration + ~3 minutes ALT overhead (engine provisioning + result download). At `standard` profile (5-min tests) × 6 .jmx files, the backoffice loop is ~50 minutes per tier. **Cases do not run in parallel** — each case is its own job (`templates/jobs/load-test-case-jobs.yml`, which runs the `load-test-job.yml` steps), and each job waits for the case before it, whatever that case's result (by design: only one App Service is hot at a time, so each measurement gets the full plan capacity — see "Cases on the same tier…" above). Budget roughly `tiers × per-tier time`: four tiers at `standard` is ~3.5 hours; each case's job has its own 360-minute limit. At `smoke` (1-min tests), ~25 min per tier.

#### Known backoffice limitations

These are documented for the next person — fixes are in scope for follow-up work, not in any of the current commits.

- **`TestUser_*` accounts have no password.** `UserSeeder.cs` creates them but never calls `SetPasswordAsync`. The only backoffice account that can authenticate is the Terraform unattended-install admin (`loadtest@example.invalid` / `LoadTest123!`), so all auth-requiring `.jmx` files use that single credential. The `.jmx` files happen to use a property named `backoffice_username` for this — misleading but accurate to what works.
- **Member prefix is hardcoded in the Groovy preprocessor.** `MemberLogin.jmx` builds `member_username = "TestMember_<random index>"` with `"TestMember_"` as a string literal. The seeder default IS `TestMember_`, so this works in practice — but if someone customizes `Configuration:Prefixes:Member`, MemberLogin would target a non-existent user pattern. Fix is straightforward: add `memberPrefix` to the .jmx User Defined Variables as `${__P(memberPrefix,TestMember_)}` and update the Groovy to read it.

#### Adding a new backoffice `.jmx` test

1. Drop the `.jmx` under `loadtests/scenarios/{Scenario}/jmeter/v{major}/` (one copy per Umbraco major you want to test against).
2. Add the file's stem (no extension) to the `backofficePlans` parameter's default list in `azure-pipeline.yml` — that list is what the pipeline passes to the job template as `jmxNames`; the template's own default is never used. The order matters — iterations run in this order, and later iterations see state mutations from earlier ones.
3. Run `node scripts/parameterize-jmx.js` to rewrite hardcoded `<server>`/`<port>`/`<numberOfThread>`/auth-cred values to `${__P()}` property references. Idempotent — re-runs skip already-parameterized values. If your `.jmx` introduces a new parameter that the harness should override at runtime, add it to the `OVERRIDABLE` set in that script.
4. Decide which credentials it needs:
   - **No auth** (e.g. a `GET /something-public`): no `.properties` entry needed.
   - **Member login**: use `member_username` (built by Groovy from `totalOfMember`) and `member_password` (sourced from seeder discovery).
   - **Backoffice admin**: use `backoffice_username` and `backoffice_password` (Terraform unattended-install admin).
5. Queue with `workload: backoffice`. The new `.jmx` runs as an additional iteration.

### Client measurement (Playwright)

**Browser-perceived backoffice performance** — measures how long the Umbraco backoffice SPA feels to a real user (login, navigation, editor paint, first keystroke), not just server-side throughput. The workload runs Playwright on the pipeline agent against the provisioned App Service; results land alongside the Locust and JMeter data in the same Log Analytics workspace and history storage container.

**Pipeline:** `azure-pipeline-client.yml` (separate from the main `azure-pipeline.yml`). It reuses the same Terraform provisioning and long-lived history/monitoring infrastructure, then runs Playwright directly on the pipeline agent.

**Version support.** `global-setup.ts` builds the content model through `@umbraco-cms/acceptance-test-helpers`, pinned in `client/package.json`. Runs on the same majors as the rest of the pipeline (whatever `scripts/seeder-versions.json` and the runtime map in `scripts/resolve-run-config.ps1` allow — v13, v17, v18, v19 today); there's no separate client-side major gate, although the client's selectors (`umb-section-sidebar`, `uui-menu-item`, ...) are those of the v14+ backoffice, so treat v13 as unverified for the client pipeline. v18 runs against the v17-pinned helpers (confirmed). Whether those helpers also work on v19 has not been checked. If a content-model build ever fails on a major, that pin is the first thing to check.

**Project location:** `loadtests/scenarios/{scenario}/client/` — e.g. `loadtests/scenarios/Default/client/`.

#### Test data

Test data is hybrid. `Umbraco.Cms.TestDataSeeder` seeds background bulk during provisioning (the same seeder-preset mechanism used by the other workloads). The Playwright `global-setup.ts` then builds a precise content model via `@umbraco-cms/acceptance-test-helpers`:

- A tabbed **`Page` document type** with 17 distinct editors across 3 compositions — including a Rich Text/TipTap editor with an embedded image, two Media Pickers, a Block Grid, and an SEO tab.
- Three additional empty document types: `Product-page`, `Marketing-page`, `Newsletter-signup`.
- A fully-populated **`Homepage`** root node.
- ~20 top-level nodes each with a child (so `hasChildren: true` is broadly true across the tree).

The model build is idempotent — re-runs against an already-set-up instance are safe.

#### Metrics

Five metrics are measured, each repeated N times (default 10; override with `CLIENT_MEASURE_REPS`). Results are reported as **median / p75 / p95 / stddev** plus Performance API marks (`ttfb` / `dcl` / `load`; `lcp` is null in the headless backoffice SPA).

| Metric | What it captures |
|---|---|
| `cold_dashboard_load` | Umbraco Welcome dashboard (Content section) until `umb-news-container` is visible — browser-uncached, against an already-warm server |
| `cached_dashboard_load` | Same Welcome dashboard, repeat visit in the same browser context |
| `cold_homenode_load` | Opening the Homepage node until the TipTap editor (`umb-input-tiptap`) is painted — browser-uncached |
| `cached_homenode_load` | Same node, repeat visit in the same browser context |
| `time_to_first_edit` | URL → real form login → open Homepage → cursor in TipTap → type a character until rendered; includes a segment breakdown: `seg_login_ms` / `seg_navigate_ms` / `seg_editor_ready_ms` / `seg_keystroke_ms` |

**Cold vs cached:** "Cold" means a fresh browser context against an already-warm server — the warmup step warms the server so the measurement isolates client-side cold rather than a server cold-start. "Cached" is a repeat visit in the same browser context. On a local/localhost instance the cold–cached delta is negligible (no network distance for the cache to save); the delta becomes meaningful against a networked Azure tier where asset delivery distance matters.

#### Results

- Rows land in the **`ClientMeasurement_CL`** Log Analytics custom table.
- A **"Client measurements"** tab in the Azure Workbook surfaces per-metric medians across versions and tiers.
- Raw results are stored under the **`client/` prefix** of the history storage container.
- A report-only regression gate (`scripts/check-client-regression.ps1`) compares the latest run's median per `(version × tier × metric)` against the median of recent baselines. Report-only: it does not fail the pipeline while baselines are being established.

#### Running locally

```bash
cd loadtests/scenarios/Default/client
npm install
npx playwright install chromium
UMBRACO_BASE_URL=https://localhost:44339 UMBRACO_USER=<admin-email> UMBRACO_PASSWORD=<pw> npx playwright test
```

The package reads credentials from `URL` / `UMBRACO_USER_LOGIN` / `UMBRACO_USER_PASSWORD`. The project's `lib/env-bridge.ts` maps the friendlier `UMBRACO_BASE_URL` / `UMBRACO_USER` / `UMBRACO_PASSWORD` variables onto those names before the package loads. Set `CLIENT_MEASURE_REPS=3` for a quick iteration run. Set `SKIP_GLOBAL_SETUP=1` to skip the content-model build when iterating on a single spec against an already-built instance.

#### Third-party package cost measurement

The client suite measures a **clean-site baseline**. Running the same suite against an instance with packages installed makes the delta the package load cost. This is a natural extension — the infrastructure is in place, but the side-by-side comparison is not automated yet.

### Cold-cache vs warm-cache testing

By default, the pipeline **warms up** the App Service before starting the load test, so measurements reflect steady-state cache-warm behaviour — the most stable comparison surface across tiers and versions. Three phases:

1. Poll `/` for `200` (max 5 minutes) — App Service + Umbraco bootstrap is up.
2. Prime every URL in every seeded content bucket (from the seeder inventory), so each frontend sampler starts warm rather than absorbing first-touch latency into its early measurement window.
3. **Backoffice workload only:** prime the management-API / OAuth surface the `.jmx` plans hit. The path list is derived mechanically from the plans (the `grep` that produces it is in the comment above the list in `templates/load-test-job.yml`) — re-run it when you add or change a `.jmx`. Requests are unauthenticated on purpose: a 401/400 still forces route resolution, model binding and controller JIT, which is the expensive part, without mutating state before measurement. Any path returning `404` raises a warning, since that means the list has drifted from the plans for this major and primed nothing useful.

Without phase 3, phases 1–2 warmed only rendered content, so whichever `.jmx` ran first absorbed the JIT cost of the entire backoffice stack — and since iterations are sequential and share state, that landed entirely on iteration 1. **This shifts backoffice numbers**, so backoffice baselines established before it are not comparable.

Set `skipWarmup: true` to skip the warmup. The load test then hits a freshly-started App Service with cold caches, measuring the full delivery pipeline including initial cache population — useful for understanding cache warm-up latency, restart behaviour, and the front-edge of a request burst against a cold app.

## Debugging failed runs

The pipeline has seven stages (`validateTestCases`, `ensureHistoryInfra`, `ensureMonitoringInfra`, `provision`, `loadTest`, `regression`, `cleanup`) and most failures isolate cleanly to one of them. Start by looking at which stage failed in the AzDO run summary, then follow the playbook for that stage. Common symptoms by stage:

### `validateTestCases` failed

Queue-time validator (`scripts/prepare-test-cases.ps1` + `scripts/resolve-run-config.ps1`) rejects the configuration before any Azure resource is provisioned. Common causes and exact log messages:

- **Unsupported Umbraco major**: "Umbraco.Cms.TestDataSeeder hasn't shipped a build for major N yet…" — add an entry to `scripts/seeder-versions.json`, the single source of truth both `resolve-run-config.ps1` and `Terraform/modules/umbraco/scripts/install-umbraco-cms-on-appservice.ps1` read.
- **Umbraco version not on any feed**: "Umbraco.Templates X.Y.Z was not found on nuget.org or the Umbraco prerelease/nightly MyGet feeds…" — the requested `umbracoVersion` doesn't resolve on the flat-container index of nuget.org, `umbracoprereleases` or `umbraconightly` (typo, or not published yet). Verify the version string before re-queuing.
- **Unknown scenario**: "Scenario 'X' has no folder under loadtests/scenarios/" — folder names are case-strict.
- **Backoffice + scenario without .jmx**: "Workload=backoffice selected but scenario 'X' has no jmeter/vN/ folder" — drop a `.jmx` under `loadtests/scenarios/{X}/jmeter/v{N}/` or pick a different workload.
- **All tier checkboxes off**: "At least one tier must be selected" — tick at least one of `runStarter` / `runStandard` / `runPro` / `runEnterprise`.

### `provision` failed

Terraform fan-out broke. Look at the `Terraform Apply` job's logs.

**One case failing no longer fails provisioning.** When the install script cannot build, deploy or seed one case, it records why (status `InstallFailed`, `Failed` or `TimedOut`, with a reason, in that case's seeder result), stops that site, and lets Terraform carry on with the other cases. The "Extract Terraform outputs" step then lists each such case as an error and marks the job *succeeded with issues*; the load test (or browser measurement) of that case fails at its first step and publishes its placeholder row, and every other case runs normally. Provisioning fails outright only when every case failed, or for something that would fail them all (credentials, `seeder-versions.json`). Run locally, the script still exits non-zero on a failed case.

Provisioning runs every case's install and seeding one after the other in a single job, which a Microsoft-hosted agent stops at 360 minutes. Validation estimates it (about 8 minutes per case plus typical seeding: 2/5/15/30 minutes for Small/Medium/Large/Massive) and refuses a queue estimated above 320 minutes; it warns when seeding every case to its time limit would pass 360.

- **`A resource with the ID … already exists`**: a previous run's ephemeral RG wasn't cleaned up. Either delete it manually in the portal or pick a different `resourcePrefix`.
- **App Service name too long**: shouldn't happen regardless of Umbraco version length anymore — the name is a hash of `test_case_id`, not the literal version/tier/scenario. If it still fires, `resource_name_prefix` itself is the one thing left that can overrun the 60-char cap; shorten it (≤16 chars). See [Name length](#name-length-long-umbraco-prereleases-break-the-60-char-app-service-cap) in Pitfalls. A long version string can still overrun the *SQL database* name's 128-char cap instead — its own precondition names that possibility explicitly.
- **`dotnet build` failed** (`InstallFailed`): the scenario's code overlay (Program.cs, Composers, etc.) has a compile error. Check the install-script log under `local-exec`; the full error is printed before the case is marked failed.
- **Seeder timeout** (`TimedOut`): install script polls `/umbraco/api/seederstatus/status` and gives up after the per-preset cap (10/30/60/120 min by the clock for Small/Medium/Large/Massive). Pick a smaller preset or raise the cap in the install script.
- **Transient Azure errors**: the start and the zip deploy are retried twice (15 and 45 s apart), and the final `az webapp stop` 3× with 5/10/20 s backoff after a fresh login, so a long seeder wait cannot leave it with an expired token. A stop that still fails only warns.
- **NuGet `NU1301` on a stable version**: the MyGet prerelease and nightly feeds are added only for prerelease versions (a `-` in the version), so a stable version depends on nuget.org alone.

### `loadTest` failed (or completed with errors)

The ALT run finished but data quality is questionable.

- **`Invalid test run name` / `must be between 2 to 50 characters`**: **fixed** — `loadTestRunName` used to embed the literal Umbraco version, and a long nightly/prerelease tag (`18.2.0--rc.preview.84.g7df92f1`) alone can exceed the 50-char cap. It's now computed before the `AzureLoadTest@1` task via `Get-BoundedLabel` (`_helpers.ps1`), which truncates and appends a short hash if needed. If you still hit this, check that the pipeline template's "Capture load test start time" / "Capture start" step (which computes it) actually ran before the task.
- **`Test window unusable (Ns)` warning in publish**: ALT fast-failed (engine provisioning, auth, validation) so the wall-clock window is < 30s and metric query is skipped. Look for the AzureLoadTest@1 step's error a few lines up.
- **`Could not query seeder inventory … using fallback defaults`**: the "Discover seeder member state" step couldn't reach the App Service. MemberLogin.jmx will run with `totalOfMember=30` and `password=Test1234!` regardless of what the seeder actually created — degraded hit-rate. Usually means the App Service isn't fully started; investigate the Start App Service step.
- **`Posting N row(s) to Log Analytics` followed by silence in the Workbook**: new custom tables take 5–10 minutes to surface after first ingest. Wait, then re-query. If still empty after 30 min, check Service Principal has Monitoring Metrics Publisher on the DCR.

### `regression` failed

`scripts/check-regression.ps1` flagged a regression OR reported a baseline-evolution event.

- **`NOT GRADED - nothing was checked: N cells skipped for insufficient baseline…`**, or cells listed under "Insufficient baseline (need >= 3 prior runs)" in the report: not a failure — exits 0. Those cells need more runs of the same version before they are graded. See "Establishing a baseline".
- **`N regression(s) detected against baseline.`**, with the cells in the report's "Regressions" table: a candidate p95, p99 or error rate exceeded its threshold over the baseline median. Check whether it's a real perf regression, infrastructure variance, or a baseline-decay event (after Umbraco major bump or SKU change, the old baseline doesn't apply).

### `cleanup` deleted the RG on Resume / timeout

By design — `validationTimeoutMinutes` is the window operators have to inspect the ephemeral environment. Pressing **Resume** tears the RG down and the run reports success; letting the gate time out does the same (`onTimeout: resume`). Press **Reject** to keep the RG alive instead.

If you need the environment longer: re-queue with a higher `validationTimeoutMinutes` (max 240). To make a deployment permanent: queue with `validationTimeoutMinutes=240`, then before it expires, copy whatever you need to a different RG. There's no "promote to permanent" path — by design, every load-test environment is intended to be ephemeral.

### Where to find raw data when the dashboard says nothing

Even when the Workbook is empty, the pipeline writes results to **four** places. In rough order of timeliness / detail:

1. **Pipeline build artifacts** (immediate, per-build) — under "Artifacts" on the AzDO run. Each tier × .jmx gets a `loadtest-results-{safeTestCaseId}` artifact with the raw `results.zip` from ALT.
2. **Azure Load Testing portal** (immediate, per-run) — `https://portal.azure.com → umbraco-loadtest-runs`. Run name format `{version} {tier} {jmxName} #{buildId}` for backoffice runs, `{version} {tier} {poolDtuMax}DTU #{buildId}` for frontend.
3. **History storage account** (immediate, long-lived) — `{scenario}/{major}/{version}/{tier}/{date}_{buildId}/[{jmxName}/]summary.ndjson` plus raw `engine*_results.csv` under `raw/`.
4. **Log Analytics workspace** (5–10 min lag on first ingest, ~1 min thereafter) — `LoadTestSummary_CL` for per-sampler aggregates, `LoadTestSeries_CL` for per-minute metric series.

If LA is empty but blob storage has data, run `scripts/backfill-monitoring.ps1` to replay the blobs into LA (dedupes against existing rows by run_id).

### Re-extracting a result locally

To inspect a single run's raw CSV without re-running:

```powershell
# Download the build artifact from AzDO
# Or pull from history storage:
az storage blob download `
    --account-name $env:HISTORY_STORAGE_ACCOUNT --account-key $key `
    --container-name results `
    --name "Default/17/17.0.0/Starter/2026-05-21_264394/ViewHomePage/raw/results.zip" `
    --file results.zip

Expand-Archive results.zip -DestinationPath extracted/
# extracted/engine1_results.csv is JMeter format: timeStamp,elapsed,label,...
```

## Results

The pipeline writes results to four places:

- **Azure Load Testing portal**: dashboard with client-side metrics (response time, throughput, errors) and server-side metrics (CPU, memory, network, disk). The Azure Load Testing resource lives in a **long-lived, shared resource group** (see "Infrastructure" below) so run history accumulates across pipeline runs. There's **one load test per scenario** (testId `umbraco-lt-{scenario}`), with every (version, tier) run nested under it — so the portal's "Compare runs" view lets you pick multiple runs and overlay their metrics natively. Each run is named `{umbracoVersion} {tier} {poolDtuMax}DTU #{buildId}` — the per-DB DTU cap is in the name so override runs (e.g. `Standard 100DTU`) are distinguishable from default-pairing runs (`Standard 50DTU`) in the portal's Compare view.
- **Pipeline artifacts**: per-case ZIP under `loadtest-results-{sanitised-testCaseId}` on the build, useful for forensic deep-dives. Expires with the pipeline's build retention policy.
- **History storage account** (long-lived): per-case NDJSON summary at `{scenario}/{major}/{umbracoVersion}/{tier}/{yyyy-MM-dd}_{buildId}/summary.ndjson` plus the raw artifact dump under `raw/`. Scenario is top-level because it defines what's *comparable* — different scenarios hit different endpoints / seed different data, so their numbers can't be compared directly. Within a scenario, prefix-listing maps to the natural pivots: `Default/17/` trends a major, `Default/17/17.0.0/` is all tiers in one build, `Default/17/*/Starter/` sweeps versions on one tier. Each row carries the full run metadata (commit, version, tier, scenario, SKUs, seeder preset, user count), so cross-run queries don't need joins.
- **Log Analytics workspace** (long-lived): the same NDJSON rows mirrored into the `LoadTestSummary_CL` custom table for KQL querying, plus per-minute Azure Monitor datapoints (plan CPU/memory, SQL DTU/log-write, HTTP 4xx/5xx, and worker-process diagnostics: server response time, requests, queued requests, private memory, threads, CPU time; the Gen0/1/2 collection counters are not collected because Azure Monitor reported 0 for them under load) and per-minute client latency (p50/p95/max across the run's samplers; backoffice: its transaction-controller steps) in the companion `LoadTestSeries_CL` table feeding the Workbook's per-run drill-down panel. Backoffice runs tag every row with `jmeter_test_name` so per-`.jmx` slices stay queryable. The Workbook (see "Dashboard" below) reads from both tables. Blob storage remains source of truth — Log Analytics is a queryable mirror.

NDJSON is ingestible directly by Azure Data Explorer, pandas, Postgres `COPY`, etc. — pick whatever query layer fits, the data shape stays the same.

### Comparing two runs

For the everyday "did this version/tier actually move the needle?" question, `scripts/compare-runs.ps1` pulls per-sampler aggregates straight out of history storage — no manual artifact download:

```powershell
# Version vs version on a fixed tier
./scripts/compare-runs.ps1 `
    -Scenario Default -Tier Standard `
    -BaselineVersion 17.0.0 -CandidateVersion 17.0.1 `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -StorageAccountName $env:HISTORY_STORAGE_ACCOUNT `
    -ContainerName loadtest-history `
    -OutputPath compare.md

# Tier vs tier on a fixed version
./scripts/compare-runs.ps1 `
    -Scenario Default -Version 17.0.0 `
    -BaselineTier Starter -CandidateTier Pro `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -StorageAccountName $env:HISTORY_STORAGE_ACCOUNT `
    -ContainerName loadtest-history

# Several versions side by side on a fixed tier (the first is the reference)
./scripts/compare-runs.ps1 `
    -Scenario Default -Tier Starter `
    -Versions 17.6.1,18.0.0,19.0.0-beta1 -Aggregate median `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -StorageAccountName $env:HISTORY_STORAGE_ACCOUNT `
    -ContainerName loadtest-history `
    -OutputPath versions.md
```

`-Aggregate median` compares the median across the last `-Window` runs (default 5); `-Aggregate latest` compares the most recent run for each cell. Median is the default for `-Versions`, and for the pair modes whenever `-Window` or more than one run id is given; otherwise the pair modes default to `latest`. `median5` still works and means `median -Window 5`. A `-Versions` report covers frontend runs only unless `-Workload backoffice` is given (both workloads publish under the same scenario), opens with a **Whole run** table - pooled p50/p95/p99, the share of requests of 1 s or more, whole-site slow seconds and runs with a pause, per version - and warns when a seeder did not end cleanly or when the versions answered the same requests with different response sizes. A change is bold only when both sides rest on at least 3 runs. Auth: `az login` + permission to list keys on the history storage account (Storage Account Contributor or higher).

**Like-for-like only.** A cell counts only the runs that drove the same load (VU count, spawn rate, duration, methodology version) on the same setup (App Service SKU, DTU cap, seeder preset and seeder package build) as its newest run — the same key `check-regression.ps1` baselines on — and on the same processor family and model (`processor`, from the Heartbeat's start-up line; App Service gives one SKU different processors from build to build, and CPU and response times follow it). Only Heartbeat runs record the processor, from 27-11-2026; a run that does not record it is a setup of its own, so Default and DeliveryApi runs keep matching each other while Heartbeat baselines start again from that date. A stray smoke, ramp or override run therefore doesn't get folded into a median. The newest run decides which load and setup count, so finish a series on the profile you want to report - or, better, pin the median to the runs you queued with `-RunIds <build ids>` and/or `-Since <date>` (`yyyy-MM-dd` or `dd-MM-yyyy`, optionally with `HH:mm`; read as UTC unless given with an offset; both also on `show-trends.ps1`, which additionally takes `-Window`). Runs published before the seeder build was recorded are assumed to have used the build mapped for their major at that point (`$LegacySeederBuilds` in `scripts/_history-helpers.ps1`; v18 runs from before 05-09-2026 count as the borrowed v17 build), so existing regression baselines carry over. When a median rests on fewer runs than `-Window`, the report says so and shows the count per sampler. If the sides still end up on different loads, the report opens with a **Load mismatch** warning naming the samplers; if they ran on a different SKU, DTU cap or seeder preset, it says so too. `show-trends.ps1` applies the same rule per cell.

**Leaving runs out** (both scripts; nothing is dropped without being named in the report):

- `-ExcludeRunIds <build ids>` drops runs you know were invalid — an Azure hiccup, a wrong override. It applies before `-Window`, so the next older like-for-like run takes the excluded run's place.
- `-MaxErrorRate <percent>` (off by default) leaves a run's sampler out of the **latency** medians when its error rate is above the limit. Instant failures are fast, so a failing run drags p50/p95 *down* and makes the worse version look quicker. The run still counts in the error rate, it is listed in the report, and it is not replaced by an older run — a failing run is a result. A version where most rows go over the limit is called out as failing; where every run does, the latency shown is marked `!`.
- The error table shows the **worst** single run next to the median whenever it is higher: a median hides failures in fewer than half the runs (two of five runs at 40% errors still reads 0%).

**`-Versions`** takes two or more exact version strings (they're matched literally: `19.0.0-beta1` and `19.0.0-rc1` are different cells) and emits one table per metric with the median ± run-to-run stddev per version and the change against the first version, plus an error-rate table with the run count behind each cell. p50 comes first because it is the steadiest statistic (within about ±1 ms run to run on the frontend workload, where p95 can vary 3x within one version on Starter); read p95/p99 changes as indicative unless each version has five or more runs. A **Fastest request** table follows: that latency floor should be near-identical across versions, so a difference there means the runs weren't made under the same conditions — the October 2026 runs sat on a floor of 11–13 ms against 3–4 ms before and after, on every version run that week — and the fix is to re-run a version with known numbers as a control in the same session. The header lists the run ids, load, .NET runtime, harness commit and seeded content counts behind every version. Leave `-Major` off when the versions span majors.

The script emits a markdown report with:
- **Per-sampler** breakdown (Detail, Page, Category, etc.) ordered by traffic share, with deltas bolded when they cross the significance threshold (default 10%)
- Run-id list per side so you can trace which runs contributed
- A "How to read this" footer (p95/p99 are the tier-discriminating metrics; max is single-sample noise; cached paths won't move regardless of tier)

History mode skips the aggregate-across-all-samplers row because true aggregate percentiles need raw request samples, which aren't preserved in the NDJSON summary. Per-sampler is the actionable view anyway.

**CSV fallback** — when history storage isn't accessible (local Locust runs, offline analysis, or a one-off comparison of pipeline-artifact CSVs):

```powershell
./scripts/compare-runs.ps1 `
    -BaselinePath  ./starter-17.0.0/engine1_results.csv `
    -CandidatePath ./standard-17.0.0/engine1_results.csv `
    -BaselineLabel "Starter 17.0.0" `
    -CandidateLabel "Standard 17.0.0"
```

CSV mode reads raw request samples and computes true aggregate percentiles, so it produces an additional **Aggregate** row that history mode can't.

### Trending across many runs

`scripts/compare-runs.ps1` answers "A vs B"; for "show me everything we've run on this scenario", use `scripts/show-trends.ps1`. It reads every `summary.ndjson` under a scenario's history-storage prefix and prints a markdown matrix of (Umbraco version × tier) → p95/p99/error% per sampler. Single-run cells use the run as-is; cells with 2+ runs show the **median plus stddev** so you can see at a glance whether the numbers are stable enough to baseline against.

The script authenticates via account-key — `az login` first, then it fetches the storage account key at runtime and uses `--account-key` for blob ops. Your user needs `Microsoft.Storage/storageAccounts/listKeys/action` on the history SA (Storage Account Contributor or higher).

```powershell
./scripts/show-trends.ps1 `
    -Scenario Default -Major 17 `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -StorageAccountName $env:HISTORY_STORAGE_ACCOUNT `
    -ContainerName loadtest-history `
    -OutputPath trends.md
```

Optional `-Sampler Detail` filters to a single Locust task (handy when the matrix gets long). Output layout — one table per sampler:

```
| Version | Starter                       | Standard                    | Pro                         |
|---------|-------------------------------|-----------------------------|-----------------------------|
| 17.0.0  | 450 ±18 / 1200 ±60 (0.1%) n=4 | 264 ±9 / 807 ±42 (0%) n=4   | 144 ±7 / 821 ±55 (0%) n=4   |
| 17.0.1  | 420 / 1100 (0%)               | 250 / 780 (0%)              | 140 / 800 (0%)              |
```

Single-run cells are `p95 / p99 (err%)`; multi-run cells are `p95 ±stddev / p99 ±stddev (err%) n=K`. A small ±stddev across n≥3 runs is the green light to use those numbers as a regression baseline — see the next section.

### Establishing a baseline

Before turning on regression gating, you need to know what "stable" looks like. The protocol:

1. **Queue the same configuration 3× back-to-back.** Same Umbraco version, same scenario, same tiers, same profile, same SQL SKU. Don't change parameters between runs.
2. **Run `show-trends.ps1` and read the ±stddev.** A useful rule of thumb: if `stddev / median < 5%` on p95 across the 3 runs, the cell is stable enough to gate on. If it's wider, run a 4th and 5th — sometimes the first run is colder than the rest. If it's still wide after 5, the workload itself is too noisy and the gate would false-positive in CI.
3. **Once you have ≥3 stable runs in the bank**, `check-regression.ps1` will start scoring new runs against them automatically (it uses the most recent N prior runs as the baseline window).

Baselines decay — after a major Umbraco release, a tier-SKU shift, or a meaningful seeder/scenario change, the prior baseline numbers no longer reflect "what stable looks like" and you should re-baseline that cell. The script doesn't enforce this automatically; it's a judgment call on what counts as a "meaningful" change.

### Regression gating

`scripts/check-regression.ps1` reads the same NDJSON history, picks a candidate run for each (version × tier × sampler) cell, and compares it to the median of the previous N runs (default: last 5, minimum 3). Cells that exceed any threshold are flagged as regressions; the script exits non-zero so it can run as a pipeline gate.

**Pin the candidate with `-RunId` when gating.** Without it the candidate is simply the newest row in the cell, which is *not* necessarily the run you meant: the publish step runs with `continueOnError`, so a run whose publish failed leaves the previous run newest and the gate silently grades run N-1 against N-2 and reports on it. With `-RunId`, the candidate must carry that `run_id`; cells where this run published nothing are listed under "Candidate missing" and raise a warning instead of being graded against someone else's data. The pipeline passes `-RunId $(Build.BuildId)` automatically. Omit it for ad-hoc local analysis ("how does the latest run look?").

```powershell
./scripts/check-regression.ps1 `
    -Scenario Default -Major 17 `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -StorageAccountName $env:HISTORY_STORAGE_ACCOUNT `
    -ContainerName loadtest-history `
    -OutputPath regression-report.md
```

(Same auth requirement as `show-trends.ps1` — `az login` + Storage Account Contributor or higher on the history SA.)

Defaults:

| Threshold | Default | What it means |
|---|---|---|
| `-P95Threshold` | 10% | Latest p95 > baseline-median p95 × 1.10 → regression |
| `-P99Threshold` | 15% | Latest p99 > baseline-median p99 × 1.15 (wider band — tail latency is noisier) |
| `-ErrorAbsoluteThreshold` | 0.5pp | Latest error_rate is more than 0.5 percentage points above baseline median |
| `-MinLatencyDeltaMs` | 1 ms | A p95 or p99 change must also be more than this, and more than the spread of the baseline runs themselves (the median distance from their median, scaled to read like a standard deviation, so one outlier run does not widen it) — latencies are whole milliseconds, so 6 ms → 7 ms is +17% and means nothing |
| `-MinExcessFailures` | 2 | An error-rate change must also amount to at least this many failed requests above what the baseline rate predicts — one failure in 150 requests is +0.67pp |
| `-MinPauseSeconds` | 10 s | Whole-site pauses (`stall_seconds`) totalling this much more than the worst baseline run had are a regression on their own, whatever p95 and the error rate did. A lock-up leaves p95 nearly untouched and p99 is not graded on a run with a pause, so without this a run like build 311217's 17.8.2 (211 s of pauses) would pass |
| `-ThroughputThreshold` | 10% | Requests/s more than this below the baseline median (and more than the baseline runs' spread) is a regression. The load is closed-loop: a stalled site is simply sent fewer requests |
| `-ResponseSizeThreshold` | 10% | Mean response size of the successful requests more than this off the baseline median, either way, is a regression: with the fixed FakerSeed a version serves the same pages every run (17.8.2 Standard: Home and Section identical across four builds, Page and Detail within 2%), so a change means the site served something else, such as an error page with a 200 or content the seeder did not create. Build 307879's Umbraco 13 served a 1172-byte homepage instead of 3508 and nothing noticed |
| `-MaxBaselineErrorRate` | 0.05 | A prior run whose error rate was above this is left out of the baseline |
| `-MinBaselineRuns` | 3 | Cell needs at least this many prior runs to be gateable |
| `-BaselineWindow` | 5 | Cap on how many recent prior runs feed the baseline (keeps it sensitive to recent state) |

Cells with fewer than `-MinBaselineRuns` prior runs are reported as "insufficient baseline" and **never** trigger a fail — you can't regress against nothing. This means turning the gate on doesn't break the first few runs of a brand-new scenario or tier; the gate activates per-cell as baselines accrue. When no cell at all had a baseline, the console line reads `NOT GRADED`, not `PASS`: nothing was checked.

**Whole-site pauses and p99.** A run that had a whole-site pause (`stall_count` > 0, see [Key metrics](#key-metrics)) is not graded on p99 — its p99 mostly reflects the pause, not the version — and the report says so in the Delta p99 column. Baseline p99 is taken only from the prior runs without a pause; when fewer than `-MinBaselineRuns` of those remain, p99 is not graded for that cell and the report says so.

**Runs that were cut short.** A frontend run whose samples cover under 80% of its measured window (autoStop, an aborted engine) is still published and graded, the report names its cells, and it never becomes a baseline for later runs.

**What the check cannot do yet.** It compares a version only with earlier runs of the *same version string*, so a nightly build (whose tag never repeats) or a new patch release is never graded — compare versions with `compare-runs.ps1 -Versions` instead. And a run's verdict is not stored with its rows, so a regressed run does enter later baselines: after three of them the regression is the baseline.

A candidate published as `parse_status = partial_engines` (some engine result files could not be read) is still graded, on the engines that could; the report names those cells, and such a run never becomes a baseline for later runs. The status row posted to Log Analytics per version and tier says `incomplete` when the run attempted that tier but some of its cells, or all of them, are missing - never `pass`.

Pass `-NoFailOnRegression` to render the report without failing (useful for "show me what would break if I turned this on").

The script is wired into the pipeline as the `regressionCheck` job after the load test jobs. It runs when some cases failed too (a failed tier is reported from its placeholder row), but not after a cancel. **It is report-only unless you tick the `failOnRegression` queue parameter** (default off) — the stage passes `-NoFailOnRegression` for you when the box is unticked, and prints which mode it used. The reason it ships off: baseline keys were reset by the `scenario_name` discriminator fix, so windows still mix in pre-fix runs and would flag bookkeeping noise as regressions. Tick the box once each cell has ≥3 clean post-fix runs.

Arming it is safe whenever you're ready: cells with < `MinBaselineRuns` prior runs report "insufficient baseline" and never trigger a fail, so the gate activates per-cell as baselines accrue rather than all at once.

The same applies to the client pipeline's `clientRegression` stage and its own `failOnRegression` parameter.

**A `methodology_version` column guards against comparing across a change in how the numbers are computed** (as opposed to a change in the code under test) — e.g. excluding the VU ramp-up window from published stats shifts every value without any real regression. `check-regression.ps1` folds it into the same load-matching key as `user_count`/`spawn_rate`/`duration_seconds`, so a version bump makes prior runs invisible to the baseline rather than silently comparing old-methodology history against new-methodology candidates. Expect every cell to report "insufficient baseline" for a few runs right after a methodology change ships — that's expected and self-resolves within `BaselineWindow` runs, not a sign of lost history.

### Infrastructure: ephemeral vs long-lived

The pipeline manages two separate resource groups:

| Resource group | Lifetime | Contents |
|---|---|---|
| `${prefix}-rg` (ephemeral) | Created and destroyed per pipeline run | App Service plans, SQL servers and elastic pools (one of each per used tier), App Services + databases (one per case) |
| `umbraco-loadtest-history-rg` (long-lived) | Created once, never deleted by the pipeline | Shared Azure Load Testing resource, storage account for results history, Log Analytics workspace + custom table + DCR/DCE for the Workbook, the Workbook itself |

The long-lived RG is provisioned idempotently at the start of every pipeline run by `scripts/ensure-history-infra.ps1` (storage / ALT) and `scripts/ensure-monitoring-infra.ps1` (Log Analytics / DCR / Workbook role grant) — first run creates, subsequent runs no-op. Override the names via the `historyResourceGroup`, `historyLoadTestName`, `historyStorageAccount`, `historyContainer`, `historyWorkspaceName`, `historyDceName`, `historyDcrName` pipeline variables (or pin them in a variable group) if multiple teams share the subscription. **The storage account name must be globally unique and 3-24 lowercase alphanumeric chars.**

## Pipeline Workflow

The pipeline runs in seven stages. Stage boundaries are visible in the AzDO run summary so failures isolate cleanly: a failed `provision` stage tells you Terraform broke; a failed `loadTest` stage tells you the test itself broke. The `cleanup` stage runs on `always()` so the ephemeral RG gets torn down (or offered for manual keep) on every outcome — including pipeline cancellation.

```
validateTestCases    Validate testCases JSON, read scenario folders, resolve load profile
                     (smoke / standard / ramp) into seederPreset + engineInstances + VUs.

ensureHistoryInfra   Idempotent: shared Azure Load Testing resource + storage + container.
                     First run creates; subsequent runs no-op.

ensureMonitoringInfra Idempotent: Log Analytics workspace + custom table + DCR/DCE + Workbook.
                     Exposes the Logs Ingestion target as cross-stage variables.

provision            checkResourceGroup → setup (init + validate + plan) → apply.
                     Provisions one App Service Plan per used tier, plus per-case App Services
                     and SQL DBs. Emits test_case_outputs map.

loadTest             One job per case (lt_<tier>_<version>), one after the other; a failed
                     case does not stop the next. Each warms up, runs Locust on ALT, publishes
                     results to history storage, the build artifact, and Log Analytics.
                     stopAllAppServices then stops every app.

regression           Compare THIS run (pinned by run_id) against baseline-median. Report-only
                     by default; tick the `failOnRegression` queue parameter to make it fail
                     the pipeline when a cell exceeds threshold AND has ≥3 prior runs.

cleanup              checkResourceGroupForCleanup → manualValidation (configurable window) →
                     deleteResourceGroup on resume/expired/cancelled. Reject keeps the RG.
                     Always runs.
```

### Reading a stall dump

The `Heartbeat` scenario takes one memory dump of the site the first time a request has been inside it for 30 s or more while 20 or more are in flight (above the 6-20 s pauses this scenario was built to study; the 17.8.2 lock-ups held requests for 50-200 s) (`LoadTest:DumpOnStall` in the scenario's `appsettings.json`; the "Stall dump" section of `LoadTestHeartbeat.cs`). The site's log gets a `LoadTestHeartbeat stall dump: starting ...` line and, once written, a `... finished outcome=ok ...` line. The dump is written to the site's local temp folder first and checked: a minidump whose stream directory was never filled in cannot be opened, so it is deleted and the finished line says `outcome=incomplete ...`; a complete one is moved to `LogFiles/loadtest-dumps`. The load-test job copies readable dumps into the case's build artifact under `dumps/` and warns that it did. When the site got stuck but no readable dump came out, the warning says the dump failed and quotes the outcome from the site's log. It is **not** copied to history storage: a dump holds the site's memory, connection strings included, so it expires with the build.

Read it on Windows with [`dotnet-dump`](https://learn.microsoft.com/dotnet/core/diagnostics/dotnet-dump) (`dotnet tool install -g dotnet-dump`):

```
dotnet-dump analyze stall-<time>-<pid>.dmp -c "dumpasync --stats" -c "clrstack -all" -c exit
```

`dumpasync --stats` counts the async operations that are waiting, by type; the largest group is usually what the stuck requests wait on. The App Service worker is 32-bit, and an x86 dump may need the x86 build of the tool; that has not been tried yet. Taking a dump froze the site while it was written in the local test (167 s for 557 MB). It only happens in a run that is already stalled, and its pause then includes that time.

Verified on a local 17.8.2 site during the lock-up described below: the dump was taken by itself and dumpasync --stats showed the 20 stuck requests waiting in HybridCacheExtensions.TryGetValueAsync.

On App Service it has not worked yet. In build 311279 (07-12-2026) the dump was written straight to `%HOME%\LogFiles`, a network share, from the 32-bit worker. After 76 s it ended with `outcome=error command=255 hresult=0x80004005` and a 116 MB file whose stream directory was empty, which `dotnet-dump` refuses ("did not contain a system info stream"). Writing to local disk first rules out the share as the cause; if the next App Service lock-up still fails, the 32-bit worker is the likelier suspect. The runtime's dump writer prints its reason for failing to the process's console, which App Service does not keep, so the log only shows the generic hresult. In that run the beats kept coming while the dump was being written, so the site was not frozen as it was locally.

### The 17.8.2 lock-up and the seeded site's domains (07-12-2026)

Builds 311217 and 311237 (ramp to 300 users, Standard) locked Umbraco 17.8.2 up for 50-200 s at a time while the 17.10 nightly ran clean. Reproduced locally (17.8.2, the same seeder and load, 2 cores) and read from a dump: on every request 17.8.2 checks each domain on the site against the content cache, synchronously (`PublishedRouter.FindDomain`). The seeder gives the three unpublished root sections (Test_Section_2-4) domains, 33 of the 44, and unpublished content is never in the fast cache, so each check queues on a per-key lock in the HybridCache lookup while holding a thread-pool thread, until no thread is free. With those domains removed the same run had no failures; Umbraco PR #24710 (in 17.10, and on `main` for 19.1) answers the check from the in-memory publish status. `19.0.0-rc2` has the old code and starved for 2-4 s three times in the same local test.

What this means for results:
- **The seeded site carries "abandoned" domains** (domains on unpublished content). That is realistic and it is what exposed the bug, but it is a property of the seeder's data, not of the scenario, and nothing records it yet.
- **17.x before 17.10 and 19.0 paid this cost on every page request.** Comparisons with 17.10 measure the bug as well as the version.

## Data Seeder Presets

| Preset | Documents | Media | Members | Approx. Time |
|--------|-----------|-------|---------|--------------|
| Small | ~100 | ~50 | ~20 | 2-5 min |
| Medium | ~500 | ~200 | ~100 | 5-15 min |
| Large | ~2000 | ~500 | ~500 | 15-30 min |
| Massive | ~10000 | ~2000 | ~2000 | 30-60 min |

The seeder preset is **run-level** — applied uniformly to every case. (A scenario *can* override it via the `appsettings.json` overlay key `Umbraco.Cms.TestDataSeeder__Options__Preset` if you really need it per-case — see [Pitfalls › Overlay precedence](#overlay-precedence-a-scenario-can-clobber-base-settings).)

## Usage

### Running via Azure Pipelines

1. Run the pipeline manually from Azure DevOps.
2. Pick the **load profile** (`smoke` / `standard` / `ramp`), **Umbraco version** (free text — prereleases ok), and **scenario** (defaults to `Default`).
3. Tick the **tiers** to run against (`runStarter` / `runStandard` / `runPro` / `runEnterprise` — at least one). Defaults to Starter only.
4. Adjust the orthogonal knobs (region, prefix, cold start, fail-on-regression, validation window) only if you need to.
5. Wait for validation → ensure-history-infra → ensure-monitoring-infra → provisioning → load tests → regression check to complete.
6. Review results in Azure Load Testing portal, pipeline artifacts, and history storage NDJSON. The `regression-report` artifact has the post-run regression check output.
7. Resume the cleanup gate when you're done reviewing (deletes the RG, run reports success), or Reject to keep the environment alive. Letting the window elapse (default 60 min) deletes it.

### Smoke-testing changes

When iterating on scripts or Terraform, the full pipeline (~20-30 min) is too slow a feedback loop. Run a **profile-only smoke**: `loadProfile=smoke`, `runStarter=true` (everything else default). Full stack runs (provision + build + seed + 60s load test + publish + regression check) in ~12-15 min. Exercises the full ephemeral-infra cycle and the load-test path on the smallest seeder preset.

### SBOM and licence check

`azure-pipeline-sbom.yml` is the only pipeline that runs automatically: on every push to `main` and every PR. It generates CycloneDX SBOMs with `umbraco-sbom` (the `Umbraco.Internal.Sbom` tool, as used by Umbraco-CMS) for the two ecosystems in this repo — the Playwright client under `loadtests/scenarios/Default/client/` (npm) and the Terraform providers under `Terraform/` — publishes them as the `sbom` artifact, and fails the run on a copyleft or commercial licence (exit 50). A reviewed exception goes in as `--allow-package <ecosystem>:<pattern>` on the `umbraco-sbom` call. On `main` both BOMs are also uploaded to Dependency-Track (projects `Umbraco.Cms.Testing.Load.Npm` and `Umbraco.Cms.Testing.Load.Terraform`, version `main`) using the secret pipeline variables `DT_API_URI` and `DT_API_KEY`, set on the pipeline in Azure DevOps. The pipeline has to be registered once in Azure DevOps against this file.

Not covered: Locust and JMeter (run on Azure Load Testing's managed agents, no manifest in this repo), the Umbraco app and `Umbraco.Cms.TestDataSeeder` package the pipeline installs at provision time (versions are queue parameters), and Pester, installed at run time.

### Running Terraform Locally

```bash
cd Terraform
terraform init
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars — note the testCaseId-keyed map shape
terraform plan
terraform apply
```

### Running Locust Locally

```bash
cd loadtests
pip install locust
locust -f scenarios/Default/locustfile.py --host https://<app-service-url>
# Or run the DeliveryApi scenario:
# locust -f scenarios/DeliveryApi/locustfile.py --host https://<app-service-url>
# Open http://localhost:8089 to configure and start the test
```

## Key metrics

Every per-case NDJSON row carries the metrics below (one row per Locust task, plus aggregate fields visible in the ALT portal). Use percentiles over averages — averages hide spikes.

**Client-side (from Locust / `engine1_results.csv` → NDJSON):**
- `request_count`, `failure_count`, `error_rate` — failure rate is the first thing to check; a fast-but-erroring run is not a successful run.
- `region` — the Azure region of the site, from its App Service plan. Runs in different regions never share a median or a baseline (the load engines always run in the history Load Testing resource's region). Rows from before the field read as West Europe: every build of the pipeline still listed in Azure DevOps on 07-12-2026 ran there.
- `umbraco_build`, `seeder_build`, `sdk_version` — what was actually deployed, from the published DLLs (`17.8.2+6085291`: version and commit) and the SDK that built the site. `umbraco_version` is what was asked for; the load-test job warns when the two disagree. Empty on rows published before these fields existed.
- `seeded_content_total`, `seeded_root_sections`, `seeded_media_images`, `seeded_media_files` — what the seeder actually created, read from `/umbraco/api/seederstatus/inventory` during warm-up. Each Umbraco major uses its own seeder build (`scripts/seeder-versions.json`), so these are what confirm two versions were tested against the same content. Null when warm-up was skipped (the probe would warm a cold-start run) or the inventory call failed, and on rows published before the columns existed.
- `avg_ms`, `p50_ms`, `p90_ms`, `p95_ms`, `p99_ms`, `min_ms`, `max_ms` — `p95` and `p99` are the tier-discriminating metrics. `max` is single-sample noise.
- `requests_per_sec` — throughput per task and aggregate. Denominator is the **observed sample window** (`max(timeStamp) - min(timeStamp)` across the kept rows), not the configured test duration: the two diverge whenever ALT autoStops early or the run fast-fails, and using the configured value understated throughput by exactly the fraction of the window that never ran — worst on the saturated runs where throughput is the number you care about. Falls back to the configured duration when the CSV has no usable timestamps. **`requests_per_sec` on rows published before this change is not comparable for truncated runs**; full-length runs are unaffected (observed span ≈ configured duration).

**Server-side (Azure Load Testing portal, server metrics tab):**
- App Service: CPU %, memory %, network in/out, disk queue.
- SQL: DTU %, CPU %, log IO %, sessions.

Server-side ties directly to infrastructure sizing — when a tier saturates CPU or DTU at the profile's load, that's the ceiling of that SKU pair.

The publish step queries Azure Monitor for these metrics over the load-test window and injects mean/max into the NDJSON metadata (`plan_CpuPercentage_avg`, `sql_dtu_consumption_percent_max`, etc.) — so they appear alongside latency in `show-trends.ps1` / `check-regression.ps1` output without a separate query. The mean and max are taken over the whole minutes between the cutoff (or the first request) and the last request, so neither the settle-in nor the idle minutes after the load (while `AzureLoadTest@1` downloads its results) count. Rows published before 27-11-2026 ended at the end of the load-test step instead, so their `_avg` columns include a few idle minutes and read somewhat lower; backoffice rows from then also included the wait for the engines.

## Getting your first comparison

After "First-time setup" is done, the path from "infra works" to "I detected a regression" is:

**Step 1 — Establish a baseline.** Queue the same configuration 3× back-to-back. Pick the one you actually care about; don't try to baseline everything at once.

```
Pipeline parameters for the 3 baseline runs:
  umbracoVersion: 17.0.0
  scenario:       Default
  runStarter:     true   (others false — start narrow)
  loadProfile:    standard
  poolDtuOverride: Auto
  skipWarmup:     false
```

Wait for all 3 to finish, then approve cleanup on each.

**Step 2 — Check stability.** Run `show-trends.ps1` and look at the `±stddev` on p95.

```powershell
./scripts/show-trends.ps1 `
    -Scenario Default -Major 17 `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -StorageAccountName $env:HISTORY_STORAGE_ACCOUNT `
    -ContainerName loadtest-history
```

Cells with `n=3` and `stddev / median < 5%` on p95 are stable enough to baseline. If a cell is wider than that, queue 2 more runs and re-check; the first run is sometimes cold relative to the others. If it's still wide after 5, the workload itself is too noisy for that cell to be a useful baseline target.

**Step 3 — Queue a candidate.** Once stable, queue the run you actually want to evaluate — typically a different `umbracoVersion`, or the same version with a `poolDtuOverride` to test SQL-tier effects.

```
Pipeline parameters for the candidate:
  umbracoVersion: 17.0.1   (← the change being evaluated)
  scenario:       Default
  runStarter:     true
  loadProfile:    standard
  ...
```

**Step 4 — What the pipeline checks by itself, and what it does not.** The `regressionCheck` job at the end of the run compares each cell with the median of the prior 5 runs **of the same version, tier and sampler** and reports every cell that exceeds the thresholds (default p95 +10%, p99 +15%, error_rate +0.5pp). It therefore grades a re-run of a version you already have a baseline for (the `poolDtuOverride` case forms a new baseline of its own). It does **not** compare one version with another: a candidate with a new `umbracoVersion` has no prior runs and is reported as insufficient baseline. Version against version is step 5. By default it only reports; queue with `failOnRegression: true` to make the pipeline fail on a regression. The full breakdown is in the `regression-report` build artifact.

**Step 5 — Spot-check manually.** For deeper investigation (or comparing two specific runs out-of-band), use `compare-runs.ps1` in history mode:

```powershell
./scripts/compare-runs.ps1 `
    -Scenario Default -Tier Starter `
    -BaselineVersion 17.0.0 -CandidateVersion 17.0.1 `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -StorageAccountName $env:HISTORY_STORAGE_ACCOUNT `
    -ContainerName loadtest-history `
    -Aggregate median -OutputPath compare.md
```

`-Aggregate median` compares medians across 5 runs each side (`-Window` to change that) — the right call when you have stable baselines and want to filter out single-run noise.

**Step 6 — Interpret deltas.** The report bolds cells crossing the significance threshold (default 10%). Skim the bold cells. Common patterns:

- **All read paths regressed by ~10-30%** — likely a code change in the content/render hot path.
- **One sampler regressed but others didn't** — likely a code change scoped to that endpoint.
- **p99 regressed but p95 didn't** — usually a tail-latency issue (GC, lock contention, transient SQL slowness). p99 is noisier; rule out before raising alarm.
- **All samplers up uniformly + SQL `dtu_consumption_percent_max` near 100%** — SQL DTU saturation, not code. Try `poolDtuOverride=100` (or 200) and re-run.
- **All samplers up + `plan_CpuPercentage_max` near 100%** — App Service saturation. Same diagnostic question, different lever (App Service tier).

The `regression-report` artifact + the per-sampler table from `compare-runs.ps1` together usually tell you whether to **investigate the code** or **revisit the infra sizing**.

## Dashboard

`dashboards/loadtest.workbook.json` is an Azure Workbook that queries `LoadTestSummary_CL` in Log Analytics and offers these views (plus a **Client measurements** tab for the browser pipeline's results):

- **Trends** — chronological per-run chart of the chosen metric (p95 / p99 / avg / error rate / RPS / server CPU peak / DB load peak), one line per `(scenario × version × tier)`; side-by-side latency + resource-pressure charts share a run-indexed x-axis for direct visual correlation of code-bound vs infra-bound symptoms; matrix table below with median ±stddev and a plain-language **Stability** label per cell (*stable / moderate / noisy / few runs*) flagging cells where a small regression threshold would be lost in run-to-run noise. Sampler filter is multi-select.
- **Tiers** — pick scenario + version, see latest run per tier as a bar chart + a Capacity-verdict table with **Headroom** and a **Bottleneck** column naming the hottest resource and its peak (e.g. `Database load 92%`). Tier rows sort by capacity rank (Starter → Standard → Pro → Enterprise). Answers "what do I get for upgrading the tier — and what saturated first?"
- **Versions** — pick scenario + tier, see per-sampler median latency grouped by Umbraco version. Answers "did this version regress on this tier?" Like-for-like by default, with the same rules as `compare-runs.ps1`: **Conditions** (load + methodology + SKU, DTU cap and seeder preset, newest preselected - the seeder build is left out here because each major has its own, and is listed per version instead), **Runs** (`-RunIds`), **Exclude runs** (`-ExcludeRunIds`; in the workbook each entry is one version of one build, so a build that tested several versions can be kept for one and left out for another), **Median over** (`-Window`) and **Error limit for latency** (`-MaxErrorRate`). The **Runs behind each version** table lists the run ids, conditions, .NET, seeder build, seeded content and fastest request behind every median, names every run that was left out, and flags anything that isn't like-for-like. The fastest request is the latency floor (network plus a cached response): when a version's floor differs from the baseline's by 5 ms and a factor of two, the Check column says so, because that offset comes from the environment the runs were made in and sits on every number of that version. Versions sort by their numeric part, a pre-release before its release. **Whole-site pauses** lists the runs in which the site answered nothing for seconds and then released every request at once (counted by the publish step as `stall_count` / `stall_seconds`; a slow page among fast ones does not count). Those runs' p99 and max mostly reflect the pauses - exclude them with **Exclude runs** (or `-ExcludeRunIds`) before reading p99. `compare-runs.ps1 -Versions` names the same runs on its per-version lines.
- **Compare** — pick two runs + Δ% threshold; per-sampler delta table with red/green conditional formatting; server-side delta block with a **Note** column distinguishing "no change" from "no data". Failed runs (`no_metrics`) are excluded from the run pickers.
- **Runs** — filtered run list with **Bottleneck** + regression-verdict columns; pick a run from the drill dropdown to see the regression breakdown (which specific samplers flagged), per-sampler latency detail, **and per-minute charts per tier** (% metrics, HTTP error counts, client latency p50/p95, and the slowest request per minute, each on its own axis) plus a per-minute table of server diagnostics next to the slowest request (server response time, memory, threads, queued requests - what the app was doing in a minute where the client saw a stall; the server columns are moved back one minute because Azure Monitor stamps them a minute later than the client's clock, as seen on build 305676), sourced from a companion `LoadTestSeries_CL` table — answers "when *in* the run were requests slow (p95/max)?" / "did SQL DTU saturate before App CPU?" — the questions the summary scalars can't.
- **Glossary** — vocabulary reference for every column / verdict / metric used in the other tabs.

Global filter bar (Workspace, time range, Scenario / Version / Tier dropdowns) scopes Trends / Compare / Runs. Tiers and Versions have their own scoped pickers (Tiers is the cross-tier view, Versions is the cross-version view). Workbook URLs encode the filter state, so links are shareable.

Auth piggybacks on Azure RBAC: anyone with **Reader** on the Log Analytics workspace (or its parent RG) can view the Workbook. No separate identity to manage.

> **Single-team scope today.** The Workbook GUID, the `LoadTestSummary_CL` table, and the workspace itself are shared resources with no per-team partitioning. If multiple teams ever fork this and target the same subscription, they'll need to override `historyWorkspaceName` / `historyDceName` / `historyDcrName` (already supported) **and** pass a fork-specific `-WorkbookId` to `deploy-workbook.ps1` to avoid clobbering each other's dashboard customisations. Row-level filters per team aren't implemented — anyone with workspace Reader sees every team's data.

### Setup

Nothing to run manually. The pipeline's `ensureMonitoringInfra` stage runs every time and idempotently provisions:

1. **Log Analytics workspace** (`historyWorkspaceName`, default `umbraco-loadtest-laws`)
2. **Custom tables**:
   - `LoadTestSummary_CL` — one row per (run × sampler), plus regression-check + metadata-only marker rows. The Workbook's primary table.
   - `LoadTestSeries_CL` — one row per (run × metric × minute), populated from the same Azure Monitor data that `LoadTestSummary_CL`'s `*_avg / *_max` scalars come from but kept un-aggregated, plus `latency_p50_ms` / `latency_p95_ms` / `latency_max_ms` per minute from the engines' own results (same samples as the summary row: ramp-up excluded except for the `ramp` profile, transaction-controller steps only for backoffice). Powers the per-run drill-down charts.
3. **Data Collection Endpoint + Rule** for the Logs Ingestion API (a single DCR carries both stream declarations)
4. **Monitoring Metrics Publisher** role on the DCR for the pipeline service principal (resolved automatically from the service connection — no manual SP-ID lookup)
5. **The Workbook itself**, re-applied from `dashboards/loadtest.workbook.json` so changes to the file ship to Azure on the next pipeline run

After the first pipeline run, the printed Workbook URL is in the `ensureMonitoringInfra` stage log (look for "Workbook deployed" — the URL line below it). Pin the Workbook to your Azure portal dashboard for one-click access. First-time data takes ~5–10 minutes to surface in a brand-new custom table.

If you want to override the resource names (e.g. multiple teams sharing one subscription), set `historyWorkspaceName`, `historyDceName`, `historyDcrName` in the `umbraco-loadtest-history` variable group.

### Manual deploy (rare)

You can run either script manually if you need to provision monitoring outside a pipeline run, or push a Workbook tweak without queueing the full pipeline:

```powershell
./scripts/ensure-monitoring-infra.ps1 `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -HistoryLocation "West Europe" `
    -WorkspaceName umbraco-loadtest-laws `
    -DceName umbraco-loadtest-dce `
    -DcrName umbraco-loadtest-dcr `
    -IngestPrincipalId (az ad sp show --id <pipeline-sp-app-id> --query id -o tsv)

./scripts/deploy-workbook.ps1 `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -HistoryLocation "West Europe" `
    -WorkspaceName umbraco-loadtest-laws
```

### Maintenance

**Prereqs both scripts assume**: `az` CLI logged in (`az login`), pwsh 7.3+.

**Iterating on the Workbook** — edit `dashboards/loadtest.workbook.json` directly, or edit in the portal's Advanced Editor and paste the result back. Re-run `deploy-workbook.ps1` to push. The deploy uses a stable GUID (`-WorkbookId` parameter) so re-runs update in place.

**Schema changes** — if you add a field in `publish-load-test-results.ps1`, mirror it in the `$columns` array in `ensure-monitoring-infra.ps1` and re-run that script. The DCR PUT is an in-place schema update; existing data is preserved. Fields without a matching column are dropped at ingestion (no failure).

**Backfilling old runs** — the Workbook only sees what's been ingested into Log Analytics. Anything in blob storage from before the monitoring infra existed (or any run whose original publish step succeeded the blob upload but failed the Logs Ingestion call) is invisible to the Workbook. Replay it with:

```powershell
./scripts/backfill-monitoring.ps1 `
    -HistoryResourceGroup umbraco-loadtest-history-rg `
    -StorageAccountName <history-sa> `
    -ContainerName loadtest-history `
    -WorkspaceName umbraco-loadtest-laws `
    -DceName umbraco-loadtest-dce `
    -DcrName umbraco-loadtest-dcr
```

Idempotent by default — queries existing `run_id`s in the table and skips blobs whose run is already there. `-Force` re-ingests everything (creates duplicates; use only after a teardown).

**Access control** — grant `Log Analytics Reader` (or any role that includes read on the workspace) to anyone who needs to view the Workbook. Revoke by removing the role assignment.

**Teardown** — remove the Workbook + monitoring without affecting load-test history:

```powershell
az resource delete --ids "/subscriptions/<sub>/resourceGroups/umbraco-loadtest-history-rg/providers/Microsoft.Insights/workbooks/<workbookId>"
az monitor data-collection rule delete -n umbraco-loadtest-dcr -g umbraco-loadtest-history-rg
az monitor data-collection endpoint delete -n umbraco-loadtest-dce -g umbraco-loadtest-history-rg
az monitor log-analytics workspace delete -n umbraco-loadtest-laws -g umbraco-loadtest-history-rg --yes
```

The history storage account, container, and ALT all stay untouched.

### Troubleshooting

- **Workbook loads but tables/charts are empty.** Check the Log Analytics workspace directly: `LoadTestSummary_CL | take 50`. If empty, `publish-load-test-results.ps1` isn't reaching the Logs Ingestion API — check pipeline log for the "Posting N row(s) to Log Analytics" line. Most common cause: the SP doesn't have Monitoring Metrics Publisher on the DCR (re-run `ensure-monitoring-infra.ps1` to repair).
- **First-ever ingest after table creation appears to do nothing.** New custom tables take 5–10 minutes for ingestion to surface. Wait, then re-query.
- **Permission denied opening the Workbook.** Grant `Log Analytics Reader` (or Contributor on the workspace) to the user.
- **`deploy-workbook.ps1` fails with "Resource not found" on the workspace.** Run `ensure-monitoring-infra.ps1` first; the deploy script needs the workspace to set its `sourceId`.

## Roadmap

Status of in-progress and not-yet-started work.

### Planned scenarios

The pipeline currently ships with the `Default`, `DeliveryApi`, `Heartbeat` and `HeavyPage` scenarios. The following are planned baseline coverage; each will live as its own folder under `loadtests/scenarios/` with an `appsettings.json` overlay (and code overlay where needed) plus a scenario-specific `locustfile.py` that imports from `loadtests/_helpers.py`.

**Front-end user journeys**
- **Homepage and navigation flow** — land on the homepage, navigate menus, browse pages.
- **Content listing with pagination** — step through paginated listing pages that query and render multiple content items.
- **Media-heavy pages** — request pages with multiple images and media items.
- **Member registration and login** — register, log in/out, navigate authenticated member areas. (Blocked on the seeder package adding member front-end views — currently it creates members but not the login/register MVC views.)

**Backoffice operations**
- **Save and publish** — modify a content node and publish.
- **Save complex document type** — save a doctype with many properties + many related content items.
- **Content tree browsing** — navigate and expand the content tree at scale.
- **Bulk operations** — publish or unpublish many nodes in batch.
- **Multiple backoffice users** — concurrent editorial operations.

**Mixed traffic**
- **Frontend browsing + concurrent backoffice editing** — front-end load with simultaneous editorial save/publish. CMS workloads see this combination in production and it can shift cache invalidation patterns and DB contention in ways neither pure-frontend nor pure-backoffice tests will surface.

### Surface server-side metrics in `show-trends` / `check-regression`

Server-side metrics (`plan_CpuPercentage_avg`, `sql_dtu_consumption_percent_max`, etc.) are now captured into NDJSON metadata by `publish-load-test-results.ps1` over the load-test window. They appear alongside latency for any consumer that queries the NDJSON directly. Still pending: `show-trends.ps1` and `check-regression.ps1` only render the latency fields today. Extending them to also surface server-side cells (e.g. a "DTU saturation" matrix alongside p95) and to gate on saturation thresholds (e.g. "fail when SQL DTU max > 95%") is the natural next iteration. Per-tier saturation thresholds become first-class regression conditions when this lands.

### Deeper resource-exhaustion monitoring

Beyond the metrics above, the harder-to-see failure modes need richer instrumentation:

- **App / process** — thread pool exhaustion, request queue length.
- **Network** — sockets in TIME_WAIT, HTTP.sys queue length.
- **Disk / filesystem** — IO queue depth, throughput.

These need Azure Monitor diagnostic settings on the App Service or the App Service Diagnostics extension; not wired up yet.

### Thresholds

`check-regression.ps1` is wired into the pipeline as a post-load-test job (`regressionCheck`). It runs after every load-test run and reports every cell that exceeds the thresholds. It fails the pipeline only when the `failOnRegression` queue parameter is ticked (default off — see [Regression gating](#regression-gating)); otherwise it is report-only. The mechanism is **always on** but starts permissive: each (scenario × version × tier × sampler) cell needs ≥ 3 prior runs before it gates — until then, the cell is reported as "insufficient baseline" and contributes no fails. As baselines accrue per the "Establishing a baseline" protocol, the gate activates per-cell automatically. The post-run `regression-report` build artifact captures the full per-cell breakdown.

## Pitfalls

Things that have caught people out at least once. Skim before queueing your first non-default run.

### Rejected-kept RGs are not auto-cleaned

The cleanup gate is **Resume = delete, Reject = keep**. Resume is the normal path, so a finished run goes green:

- **Resume the manual validation** (or let it time out, default 60 min — `onTimeout: resume`) → the ephemeral RG is deleted automatically and the pipeline reports success.
- **Cancel the pipeline run** → still deletes, because `cleanup` runs `condition: always()` and the delete job accepts a `Canceled` gate result.
- **Reject the manual validation to keep resources for inspection** → the RG is **not** deleted, ever, by the pipeline. You have to `az group delete -n ${prefix}-rg --yes` yourself when you're done. The run reports failed, which is the intended signal that something was deliberately left behind.

So when you click Reject, write yourself a reminder. There's no scheduled reaper, no auto-expiry beyond the validation window, and a forgotten rejected-kept RG persists until you (or the next pipeline run, which will fail with "resource group already exists" and surface the orphan) catches it.

**Cleanup only ever touches an RG this run created.** `checkResourceGroupForCleanup` compares the RG's `build_id` tag (set by Terraform from `local.common_tags`) against `$(Build.BuildId)`. If they don't match — a previous run kept its RG and someone re-queued the same prefix — the keep/delete gate is skipped entirely and the delete job refuses, with a warning naming both ids and the manual `az group delete` command. Without that check, a prefix collision would offer a gate for somebody else's environment, and since **Resume deletes**, pressing it out of habit would destroy it. An untagged RG that happens to share the name is likewise left alone: a leaked billing RG is recoverable and visible, a wrongly-deleted environment is neither.

**When the check cannot read the RG, it fails instead of guessing.** Each read (does the RG exist, what is its `build_id` tag) is retried four times over about a minute, and the step itself three more times. If Azure still cannot be read, the step fails with an error that says nothing was deleted and gives the `az group delete` command to run by hand — it used to read a failed call as "not ours", which skips the gate and the delete. The delete step guards its own two reads the same way: a failed read throws and the step is retried, instead of reading as "does not exist".

One residual failure mode: if the `manualValidation` job itself fails for an infrastructure reason (rather than an operator pressing Reject), the delete job treats it as a keep and the RG survives. That's why the job's `timeoutInMinutes` is a fixed 300-minute backstop rather than the parameter value — a job timeout would resolve `Failed` (keep) and defeat the task's `onTimeout: resume` (delete).

### Security: hardcoded backoffice creds on a public-internet App Service

The Terraform unattended-install config bakes a known admin login (`loadtest@example.invalid` / `LoadTest123!`) into every App Service so any team member can poke around in the backoffice. The App Services are public-internet by default (no IP allowlist) and the hostname is predictable from the test case ID. The risk window is the lifetime of the ephemeral RG — keep `validationTimeoutMinutes` to the minimum you actually need, and prefer resuming the cleanup gate explicitly when you're done rather than leaving the window open.

Two further exposures of the same credential, worth knowing about:

- **The generated JMeter `.properties` file carries it.** `generate-loadtest-config.ps1` writes `backoffice_password` into `jmeter-<safeTestCaseId>.properties`, which is uploaded to the shared Azure Load Testing resource as a test file. Anyone with reader on that ALT resource (a long-lived, team-shared resource — not the ephemeral RG) can download it. It is not published as a build artifact.
- **SQL is reachable from all of Azure.** `azurerm_mssql_firewall_rule.allow_azure_services` uses the `0.0.0.0–0.0.0.0` "allow Azure services" rule, so any Azure resource in any tenant can reach the server — protected only by the per-run random 24-char admin password (which is at least not hardcoded).

This is fine for ephemeral load-test environments with no real data; it would not be fine for anything else. If you fork this for a workload that handles real data, replace the hardcoded creds with a per-run random password, scope the SQL firewall to the ALT engine egress ranges, and add an IP allowlist (or vnet integration) on the App Service.

### Overlay precedence: a scenario can clobber base settings

A scenario's `AdditionalSetup/appsettings.json` is **merged into the base App Service `app_settings` with overlay keys winning on collision**. That's deliberate flexibility, but a sufficiently aggressive overlay can stomp on `Umbraco__CMS__Unattended__*` (breaks unattended install) or `Umbraco.Cms.TestDataSeeder__Options__Preset` (overrides the run-level seeder preset). Be deliberate about what your overlay touches.

### Name length: long Umbraco prereleases break the 60-char App Service cap

**Fixed** — the App Service name is now a hash of `test_case_id`, not the literal version/tier/scenario string (see [Naming constraints](#naming-constraints)), so this no longer happens regardless of version length. This section is kept for history: a long nightly/prerelease tag (`18.2.0--rc.preview.84.g7df92f1`, 31 chars) used to blow the 60-char budget on any reasonable `resource_name_prefix` + tier + scenario combination, failing ~10 minutes into provisioning. If you hit an App Service naming error today, it's much more likely `resource_name_prefix` itself is unreasonably long (Terraform's `lifecycle.precondition` still catches this with a clear message) — the SQL database name is the one place a long version string can still matter, since it stays literal for portal readability; its own precondition catches a 128-char overrun the same way.

`AzureLoadTest@1`'s `loadTestRunName` (50-char cap) and `loadTestRunDescription` (100-char cap) had the same class of bug, independently — also fixed, by bounding both to a hash-suffixed truncation (`Get-BoundedLabel` in `_helpers.ps1`) computed before the task runs, rather than embedding the literal version.

### Capacity: Massive preset is slow

The seeder timeout for Massive is **120 minutes per case** (10s polling × 720 attempts) — the worst-case ceiling, not the typical seed time (30-60 min per the Data Seeder Presets table). A full 4-tier Massive run can take hours in the apply stage alone before any load testing happens, and that stage is one job, which a Microsoft-hosted agent stops at 360 minutes. Validation refuses a queue whose provisioning is estimated above 320 minutes (see [`provision` failed](#provision-failed)); split a large Massive comparison over several builds.

Practical guidance: use Massive when you specifically need the data volume. For most baselining and comparison work, Medium (the `standard` profile) is the right grain — and runs in a fraction of the time.

## Troubleshooting

### Common Issues

**Preflight fails with "tier 'X' is not in tiers.json"**
- Check `loadtests/tiers.json` — the tier catalog. Either fix the typo in your `testCases` entry or add the tier to the catalog.

**Preflight fails with "scenario folder not found"**
- The scenario folder must exist at `loadtests/scenarios/{Name}/`. Folder lookup is case-strict on every agent — the validator will suggest the closest match if the casing differs. `AdditionalSetup/appsettings.json` is optional (only needed for scenarios with an Umbraco config overlay).

**Preflight fails with "duplicate testCaseId"**
- You have two cases with the same `(umbraco, tier, scenario)` triple. Either remove the duplicate, or change one of the dimensions (e.g. different scenario folder).

**Seeder not completing**
- Large presets can take up to 60 minutes
- Check seeder status: `https://<hostname>/umbraco/api/seederstatus/status`

**Template version mismatch**
- Ensure Umbraco template version matches CMS version
- Pre-release versions require NuGet sources (automatically configured)

## Local checks before queueing

```bash
# The repo's own tests. Both also run in the pipeline's validateTestCases stage,
# but running them here is seconds instead of a queue.
pwsh -File scripts/_selfcheck.ps1                      # pure helpers: percentiles, CSV parsing, JMeter parser
pwsh -c "Invoke-Pester ./scripts/tests"                # needs Pester 5: Install-Module Pester -MinimumVersion 5.0.0

cd Terraform && terraform fmt -check -recursive && terraform init -backend=false && terraform validate
Invoke-ScriptAnalyzer -Path . -Recurse -Severity Warning,Error -ExcludeRule PSAvoidUsingWriteHost
git ls-files 'loadtests/**/locustfile.py' 'loadtests/_helpers.py' | ForEach-Object { python -m py_compile $_ }
yamllint -d "{rules: {document-start: disable, line-length: disable, truthy: disable}}" loadtests/scenarios/
git ls-files '*.json' | ForEach-Object { Get-Content -LiteralPath $_ -Raw | ConvertFrom-Json | Out-Null }
```

Running these locally catches the common typos (trailing commas in the Workbook JSON, unescaped `$` in PowerShell, indentation in scenario yaml) without burning a pipeline run.

`_selfcheck.ps1` and the Pester suites cover the code whose failure mode is *silently wrong numbers* rather than a crash — percentile/median maths, RFC-4180 CSV splitting, the JMeter Transaction-Controller filter and sample-window extraction, the `cellKey` split invariant, and the like-for-like keys (`Get-SetupKey`, `Get-ComparisonKey`, `Select-LikeForLikeRuns`, `Split-ByErrorLimit`) that decide which runs form a median or a regression baseline. Extend them whenever you touch `_helpers.ps1` or `_history-helpers.ps1`.

## Azure resource tagging

Every provisioned resource carries:

| Tag | Where | Value |
|---|---|---|
| `project` | All | `umbraco-loadtest` |
| `managed_by` | Ephemeral resources | `terraform` |
| `managed_by` | Long-lived history infra | `ensure-script` |
| `build_id` | Ephemeral resources | `$(Build.BuildId)` from the pipeline (or `local` for hand runs) |
| `tier` | App Service Plan | The tier name (`Starter` / `Standard` / `Pro` / `Enterprise`) |
| `test_case_id` | App Service, SQL Server, SQL DB | The full testCaseId |
| `umbraco_version` | App Service, SQL Server, SQL DB | The Umbraco CMS version |
| `scenario` | App Service, SQL Server, SQL DB | The scenario folder name |

Azure Portal can group/filter resources by any of these tags — `managed_by` separates per-run ephemeral resources from the long-lived history infra.

Pre-existing untagged history infra (created before this change) won't be retroactively tagged. Either re-tag manually (`az group update -n umbraco-loadtest-history-rg --set tags.project=umbraco-loadtest tags.managed_by=ensure-script`) or recreate the RG.

