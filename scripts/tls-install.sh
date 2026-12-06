#!/usr/bin/env bash
# Copy the live Let's Encrypt lineage to a path ubuntu can tar/scp without
# traversing the 0700 /etc/home-llm-proxy (aws.env lives there).
set -euo pipefail

if [ -f /etc/home-llm-proxy/aws.env ]; then
  set -a
  # shellcheck disable=SC1091
  . /etc/home-llm-proxy/aws.env
  set +a
fi

if [ -n "${RENEWED_LINEAGE:-}" ]; then
  LIVE="${RENEWED_LINEAGE}"
else
  : "${PROXY_HOST:?set PROXY_HOST or RENEWED_LINEAGE}"
  LIVE="/etc/letsencrypt/live/${PROXY_HOST%.}"
fi

DEST="${TLS_DEST:-/etc/home-llm-proxy/tls}"
PUB="${TLS_PUB:-/home/ubuntu/.home-llm-tls}"
GROUP="${TLS_GROUP:-ubuntu}"

if [ ! -f "${LIVE}/fullchain.pem" ] || [ ! -f "${LIVE}/privkey.pem" ]; then
  echo "no cert at ${LIVE}" >&2
  exit 1
fi

install -d -m 0700 /etc/home-llm-proxy
chmod 701 /etc/home-llm-proxy
if [ -f /etc/home-llm-proxy/aws.env ]; then
  chmod 600 /etc/home-llm-proxy/aws.env
fi

install -d -m 0750 -o root -g "${GROUP}" "${DEST}"
install -m 0644 -o root -g "${GROUP}" "${LIVE}/fullchain.pem" "${DEST}/fullchain.pem"
install -m 0640 -o root -g "${GROUP}" "${LIVE}/privkey.pem" "${DEST}/privkey.pem"

install -d -m 0700 -o ubuntu -g ubuntu "${PUB}"
install -m 0644 -o ubuntu -g ubuntu "${LIVE}/fullchain.pem" "${PUB}/fullchain.pem"
install -m 0600 -o ubuntu -g ubuntu "${LIVE}/privkey.pem" "${PUB}/privkey.pem"
echo "installed ${DEST} and ${PUB}"
