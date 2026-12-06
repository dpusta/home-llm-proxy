#!/usr/bin/env bash
# Manual reverse-SSH tunnel helper (normally managed by home-llm-proxy.service).
#
#   PROXY_HOST=llm.example.com ./scripts/home-tunnel.sh

set -euo pipefail

: "${PROXY_HOST:?set PROXY_HOST}"
ORACLE_USER="${ORACLE_USER:-ubuntu}"
LOCAL_PORT="${LOCAL_PORT:-18020}"
SSH_PORT="${SSH_PORT:-}"
SSH_LOCAL="${SSH_LOCAL:-22}"
PROXY_HOST="${PROXY_HOST%.}"

if [ -z "${ORACLE_IP:-}" ]; then
  ORACLE_IP="$(python3 - "${PROXY_HOST}" <<'PY'
import json, sys, urllib.request
host = sys.argv[1]
url = "https://cloudflare-dns.com/dns-query?name=%s&type=A" % host
req = urllib.request.Request(url, headers={"Accept": "application/dns-json"})
data = json.load(urllib.request.urlopen(req, timeout=10))
for ans in data.get("Answer") or []:
    if ans.get("type") == 1 and ans.get("data"):
        print(ans["data"])
        raise SystemExit(0)
raise SystemExit("no A record for %s" % host)
PY
)"
fi

forwards=(-R "0.0.0.0:${LOCAL_PORT}:127.0.0.1:${LOCAL_PORT}")
if [ -n "${SSH_PORT}" ]; then
  forwards+=(-R "127.0.0.1:${SSH_PORT}:127.0.0.1:${SSH_LOCAL}")
fi

exec autossh -M 0 -N \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  -o ExitOnForwardFailure=yes \
  -o StrictHostKeyChecking=accept-new \
  "${forwards[@]}" \
  "${ORACLE_USER}@${ORACLE_IP}"
