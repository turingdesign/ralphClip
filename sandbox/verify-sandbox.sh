#!/usr/bin/env bash
# verify-sandbox.sh — prove the sandbox actually isolates, before you trust it.
#
# Runs containers with the SAME security flags as sandbox/sandbox-run.sh and
# checks five invariants:
#   1. /work scoping holds        (only the mounted dir is visible/writable)
#   2. company.fossil unreachable (host files outside /work are invisible)
#   3. allowlist blocks a non-listed domain (standard profile)
#   4. research proxy logs a destination (egress audit trail works)
#   5. timeout kills a hung run   (the kill switch fires)
# Plus cheap bonus checks: read-only rootfs, dropped caps, no-net = no egress.
#
# Prereqs: ./setup-sandbox.sh has been run (images built, proxies up).
# Safe & self-contained: makes only throwaway dirs under a temp workspace.
set -uo pipefail

IMAGE="${RC_TEST_IMAGE:-ralphclip-agent:base}"
LOG_ROOT="${RALPHCLIP_LOGS:-$HOME/.ralphclip/logs}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/rc-verify.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0; skip=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
no()   { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
skp()  { printf '  \033[33mSKIP\033[0m %s\n' "$1"; skip=$((skip+1)); }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

# Security flags mirrored from sandbox-run.sh. $1=workdir, rest=podman extras,
# then "--" then the /bin/sh -c command. Network is added by the caller.
secured() {
  local work=$1; shift
  local extra=(); while [[ $# -gt 0 && $1 != "--" ]]; do extra+=("$1"); shift; done
  shift  # drop the --
  podman run --rm \
    --userns keep-id --read-only \
    --tmpfs /tmp:rw,size=64m --tmpfs /home/agent:rw,size=32m,mode=0700 \
    --env HOME=/home/agent \
    --volume "${work}:/work:rw" \
    --memory 512m --cpus 1 --pids-limit 128 \
    --cap-drop ALL --security-opt no-new-privileges \
    --workdir /work \
    "${extra[@]}" \
    --entrypoint /bin/sh "$IMAGE" -c "$1"
}

# ---------------------------------------------------------------------------
hdr "Preflight"
command -v podman >/dev/null || { echo "podman not found"; exit 2; }
if ! podman image exists "$IMAGE"; then
  echo "image '$IMAGE' missing — run ./setup-sandbox.sh first"; exit 2
fi
echo "image: $IMAGE"
have_standard=0; podman container exists egress-proxy-standard 2>/dev/null && have_standard=1
have_research=0; podman container exists egress-proxy-research 2>/dev/null && have_research=1

# Build a scoped workspace + a 'secret' host file OUTSIDE it (stand-in for company.fossil)
WORK="$TMP/work"; mkdir -p "$WORK"
echo "visible-to-agent" > "$WORK/inside.txt"
mkdir -p "$TMP/host"; echo "TOP SECRET LEDGER" > "$TMP/host/company.fossil"

# ===========================================================================
hdr "1. /work scoping"
out="$(secured "$WORK" -- 'cat /work/inside.txt 2>/dev/null')"
[[ $out == "visible-to-agent" ]] && ok "agent can read its scoped /work file" \
                                 || no "agent could NOT read /work file (got: '$out')"

# the host dir holding company.fossil was never mounted -> must be invisible
out="$(secured "$WORK" -- 'ls /work; echo ---; cat '"$TMP"'/host/company.fossil 2>&1')"
if grep -q 'inside.txt' <<<"$out" && ! grep -q 'TOP SECRET' <<<"$out"; then
  ok "host paths outside /work are not visible"
else
  no "host path leaked into container: $out"
fi

# ===========================================================================
hdr "2. company.fossil unreachable"
# Even by absolute host path, the file must not exist inside the container.
rc=0; secured "$WORK" -- 'test -e '"$TMP"'/host/company.fossil' >/dev/null 2>&1 || rc=$?
[[ $rc -ne 0 ]] && ok "company.fossil absent inside the sandbox" \
                || no "company.fossil was reachable inside the sandbox"

# ===========================================================================
hdr "3. allowlist blocks a non-listed domain (standard profile)"
if [[ $have_standard -eq 1 ]]; then
  px="http://egress-proxy-standard:8888"
  # example.com is NOT in standard.allow -> proxy must refuse the CONNECT.
  rc=0
  secured "$WORK" --network egress-standard --env HTTPS_PROXY="$px" --env https_proxy="$px" -- \
    'curl -sS --max-time 12 -o /dev/null https://example.com/' >/dev/null 2>&1 || rc=$?
  [[ $rc -ne 0 ]] && ok "non-allowlisted https://example.com was blocked" \
                  || no "example.com was NOT blocked (allowlist not enforced)"
else
  skp "egress-proxy-standard not running (run setup-sandbox.sh)"
fi

# ===========================================================================
hdr "4. research proxy logs a destination"
if [[ $have_research -eq 1 ]]; then
  logf="$LOG_ROOT/egress-research/tinyproxy.log"
  px="http://egress-proxy-research:8888"
  marker="example.org"
  secured "$WORK" --network egress-research --env HTTPS_PROXY="$px" --env https_proxy="$px" -- \
    "curl -sS --max-time 12 -o /dev/null https://${marker}/ || true" >/dev/null 2>&1
  sleep 1
  if [[ -f $logf ]] && grep -q "$marker" "$logf"; then
    ok "egress to $marker was logged ($logf)"
  elif [[ -f $logf ]]; then
    no "request not found in research egress log (open web reached but unlogged?)"
  else
    skp "research log file not found at $logf"
  fi
else
  skp "egress-proxy-research not running (run setup-sandbox.sh)"
fi

# ===========================================================================
hdr "5. timeout kills a hung run"
start=$(date +%s)
rc=0
timeout -k 3 5 \
  podman run --rm --userns keep-id --read-only \
    --tmpfs /tmp:rw,size=16m --network none \
    --cap-drop ALL --security-opt no-new-privileges \
    --entrypoint /bin/sh "$IMAGE" -c 'sleep 600' >/dev/null 2>&1 || rc=$?
elapsed=$(( $(date +%s) - start ))
if [[ $rc -eq 124 && $elapsed -lt 30 ]]; then
  ok "hung run killed by timeout after ${elapsed}s (rc=124)"
else
  no "timeout behaviour off (rc=$rc, elapsed=${elapsed}s; expected rc=124, <30s)"
fi

# ===========================================================================
hdr "Bonus: defense-in-depth"
# read-only rootfs
out="$(secured "$WORK" -- 'touch /usr/pwned 2>&1 || echo BLOCKED')"
grep -q BLOCKED <<<"$out" && ok "rootfs is read-only (write to /usr blocked)" \
                          || no "rootfs writable! ($out)"
# /work is writable
out="$(secured "$WORK" -- 'touch /work/.probe && echo WROTE')"
grep -q WROTE <<<"$out" && ok "/work is writable" || no "/work not writable ($out)"
# no-network = no egress
rc=0
secured "$WORK" --network none -- 'curl -sS --max-time 8 https://example.com' >/dev/null 2>&1 || rc=$?
[[ $rc -ne 0 ]] && ok "no-network profile has no egress" \
                || no "no-network container reached the internet"

# ---------------------------------------------------------------------------
hdr "Local LLM lane (only when provisioned via ./setup-local-llm.sh)"
if podman network exists egress-local 2>/dev/null && podman container exists rc-ollama 2>/dev/null; then
  if secured "$WORK" --network egress-local -- \
       "curl -s -m 5 http://rc-ollama:11434/api/version" >/dev/null 2>&1; then
    ok "local lane: agent reaches rc-ollama"
  else
    no "local lane: agent cannot reach rc-ollama:11434"
  fi
  if secured "$WORK" --network egress-local -- \
       "curl -s -m 5 https://example.com" >/dev/null 2>&1; then
    no "local lane: agent reached the INTERNET (egress-local must be --internal)"
  else
    ok "local lane: no internet route (fully offline dispatch)"
  fi
else
  skp "local lane not provisioned"
fi

# ===========================================================================
hdr "Result"
printf 'PASS=%d  FAIL=%d  SKIP=%d\n' "$pass" "$fail" "$skip"
[[ $fail -eq 0 ]] || { echo "One or more isolation checks FAILED — do not trust the sandbox yet."; exit 1; }
echo "All isolation invariants held."
