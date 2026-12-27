#!/usr/bin/env bash
set -euo pipefail

# 08-pg-exporter.sh - install prometheus-community's postgres_exporter as a
# native systemd service on :9187, plus the dedicated stats-only PostgreSQL
# role it connects with.
#
# The role ("postgres_exporter") is deliberately NEW and separate from
# "ai-pg-monitor" (step 06): it receives pg_monitor ONLY - pg_stat_* views,
# configuration settings, pg_stat_statements - and NOT pg_read_all_data, so
# Prometheus can never read application tables through it. The audit
# actively asserts that pg_read_all_data membership is absent.
#
# pg_hba rules are localhost-only (the exporter runs on this VM), so the
# DB password never leaves this host.
#
# Called by bootstrap.sh as root; all psql and pg_hba edits are delegated to
# the postgres OS user (peer auth over the Unix socket), same as
# 06-pg-monitor.sh.
#
# Idempotent: safe to re-run. The role password is only set when the role is
# first created; if PG_EXPORTER_PASSWORD is empty at that point a random one
# is generated and written to /root/pg-exporter-password (0600). The
# exporter's DSN lives in /etc/postgres_exporter.env (0640 root:
# postgres_exporter), consumed by the systemd unit via EnvironmentFile -
# re-runs never rewrite it once it exists.
#
# Order matters: the service user/group (step 2) is created BEFORE the DSN
# file (step 3) is chowned to it - on a fresh host the group does not exist
# yet, and chown to a missing group aborts the script under set -e.

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

PE_VERSION="v0.21.1"
PE_SHA256="02f316da4e9e409749d6f3b25102d3561cb408023110f3653f6514548926ff0c"
PE_ARCH="amd64"                      # postgres01 is x86_64; pinned asset
PG_ROLE="postgres_exporter"          # fixed name - boylerod's scrape depends on it
PG_PORT=5433                         # PostgreSQL listens here (not the 5432 default)
PE_BIN=/usr/local/bin/postgres_exporter
PE_PORT=9187
PE_USER=postgres_exporter
ENV_FILE=/etc/postgres_exporter.env
PW_FILE=/root/pg-exporter-password
UNIT_SRC="${REPO_DIR}/systemd/postgres_exporter.service"
UNIT_DST=/etc/systemd/system/postgres_exporter.service

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo (via bootstrap.sh): sudo ./bootstrap.sh" >&2
  exit 1
fi

# psql as the postgres OS user over the local Unix socket (same as step 06)
PSQL() { runuser -u postgres -- psql -X -q -v ON_ERROR_STOP=1 "$@"; }

fetch() { # <url> <dest> - curl preferred, wget fallback
  local url="$1" dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "${dest}" "${url}"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "${dest}" "${url}"
  else
    echo "ERROR: neither curl nor wget available - cannot download postgres_exporter" >&2
    exit 1
  fi
}

# ------------------------------------------------------- 1. DB role + grants
PG_EXPORTER_PASSWORD="${PG_EXPORTER_PASSWORD:-}"
ROLE_EXISTS="$(PSQL -At -d postgres -c "SELECT count(*) FROM pg_roles WHERE rolname = '${PG_ROLE}'")"
GENERATED=0
if [[ "${ROLE_EXISTS}" == "0" && -z "${PG_EXPORTER_PASSWORD}" ]]; then
  if ! command -v openssl >/dev/null 2>&1; then
    echo "ERROR: role does not exist and PG_EXPORTER_PASSWORD is empty; install openssl or set PG_EXPORTER_PASSWORD in config.env" >&2
    exit 1
  fi
  PG_EXPORTER_PASSWORD="$(openssl rand -hex 16)"
  GENERATED=1
fi

echo "== 1. Role ${PG_ROLE} (pg_monitor only - no application-data access) =="
# Create only when missing, so re-runs never touch an existing password.
# The password goes in via stdin (heredoc), never as a command-line
# argument, so it is not visible in the process list.
if [[ "${ROLE_EXISTS}" == "0" ]]; then
  pw_esc="${PG_EXPORTER_PASSWORD//\'/\'\'}"
  PSQL -d postgres <<SQL
CREATE ROLE "${PG_ROLE}" LOGIN PASSWORD '${pw_esc}'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
  CONNECTION LIMIT 4;
SQL
  echo "role ${PG_ROLE} created"
else
  echo "role ${PG_ROLE} already exists - password left unchanged"
fi

PSQL -d postgres <<SQL
-- pg_monitor ONLY: pg_stat_* views, all configuration settings, and
-- pg_stat_statements. Deliberately NO pg_read_all_data: this role must
-- never see application table data. The audit (section 10) asserts that
-- membership is absent.
GRANT pg_monitor TO "${PG_ROLE}";

-- Defence in depth (same as ai-pg-monitor): the role physically cannot
-- write even if grants are added by mistake later.
ALTER ROLE "${PG_ROLE}" SET default_transaction_read_only = on;
SQL

# ------------------------------------------------------- 2. service user
# Created BEFORE the DSN file: that file is chowned to this user's group,
# and on a fresh host the group does not exist yet - chown to a missing
# group fails, and set -e would abort the whole script here.
if ! getent passwd "${PE_USER}" >/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin "${PE_USER}"
  echo "Created user ${PE_USER}"
else
  echo "User ${PE_USER} already exists"
fi

# ------------------------------------------------------ 3. exporter DSN file
# Written once; re-runs never overwrite it (the role password cannot be
# read back from the database - it is stored hashed).
echo "== 3. Exporter environment (${ENV_FILE}) =="
if [[ ! -f "${ENV_FILE}" ]]; then
  if [[ -z "${PG_EXPORTER_PASSWORD}" ]]; then
    # Password not provided and role password is stored hashed in the DB -
    # the only recoverable source is the generated-password file.
    if [[ -f "${PW_FILE}" ]]; then
      PG_EXPORTER_PASSWORD="$(cat "${PW_FILE}")"
      echo "NOTE: ${ENV_FILE} missing - using password from ${PW_FILE}."
    else
      echo "ERROR: ${ENV_FILE} and ${PW_FILE} are both missing and the role already" >&2
      echo "       exists, so the password cannot be recovered. Either set" >&2
      echo "       PG_EXPORTER_PASSWORD in config.env and re-run, or rotate the role:" >&2
      echo "         sudo -u postgres psql -c \"ALTER ROLE ${PG_ROLE} PASSWORD '...';\"" >&2
      exit 1
    fi
  fi
  umask 077
  # sslmode=disable: loopback only, never leaves the VM. '&' in a password
  # must be percent-encoded in a URI; generated passwords are hex, but be
  # safe for user-provided ones.
  printf 'DATA_SOURCE_NAME=postgres://%s:%s@127.0.0.1:%s/postgres?sslmode=disable\n' \
         "${PG_ROLE}" "${PG_EXPORTER_PASSWORD//\&/%26}" "${PG_PORT}" > "${ENV_FILE}"
  chown "root:${PE_USER}" "${ENV_FILE}"
  chmod 0640 "${ENV_FILE}"
  echo "wrote ${ENV_FILE} (0640 root:${PE_USER})"
else
  echo "${ENV_FILE} already exists - left unchanged"
fi
# Ensure ownership/mode even on re-runs.
chown "root:${PE_USER}" "${ENV_FILE}"
chmod 0640 "${ENV_FILE}"

if [[ "${GENERATED}" == "1" ]]; then
  umask 077
  printf '%s\n' "${PG_EXPORTER_PASSWORD}" > "${PW_FILE}"
  chmod 600 "${PW_FILE}"
  echo "NOTE: generated password for ${PG_ROLE} written to ${PW_FILE} (0600)."
  echo "      It is NOT stored in this repo. Delete after confirming the"
  echo "      exporter works, or keep for password rotation reference."
fi

# ------------------------------------------------------- 4. pg_hba (local)
echo "== 4. pg_hba.conf: localhost-only rules for ${PG_ROLE} =="
HBA_FILE="$(PSQL -At -d postgres -c "SHOW hba_file")"

# Remove ANY existing host rules for this role, including non-localhost
# ones: the exporter runs on this VM, remote access is a security
# regression and must not survive re-runs. (Comment/marker lines are not
# matched because they do not start with 'host'.)
runuser -u postgres -- sed -i -E "/^host[[:space:]]+all[[:space:]]+${PG_ROLE}[[:space:]]/d" "${HBA_FILE}"

# Make sure the file ends with a newline so appends can't glue to the last rule
runuser -u postgres -- bash -c 'if [[ -n "$(tail -c1 "$1")" ]]; then echo >> "$1"; fi' _ "${HBA_FILE}"

HBA_MARKER="# ${PG_ROLE} stats-only exporter (managed by postgres01 repo scripts/08-pg-exporter.sh)"
if ! grep -qF "${PG_ROLE} stats-only exporter" "${HBA_FILE}"; then
  echo "${HBA_MARKER}" >> "${HBA_FILE}"
fi

for h in "127.0.0.1/32" "::1/128"; do
  echo "host    all    ${PG_ROLE}    ${h}    scram-sha-256" >> "${HBA_FILE}"
  echo "rule added: ${h}"
done

PSQL -d postgres -c "SELECT pg_reload_conf();" >/dev/null
sleep 1
BAD_LINES="$(PSQL -At -d postgres -c "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL")"
if [[ "${BAD_LINES}" != "0" ]]; then
  echo "ERROR: pg_hba.conf has ${BAD_LINES} unparseable line(s) - the reload was REJECTED." >&2
  echo "Check: sudo tail /var/log/postgresql/postgresql-18-main.log" >&2
  exit 1
fi
echo "configuration reloaded and verified (0 bad lines)"

# ---------------------------------------------------- 5. exporter binary
echo "== 5. postgres_exporter ${PE_VERSION} =="
BIN_CHANGED=0
PE_VER="${PE_VERSION#v}"
if [[ -x "${PE_BIN}" ]] && "${PE_BIN}" --version 2>/dev/null | grep -q "${PE_VER}"; then
  echo "postgres_exporter ${PE_VERSION} already installed - nothing to download"
else
  TARBALL="postgres_exporter-${PE_VER}.linux-${PE_ARCH}.tar.gz"
  URL="https://github.com/prometheus-community/postgres_exporter/releases/download/${PE_VERSION}/${TARBALL}"
  tmp="$(mktemp -d)"
  trap 'rm -rf "${tmp}"' EXIT
  echo "Downloading ${URL}"
  fetch "${URL}" "${tmp}/${TARBALL}"
  echo "${PE_SHA256}  ${tmp}/${TARBALL}" | sha256sum -c - >/dev/null
  echo "sha256 verified"
  tar -xzf "${tmp}/${TARBALL}" -C "${tmp}"
  install -m 0755 "${tmp}/postgres_exporter-${PE_VER}.linux-${PE_ARCH}/postgres_exporter" "${PE_BIN}"
  BIN_CHANGED=1
  echo "Installed ${PE_BIN} (${PE_VERSION})"
fi

# -------------------------------------------------------- 6. systemd unit
if command -v ss >/dev/null 2>&1 && ss -Htln "sport = :${PE_PORT}" 2>/dev/null | grep -q .; then
  echo "WARNING: port ${PE_PORT} is already in use:" >&2
  ss -tlnp "sport = :${PE_PORT}" 2>/dev/null | tail -n +2 >&2 || true
  echo "         postgres_exporter will not bind while that persists." >&2
fi

changed=0
if [[ ! -f "${UNIT_DST}" ]] || ! cmp -s "${UNIT_SRC}" "${UNIT_DST}"; then
  install -m 0644 "${UNIT_SRC}" "${UNIT_DST}"
  changed=1
  echo "Installed ${UNIT_DST}"
fi
[[ "${changed}" == "1" ]] && systemctl daemon-reload

systemctl enable postgres_exporter.service >/dev/null 2>&1 || true

need_restart=0
[[ "${changed}" == "1" || "${BIN_CHANGED}" == "1" ]] && need_restart=1
systemctl is-active --quiet postgres_exporter.service || need_restart=1

if [[ "${need_restart}" == "1" ]]; then
  systemctl restart postgres_exporter.service
  echo "postgres_exporter.service restarted"
else
  echo "postgres_exporter.service unchanged and running"
fi

# ---------------------------------------------------------- 7. readiness
echo -n "Waiting for postgres_exporter on port ${PE_PORT}"
up=0
for _ in $(seq 1 30); do
  if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${PE_PORT}" 2>/dev/null; then
    echo " ... up."
    up=1
    break
  fi
  echo -n "."
  sleep 1
done
if [[ "${up}" != "1" ]]; then
  echo >&2
  echo "ERROR: postgres_exporter did not open port ${PE_PORT} within 30s. Last log lines:" >&2
  journalctl -u postgres_exporter.service -n 15 --no-pager >&2 || true
  exit 1
fi

if command -v curl >/dev/null 2>&1; then
  # Capture before grepping (EPIPE-under-pipefail trap, see audit.sh):
  # `curl | grep -q` lets grep exit on the first match and kill curl with
  # rc 23. Body (~93 KB) > 64 KB pipe buffer; pg_up sits near the end, so
  # this only ever passed by luck of metric ordering.
  if pe_metrics="$(curl -fsS -m 5 "http://127.0.0.1:${PE_PORT}/metrics" 2>/dev/null)" &&
     grep -q '^pg_up 1$' <<<"${pe_metrics}"; then
    echo "pg_up 1 confirmed - exporter is connected to PostgreSQL on port ${PG_PORT}"
  else
    echo "WARNING: port ${PE_PORT} is open but pg_up is not 1 - check:" >&2
    echo "  journalctl -u postgres_exporter.service -n 20" >&2
    echo "  sudo -u postgres psql -p ${PG_PORT} -c 'SELECT 1'   (server side)" >&2
  fi
fi

echo
echo "postgres_exporter deployed:"
echo "  metrics: http://<this-host>:${PE_PORT}/metrics  (LAN - scraped by boylerod's Prometheus)"
echo "  DSN:     ${ENV_FILE} (0640 root:${PE_USER}) - password never leaves this host"
echo "  logs:    journalctl -u postgres_exporter.service -f"
