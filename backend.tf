# Remote state lives in OCI Object Storage as:
#   <OCI_STATE_BUCKET> / home-llm-proxy/terraform.tfstate
#
# OCI's S3-compatible endpoint rejects ListObjects with encoding-type=url,
# which Terraform's built-in S3 backend sends. GitHub Actions and
# scripts/state-{pull,push}.sh use the native OCI CLI instead.
