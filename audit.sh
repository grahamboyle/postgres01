#!/usr/bin/env bash
# audit.sh - verify the healthmob deployment on postgres01 matches the repo.
#
# READ-ONLY: this script makes no changes.
#
# Usage:  sudo ./audit.sh
# Exit:   0 = no failures, 1 = one or more failures, 2 = config.env missing
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${REPO_DIR}/config.env"

if [[ ! -f "${CONFIG_FILE}" ]]; then
  echo "ERROR: ${CONFIG_FILE} not found. Copy config.env.example to config.env first."
  exit 2
fi
# shellcheck source=/dev/null
source "${CONFIG_FILE}"

NODE_ID="postgres01"
HOST_IP="192.168.0.160"
VENV_PY=/opt/healthmob/venv/bin/python
CONF=/etc/healthmob/config.yaml
UNIT_DST=/etc/systemd/system/healthmob.service

PASS=0; FAIL=0; WARN=0; SKIP=0
if [[ -t 1 ]]; then
  G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; B=$'\033[1m'; N=$'\033[0m'
else
  G=""; R=""; Y=""; B=""; N=""
fi
section() { printf '\n%s\n' "${B}== $* ==${N}"; }
pass() { echo "  ${G}[ok]${N}   $*"; PASS=$((PASS+1)); }
fail() { echo "  ${R}[FAIL]${N} $*"; FAIL=$((FAIL+1)); }
warn() { echo "  ${Y}[warn]${N} $*"; WARN=$((WARN+1)); }
skip() { echo "  ${Y}[skip]${N} $*"; SKIP=$((SKIP+1)); }
have() { command -v "$1" >/dev/null 2>&1; }

if [[ "${EUID}" -ne 0 ]]; then
  warn "not running as root - systemd/journal/port-owner checks may be inaccurate"
fi

# ------------------------------------------------------------- 0. config.env
section "0. config.env"
if [[ -n "${HEALTHMOB_SMTP_PASSWORD:-}" ]]; then
  pass "HEALTHMOB_SMTP_PASSWORD is set"
else
  warn "HEALTHMOB_SMTP_PASSWORD empty - alert emails are disabled"
fi

# ---------------------------------------------------------------- 1. user
section "1. service user"
if getent passwd healthmob >/dev/null; then
  pass "user healthmob exists ($(getent passwd healthmob | cut -d: -f3))"
  shell="$(getent passwd healthmob | cut -d: -f7)"
  [[ "${shell}" == *nologin* ]] && pass "shell is nologin" || warn "shell is ${shell} (expected nologin)"
  if su -s /bin/sh healthmob -c "ping -c1 -W2 127.0.0.1" >/dev/null 2>&1; then
    pass "ping works as healthmob"
  else
    fail "ping FAILS as healthmob - ping checks will alert (see scripts/01-user.sh)"
  fi
else
  fail "user healthmob missing - run sudo ./bootstrap.sh"
fi

# ---------------------------------------------------------------- 2. code
section "2. code (/opt/healthmob/src)"
if [[ -f /opt/healthmob/src/runner.py ]]; then
  pass "runner.py present"
  if [[ -d /opt/healthmob/src/.git ]]; then
    head="$(git -C /opt/healthmob/src log --oneline -1 2>/dev/null || echo '?')"
    pass "git checkout: ${head}"
  else
    warn "no .git - code was copied, cannot report version or pull updates"
  fi
  if [[ -L /opt/healthmob/src/config.yaml ]]; then
    tgt="$(readlink /opt/healthmob/src/config.yaml)"
    [[ "${tgt}" == "/etc/healthmob/config.yaml" ]] && pass "config.yaml symlink -> /etc/healthmob/config.yaml" \
      || warn "config.yaml symlink points to ${tgt}"
  else
    fail "missing /opt/healthmob/src/config.yaml symlink (runner loads config from its own dir)"
  fi
else
  fail "/opt/healthmob/src/runner.py missing - run sudo ./bootstrap.sh"
fi

# ---------------------------------------------------------------- 3. venv
section "3. venv (/opt/healthmob/venv)"
if [[ -x "${VENV_PY}" ]]; then
  if out="$("${VENV_PY}" -c 'import yaml, psutil; print(yaml.__version__, psutil.__version__)' 2>&1)"; then
    pass "venv imports yaml+psutil (${out})"
  else
    fail "venv python cannot import yaml/psutil: ${out}"
  fi
else
  fail "venv python missing - run sudo ./bootstrap.sh"
fi

# --------------------------------------------------------------- 4. config
section "4. config (/etc/healthmob/config.yaml)"
if [[ -f "${CONF}" ]]; then
  pass "config present"
  perms="$(stat -c %a "${CONF}" 2>/dev/null || echo '?')"
  owner="$(stat -c %U:%G "${CONF}" 2>/dev/null || echo '?')"
  [[ "${perms}" == "640" ]] && pass "mode 640" || warn "mode ${perms} (expected 640)"
  [[ "${owner}" == "root:healthmob" ]] && pass "owner root:healthmob" || warn "owner ${owner} (expected root:healthmob)"
  # Multi-line single-quoted python (no heredoc: heredocs inside $() do not
  # parse reliably). The python code must contain no single quotes.
  if [[ -x "${VENV_PY}" ]] && out="$("${VENV_PY}" -c '
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1])) or {}
mob = cfg.get("mob") or {}
node = mob.get("node_id")
assert node == sys.argv[2], "node_id mismatch: %r != %r" % (node, sys.argv[2])
hosts = cfg.get("hosts") or []
peers = mob.get("peers") or {}
assert len(hosts) == 8, "expected 8 hosts, got %d" % len(hosts)
assert len(peers) == 7, "expected 7 peers, got %d" % len(peers)
pw = (cfg.get("alerting") or {}).get("smtp_password") or ""
ra = (cfg.get("alerting") or {}).get("realert_interval_hours")
print("node_id=%s interval=%s realert_h=%s hosts=%d peers=%d smtp=%s" % (node, mob.get("interval"), ra, len(hosts), len(peers), "set" if pw else "EMPTY"))
' "${CONF}" "${NODE_ID}" 2>&1)"; then
    pass "config parses; ${out}"
    [[ "${out}" == *"smtp=EMPTY"* ]] && warn "smtp_password empty in rendered config - alert emails disabled (set HEALTHMOB_SMTP_PASSWORD in config.env, rm ${CONF}, re-run bootstrap)"
  elif [[ -x "${VENV_PY}" ]]; then
    fail "config parse/validate failed: ${out}"
  else
    skip "cannot validate config (venv missing)"
  fi
else
  fail "config missing - run sudo ./bootstrap.sh"
fi

# ------------------------------------------------------------- 5. service
section "5. systemd unit"
if [[ -f "${UNIT_DST}" ]]; then
  if cmp -s "${REPO_DIR}/systemd/healthmob.service" "${UNIT_DST}"; then
    pass "unit matches repo template"
  else
    warn "unit differs from repo template - re-run sudo ./bootstrap.sh"
  fi
  systemctl is-enabled --quiet healthmob.service 2>/dev/null && pass "enabled" || fail "not enabled"
  systemctl is-active --quiet healthmob.service 2>/dev/null && pass "active" || fail "not active (journalctl -u healthmob -n 20)"
else
  fail "unit missing - run sudo ./bootstrap.sh"
fi

# -------------------------------------------------------------- 6. runtime
section "6. runtime (port 8899 / /status)"
if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/8899" 2>/dev/null; then
  pass "port 8899 listening"
  if [[ -x "${VENV_PY}" ]] && out="$("${VENV_PY}" -c '
import json, time, urllib.request
d = json.loads(urllib.request.urlopen("http://127.0.0.1:8899/status", timeout=3).read())
checks = d.get("checks", [])
bad = [c for c in checks if not c.get("success", True)]
age = time.time() - d.get("timestamp", 0)
print("status=%s checks=%d last_cycle_age=%.0fs" % (d.get("status"), len(checks), age))
for c in bad:
    print("  degraded: %s %s: %s" % (c.get("host_name"), c.get("type"), str(c.get("msg"))[:100]))
' 2>&1)"; then
    pass "/status: ${out}"
    grep -q "degraded:" <<<"${out}" && warn "current failures listed above (may be blacked-out or throttled)"
  else
    warn "port open but /status unreadable: ${out:-?}"
  fi
else
  fail "port 8899 not listening - is healthmob running?"
fi

# --------------------------------------------------------------- 7. journal
section "7. recent journal errors"
if have journalctl; then
  if errs="$(journalctl -u healthmob.service -p err --since "-24h" --no-pager -q 2>/dev/null | tail -n 5)"; then
    if [[ -n "${errs}" ]]; then
      warn "recent err-level journal entries:"
      echo "${errs}" | sed 's/^/         /'
    else
      pass "no err-level entries in the last 24h"
    fi
  else
    skip "journal not readable (run with sudo)"
  fi
else
  skip "journalctl not available"
fi

# ------------------------------------------------- 8. pg monitor role
section "8. PostgreSQL read-only monitor role (ai-pg-monitor)"
PGSQL() { runuser -u postgres -- psql -XAt -d postgres -c "$1" 2>/dev/null; }
if [[ "$(id -u)" -ne 0 ]]; then
  skip "not root - cannot run checks as postgres (sudo ./audit.sh)"
elif ! PGSQL "SELECT 1" >/dev/null; then
  fail "cannot connect to PostgreSQL as postgres - is the 18/main cluster running?"
else
  if [[ "$(PGSQL "SELECT count(*) FROM pg_roles WHERE rolname = 'ai-pg-monitor'")" == "1" ]]; then
    pass "role ai-pg-monitor exists"
    login_ok="$(PGSQL "SELECT rolcanlogin AND NOT rolsuper AND NOT rolreplication FROM pg_roles WHERE rolname = 'ai-pg-monitor'")"
    [[ "${login_ok}" == "t" ]] && pass "login role, no super/replication" \
      || fail "role attributes wrong (expected login=t, super=f, repl=f)"
    memberships="$(PGSQL "SELECT count(*) FROM pg_auth_members am JOIN pg_roles m ON m.oid = am.roleid JOIN pg_roles g ON g.oid = am.member WHERE g.rolname = 'ai-pg-monitor' AND m.rolname IN ('pg_read_all_data','pg_monitor')")"
    [[ "${memberships}" == "2" ]] && pass "member of pg_read_all_data + pg_monitor" \
      || fail "expected membership in pg_read_all_data + pg_monitor, found ${memberships}/2"
    ro_ok="$(PGSQL "SELECT count(*) FROM pg_db_role_setting s JOIN pg_roles r ON r.oid = s.setrole WHERE r.rolname = 'ai-pg-monitor' AND array_to_string(s.setconfig, ',') LIKE '%default_transaction_read_only=on%'")"
    [[ "${ro_ok}" == "1" ]] && pass "default_transaction_read_only = on" \
      || fail "default_transaction_read_only not set on the role"
  else
    fail "role ai-pg-monitor missing - run sudo ./bootstrap.sh"
  fi
  bad_lines="$(PGSQL "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL")"
  [[ "${bad_lines}" == "0" ]] && pass "pg_hba.conf parses cleanly (0 bad lines)" \
    || fail "pg_hba.conf has ${bad_lines} unparseable line(s) - reload was rejected"
  # user_name is a text[] in pg_hba_file_rules (a rule can list several
  # users), so use array overlap, not equality.
  hba_rules="$(PGSQL "SELECT count(*) FROM pg_hba_file_rules WHERE 'ai-pg-monitor' = ANY(user_name) AND error IS NULL")"
  want_hosts="${PG_MONITOR_HOSTS:-192.168.0.205/32 100.105.155.46/32}"
  read -r -a want_arr <<< "${want_hosts}"
  if [[ "${hba_rules}" -ge "${#want_arr[@]}" ]]; then
    pass "pg_hba has ${hba_rules} rule(s) for ai-pg-monitor (want >= ${#want_arr[@]})"
  else
    fail "pg_hba has only ${hba_rules} rule(s) for ai-pg-monitor (want >= ${#want_arr[@]}): ${want_hosts}"
  fi
  [[ -f /root/pg-monitor-password ]] && warn "/root/pg-monitor-password exists - generated password still on disk; ensure monitoring hosts have it in ~/.pgpass" || true
fi

printf '\n%s\n' "${B}== summary ==${N}"
echo "  pass: ${PASS}  fail: ${FAIL}  warn: ${WARN}  skip: ${SKIP}"
[[ "${FAIL}" -eq 0 ]] && exit 0 || exit 1
