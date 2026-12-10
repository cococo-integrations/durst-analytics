# Durst Analytics integration

Reads a fleet of Durst printers from the Durst Analytics API. It can create a
Cococo work centre for each printer, records every completed Durst job as a
production report bound to its job and operation where they can be found,
and records each printer's state changes (printing, idle, setup, breakdown…)
as work-centre status.

One instance covers every printer its API key can see.

## What it does

A scheduled run walks the printers in turn and, for each one:

1. finds its work centre (and creates it, when `create_work_centers` is on);
2. reads the jobs that ran since the last run, again from `overlap_minutes`
   before it because Durst reports some jobs late, and reports each completed
   one;
3. when the printer has a work centre and `sync_status` is on, records the
   state changes that happened since the last run, up to
   `status_lag_minutes` ago.

Running again is safe. Each report carries the Durst job's `uuid` as its
source identity, so the platform recognises a job it already has. Status
events are sent once each: a printer's status position only moves forward.

## Actions and timer

| Name | Input | Does |
| --- | --- | --- |
| `discover_printers` | `create` (optional) | lists the printers and their work centres; with `create`, creates the missing ones |
| `preview_jobs` | `from_date`, `to_date`, `printer` (optional) | shows the reports a sync would send, without writing |
| `sync_jobs` | `from_date`, `to_date`, `printer` (optional), `after` (optional, with `printer`) | creates the reports for that range |
| `sync_status` | `from_date`, `to_date`, `printer`, `after` (optional) | records one printer's status for that range, up to where the scheduled sync began |
| `dump_endpoint` | `endpoint`, plus `printer`, `from`, `to`, `after`, `limit`, `rangeMode`, `isDeleted` as the endpoint needs | one request to one Durst endpoint: `status`, undecoded `body` and the rate-limit headers as `rate`; reads only |
| `dump_printers` | `after` (optional) | returns one page (up to 100 printers) of `GET /api/v1/printers` exactly as Durst sends it: `status` and the undecoded `body`; reads only |
| `sync_fleet` (timer, every minute) | none | the scheduled run, when `schedule_sync` is on |

Dates are whole UTC days, `YYYY-MM-DD`, inclusive. `printer` is a Durst
printer ID or system number. `sync_jobs` does not move the scheduled run's
position and records no status; use it to backfill, or to bind draft reports
once their Cococo jobs exist.

A run reads at most six hours of a printer's jobs, so a long backlog (an
early `start_from`, or a long pause) is worked through over several runs.
Jobs are read and written a page (100 jobs) at a time. A run that stops
part-way through a printer's window keeps the page it reached, and the
printer's next turn carries on from there, so a busy printer whose six hours
take more pages than one run can read still gets through them. With one
`printer`, `sync_jobs` and `preview_jobs` return `next_after` when they stop
early: run again with `after` set to it to carry on.

A run can stop before it is finished. The result then carries `stopped`. A
printer the run stopped on before asking Durst anything is where the next run
starts. A printer that used some of the requests and could not finish keeps
its position and is tried again on its next turn; the next run starts with the
printer after it, so one printer cannot hold up the rest.

Using up `request_budget` is how a run normally ends with a small budget, and
is logged as information. Any other `stopped`, a failure or a conflict is
logged as a warning.

| `stopped` | Why | What to do |
| --- | --- | --- |
| `time_budget` | a run has about 40 seconds | nothing; the next run continues |
| `request_budget` | a run makes at most `requests_per_minute` Durst requests | nothing; the next run continues |
| `rate_limited` | Durst refused further requests (HTTP 429), or said none remain | wait; the next run continues |

Durst allows 60 requests a minute, 5 a second and one at a time per API key,
and the key is shared with anything else that uses it. Runs are a minute
apart and each makes at most `requests_per_minute` requests (default 30), so
that is the integration's rate; set it to what the key's other users can
spare. A run cannot wait, so its requests go out back to back, and it stops
when Durst says its window is spent. Running an Action while the timer is
running can draw a 429; the one refused stops cleanly.

At 30 a minute, a fleet of about 30 printers (a jobs and an events read each)
is read through about every two minutes.

The result has `counts` (`rows`, `skipped`, `written`, `conflicts`, `failed`,
`events`, `work_centers_created`) and up to 50 `problems`, each naming the
printer, the job or event, and why. `preview_jobs` also returns every report
input in `reports`. A printer that fails is counted under `failed` and the
others carry on. A job that failed is not retried once the scheduled run has
moved past it; run `sync_jobs` over its day after fixing the cause. A status
event the platform refuses is retried every run, and that printer records no
later status until it is accepted.

## Work centres

A printer's work centre is the work centre whose external ID is
`durst:<systemNumber>` (or `durst:<printer id>` when Durst has no system
number). To use an existing work centre, set that external ID on it, by
hand or in IaC. The platform's direct lookup by external ID, made by an
integration, sees only identities that integration created, so a work centre
not created by the integration is found by listing work centres and matching
their external identities. Two work centres with the same external ID stop
the printer with an error.
`discover_printers` shows the external ID each printer expects.

Created work centres are machines named after the printer's `systemName`.

Printers without a work centre still get production reports, without a work
centre or operation, but no status.

## Which jobs are reported, and as what

Jobs still printing (no `endTime`) are left until they finish. `Stopped` and
`Error` jobs are reported: they used ink and media. The report itself says
how the run ended, so a reader needs no Durst metadata: an `Error` job has
`errorSeverity` `ERROR`, and a `Stopped` or failed job has `goodCount` below
`totalPlanned`. Durst's state is also kept in the report's metadata.

| Durst `category` | Run kind |
| --- | --- |
| Order | `PRODUCTION` |
| Test | `TEST` |
| Profiling | `CALIBRATION` |
| Proofing | `PROOF` |
| Setup | `SETUP` |
| anything else | `PRODUCTION` |

## Binding and final reports

- **Job.** The Durst `externalId` is the Cococo job number. The report is
  bound when exactly one job has that number.
- **Operation.** The job's operations requested on the printer's work centre;
  bound when there is exactly one.

A `PRODUCTION` report is final once its job is found; until then it is a
draft, so a later sync can bind it. Other run kinds are final straight away.
A report that measures nothing (no copies, duration or consumption) stays a
draft. A final report cannot change: if Durst later changes a job, the
platform refuses the resend, the job is counted under `conflicts`, and the
saved report stands.

## What a report contains

| Report field | From |
| --- | --- |
| `source.series`, `source.revision` | `durst:<uuid>`, `modified` |
| `name` | `title` |
| `startedAt`, `endedAt` | `startTime`, `endTime` (UTC) |
| `goodCount` (unit `copies`), `totalPlanned` | `completedCopies`, `expectedCopies` |
| `actualPrintingDurationSeconds` | `printDuration` |
| `areaPrinted` | `area` |
| `widthPrinted`, `lengthPrinted` | `width`, `length`, only when `area` is above 0 |
| `substrateName`, `substrateType`, `substrateWidth`, `substrateThickness` | `substrate`, `substrateType`, `substrateWidth`, `substrateThickness` |
| `substrateLength` | `substrateLength`, left out when Durst gives 10⁷ (roll length unknown) |
| `errorCode` | `errorNr` |
| `errorSeverity` `ERROR` | `state` `Error`; none for `Done` or `Stopped`, even with an `errorNr` |
| consumption: substrate, in square metres | `area` × `substrateWidth` / `width`: the printed area across the roll's full width |
| consumption: one line per ink, in litres | `inkConsumption`, named from the printer's ink configuration |
| `operationData` `/dpi/horizontal`, `/dpi/vertical` | resolution |
| `operationData` `/mode`, `/passes`, `/direction`, `/colorPolicy`, `/saveInkMethod`, `/speedMode` | `printMode`, `printPasses`, `printDirection`, `colorPolicy`, `saveInkMethod`, `speedMode`; Durst's `-` (none) is left out |
| `operationData` `/custom/durst/…` | state, category, speed, curing, head-media distance |
| `groupingKeys` | `jobId`, `printJobId`, `externalId`, `durstWorkflowProductionJobId`, printer system number |
| `metadata.durst` | printer and job identifiers, state, category, modified |

Durst reports a failed or stopped job with an `area` of 0, no ink, and its
*planned* `width` and `length`. Such a report has no printed size and no
substrate consumption: what it used is not known. `substrateSqm` is the
roll's nominal area, not the job's, and is not used.

`capabilityCode` is `PRINT_WIDE_FORMAT` unless the customer mapper says
otherwise. A missing value is left out; a negative or non-numeric amount
fails that job.

## Status

| Durst `runningMode` (any case) | Status | Phase |
| --- | --- | --- |
| printing | `RUNNING` | `RUNNING` |
| idle | `IDLE` | `IDLE` |
| setup | `SETUP` | `SETUP` |
| breakdown | `ERROR` | `STOPPED` |
| online | `READY` | `IDLE` |
| offline, disconnected | `DOWN` | `UNKNOWN` |
| installation | `MAINTENANCE` | `MAINTENANCE` |
| missing_data | `UNKNOWN` | `UNKNOWN` |
| anything else | `CUSTOM`, with the mode as `customStatus` | `UNKNOWN` |

Events carry `runningSubMode` and `details` as metadata, and the source
`DURST_ANALYTICS`. A printer's first run starts its status from that moment;
earlier status is backfilled with `sync_status`. An event Durst delivers more
than `status_lag_minutes` late is missed.

`sync_status` reads one printer's events for whole UTC days, up to the
printer's status position, after which the scheduled sync sends everything.
It merges them with the events Cococo already has, in time order: an event
Cococo has (the same millisecond) is skipped, and one that repeats the status
in force is folded into it, as the platform does for the current status. So
it is safe to run again, and over history already recorded. It reads a page
of 100 events at a time, within the run's `requests_per_minute`; when it stops
early the result has `next_after`, and running it again with the same dates
and printer and `after` set to that carries on from that page. The result's
counts add `folded`; `skipped` counts events already recorded.

## Installing

The module creates the integration and its definition; it has no inputs.
Each instance brings its own Durst Analytics endpoint: create a device with
an `HTTP` outbound protocol whose `url` is the Durst Analytics base URL,
without `/api/v1` (Durst documents only its dev host,
`https://api.analyticsdev.durst-group.com`), and `authMode = "NONE"`, since
the integration adds the API key itself. Bind it as `durst` on the instance.

Outputs: `integration_id`, `definition_id`.

Instance configuration:

| Key | Default | Purpose |
| --- | --- | --- |
| `api_key` | — | Durst Analytics API key; a secret, set on the instance |
| `schedule_sync` | false | turns the timer on |
| `create_work_centers` | false | the timer creates a work centre for a printer that has none |
| `sync_status` | true | records status on printers' work centres |
| `requests_per_minute` | 30 | most Durst requests a run makes (1–60); runs are a minute apart, and Actions get the same cap |
| `start_from` | — | first day a printer's jobs are read from; unset means 24 hours before its first run |
| `overlap_minutes` | 30 | minutes of jobs read again each run |
| `status_lag_minutes` | 20 | status is read up to this many minutes ago |

The API key is never logged. Run `discover_printers` and `preview_jobs`
before turning `schedule_sync` on.

The integration needs `job:list`, `job:read`, `operation:list`,
`operation:read`, `productionReport:write`, `workCenter:read`,
`workCenter:list` and `workCenter:write`.

## Customer mapper

Optionally bind a Script as `customer_mapper`. It returns a table of hooks.
Each receives the default as its last argument:

| Hook | Returns | Default |
| --- | --- | --- |
| `include_job(job, printer, default)` | boolean | the job has an end time |
| `job_number(job, printer, default)` | nonblank string | `externalId` |
| `run_kind(job, printer, default)` | `PRODUCTION`, `SETUP`, `PROOF`, `CALIBRATION` or `TEST` | from `category` |
| `select_operation(job, operations, default)` | an operation ID, or `false` for none | the only operation on the printer's work centre |
| `capability_code(job, printer, default)` | capability code | `PRINT_WIDE_FORMAT` |
| `work_center_name(printer, default)` | nonblank string | `systemName`, else `systemNumber` |
| `map_report(job, printer, default)` | a replacement report input | the report above |
| `map_status(event, printer, default)` | a replacement status input, or `false` to leave the event out | the status above |

`job`, `event` and `printer` are Durst API records as received. A missing
hook, or one that returns nil, keeps the default. A wrong return type, or a
bound script that fails to load, stops the run.
`examples/customer-mapper.lua` is a starting point that changes nothing.

## CLI

The module bundles a `durst` CLI plugin (`plugins/durst/`) that runs the
Actions through the platform's `runIntegrationAction`. Approve it once per
checkout after reviewing it: `cococo plugin approve durst`.

```sh
cococo durst instances                       # Durst Analytics instances here
cococo durst status                          # the selected instance
cococo durst discover-printers [create]
cococo durst preview-jobs FROM_DATE TO_DATE [PRINTER [after=CURSOR]]
cococo durst sync-jobs FROM_DATE TO_DATE [PRINTER [after=CURSOR]]
cococo durst sync-status FROM_DATE TO_DATE PRINTER [after=CURSOR]
cococo durst dump-printers [AFTER_CURSOR]    # raw GET /api/v1/printers page
cococo durst dump-endpoint ENDPOINT [PRINTER] [from=ISO to=ISO after=… limit=N] [--meta]
cococo durst run ACTION [JSON_OBJECT]        # any Action, raw input
```

Each command takes an optional `igi_...` instance ID first; without one it
uses the only Durst Analytics instance and refuses when there are several.
Actions run only on an `ACTIVE` instance. Dates are validated before
anything is sent. The Action's result is printed as JSON; the command then
fails if the run stopped early or any job failed, so it is usable in scripts.

The CLI user needs `integrationInstance:list`, `integrationInstance:read`
and `integrationInstance:write`. `sync-jobs` and `discover-printers create`
write to the platform immediately; use `preview-jobs` first.

### Capturing one printer's data

`scripts/capture-printer.sh PRINTER_ID FROM TO [OUT_DIR]` reads every Durst
endpoint for one printer over one range through `dump_endpoint`, and writes
each body as Durst sent it to `OUT_DIR` (default `tmp/durst/<printer>`), with
`requests.jsonl` recording each request's status and rate-limit headers. The
API key is often shared with the customer's own use, so requests are spaced (`SPACING`, default 2s),
pages are capped (`MAX_PAGES`, default 5 per endpoint), it waits when Durst's
window runs low, and it stops at the first 429. A rerun skips endpoints
already captured completely.

Large bodies are never re-encoded inside the plugin: past roughly 100 KB that
exceeds the plugin runtime's table work budget (`instructionLimitExceeded`).
`dump-endpoint` prints the body as sent; `--meta` puts one JSON line of status
and rate-limit headers before it. Use it, not `run dump_endpoint`, for big pages.

## Evidence

The mappings follow Durst's Analytics API contract (v1.2.0-beta.1), which is
not included here; request it from Durst. The status
modes beyond Durst's documented four come from what printers sent to an
earlier, unreleased integration. The mappings have not yet been checked
against live responses; do that before enabling `schedule_sync`.

## License

[Business Source License 1.1](LICENSE); each version becomes Apache 2.0 four
years after its release.

## Checks

```sh
cococo test --environment prod .
cococo check --environment prod --offline .
python3 scripts/check-plugin.py
```

Tests mock HTTP, GraphQL and the store and contact neither Durst nor a
deployment. The offline check skips the remote `integration-source`
validator.
