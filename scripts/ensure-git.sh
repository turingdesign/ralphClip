#!/usr/bin/env bash
# ensure-git.sh — make a project working directory safe to dispatch into.
#
# RalphClip versions project CODE with git in the working dir (Fossil holds the
# company/orchestration state). If the dir is not a git repo — or git is missing
# or commit identity is unset — then the orchestrator's commit/rollback/scope-
# diff controls silently become no-ops. This script closes that hole: it either
# leaves the dir in a known-good versioned state, or fails loudly so the
# orchestrator can refuse to dispatch (fail-closed).
#
# Usage:
#   ensure-git.sh <workdir>            # bootstrap if needed (init + identity + initial commit)
#   ensure-git.sh <workdir> --require  # do NOT init; just verify, fail if not ready
#
# Identity for bootstrap commits can be overridden with:
#   RALPHCLIP_GIT_NAME   (default "RalphClip")
#   RALPHCLIP_GIT_EMAIL  (default "ralphclip@localhost")
#
# Exit: 0 ready · 10 git not installed · 11 workdir missing ·
#       12 not a repo and --require set · 13 could not establish commits/identity
set -uo pipefail

DIR="${1:-}"
MODE="${2:-}"
[[ -n "$DIR" ]] || { echo "usage: ensure-git.sh <workdir> [--require]" >&2; exit 11; }

command -v git >/dev/null || { echo "ensure-git: git is not installed" >&2; exit 10; }
[[ -d "$DIR" ]] || { echo "ensure-git: workdir '$DIR' does not exist" >&2; exit 11; }

GIT="git -C $DIR"
NAME="${RALPHCLIP_GIT_NAME:-RalphClip}"
EMAIL="${RALPHCLIP_GIT_EMAIL:-ralphclip@localhost}"

is_repo() { $GIT rev-parse --is-inside-work-tree >/dev/null 2>&1; }
has_head() { $GIT rev-parse --verify -q HEAD >/dev/null 2>&1; }
has_identity() { [[ -n "$($GIT config user.email 2>/dev/null)" ]]; }

# 1) repo?
if ! is_repo; then
  if [[ "$MODE" == "--require" ]]; then
    echo "ensure-git: '$DIR' is not a git repo (refusing to dispatch; --require set)" >&2
    exit 12
  fi
  # default branch 'main' where supported, else fall back
  $GIT init -q -b main 2>/dev/null || $GIT init -q
  echo "ensure-git: initialized git repo in '$DIR'"
fi

# 2) commit identity (set locally only if nothing usable is configured)
if ! has_identity; then
  $GIT config user.name  "$NAME"
  $GIT config user.email "$EMAIL"
  echo "ensure-git: set local commit identity ($NAME <$EMAIL>)"
fi

# 3) starter .gitignore (only if absent)
if [[ ! -e "$DIR/.gitignore" ]]; then
  cat > "$DIR/.gitignore" <<'EOF'
# RalphClip starter ignore — tune per project
node_modules/
__pycache__/
*.log
.env
.DS_Store
EOF
  echo "ensure-git: wrote starter .gitignore"
fi

# 4) ensure an initial commit exists so revert/diff have a base
if ! has_head; then
  $GIT add -A
  if ! $GIT commit -q -m "RalphClip: initialize project version control"; then
    $GIT commit -q --allow-empty -m "RalphClip: initialize project version control" \
      || { echo "ensure-git: could not create initial commit" >&2; exit 13; }
  fi
  echo "ensure-git: created initial commit"
fi

# final verification — never return success unless the dir is truly dispatch-ready
if is_repo && has_head && has_identity; then
  echo "ensure-git: OK — '$DIR' is versioned (rollback + scope-diff available)"
  exit 0
fi
echo "ensure-git: '$DIR' is still not dispatch-ready" >&2
exit 13
