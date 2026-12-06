#!/usr/bin/env bash
# Launch OpenCode after ensuring this machine's current public IPv4 is
# allowlisted on the Oracle hop via GitHub Actions + Terraform.
#
# Fast path (IP unchanged): exits update-ip.sh in ~1s and execs opencode.
# Slow path (IP changed):   opens & merges the allowlist PR, waits for the
#                           terraform.yml GHA apply to finish, then execs opencode.
#
# Usage:
#   ./scripts/opencode-proxy.sh [opencode args...]
#   HOME_LLM_CLIENT=laptop ./scripts/opencode-proxy.sh
#   ./scripts/opencode-proxy.sh --check-only
#
# Shell alias example (~/.zshrc or ~/.bashrc):
#   alias oc='HOME_LLM_CLIENT=laptop /path/to/home-llm-proxy/scripts/opencode-proxy.sh'

set -euo pipefail

SELF_REAL="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$0")"
ROOT="$(cd "$(dirname "${SELF_REAL}")/.." && pwd)"

CLIENT="${HOME_LLM_CLIENT:-laptop}"
OPENCODE_BIN="${OPENCODE_BIN:-opencode}"
WORKFLOW="${HOME_LLM_WORKFLOW:-terraform.yml}"
NO_WAIT="${HOME_LLM_NO_WAIT:-0}"
CHECK_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --client)
      CLIENT="${2:?--client requires a value}"
      shift 2
      ;;
    --check-only)
      CHECK_ONLY=1
      shift
      ;;
    --no-wait)
      NO_WAIT=1
      shift
      ;;
    --)
      shift
      break
      ;;
    *)
      break
      ;;
  esac
done

wait_for_apply() {
  if ! command -v gh >/dev/null 2>&1; then
    echo "[home-llm-proxy] gh not found; cannot wait for workflow" >&2
    return 0
  fi

  git -C "${ROOT}" -c core.pager=cat fetch --quiet origin main || true
  local head_sha run_id=""
  head_sha="$(git -C "${ROOT}" rev-parse origin/main 2>/dev/null || true)"
  echo "[home-llm-proxy] waiting for ${WORKFLOW} on ${head_sha:0:7}..."

  for _ in $(seq 1 30); do
    if [ -n "${head_sha}" ]; then
      run_id="$(cd "${ROOT}" && gh run list --workflow "${WORKFLOW}" --commit "${head_sha}" --limit 1 --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null || true)"
    fi
    if [ -z "${run_id}" ]; then
      run_id="$(cd "${ROOT}" && gh run list --workflow "${WORKFLOW}" --branch main --limit 1 --json databaseId,status --jq '.[] | select(.status != "completed") | .databaseId' 2>/dev/null | head -1 || true)"
    fi
    if [ -n "${run_id}" ]; then
      break
    fi
    sleep 2
  done

  if [ -z "${run_id}" ]; then
    echo "[home-llm-proxy] workflow run not found; check 'gh run list'" >&2
    return 1
  fi

  (cd "${ROOT}" && gh run watch "${run_id}" --exit-status)
}

rc=0
"${ROOT}/scripts/update-ip.sh" "${CLIENT}" || rc=$?
case "${rc}" in
  0)
    if [ "${NO_WAIT}" != "1" ]; then
      wait_for_apply
    fi
    ;;
  2)
    # Already allowlisted; proceed straight to opencode.
    ;;
  *)
    echo "[home-llm-proxy] allowlist update failed (rc=${rc})" >&2
    exit "${rc}"
    ;;
esac

if [ "${CHECK_ONLY}" = "1" ]; then
  exit 0
fi

exec "${OPENCODE_BIN}" "$@"
