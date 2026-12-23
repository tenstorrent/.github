#!/usr/bin/env bash
# Step "install" of cloudsmith-publish.
#
# Installs the Cycode CLI into a new virtual environment in the work folder,
# from cycode-requirements.txt only: every wheel is pinned by version and
# SHA-256 (pip --require-hashes), no dependency is resolved at run time
# (--no-deps), and no source package is built (--only-binary=:all:). A wheel
# with another hash stops the install. There is no other source and no
# fallback: the action never uses a Cycode CLI that is already on the runner.
# The environment is not on PATH and is removed by the cleanup step.
#
# Reads:  WORK_DIR GITHUB_ACTION_PATH
set -euo pipefail
set +x
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CYCODE_VERSION=3.28.3

load_plan
here="${GITHUB_ACTION_PATH:-$(dirname "${BASH_SOURCE[0]}")}"
lock="$here/cycode-requirements.txt"
venv="$WORK_DIR/cycode-venv"
log="$WORK_DIR/install.log"

grep -q "^cycode==$CYCODE_VERSION " "$lock" \
  || fail "internal error: cycode-requirements.txt does not pin cycode $CYCODE_VERSION."

python3 -I -m venv "$venv" >"$log" 2>&1 \
  || fail "cannot make a Python virtual environment: $(clean "$(tail -c 400 "$log" | tr '\n' ' ')"). On Ubuntu, install python3-venv."

# -I: no PYTHONPATH and no user site packages. pip still reads PIP_* settings
# (for example an index mirror); the hashes decide what is installed.
if ! "$venv/bin/python" -I -m pip install \
  --disable-pip-version-check --no-input --no-cache-dir \
  --require-hashes --no-deps --only-binary=:all: \
  -r "$lock" >>"$log" 2>&1; then
  echo "::group::pip output"
  tail -n 40 "$log" | while IFS= read -r l; do clean "$l"; echo; done
  echo "::endgroup::"
  fail "cannot install the pinned Cycode CLI $CYCODE_VERSION. A hash mismatch or a missing wheel for this Python ($("$venv/bin/python" -I -c 'import platform; print(platform.python_version(), platform.machine())')) stops the install. See the pip output above."
fi

got="$("$venv/bin/python" -I -c 'from importlib.metadata import version; print(version("cycode"))' 2>/dev/null || true)"
[ "$got" = "$CYCODE_VERSION" ] \
  || fail "the installed Cycode CLI has version '${got:-unknown}', not $CYCODE_VERSION."
[ -x "$venv/bin/cycode" ] || fail "the Cycode CLI program is missing after the install."
echo "Installed the Cycode CLI $CYCODE_VERSION (pinned by SHA-256) in the work folder."
