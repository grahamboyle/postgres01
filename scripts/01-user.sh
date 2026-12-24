#!/usr/bin/env bash
set -euo pipefail

# Create the healthmob service user and verify it can run ping (required by
# the ping checks).
#
# Regular useradd (NOT -r/--system): the daemon user must land at UID >= 1000
# so unprivileged ICMP works via net.ipv4.ping_group_range on the Pis; a
# system user would fall below the range and lose ping.

if ! getent passwd healthmob >/dev/null; then
  useradd --shell /usr/sbin/nologin --home-dir /opt/healthmob \
          --comment "healthmob monitoring daemon" healthmob
  echo "Created user healthmob"
else
  echo "User healthmob already exists"
fi

mkdir -p /opt/healthmob
chown root:root /opt/healthmob
chmod 0755 /opt/healthmob

# ping self-test as the daemon user. Works out of the box on the fleet
# (ping_group_range covers UID >= 1000, or /usr/bin/ping carries file caps).
# If it ever fails, fix with one of (as root):
#   setcap cap_net_raw=ep /usr/bin/ping        (if setcap is available)
#   echo "net.ipv4.ping_group_range = 0 2147483647" \
#     > /etc/sysctl.d/99-healthmob-ping.conf && sysctl --system
if su -s /bin/sh healthmob -c "ping -c1 -W2 127.0.0.1" >/dev/null 2>&1; then
  echo "ping as healthmob: OK"
else
  echo "WARNING: 'ping' failed as user healthmob - ping checks will fail." >&2
  echo "         See the fix options in the comments of this script." >&2
fi
