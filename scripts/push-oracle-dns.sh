#!/usr/bin/env bash
# GHA: copy Route 53 IAM creds + DDNS updater + ACME scripts onto the Oracle hop.
# Temporarily opens SSH from this runner's IPv4, then removes that rule on EXIT.
#
# Secrets: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
# Vars:    PROXY_HOST, HOSTED_ZONE_NAME, CERTBOT_EMAIL (optional), SL_OCID (optional)
# SSH:     OCI_INSTANCE_PRIV_KEY via ~/.ssh/oci-instance (see gha-write-instance-key.sh)

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ORACLE_USER="${ORACLE_USER:-ubuntu}"
SSH_KEY="${SSH_KEY:-${HOME}/.ssh/oci-instance}"
RULE_DESC="gha-dns-push"

: "${AWS_ACCESS_KEY_ID:?set AWS_ACCESS_KEY_ID}"
: "${AWS_SECRET_ACCESS_KEY:?set AWS_SECRET_ACCESS_KEY}"
: "${PROXY_HOST:?set PROXY_HOST}"
: "${HOSTED_ZONE_NAME:?set HOSTED_ZONE_NAME}"

if [ ! -f "${SSH_KEY}" ]; then
  echo "missing SSH key ${SSH_KEY}" >&2
  exit 1
fi

SL_OCID="${SL_OCID:-}"
if [ -z "${SL_OCID}" ] && [ -f "${ROOT}/terraform.tfstate" ]; then
  SL_OCID="$(terraform -chdir="${ROOT}" output -raw security_list_id 2>/dev/null || true)"
fi
: "${SL_OCID:?set SL_OCID or run after terraform apply}"

ORACLE_IP="${ORACLE_IP:-}"
if [ -z "${ORACLE_IP}" ] && [ -f "${ROOT}/terraform.tfstate" ]; then
  ORACLE_IP="$(terraform -chdir="${ROOT}" output -raw instance_public_ip 2>/dev/null || true)"
fi
: "${ORACLE_IP:?set ORACLE_IP or run after terraform apply}"

RUNNER_IP="$(curl -4 -fsS --max-time 10 https://ifconfig.me | tr -d '[:space:]')"
if ! [[ "${RUNNER_IP}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  echo "could not determine runner IPv4" >&2
  exit 1
fi

export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True

sl_update_ingress() {
  python3 - "${SL_OCID}" "${RUNNER_IP}" "${RULE_DESC}" "${1}" <<'PY'
import json, os, subprocess, sys

sl, runner, desc, action = sys.argv[1:5]
raw = subprocess.check_output(
    ["oci", "network", "security-list", "get", "--security-list-id", sl, "--output", "json"]
)
ingress = json.loads(raw)["data"]["ingress-security-rules"]

def is_temp(rule):
    return (rule.get("description") or "") == desc

if action == "add":
    if not any(is_temp(r) for r in ingress):
        ingress.append({
            "description": desc,
            "protocol": "6",
            "source": f"{runner}/32",
            "source-type": "CIDR_BLOCK",
            "is-stateless": False,
            "tcp-options": {"destination-port-range": {"min": 22, "max": 22}},
        })
elif action == "del":
    ingress = [r for r in ingress if not is_temp(r)]
else:
    raise SystemExit(action)

path = os.environ.get("SL_INGRESS_FILE", "/tmp/home-llm-sl-ingress.json")
with open(path, "w", encoding="utf-8") as fh:
    json.dump(ingress, fh)
print(path)
PY
}

restore_sl() {
  local file
  file="$(sl_update_ingress del)"
  oci network security-list update --security-list-id "${SL_OCID}" \
    --ingress-security-rules "file://${file}" --force >/dev/null || true
}

trap restore_sl EXIT

ADD_FILE="$(sl_update_ingress add)"
oci network security-list update --security-list-id "${SL_OCID}" \
  --ingress-security-rules "file://${ADD_FILE}" --force >/dev/null

ssh_ok() {
  ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new \
    -o IdentitiesOnly=yes -i "$1" "${ORACLE_USER}@${ORACLE_IP}" true
}

# Prefer the instance key from GHA secrets. Fall back to the OCI API key
# so the first apply can install OCI_INSTANCE_PUB_KEY onto an older VM.
BOOTSTRAP_KEY=""
for candidate in "${SSH_KEY}" "${HOME}/.oci/key.pem"; do
  [ -f "${candidate}" ] || continue
  for _ in $(seq 1 18); do
    if ssh_ok "${candidate}"; then
      BOOTSTRAP_KEY="${candidate}"
      break
    fi
    sleep 5
  done
  [ -n "${BOOTSTRAP_KEY}" ] && break
done
if [ -z "${BOOTSTRAP_KEY}" ]; then
  echo "SSH to ${ORACLE_IP} failed with instance and API keys" >&2
  exit 1
fi

SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new
     -o IdentitiesOnly=yes -i "${BOOTSTRAP_KEY}" "${ORACLE_USER}@${ORACLE_IP}")
SCP=(scp -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new
     -o IdentitiesOnly=yes -i "${BOOTSTRAP_KEY}")

if [ -f "${HOME}/.ssh/oci-instance.pub" ]; then
  PUB="$(cat "${HOME}/.ssh/oci-instance.pub")"
  "${SSH[@]}" "umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys; grep -qxF '${PUB}' ~/.ssh/authorized_keys || echo '${PUB}' >> ~/.ssh/authorized_keys"
  if [ -f "${SSH_KEY}" ] && [ "${BOOTSTRAP_KEY}" != "${SSH_KEY}" ]; then
    SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new
         -o IdentitiesOnly=yes -i "${SSH_KEY}" "${ORACLE_USER}@${ORACLE_IP}")
    SCP=(scp -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new
         -o IdentitiesOnly=yes -i "${SSH_KEY}")
  fi
fi

python3 - <<'PY'
from pathlib import Path
import os

def q(s: str) -> str:
    return "'" + s.replace("'", "'\"'\"'") + "'"

lines = [
    f"AWS_ACCESS_KEY_ID={q(os.environ['AWS_ACCESS_KEY_ID'])}",
    f"AWS_SECRET_ACCESS_KEY={q(os.environ['AWS_SECRET_ACCESS_KEY'])}",
    "AWS_DEFAULT_REGION=us-east-1",
    f"PROXY_HOST={q(os.environ['PROXY_HOST'].rstrip('.'))}",
    f"HOSTED_ZONE_NAME={q(os.environ['HOSTED_ZONE_NAME'].rstrip('.'))}",
    f"TTL={q(os.environ.get('TTL', '60'))}",
]
if os.environ.get("CERTBOT_EMAIL"):
    lines.append(f"CERTBOT_EMAIL={q(os.environ['CERTBOT_EMAIL'])}")
if os.environ.get("HOSTED_ZONE_ID"):
    lines.append(f"HOSTED_ZONE_ID={q(os.environ['HOSTED_ZONE_ID'])}")

Path("/tmp/home-llm-aws.env").write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
chmod 600 /tmp/home-llm-aws.env

"${SCP[@]}" \
  "${ROOT}/scripts/update-dns.sh" \
  "${ROOT}/scripts/tls-install.sh" \
  "${ROOT}/scripts/issue-cert.sh" \
  "${ROOT}/systemd/home-llm-dns.service" \
  "${ROOT}/systemd/home-llm-dns.timer" \
  "${ROOT}/systemd/home-llm-acme.service" \
  "${ROOT}/systemd/home-llm-acme.timer" \
  "${ROOT}/apt/52home-llm-proxy-auto-reboot" \
  /tmp/home-llm-aws.env \
  "${ORACLE_USER}@${ORACLE_IP}:/tmp/"

"${SSH[@]}" 'sudo bash -s' <<'EOF'
set -euo pipefail
install -d -m 0700 /etc/home-llm-proxy
install -m 0755 /tmp/update-dns.sh /usr/local/sbin/home-llm-update-dns.sh
install -m 0755 /tmp/tls-install.sh /usr/local/sbin/home-llm-tls-install
install -m 0755 /tmp/issue-cert.sh /usr/local/sbin/home-llm-issue-cert.sh
install -m 0644 /tmp/home-llm-dns.service /etc/systemd/system/home-llm-dns.service
install -m 0644 /tmp/home-llm-dns.timer /etc/systemd/system/home-llm-dns.timer
install -m 0644 /tmp/home-llm-acme.service /etc/systemd/system/home-llm-acme.service
install -m 0644 /tmp/home-llm-acme.timer /etc/systemd/system/home-llm-acme.timer
install -m 0600 /tmp/home-llm-aws.env /etc/home-llm-proxy/aws.env
install -m 0644 /tmp/52home-llm-proxy-auto-reboot /etc/apt/apt.conf.d/52home-llm-proxy-auto-reboot
rm -f /tmp/update-dns.sh /tmp/tls-install.sh /tmp/issue-cert.sh \
      /tmp/home-llm-dns.service /tmp/home-llm-dns.timer \
      /tmp/home-llm-acme.service /tmp/home-llm-acme.timer \
      /tmp/home-llm-aws.env /tmp/52home-llm-proxy-auto-reboot
systemctl daemon-reload
systemctl enable home-llm-dns.timer
systemctl enable home-llm-acme.timer
systemctl start home-llm-dns.timer
systemctl start home-llm-dns.service
systemctl --no-pager --full status home-llm-dns.service || true
/usr/local/sbin/home-llm-issue-cert.sh
/usr/local/sbin/home-llm-tls-install
ls -la /home/ubuntu/.home-llm-tls
systemctl start home-llm-acme.timer
EOF

rm -f /tmp/home-llm-aws.env
echo "pushed route53 creds + ddns/acme timers to ${ORACLE_IP}"
