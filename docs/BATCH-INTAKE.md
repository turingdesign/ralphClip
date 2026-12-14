# Batch Job Intake

`scripts/batch-loader.rex` turns a **drop file** of job lines into **Fossil
tickets**, so you can queue a whole batch of work at once and let the
orchestrator dispatch it on its next loop. Tickets are how RalphClip represents
pipeline work (an `open` ticket is dispatchable; `awaiting-approval` is held for
a human — see `docs/safeguard-gap-analysis.md` and the governance model).

## File format

One job per line, pipe-delimited. Blank lines and `#` comments are ignored.

```
project | agent | type | priority | title | spec
```

| field | meaning | ticket field (default) |
|-------|---------|------------------------|
| `project`  | project name | `subsystem` |
| `agent`    | handling agent | `assignee` |
| `type`     | governance type/tag | `type` |
| `priority` | 1–5 (5 = highest), default 3 | `priority` |
| `title`    | short ticket title | `title` |
| `spec`     | task description/prompt; `@path` loads a file | `comment` |

Example (`intake/jobs.sample.txt`):

```
paddockapp | engineer-php  | code   | 3 | Add CSV export to results page | @specs/csv-export.md
ops        | deployer      | deploy | 5 | Ship v1.2 to staging           | Deploy main to staging and smoke test.
```

The default field names are constants at the top of `batch-loader.rex`
(`FIELD_PROJECT`, `FIELD_AGENT`, …). If your Fossil ticket schema uses different
fields, edit them there — one place.

## Governance: intake can't skip approval

Before creating each ticket the loader reads `company.toml`:

```toml
[governance]
require_approval = ["deploy", "client-facing", "delete"]
```

If a job's `type` is in `require_approval`, its ticket is created
`status=awaiting-approval` (a human must release it with
`fossil ticket change <id> status=open`). Everything else is created
`status=open`. So in the example above, the `deploy` job lands **held**, not
runnable. Batch intake therefore respects the same approval gate as everything
else — it's a faster way to *queue* work, not a way around the controls.

## Running it

It's a trusted, host-side `rexx` script (it writes `company.fossil`), so run it
**from the repo root**. Two patterns:

**A. On a schedule (recommended — decoupled from the loop).** A cron entry or
systemd timer drops tickets independently of the orchestrator:

```cron
*/5 * * * * cd /path/to/company && rexx scripts/batch-loader.rex >> ~/.ralphclip/logs/intake.log 2>&1
```

**B. As a recurring agent inside the loop.** Use `agents/batch-loader.toml.example`
(runtime `rexx`, `script = scripts/batch-loader.rex`) on a heartbeat ticket the
orchestrator keeps open, so intake runs each iteration. The rexx adapter runs it
as `cd "<working_dir>" && rexx "<script>"` with a 120s timeout — keep batches
reasonably sized so a run finishes inside that window.

Either way it is **never sandboxed**: it needs the company repo, and rexx/script
runtimes are trusted/local in RalphClip.

## Idempotency

After a file is processed it's moved to `intake/processed/<timestamp>-<name>`, so
re-running never double-creates tickets. Drop a new file (or re-add the same name)
to queue more.

## Dry run

Validate and preview without touching Fossil:

```
rexx scripts/batch-loader.rex --dry-run
```

It parses every line, applies the governance gate, and prints what each ticket
*would* be (`title -> status (agent@project, type, pri)`), reports skips for
malformed lines or missing `@spec` files, and changes nothing on disk.

## Exit codes

`0` success or nothing to do · `1` one or more jobs failed (others still created)
· `2` setup problem (not in a checkout, bad argument).

## Custom intake location

Default is `./intake` (a single file or a directory of `*.txt`). Override with
`--intake DIR` or the `RALPHCLIP_INTAKE_DIR` environment variable.
