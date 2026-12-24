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

Bootstrap steps (idempotent): `01-user` -> `02-code` -> `03-venv` ->
`04-config` -> `05-service`.

## Fleet

| Host | IP | Role | Reboot blackout |
|---|---|---|---|
| BOYLERTRON | 192.168.0.151 | Windows host (postgres01 VM host) - monitored read-only, no agent | Fri 08:00-08:30 |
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
each host's crontab). BOYLERTRON has no agent: the fleet monitors it
read-only via ping, TCP 445 (SMB), TCP 25566/25567 (Minecraft) and
UDP 34197 (Factorio).

## Deploy

```sh
# 1. as gboyle: get this repo + the healthmob source
git clone https://github.com/grahamboyle/postgres01.git
cd postgres01
git clone https://github.com/grahamboyle/healthmob.git ~/healthmob-src   # needs your GitHub creds

# 2. configure
cp config.env.example config.env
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
  (0640 root:healthmob); `config.env` is gitignored. Never commit it.

## Update / config rotation

```sh
git pull && sudo ./bootstrap.sh        # code + venv + unit refreshed; config kept
```

To rotate the SMTP key or change config: edit `config.env`, then
`sudo rm /etc/healthmob/config.yaml && sudo ./bootstrap.sh` (or edit
`/etc/healthmob/config.yaml` directly - bootstrap never touches it).

## Troubleshooting

- **`ping` fails as healthmob** (bootstrap prints a warning): fix with
  `setcap cap_net_raw=ep /usr/bin/ping`, or widen
  `net.ipv4.ping_group_range` (see `scripts/01-user.sh`).
- **Port 8899 in use**: bootstrap warns; `/status` will not bind and peers
  cannot poll this node. Find the holder: `sudo ss -tlnp 'sport = :8899'`.
- **No alert emails**: check `HEALTHMOB_SMTP_PASSWORD` in config.env and in
  `/etc/healthmob/config.yaml`; only the *leader* sends mail.
- **Logs / status**: `journalctl -u healthmob.service -f`,
  `curl -s http://127.0.0.1:8899/status | python3 -m json.tool`.
- **Armv6/armv7 pip failures**: `03-venv.sh` automatically falls back to
  `python3-psutil`/`python3-yaml` system packages in a
  `--system-site-packages` venv.
