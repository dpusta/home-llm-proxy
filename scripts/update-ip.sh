#!/usr/bin/env bash
# Publish a public IPv4 into ips.auto.tfvars, open a PR, and merge it.
# GitHub Actions then runs `terraform apply` and refreshes the OCI SecurityList.
#
#   ./scripts/update-ip.sh server             # home inference host (:22 + :18020)
#   ./scripts/update-ip.sh laptop             # client entry inside clients = { ... } (:18020 only)
#   ./scripts/update-ip.sh laptop 203.0.113.5 # skip the public IP lookup
#
# Exits 2 when ips.auto.tfvars on origin/main already holds that IP.

set -euo pipefail

CLIENT="${1:-}"
if [ -z "${CLIENT}" ] || ! [[ "${CLIENT}" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "usage: $0 <server|client_name> [ip]" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# shellcheck source=scripts/public-ip.sh
. "${ROOT}/scripts/public-ip.sh"

IP="${2:-$(public_ipv4)}"

if ! is_ipv4 "${IP}"; then
  echo "not an IPv4 address: ${IP}" >&2
  exit 1
fi

export GIT_TERMINAL_PROMPT=0
branch="chore/allowlist-${CLIENT}"

# Work in a throwaway worktree so the clone this runs from (often someone's
# checkout with uncommitted work) is never reset or switched.
WT="${HOME_LLM_ALLOWLIST_WORKTREE:-${XDG_STATE_HOME:-${HOME}/.local/state}/home-llm-proxy/allowlist-${CLIENT}}"

drop_worktree() {
  git -C "${ROOT}" worktree remove --force "${WT}" >/dev/null 2>&1 || rm -rf "${WT}"
  git -C "${ROOT}" worktree prune
  git -C "${ROOT}" branch -D "${branch}" >/dev/null 2>&1 || true
}
trap drop_worktree EXIT

git -C "${ROOT}" -c core.pager=cat fetch --quiet origin main
drop_worktree
mkdir -p "$(dirname "${WT}")"
git -C "${ROOT}" -c core.pager=cat worktree add --quiet --force -B "${branch}" "${WT}" origin/main
cd "${WT}"
TFVARS="${WT}/ips.auto.tfvars"

python3 - "${TFVARS}" "${CLIENT}" "${IP}" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
client = sys.argv[2]
ip = sys.argv[3]
text = path.read_text(encoding="utf-8")

if client == "server":
    pat = r'^(server\s*=\s*")[^"]*(")'
    new, n = re.subn(pat, rf'\g<1>{ip}\2', text, count=1, flags=re.M)
    if n != 1:
        raise SystemExit(f"server assignment not found in {path}")
else:
    block_pat = re.compile(r'(clients\s*=\s*\{)(.*?)(\n\})', re.S)
    m = block_pat.search(text)
    if not m:
        raise SystemExit(f"clients = {{ ... }} block not found in {path}")
    body = m.group(2)
    key_pat = rf'^(\s*{re.escape(client)}\s*=\s*")[^"]*(")'
    new_body, n = re.subn(key_pat, rf'\g<1>{ip}\2', body, count=1, flags=re.M)
    if n == 0:
        sep = "" if body.endswith("\n") else "\n"
        new_body = f'{body}{sep}  {client} = "{ip}"'
    new = text[:m.start(2)] + new_body + text[m.end(2):]

if new == text:
    raise SystemExit(0)

path.write_text(new, encoding="utf-8")
print(f"updated {client} = {ip}")
PY

if git diff --quiet -- "${TFVARS}"; then
  echo "${CLIENT} already ${IP}; nothing to do"
  exit 2
fi

git add -- "${TFVARS}"
git -c core.pager=cat \
  -c user.name="${GIT_AUTHOR_NAME:-home-llm-proxy}" \
  -c user.email="${GIT_AUTHOR_EMAIL:-home-llm-proxy@localhost}" \
  commit -m "allowlist: set ${CLIENT} to ${IP}"
git -c core.pager=cat push --force -u origin "HEAD:${branch}"

if ! command -v gh >/dev/null 2>&1; then
  echo "pushed ${branch} but gh is not installed; install GitHub CLI and run 'gh auth login'." >&2
  exit 1
fi

pr="$(gh pr list --head "${branch}" --base main --state open --json number --jq '.[0].number' || true)"
if [ -z "${pr}" ]; then
  gh pr create \
    --base main \
    --head "${branch}" \
    --title "allowlist: set ${CLIENT} to ${IP}" \
    --body "Public IPv4 for \`${CLIENT}\`. Merge triggers Terraform to refresh the OCI security list."
  pr="$(gh pr view --json number --jq .number)"
fi

if ! gh pr merge "${pr}" --squash --delete-branch; then
  gh pr merge "${pr}" --squash --auto --delete-branch
fi
