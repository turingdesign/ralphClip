# Applying the v2.2.1 runtime-verification fixes via the GitHub web UI

This package contains the 20 content-changed files from the audit, already
in their correct repo-relative paths, plus this README and a SHA256SUMS
manifest for post-merge verification.

## What's in here

All fixes from AUDIT-2.2.0.md (defects D1-D18), as complete replacement
files. The web UI replaces files wholesale, so there is nothing to merge
by hand — these files are the patched versions, byte-identical to the
tree that passed the live printfarm lifecycle tests and the 50/50 unit
suite.

## Steps

1. Extract this zip locally. You should see the tree:
   adapters.rex, add-agent.rex, add-project.rex, review.rex,
   orchestrate.rex, bin/, lib/, examples/printfarm/..., tests/

2. On github.com/turingdesign/ralphClip, press `.` nothing — just use:
   **Add file -> Upload files**.

3. Drag the *contents* of the extracted folder (the top-level items:
   the .rex files plus the bin/, lib/, examples/, tests/ folders) into
   the upload area — NOT the wrapper folder itself, or everything will
   nest one level too deep. GitHub preserves the relative paths of a
   dragged folder tree.

   Do NOT upload README-APPLY.md or SHA256SUMS — they are tooling for
   you, not repo content.

4. Choose **Create a new branch** (e.g. `runtime-verification-2.2.1`)
   and open a pull request. Review the diff against AUDIT-2.2.0.md,
   then merge.

## Verify after merge (your usual byte-identity check)

```bash
git clone --depth 1 https://github.com/turingdesign/ralphClip.git /tmp/rcverify
cd /tmp/rcverify
sha256sum -c /path/to/SHA256SUMS    # expect: 20 x OK
rexx tests/test-unit.rex            # expect: 50 passed, 0 failed
```

## Known limitation of this route: file modes

The web UI cannot set executable bits — uploads land as mode 100644
(this is exactly how the modes got lost in 2.2.0). So the chmod portion
of the patch (D17) CANNOT be applied this way. This is functionally
harmless after this merge because:

  - the orchestrator and wrapper are invoked via `bash`/`rexx` prefixes
  - dispatch-print.sh and notify.sh now call the actuation guard via
    `bash "$GUARD"` (part of these fixes)

so nothing executes a script directly anymore. To make the modes
correct in git anyway, run this from any machine with a git checkout
and push access (one commit, no content changes):

```bash
git clone https://github.com/turingdesign/ralphClip.git && cd ralphClip
git ls-files '*.sh' | while read f; do git update-index --chmod=+x "$f"; done
git commit -m "chore: restore executable bits on shell scripts (D17)"
git push
```

## Not included (deliberately)

- Mode-only changes to 9 further scripts (see above — same D17 commit).
- CHANGELOG / docs caveat updates ("not yet runtime-verified" removal):
  better done as your own short commit once you've reviewed the audit.
