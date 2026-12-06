#!/usr/bin/env bash
set -euo pipefail

: "${OCI_STATE_NAMESPACE:?set OCI_STATE_NAMESPACE}"
: "${OCI_STATE_BUCKET:?set OCI_STATE_BUCKET}"
OBJECT="${OCI_STATE_OBJECT:-home-llm-proxy/terraform.tfstate}"
FILE="${1:-terraform.tfstate}"

err="$(mktemp)"
trap 'rm -f "${err}"' EXIT

if oci os object get \
  --namespace "${OCI_STATE_NAMESPACE}" \
  --bucket-name "${OCI_STATE_BUCKET}" \
  --name "${OBJECT}" \
  --file "${FILE}" 2>"${err}"; then
  echo "pulled ${OBJECT}"
  exit 0
fi

cat "${err}" >&2
if grep -Eq '401|NotAuthenticated' "${err}"; then
  echo "OCI auth failed pulling state. Check OCI_API_KEY and OCI_FINGERPRINT." >&2
  exit 1
fi

echo "no remote state yet (${OBJECT})"
rm -f "${FILE}"
exit 0
