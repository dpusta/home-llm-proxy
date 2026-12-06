#!/usr/bin/env bash
# Home-server agent: reverse-SSH to Oracle (discovered via DNS), republish this
# machine's public IP whenever it differs from ips.auto.tfvars on origin/main,
# and restart the tunnel if either end's IP moved.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/public-ip.sh
. "${ROOT}/scripts/public-ip.sh"
if [ -f /etc/home-llm-proxy/server.env ]; then
  set -a
  # shellcheck disable=SC1091
  . /etc/home-llm-proxy/server.env
  set +a
fi

: "${PROXY_HOST:?set PROXY_HOST in /etc/home-llm-proxy/server.env}"
ORACLE_USER="${ORACLE_USER:-ubuntu}"
LOCAL_PORT="${LOCAL_PORT:-18020}"
PROXY_HOST="${PROXY_HOST%.}"
INTERVAL="${INTERVAL:-300}"
SELF_CLIENT="${SELF_CLIENT:-server}"
# Leave a published IP alone during cooldown so a slow apply does not spawn duplicate PRs.
PUBLISH_COOLDOWN="${PUBLISH_COOLDOWN:-300}"
GIT_TIMEOUT="${GIT_TIMEOUT:-30}"
SSH_IDENTITY="${SSH_IDENTITY:-}"
SSH_PORT="${SSH_PORT:-}"
SSH_LOCAL="${SSH_LOCAL:-22}"

# No tty under systemd: fail fast instead of blocking on a credential prompt.
export GIT_TERMINAL_PROMPT=0

TUNNEL_PID=""
ORACLE_IP=""
PUBLISHED_IP=""
PUBLISHED_AT=0

cleanup() {
  stop_tunnel
  exit 0
}
trap cleanup INT TERM
trap stop_tunnel EXIT

resolve_oracle_ip() {
  local ip=""
  ip="$(python3 - "${PROXY_HOST}" <<'PY' 2>/dev/null || true
import json, sys, urllib.request
host = sys.argv[1]
url = "https://cloudflare-dns.com/dns-query?name=%s&type=A" % host
req = urllib.request.Request(url, headers={"Accept": "application/dns-json"})
try:
    data = json.load(urllib.request.urlopen(req, timeout=10))
except Exception:
    raise SystemExit(0)
for ans in data.get("Answer") or []:
    if ans.get("type") == 1 and ans.get("data"):
        print(ans["data"])
        break
PY
)"
  if [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    printf '%s\n' "${ip}"
    return 0
  fi
  ip="$(getent ahostsv4 "${PROXY_HOST}" 2>/dev/null | awk '{print $1; exit}')"
  if [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    printf '%s\n' "${ip}"
    return 0
  fi
  return 1
}

stop_tunnel() {
  local pid="${TUNNEL_PID:-}"
  TUNNEL_PID=""
  if [ -n "${pid}" ]; then
    kill -TERM "${pid}" 2>/dev/null || true
    sleep 0.2
    kill -KILL "${pid}" 2>/dev/null || true
  fi
  if [ -n "${ORACLE_IP}" ]; then
    pkill -KILL -f "autossh .*${ORACLE_USER}@${ORACLE_IP}" 2>/dev/null || true
  fi
}

start_tunnel() {
  if [ -n "${TUNNEL_PID}" ] && kill -0 "${TUNNEL_PID}" 2>/dev/null; then
    return 0
  fi
  if [ -z "${ORACLE_IP}" ]; then
    echo "no oracle IP yet; skip tunnel start" >&2
    return 1
  fi
  local -a ident=()
  if [ -n "${SSH_IDENTITY}" ]; then
    ident=(-i "${SSH_IDENTITY}")
  fi
  local -a forwards=(
    -R "0.0.0.0:${LOCAL_PORT}:127.0.0.1:${LOCAL_PORT}"
  )
  if [ -n "${SSH_PORT}" ]; then
    forwards+=(-R "127.0.0.1:${SSH_PORT}:127.0.0.1:${SSH_LOCAL}")
  fi
  AUTOSSH_GATETIME=0 AUTOSSH_POLL=30 autossh -M 0 -N \
    "${ident[@]}" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o ConnectTimeout=10 \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -o StrictHostKeyChecking=accept-new \
    "${forwards[@]}" \
    "${ORACLE_USER}@${ORACLE_IP}" &
  TUNNEL_PID=$!
  echo "tunnel started pid=${TUNNEL_PID} ${ORACLE_USER}@${ORACLE_IP} -R 0.0.0.0:${LOCAL_PORT}${SSH_PORT:+ -R 127.0.0.1:${SSH_PORT}:127.0.0.1:${SSH_LOCAL}}"
}

sync_oracle_ip() {
  local desired=""
  desired="$(resolve_oracle_ip || true)"
  if [ -z "${desired}" ]; then
    desired="${ORACLE_IP:-}"
  fi
  if [ -z "${desired}" ]; then
    echo "cannot resolve ${PROXY_HOST}" >&2
    return 1
  fi
  if [ "${desired}" = "${ORACLE_IP}" ]; then
    return 0
  fi
  echo "oracle ${PROXY_HOST} ${ORACLE_IP:-none} -> ${desired}"
  stop_tunnel
  if [ -n "${ORACLE_IP}" ]; then
    ssh-keygen -R "${ORACLE_IP}" >/dev/null 2>&1 || true
  fi
  ssh-keygen -R "${PROXY_HOST}" >/dev/null 2>&1 || true
  ORACLE_IP="${desired}"
  start_tunnel
}

allowlisted_ip() {
  local ip=""
  if command -v timeout >/dev/null 2>&1; then
    timeout "${GIT_TIMEOUT}" git -C "${ROOT}" -c core.pager=cat fetch --quiet origin main >/dev/null 2>&1 || return 1
  else
    git -C "${ROOT}" -c core.pager=cat fetch --quiet origin main >/dev/null 2>&1 || return 1
  fi
  ip="$(git -C "${ROOT}" -c core.pager=cat show origin/main:ips.auto.tfvars 2>/dev/null |
    sed -n -E "s/^[[:space:]]*${SELF_CLIENT}[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" |
    head -1)"
  if is_ipv4 "${ip}"; then
    printf '%s\n' "${ip}"
    return 0
  fi
  # Empty initial value is valid — return empty string so first publish runs.
  printf ''
  return 0
}

sync_self_ip() {
  local mine="" allowlisted=""
  mine="$(public_ipv4)" || return 1
  allowlisted="$(allowlisted_ip)" || {
    echo "cannot read ${SELF_CLIENT} from origin/main:ips.auto.tfvars" >&2
    return 1
  }

  if [ "${mine}" = "${allowlisted}" ]; then
    PUBLISHED_IP=""
    return 0
  fi
  if [ "${mine}" = "${PUBLISHED_IP}" ] && ((SECONDS - PUBLISHED_AT < PUBLISH_COOLDOWN)); then
    return 0
  fi

  echo "home ${SELF_CLIENT} ${allowlisted:-empty} -> ${mine}; publishing allowlist"
  PUBLISHED_IP="${mine}"
  PUBLISHED_AT="${SECONDS}"
  local rc=0
  "${ROOT}/scripts/update-ip.sh" "${SELF_CLIENT}" "${mine}" || rc=$?
  case "${rc}" in
    0)
      echo "allowlist set to ${mine}; resetting reverse SSH"
      stop_tunnel
      start_tunnel || true
      ;;
    2)
      echo "ips.auto.tfvars already ${mine}; waiting for apply"
      ;;
    *)
      echo "update-ip.sh failed rc=${rc}" >&2
      PUBLISHED_IP=""
      return 1
      ;;
  esac
}

while ! sync_oracle_ip; do
  echo "waiting for ${PROXY_HOST} to resolve"
  sleep 15
done
sleep 5

while true; do
  sync_oracle_ip || true
  if [ -n "${TUNNEL_PID}" ] && ! kill -0 "${TUNNEL_PID}" 2>/dev/null; then
    echo "tunnel died; restarting"
    TUNNEL_PID=""
    start_tunnel || true
  fi
  sync_self_ip || true
  sleep "${INTERVAL}"
done
