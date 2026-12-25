#!/usr/bin/env bash
# 06-pg-monitor.sh - create the read-only PostgreSQL monitoring role
# "ai-pg-monitor" with full read access to every database, schema, table
# and system view, present and future.
#
# Called by bootstrap.sh as root; all psql and pg_hba edits are delegated
# to the postgres OS user (peer auth over the Unix socket).
#
# Idempotent: safe to re-run. The password is only set when the role is
# first created; if PG_MONITOR_PASSWORD is empty at that point a random
# one is generated and written to /root/pg-monitor-password (0600).
set -euo pipefail

# Role name is fixed by convention (the monitoring side depends on it).
PG_ROLE="ai-pg-monitor"
PG_MONITOR_PASSWORD="${PG_MONITOR_PASSWORD:-}"

# Source addresses allowed to connect (defaults: boylerod LAN + Tailscale).
# 192.168.0.205  -> boylerod (LAN)
# 100.105.155.46 -> boylerod (Tailscale)
read -r -a PG_MONITOR_HOSTS_ARR <<< "${PG_MONITOR_HOSTS:-192.168.0.205/32 100.105.155.46/32}"

HBA_MARKER="# ${PG_ROLE} read-only monitoring (managed by postgres01 repo scripts/06-pg-monitor.sh)"
PW_FILE=/root/pg-monitor-password

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo (via bootstrap.sh): sudo ./bootstrap.sh"
  exit 1
fi

# psql as the postgres OS user over the local Unix socket
PSQL() { runuser -u postgres -- psql -X -q -v ON_ERROR_STOP=1 "$@"; }

GENERATED=0
ROLE_EXISTS="$(PSQL -At -d postgres -c "SELECT count(*) FROM pg_roles WHERE rolname = '${PG_ROLE}'")"
if [[ "${ROLE_EXISTS}" == "0" && -z "${PG_MONITOR_PASSWORD}" ]]; then
  if ! command -v openssl >/dev/null 2>&1; then
    echo "ERROR: role does not exist and PG_MONITOR_PASSWORD is empty; install openssl or set PG_MONITOR_PASSWORD in config.env" >&2
    exit 1
  fi
  PG_MONITOR_PASSWORD="$(openssl rand -hex 16)"
  GENERATED=1
fi

echo "== 1. Role ${PG_ROLE} + cluster-wide read grants =="
# Create only when missing, so re-runs never touch an existing password.
# The password goes in via stdin (heredoc), never as a command-line
# argument, so it is not visible in the process list. Single quotes in the
# password are escaped for the SQL string literal.
if [[ "${ROLE_EXISTS}" == "0" ]]; then
  pw_esc="${PG_MONITOR_PASSWORD//\'/\'\'}"
  PSQL -d postgres <<SQL
CREATE ROLE "${PG_ROLE}" LOGIN PASSWORD '${pw_esc}'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
  CONNECTION LIMIT 10;
SQL
  echo "role ${PG_ROLE} created"
else
  echo "role ${PG_ROLE} already exists - password left unchanged"
fi

PSQL -d postgres <<SQL
-- pg_read_all_data: SELECT on every table/view/sequence (incl. system
-- catalogs like pg_authid) and USAGE on every schema, in EVERY database,
-- including objects created in the future. Purely read-only.
GRANT pg_read_all_data TO "${PG_ROLE}";

-- pg_monitor: read all pg_stat_* views (pg_stat_activity shows queries of
-- all users), all configuration settings, and pg_stat_statements.
GRANT pg_monitor TO "${PG_ROLE}";

-- Defence in depth: even if write privileges were ever granted by mistake,
-- the role itself cannot write. Remove with:
--   ALTER ROLE "${PG_ROLE}" SET default_transaction_read_only TO DEFAULT;
ALTER ROLE "${PG_ROLE}" SET default_transaction_read_only = on;
SQL

if [[ "${GENERATED}" == "1" ]]; then
  umask 077
  printf '%s\n' "${PG_MONITOR_PASSWORD}" > "${PW_FILE}"
  chmod 600 "${PW_FILE}"
  echo "NOTE: generated password for ${PG_ROLE} written to ${PW_FILE} (0600)."
  echo "      Copy it to the monitoring host(s) ~/.pgpass, then delete or"
  echo "      rotate as needed. It is NOT stored in this repo."
fi

echo "== 2. Explicit per-database grants (belt and braces) =="
DBS="$(PSQL -At -d postgres -c \
  "SELECT datname FROM pg_database WHERE NOT datistemplate AND datallowconn ORDER BY datname")"
for db in ${DBS}; do
  echo "-- database: ${db}"
  PSQL -d "${db}" <<'SQL'
-- connect privilege (PUBLIC has it by default, but be explicit)
SELECT format('GRANT CONNECT ON DATABASE %I TO "ai-pg-monitor";', current_database())
\gexec

-- USAGE on every non-system schema
SELECT format('GRANT USAGE ON SCHEMA %I TO "ai-pg-monitor";', n.nspname)
FROM pg_namespace n
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
  AND n.nspname NOT LIKE 'pg\_temp%' ESCAPE '\'
  AND n.nspname NOT LIKE 'pg\_toast\_temp%' ESCAPE '\'
\gexec

-- SELECT on every table / materialized view / foreign table that exists now
SELECT format('GRANT SELECT ON ALL TABLES IN SCHEMA %I TO "ai-pg-monitor";', n.nspname)
FROM pg_namespace n
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
  AND n.nspname NOT LIKE 'pg\_temp%' ESCAPE '\'
  AND n.nspname NOT LIKE 'pg\_toast\_temp%' ESCAPE '\'
\gexec

-- SELECT on every sequence
SELECT format('GRANT SELECT ON ALL SEQUENCES IN SCHEMA %I TO "ai-pg-monitor";', n.nspname)
FROM pg_namespace n
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
  AND n.nspname NOT LIKE 'pg\_temp%' ESCAPE '\'
  AND n.nspname NOT LIKE 'pg\_toast\_temp%' ESCAPE '\'
\gexec

-- Future objects: default privileges for every role that can log in, plus
-- every role that already owns a table, plus postgres.
-- (pg_read_all_data already covers these; this is belt and braces.)
SELECT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT SELECT ON TABLES TO "ai-pg-monitor";', r.rolname, n.nspname)
FROM (
  SELECT rolname FROM pg_roles WHERE rolcanlogin
  UNION
  SELECT DISTINCT tableowner FROM pg_tables
  UNION
  SELECT 'postgres'
) r
CROSS JOIN pg_namespace n
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
  AND n.nspname NOT LIKE 'pg\_temp%' ESCAPE '\'
  AND n.nspname NOT LIKE 'pg\_toast\_temp%' ESCAPE '\'
\gexec

SELECT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT SELECT ON SEQUENCES TO "ai-pg-monitor";', r.rolname, n.nspname)
FROM (
  SELECT rolname FROM pg_roles WHERE rolcanlogin
  UNION
  SELECT 'postgres'
) r
CROSS JOIN pg_namespace n
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
  AND n.nspname NOT LIKE 'pg\_temp%' ESCAPE '\'
  AND n.nspname NOT LIKE 'pg\_toast\_temp%' ESCAPE '\'
\gexec
SQL
done

echo "== 3. pg_hba.conf: allow ${PG_ROLE} from monitoring hosts =="
HBA_FILE="$(PSQL -At -d postgres -c "SHOW hba_file")"

# Remove any broken 4-field rules (role name in the DATABASE position -
# pg_hba is "type DATABASE USER ADDRESS METHOD", five fields). Correct
# rules have "all" as the second field, so they are never matched here.
runuser -u postgres -- sed -i -E "/^host[[:space:]]+${PG_ROLE}[[:space:]]/d" "${HBA_FILE}"

# Make sure the file ends with a newline so appends can't glue to the last rule
# (if/fi so a file that already ends in a newline does not fail under set -e)
runuser -u postgres -- bash -c 'if [[ -n "$(tail -c1 "$1")" ]]; then echo >> "$1"; fi' _ "${HBA_FILE}"

# Generic marker check: matches both this repo's marker and the older
# standalone-script marker, so re-runs never duplicate the comment.
if ! grep -qF "${PG_ROLE} read-only monitoring" "${HBA_FILE}"; then
  echo "${HBA_MARKER}" >> "${HBA_FILE}"
fi

# Per-line idempotence: only append rules that are not already present
for h in "${PG_MONITOR_HOSTS_ARR[@]}"; do
  h_escaped="${h//./\\.}"
  if grep -qE "^host[[:space:]]+all[[:space:]]+${PG_ROLE}[[:space:]]+${h_escaped}[[:space:]]+scram-sha-256" "${HBA_FILE}"; then
    echo "rule present: ${h}"
  else
    echo "host    all    ${PG_ROLE}    ${h}    scram-sha-256" >> "${HBA_FILE}"
    echo "rule added:   ${h}"
  fi
done

PSQL -d postgres -c "SELECT pg_reload_conf();" >/dev/null
sleep 1
BAD_LINES="$(PSQL -At -d postgres -c "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL")"
if [[ "${BAD_LINES}" != "0" ]]; then
  echo "ERROR: pg_hba.conf has ${BAD_LINES} unparseable line(s) - the reload was REJECTED." >&2
  echo "pg_reload_conf() returning t only confirms signal delivery; parse errors" >&2
  echo "go to the server log. Check: sudo tail /var/log/postgresql/postgresql-18-main.log" >&2
  exit 1
fi
echo "configuration reloaded and verified (0 bad lines)"

echo "== 4. Verify =="
PSQL -d postgres <<SQL
SELECT rolname, rolcanlogin AS login, rolsuper AS super, rolreplication AS repl,
       rolconnlimit AS conn_limit
FROM pg_roles WHERE rolname = '${PG_ROLE}';

SELECT m.rolname AS member_of
FROM pg_auth_members am
JOIN pg_roles m ON m.oid = am.roleid
JOIN pg_roles g ON g.oid = am.member
WHERE g.rolname = '${PG_ROLE}';

SELECT r.rolname, s.setconfig
FROM pg_db_role_setting s
JOIN pg_roles r ON r.oid = s.setrole
WHERE r.rolname = '${PG_ROLE}';
SQL

cat <<DONE

Step 06 complete: read-only monitoring role "${PG_ROLE}" is in place.

Connection string (from a host allowed in pg_hba, e.g. boylerod):

  psql "host=192.168.0.160 port=5433 dbname=postgres user=${PG_ROLE}"

Notes:
  * default_transaction_read_only = on is set on the role - it physically
    cannot write, even if write grants are added later.
  * pg_read_all_data does NOT bypass row-level security. If any table uses
    RLS and the monitor must see all rows, run:
      ALTER ROLE "${PG_ROLE}" BYPASSRLS;
  * New databases: CONNECT comes from PUBLIC by default, and
    pg_read_all_data/pg_monitor are cluster-wide, so future DBs and future
    tables/schemas are covered automatically. Re-running this step adds
    the explicit per-database grants for any new databases.
  * To rotate the password: ALTER ROLE "${PG_ROLE}" PASSWORD '...';
    then update ~/.pgpass on the monitoring host(s).
DONE
