# Version Control: where output is versioned, and what if it isn't

## The split

RalphClip uses **two** version-control systems on purpose:

- **Project code → git**, in each project's working directory. This is what an
  agent edits, and what `orchestrate.rex` commits after gates. Rollback
  (Governance Layer 6) and the scope auditor's revert (Layer 4) both rely on
  git history/diffs here.
- **Company / orchestration state → Fossil** (`company.fossil`): tickets, wiki
  (GovernanceLog), config, and the run records under `artifacts/`.

## "Output goes to git." What if git isn't set up?

If a project working dir is not a git repo — or git isn't installed, or commit
identity is unset — then:

- **Files are not lost.** The work product is on disk in the working dir (it came
  back through the `/work` bind mount), and the **run record** is written to
  Fossil by `scripts/output-recorder.rex`, which doesn't touch git. So the
  transcript, cost, and metadata are still captured and searchable.
- **But the rollback safety net silently disappears.** No commit means no
  versioning, no `git revert` on a bad run, and no diff for the scope auditor to
  act on. Two of the seven governance layers become no-ops, and an agent can
  make destructive edits with nothing to revert to. That is fail-**open** — the
  opposite of what the rails are supposed to do.

## The fix: make version control a precondition of dispatch

Treat "this dir is versioned" as a gate, exactly like budget and approval gates.
Before dispatching a code agent into a working dir, run:

```bash
scripts/ensure-git.sh <workdir>            # bootstrap if needed (init + identity + first commit)
scripts/ensure-git.sh <workdir> --require  # verify only; fail if not a repo (no auto-init)
```

It guarantees the dir is a git repo with a commit identity and an initial commit
(so revert/diff have a base), writes a starter `.gitignore`, and is idempotent.
It returns non-zero if it cannot make the dir dispatch-ready.

Wire it into `orchestrate.rex` right before dispatch:

```rexx
ADDRESS SYSTEM 'scripts/ensure-git.sh "' || workingDir || '"'
IF RC \= 0 THEN DO
  /* fail-closed: do not run an agent whose output can't be versioned */
  CALL markTicketBlocked ticketId, 'working dir is not under version control'
  ITERATE            /* skip this ticket; move on */
END
```

Use `--require` instead if you'd rather never auto-create repos and force
explicit project setup.

Identity for bootstrap commits is overridable:
`RALPHCLIP_GIT_NAME` / `RALPHCLIP_GIT_EMAIL`.

## If a project genuinely can't use git

Two clean options instead of running blind:

1. **Put the working dir inside the Fossil checkout** so Fossil versions the code
   too — single source of truth, at the cost of mixing project code into
   `company.fossil`.
2. **Explicitly accept no rollback** for that project — but make it a logged,
   deliberate choice (e.g. an `allow_unversioned` flag in the agent TOML that the
   orchestrator records to GovernanceLog), never a silent default.

The point is the same either way: an agent should never write into a directory
whose changes can't be undone *without someone having decided that on purpose*.
