# Charter Intake: From a Wiki Page to a Working Project

The wiki is the front door. You author a **charter** as a Fossil wiki page,
attach the relevant files to it, state clear goals, and declare what kind of
project it is. A deterministic agent — `scripts/charter-intake.rex` — picks
it up, validates it, waits for your explicit approval, then provisions the
whole project: working directory, files, context pages, goal pages, a fresh
team of agents, and the seed tickets the planner decomposes. From there,
normal orchestration (waves, gates, budgets) works through it.

No LLM ever interprets your charter. The format below is rigid on purpose;
the parser is the contract, and intake itself is an auditable Fossil commit.

---

## 1. Author the charter

Create a wiki page named **`Intake/<code>`** (the page name must match the
`code:` field). From `fossil ui` → Wiki, or from the shell:

```bash
cd ~/my-company/workspace
$EDITOR /tmp/charter.md
fossil wiki create "Intake/paddockapp" < /tmp/charter.md
```

### Format

Header lines first (`key: value`), then sections:

```
code: paddockapp
type: coding
budget: 60.00
client: Paddock Pty
status: draft

== goal: Booking API v1 ==
REST API for paddock bookings.
- CRUD endpoints for bookings
- API-key auth
- pytest suite green, ruff clean

== goal: Admin report ==
Weekly bookings summary as CSV.
- results reproducible from raw data

== context ==
Stack: Python 3.12, FastAPI, SQLite.
Conventions: type hints everywhere; small modules.
The attached booking-spec.md is the authoritative spec.
```

| Field | Required | Meaning |
|-------|----------|---------|
| `code:` | yes | lowercase letters/digits/hyphens; becomes the project code, working_dir name, and agent-name prefix |
| `type:` | yes | `coding` \| `content` \| `data` \| `external` — selects the team template (§4) |
| `budget:` | yes | project cap in USD; also drives the per-agent split |
| `status:` | yes | the lifecycle switch (§3) |
| `client:` | no | recorded in the project block |
| `== goal: <title> ==` | ≥1 | one section per goal; the body is the success criteria and becomes both the `Goals/<CODE>-Gn` wiki page and the seed ticket's description |
| `== context ==` | no | becomes the project's `context_wiki` page — injected into every prompt, so keep it short |

### Attach the relevant files

Attach anything agents will need — specs, datasets, brand guides, legacy
code archives — **to the charter page itself**:

```bash
fossil attachment add "Intake/paddockapp" ~/Downloads/booking-spec.md
fossil attachment add "Intake/paddockapp" ~/Downloads/2025-bookings.csv
```

(or the attach link on the page in `fossil ui`). On provisioning, every live
attachment is exported into `working_dir/docs/` and committed to the project
git repo — which is the one channel sandboxed agents can actually see
(PROJECT-GUIDE.md, channel 1). The context page gets an automatic inventory
of them. Re-attaching a filename supersedes the old version; the latest wins.

---

## 2. Run the intake agent

```bash
cd ~/my-company/workspace
rexx $RALPHCLIP_HOME/scripts/charter-intake.rex --dry-run   # rehearse first
rexx $RALPHCLIP_HOME/scripts/charter-intake.rex
```

Run it manually, or on a schedule (it is idempotent — pages not in `ready`
or `approved` state are only listed, never touched):

```
*/10 * * * * cd ~/my-company/workspace && rexx $RALPHCLIP_HOME/scripts/charter-intake.rex >> runs/intake.log 2>&1
```

It can also run as a company agent (`runtime = "rexx"`, trusted host-side,
never sandboxed — same posture as batch-loader).

---

## 3. Lifecycle and the approval gate

The `status:` line on the charter is the state machine; **you** move it
across the human gates, the agent moves it across the automatic ones:

```
 draft ──(you)──► ready ──(intake: validate)──► awaiting-approval
                    ▲                                   │
                    │                                (YOU edit
                 (you fix)                        status: approved)
                    │                                   │
                  error ◄──(intake: any failure)── approved
                                                        │
                                            (intake: provision)
                                                        ▼
                                                     active
```

- **ready → awaiting-approval**: the agent validates and writes an
  `== intake report ==` section onto the page — the full provisioning plan
  (working_dir, attachments found, team, budget split, tickets). Nothing
  outside the page has been created yet.
- **awaiting-approval → approved**: *the human gate.* Read the plan on the
  page; if you accept it, edit the status line to `status: approved`. To
  revise instead, edit the content and set `status: ready` again.
- **approved → active**: the agent provisions everything (§5) and records
  what it did in the report section.
- **anything → error**: validation or provisioning failed; the report says
  exactly why. Fix and set `ready` (or `approved` to retry provisioning).

### The approval dashboard

Every run regenerates the wiki page **`Intake/Dashboard`**: one table row
per charter with its code, type, status, and the next action — rows needing
a human are marked. Bookmark it in `fossil ui`; it is the single place to
see what's waiting on you. It is generated output — edit the charter pages,
never the dashboard.

---

## 4. Type → team template

`type:` selects a bundle under `templates/teams/<type>/`. Provisioning
instantiates **fresh, per-project agents** — `{{CODE}}` becomes your code,
and `{{BUDGET:frac}}` becomes that fraction of the charter budget — so each
project gets its own scoped agents, budgets, and (recommended) its own
scoped key files `~/.ralphclip/secrets/<code>-<agent>.env`.

| type | planner | workers | gates (script stubs) | notes |
|------|---------|---------|----------------------|-------|
| `coding` | `<code>-planner` (claude) | `<code>-engineer` (mistral, gemini fallback) | `<code>-linter`, `<code>-test-runner` | stubs pass trivially until you wire real lint/test commands — do that early |
| `content` | `<code>-planner` (**fugu**, advisory) | `<code>-researcher` (gemini, open-web logged), `<code>-writer` (trinity-mini) | `<code>-word-counter` | fugu budget caveat below |
| `data` | `<code>-planner` (**fugu**, advisory) | `<code>-analyst` (claude) | `<code>-verifier` | analyst can use the derived Python image (see template comment) |
| `external` | **none — deliberately** | `<code>-operator` (script) | reconcile + watchdog | printfarm pattern; see below |

Budget split: planner 15–20%, workers 50–55%, gates $0; the remainder is
unallocated headroom under the project cap. Edit the generated TOMLs freely
afterwards — they're yours.

**Fugu planners** (content/data) run in an advisory lane: they only produce
story tickets, which gates and humans then check. Two cautions from
docs/RUNTIME-FUGU.md apply: tracked spend **undercounts** (orchestration
tokens), so the template caps are conservative; and Fugu is unavailable in
the EU/EEA/UK/Switzerland — swap the template's runtime to `claude` there.

**External projects get no LLM planner at all.** Each goal becomes a task
ticket seeded **awaiting-approval** (regardless of your governance list),
assigned to a deterministic operator whose dispatch stub **fails closed** —
it refuses to actuate until you wire the real command through the actuation
guard, and its reconcile stub answers `PENDING` until you teach it to read
the device's real state. Irreversible actions get a human gate per ticket
plus the exclusive-resource and watchdog machinery from the printfarm
example. This is deliberate friction; keep it.

---

## 5. What provisioning creates (on `approved`)

1. `working_dir` at `<projects_root>/<code>` + `git init` (satisfies the
   version-control gate). `projects_root` defaults to `~/projects`;
   override in company.toml:
   ```toml
   [intake]
   projects_root = "/srv/projects"
   ```
2. All live charter attachments → `working_dir/docs/`, committed to git.
3. Wiki: `Projects/<code>/Context` (from your `== context ==` section +
   attachment inventory) and `Goals/<CODE>-G1…Gn` (from your goal sections).
4. `[projects.<code>]` appended to company.toml (budget, working_dir,
   context_wiki, goals).
5. The team: `agents/<code>-*.toml`, `scripts/<code>-*.sh` stubs, and any
   missing skills copied into `skills/`.
6. Seed tickets: one **epic per goal** → `<code>-planner` (coding /
   content / data; held `awaiting-approval` if `epic` is in your
   `require_approval` list), or one **task per goal, always
   awaiting-approval** → `<code>-operator` (external).
7. A Fossil commit of the workspace changes — the intake itself is on the
   timeline.

Then the normal machinery takes over: the planner decomposes each epic into
`## Story:` tickets assigned to the team (the roster is in its `context`),
waves schedule them, stub gates run after each worker (wire them for real!),
budgets cap everything, and progress is where it always is — tickets,
GovernanceLog, and the dashboard.

**Your checklist right after `active`:**

```bash
# scoped keys for the new agents (or rely on provider env vars):
cp $RALPHCLIP_HOME/sandbox/secrets/researcher.env.example \
   ~/.ralphclip/secrets/<code>-planner.env   # etc.; chmod 600, edit
rexx $RALPHCLIP_HOME/orchestrate.rex --preflight
rexx $RALPHCLIP_HOME/orchestrate.rex --dry-run
# wire the real gate scripts (scripts/<code>-*.sh) before trusting results
```

---

## 6. Limits and honest caveats

- The intake ooRexx follows the same verified-by-reading rule as the rest
  of the toolchain: the Fossil mechanics it shells out to (wiki round-trips,
  attachment enumeration via the `attachment` table, binary-safe export via
  `fossil artifact <hash> <file>`) were **verified live on fossil 2.23**,
  but the rexx itself has not been executed — first run on a throwaway
  company, `--dry-run` first.
- Provisioning is not transactional. A mid-provision failure leaves the
  page in `error` with the cause; already-created artifacts (working_dir,
  wiki pages) are harmless to re-run over, except a partially-appended
  company.toml block, which validation will then flag as "already exists" —
  remove the block and re-approve.
- Charter parsing is strict: unknown sections and unparseable header lines
  are errors, not warnings. That's the price of keeping an LLM out of the
  intake path.
- One charter = one project. For streams of individual tasks into an
  existing project, use `scripts/batch-loader.rex` instead.
