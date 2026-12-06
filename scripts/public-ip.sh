#!/usr/bin/env bash
# Public IPv4 lookup shared by update-ip.sh and server-agent.sh.
# Source it for public_ipv4/is_ipv4, or run it directly to print your IPv4.

IP_CHECK_URLS="${IP_CHECK_URLS:-https://checkip.amazonaws.com https://api.ipify.org https://ifconfig.me/ip}"

is_ipv4() {
  [[ "${1:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

# Each endpoint gets one short try; the first valid IPv4 answer wins.
public_ipv4() {
  local url ip
  # shellcheck disable=SC2086 # IP_CHECK_URLS is a space-separated list
  for url in ${IP_CHECK_URLS}; do
    ip="$(curl -4 -fsS --max-time 10 "${url}" 2>/dev/null | tr -d '[:space:]')" || continue
    if is_ipv4 "${ip}"; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done
  echo "no IPv4 answer from: ${IP_CHECK_URLS}" >&2
  return 1
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  set -euo pipefail
  public_ipv4
fi
