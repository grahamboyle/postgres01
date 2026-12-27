#!/usr/bin/env bash
set -euo pipefail

# 07-node-exporter.sh - install Prometheus node_exporter as a native systemd
# service exposing host metrics (CPU, memory, disk, network, filesystems,
# temperatures) on :9100 for boylerod's Prometheus to scrape over the LAN.
#
# Called by bootstrap.sh as root. The binary is pinned to an exact release
# with per-arch sha256 checksums; the download is skipped when the installed
# binary already matches the pin.
#
# Idempotent: safe to re-run.

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

NE_VERSION="v1.13.1"
NE_PORT=9100
NE_BIN=/usr/local/bin/node_exporter
NE_USER=node-exporter
UNIT_SRC="${REPO_DIR}/systemd/node_exporter.service"
UNIT_DST=/etc/systemd/system/node_exporter.service

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo (via bootstrap.sh): sudo ./bootstrap.sh" >&2
  exit 1
fi

# ------------------------------------------------------------- arch mapping
case "$(uname -m)" in
  x86_64)  NE_ARCH=amd64 ;;
  aarch64) NE_ARCH=arm64 ;;
  armv7l)  NE_ARCH=armv7 ;;
  armv6l)  NE_ARCH=armv6 ;;
  *)
    echo "ERROR: unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac

# sha256 of the pinned node_exporter v1.13.1 release assets, per arch.
declare -A NE_SHA256=(
  [amd64]="5c00c5234f1ee45900b25539a5a0ab82146a098c15c16a4ec3bc855b597a6477"
  [arm64]="96d82b3b261803f89815b325601cbbc58f49cd8265617bfde1527211934bdd48"
  [armv7]="a8b57fa16b003f98d9fc3deb4d5f3b12fb10cb0776d274f742be6e5ee07f30dc"
  [armv6]="0fc0fbe61e221b5ab40ef0c0b1fbda671566a23ba321f1bae386e48347b52a22"
)

fetch() { # <url> <dest> - curl preferred, wget fallback
  local url="$1" dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "${dest}" "${url}"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "${dest}" "${url}"
  else
    echo "ERROR: neither curl nor wget available - cannot download node_exporter" >&2
    exit 1
  fi
}

# ------------------------------------------------------------ binary install
BIN_CHANGED=0
NE_VER="${NE_VERSION#v}"
if [[ -x "${NE_BIN}" ]] && "${NE_BIN}" --version 2>/dev/null | grep -q "version ${NE_VER}"; then
  echo "node_exporter ${NE_VERSION} (${NE_ARCH}) already installed - nothing to download"
else
  TARBALL="node_exporter-${NE_VER}.linux-${NE_ARCH}.tar.gz"
  URL="https://github.com/prometheus/node_exporter/releases/download/${NE_VERSION}/${TARBALL}"
  tmp="$(mktemp -d)"
  trap 'rm -rf "${tmp}"' EXIT
  echo "Downloading ${URL}"
  fetch "${URL}" "${tmp}/${TARBALL}"
  echo "${NE_SHA256[${NE_ARCH}]}  ${tmp}/${TARBALL}" | sha256sum -c - >/dev/null
  echo "sha256 verified"
  tar -xzf "${tmp}/${TARBALL}" -C "${tmp}"
  install -m 0755 "${tmp}/node_exporter-${NE_VER}.linux-${NE_ARCH}/node_exporter" "${NE_BIN}"
  BIN_CHANGED=1
  echo "Installed ${NE_BIN} (${NE_VERSION}, ${NE_ARCH})"
fi

# ------------------------------------------------------------- service user
# System user (uid < 1000) is fine here: unlike healthmob, node_exporter
# never runs ping, so ping_group_range does not matter.
if ! getent passwd "${NE_USER}" >/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin "${NE_USER}"
  echo "Created user ${NE_USER}"
else
  echo "User ${NE_USER} already exists"
fi

# ----------------------------------------------------------- systemd unit
# Port sanity: 9100 must be free (or held by node_exporter itself), else the
# exporter silently fails to bind and boylerod's Prometheus scrapes nothing.
if command -v ss >/dev/null 2>&1 && ss -Htln "sport = :${NE_PORT}" 2>/dev/null | grep -q .; then
  echo "WARNING: port ${NE_PORT} is already in use:" >&2
  ss -tlnp "sport = :${NE_PORT}" 2>/dev/null | tail -n +2 >&2 || true
  echo "         node_exporter will not bind while that persists." >&2
fi

changed=0
if [[ ! -f "${UNIT_DST}" ]] || ! cmp -s "${UNIT_SRC}" "${UNIT_DST}"; then
  install -m 0644 "${UNIT_SRC}" "${UNIT_DST}"
  changed=1
  echo "Installed ${UNIT_DST}"
fi
[[ "${changed}" == "1" ]] && systemctl daemon-reload

systemctl enable node_exporter.service >/dev/null 2>&1 || true

need_restart=0
[[ "${changed}" == "1" || "${BIN_CHANGED}" == "1" ]] && need_restart=1
systemctl is-active --quiet node_exporter.service || need_restart=1

if [[ "${need_restart}" == "1" ]]; then
  systemctl restart node_exporter.service
  echo "node_exporter.service restarted"
else
  echo "node_exporter.service unchanged and running"
fi

# --------------------------------------------------------------- readiness
echo -n "Waiting for node_exporter on port ${NE_PORT}"
up=0
for _ in $(seq 1 30); do
  if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${NE_PORT}" 2>/dev/null; then
    echo " ... up."
    up=1
    break
  fi
  echo -n "."
  sleep 1
done
if [[ "${up}" != "1" ]]; then
  echo >&2
  echo "ERROR: node_exporter did not open port ${NE_PORT} within 30s. Last log lines:" >&2
  journalctl -u node_exporter.service -n 15 --no-pager >&2 || true
  exit 1
fi

if command -v curl >/dev/null 2>&1; then
  # Capture before grepping: `curl | grep -q` lets grep exit on the first
  # match and kill curl with EPIPE (rc 23); under pipefail a healthy
  # exporter would then look broken. Body (~68 KB) > 64 KB pipe buffer.
  ne_metrics="$(curl -fsS -m 5 "http://127.0.0.1:${NE_PORT}/metrics" 2>/dev/null || true)"
  if ! grep -q '^node_exporter_build_info' <<<"${ne_metrics}"; then
    echo "WARNING: port ${NE_PORT} is open but node_exporter_build_info is missing from /metrics." >&2
  fi
fi

echo
echo "node_exporter deployed:"
echo "  metrics: http://<this-host>:${NE_PORT}/metrics  (LAN - scraped by boylerod's Prometheus)"
echo "  logs:    journalctl -u node_exporter.service -f"
