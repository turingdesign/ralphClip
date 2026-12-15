#!/usr/bin/env bash
# sandbox-run.sh — run ONE LLM agent dispatch inside an ephemeral Podman container.
#
# Called by adapters.rex. Preserves the RalphClip adapter contract:
#   stdout   -> agent output (INCLUDING the cost marker / raw JSON); parsed by adapters.rex
#   stderr   -> sandbox diagnostics + audit manifest; never parsed
#   exit 0   -> ran clean   |   non-zero -> failed (FAIL-CLOSED, no host fallback)
#
# Runtime knobs arrive as environment variables set by adapters.rex and are
# forwarded into the container by name (bare --env, so values never hit argv):
#   RC_MODEL, RC_SKIP_PERMS, RC_MAX_TURNS, RC_MAX_PRICE   (per-runtime flags)
#   RC_SECRET_NAME — scoped key file to use instead of <agent>.env (fallbacks)
#   RC_PASSENV  — space-separated host key var(s) to pass through when there is
#                 no per-agent secret file (e.g. "ANTHROPIC_API_KEY")
#
# Tailored for Ubuntu 24.04 + rootless Podman. (On SELinux hosts add ':Z' to the
# -v mounts; Ubuntu uses AppArmor so it's omitted here.)
set -euo pipefail

usage() { echo "usage: sandbox-run.sh <agent> <runtime> <image> <workdir> <prompt_file> <profile>" >&2; exit 2; }
[[ $# -eq 6 ]] || usage
AGENT=$1; RUNTIME=$2; IMAGE=$3; WORKDIR=$4; PROMPT_FILE=$5; PROFILE=$6

SECRETS_DIR=${RALPHCLIP_SECRETS:-$HOME/.ralphclip/secrets}
# Scoped key file: <agent>.env, or the name adapters.rex passes in
# RC_SECRET_NAME (a FALLBACK runtime uses <agent>.<runtime>.env, so the
# primary provider's key is never handed to a different provider's CLI).
SECRET_NAME=${RC_SECRET_NAME:-$AGENT}
[[ $SECRET_NAME =~ ^[A-Za-z0-9._-]+$ && $SECRET_NAME != *..* ]] || { echo "sandbox: invalid secret name '$SECRET_NAME'" >&2; exit 96; }
SECRET_FILE=$SECRETS_DIR/$SECRET_NAME.env
PROXY_PORT=8888

# --- profile -> concrete limits (all policy lives here, auditable in one place) ---
case $PROFILE in
  standard) MEM=2g; CPUS=2; PIDS=256; TIMEOUT=900;  NET=egress-standard; PROXY=egress-proxy-standard ;;
  strict)   MEM=1g; CPUS=1; PIDS=128; TIMEOUT=600;  NET=egress-strict;   PROXY=egress-proxy-strict   ;;
  research) MEM=2g; CPUS=2; PIDS=256; TIMEOUT=1200; NET=egress-research; PROXY=egress-proxy-research  ;;
  trusted)  MEM=1g; CPUS=1; PIDS=128; TIMEOUT=600;  NET=none;            PROXY= ;;
  local)    MEM=2g; CPUS=2; PIDS=256; TIMEOUT=1800; NET=egress-local;    PROXY= ;;   # local LLM lane (rc-ollama); zero internet, no proxy, no key
  *) echo "sandbox: unknown profile '$PROFILE'" >&2; exit 90 ;;
esac

# "exists" is also true for a STOPPED container (e.g. after a reboot).
running() { [[ "$(podman container inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == true ]]; }

# --- FAIL-CLOSED preflight: any miss aborts the dispatch; never run unsandboxed ---
command -v podman >/dev/null     || { echo "sandbox: podman not found"             >&2; exit 91; }
podman image exists "$IMAGE"     || { echo "sandbox: image '$IMAGE' missing"        >&2; exit 92; }
[[ -d $WORKDIR ]]                || { echo "sandbox: workdir '$WORKDIR' missing"     >&2; exit 94; }
[[ -r $PROMPT_FILE ]]            || { echo "sandbox: prompt file '$PROMPT_FILE' missing" >&2; exit 95; }
if [[ $NET != none ]]; then
  podman network exists "$NET"      || { echo "sandbox: network '$NET' missing"       >&2; exit 93; }
  if [[ -n $PROXY ]]; then
    running "$PROXY" || { echo "sandbox: egress proxy '$PROXY' not running (run sandbox/setup-sandbox.sh)" >&2; exit 97; }
  elif [[ $PROFILE == local ]]; then
    running rc-ollama || { echo "sandbox: rc-ollama not running (run sandbox/setup-local-llm.sh)" >&2; exit 98; }
  fi
fi

# --- assemble podman args ---
args=(
  run --rm --name "rc-${AGENT}-$$"
  --userns keep-id                       # container writes to /work as YOU, not root
  --read-only                            # immutable rootfs
  --tmpfs /tmp:rw,size=256m
  --tmpfs /home/agent:rw,size=128m,mode=0700   # CLIs need a writable HOME for cache/config
  --env HOME=/home/agent
  --volume "${WORKDIR}:/work:rw"          # ONLY the scoped dir is writable & visible
  --volume "${PROMPT_FILE}:/prompt:ro"
  --memory "$MEM" --cpus "$CPUS" --pids-limit "$PIDS"
  --cap-drop ALL --security-opt no-new-privileges
  --workdir /work
)

# forward per-runtime config knobs (bare --env keeps values out of argv)
for v in RC_MODEL RC_SKIP_PERMS RC_MAX_TURNS RC_MAX_PRICE RC_ZS_PROVIDER RC_ZS_BASE_URL RC_ZS_LOOP_MAX RC_ZS_LOOP_RUN; do
  [[ -n "${!v:-}" ]] && args+=( --env "$v" )
done

# scoped API key: per-agent secret file wins; else pass through host key var(s)
if [[ -r $SECRET_FILE ]]; then
  args+=( --env-file "$SECRET_FILE" )
else
  passed=0
  for k in ${RC_PASSENV:-}; do
    if [[ -n "${!k:-}" ]]; then args+=( --env "$k" ); passed=1; fi
  done
  if [[ $NET != none && $PROFILE != local && $passed -eq 0 ]]; then
    echo "sandbox: no key for '$AGENT' (no $SECRET_FILE, and RC_PASSENV [${RC_PASSENV:-}] unset/empty)" >&2
    exit 96
  fi
fi

# network: the proxy is the ONLY route out
if [[ $NET == none ]]; then
  args+=( --network none )
elif [[ -z $PROXY ]]; then
  args+=( --network "$NET" )            # local lane: internal network, no proxy, no internet
else
  proxy_url="http://${PROXY}:${PROXY_PORT}"
  args+=( --network "$NET"
          --env "HTTPS_PROXY=${proxy_url}" --env "HTTP_PROXY=${proxy_url}"
          --env "https_proxy=${proxy_url}" --env "http_proxy=${proxy_url}"
          --env "NO_PROXY=localhost,127.0.0.1" --env "no_proxy=localhost,127.0.0.1" )
fi

# --- audit manifest for GovernanceLog (NEVER the key value) ---
echo "sandbox-manifest: agent=$AGENT runtime=$RUNTIME image=$IMAGE profile=$PROFILE net=${NET:-none} mem=$MEM cpus=$CPUS pids=$PIDS timeout=${TIMEOUT}s workdir=$WORKDIR" >&2

# --- run; host `timeout` is the hard kill switch (TERM, then KILL after 15s) ---
# agent-entry (the image ENTRYPOINT) maps $RUNTIME -> the right CLI.
set +e
timeout -k 15 "${TIMEOUT}" podman "${args[@]}" "$IMAGE" "$RUNTIME"
rc=$?
set -e
podman rm -f "rc-${AGENT}-$$" >/dev/null 2>&1 || true   # belt-and-suspenders cleanup
exit $rc
