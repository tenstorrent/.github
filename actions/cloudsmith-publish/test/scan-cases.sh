#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015 # Single quotes hold JSON and Markdown, not expansions.
# Test helper for .github/workflows/cloudsmith-publish-test.yml. Not used by the action.
# Runs scan.sh with a fake Cycode CLI (no network, no real credentials).
# Checks:
#   - only a proven clean scan passes: exit 0, a result with an empty
#     errors list, no detection and a scan ID;
#   - the Cycode CLI "soft fail" (exit 0 with an auth_error, as the real CLI
#     3.28.3 does with a wrong client secret) fails the step;
#   - an error object, no output, a non-zero exit without findings, no
#     scan ID, scan_ids that is not a list of non-empty strings (a string
#     would read as one ID per character), a detection that is not an
#     object and a detections value that is not a list each fail the step;
#   - the outputs status (clean, found, error) and findings (a count) are
#     written on every exit; findings is 0 unless the status is found, and
#     a finding with an error is found;
#   - findings fail the step and are listed by package, file and line,
#     without the secret value;
#   - the client secret is masked first and is never in argv;
#   - the CLI gets a clean environment: no job variable (CYCODE_API_URL,
#     SCAN_BATCH_*, GITHUB_TOKEN), a new HOME, the proxy settings kept;
#   - an ignore file above the scan folder stops the scan;
#   - OIDC sign-in (client secret empty): a new GitHub token with the
#     audience cycode-oidc-audience goes to the CLI only as CYCODE_ID_TOKEN
#     (masked first, never in argv or the log); no client secret and no
#     request token in the CLI environment; a job CYCODE_ID_TOKEN never
#     reaches the CLI; a refused token request stops the scan before the CLI.
#     (The real Cycode CLI is not used here.)
set -euo pipefail
# shellcheck source=helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

secret='dummy-cycode-secret-7f3a9c'
leak='leak-marker-value-91b2'
request_token='dummy-request-token-c0de42'
claims='{"iss":"https://token.actions.githubusercontent.com","aud":"cycode","repository":"tenstorrent/scratch-package-publish","repository_owner":"tenstorrent","ref":"refs/heads/main","sub":"repo:tenstorrent/scratch-package-publish:ref:refs/heads/main"}'
jwt="$(b64url '{"alg":"RS256","typ":"JWT"}').$(b64url "$claims").dummycycodesignature42"
oidc=(PP_CYCODE_AUTH=oidc PP_CYCODE_CLIENT_SECRET= PP_CYCODE_OIDC_AUDIENCE=cycode
  ACTIONS_ID_TOKEN_REQUEST_URL='https://token.invalid/oidc?api-version=2.0'
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="$request_token")

# make_work <folder>: a work folder as prepare.sh and unpack.sh leave it,
# with a fake Cycode CLI in cycode-venv/bin.
make_work() {
  local w="$1"
  mkdir -p "$w/scan/001-tool_1.0_amd64.deb/data/etc" "$w/cycode-venv/bin"
  printf 'password=abc\n' >"$w/scan/001-tool_1.0_amd64.deb/data/etc/tool.conf"
  echo '{"files":[{"id":"001","name":"tool_1.0_amd64.deb"}],"uploads":[]}' >"$w/plan.json"
  cat >"$w/cycode-venv/bin/cycode" <<'FAKE'
#!/usr/bin/env bash
here="$(cd "$(dirname "$0")" && pwd)"
printf '%s\n' "$*" >"$here/argv"
env >"$here/env"
root="${!#}"
case "$(cat "$here/mode")" in
  clean) printf '{\n  "scan_ids": ["scan-1"],\n  "detections": [],\n  "report_urls": ["https://app.cycode.com/r/1"],\n  "errors": []\n}\n' ;;
  warning-then-clean) printf 'some warning text {not json\n{"scan_ids":["scan-1"],"detections":[],"report_urls":[],"errors":[]}\n' ;;
  found)
    printf '{"scan_ids":["scan-2"],"detections":[{"type":"secret","message":"Secret of type password","detection_type_id":"t1","detection_rule_id":"r1","detection_details":{"file_path":"%s/001-tool_1.0_amd64.deb/data/etc","file_name":"tool.conf","line_in_file":3,"value":"LEAK"}}],"report_urls":[],"errors":[]}\n' "$root" | sed "s/LEAK/$(cat "$here/leak")/"
    exit 1 ;;
  found-soft) printf '{"scan_ids":["scan-3"],"detections":[{"type":"secret","message":"m","detection_details":{"file_path":"%s/001-tool_1.0_amd64.deb/control","file_name":"postinst","line":7}}],"report_urls":[],"errors":[]}\n' "$root" ;;
  auth) printf '{\n  "scan_ids": [],\n  "detections": [],\n  "report_urls": [],\n  "errors": [{"code": "auth_error", "message": "Unable to authenticate to Cycode", "soft_fail": true}]\n}\n' ;;
  errordoc) printf '{"error": "no_relevant_files", "message": "relevant files to scan are not found"}\n' ;;
  nothing) ;;
  exit2) printf '{"scan_ids":["s"],"detections":[],"report_urls":[],"errors":[]}\n'; exit 2 ;;
  noid) printf '{"scan_ids":[],"detections":[],"report_urls":[],"errors":[]}\n' ;;
  idstring) printf '{"scan_ids":"scan-1","detections":[],"report_urls":[],"errors":[]}\n' ;;
  idnumber) printf '{"scan_ids":[1],"detections":[],"report_urls":"https://app.cycode.com/r/1","errors":[]}\n' ;;
  idcontrol) printf '{"scan_ids":["\\n"],"detections":[],"report_urls":[],"errors":[]}\n' ;;
  idcolons) printf '{"scan_ids":["scan-1","::"],"detections":[],"report_urls":[],"errors":[]}\n' ;;
  found-and-error) printf '{"scan_ids":["scan-4"],"detections":[{"type":"secret","message":"m","detection_details":{"file_path":"%s/001-tool_1.0_amd64.deb/data/etc","file_name":"tool.conf","line":2}}],"report_urls":[],"errors":[{"code":"upload_error","message":"one batch failed"}]}\n' "$root" ;;
  nonobject) printf '{"scan_ids":["s"],"detections":["not an object"],"report_urls":[],"errors":[]}\n' ;;
  nulldets) printf '{"scan_ids":["s"],"detections":null,"report_urls":[],"errors":[]}\n' ;;
esac
exit 0
FAKE
  chmod +x "$w/cycode-venv/bin/cycode"
  printf '%s' "$leak" >"$w/cycode-venv/bin/leak"
}

# run_scan <mode> [VAR=value ...]: sets rc, log, wdir.
run_scan() {
  local mode="$1"; shift
  wdir="$work/w-$mode"
  rm -rf "$wdir"
  make_work "$wdir"
  printf '%s' "$mode" >"$wdir/cycode-venv/bin/mode"
  : >"$work/summary"
  : >"$work/output"
  rc=0
  reset_fake
  log="$(env -i PATH="$work/bin:$PATH" HOME="$work" \
    WORK_DIR="$wdir" GITHUB_ACTION_PATH="$action" GITHUB_STEP_SUMMARY="$work/summary" \
    GITHUB_OUTPUT="$work/output" "${fake_env[@]}" FAKE_JWT="$jwt" \
    CYCODE_ID_TOKEN=job-level-id-token CYCODE_CLIENT_SECRET=job-level-secret \
    PP_CYCODE_AUTH=secret PP_CYCODE_OIDC_AUDIENCE=cycode \
    PP_CYCODE_CLIENT_ID=dummy-client-id PP_CYCODE_CLIENT_SECRET="$secret" \
    PP_CYCODE_API_URL=https://api.cycode.com PP_CYCODE_APP_URL=https://app.cycode.com \
    CYCODE_API_URL=https://evil.example.com SCAN_BATCH_MAX_SIZE_IN_BYTES=1 GITHUB_TOKEN=dummy-gh-token \
    HTTPS_PROXY=http://proxy.invalid:3128 \
    "$@" \
    bash "$action/scan.sh" 2>&1)" || rc=$?
}

# expect_outputs <name> <status> <findings>
expect_outputs() {
  local got
  got="$(tr '\n' ' ' <"$work/output")"
  [ "$got" = "status=$2 findings=$3 " ] && ok || bad "$1: outputs are '$got', expected status=$2 findings=$3"
}

run_scan clean
expect_rc clean 0
expect_has clean "The scan found no secret. Scan ID(s): scan-1."
expect_has clean "Cycode report: https://app.cycode.com/r/1"
expect_outputs clean clean 0
[ "$(printf '%s\n' "$log" | head -n 1)" = "::add-mask::$secret" ] && ok || bad "clean: the first line is not the mask of the client secret"
[[ "$(printf '%s\n' "$log" | grep -v '^::add-mask::')" != *"$secret"* ]] && ok || bad "clean: the secret is in the log"
argv="$(cat "$wdir/cycode-venv/bin/argv")"
[ "$argv" = "-o json --no-progress-meter --no-update-notifier scan -t secret --stop-on-error path $wdir/scan" ] && ok || bad "clean: argv is '$argv'"
[[ "$argv" != *"$secret"* ]] && ok || bad "clean: the secret is in argv"
cli_env="$(cat "$wdir/cycode-venv/bin/env")"
for want in "CYCODE_API_URL=https://api.cycode.com" "CYCODE_APP_URL=https://app.cycode.com" \
  "CYCODE_CLIENT_ID=dummy-client-id" "CYCODE_CLIENT_SECRET=$secret" "HOME=$wdir/cycode-home" \
  "HTTPS_PROXY=http://proxy.invalid:3128" "TMPDIR=$wdir/cycode-tmp"; do
  [[ $'\n'"$cli_env"$'\n' == *$'\n'"$want"$'\n'* ]] && ok || bad "clean: the CLI environment has no '$want'"
done
for unwanted in SCAN_BATCH_MAX_SIZE_IN_BYTES GITHUB_TOKEN PP_CYCODE_CLIENT_SECRET WORK_DIR GITHUB_STEP_SUMMARY CYCODE_ID_TOKEN; do
  [[ $'\n'"$cli_env" != *$'\n'"$unwanted="* ]] && ok || bad "clean: the CLI environment has $unwanted"
done
[ ! -s "$work/argv" ] && ok || bad "clean: secret sign-in made a curl request"

run_scan warning-then-clean
expect_rc "text before the JSON" 0

run_scan found
expect_rc found 1
expect_has found "found 1 secret(s) in the packages. Nothing is published."
expect_has found "::error title=cloudsmith-publish secret::tool_1.0_amd64.deb: data/etc/tool.conf line 3: secret"
expect_not found "$leak"
expect_outputs found found 1
summary_text="$(cat "$work/summary")"
[[ "$summary_text" == *'| `tool_1.0_amd64.deb` | `data/etc/tool.conf` | 3 | secret |'* ]] && ok || bad "found: the summary row is missing"
[[ "$summary_text" != *"$leak"* ]] && ok || bad "found: the secret value is in the summary"

run_scan found-soft
expect_rc "finding with exit 0" 1
expect_has "finding with exit 0" "control/postinst line 7"
expect_outputs "finding with exit 0" found 1

run_scan found-and-error
expect_rc "finding and an error" 1
expect_has "finding and an error" "found 1 secret(s)"
expect_outputs "finding and an error" found 1

run_scan auth
expect_rc "soft-fail auth error" 1
expect_has "soft-fail auth error" "could not run or could not be checked"
expect_has "soft-fail auth error" "auth_error"
expect_has "soft-fail auth error" "Check the secrets that you pass as cycode-client-id"
expect_outputs "soft-fail auth error" error 0

run_scan errordoc
expect_rc "error object" 1
expect_has "error object" "no_relevant_files"

run_scan nothing
expect_rc "no output" 1
expect_has "no output" "gave no scan result"

run_scan exit2
expect_rc "exit 2 without findings" 1
expect_has "exit 2 without findings" "exit code 2 and no finding"

run_scan noid
expect_rc "no scan ID" 1
expect_has "no scan ID" "reported no scan ID"
expect_outputs "no scan ID" error 0

run_scan idstring
expect_rc "scan_ids a string" 1
expect_has "scan_ids a string" "no valid scan_ids list"
expect_outputs "scan_ids a string" error 0

run_scan idnumber
expect_rc "scan_ids not strings" 1
expect_has "scan_ids not strings" "no valid scan_ids list"
expect_not "scan_ids not strings" "Cycode report: h"

# clean() removes control characters and '::'. An ID that is empty after
# that proves no scan.
run_scan idcontrol
expect_rc "scan ID only a control character" 1
expect_has "scan ID only a control character" "no valid scan_ids list"
expect_outputs "scan ID only a control character" error 0

run_scan idcolons
expect_rc "scan ID only '::'" 1
expect_has "scan ID only '::'" "no valid scan_ids list"
expect_outputs "scan ID only '::'" error 0

run_scan nonobject
expect_rc "detection not an object" 1
expect_has "detection not an object" "a detection that is not an object"
expect_outputs "detection not an object" error 0

run_scan nulldets
expect_rc "detections null" 1
expect_has "detections null" "no valid detections list"
expect_outputs "detections null" error 0

run_scan clean PP_CYCODE_CLIENT_SECRET=
expect_rc "empty secret" 1
expect_has "empty secret" "client secret is empty"
expect_outputs "empty secret" error 0

# ── OIDC sign-in ───────────────────────────────────────────────────────────
run_scan clean "${oidc[@]}"
expect_rc "oidc clean" 0
expect_outputs "oidc clean" clean 0
[ "$(printf '%s\n' "$log" | head -n 1)" = "::add-mask::$jwt" ] && ok || bad "oidc clean: the first line is not the mask of the OIDC token"
[[ "$(printf '%s\n' "$log" | grep -v '^::add-mask::')" != *"$jwt"* ]] && ok || bad "oidc clean: the OIDC token is in the log"
[[ "$log" != *"$request_token"* ]] && ok || bad "oidc clean: the request token is in the log"
expect_has "oidc clean" "Cycode sign-in with OIDC: client ID and the job's OIDC token (iss=https://token.actions.githubusercontent.com, aud=cycode, repository=tenstorrent/scratch-package-publish, repository_owner=tenstorrent, ref=refs/heads/main, sub=repo:tenstorrent/scratch-package-publish:ref:refs/heads/main)."
cli_env="$(cat "$wdir/cycode-venv/bin/env")"
for want in "CYCODE_CLIENT_ID=dummy-client-id" "CYCODE_ID_TOKEN=$jwt" "CYCODE_API_URL=https://api.cycode.com" "HOME=$wdir/cycode-home"; do
  [[ $'\n'"$cli_env"$'\n' == *$'\n'"$want"$'\n'* ]] && ok || bad "oidc clean: the CLI environment has no '$want'"
done
for unwanted in CYCODE_CLIENT_SECRET ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL PP_CYCODE_OIDC_AUDIENCE; do
  [[ $'\n'"$cli_env" != *$'\n'"$unwanted="* ]] && ok || bad "oidc clean: the CLI environment has $unwanted"
done
argv="$(cat "$wdir/cycode-venv/bin/argv")"
[ "$argv" = "-o json --no-progress-meter --no-update-notifier scan -t secret --stop-on-error path $wdir/scan" ] && ok || bad "oidc clean: CLI argv is '$argv'"
curl_argv="$(cat "$work/argv")"
[ "$(grep -c 'audience=' "$work/argv")" = 1 ] && ok || bad "oidc clean: not exactly one token request"
[[ "$curl_argv" == *"https://token.invalid/oidc?api-version=2.0&audience=cycode"* ]] && ok || bad "oidc clean: the token request has no audience 'cycode'"
[[ "$curl_argv" != *"$request_token"* ]] && ok || bad "oidc clean: the request token is in curl argv"
[[ "$(cat "$work/headers")" == *"Authorization: bearer $request_token"* ]] && ok || bad "oidc clean: the request token is not in a header file"

run_scan clean "${oidc[@]}" PP_CYCODE_OIDC_AUDIENCE='https://cycode.example/a b'
expect_rc "oidc bad audience" 1
expect_has "oidc bad audience" "the Cycode OIDC audience is not valid"
run_scan clean "${oidc[@]}" PP_CYCODE_OIDC_AUDIENCE='https://cycode.example/aud'
expect_rc "oidc other audience" 0
[[ "$(cat "$work/argv")" == *"&audience=https%3A%2F%2Fcycode.example%2Faud"* ]] && ok || bad "oidc other audience: not URL-encoded"

run_scan auth "${oidc[@]}"
expect_rc "oidc auth error" 1
expect_outputs "oidc auth error" error 0
expect_has "oidc auth error" "the Cycode service account allows OIDC for this run: issuer, audience and claims must match the token (iss=https://token.actions.githubusercontent.com, aud=cycode,"

run_scan clean "${oidc[@]}" FAKE_OIDC=denied
expect_rc "oidc token refused" 1
expect_has "oidc token refused" "GitHub did not give an OIDC token for the Cycode sign-in (HTTP 403)"
expect_outputs "oidc token refused" error 0
[ ! -e "$wdir/cycode-venv/bin/argv" ] && ok || bad "oidc token refused: the CLI ran"

run_scan clean "${oidc[@]}" FAKE_OIDC=refused
expect_rc "oidc no connection" 1
expect_has "oidc no connection" "could not get the OIDC token for the Cycode sign-in from GitHub (curl exit 7)"

run_scan clean "${oidc[@]}" ACTIONS_ID_TOKEN_REQUEST_TOKEN=
expect_rc "oidc no id-token permission" 1
expect_has "oidc no id-token permission" "Add 'permissions: id-token: write' to this job, or pass cycode-client-secret."

run_scan clean "${oidc[@]}" PP_CYCODE_CLIENT_SECRET="$secret"
expect_rc "oidc with a secret" 1
expect_has "oidc with a secret" "internal error: OIDC sign-in, but a client secret is set."

run_scan clean "${oidc[@]}" PP_CYCODE_AUTH=other
expect_rc "unknown sign-in mode" 1
expect_has "unknown sign-in mode" "unknown Cycode sign-in mode"

run_scan clean "${oidc[@]}" PP_CYCODE_CLIENT_ID=
expect_rc "oidc no client id" 1
expect_has "oidc no client id" "the Cycode client ID is empty"

# An ignore file above the scan folder could hide files.
wdir="$work/above/w"
mkdir -p "$work/above"
printf '*\n' >"$work/above/.gitignore"
make_work "$wdir"
printf clean >"$wdir/cycode-venv/bin/mode"
rc=0
: >"$work/output"
log="$(env -i PATH="$PATH" HOME="$work" WORK_DIR="$wdir" GITHUB_ACTION_PATH="$action" \
  GITHUB_OUTPUT="$work/output" PP_CYCODE_AUTH=secret PP_CYCODE_CLIENT_ID=id PP_CYCODE_CLIENT_SECRET="$secret" \
  PP_CYCODE_API_URL=https://api.cycode.com PP_CYCODE_APP_URL=https://app.cycode.com \
  bash "$action/scan.sh" 2>&1)" || rc=$?
expect_rc "ignore file above" 1
expect_has "ignore file above" "$work/above/.gitignore can hide files from the scan"
[ ! -e "$wdir/cycode-venv/bin/argv" ] && ok || bad "ignore file above: the CLI ran"
expect_outputs "ignore file above" error 0

finish
