#!/usr/bin/env bash
set -euo pipefail

# Python venv for healthmob: PyYAML + psutil only. The pg/plugin checks are
# stubs and requests/psycopg2 are never imported, so they are deliberately
# NOT installed (they cause wheel/build pain on armv6 and Python 3.14).

VENV=/opt/healthmob/venv
PYBIN="${VENV}/bin/python"

if [[ ! -x "${PYBIN}" ]]; then
  rm -rf "${VENV}"
  python3 -m venv "${VENV}"
fi

if ! "${VENV}/bin/pip" install -q pyyaml psutil 2>/dev/null; then
  echo "pip install failed (likely no wheel for this arch/python) - falling back to system packages..." >&2
  apt-get update -qq
  apt-get install -y -qq python3-psutil python3-yaml
  rm -rf "${VENV}"
  python3 -m venv --system-site-packages "${VENV}"
  "${VENV}/bin/pip" install -q pyyaml psutil 2>/dev/null || \
    echo "WARNING: pip still failing - relying on system python3-psutil/python3-yaml" >&2
fi

"${PYBIN}" -c "import yaml, psutil; print('venv OK: PyYAML', yaml.__version__, '/ psutil', psutil.__version__)"
