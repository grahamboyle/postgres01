#!/usr/bin/env bash
set -euo pipefail

# Render /etc/healthmob/config.yaml from the repo template. Never overwrites
# an existing config - delete it and re-run bootstrap (or edit it directly).

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CONFIG_FILE="${CONFIG_FILE:-${REPO_DIR}/config.env}"
if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck source=/dev/null
  source "${CONFIG_FILE}"
fi

CONF_DIR=/etc/healthmob
CONF="${CONF_DIR}/config.yaml"
TEMPLATE="${REPO_DIR}/configs/config.yaml.in"

: "${HEALTHMOB_SMTP_PASSWORD:=}"

mkdir -p "${CONF_DIR}"
chown root:healthmob "${CONF_DIR}"
chmod 0750 "${CONF_DIR}"

if [[ -f "${CONF}" ]]; then
  echo "Keeping existing ${CONF} (delete it and re-run bootstrap to re-render)."
else
  tmp="$(mktemp)"
  sed -e "s|__SMTP_PASSWORD__|${HEALTHMOB_SMTP_PASSWORD}|g" "${TEMPLATE}" > "${tmp}"
  install -m 0640 -o root -g healthmob "${tmp}" "${CONF}"
  rm -f "${tmp}"
  touch /run/healthmob-config-rendered
  echo "Rendered ${CONF} (root:healthmob 0640)"
  if [[ -z "${HEALTHMOB_SMTP_PASSWORD}" ]]; then
    echo "WARNING: HEALTHMOB_SMTP_PASSWORD is empty - alert emails will fail" >&2
    echo "         until it is set in config.env and this file is re-rendered." >&2
  fi
fi
