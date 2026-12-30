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
#     NetworkManager, no tailscale.
#   * netplan merges every /etc/netplan/*.yaml in lexical order:
#     mappings deep-merge (later files win per key), BUT sequences are
#     CONCATENATED - a nameservers list in a later file is appended to
#     an earlier one, it never replaces it. A drop-in therefore cannot
#     remove the installer file's nameservers; it can only pile on top
#     of them. (This is exactly how 192.168.0.1 + 8.8.8.8 from
#     00-installer-config.yaml shadowed the pair: resolved kept .1 as
#     the current server and answered NXDOMAIN for Pi-hole local
#     records without ever falling through to the pair.)
#   * So this script makes 99-fleet-dns.yaml the SINGLE source of DNS
#     truth: it first strips the interface's nameservers block from
#     every other /etc/netplan/*.yaml (PyYAML surgery; the original is
#     backed up once, as <file>.bak-pre-fleet-dns, only when a file is
#     actually modified), then writes the drop-in.
#   * The drop-in ALSO sets dhcp4-overrides.use-dns=false. On a DHCP
#     host, router-provided DNS arrives via a separate channel (DHCP
#     client -> resolved) and would shadow the pair the same way -
#     resolved never falls through to other servers on a definitive
#     NXDOMAIN answer. This host is static (dhcp4: no), so it is a
#     no-op here, kept so the drop-in stays correct if the host ever
#     moves to DHCP.
#   * Persistence comes from the files on disk (netplan re-applies all
#     files at boot); `netplan apply` runs when anything changed or
#     when resolved does not already show EXACTLY the pair.
#
# Idempotent: safe to re-run; only writes the drop-in / strips foreign
# nameservers when they drifted, then verifies systemd-resolved really
# ended up on EXACTLY the pair. Exits non-zero with diagnostics if it
# did not.
#
# Usage: sudo ./bootstrap.sh                  (runs this as step 09)
#    or: sudo bash scripts/09-dns.sh          (standalone)

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

IFACE="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
if [[ -z "${IFACE}" ]]; then
  echo "ERROR: no default route - cannot determine the interface." >&2
  exit 1
fi

NETPLAN_DIR="${NETPLAN_DIR:-/etc/netplan}"
DROPIN="${NETPLAN_DIR}/99-fleet-dns.yaml"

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

changed=0
if [[ -f "${DROPIN}" ]] && [[ "$(cat "${DROPIN}")" == "${DESIRED}" ]]; then
  echo "Netplan drop-in already in place (${DROPIN})."
else
  printf '%s\n' "${DESIRED}" > "${DROPIN}"
  chmod 600 "${DROPIN}"
  echo "Wrote ${DROPIN}: ${IFACE} nameservers -> Pi-hole pair (DHCP DNS suppressed)"
  changed=1
fi

# netplan CONCATENATES sequences across files: a nameservers block for
# ${IFACE} in any other /etc/netplan/*.yaml is appended to the drop-in's,
# never replaced by it - so the drop-in alone can never win. Strip the
# block from every other file (original kept once as *.bak-pre-fleet-dns)
# and make 99-fleet-dns.yaml the sole DNS source for the interface.
for f in "${NETPLAN_DIR}"/*.yaml; do
  [[ -e "${f}" ]] || continue
  [[ "$(basename "${f}")" == "$(basename "${DROPIN}")" ]] && continue
  if [[ -L "${f}" ]]; then
    echo "note: skipping symlink ${f} - rewriting through a symlink is unsafe" >&2
    continue
  fi
  rc=0
  python3 - "${f}" "${IFACE}" "${f}.bak-pre-fleet-dns" <<'PYEOF' || rc=$?
import os
import shutil
import sys

path, iface, backup = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    import yaml
    with open(path) as fh:
        data = yaml.safe_load(fh)
except Exception:
    sys.exit(2)
if data is None:
    sys.exit(0)
if not isinstance(data, dict):
    sys.exit(2)
net = data.get("network")
if not isinstance(net, dict):
    sys.exit(2)
parent = None
dev = None
for kind in ("ethernets", "wifis", "wlans", "bridges", "bonds", "modems"):
    devs = net.get(kind)
    if isinstance(devs, dict) and isinstance(devs.get(iface), dict):
        parent = devs
        dev = devs[iface]
        break
if parent is None or "nameservers" not in dev:
    sys.exit(0)
del dev["nameservers"]
if not dev:
    del parent[iface]
try:
    if not os.path.exists(backup):
        shutil.copy2(path, backup)
    with open(path, "w") as fh:
        yaml.safe_dump(data, fh, default_flow_style=False, sort_keys=False)
except Exception:
    sys.exit(2)
sys.exit(1)
PYEOF
  case "${rc}" in
    0) ;;
    1)
      echo "Stripped nameservers for ${IFACE} from ${f}; original preserved at ${f}.bak-pre-fleet-dns"
      changed=1
      ;;
    *)
      echo "WARNING: ${f} could not be parsed/modified (python3+pyyaml rc=${rc}) - continuing; the verification below is the gate" >&2
      ;;
  esac
done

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
if (( changed )) || (( ! ok )); then
  if (( changed )); then
    echo "netplan configuration changed - applying..."
  else
    echo "resolved does not show the pair yet - applying netplan..."
  fi
  netplan apply
  ok=0
  for _ in 1 2 3 4 5; do
    if dns_ok; then ok=1; break; fi
    sleep 1
  done
fi
if (( ! ok )); then
  echo "ERROR: systemd-resolved still does not list the pair for ${IFACE}." >&2
  "${RESOLVCTL}" dns "${IFACE}" 2>&1 >&2 || true
  "${RESOLVCTL}" status 2>&1 | head -n 20 >&2 || true
  echo "--- generated networkd config (DNS= lines):" >&2
  grep -H "^DNS=" /run/systemd/network/10-netplan-*.network >&2 2>/dev/null || true
  echo "--- merged netplan view:" >&2
  netplan get 2>&1 | head -n 30 >&2 || true
  exit 1
fi
echo "DNS verified: resolvectl dns ${IFACE} -> Pi-hole pair only"