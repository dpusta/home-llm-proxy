#!/usr/bin/env bash
# Materialize GHA secrets OCI_INSTANCE_PRIV_KEY / OCI_INSTANCE_PUB_KEY.
# Writes ~/.ssh/oci-instance (private) and ~/.ssh/oci-instance.pub (OpenSSH).
# If GITHUB_ENV is set, also exports TF_VAR_ssh_public_key and SSH_KEY.

set -euo pipefail

: "${OCI_INSTANCE_PRIV_KEY:?set OCI_INSTANCE_PRIV_KEY}"
: "${OCI_INSTANCE_PUB_KEY:?set OCI_INSTANCE_PUB_KEY}"

python3 - <<'PY'
import os
from pathlib import Path

def pem_from_secret(raw: str) -> str:
    raw = raw.replace("\r", "").replace("\\n", "\n")
    lines = []
    started = False
    for ln in raw.splitlines():
        if ln.startswith("-----BEGIN"):
            started = True
        if not started:
            continue
        if ln.strip() in {"OCI_API_KEY", "OCI_INSTANCE_PRIV_KEY", "OCI_INSTANCE_PUB_KEY"}:
            break
        lines.append(ln)
        if ln.startswith("-----END"):
            break
    if lines and not lines[-1].startswith("-----END"):
        kind = lines[0].replace("-----BEGIN", "").replace("-----", "").strip()
        lines.append(f"-----END {kind}-----")
    return "\n".join(lines) + "\n"

ssh_dir = Path.home() / ".ssh"
ssh_dir.mkdir(mode=0o700, exist_ok=True)
priv_path = ssh_dir / "oci-instance"
pub_pem_path = ssh_dir / "oci-instance.pkcs8.pub"
priv_path.write_text(pem_from_secret(os.environ["OCI_INSTANCE_PRIV_KEY"]))
priv_path.chmod(0o600)

pub_raw = os.environ["OCI_INSTANCE_PUB_KEY"].replace("\r", "").replace("\\n", "\n").strip()
if pub_raw.startswith("ssh-") or pub_raw.startswith("ecdsa-"):
    pub_pem_path.write_text(pub_raw + "\n")
    pub_pem_path.chmod(0o644)
else:
    pub_pem_path.write_text(pem_from_secret(pub_raw) if "BEGIN" in pub_raw else pub_raw + "\n")
    pub_pem_path.chmod(0o644)
PY

PUB_FILE="${HOME}/.ssh/oci-instance.pkcs8.pub"
OPENSSH_PUB=""
if grep -q '^ssh-\|^ecdsa-' "${PUB_FILE}"; then
  OPENSSH_PUB="$(head -1 "${PUB_FILE}")"
else
  OPENSSH_PUB="$(ssh-keygen -i -m PKCS8 -f "${PUB_FILE}")"
fi
if [ -z "${OPENSSH_PUB}" ]; then
  echo "could not parse OCI_INSTANCE_PUB_KEY as OpenSSH or PKCS#8" >&2
  exit 1
fi
case "${OPENSSH_PUB}" in
  *" "*) ;;
  *) OPENSSH_PUB="${OPENSSH_PUB} home-llm-proxy" ;;
esac
printf '%s\n' "${OPENSSH_PUB}" > "${HOME}/.ssh/oci-instance.pub"
chmod 644 "${HOME}/.ssh/oci-instance.pub"
echo "instance ssh key ready"

if [ -n "${GITHUB_ENV:-}" ]; then
  {
    echo "SSH_KEY=${HOME}/.ssh/oci-instance"
    echo "TF_VAR_ssh_public_key<<EOF"
    echo "${OPENSSH_PUB}"
    echo "EOF"
  } >> "${GITHUB_ENV}"
fi
