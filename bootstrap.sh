#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${REPO_DIR}/config.env"

if [[ ! -f "${CONFIG_FILE}" ]]; then
  echo "ERROR: ${CONFIG_FILE} not found. Copy config.env.example to config.env first."
  exit 1
fi

# config.env holds secrets (SMTP key, DDNS token, Pi-hole password). Git cannot
# track modes on a gitignored file, so every bootstrap re-locks it: a file left
# group/world readable is tightened to 600 (owner read/write only).
_cmode="$(stat -c '%a' "${CONFIG_FILE}" 2>/dev/null || echo '?')"
case "${_cmode}" in
  600|400) ;;
  *)
    if chmod 600 "${CONFIG_FILE}" 2>/dev/null; then
      echo "config.env: mode ${_cmode} -> 600 (secrets file, owner-only)"
    else
      echo "WARNING: ${CONFIG_FILE} is mode ${_cmode} and could not be re-locked" >&2
      echo "         fix: chmod 600 ${CONFIG_FILE}" >&2
    fi
    ;;
esac

# shellcheck source=/dev/null
source "${CONFIG_FILE}"
export REPO_DIR CONFIG_FILE
# Optional pg-monitor / pg-exporter settings (see config.env.example);
# exported so the step scripts see them even when config.env leaves them
# unset.
export PG_MONITOR_PASSWORD PG_MONITOR_HOSTS PG_EXPORTER_PASSWORD

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo: sudo ./bootstrap.sh"
  exit 1
fi

run_step() {
  local script="${REPO_DIR}/scripts/$1"
  echo "=== Running $1 ==="
  bash "${script}"
  echo "=== Finished $1 ==="
}

run_step "01-user.sh"
run_step "02-code.sh"
run_step "03-venv.sh"
run_step "04-config.sh"
run_step "05-service.sh"
run_step "06-pg-monitor.sh"
run_step "07-node-exporter.sh"
run_step "08-pg-exporter.sh"
# DNS is ALWAYS the last step: everything above needs working DNS, and
# the flip itself must not be able to break the install that precedes it.
run_step "09-dns.sh"

echo "postgres01 healthmob bootstrap complete. Verify with: sudo ./audit.sh"
