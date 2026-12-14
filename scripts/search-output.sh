#!/usr/bin/env bash
# search-output.sh — find agent output by keyword.
#
# Primary:  Fossil full-text search (tickets, wiki, check-in comments, and the
#           committed run artifacts under artifacts/). Requires search to be
#           enabled once via ./scripts/fossil-search-setup.sh
# Fallback: a direct grep over artifacts/ (works even if FTS is off).
#
# Usage:  search-output.sh <terms...>
#         search-output.sh --index            # just show artifacts/INDEX.md
set -uo pipefail

if [[ "${1:-}" == "--index" ]]; then
  [[ -f artifacts/INDEX.md ]] && cat artifacts/INDEX.md || echo "no artifacts/INDEX.md yet"
  exit 0
fi

q="$*"
[[ -n "$q" ]] || { echo "usage: search-output.sh <terms>   (or --index)"; exit 2; }

if fossil status >/dev/null 2>&1; then
  echo "== fossil full-text search: $q =="
  fossil search $q || echo "(no fossil matches — is search enabled? run scripts/fossil-search-setup.sh)"
  echo
fi

echo "== artifacts/ file grep: $q =="
if command -v rg >/dev/null; then
  rg -n --no-heading -i "$q" artifacts/ 2>/dev/null || echo "(no file matches)"
else
  grep -rni "$q" artifacts/ 2>/dev/null || echo "(no file matches)"
fi
