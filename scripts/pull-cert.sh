#!/usr/bin/env bash
# Copy Let's Encrypt certs from the Oracle hop onto the home inference server.
set -euo pipefail

if [ -f /etc/home-llm-proxy/server.env ]; then
  set -a
  # shellcheck disable=SC1091
  . /etc/home-llm-proxy/server.env
  set +a
fi

: "${PROXY_HOST:?set PROXY_HOST in /etc/home-llm-proxy/server.env}"
ORACLE_USER="${ORACLE_USER:-ubuntu}"
PROXY_HOST="${PROXY_HOST%.}"
SSH_IDENTITY="${SSH_IDENTITY:-}"
REMOTE="${TLS_REMOTE:-/home/ubuntu/.home-llm-tls}"
DEST="${TLS_DEST:-/etc/home-llm-proxy/tls}"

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

ORACLE_IP="$(resolve_oracle_ip || true)"
if [ -z "${ORACLE_IP}" ]; then
  echo "cannot resolve ${PROXY_HOST}" >&2
  exit 1
fi

ident=()
if [ -n "${SSH_IDENTITY}" ]; then
  ident=(-i "${SSH_IDENTITY}")
fi

ssh_base=(ssh -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=10
          -o StrictHostKeyChecking=accept-new "${ident[@]}"
          "${ORACLE_USER}@${ORACLE_IP}")

echo "pulling tls from ${ORACLE_USER}@${ORACLE_IP}:${REMOTE}"
remote_ls="$("${ssh_base[@]}" "ls -la ${REMOTE}")"
echo "${remote_ls}"
if ! echo "${remote_ls}" | grep -q 'fullchain.pem'; then
  echo "Oracle has no fullchain.pem at ${REMOTE} (GHA runs certbot + tls-install)" >&2
  exit 1
fi

# Oracle renews 30 days out, so a cert this close to expiry means renewal failed.
check_expiry() {
  local days="${TLS_MIN_DAYS:-14}"
  if ! openssl x509 -checkend $((days * 86400)) -noout -in "${DEST}/fullchain.pem" >/dev/null; then
    echo "cert in ${DEST} expires within ${days} days ($(openssl x509 -enddate -noout -in "${DEST}/fullchain.pem")); check home-llm-acme on Oracle" >&2
    exit 1
  fi
}

umask 077
mkdir -p "${DEST}"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

if ! "${ssh_base[@]}" "tar -C ${REMOTE} -cf - fullchain.pem privkey.pem" \
  | tar -C "${tmp}" -xf -; then
  echo "failed to copy certs from ${ORACLE_IP}" >&2
  exit 1
fi

if [ ! -s "${tmp}/fullchain.pem" ] || [ ! -s "${tmp}/privkey.pem" ]; then
  echo "copied files are empty" >&2
  ls -la "${tmp}" >&2
  exit 1
fi

if [ -f "${DEST}/fullchain.pem" ] && [ -f "${DEST}/privkey.pem" ] \
  && cmp -s "${tmp}/fullchain.pem" "${DEST}/fullchain.pem" \
  && cmp -s "${tmp}/privkey.pem" "${DEST}/privkey.pem"; then
  echo "tls unchanged ${DEST}"
  check_expiry
  exit 0
fi

install -m 0644 "${tmp}/fullchain.pem" "${DEST}/fullchain.pem"
install -m 0600 "${tmp}/privkey.pem" "${DEST}/privkey.pem"
echo "tls updated ${DEST}"
ls -l "${DEST}/fullchain.pem" "${DEST}/privkey.pem"
check_expiry

# nginx (home-llm-tls.service) runs as this user; HUP reloads certs with zero downtime.
pidfile=/run/home-llm-tls/nginx.pid
if [ -s "${pidfile}" ] && kill -HUP "$(cat "${pidfile}")" 2>/dev/null; then
  echo "reloaded home-llm-tls nginx"
fi
