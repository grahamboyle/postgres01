#!/usr/bin/env bash
set -euo pipefail

# Install/refresh the healthmob systemd unit and (re)start the service.

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
UNIT_SRC="${REPO_DIR}/systemd/healthmob.service"
UNIT_DST=/etc/systemd/system/healthmob.service

if [[ ! -x /opt/healthmob/venv/bin/python ]]; then
  echo "ERROR: venv missing - run scripts/03-venv.sh first." >&2
  exit 1
fi
if [[ ! -f /opt/healthmob/src/runner.py ]]; then
  echo "ERROR: /opt/healthmob/src/runner.py missing - run scripts/02-code.sh first." >&2
  exit 1
fi

# Port sanity: 8899 must be free (or held by healthmob itself), else the
# /status server silently fails to bind and peers cannot poll this node.
if command -v ss >/dev/null 2>&1 && ss -Htln 'sport = :8899' 2>/dev/null | grep -q .; then
  echo "WARNING: port 8899 is already in use:" >&2
  ss -tlnp 'sport = :8899' 2>/dev/null | tail -n +2 >&2 || true
  echo "         healthmob's /status server will not bind while that persists." >&2
fi

changed=0
if [[ ! -f "${UNIT_DST}" ]] || ! cmp -s "${UNIT_SRC}" "${UNIT_DST}"; then
  install -m 0644 "${UNIT_SRC}" "${UNIT_DST}"
  changed=1
  echo "Installed ${UNIT_DST}"
fi
[[ "${changed}" == "1" ]] && systemctl daemon-reload

systemctl enable healthmob.service >/dev/null 2>&1 || true

need_restart=0
[[ "${changed}" == "1" || -f /run/healthmob-config-rendered ]] && need_restart=1
systemctl is-active --quiet healthmob.service || need_restart=1

if [[ "${need_restart}" == "1" ]]; then
  rm -f /run/healthmob-config-rendered
  systemctl restart healthmob.service
  echo "healthmob.service restarted"
else
  echo "healthmob.service unchanged and running"
fi

echo -n "Waiting for /status on port 8899"
up=0
for _ in $(seq 1 30); do
  if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/8899" 2>/dev/null; then
    echo " ... up."
    up=1
    break
  fi
  echo -n "."
  sleep 1
done
if [[ "${up}" != "1" ]]; then
  echo >&2
  echo "ERROR: healthmob did not open port 8899 within 30s. Last log lines:" >&2
  journalctl -u healthmob.service -n 15 --no-pager >&2 || true
  exit 1
fi

echo
echo "healthmob deployed:"
echo "  status:  curl -s http://127.0.0.1:8899/status"
echo "  logs:    journalctl -u healthmob.service -f"
echo "  config:  /etc/healthmob/config.yaml (0640 root:healthmob)"
