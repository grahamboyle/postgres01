#!/usr/bin/env bash
set -euo pipefail

# Install healthmob code at /opt/healthmob/src (root-owned; the service user
# only reads it).
#
# Code delivery (no vendoring): the source comes from
# https://github.com/grahamboyle/healthmob. The daemon user has no git
# credentials, so cloning happens as root - which works only if root has a
# GitHub credential on this host. Otherwise pre-clone as gboyle and point
# HEALTHMOB_SRC (config.env) at the checkout; this script adopts it.

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CONFIG_FILE="${CONFIG_FILE:-${REPO_DIR}/config.env}"
if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck source=/dev/null
  source "${CONFIG_FILE}"
fi

SRC_DIR=/opt/healthmob/src
REPO_URL="${HEALTHMOB_REPO_URL:-https://github.com/grahamboyle/healthmob.git}"

install_from() { # <source checkout>
  local src="$1"
  if [[ ! -f "${src}/runner.py" ]]; then
    echo "ERROR: ${src} does not look like a healthmob checkout (no runner.py)" >&2
    return 1
  fi
  rm -rf "${SRC_DIR}.new"
  mkdir -p "${SRC_DIR}.new"
  cp -a "${src}/." "${SRC_DIR}.new/"
  rm -rf "${SRC_DIR}"
  mv "${SRC_DIR}.new" "${SRC_DIR}"
  chown -R root:root "${SRC_DIR}"
}

if [[ -n "${HEALTHMOB_SRC:-}" ]]; then
  echo "Installing healthmob code from HEALTHMOB_SRC=${HEALTHMOB_SRC}"
  install_from "${HEALTHMOB_SRC}"
elif [[ -d "${SRC_DIR}/.git" ]]; then
  echo "Updating existing ${SRC_DIR} (git pull --ff-only)..."
  # Capture the exit status explicitly: piping git straight into tail would
  # report tail's success and mask a failed pull.
  pull_rc=0
  pull_out="$(GIT_TERMINAL_PROMPT=0 git -C "${SRC_DIR}" pull --ff-only 2>&1)" || pull_rc=$?
  echo "${pull_out}" | tail -n 2
  if [[ "${pull_rc}" -ne 0 ]]; then
    echo "WARNING: git pull failed (credentials/offline?) - keeping existing code." >&2
  else
    echo "Updated."
  fi
else
  echo "Cloning ${REPO_URL} into ${SRC_DIR}..."
  clone_rc=0
  clone_out="$(GIT_TERMINAL_PROMPT=0 git clone "${REPO_URL}" "${SRC_DIR}" 2>&1)" || clone_rc=$?
  echo "${clone_out}" | tail -n 2
  if [[ "${clone_rc}" -ne 0 ]]; then
    rm -rf "${SRC_DIR}"
    echo "" >&2
    echo "ERROR: clone failed - root has no GitHub credential for ${REPO_URL}." >&2
    echo "Fix (as gboyle):" >&2
    echo "  git clone ${REPO_URL} ~/healthmob-src" >&2
    echo "Then set HEALTHMOB_SRC=/home/gboyle/healthmob-src in config.env and" >&2
    echo "re-run bootstrap. (Or give root a git credential / deploy key.)" >&2
    exit 1
  fi
  echo "Cloned."
fi

# runner.py loads config.yaml from its own directory unless given a path
# argument; the service unit passes neither. Point the file at the system
# config (healthmob's .gitignore already covers config.yaml).
ln -sfn /etc/healthmob/config.yaml "${SRC_DIR}/config.yaml"
echo "Linked ${SRC_DIR}/config.yaml -> /etc/healthmob/config.yaml"
