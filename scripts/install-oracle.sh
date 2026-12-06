#!/usr/bin/env bash
# Install Route 53 DDNS + ACME timers on the Oracle hop (no AWS CLI).
# Credentials are written by GitHub Actions (scripts/push-oracle-dns.sh).
#
#   sudo ./scripts/install-oracle.sh

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ "$(id -u)" -ne 0 ]; then
  echo "run as root (sudo $0)" >&2
  exit 1
fi

install -d -m 0700 /etc/home-llm-proxy
install -m 0755 "${ROOT}/scripts/update-dns.sh" /usr/local/sbin/home-llm-update-dns.sh
install -m 0644 "${ROOT}/systemd/home-llm-dns.service" /etc/systemd/system/home-llm-dns.service
install -m 0644 "${ROOT}/systemd/home-llm-dns.timer" /etc/systemd/system/home-llm-dns.timer
install -m 0644 "${ROOT}/systemd/home-llm-acme.service" /etc/systemd/system/home-llm-acme.service
install -m 0644 "${ROOT}/systemd/home-llm-acme.timer" /etc/systemd/system/home-llm-acme.timer
install -m 0644 "${ROOT}/apt/52home-llm-proxy-auto-reboot" /etc/apt/apt.conf.d/52home-llm-proxy-auto-reboot

systemctl daemon-reload
systemctl enable --now home-llm-dns.timer
systemctl start home-llm-dns.service || true
systemctl --no-pager --full status home-llm-dns.timer home-llm-dns.service || true
echo "installed home-llm-dns.timer"

install -m 0755 "${ROOT}/scripts/tls-install.sh" /usr/local/sbin/home-llm-tls-install
install -m 0755 "${ROOT}/scripts/issue-cert.sh" /usr/local/sbin/home-llm-issue-cert.sh
systemctl enable home-llm-acme.timer
if [ -f /etc/home-llm-proxy/aws.env ]; then
  /usr/local/sbin/home-llm-issue-cert.sh
  echo "installed let's encrypt cert"
else
  echo "skip certbot; /etc/home-llm-proxy/aws.env is missing (GHA writes it)"
fi
systemctl start home-llm-acme.timer || true
