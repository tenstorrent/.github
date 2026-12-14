#!/usr/bin/env bash
# shellcheck disable=SC2016 # Backticks are Markdown in the job summary, not commands.
# Step "scan" of package-publish. Fail closed.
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
# Secrets: the client secret gets '::add-mask::' at once. It is only in the
# environment of the CLI process, never in argv or in a file.
#
# Writes: outputs status (clean, found, error) and findings (count)
# Reads:  WORK_DIR PP_CYCODE_CLIENT_ID PP_CYCODE_CLIENT_SECRET PP_CYCODE_API_URL
#         PP_CYCODE_APP_URL GITHUB_ACTION_PATH GITHUB_STEP_SUMMARY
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
if [ -z "$client_id" ] || [ -z "$client_secret" ]; then
  fail "the Cycode client ID or client secret is empty. Pass both inputs from secrets."
fi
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
  export CYCODE_CLIENT_ID="$client_id" CYCODE_CLIENT_SECRET="$client_secret"
  exec timeout --kill-after=30 "$SCAN_TIMEOUT_SECONDS" "$cycode" \
    -o json --no-progress-meter --no-update-notifier \
    scan -t secret --stop-on-error path "$scan_root"
) >"$out" 2>"$err" || rc=$?
client_secret=""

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
summary '### package-publish: secret scan' ''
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
    jq -r '.findings[] | "::error title=package-publish secret::\(.package): \(.file) line \(.line // "?"): \(.type)"' "$result"
    fail "the Cycode secret scan found $n secret(s) in the packages. Nothing is published. Remove the secrets from the packages (and rotate them), or ask the Cycode admins to mark a false positive."
    ;;
  *)
    jq -r '.messages[]' "$result" | while IFS= read -r m; do echo "Cycode: $m"; done
    summary "The Cycode secret scan did not complete. Nothing was published." ''
    msg="$(jq -r '.messages | join("; ")' "$result")"
    case "$rc:$msg" in
      124:* | 137:*) hint=" The scan did not end within $SCAN_TIMEOUT_SECONDS seconds." ;;
      *auth_error*) hint=" Check the secrets that you pass as cycode-client-id and cycode-client-secret, and cycode-api-url (US or EU tenant)." ;;
      *) hint=" Run the job again. If it fails again, report it to OSPO with this log." ;;
    esac
    fail "the Cycode secret scan could not run or could not be checked (exit code $rc): $(clean "$msg"). Nothing is published.$hint"
    ;;
esac
