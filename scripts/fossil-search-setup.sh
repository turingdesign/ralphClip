#!/usr/bin/env bash
# fossil-search-setup.sh — turn on Fossil's built-in full-text search.
#
# Fossil ships full-text search over check-in comments, documents (committed
# files — which includes artifacts/), tickets and wiki, but it is DISABLED by
# default. This enables and indexes it. Idempotent; run from the repo root.
set -euo pipefail

command -v fossil >/dev/null || { echo "fossil not found"; exit 1; }
fossil status >/dev/null 2>&1 || { echo "not inside a Fossil checkout — cd to the company repo"; exit 1; }

# Search domains:  c=check-in comments  d=documents(committed files)  t=tickets  w=wiki
fossil fts-config enable cdtw
fossil fts-config index on
fossil fts-config reindex

echo
echo "Fossil full-text search is on (check-ins, documents, tickets, wiki) and indexed."
echo "Index size / status:"
fossil fts-config            # prints current settings + index space used
echo
echo "Search from the CLI:   fossil search <terms>"
echo "Search in the browser: fossil ui   ->  the search box / /search page"
echo "(If 'enable'/'index' subcommands differ on your build, run: fossil help fts-config)"
