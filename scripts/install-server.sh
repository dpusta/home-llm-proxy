#!/usr/bin/env bash
# Install the home-server systemd units (reverse SSH + watchdog, cert pull, TLS front).
# Run on the inference host from a git clone, via sudo:
#
#   sudo ./scripts/install-server.sh

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${HOME_LLM_PROXY_ROOT:-${ROOT}}"
ENV_FILE=/etc/home-llm-proxy/server.env
UNIT=/etc/systemd/system/home-llm-proxy.service

if [ "$(id -u)" -ne 0 ]; then
  echo "run as root (sudo $0)" >&2
  exit 1
fi

SERVICE_USER="${SUDO_USER:-}"
if [ -z "${SERVICE_USER}" ] || [ "${SERVICE_USER}" = "root" ]; then
  echo "run via sudo from the account that has git, gh, and the Oracle SSH key" >&2
  exit 1
fi
SERVICE_GROUP="$(id -gn "${SERVICE_USER}")"
SERVICE_HOME="$(getent passwd "${SERVICE_USER}" | cut -d: -f6)"

if [ ! -d "${DEST}/.git" ]; then
  echo "${DEST} must be a git clone (update-ip.sh pushes from it)" >&2
  exit 1
fi

for bin in autossh nginx; do
  if ! command -v "${bin}" >/dev/null 2>&1; then
    echo "install ${bin} first" >&2
    exit 1
  fi
done

chmod +x "${DEST}/scripts/"*.sh
mkdir -p /etc/home-llm-proxy
install -d -m 0700 -o "${SERVICE_USER}" -g "${SERVICE_GROUP}" /etc/home-llm-proxy/tls
if [ ! -f "${ENV_FILE}" ]; then
  cp "${DEST}/systemd/server.env.example" "${ENV_FILE}"
  echo "wrote ${ENV_FILE}; set PROXY_HOST and SSH_IDENTITY, then restart home-llm-proxy.service"
fi
chmod 600 "${ENV_FILE}"
chown "${SERVICE_USER}:${SERVICE_GROUP}" "${ENV_FILE}"

set -a
# shellcheck disable=SC1090
. "${ENV_FILE}"
set +a
sed \
  -e "s|@LOCAL_PORT@|${LOCAL_PORT:-18020}|g" \
  -e "s|@UPSTREAM_PORT@|${UPSTREAM_PORT:-8080}|g" \
  -e "s|@TLS_DEST@|${TLS_DEST:-/etc/home-llm-proxy/tls}|g" \
  "${DEST}/nginx/home-llm-tls.conf" > /etc/home-llm-proxy/nginx.conf
chmod 644 /etc/home-llm-proxy/nginx.conf

sed \
  -e "s|/opt/home-llm-proxy|${DEST}|g" \
  -e "s|^User=home-llm-proxy$|User=${SERVICE_USER}|" \
  -e "s|^Group=home-llm-proxy$|Group=${SERVICE_GROUP}|" \
  -e "s|^Environment=HOME=/home/home-llm-proxy$|Environment=HOME=${SERVICE_HOME}|" \
  "${DEST}/systemd/home-llm-proxy.service" > "${UNIT}"

sed \
  -e "s|/opt/home-llm-proxy|${DEST}|g" \
  -e "s|^User=home-llm-proxy$|User=${SERVICE_USER}|" \
  -e "s|^Group=home-llm-proxy$|Group=${SERVICE_GROUP}|" \
  -e "s|^Environment=HOME=/home/home-llm-proxy$|Environment=HOME=${SERVICE_HOME}|" \
  "${DEST}/systemd/home-llm-pull-cert.service" > /etc/systemd/system/home-llm-pull-cert.service
install -m 0644 "${DEST}/systemd/home-llm-pull-cert.timer" /etc/systemd/system/home-llm-pull-cert.timer

sed \
  -e "s|^User=home-llm-proxy$|User=${SERVICE_USER}|" \
  -e "s|^Group=home-llm-proxy$|Group=${SERVICE_GROUP}|" \
  "${DEST}/systemd/home-llm-tls.service" > /etc/systemd/system/home-llm-tls.service

systemctl daemon-reload
systemctl enable --now home-llm-proxy.service
systemctl enable --now home-llm-pull-cert.timer
systemctl start home-llm-pull-cert.service || true
# Needs the cert, so start it after the first pull.
systemctl enable home-llm-tls.service
systemctl restart home-llm-tls.service || true
systemctl --no-pager --full status home-llm-proxy.service home-llm-pull-cert.service home-llm-tls.service || true
echo "installed ${UNIT} as ${SERVICE_USER}"
echo "tunnel :${LOCAL_PORT:-18020} -> nginx TLS -> model server http://127.0.0.1:${UPSTREAM_PORT:-8080}"
