#!/usr/bin/env bash
set -euo pipefail

# 09-dns.sh - point this host's DNS at the Pi-hole pair (fleet DNS architecture).
#
# Fleet architecture (Dec 2026): every client host resolves through the
# Pi-hole pair GRAHAMICRON (192.168.0.202, HA primary) / BOYLINOCK
# (192.168.0.204, HA secondary). The router stays on Auto/Vodafone and is
# deliberately NOT relied on for DNS.
#
# This step is ALWAYS the LAST bootstrap step on purpose: everything
# before it (apt, git, pip, docker pulls) needs working DNS, so DNS is
# the last thing flipped - never the first.
#
# postgres01 specifics:
#   * Networking is netplan (renderer networkd) + systemd-resolved; no
#     NetworkManager, no tailscale. The installer's
#     /etc/netplan/00-installer-config.yaml is left untouched: netplan
#     deep-merges every /etc/netplan/*.yaml in lexical order (later
#     files win), so the drop-in below - whose name sorts after
#     00-installer-config.yaml - overrides its nameservers without any
#     YAML surgery on the installer file.
#   * The drop-in ALSO sets dhcp4-overrides.use-dns=false. A netplan
#     nameservers list only ADDS static DNS: DHCP-provided DNS from the
#     router (192.168.0.1, 8.8.8.8) arrives via a separate channel and
#     would otherwise remain in systemd-resolved's per-link list,
#     shadowing the pair - resolved never falls through to other
#     servers on a definitive NXDOMAIN answer. use-dns=false makes the
#     pair the ONLY DNS for this link.
#   * Persistence comes from the drop-in itself (netplan re-applies all
#     files at boot); `netplan apply` only runs when resolved does not
#     already show EXACTLY the pair.
#
# Idempotent: safe to re-run; only writes the drop-in when it drifted,
# then verifies systemd-resolved really ended up on EXACTLY the pair.
# Exits non-zero with diagnostics if it did not.
#
# Usage: sudo ./bootstrap.sh                  (runs this as step 09)
#    or: sudo bash scripts/09-dns.sh          (standalone)

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

IFACE="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
if [[ -z "${IFACE}" ]]; then
  echo "ERROR: no default route - cannot determine the interface." >&2
  exit 1
fi

DROPIN="/etc/netplan/99-fleet-dns.yaml"

read -r -d '' DESIRED <<EOF || true
network:
  version: 2
  ethernets:
    ${IFACE}:
      nameservers:
        addresses: [192.168.0.202, 192.168.0.204]
      dhcp4-overrides:
        use-dns: false
EOF

if [[ -f "${DROPIN}" ]] && [[ "$(cat "${DROPIN}")" == "${DESIRED}" ]]; then
  echo "Netplan drop-in already in place (${DROPIN})."
else
  printf '%s\n' "${DESIRED}" > "${DROPIN}"
  chmod 600 "${DROPIN}"
  echo "Wrote ${DROPIN}: ${IFACE} nameservers -> Pi-hole pair (DHCP DNS suppressed)"
fi

RESOLVCTL="$(command -v resolvectl || echo /usr/sbin/resolvectl)"

dns_ok() {
  local out rest servers
  out="$("${RESOLVCTL}" dns "${IFACE}" 2>/dev/null || true)"
  # Exact match: the link must use ONLY the pair. Any extra server
  # (e.g. router DHCP DNS) shadows it, since resolved does not fall
  # through to other servers on a definitive NXDOMAIN answer.
  # resolvectl prints one line: "Link N (iface): srv1 srv2 ..."
  if [[ "${out}" == *": "* ]]; then
    rest="${out#*: }"
  else
    rest=""
  fi
  servers="$(tr -s '[:space:]' '\n' <<<"${rest}" | sed '/^$/d' | sort | paste -sd',' -)"
  [[ "${servers}" == "192.168.0.202,192.168.0.204" ]]
}

ok=0
for _ in 1 2 3; do
  if dns_ok; then ok=1; break; fi
  sleep 1
done
if (( ! ok )); then
  echo "resolved does not show the pair yet - applying netplan..."
  netplan apply
  for _ in 1 2 3 4 5; do
    if dns_ok; then ok=1; break; fi
    sleep 1
  done
fi
if (( ! ok )); then
  echo "ERROR: systemd-resolved still does not list the pair for ${IFACE}." >&2
  "${RESOLVCTL}" dns "${IFACE}" 2>&1 >&2 || true
  "${RESOLVCTL}" status 2>&1 | head -n 20 >&2 || true
  exit 1
fi
echo "DNS verified: resolvectl dns ${IFACE} -> Pi-hole pair only"