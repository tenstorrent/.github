#!/usr/bin/env bash
# shellcheck disable=SC2016 # Backticks are Markdown in the job summary, not commands.
# Step "scan" of cloudsmith-publish. Fail closed.
#
# Runs one Cycode secret scan on <work>/scan (all unpacked packages) with the
# pinned CLI from the install step. The step succeeds only when scan-result.py
# says "clean" (see its header): a finding, an error, or a scan that cannot be
# proven to have run stops the action, and nothing is published.
#
# The CLI runs with a clean environment: only PATH, proxy and CA settings of
# the job, a new empty HOME, and the Cycode values below. Then no job
# variable (for example CYCODE_API_URL or a batch size) and no file in the
# home folder (Cycode credentials, ~/.config/git/ignore) can change the scan.
# Before the scan, the script checks that no ignore file can hide a file.
#
# Sign-in (PP_CYCODE_AUTH from the prepare step):
#   secret  CYCODE_CLIENT_ID and CYCODE_CLIENT_SECRET.
#   oidc    CYCODE_CLIENT_ID and CYCODE_ID_TOKEN: a new GitHub OIDC token of
#           the job with the audience PP_CYCODE_OIDC_AUDIENCE (not the token
#           for Cloudsmith). The CLI (3.8.0 and later) exchanges it at Cycode.
#
# Secrets: the client secret and the OIDC token get '::add-mask::' at once.
# They are only in the environment of the CLI process, never in argv or in
# a file. The OIDC request token goes in a header from a pipe.
#
# Writes: outputs status (clean, found, error) and findings (count)
# Reads:  WORK_DIR PP_CYCODE_AUTH PP_CYCODE_CLIENT_ID PP_CYCODE_CLIENT_SECRET
#         PP_CYCODE_OIDC_AUDIENCE PP_CYCODE_API_URL PP_CYCODE_APP_URL
#         ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
#         GITHUB_ACTION_PATH GITHUB_STEP_SUMMARY
#         and, for the CLI only: HTTPS_PROXY HTTP_PROXY NO_PROXY (and lower
#         case), SSL_CERT_FILE SSL_CERT_DIR REQUESTS_CA_BUNDLE
set -euo pipefail
set +x
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCAN_TIMEOUT_SECONDS=3600

# Outputs status (clean, found or error) and findings (a count), written on
# every exit. They stay "error" and 0 until the scan result says otherwise.
scan_status=error
scan_findings=0
write_scan_outputs() {
  set_output status "$scan_status"
  set_output findings "$scan_findings"
}
trap write_scan_outputs EXIT

client_secret="${PP_CYCODE_CLIENT_SECRET:-}"
unset PP_CYCODE_CLIENT_SECRET
[ -z "$client_secret" ] || mask "$client_secret"
client_id="${PP_CYCODE_CLIENT_ID:-}"
api_url="${PP_CYCODE_API_URL:-}"
app_url="${PP_CYCODE_APP_URL:-}"
auth="${PP_CYCODE_AUTH:-}"
oidc_audience="${PP_CYCODE_OIDC_AUDIENCE:-}"
[ -n "$client_id" ] || fail "the Cycode client ID is empty. Pass cycode-client-id from a secret or a variable."
case "$auth" in
  secret)
    [ -n "$client_secret" ] || fail "the Cycode client secret is empty. Pass cycode-client-secret from a secret."
    ;;
  oidc)
    [ -z "$client_secret" ] || fail "internal error: OIDC sign-in, but a client secret is set."
    [[ "$oidc_audience" =~ ^[!-~]{1,255}$ ]] || fail "internal error: the Cycode OIDC audience is not valid."
    if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
      fail "the job has no OIDC token for the Cycode sign-in. Add 'permissions: id-token: write' to this job, or pass cycode-client-secret."
    fi
    ;;
  *) fail "internal error: unknown Cycode sign-in mode." ;;
esac
case "$api_url" in
  https://api.cycode.com | https://api.eu.cycode.com) ;;
  *) fail "internal error: unexpected Cycode API URL." ;;
esac

load_plan
here="${GITHUB_ACTION_PATH:-$(dirname "${BASH_SOURCE[0]}")}"
cycode="$WORK_DIR/cycode-venv/bin/cycode"
scan_root="$WORK_DIR/scan"
[ -x "$cycode" ] || fail "internal error: the Cycode CLI of the install step is missing."
[ -d "$scan_root" ] || fail "internal error: the unpacked files are missing."

# ── 1. Nothing may hide a file from the scan ───────────────────────────────
# The CLI reads ignore files in the scan folder and in each folder above it.
dir="$scan_root"
while :; do
  for n in .gitignore .cycodeignore; do
    if [ -e "$dir/$n" ] || [ -L "$dir/$n" ]; then
      fail "the file $dir/$n can hide files from the scan. Remove it from the runner, or set RUNNER_TEMP to another folder."
    fi
  done
  [ "$dir" != / ] || break
  dir="$(dirname "$dir")"
done
hidden="$(find "$scan_root" \( -name .gitignore -o -name .cycodeignore -o -name .git -o -name .cycode -o -type l \) -print -quit)"
[ -z "$hidden" ] || fail "internal error: the unpacked files still have a link or an ignore name: $(clean "$hidden")"

# ── 2. Scan ────────────────────────────────────────────────────────────────
work_dir="$WORK_DIR"
home="$WORK_DIR/cycode-home"
cwd="$WORK_DIR/cycode-cwd"
tmp="$WORK_DIR/cycode-tmp"
out="$WORK_DIR/cycode-stdout.txt"
err="$WORK_DIR/cycode-stderr.txt"
rm -rf "$home" "$cwd" "$tmp"
mkdir -m 700 "$home" "$cwd" "$tmp"

keep_names=(PATH HTTPS_PROXY https_proxy HTTP_PROXY http_proxy NO_PROXY no_proxy SSL_CERT_FILE SSL_CERT_DIR REQUESTS_CA_BUNDLE)
keep_values=()
for n in "${keep_names[@]}"; do
  keep_values+=("${!n-__pp_unset__}")
done

# OIDC sign-in: a new token just before the scan (GitHub tokens are valid
# for a short time only).
id_token=""
identity=""
if [ "$auth" = oidc ]; then
  audience_q="$(printf '%s' "$oidc_audience" | jq -sRr @uri)"
  rc=0
  response="$(curl -q -sS --connect-timeout 5 --max-time 15 \
    --retry 2 --retry-delay 2 --retry-max-time 50 \
    -w '\n%{http_code}' \
    -H @<(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN") \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${audience_q}")" || rc=$?
  code="" body=""
  [ "$rc" -ne 0 ] || split_response "$response"
  if [ "$rc" -eq 0 ] && [ "$code" = 200 ]; then
    id_token="$(printf '%s' "$body" | jq -r '(.value // empty) | select(type == "string")' 2>/dev/null || true)"
  fi
  response="" body=""
  [ -z "$id_token" ] || mask "$id_token"
  if [ "$rc" -ne 0 ]; then
    fail "the action could not get the OIDC token for the Cycode sign-in from GitHub (curl exit $rc). Run the job again."
  elif [ -z "$id_token" ]; then
    fail "GitHub did not give an OIDC token for the Cycode sign-in (HTTP $code). Check that the job has permissions: id-token: write."
  fi
  # The claims that Cycode checks (not secret), for the log.
  identity="$(printf '%s' "$id_token" | jq -rR '
    split(".")[1] | gsub("-"; "+") | gsub("_"; "/")
    | (. + ("=" * ((4 - length % 4) % 4)))
    | @base64d | fromjson
    | "iss=\(.iss // "?"), aud=\(.aud // "?"), repository=\(.repository // "?"), repository_owner=\(.repository_owner // "?"), ref=\(.ref // "?"), sub=\(.sub // "?")"' 2>/dev/null || true)"
  identity="$(clean "${identity:-claims not readable}")"
  echo "Cycode sign-in with OIDC: client ID and the job's OIDC token ($identity)."
fi

echo "Scanning $(jq '.files | length' "$PLAN") package(s) for secrets with the Cycode CLI (time limit ${SCAN_TIMEOUT_SECONDS} s)."
rc=0
(
  cd "$cwd"
  # Remove every exported variable of the job, then set only what the CLI needs.
  for v in $(compgen -e); do
    unset "$v" 2>/dev/null || true
  done
  for i in "${!keep_names[@]}"; do
    [ "${keep_values[$i]}" = __pp_unset__ ] || export "${keep_names[$i]}=${keep_values[$i]}"
  done
  export HOME="$home" TMPDIR="$tmp" LANG=C.UTF-8 LC_ALL=C.UTF-8 TERM=dumb NO_COLOR=1 COLUMNS=4000
  export GIT_CEILING_DIRECTORIES="$work_dir" GIT_CONFIG_NOSYSTEM=1
  export CYCODE_API_URL="$api_url" CYCODE_APP_URL="$app_url"
  export CYCODE_CLIENT_ID="$client_id"
  if [ "$auth" = oidc ]; then
    export CYCODE_ID_TOKEN="$id_token"
  else
    export CYCODE_CLIENT_SECRET="$client_secret"
  fi
  exec timeout --kill-after=30 "$SCAN_TIMEOUT_SECONDS" "$cycode" \
    -o json --no-progress-meter --no-update-notifier \
    scan -t secret --stop-on-error path "$scan_root"
) >"$out" 2>"$err" || rc=$?
client_secret="" id_token=""

# The CLI's own messages (not the JSON). Workflow commands in them are off.
if [ -s "$err" ]; then
  stop="pp-stop-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  echo "::group::Cycode CLI messages"
  echo "::stop-commands::$stop"
  tail -n 100 "$err" | tr -d '\r'
  echo "::$stop::"
  echo "::endgroup::"
fi

result="$WORK_DIR/scan-result.json"
python3 -I "$here/scan-result.py" "$out" "$rc" "$scan_root" >"$result" \
  || fail "internal error: cannot read the output of the Cycode CLI."
status="$(jq -r .status "$result")"
# findings is the count only when the status is found; else it stays 0.
case "$status" in
  clean) scan_status=clean ;;
  found)
    scan_status=found
    scan_findings="$(jq '.findings | length' "$result")"
    ;;
  *) scan_status=error ;;
esac

# ── 3. Report ──────────────────────────────────────────────────────────────
jq -r '.report_urls[]' "$result" | while IFS= read -r u; do echo "Cycode report: $u"; done
summary '### cloudsmith-publish: secret scan' ''
case "$status" in
  clean)
    echo "The scan found no secret. Scan ID(s): $(jq -r '.scan_ids | join(", ")' "$result")."
    summary 'The Cycode secret scan found no secret.' ''
    ;;
  found)
    n="$(jq '.findings | length' "$result")"
    summary "The Cycode secret scan found $n secret(s). Nothing was published." '' \
      '| Package | File in the package | Line | Type |' '| --- | --- | --- | --- |'
    jq -r '.findings[] | "| `\(.package)` | `\(.file)` | \(.line // "?") | \(.type) |"' "$result" \
      | while IFS= read -r row; do summary "$row"; done
    jq -r '.findings[] | "::error title=cloudsmith-publish secret::\(.package): \(.file) line \(.line // "?"): \(.type)"' "$result"
    fail "the Cycode secret scan found $n secret(s) in the packages. Nothing is published. Remove the secrets from the packages (and rotate them), or ask the Cycode admins to mark a false positive."
    ;;
  *)
    jq -r '.messages[]' "$result" | while IFS= read -r m; do echo "Cycode: $m"; done
    summary "The Cycode secret scan did not complete. Nothing was published." ''
    msg="$(jq -r '.messages | join("; ")' "$result")"
    case "$rc:$msg" in
      124:* | 137:*) hint=" The scan did not end within $SCAN_TIMEOUT_SECONDS seconds." ;;
      *auth_error*)
        if [ "$auth" = oidc ]; then
          hint=" Check cycode-client-id and cycode-api-url (US or EU tenant), and that the Cycode service account allows OIDC for this run: issuer, audience and claims must match the token ($identity)."
        else
          hint=" Check the secrets that you pass as cycode-client-id and cycode-client-secret, and cycode-api-url (US or EU tenant)."
        fi
        ;;
      *) hint=" Run the job again. If it fails again, report it to OSPO with this log." ;;
    esac
    fail "the Cycode secret scan could not run or could not be checked (exit code $rc): $(clean "$msg"). Nothing is published.$hint"
    ;;
esac
