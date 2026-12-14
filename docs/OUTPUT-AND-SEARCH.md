# Agent Output & Search

"Agent output" is three different things. This is where each lands and how to
search it.

## The three streams

| Stream | What | Where it lives | Searchable? |
|--------|------|----------------|-------------|
| **Work product** | files the agent wrote/edited | returns via the `/work` bind mount; `orchestrate.rex` runs gates and **git-commits** it to the project tree | via git / Fossil history |
| **Cost** | $ + tokens per run | parsed from stdout into the **budget ledger** (company → project → agent caps) | as numbers, not text |
| **Run record** | the agent's actual output + metadata | `artifacts/<project>/ticket-<id>/<ts>-<agent>.md`, written by `scripts/output-recorder.rex`, committed to Fossil | **yes — Fossil full-text + the index** |

The third stream is the one this adds. Before, only a one-line audit entry hit
the GovernanceLog wiki; the full output had no structured, searchable home.

## Structure

```
artifacts/
  INDEX.md                               # one row per run (recorded|ticket|project|agent|status|cost|path)
  paddockapp/
    ticket-42/
      20260619-103102-engineer-php.md    # front-matter metadata + full output
```

Each record is YAML front-matter then the body:

```
---
ticket: 42
project: paddockapp
agent: engineer-php
runtime: mistral
model: mistral-large
profile: standard
status: success            # success | failed | incomplete
cost_usd: 0.0123
tokens_in: 1200
tokens_out: 3400
duration_ms: 18450
recorded: 2026-06-19T10:31:02
sandbox: "image=ralphclip-agent:mistral profile=standard net=egress-standard ..."
---

# engineer-php on ticket #42 — success

<the agent's full output>
```

## Wiring it in

In `orchestrate.rex`, right after a dispatch returns its result (and you've run
gates / know the ticket + agent), add two lines:

```rexx
::REQUIRES 'scripts/output-recorder.rex'
/* ... after dispatch ... */
call recordRunOutput result, ticketId, agentName, project, -
                     runtime, model, profile, sandboxManifest, 0
```

The trailing `0` lets your **existing** post-gate `fossil commit` sweep the new
artifact in (no extra commit per run). Pass `1` if you want the recorder to
commit immediately (e.g. when running things by hand).

## Is there a searchable index in Fossil?

Yes — Fossil has built-in full-text search over **check-in comments, documents
(committed files), tickets, and wiki** — but it is **disabled by default**.
Enable + index it once:

```
./scripts/fossil-search-setup.sh      # fossil fts-config enable cdtw / index on / reindex
```

After that, three things are searchable together:

- **tickets** — the job/spec text (the intake loader writes these);
- **wiki** — the GovernanceLog audit stream;
- **documents** — the committed run artifacts under `artifacts/` (full output).

## Searching

```
./scripts/search-output.sh "csv export"     # fossil FTS + a grep over artifacts/
./scripts/search-output.sh --index           # just print artifacts/INDEX.md
fossil search "csv export"                    # raw Fossil CLI
fossil ui                                     # browser: the search box / timeline
```

The wrapper queries Fossil FTS first, then greps `artifacts/` directly so it
still works if the index hasn't been enabled yet.

## Why files-in-Fossil rather than only a wiki dump

Committing each run as a file gives three things a wiki append can't: a stable
path per run, normal `diff`/history/annotate on the record, and coverage by
Fossil's "Documents" search — while staying inside the same repo the rest of
the company state lives in. The lightweight `INDEX.md` stays greppable even with
no database query at all.
