# postgres01 healthmob bootstrap

Per-host bootstrap for deploying the [healthmob](https://github.com/grahamboyle/healthmob)
fleet monitoring daemon on **postgres01** (192.168.0.160 - Ubuntu 24.04 x86_64 VM (PostgreSQL 18 on :5433; VM hosted on BOYLERTRON)).

The daemon is a single Python process (`runner.py`): every 30s it runs the
checks declared in a shared fleet config, serves a JSON `/status` on port
8899, participates in an alphabetical leader election, and the elected
leader emails alerts (with blackout + throttle suppression).

## What bootstrap deploys

| Path | Contents |
|---|---|
| user `healthmob` | nologin service user (regular UID >= 1000 so ping works unprivileged) |
| `/opt/healthmob/src` | clone of `grahamboyle/healthmob` (root-owned, read-only for the service) |
| `/opt/healthmob/venv` | venv with **PyYAML + psutil only** (pg/plugin checks are stubs; no requests/psycopg2) |
| `/etc/healthmob/config.yaml` | fleet config, 0640 root:healthmob - **never overwritten** by re-runs |
| `/opt/healthmob/src/config.yaml` | symlink to the system config (runner loads config from its own dir) |
| `healthmob.service` | systemd unit, `Restart=always`, waits for `network-online.target` |
| DB role `ai-pg-monitor` | read-only PostgreSQL monitoring role + `pg_hba.conf` rules (step `06-pg-monitor`) |
| user `node-exporter` | system user running the Prometheus node exporter |
| `/usr/local/bin/node_exporter` | pinned v1.13.1 binary, sha256-verified (step `07-node-exporter`) |
| `node_exporter.service` | systemd unit - host metrics on :9100 for boylerod's Prometheus |
| DB role `postgres_exporter` | stats-only role (`pg_monitor`, NO `pg_read_all_data`) + localhost-only `pg_hba.conf` rules (step `08-pg-exporter`) |
| `/usr/local/bin/postgres_exporter` | pinned v0.21.1 binary, sha256-verified (step `08-pg-exporter`) |
| `/etc/postgres_exporter.env` | exporter DSN, 0640 root:postgres_exporter - written once, never overwritten |
| `postgres_exporter.service` | systemd unit - PostgreSQL stats on :9187 for boylerod's Prometheus |

Bootstrap steps (idempotent): `01-user` -> `02-code` -> `03-venv` ->
`04-config` -> `05-service` -> `06-pg-monitor` ->
`07-node-exporter` -> `08-pg-exporter`.

## Fleet

| Host | IP | Role | Reboot blackout |
|---|---|---|---|
| BOYLERTRON | 192.168.0.151 | Windows host (postgres01 VM host) - monitored read-only (no healthmob daemon) | Fri 08:00-08:30 |
| postgres01 | 192.168.0.160 | PostgreSQL 18 VM | Fri 08:00-08:30 |
| GRAHAMVATRON | 192.168.0.200 | Raspberry Pi (armv7l) | Mon 05:00-05:30 |
| BOYLEWAVE | 192.168.0.201 | Raspberry Pi (armv6l, Pi-hole) | Tue 05:00-05:30 |
| GRAHAMICRON | 192.168.0.202 | Desktop (aarch64) | Wed 05:00-05:30 |
| ALEXIMOUSPRIME | 192.168.0.203 | Desktop (aarch64) | Tue 05:30-06:00 |
| BOYLINOCK | 192.168.0.204 | Desktop (aarch64) | Mon 05:30-06:00 |
| boylerod | 192.168.0.205 | AI inference node (Radiance) - deployed via the `boylerod` repo (step 12) | Mon 04:00-04:30 |

Leader election is alphabetical by `node_id` (self included):
`aleximousprime` -> `boylerod` -> `boylinock` -> `boylewave` ->
`grahamicron` -> `grahamvatron` -> `postgres01`. If ALEXIMOUSPRIME is down
or rebooting, **boylerod** takes over as leader.

Blackout windows suppress alerts during scheduled reboots (confirmed from
each host's crontab). BOYLERTRON runs no healthmob daemon: the fleet
monitors it read-only via ping, TCP 445 (SMB), TCP 25566/25567
(Minecraft) and UDP 34197 (Factorio).

## Prometheus exporters

Steps `07-node-exporter.sh` and `08-pg-exporter.sh` additionally install
the two Prometheus exporters boylerod scrapes from this host:

- **node_exporter** (pinned v1.13.1, sha256-verified) - host metrics on
  **:9100**: CPU, memory, disk capacity + I/O, network, filesystems,
  temperatures. Part of the `node-fleet` scrape job together with every
  other fleet node.
- **postgres_exporter** (pinned v0.21.1, sha256-verified) - PostgreSQL
  server stats on **:9187** (`pg_up`, connections, scans, activity, ...),
  scraped as the `postgres` job.

The postgres_exporter connects with a **dedicated stats-only role**
`postgres_exporter` - deliberately separate from `ai-pg-monitor`: it gets
`pg_monitor` ONLY (pg_stat_* views, configuration settings,
pg_stat_statements) and **never** `pg_read_all_data`, so Prometheus can
never read application tables through it. `default_transaction_read_only
= on`, `CONNECTION LIMIT 4`, no superuser/createdb/createrole/
replication. The audit (section 10) actively asserts the
`pg_read_all_data` membership is absent.

Its DSN (localhost `127.0.0.1:5433`, scram-sha-256) lives in
`/etc/postgres_exporter.env` (0640 root:postgres_exporter), written once -
re-runs never overwrite it. `pg_hba.conf` gets localhost-only rules, so
the password never leaves this VM. Set `PG_EXPORTER_PASSWORD` in
config.env, or leave it empty for a generated password written to
`/root/pg-exporter-password` (0600).

Both exporters listen on all interfaces and are unauthenticated - same
exposure class as healthmob's own :8899. Verify:
`curl -s http://127.0.0.1:9100/metrics | head` and
`curl -s http://127.0.0.1:9187/metrics | grep '^pg_up'`.

## Deploy

```sh
# 1. as gboyle: get this repo + the healthmob source
git clone https://github.com/grahamboyle/postgres01.git
cd postgres01
git clone https://github.com/grahamboyle/healthmob.git ~/healthmob-src   # needs your GitHub creds

# 2. configure
install -m 600 config.env.example config.env   # 600 = owner-only; it holds secrets
${EDITOR:-vi} config.env        # set HEALTHMOB_SMTP_PASSWORD (Resend key)
                                # set HEALTHMOB_SRC=/home/gboyle/healthmob-src
                                # (only needed if root has no GitHub credential)

# 3. deploy + verify
sudo ./bootstrap.sh
sudo ./audit.sh
```

Notes:
- If root on this host *does* have a GitHub credential (or a deploy key),
  skip the `~/healthmob-src` clone and `HEALTHMOB_SRC` - bootstrap clones
  directly.
- The SMTP key is rendered only into `/etc/healthmob/config.yaml`
  (0640 root:healthmob); `config.env` is gitignored. Never commit it. Keep it
  mode 600 - bootstrap re-locks a loose mode and audit fails on one.

## Update / config rotation

```sh
git pull && sudo ./bootstrap.sh        # code + venv + unit refreshed; config kept
```

To rotate the SMTP key or change config: edit `config.env`, then
`sudo rm /etc/healthmob/config.yaml && sudo ./bootstrap.sh` (or edit
`/etc/healthmob/config.yaml` directly - bootstrap never touches it).

## PostgreSQL read-only monitoring role

Step `06-pg-monitor.sh` creates the DB role **`ai-pg-monitor`** - a
strictly read-only account for off-box monitoring/analysis (currently
used by boylerod, the AI inference node):

- Members of the predefined roles `pg_read_all_data` + `pg_monitor`:
  SELECT on every table/view/sequence and every `pg_stat_*` view, in
  **every database, present and future** - no per-database maintenance.
- `default_transaction_read_only = on` is set on the role, so it cannot
  write even if write grants are added later. `NOSUPERUSER`,
  `NOREPLICATION`, `NOBYPASSRLS`, `CONNECTION LIMIT 10`.
- Explicit per-database grants (CONNECT, schema USAGE, SELECT on current
  objects, default privileges for future objects) are applied as belt and
  braces on top of the predefined roles.
- `pg_hba.conf` is edited per-line idempotently: rules are only appended
  for hosts in `PG_MONITOR_HOSTS` that are not already present, broken
  4-field rules are removed, and after the reload the script verifies via
  `pg_hba_file_rules` that every line parsed (`pg_reload_conf()` returning
  `t` alone does NOT prove the config was accepted).

Password handling: set `PG_MONITOR_PASSWORD` in `config.env`, or leave it
empty and a random password is generated on first creation and written to
`/root/pg-monitor-password` (0600) - copy it into `~/.pgpass` on the
monitoring host(s) from there. Re-runs never change an existing password;
rotate deliberately with `ALTER ROLE "ai-pg-monitor" PASSWORD '...';`.

Verify with `sudo ./audit.sh` (section 8): role attributes, memberships,
read-only setting, and pg_hba rules/parse status are all checked.

Connection (from an allowed host):

```sh
psql "host=192.168.0.160 port=5433 dbname=postgres user=ai-pg-monitor"
```

Note: `pg_read_all_data` does NOT bypass row-level security. If RLS is
ever enabled and the monitor must see all rows:
`ALTER ROLE "ai-pg-monitor" BYPASSRLS;`

## Troubleshooting

- **`ping` fails as healthmob** (bootstrap prints a warning): fix with
  `setcap cap_net_raw=ep /usr/bin/ping`, or widen
  `net.ipv4.ping_group_range` (see `scripts/01-user.sh`).
- **Port 8899 in use**: bootstrap warns; `/status` will not bind and peers
  cannot poll this node. Find the holder: `sudo ss -tlnp 'sport = :8899'`.
- **Port 9100 / 9187 in use**: bootstrap warns; the exporter will not bind
  and boylerod's Prometheus scrapes nothing. Find the holder:
  `sudo ss -tlnp 'sport = :9100'` (or `:9187`).
- **No alert emails**: check `HEALTHMOB_SMTP_PASSWORD` in config.env and in
  `/etc/healthmob/config.yaml`; only the *leader* sends mail.
- **Logs / status**: `journalctl -u healthmob.service -f`,
  `curl -s http://127.0.0.1:8899/status | python3 -m json.tool`.
- **Armv6/armv7 pip failures**: `03-venv.sh` automatically falls back to
  `python3-psutil`/`python3-yaml` system packages in a
  `--system-site-packages` venv.
