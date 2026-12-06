#!/usr/bin/env bash
# Issue / renew PROXY_HOST with certbot + Route 53 DNS-01 (no inbound 80/443).
# Run as root on the Oracle hop. AWS creds: /etc/home-llm-proxy/aws.env
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "run as root" >&2
  exit 1
fi

if [ -f /etc/home-llm-proxy/aws.env ]; then
  set -a
  # shellcheck disable=SC1091
  . /etc/home-llm-proxy/aws.env
  set +a
fi

: "${PROXY_HOST:?set PROXY_HOST in /etc/home-llm-proxy/aws.env}"
HOST="${PROXY_HOST%.}"
EMAIL="${CERTBOT_EMAIL:-}"

export DEBIAN_FRONTEND=noninteractive

wait_apt() {
  local i
  for i in $(seq 1 36); do
    if ! fuser /var/lib/apt/lists/lock >/dev/null 2>&1 \
      && ! fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  echo "apt still locked after 180s" >&2
  return 1
}

if ! command -v certbot >/dev/null 2>&1; then
  wait_apt
  apt-get update -qq
  wait_apt
  apt-get install -y -qq certbot
fi

install -d -m 0755 /usr/local/sbin
cat >/usr/local/sbin/home-llm-acme-auth <<'EOF'
#!/bin/sh
exec /usr/local/sbin/home-llm-update-dns.sh acme-auth
EOF
cat >/usr/local/sbin/home-llm-acme-cleanup <<'EOF'
#!/bin/sh
exec /usr/local/sbin/home-llm-update-dns.sh acme-cleanup
EOF
chmod 0755 /usr/local/sbin/home-llm-acme-auth /usr/local/sbin/home-llm-acme-cleanup

install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
install -m 0755 /usr/local/sbin/home-llm-tls-install /etc/letsencrypt/renewal-hooks/deploy/home-llm-tls-install

email_args=()
if [ -n "${EMAIL}" ]; then
  email_args=(--email "${EMAIL}" --agree-tos)
else
  email_args=(--register-unsafely-without-email --agree-tos)
fi

certbot certonly \
  --non-interactive \
  "${email_args[@]}" \
  --key-type ecdsa \
  --cert-name "${HOST}" \
  -d "${HOST}" \
  --preferred-challenges dns \
  --authenticator manual \
  --manual-auth-hook /usr/local/sbin/home-llm-acme-auth \
  --manual-cleanup-hook /usr/local/sbin/home-llm-acme-cleanup \
  --manual-public-ip-logging-ok \
  --keep-until-expiring \
  --deploy-hook /usr/local/sbin/home-llm-tls-install

PROXY_HOST="${HOST}" /usr/local/sbin/home-llm-tls-install
systemctl enable --now certbot.timer 2>/dev/null || true
echo "cert ${HOST} ready"
