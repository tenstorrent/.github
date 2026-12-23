# shellcheck shell=bash disable=SC2034 # code, body and PLAN are read by the scripts that source this file.
# Shared functions of the cloudsmith-publish scripts. Sourced, not run.
#
# Rules for every script of this action:
#   - no 'set -x' (a trace can print a secret);
#   - a secret gets '::add-mask::' at once, before anything can print it;
#   - a secret is never in argv: headers and request bodies come from pipes;
#   - every curl call starts with -q, so that curl reads no .curlrc;
#   - the action never writes GITHUB_ENV or GITHUB_PATH.

TITLE='cloudsmith-publish'

# Makes a text safe for one workflow command line.
escape() {
  local msg="$1"
  msg="${msg//'%'/%25}"
  msg="${msg//$'\r'/%0D}"
  msg="${msg//$'\n'/%0A}"
  printf '%s' "$msg"
}

fail() {
  printf '::error title=%s::%s\n' "$TITLE" "$(escape "$1")"
  exit 1
}

warn() {
  printf '::warning title=%s::%s\n' "$TITLE" "$(escape "$1")"
}

# Masks a value, one '::add-mask::' line per line of the value. A value with a
# newline cannot then start a workflow command of its own.
mask() {
  local l
  while IFS= read -r l || [ -n "$l" ]; do
    l="${l%$'\r'}"
    [ -z "$l" ] || printf '::add-mask::%s\n' "$l"
  done <<<"$1"
}

# Removes control characters and workflow command markers from server text,
# and keeps at most 300 characters.
clean() {
  local s="$1"
  s="$(printf '%s' "$s" | tr -d '\000-\037\177')"
  s="${s//::/}"
  printf '%s' "${s:0:300}"
}

# Splits "<body>\n<http code>" (curl -w '\n%{http_code}') into body and code.
split_response() {
  code="${1##*$'\n'}"
  body="${1%$'\n'*}"
  [ "$body" != "$1" ] || body=""
}

# Writes a step output. A multi-line value gets a random delimiter.
set_output() {
  local name="$1" value="$2" delimiter
  if [[ "$value" != *$'\n'* ]]; then
    printf '%s=%s\n' "$name" "$value" >>"${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
    return 0
  fi
  delimiter="pp_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  [[ "$value" != *"$delimiter"* ]] || fail "internal error: output delimiter collision. Run the job again."
  printf '%s<<%s\n%s\n%s\n' "$name" "$delimiter" "$value" "$delimiter" >>"${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
}

# Appends Markdown to the job summary. A failed write is not an error.
summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  printf '%s\n' "$@" >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
}

# Prints the SHA-256 of a file (hex).
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | awk '{ print $1 }'
  else
    shasum -a 256 -- "$1" | awk '{ print $1 }'
  fi
}

# Checks that WORK_DIR is a work folder that prepare.sh made, and loads the plan.
load_plan() {
  if [ -z "${WORK_DIR:-}" ] || [ ! -d "$WORK_DIR" ] || [ ! -f "$WORK_DIR/plan.json" ]; then
    fail "internal error: the work folder of the action is missing. Run the job again."
  fi
  PLAN="$WORK_DIR/plan.json"
}
