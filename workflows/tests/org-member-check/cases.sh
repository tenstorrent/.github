#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016 # ok never fails; '${{ }}' in single quotes is workflow text, not shell.
# Offline tests of .github/workflows/org-member-check.yml. Not used by the
# workflow.
#
# The workflow keeps its logic inline in run: blocks (a called workflow has no
# safe way to load a script of its own commit). This file takes the run:
# blocks, the env: maps and the with: maps out of the workflow file (helper
# extract-steps.rb) and runs the job as the runner does: step by step, with
# `bash --noprofile --norc -eo pipefail`, each step with its own env:.
# Expressions in env: and with: are set from the values of the case. An
# unknown expression stops the test.
#
# No network, no sign-in, no token. The step "Get token" (the shared action)
# is not run: the test records the role and the token name it would get and
# gives a dummy token. A fake curl on PATH answers GitHub API requests from a
# table of the case, records each request, and fails a request that is not in
# the table. The API address is an .invalid name.
#
# Checks:
#   - static: one job; only known keys at the top, in the job and in each
#     step (so for example continue-on-error fails the test); job permissions
#     exactly id-token: write; the step order and if: conditions; no '${{' and no
#     curl -L in a run: block; the shared action pinned by the expected SHA;
#     role from inputs.role and the fixed token name org-member-check; the
#     ALLOWED_TEAMS line and its marker comment;
#   - team not given: for each case, the result, the outputs, the sign-in,
#     the curl arguments and the log are the same as with the v1.0.0 file;
#   - role: default, valid names, empty, bad names, shell characters;
#   - team: not in the list, bad slug, shell characters, list with commas,
#     team lookup and child team lookup errors, child teams, membership
#     active, pending, 404, errors; member false; user-id only;
#   - pull_request_target is refused before the sign-in, also with team;
#   - every case: no login and no id in the log or the step summary, every log
#     line is one of the known lines, no curl -L, no answer after a failure.
#
# Usage: bash workflows/tests/org-member-check/cases.sh
# Needs bash, ruby, jq and git (the v1.0.0 file is read from commit
# 430ce7b349249ebf0cce8616ddac810264e21c3d; a shallow clone must hold it).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
workflow="$repo/.github/workflows/org-member-check.yml"
v100_commit=430ce7b349249ebf0cce8616ddac810264e21c3d
# The exact ALLOWED_TEAMS of this release. Written here on purpose, never read
# from the workflow: a change of the allowed teams must also change this line.
expected_teams='regression-approve'
# The exact shared action pin of this release (vault-secrets-v1.2.1). Written
# here on purpose: a change of the pin must also change this line.
expected_vault_uses=tenstorrent/.github/actions/vault-secrets@e7bbbb4b59379794afbb2060869c0529bb6a5b63
api=https://github-api.invalid
dummy_token=dummy-token-not-real-0000
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

status=0
pass=0
fails=0
ran=0

# ── Fake curl ───────────────────────────────────────────────────────────────
mkdir -p "$work/bin" "$work/home"
cat >"$work/bin/curl" <<'FAKE'
#!/usr/bin/env bash
# Fake curl of the tests. Answers from the table $FAKE_TABLE:
#   METHOD<TAB>PATH<TAB>STATUS<TAB>BODY
# STATUS x<N> makes curl exit with code N and print no status.
set -euo pipefail
{ for a in "$@"; do printf '%s\n' "$a"; done; printf -- '--end-of-call--\n'; } >>"$FAKE_ARGV"
method=GET out="" fmt="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) fmt="$2"; shift 2 ;;
    -X) method="$2"; shift 2 ;;
    -H | --connect-timeout | --max-time | --retry | --retry-max-time) shift 2 ;;
    -sS) shift ;;
    http://* | https://*) url="$1"; shift ;;
    *) printf 'UNKNOWN-ARGUMENT\n' >>"$FAKE_CALLS"; exit 2 ;;
  esac
done
case "$url" in
  "$FAKE_API"/*) path="${url#"$FAKE_API"}" ;;
  *) printf 'OTHER-HOST\n' >>"$FAKE_CALLS"; exit 6 ;;
esac
printf '%s %s\n' "$method" "$path" >>"$FAKE_CALLS"
while IFS=$'\t' read -r m p st b; do
  [ "$m" = "$method" ] && [ "$p" = "$path" ] || continue
  case "$st" in x*) exit "${st#x}" ;; esac
  if [ -n "$out" ] && [ "$out" != /dev/null ]; then printf '%s' "$b" >"$out"; fi
  [ "$fmt" != '%{http_code}' ] || printf '%s' "$st"
  exit 0
done <"$FAKE_TABLE"
exit 7
FAKE
chmod +x "$work/bin/curl"

# ── Load a workflow file ────────────────────────────────────────────────────
# load <workflow file> <folder>
load() {
  mkdir -p "$2"
  ruby "$here/extract-steps.rb" "$1" "$2"
}
load "$workflow" "$work/wf"
if git -C "$repo" cat-file -e "$v100_commit:.github/workflows/org-member-check.yml" 2>/dev/null; then
  git -C "$repo" show "$v100_commit:.github/workflows/org-member-check.yml" >"$work/v100.yml"
  load "$work/v100.yml" "$work/v100"
else
  echo "FAIL: commit $v100_commit is not in this clone. Fetch it (for example: checkout with fetch-depth 0)."
  exit 1
fi

# tsv_get <file> <key>: the value of key in a KEY<TAB>VALUE file.
tsv_get() {
  awk -F '\t' -v k="$2" '$1 == k { sub(/^[^\t]*\t/, ""); print; f = 1 } END { exit !f }' "$1"
}

ok() { pass=$((pass + 1)); }
bad() {
  echo "FAIL: [$case_name] $1"
  if [ -f "$work/log" ]; then sed 's/^/  | /' "$work/log"; fi
  status=1
  fails=$((fails + 1))
}

# ── Static checks ───────────────────────────────────────────────────────────
case_name=static
W="$work/wf"
if [ "$(tr '\n' ' ' <"$W/steps")" = "guard vault ask step3 " ]; then ok; else bad "step order: $(tr '\n' ' ' <"$W/steps")"; fi
[ -z "$(cat "$W/step.guard.if")" ] && ok || bad "guard has an if:"
# Only known keys. A key that changes how the runner treats a failure (for
# example continue-on-error) or the job (for example container) fails here.
# want_keys <file> <key>...: the file lists exactly these keys.
want_keys() {
  local f="$1"; shift
  local want got
  want="$(printf '%s\n' "$@" | sort)"
  got="$(cat "$f")"
  [ "$got" = "$want" ] && ok || bad "keys of $(basename "$f"): expected [$(printf '%s' "$want" | tr '\n' ' ')] got [$(printf '%s' "$got" | tr '\n' ' ')]"
}
want_keys "$W/top-keys" name on permissions env jobs
want_keys "$W/job-keys" name runs-on timeout-minutes permissions outputs steps
want_keys "$W/step.guard.keys" name id shell env run
want_keys "$W/step.vault.keys" name id if uses with
want_keys "$W/step.ask.keys" name id if shell env run
want_keys "$W/step.step3.keys" name if shell env run
[ "$(cat "$W/job-permissions")" = "$(printf 'id-token\twrite')" ] && ok || bad "job permissions are not exactly id-token: write"
[ "$(cat "$W/step.vault.if")" = "steps.guard.outputs.valid == 'true'" ] && ok || bad "vault if: changed"
[ "$(cat "$W/step.ask.if")" = "steps.guard.outputs.valid == 'true'" ] && ok || bad "ask if: changed"
[ "$(cat "$W/step.step3.if")" = "always() && steps.vault.outputs.token != ''" ] && ok || bad "revoke if: changed"
for k in guard ask step3; do
  [ "$(cat "$W/step.$k.shell")" = bash ] && ok || bad "step $k: shell is not bash"
done
for f in "$W"/step.*.run; do
  if grep -qF '${{' "$f"; then bad "expression in a run: block: $(basename "$f")"; else ok; fi
  # -L, --location, or a group of short options with L.
  if grep -qE '(^|[[:space:]])(-[A-Za-z]*L[A-Za-z]*|--location[a-z-]*)([[:space:]]|$)' "$f"; then
    bad "curl -L in $(basename "$f")"
  else ok; fi
done
if [[ "$(cat "$W/step.vault.uses")" =~ ^tenstorrent/\.github/actions/vault-secrets@[0-9a-f]{40}$ ]]; then ok; else bad "shared action not pinned by SHA"; fi
[ "$(cat "$W/step.vault.uses")" = "$expected_vault_uses" ] && ok || bad "shared action pin is not the expected one"
[ "$(tsv_get "$W/step.vault.with" role)" = '${{ inputs.role }}' ] && ok || bad "vault role is not inputs.role"
[ "$(tsv_get "$W/step.vault.with" github-token)" = org-member-check ] && ok || bad "token name is not the fixed org-member-check"
[ "$(wc -l <"$W/step.vault.with" | tr -d ' ')" = 2 ] && ok || bad "vault with: has other keys"
[ "$(tsv_get "$W/inputs" role)" = org-member-check ] && ok || bad "role default is not org-member-check"
[ "$(tsv_get "$W/inputs" team)" = "" ] && ok || bad "team default is not empty"
[ "$(grep -c 'ALLOWED_TEAMS:' "$workflow")" = 1 ] && ok || bad "ALLOWED_TEAMS is not one line with its marker"
grep -qE '^  ALLOWED_TEAMS: [a-z0-9, -]+ # ALLOWED_TEAMS: decided by OSPO$' "$workflow" && ok || bad "ALLOWED_TEAMS line or marker comment"
allowed_list="$(tsv_get "$W/env.workflow" ALLOWED_TEAMS)"
[ "$allowed_list" = "$expected_teams" ] && ok || bad "ALLOWED_TEAMS is '$allowed_list', expected exactly '$expected_teams'"
team_ok="$(printf '%s' "$allowed_list" | tr ',' ' ' | awk '{ print $1 }')"
[ -n "$team_ok" ] && ok || bad "ALLOWED_TEAMS is empty"
# The patterns are ASCII only: LC_ALL=C is set before the first '=~'. (The
# en_US.UTF-8 cases below find a missing LC_ALL=C on Linux, not on macOS.)
for k in guard ask; do
  awk '/^export LC_ALL=C$/ { c = 1 } /=~/ { exit } END { exit !c }' "$W/step.$k.run" && ok || bad "step $k: no LC_ALL=C before the first pattern"
done
# role and team reach the shell only through env: from inputs.
for k in guard ask; do
  [ "$(tsv_get "$W/step.$k.env" TEAM)" = '${{ inputs.team }}' ] && ok || bad "step $k: TEAM not from inputs.team"
done
[ "$(tsv_get "$W/step.guard.env" ROLE)" = '${{ inputs.role }}' ] && ok || bad "guard: ROLE not from inputs.role"

# ── One case ────────────────────────────────────────────────────────────────
# Values of a case. new_case sets the defaults.
new_case() {
  case_name="$1"
  W="$work/wf"
  C_OWNER=tenstorrent
  C_EVENT=workflow_dispatch
  C_LOGIN=""
  C_USER_ID=""
  C_ROLE_GIVEN=0
  C_ROLE=""
  C_TEAM_GIVEN=0
  C_TEAM=""
  C_ALLOWED_GIVEN=0
  C_ALLOWED=""
  C_IDTOKEN=1
  C_SIGNIN=ok
  C_LANG=C.UTF-8
  C_PRIVATE=()
  : >"$work/table"
  rm -f "$work/canary"
}
role() { C_ROLE_GIVEN=1; C_ROLE="$1"; }
team() { C_TEAM_GIVEN=1; C_TEAM="$1"; }
private() { C_PRIVATE+=("$1"); }
# fixture <METHOD> <path> <status> [body]
fixture() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$work/table"; }

# input_value <name>: the value of an input (given, else the default).
input_value() {
  if ! awk -F '\t' -v k="$1" '$1 == k { f = 1 } END { exit !f }' "$W/inputs"; then
    echo "harness: input $1 is not declared" >&2
    return 1
  fi
  if [ "$1" = role ] && [ "$C_ROLE_GIVEN" = 1 ]; then R="$C_ROLE"; return 0; fi
  if [ "$1" = team ] && [ "$C_TEAM_GIVEN" = 1 ]; then R="$C_TEAM"; return 0; fi
  R="$(tsv_get "$W/inputs" "$1")"
}

# resolve <value>: sets R to the value the runner gives.
resolve() {
  case "$1" in
    *'${{'*) ;;
    *) R="$1"; return 0 ;;
  esac
  case "$1" in
    '${{ github.repository_owner }}') R="$C_OWNER" ;;
    '${{ github.event_name }}') R="$C_EVENT" ;;
    '${{ secrets.login }}') R="$C_LOGIN" ;;
    '${{ secrets.user-id }}') R="$C_USER_ID" ;;
    '${{ inputs.role }}') input_value role ;;
    '${{ inputs.team }}') input_value team ;;
    '${{ steps.vault.outputs.token }}') R="$S_TOKEN" ;;
    *) echo "harness: unknown expression: $1" >&2; exit 2 ;;
  esac
}

# out_get <step key> <name>: the last value the step wrote to GITHUB_OUTPUT.
out_get() {
  [ -f "$work/out.$1" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { printf "%s", v }' "$work/out.$1"
}

# run_step <step key>: sets step_rc.
run_step() {
  local key="$1" k v
  local -a envs=(
    PATH="$work/bin:$PATH" HOME="$work/home" LANG="$C_LANG"
    GITHUB_OUTPUT="$work/out.$key" GITHUB_STEP_SUMMARY="$work/summary"
    RUNNER_TEMP="$work/tmp" GITHUB_API_URL="$api"
    FAKE_TABLE="$work/table" FAKE_CALLS="$work/calls" FAKE_ARGV="$work/argv" FAKE_API="$api"
  )
  [ "$C_IDTOKEN" = 0 ] || envs+=(ACTIONS_ID_TOKEN_REQUEST_URL=https://token.invalid/not-used)
  while IFS=$'\t' read -r k v; do resolve "$v"; envs+=("$k=$R"); done <"$W/env.workflow"
  [ "$C_ALLOWED_GIVEN" = 0 ] || envs+=("ALLOWED_TEAMS=$C_ALLOWED")
  while IFS=$'\t' read -r k v; do resolve "$v"; envs+=("$k=$R"); done <"$W/env.job"
  while IFS=$'\t' read -r k v; do resolve "$v"; envs+=("$k=$R"); done <"$W/step.$key.env"
  step_rc=0
  (cd "$work/home" && env -i "${envs[@]}" bash --noprofile --norc -eo pipefail "$W/step.$key.run") \
    >>"$work/log" 2>&1 || step_rc=$?
}

# run_job: runs the job of the case on the workflow in $W.
run_job() {
  rm -rf "$work/tmp" "$work"/out.* "$work/log" "$work/calls" "$work/argv" "$work/summary"
  mkdir -p "$work/tmp"
  : >"$work/log"; : >"$work/calls"; : >"$work/argv"
  # Revoke, as the token would get it.
  fixture DELETE /installation/token 204
  S_TOKEN="" J_RESULT=ok J_SIGNIN=none J_KEY=none J_MEMBER="" J_TEAM_MEMBER=""
  run_step guard
  if [ "$step_rc" -ne 0 ]; then
    J_RESULT=fail
  elif [ "$(out_get guard valid)" = true ]; then
    resolve "$(tsv_get "$W/step.vault.with" role)"; J_SIGNIN="$R"
    resolve "$(tsv_get "$W/step.vault.with" github-token)"; J_KEY="$R"
    if [ "$C_SIGNIN" = ok ]; then
      S_TOKEN="$dummy_token"
      run_step ask
      [ "$step_rc" -eq 0 ] || J_RESULT=fail
    else
      echo "::error title=vault-secrets::sign-in refused (simulated)" >>"$work/log"
      J_RESULT=fail
    fi
  fi
  # always() && token != ''
  [ -z "$S_TOKEN" ] || run_step step3
  # Job outputs: '${{ steps.A.outputs.X || steps.B.outputs.Y }}'.
  local name expr re='^\$\{\{ steps\.([a-z]+)\.outputs\.([a-z-]+) \|\| steps\.([a-z]+)\.outputs\.([a-z-]+) \}\}$'
  while IFS=$'\t' read -r name expr; do
    [[ "$expr" =~ $re ]] || { echo "harness: unknown job output: $expr" >&2; exit 2; }
    R="$(out_get "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")"
    [ -n "$R" ] || R="$(out_get "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}")"
    case "$name" in
      member) J_MEMBER="$R" ;;
      team-member) J_TEAM_MEMBER="$R" ;;
      *) echo "harness: unknown job output name $name" >&2; exit 2 ;;
    esac
  done <"$W/job-outputs"
  ran=$((ran + 1))
}

# Checks of every run: privacy, log lines, no -L, the dummy token.
common_checks() {
  local p line
  # Empty values are skipped by the loop below.
  for p in "$C_LOGIN" "$C_USER_ID" ${C_PRIVATE[@]+"${C_PRIVATE[@]}"}; do
    [ -n "$p" ] || continue
    if grep -qiF -- "$p" "$work/log"; then bad "log holds a login or id"; return; fi
    if [ -f "$work/summary" ] && grep -qiF -- "$p" "$work/summary"; then bad "summary holds a login or id"; return; fi
  done
  if [ -s "$work/summary" ]; then bad "the step summary is not empty"; return; fi
  if grep -qF -- "$dummy_token" "$work/log" "$work/argv"; then bad "token in the log or in curl argv"; return; fi
  while IFS= read -r line; do
    case "$line" in
      'Caller and values checked.' | 'Done.' | 'Token revoked.') ;;
      '::error title=org-member-check::'* | '::warning title=org-member-check::Token revoke answered HTTP '*) ;;
      '::error title=vault-secrets::sign-in refused (simulated)') ;;
      'jq: '* | 'parse error'*) ;;
      *) bad "unknown log line"; return ;;
    esac
  done <"$work/log"
  if grep -qE '^(-[A-Za-z]*L[A-Za-z]*|--location.*)$' "$work/argv"; then bad "curl was called with -L"; return; fi
  if grep -qE '^(UNKNOWN-ARGUMENT|OTHER-HOST)$' "$work/calls"; then bad "curl: unknown argument or host"; return; fi
  ok
}

# want_ok <member> <team-member>
want_ok() {
  if [ "$J_RESULT" != ok ]; then bad "expected success, the job failed"; return; fi
  [ "$J_MEMBER" = "$1" ] || { bad "member: expected '$1', got '$J_MEMBER'"; return; }
  [ "$J_TEAM_MEMBER" = "$2" ] || { bad "team-member: expected '$2', got '$J_TEAM_MEMBER'"; return; }
  grep -q '^::error' "$work/log" && { bad "error line on success"; return; }
  ok
}
# want_fail <message part>: the job fails with this message and gives no answer.
want_fail() {
  if [ "$J_RESULT" != fail ]; then bad "expected a failure, the job succeeded (member='$J_MEMBER' team-member='$J_TEAM_MEMBER')"; return; fi
  [ "$(grep -c '^::error' "$work/log")" = 1 ] || { bad "expected exactly one error line"; return; }
  grep -qF -- "$1" "$work/log" || { bad "message lacks '$1'"; return; }
  [ -z "$(out_get ask member)$(out_get ask team-member)" ] || { bad "an answer was written before the failure"; return; }
  ok
}
want_signin() {
  [ "$J_SIGNIN" = "$1" ] || { bad "sign-in role: expected '$1', got '$J_SIGNIN'"; return; }
  if [ "$1" != none ]; then
    [ "$J_KEY" = org-member-check ] || { bad "token name: got '$J_KEY'"; return; }
  fi
  ok
}
# want_calls <call>...: the exact list of requests, in order.
want_calls() {
  local want=""
  if [ $# -gt 0 ]; then want="$(printf '%s\n' "$@")"; fi
  local got; got="$(cat "$work/calls")"
  [ "$got" = "$want" ] || { bad "calls: expected [$(printf '%s' "$want" | tr '\n' ',')] got [$(printf '%s' "$got" | tr '\n' ',')]"; return; }
  ok
}
want_no_team_calls() {
  if grep -q '/teams' "$work/calls"; then bad "a team request was sent"; else ok; fi
}
# want_log <line>...: the exact log.
want_log() {
  local want got
  want="$(printf '%s\n' "$@")"
  got="$(cat "$work/log")"
  [ "$got" = "$want" ] || { bad "log: expected [$(printf '%s' "$want" | tr '\n' '|')]"; return; }
  ok
}
want_no_canary() {
  if [ -e "$work/canary" ]; then bad "a value ran as shell code (canary file made)"; else ok; fi
}
end_case() { common_checks; }

# Fixtures used by many cases. Accounts are invented.
L_A=test-user-a        # login given by the caller
ID_A=5550001           # user id of test-user-a
ID_B=5550002           # user id of test-user-b (only given as id)
L_B=test-user-b
member_a() { fixture GET "/orgs/tenstorrent/members/$L_A" 204; }
team_ok_fixtures() {
  local t="${1:-$team_ok}"
  fixture GET "/orgs/tenstorrent/teams/$t" 200 "{\"slug\":\"$t\",\"id\":1}"
  fixture GET "/orgs/tenstorrent/teams/$t/teams?per_page=1" 200 '[]'
}
team_calls() {
  local who="$1" t="${2:-$team_ok}"
  printf '%s\n' "GET /orgs/tenstorrent/teams/$t" "GET /orgs/tenstorrent/teams/$t/teams?per_page=1" \
    "GET /orgs/tenstorrent/teams/$t/memberships/$who"
}

# want_team_run <login>: org check, the three team requests, the revoke.
want_team_run() {
  local -a calls=("GET /orgs/tenstorrent/members/$1")
  local c
  while IFS= read -r c; do calls+=("$c"); done < <(team_calls "$1")
  calls+=("DELETE /installation/token")
  want_calls "${calls[@]}"
}

# ── Team not given: the same as v1.0.0 ──────────────────────────────────────
# fingerprint: result, outputs, sign-in, requests, curl arguments, log.
fingerprint() {
  {
    echo "result=$J_RESULT member=$J_MEMBER team-member=$J_TEAM_MEMBER signin=$J_SIGNIN key=$J_KEY"
    cat "$work/calls"
    sed -E 's#omc\.[A-Za-z0-9]{6}#omc.X#' "$work/argv"
    cat "$work/log"
  } >"$1"
}
# same_as_v100 <expected result> <expected member>: runs the case on both
# files and compares.
same_as_v100() {
  W="$work/v100"; cp "$work/table" "$work/table.keep"
  run_job; fingerprint "$work/fp.v100"
  W="$work/wf"; cp "$work/table.keep" "$work/table"
  run_job; fingerprint "$work/fp.v110"
  if diff -u "$work/fp.v100" "$work/fp.v110" >"$work/fp.diff"; then ok; else
    bad "differs from v1.0.0"; sed 's/^/  > /' "$work/fp.diff"
  fi
  if [ "$1" = ok ]; then want_ok "$2" ""; else want_fail "$2"; fi
  want_no_team_calls
  end_case
}

new_case "v1.0.0: login, member"; C_LOGIN=$L_A; member_a
same_as_v100 ok true
new_case "v1.0.0: login, not a member"; C_LOGIN=$L_A; fixture GET "/orgs/tenstorrent/members/$L_A" 404
same_as_v100 ok false
new_case "v1.0.0: login, 302"; C_LOGIN=$L_A; fixture GET "/orgs/tenstorrent/members/$L_A" 302
same_as_v100 fail "GitHub answered HTTP 302 to the membership check."
new_case "v1.0.0: login, 500"; C_LOGIN=$L_A; fixture GET "/orgs/tenstorrent/members/$L_A" 500
same_as_v100 fail "GitHub answered HTTP 500 to the membership check."
new_case "v1.0.0: login, timeout"; C_LOGIN=$L_A; fixture GET "/orgs/tenstorrent/members/$L_A" x28
same_as_v100 fail "GitHub answered HTTP 000 to the membership check."
new_case "v1.0.0: user-id, member"; C_USER_ID=$ID_B; private $L_B
fixture GET "/user/$ID_B" 200 "{\"login\":\"$L_B\",\"type\":\"User\"}"; fixture GET "/orgs/tenstorrent/members/$L_B" 204
same_as_v100 ok true
new_case "v1.0.0: user-id, unknown"; C_USER_ID=$ID_B; fixture GET "/user/$ID_B" 404
same_as_v100 ok false
new_case "v1.0.0: user-id, a bot"; C_USER_ID=$ID_B; private $L_B
fixture GET "/user/$ID_B" 200 "{\"login\":\"$L_B\",\"type\":\"Bot\"}"
same_as_v100 ok false
new_case "v1.0.0: user-id, 500"; C_USER_ID=$ID_B; fixture GET "/user/$ID_B" 500
same_as_v100 fail "GitHub answered HTTP 500 to the user id lookup."
new_case "v1.0.0: both, same account"; C_LOGIN=$L_A; C_USER_ID=$ID_A
fixture GET "/user/$ID_A" 200 "{\"login\":\"$L_A\",\"type\":\"User\"}"; member_a
same_as_v100 ok true
new_case "v1.0.0: both, other accounts"; C_LOGIN=$L_A; C_USER_ID=$ID_B; private $L_B
fixture GET "/user/$ID_B" 200 "{\"login\":\"$L_B\",\"type\":\"User\"}"
same_as_v100 fail "do not name the same user account"
new_case "v1.0.0: login not valid"; C_LOGIN=bad_login
same_as_v100 ok false
new_case "v1.0.0: bot login"; C_LOGIN='some-app[bot]'
same_as_v100 ok false
new_case "v1.0.0: user-id not valid"; C_USER_ID=12ab
same_as_v100 ok false
new_case "v1.0.0: login part of true"; C_LOGIN=rue
same_as_v100 fail "This login cannot be checked by login."
new_case "v1.0.0: no value"
same_as_v100 fail "Give the secret login, the secret user-id, or both."
new_case "v1.0.0: other owner"; C_OWNER=someone-else; C_LOGIN=$L_A
same_as_v100 fail "Only repositories of the organization tenstorrent"
new_case "v1.0.0: pull_request_target"; C_EVENT=pull_request_target; C_LOGIN=$L_A
same_as_v100 fail "pull_request_target is not supported."
new_case "v1.0.0: no id-token"; C_IDTOKEN=0; C_LOGIN=$L_A
same_as_v100 fail "This run has no GitHub identity token."
new_case "v1.0.0: sign-in fails"; C_SIGNIN=fail; C_LOGIN=$L_A
same_as_v100 fail "sign-in refused (simulated)"

# Exact log of a good run without team (the same text as v1.0.0).
new_case "team not given: log and outputs"; C_LOGIN=$L_A; member_a
run_job; want_ok true ""; want_signin org-member-check
want_calls "GET /orgs/tenstorrent/members/$L_A" "DELETE /installation/token"
want_log "Caller and values checked." "Done." "Token revoked."; end_case

# ── role ────────────────────────────────────────────────────────────────────
new_case "role: default"; C_LOGIN=$L_A; member_a
run_job; want_ok true ""; want_signin org-member-check; end_case

for r in org-member-check org-member-check-mq org-member-check-pr org-member-check-a1-b2; do
  new_case "role: valid $r"; role "$r"; C_LOGIN=$L_A; member_a
  run_job; want_ok true ""; want_signin "$r"; end_case
done

new_case "role: empty"; role ""; C_LOGIN=$L_A; member_a
run_job; want_fail "The input role is empty."; want_signin none; want_calls; end_case

for loc in C.UTF-8 en_US.UTF-8; do
  for r in org-member-check- org-member-check--mq Org-member-check org-member-check-MQ org-member-checkx \
    x-org-member-check ' org-member-check' 'org-member-check ' $'org-member-check\nx' \
    $'org-member-check\n' tenstorrent--tt-metal--org-member-check org-member-check_mq org-member-check.mq \
    'org-member-check-é' 'org-member-check-ｍq' org-member-check/x ../org-member-check; do
    new_case "role: bad ($loc) [$(printf '%s' "$r" | od -An -c | tr -s ' ')]"; C_LANG=$loc; role "$r"; C_LOGIN=$L_A; member_a
    run_job; want_fail "The input role is not valid."; want_signin none; want_calls; end_case
  done
done

for r in 'org-member-check$(touch canary)' 'org-member-check;touch canary' 'org-member-check`touch canary`' \
  'org-member-check && touch canary' $'org-member-check\ntouch canary' 'org-member-check|touch canary' \
  $'org-member-check\n::warning::injected'; do
  new_case "role: shell characters"; role "$r"; C_LOGIN=$L_A; member_a
  run_job; want_fail "The input role is not valid."; want_signin none; want_calls; want_no_canary
  if grep -qF 'injected' "$work/log"; then bad "the role value reached the log"; else ok; fi
  end_case
done

# The role is checked before the values: a bad role with a bad login fails.
new_case "role: bad, with a login that is not valid"; role nope; C_LOGIN=bad_login
run_job; want_fail "The input role is not valid."; want_signin none; want_calls; end_case

# ── team: refused before the sign-in ────────────────────────────────────────
new_case "team: not in the list"; team other-team; C_LOGIN=$L_A; member_a
run_job; want_fail "The input team is not in the allowed list"; want_signin none; want_calls; end_case

new_case "team: a part of an allowed slug"; team "${team_ok%?}"; C_LOGIN=$L_A
run_job; want_fail "The input team is not in the allowed list"; want_signin none; want_calls; end_case

for t in -team Team UPPER team_x 'a/b' ../x 'x?y' 'x y' "$team_ok " 'x*' "$team_ok,other" $'x\ny' 'tëam'; do
  new_case "team: bad slug"; team "$t"; C_LOGIN=$L_A
  run_job; want_fail "The input team is not a valid team slug."; want_signin none; want_calls; end_case
done

new_case "team: letter that is not ASCII (en_US.UTF-8)"; C_LANG=en_US.UTF-8; team 'tëam'; C_LOGIN=$L_A
run_job; want_fail "The input team is not a valid team slug."; want_signin none; want_calls; end_case

for t in 'x$(touch canary)' 'x;touch canary' 'x`touch canary`' $'x\n::warning::injected'; do
  new_case "team: shell characters"; team "$t"; C_LOGIN=$L_A
  run_job; want_fail "The input team is not a valid team slug."; want_signin none; want_calls; want_no_canary
  if grep -qF 'injected' "$work/log"; then bad "the team value reached the log"; else ok; fi
  end_case
done

# The list format: spaces and commas.
for t in alpha-team beta-team gamma; do
  new_case "team: list with commas, $t"; C_ALLOWED_GIVEN=1; C_ALLOWED='alpha-team, beta-team,gamma'
  team "$t"; C_LOGIN=$L_A; member_a; team_ok_fixtures "$t"
  fixture GET "/orgs/tenstorrent/teams/$t/memberships/$L_A" 200 '{"state":"active","role":"member"}'
  run_job; want_ok true true; want_signin org-member-check; end_case
done
for t in alpha beta-tea team; do
  new_case "team: list with commas, $t refused"; C_ALLOWED_GIVEN=1; C_ALLOWED='alpha-team, beta-team,gamma'
  team "$t"; C_LOGIN=$L_A
  run_job; want_fail "not in the allowed list"; want_signin none; want_calls; end_case
done

new_case "team: pull_request_target"; C_EVENT=pull_request_target; team "$team_ok"; C_LOGIN=$L_A
run_job; want_fail "pull_request_target is not supported."; want_signin none; want_calls; end_case

new_case "team: empty value is no team"; team ""; C_LOGIN=$L_A; member_a
run_job; want_ok true ""; want_no_team_calls; end_case

# ── team: the checks ────────────────────────────────────────────────────────
new_case "team: active member"; team "$team_ok"; role org-member-check-mq; C_LOGIN=$L_A; member_a; team_ok_fixtures
fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_A" 200 '{"state":"active","role":"maintainer"}'
run_job; want_ok true true; want_signin org-member-check-mq; want_team_run "$L_A"; end_case

new_case "team: active member, exact requests and log"; team "$team_ok"; C_LOGIN=$L_A; member_a; team_ok_fixtures
fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_A" 200 '{"state":"active","role":"member"}'
run_job; want_ok true true; want_team_run "$L_A"; want_log "Caller and values checked." "Done." "Token revoked."; end_case

new_case "team: pending invitation"; team "$team_ok"; C_LOGIN=$L_A; member_a; team_ok_fixtures
fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_A" 200 '{"state":"pending","role":"member"}'
run_job; want_ok true false; want_team_run "$L_A"; want_log "Caller and values checked." "Done." "Token revoked."; end_case

new_case "team: not a team member (404)"; team "$team_ok"; C_LOGIN=$L_A; member_a; team_ok_fixtures
fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_A" 404 '{"message":"Not Found"}'
run_job; want_ok true false; want_team_run "$L_A"; want_log "Caller and values checked." "Done." "Token revoked."; end_case

for st in 500 403 302 401 x28; do
  new_case "team: membership $st"; team "$team_ok"; C_LOGIN=$L_A; member_a; team_ok_fixtures
  fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_A" "$st"
  code="$st"; [ "${st#x}" = "$st" ] || code=000
  run_job; want_fail "GitHub answered HTTP $code to the team membership check."; want_team_run "$L_A"; end_case
done

for body in '{"state":"unknown"}' '{"role":"member"}' '[]' 'not json' '{"state":"Active"}'; do
  new_case "team: membership 200 without a known state"; team "$team_ok"; C_LOGIN=$L_A; member_a; team_ok_fixtures
  fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_A" 200 "$body"
  run_job
  if [ "$body" = 'not json' ]; then want_fail "The team membership check gave no valid answer."
  else want_fail "The team membership check gave no known state."; fi
  end_case
done

for st in 404 403 500 301 x28; do
  new_case "team: team lookup $st"; team "$team_ok"; C_LOGIN=$L_A; member_a
  fixture GET "/orgs/tenstorrent/teams/$team_ok" "$st" '{"message":"Not Found"}'
  code="$st"; [ "${st#x}" = "$st" ] || code=000
  run_job; want_fail "GitHub answered HTTP $code to the team lookup."
  want_calls "GET /orgs/tenstorrent/members/$L_A" "GET /orgs/tenstorrent/teams/$team_ok" "DELETE /installation/token"
  end_case
done

new_case "team: has child teams"; team "$team_ok"; C_LOGIN=$L_A; member_a
fixture GET "/orgs/tenstorrent/teams/$team_ok" 200 "{\"slug\":\"$team_ok\"}"
fixture GET "/orgs/tenstorrent/teams/$team_ok/teams?per_page=1" 200 '[{"slug":"child-team"}]'
run_job; want_fail "The team has child teams."
want_calls "GET /orgs/tenstorrent/members/$L_A" "GET /orgs/tenstorrent/teams/$team_ok" \
  "GET /orgs/tenstorrent/teams/$team_ok/teams?per_page=1" "DELETE /installation/token"
end_case

for st in 404 500; do
  new_case "team: child team lookup $st"; team "$team_ok"; C_LOGIN=$L_A; member_a
  fixture GET "/orgs/tenstorrent/teams/$team_ok" 200 "{\"slug\":\"$team_ok\"}"
  fixture GET "/orgs/tenstorrent/teams/$team_ok/teams?per_page=1" "$st"
  run_job; want_fail "GitHub answered HTTP $st to the child team lookup."; end_case
done
for body in '{"message":"x"}' 'not json' '' '"text"' '{}' 'null'; do
  new_case "team: child team lookup, no list [$body]"; team "$team_ok"; C_LOGIN=$L_A; member_a
  fixture GET "/orgs/tenstorrent/teams/$team_ok" 200 "{\"slug\":\"$team_ok\"}"
  fixture GET "/orgs/tenstorrent/teams/$team_ok/teams?per_page=1" 200 "$body"
  run_job; want_fail "The child team lookup gave no valid answer."; end_case
done

# ── team: member false, user-id ─────────────────────────────────────────────
new_case "team: not an org member"; team "$team_ok"; C_LOGIN=$L_A
fixture GET "/orgs/tenstorrent/members/$L_A" 404
run_job; want_ok false false; want_no_team_calls
want_calls "GET /orgs/tenstorrent/members/$L_A" "DELETE /installation/token"
want_log "Caller and values checked." "Done." "Token revoked."; end_case

new_case "team: login not valid (no sign-in)"; team "$team_ok"; C_LOGIN=bad_login
run_job; want_ok false false; want_signin none; want_calls; want_log "Caller and values checked."; end_case

new_case "team: not an org member, team does not exist"; team "$team_ok"; C_LOGIN=$L_A
fixture GET "/orgs/tenstorrent/members/$L_A" 404
fixture GET "/orgs/tenstorrent/teams/$team_ok" 404
run_job; want_ok false false; want_no_team_calls; end_case

new_case "team: user-id only, lookup 200, active"; team "$team_ok"; C_USER_ID=$ID_B; private $L_B
fixture GET "/user/$ID_B" 200 "{\"login\":\"$L_B\",\"type\":\"User\"}"
fixture GET "/orgs/tenstorrent/members/$L_B" 204; team_ok_fixtures
fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_B" 200 '{"state":"active"}'
run_job; want_ok true true
calls_b=("GET /user/$ID_B" "GET /orgs/tenstorrent/members/$L_B")
while IFS= read -r c; do calls_b+=("$c"); done < <(team_calls "$L_B")
calls_b+=("DELETE /installation/token")
want_calls "${calls_b[@]}"; want_log "Caller and values checked." "Done." "Token revoked."; end_case

new_case "team: user-id only, lookup 200, not in team"; team "$team_ok"; C_USER_ID=$ID_B; private $L_B
fixture GET "/user/$ID_B" 200 "{\"login\":\"$L_B\",\"type\":\"User\"}"
fixture GET "/orgs/tenstorrent/members/$L_B" 204; team_ok_fixtures
fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_B" 404
run_job; want_ok true false; end_case

new_case "team: user-id only, lookup 404"; team "$team_ok"; C_USER_ID=$ID_B
fixture GET "/user/$ID_B" 404
run_job; want_ok false false; want_calls "GET /user/$ID_B" "DELETE /installation/token"; end_case

new_case "team: user-id only, lookup 500"; team "$team_ok"; C_USER_ID=$ID_B
fixture GET "/user/$ID_B" 500
run_job; want_fail "GitHub answered HTTP 500 to the user id lookup."; want_no_team_calls; end_case

new_case "team: user-id only, a bot"; team "$team_ok"; C_USER_ID=$ID_B; private $L_B
fixture GET "/user/$ID_B" 200 "{\"login\":\"$L_B\",\"type\":\"Bot\"}"
run_job; want_ok false false; want_no_team_calls; end_case

# The login from the user id lookup goes into URLs: it must be a valid login.
for bad_login in 'a/b' '../x' 'x?y=1' 'x y' '-x' 'x%2F' ''; do
  new_case "user-id: lookup gives a login that is not valid"; C_USER_ID=$ID_B
  [ -z "$bad_login" ] || private "$bad_login"
  fixture GET "/user/$ID_B" 200 "{\"login\":\"$bad_login\",\"type\":\"User\"}"
  run_job
  if [ -z "$bad_login" ]; then want_fail "The user id lookup gave no login."
  else want_fail "The user id lookup gave a login that is not valid."; fi
  want_calls "GET /user/$ID_B" "DELETE /installation/token"; end_case
done
new_case "user-id: lookup gives a login that is not ASCII (en_US.UTF-8)"; C_LANG=en_US.UTF-8; C_USER_ID=$ID_B; private 'usér'
fixture GET "/user/$ID_B" 200 '{"login":"usér","type":"User"}'
run_job; want_fail "The user id lookup gave a login that is not valid."; want_calls "GET /user/$ID_B" "DELETE /installation/token"; end_case
new_case "login: not ASCII (en_US.UTF-8)"; C_LANG=en_US.UTF-8; C_LOGIN='usér'
run_job; want_ok false ""; want_signin none; want_calls; end_case

# Every form of a user login passes, also a managed user login with '_'.
# One-character logins: q and 7 are in no fixed log line (privacy check).
for good_login in test-user-c Test-User-C q 7 test_user_c test-user-c_ab "$(printf 'a%.0s' {1..39})"; do
  new_case "user-id: lookup gives a valid login"; C_USER_ID=$ID_B; private "$good_login"
  fixture GET "/user/$ID_B" 200 "{\"login\":\"$good_login\",\"type\":\"User\"}"
  fixture GET "/orgs/tenstorrent/members/$good_login" 204
  run_job; want_ok true ""; want_calls "GET /user/$ID_B" "GET /orgs/tenstorrent/members/$good_login" "DELETE /installation/token"
  end_case
done
# A bot from the lookup is still false (v1.0.0), not an invalid login.
new_case "user-id: lookup gives a bot login"; C_USER_ID=$ID_B
fixture GET "/user/$ID_B" 200 '{"login":"some-app[bot]","type":"Bot"}'
run_job; want_ok false ""; want_calls "GET /user/$ID_B" "DELETE /installation/token"; end_case

new_case "team: both values, active"; team "$team_ok"; C_LOGIN=$L_A; C_USER_ID=$ID_A
fixture GET "/user/$ID_A" 200 "{\"login\":\"$L_A\",\"type\":\"User\"}"; member_a; team_ok_fixtures
fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_A" 200 '{"state":"active"}'
run_job; want_ok true true; end_case

new_case "team: sign-in fails"; team "$team_ok"; C_SIGNIN=fail; C_LOGIN=$L_A
run_job; want_fail "sign-in refused (simulated)"; want_calls; end_case

new_case "team: revoke fails, answer stays"; team "$team_ok"; C_LOGIN=$L_A; member_a; team_ok_fixtures
fixture GET "/orgs/tenstorrent/teams/$team_ok/memberships/$L_A" 200 '{"state":"active"}'
printf 'DELETE\t/installation/token\t500\t\n' >"$work/table.first"; cat "$work/table" >>"$work/table.first"; mv "$work/table.first" "$work/table"
run_job; want_ok true true; end_case

echo "Cases run: $ran. Checks passed: $pass. Checks failed: $fails."
exit "$status"
