#!/usr/bin/env bash
set -euo pipefail

: "${OCI_STATE_NAMESPACE:?set OCI_STATE_NAMESPACE}"
: "${OCI_STATE_BUCKET:?set OCI_STATE_BUCKET}"
OBJECT="${OCI_STATE_OBJECT:-home-llm-proxy/terraform.tfstate}"
FILE="${1:-terraform.tfstate}"

if [ ! -f "${FILE}" ]; then
  echo "no ${FILE} to push" >&2
  exit 1
fi

oci os object put \
  --namespace "${OCI_STATE_NAMESPACE}" \
  --bucket-name "${OCI_STATE_BUCKET}" \
  --name "${OBJECT}" \
  --file "${FILE}" \
  --force

echo "pushed ${OBJECT}"
