#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016 # "a && pass || fail" never fails (pass and fail return 0); '${{ }}' in single quotes is workflow text, not shell.
# Offline tests of .github/workflows/team-member-list.yml. Not used by the
# workflow.
#
# Usage: bash workflows/tests/team-member-list/cases.sh [path to team-member-list.yml]
#
# The workflow keeps its logic inline in run: blocks. This file takes the real
# run: bodies out of the YAML (helper wfcheck.py) and runs them with bash
# against a stub curl (stub/curl). No network, no sign-in, no real token, no
# GitHub API request. The token is a dummy string below. Logins are
# example-user-N. The API address is an .invalid name.
#
# The manual test caller, the doc and CODEOWNERS are found in the repository
# of the workflow file:
#   <repo>/.github/workflows/team-member-list-test.yml
#   <repo>/workflows/team-member-list.md
#   <repo>/.github/CODEOWNERS
# Override with TEST_WF=, DOC=, OWNERS= if needed.
#
# Prints one line per case (PASS, FAIL or SKIP) and a last line:
#   Cases run: N. Checks passed: P. Checks failed: F. Skipped: S.
# Exit 1 on a FAIL. A SKIP is not a pass and not a failure.
# Works on bash 3.2 (macOS) and bash 5 (Linux). Needs jq and python3 (standard
# library only). Uses actionlint and ruby only if they are installed; a case
# that needs a missing tool prints SKIP. Without ruby, the YAML check A02 uses
# only the test extractor (a weaker check).

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF="${1:-$HERE/../../../.github/workflows/team-member-list.yml}"
[ -f "$WF" ] || { echo "no such file: $WF" >&2; exit 2; }
WF="$(cd "$(dirname "$WF")" && pwd)/$(basename "$WF")"
WFDIR="$(dirname "$WF")"
REPO="$(cd "$WFDIR/../.." && pwd)"
TEST_WF="${TEST_WF:-$WFDIR/team-member-list-test.yml}"
DOC="${DOC:-$REPO/workflows/team-member-list.md}"
OWNERS="${OWNERS:-$REPO/.github/CODEOWNERS}"
FX="$HERE/fixtures"
PY="python3 -I $HERE/wfcheck.py"
for t in jq python3; do command -v "$t" >/dev/null || { echo "needs $t" >&2; exit 2; }; done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/tml-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAKE_TOKEN="dummy-token-not-real-0000"
API="http://api.stub.invalid"
ORGP="/orgs/tenstorrent/teams"

PASSN=0
FAILN=0
SKIPN=0
pass() { PASSN=$((PASSN + 1)); echo "PASS $1"; }
fail() { FAILN=$((FAILN + 1)); echo "FAIL $1  [$2]"; }
skip() { SKIPN=$((SKIPN + 1)); echo "SKIP $1  [$2]"; }

# ------------------------------------------------------------------ extract
for s in guard collect finish "Revoke token"; do
  f="$WORK/step-$(echo "$s" | tr ' ' '_').sh"
  $PY run "$WF" "$s" >"$f" || { echo "cannot extract step $s" >&2; exit 2; }
done
GUARD="$WORK/step-guard.sh"
COLLECT="$WORK/step-collect.sh"
FINISH="$WORK/step-finish.sh"
REVOKE="$WORK/step-Revoke_token.sh"

# ------------------------------------------------------------------ static
echo "== Static checks"
if command -v actionlint >/dev/null; then
  CI_WF="$WFDIR/team-member-list-offline-test.yml"
  lintfiles=("$WF" "$TEST_WF")
  [ ! -f "$CI_WF" ] || lintfiles+=("$CI_WF")
  if o="$(actionlint -no-color "${lintfiles[@]}" 2>&1)"; then
    pass "A01 actionlint (with shellcheck) on the workflows: no finding"
  else
    fail "A01 actionlint (with shellcheck) on the workflows" "$(printf '%s' "$o" | head -5 | tr '\n' ' ')"
  fi
else
  skip "A01 actionlint" "actionlint not installed"
fi
if command -v ruby >/dev/null && ruby -ryaml -rjson -e 1 2>/dev/null; then
  RB='def fix(o) case o when Hash then o.each_with_object({}){|(k,v),h| h[k==true ? "on" : k]=fix(v)} when Array then o.map{|x|fix(x)} else o end end; puts JSON.generate(fix(YAML.load(File.read(ARGV[0]))))'
  for f in "$WF" "$TEST_WF"; do
    a="$(ruby -ryaml -rjson -e "$RB" "$f" 2>&1 | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin), sort_keys=True))' 2>&1)"
    b="$($PY json "$f" 2>&1)"
    if [ -n "$a" ] && [ "$a" = "$b" ]; then
      pass "A02 YAML parses; Ruby YAML and the test extractor agree: $(basename "$f")"
    else
      fail "A02 YAML parse and extractor agreement: $(basename "$f")" "ruby and wfcheck.py differ"
    fi
  done
else
  for f in "$WF" "$TEST_WF"; do
    if $PY json "$f" >/dev/null 2>&1; then pass "A02 YAML parses with the test extractor: $(basename "$f") (ruby not found)"; else fail "A02 YAML parse $(basename "$f")" "wfcheck.py"; fi
  done
fi
for s in "$GUARD" "$COLLECT" "$FINISH" "$REVOKE"; do
  if bash -n "$s" 2>/dev/null; then pass "A03 bash -n: $(basename "$s")"; else fail "A03 bash -n: $(basename "$s")" "syntax"; fi
done
ST="$($PY static "$WF" "$TEST_WF" "$DOC" "$OWNERS" 2>&1)"
while IFS= read -r line; do
  case "$line" in
    PASS\ *) pass "${line#PASS }" ;;
    FAIL\ *) n="${line#FAIL }"; fail "${n%%  \[*}" "${n#*  \[}" ;;
    *) fail "static checker" "$line" ;;
  esac
done <<EOF
$ST
EOF

# ------------------------------------------------------------------ job model
# Globals of a case: TEAMS EVENT OWNER IDURL TOKEN, routes in $CASE/routes.
N=0
new_case() {
  N=$((N + 1))
  CNAME="$1"
  CASE="$WORK/case.$N"
  mkdir -p "$CASE/rt" "$CASE/state" "$CASE/body" "$CASE/cwd"
  : >"$CASE/routes"
  : >"$CASE/stub.log"
  : >"$CASE/stub.hdr"
  : >"$CASE/stub.err"
  : >"$CASE/state/calls"
  : >"$CASE/output"
  : >"$CASE/log"
  TEAMS=""
  EVENT=workflow_dispatch
  OWNER=tenstorrent
  IDURL="http://id.stub.invalid/token"
  TOKEN="$FAKE_TOKEN"
  route "DELETE /installation/token" 204 0 - -
}
# route KEY STATUS RC HEADERS-FILE BODY-FILE
route() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:--}" "${5:--}" >>"$CASE/routes"; }
# team SLUG FIXTURE-BODY [CALL] [STATUS] [HEADERS]
team() {
  local k="GET $ORGP/$1"
  [ -z "${3:-}" ] || k="$k#$3"
  route "$k" "${4:-200}" 0 "${5:-$FX/headers/ok-200.txt}" "$FX/bodies/$2"
}
# logins START COUNT: JSON array of placeholder logins
logins() { jq -nc --argjson s "$1" --argjson c "$2" '[range($s; $s + $c) | "example-user-\(.)"]'; }
# pages SLUG START COUNT: member pages of 100 for COUNT logins from START
pages() {
  local slug="$1" s="$2" c="$3" p=1 left="$3" k f
  while :; do
    k=100
    [ "$left" -lt 100 ] && k="$left"
    f="$CASE/body/$slug.p$p.json"
    jq -nc --argjson s "$s" --argjson c "$k" '[range($s; $s + $c) | {login: "example-user-\(.)", id: ., type: "User"}]' >"$f"
    route "GET $ORGP/$slug/members?per_page=100&page=$p" 200 0 "$FX/headers/ok-200.txt" "$f"
    [ "$k" -eq 100 ] || break
    s=$((s + 100))
    left=$((left - 100))
    p=$((p + 1))
  done
}
# page SLUG N FILE [STATUS] [RC]: one member page from a file
page() { route "GET $ORGP/$1/members?per_page=100&page=$2" "${4:-200}" "${5:-0}" "$FX/headers/ok-200.txt" "$3"; }
accepted() { team "$1" team-closed-101.json; pages "$1" "$2" "$3"; }

run_step() { # name script [VAR=value ...]
  local name="$1" script="$2"
  shift 2
  (cd "$CASE/cwd" && env -i PATH="$HERE/stub:$PATH" HOME="$CASE" LANG=C.UTF-8 \
    RUNNER_TEMP="$CASE/rt" GITHUB_OUTPUT="$CASE/output" GITHUB_API_URL="$API" \
    STUB_LOG="$CASE/stub.log" STUB_HDRLOG="$CASE/stub.hdr" STUB_ERR="$CASE/stub.err" \
    STUB_STATE="$CASE/state" STUB_ROUTES="$CASE/routes" \
    "$@" bash --noprofile --norc -eo pipefail "$script" >"$CASE/$name.out" 2>"$CASE/$name.err")
  local rc=$?
  { echo "### $name"; cat "$CASE/$name.out" "$CASE/$name.err"; } >>"$CASE/log"
  return $rc
}

run_job() {
  G_RC=0; C_RC=-; R_RC=-; F_RC=0
  local idenv=""
  [ -z "$IDURL" ] || idenv="ACTIONS_ID_TOKEN_REQUEST_URL=$IDURL"
  run_step guard "$GUARD" OWNER="$OWNER" EVENT_NAME="$EVENT" TEAMS="$TEAMS" $idenv || G_RC=$?
  local outcome=skipped
  if [ "$G_RC" -eq 0 ]; then
    C_RC=0
    run_step collect "$COLLECT" GH_TOKEN="$TOKEN" ORG=tenstorrent || C_RC=$?
    if [ "$C_RC" -eq 0 ]; then outcome=success; else outcome=failure; fi
    if [ -n "$TOKEN" ]; then
      R_RC=0
      run_step revoke "$REVOKE" GH_TOKEN="$TOKEN" || R_RC=$?
    fi
  fi
  run_step finish "$FINISH" COLLECT="$outcome" || F_RC=$?
}

# Common checks for every case. Sets WHY on a problem.
common_checks() {
  WHY=""
  if grep -q 'example-user' "$CASE/log"; then WHY="$WHY login in log;"; fi
  if grep -qF "$FAKE_TOKEN" "$CASE/log" "$CASE/stub.log" "$CASE/output"; then WHY="$WHY token in log, argv or output;"; fi
  if grep -qE 'tq-[a-z]|zz9' "$CASE/log"; then WHY="$WHY slug or input text in log;"; fi
  if grep -qiE '(^|[^a-z])(secret|not found|forbidden|privacy)' "$CASE/log"; then WHY="$WHY reason word in log;"; fi
  if [ -e "$CASE/rt/team-member-list" ]; then WHY="$WHY work folder not removed;"; fi
  if [ -n "$(ls -A "$CASE/cwd")" ]; then WHY="$WHY file made in working folder;"; fi
  if [ -s "$CASE/stub.err" ]; then WHY="$WHY stub: $(head -1 "$CASE/stub.err");"; fi
  if [ "$F_RC" -ne 0 ]; then WHY="$WHY finish step rc $F_RC;"; fi
  if [ "$R_RC" != - ] && [ "$R_RC" -ne 0 ]; then WHY="$WHY revoke step rc $R_RC;"; fi
  # Each request carried the token in a header (from the -H @file pipe).
  local calls auth
  calls="$(grep -c '^ARGV' "$CASE/stub.log")"
  auth="$(grep -c "^Authorization: Bearer $FAKE_TOKEN\$" "$CASE/stub.hdr")"
  if [ "$calls" -ne "$auth" ]; then WHY="$WHY $calls calls but $auth auth headers;"; fi
  if grep -q -- '-L\]' "$CASE/stub.log"; then WHY="$WHY curl -L;"; fi
}

# expect_ok EXPECTED_TEAMS_JSON REFUSED_COUNT
expect_ok() {
  run_job
  common_checks
  [ "$G_RC" -eq 0 ] || WHY="$WHY guard rc $G_RC: $(cat "$CASE/guard.out");"
  [ "$C_RC" = 0 ] || WHY="$WHY read rc $C_RC: $(grep '::error' "$CASE/collect.out" | head -1);"
  local p
  p="$($PY output "$CASE/output" 2>&1)" || WHY="$WHY output parse: $p;"
  if [ -z "$WHY" ]; then
    local keys teams rc lines
    keys="$(jq -c '.keys | keys' <<<"$p")"
    lines="$(jq '.lines' <<<"$p")"
    [ "$keys" = '["refused_count","teams"]' ] || WHY="$WHY output keys $keys;"
    [ "$lines" = 2 ] || WHY="$WHY output has $lines lines;"
    [ "$(jq '[.keys[] | length] | max' <<<"$p")" = 1 ] || WHY="$WHY a key written twice;"
    teams="$(jq -r '.keys.teams[0]' <<<"$p")"
    rc="$(jq -r '.keys.refused_count[0]' <<<"$p")"
    if ! jq -e . >/dev/null 2>&1 <<<"$teams"; then
      WHY="$WHY teams is not JSON;"
    elif [ "$(jq -cS . <<<"$teams")" != "$(jq -cS . <<<"$1")" ]; then
      WHY="$WHY teams differ: got $(jq -c '[.[] | {team, n: (.members | if . == null then null else length end)}]' <<<"$teams" | cut -c1-200);"
    fi
    [ "$rc" = "$2" ] || WHY="$WHY refused_count $rc, expected $2;"
  fi
  if [ -z "$WHY" ]; then pass "$CNAME"; else fail "$CNAME" "$WHY"; fi
}

# expect_fail_guard MESSAGE
expect_fail_guard() {
  run_job
  common_checks
  [ "$G_RC" -ne 0 ] || WHY="$WHY guard passed;"
  grep -qxF "::error title=team-member-list::$1" "$CASE/guard.out" || WHY="$WHY message not '$1': $(head -c 160 "$CASE/guard.out");"
  [ ! -s "$CASE/stub.log" ] || WHY="$WHY a request was made;"
  [ ! -s "$CASE/output" ] || WHY="$WHY output written;"
  if [ -z "$WHY" ]; then pass "$CNAME"; else fail "$CNAME" "$WHY"; fi
}

# expect_fail_read MESSAGE
expect_fail_read() {
  run_job
  common_checks
  [ "$G_RC" -eq 0 ] || WHY="$WHY guard failed: $(cat "$CASE/guard.out");"
  [ "$C_RC" != 0 ] || WHY="$WHY read step passed;"
  grep -qxF "::error title=team-member-list::$1" "$CASE/collect.out" || WHY="$WHY message not '$1': $(grep '::error' "$CASE/collect.out" | head -1 | cut -c1-160);"
  [ ! -s "$CASE/output" ] || WHY="$WHY output written;"
  if [ -z "$WHY" ]; then pass "$CNAME"; else fail "$CNAME" "$WHY"; fi
}

E_EVENT="This event is not supported."
E_OWNER="Only repositories of the organization tenstorrent can call this workflow."
E_ID="This run has no GitHub identity token. Give the calling job 'permissions: id-token: write'."
E_EMPTY="The input teams is empty."
E_FORM="The input teams must be a JSON array of team slugs. It must not be empty."
E_SLUG="A team slug is not valid. Use bare lowercase slugs."
E_MANY="Too many teams. The limit is 40, after removal of duplicates."
E_TOKEN="The token is empty."
E_RATE="GitHub answered with a rate limit to a team read."
E_TEAMBAD="A team read gave an unexpected answer."
E_PAGES="A member read has too many pages."
E_MBAD="A member read gave an unexpected answer."
E_TEAMCAP="A team has more than 500 members."
E_TOTALCAP="The teams have more than 2000 members in total."
e_team() { echo "GitHub answered HTTP $1 to a team read."; }
e_mem() { echo "GitHub answered HTTP $1 to a member read."; }
one() { jq -nc --arg t "$1" --argjson m "$2" '[{team: $t, members: $m}]'; }

# ------------------------------------------------------------------ guard
echo "== Guard step"
for ev in issue_comment workflow_run workflow_dispatch; do
  new_case "G01 event $ev is allowed"; EVENT=$ev; TEAMS='["tq-alpha"]'; accepted tq-alpha 1 1
  expect_ok "$(one tq-alpha "$(logins 1 1)")" 0
done
for ev in pull_request pull_request_target merge_group push schedule issues workflow_call "" "workflow_dispatch " WORKFLOW_DISPATCH; do
  new_case "G02 event '$ev' fails"; EVENT="$ev"; TEAMS='["tq-alpha"]'; expect_fail_guard "$E_EVENT"
done
for o in other-org Tenstorrent "" "tenstorrent-x"; do
  new_case "G03 owner '$o' fails"; OWNER="$o"; TEAMS='["tq-alpha"]'; expect_fail_guard "$E_OWNER"
done
new_case "G04 no identity token fails"; IDURL=""; TEAMS='["tq-alpha"]'; expect_fail_guard "$E_ID"
new_case "G05 empty input fails"; TEAMS=""; expect_fail_guard "$E_EMPTY"
NL='
'
while IFS='|' read -r label val; do
  new_case "G06 input form: $label"; TEAMS="$(printf '%b' "$val")"; expect_fail_guard "$E_FORM"
done <<'EOF'
whitespace only|   \n\t
not JSON|tq-alpha
empty array|[]
object|{"team":"tq-alpha"}
string|"tq-alpha"
null|null
number|1
nested array|[["tq-alpha"]]
number entry|["tq-alpha",1]
null entry|["tq-alpha",null]
object entry|[{"team":"tq-alpha"}]
bool entry|[true]
two JSON values|["tq-alpha"] ["tq-bravo"]
two JSON values no space|["tq-alpha"]["tq-bravo"]
trailing text|["tq-alpha"] zz9
trailing comma|["tq-alpha",]
single quotes|['tq-alpha']
unclosed|["tq-alpha"
EOF
new_case "G07 input with spaces and newlines around a valid array passes"; TEAMS="$NL  [ \"tq-alpha\" ]  $NL"; accepted tq-alpha 1 2
expect_ok "$(one tq-alpha "$(logins 1 2)")" 0
L100="a$(printf 'b%.0s' $(seq 1 99))"
L101="${L100}c"
while IFS='|' read -r label val; do
  new_case "G08 slug form fails: $label"; TEAMS="$val"; expect_fail_guard "$E_SLUG"
done <<EOF
capital|["Tq-zz9"]
leading dash|["-zz9"]
leading dot|[".zz9"]
leading underscore|["_zz9"]
slash|["tq/zz9"]
org prefix|["@tenstorrent/zz9"]
dot dot|[".."]
dot dot slash|["../zz9"]
space|["tq zz9"]
newline inside|["tq\nzz9"]
trailing newline|["zz9\n"]
CR|["zz9\r"]
tab|["zz9\t"]
NUL escape|["zz9\u0000"]
percent 2f|["tq%2fzz9"]
percent 2e|["%2e%2e"]
question mark|["zz9?per_page=1"]
hash|["zz9#x"]
unicode cyrillic a|["zz9а"]
unicode fullwidth|["zz9ａ"]
unicode dotless i|["zzı"]
empty string|[""]
101 chars|["$L101"]
EOF
new_case "G09 slug of 100 characters passes the guard"; TEAMS="[\"$L100\"]"
route "GET $ORGP/$L100" 404 0 "$FX/headers/plain-404.txt" "$FX/bodies/not-found.json"
expect_ok "$(one "$L100" null)" 1
new_case "G10 slugs with digits, dot, underscore, dash pass"; TEAMS='["0","a.b","a_b","a-b","a..b"]'
for s in 0 a.b a_b a-b a..b; do route "GET $ORGP/$s" 404 0 - "$FX/bodies/not-found.json"; done
expect_ok '[{"team":"0","members":null},{"team":"a.b","members":null},{"team":"a_b","members":null},{"team":"a-b","members":null},{"team":"a..b","members":null}]' 5
for m in '$(touch pwned)' '`touch pwned`' 'a;touch pwned' "a'b" 'a"b' 'a$IFS' 'a|b' 'a&b' 'a>pwned' '${PATH}'; do
  new_case "G11 shell metacharacters never run: $m"
  TEAMS="$(jq -nc --arg s "$m" '[$s]')"
  expect_fail_guard "$E_SLUG"
done
new_case "G12 de-duplication keeps first position"; TEAMS='["tq-bravo","tq-alpha","tq-bravo","tq-charlie","tq-alpha"]'
accepted tq-alpha 1 2; route "GET $ORGP/tq-bravo" 404 0 - "$FX/bodies/not-found.json"; accepted tq-charlie 10 1
expect_ok "$(jq -nc --argjson a "$(logins 1 2)" --argjson c "$(logins 10 1)" '[{team:"tq-bravo",members:null},{team:"tq-alpha",members:$a},{team:"tq-charlie",members:$c}]')" 1
G12_CALLS="$(grep -c "GET $ORGP/tq-bravo\$" "$CASE/state/calls")"
new_case "G13 duplicate slug is read once"; [ "$G12_CALLS" = 1 ] && pass "$CNAME" || fail "$CNAME" "tq-bravo read $G12_CALLS times"
mk_slugs() { jq -nc --argjson n "$1" '[range(1; $n + 1) | "tq-s\(.)"]'; }
new_case "G14 40 distinct teams pass"; TEAMS="$(mk_slugs 40)"
for i in $(seq 1 40); do route "GET $ORGP/tq-s$i" 404 0 - "$FX/bodies/not-found.json"; done
expect_ok "$(jq -c '[.[] | {team: ., members: null}]' <<<"$TEAMS")" 40
new_case "G15 41 distinct teams fail"; TEAMS="$(mk_slugs 41)"; expect_fail_guard "$E_MANY"
new_case "G16 41 entries with one duplicate (40 after de-duplication) pass"; TEAMS="$(jq -c '. + ["tq-s1"]' <<<"$(mk_slugs 40)")"
for i in $(seq 1 40); do route "GET $ORGP/tq-s$i" 404 0 - "$FX/bodies/not-found.json"; done
expect_ok "$(jq -c '[.[] | {team: ., members: null}]' <<<"$(mk_slugs 40)")" 40
new_case "G17 1000 copies of one slug pass as one team"; TEAMS="$(jq -nc '[range(0;1000) | "tq-alpha"]')"; accepted tq-alpha 1 1
expect_ok "$(one tq-alpha "$(logins 1 1)")" 0

# ------------------------------------------------------------------ read: happy
echo "== Read step: accepted teams"
for c in 0 1 99 100 101 150 199 200 500; do
  new_case "R01 team with $c members is read whole"; TEAMS='["tq-alpha"]'; accepted tq-alpha 1 "$c"
  expect_ok "$(one tq-alpha "$(logins 1 "$c")")" 0
done
new_case "R02 team with 501 members fails"; TEAMS='["tq-alpha"]'; accepted tq-alpha 1 501; expect_fail_read "$E_TEAMCAP"
new_case "R03 four teams of 500 (total 2000) pass"; TEAMS='["tq-a1","tq-a2","tq-a3","tq-a4"]'
exp="[]"
for i in 1 2 3 4; do accepted "tq-a$i" $(((i - 1) * 500 + 1)) 500; exp="$(jq -c --arg t "tq-a$i" --argjson m "$(logins $(((i - 1) * 500 + 1)) 500)" '. + [{team:$t,members:$m}]' <<<"$exp")"; done
expect_ok "$exp" 0
new_case "R04 total 2001 across five teams fails"; TEAMS='["tq-a1","tq-a2","tq-a3","tq-a4","tq-a5"]'
for i in 1 2 3 4; do accepted "tq-a$i" $(((i - 1) * 500 + 1)) 500; done; accepted tq-a5 3000 1
expect_fail_read "$E_TOTALCAP"
new_case "R05 total cap counts one login in two teams twice (2001 fails)"; TEAMS='["tq-a1","tq-a2","tq-a3","tq-a4","tq-a5"]'
for i in 1 2 3 4; do accepted "tq-a$i" 1 500; done; accepted tq-a5 1 1
expect_fail_read "$E_TOTALCAP"
new_case "R06 refused teams do not count to the total"; TEAMS='["tq-a1","tq-a2","tq-a3","tq-a4","tq-x"]'
for i in 1 2 3 4; do accepted "tq-a$i" 1 500; done; team tq-x team-secret-101.json
expect_ok "$(jq -nc --argjson m "$(logins 1 500)" '[{team:"tq-a1",members:$m},{team:"tq-a2",members:$m},{team:"tq-a3",members:$m},{team:"tq-a4",members:$m},{team:"tq-x",members:null}]')" 1
new_case "R07 duplicate logins across pages are listed once"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
jq -nc '[range(1;101) | {login: "example-user-\(.)"}]' >"$CASE/body/p1.json"
jq -nc '[range(51;101) | {login: "example-user-\(.)"}] + [{login:"example-user-101"}]' >"$CASE/body/p2.json"
page tq-alpha 1 "$CASE/body/p1.json"; page tq-alpha 2 "$CASE/body/p2.json"
expect_ok "$(one tq-alpha "$(logins 1 101)")" 0
new_case "R08 duplicate login inside one page is listed once"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
echo '[{"login":"example-user-1"},{"login":"example-user-2"},{"login":"example-user-1"}]' >"$CASE/body/p1.json"; page tq-alpha 1 "$CASE/body/p1.json"
expect_ok "$(one tq-alpha '["example-user-1","example-user-2"]')" 0
new_case "R09 member rows: only login leaves (no id, e-mail, name, role)"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
page tq-alpha 1 "$FX/bodies/members-extra-fields.json"
expect_ok "$(one tq-alpha '["example-user-1"]')" 0
new_case "R10 member pages that always repeat 100 logins stop at 7 pages"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
jq -nc '[range(1;101) | {login: "example-user-\(.)"}]' >"$CASE/body/p.json"
for p in 1 2 3 4 5 6 7 8; do page tq-alpha $p "$CASE/body/p.json"; done
expect_fail_read "$E_PAGES"
new_case "R11 a page of more than 100 rows is not treated as a last page"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
jq -nc '[range(1;121) | {login: "example-user-\(.)"}]' >"$CASE/body/p1.json"; page tq-alpha 1 "$CASE/body/p1.json"; page tq-alpha 2 "$FX/bodies/members-empty.json"
expect_ok "$(one tq-alpha "$(logins 1 120)")" 0
new_case "R12 logins with special characters stay inside one JSON output line"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
page tq-alpha 1 "$FX/bodies/members-special-logins.json"
expect_ok "$(jq -c '[{team:"tq-alpha", members: [.[].login]}]' "$FX/bodies/members-special-logins.json")" 0

echo "== Read step: refused teams"
while IFS='|' read -r label st hd bd; do
  new_case "R20 refused: $label gives null and the job passes"; TEAMS='["tq-alpha"]'
  route "GET $ORGP/tq-alpha" "$st" 0 "$FX/headers/$hd" "$FX/bodies/$bd"
  expect_ok "$(one tq-alpha null)" 1
done <<'EOF'
404|404|plain-404.txt|not-found.json
404 with empty body|404|plain-404.txt|empty.txt
plain 403|403|plain-403.txt|forbidden.json
403 with x-ratelimit-remaining 10|403|403-remaining-10.txt|forbidden.json
privacy secret|200|ok-200.txt|team-secret-101.json
privacy missing|200|ok-200.txt|team-no-privacy.json
privacy null|200|ok-200.txt|team-privacy-null.json
privacy Closed (wrong case)|200|ok-200.txt|team-privacy-wrong-case.json
privacy 'closed ' (trailing space)|200|ok-200.txt|team-privacy-trailing-space.json
id missing|200|ok-200.txt|team-no-id.json
id is a string|200|ok-200.txt|team-id-string.json
id null|200|ok-200.txt|team-id-null.json
EOF
new_case "R21 refused team: no member read is made"; TEAMS='["tq-alpha"]'; team tq-alpha team-secret-101.json
run_job; c="$(grep -c 'members' "$CASE/state/calls")"; [ "$c" = 0 ] && pass "$CNAME" || fail "$CNAME" "$c member reads"
while IFS='|' read -r label st hd bd; do
  new_case "R22 second team read: $label gives null"; TEAMS='["tq-alpha"]'
  team tq-alpha team-closed-101.json 1; pages tq-alpha 1 3
  route "GET $ORGP/tq-alpha#2" "$st" 0 "$FX/headers/$hd" "$FX/bodies/$bd"
  expect_ok "$(one tq-alpha null)" 1
done <<'EOF'
id changed|200|ok-200.txt|team-closed-102.json
turned secret|200|ok-200.txt|team-secret-101.json
404|404|plain-404.txt|not-found.json
plain 403|403|plain-403.txt|forbidden.json
privacy missing|200|ok-200.txt|team-no-privacy.json
EOF
while IFS='|' read -r label st rc hd bd msg; do
  new_case "R23 second team read: $label fails the job"; TEAMS='["tq-alpha"]'
  team tq-alpha team-closed-101.json 1; pages tq-alpha 1 3
  route "GET $ORGP/tq-alpha#2" "$st" "$rc" "$FX/headers/$hd" "$FX/bodies/$bd"
  expect_fail_read "$msg"
done <<EOF
HTTP 500|500|0|err-5xx.txt|empty.txt|$(e_team 500)
HTTP 502|502|0|err-5xx.txt|empty.txt|$(e_team 502)
empty 200 body|200|0|ok-200.txt|empty.txt|$E_TEAMBAD
curl timeout (28)|000|28|ok-200.txt|empty.txt|$(e_team 000)
403 rate limit|403|0|403-retry-after.txt|forbidden.json|$E_RATE
EOF
new_case "R24 mixed accepted and refused teams keep input order and count"; TEAMS='["tq-e","tq-a","tq-b","tq-c","tq-d"]'
accepted tq-a 1 2; route "GET $ORGP/tq-b" 404 0 - "$FX/bodies/not-found.json"; accepted tq-c 5 0
team tq-d team-secret-101.json; route "GET $ORGP/tq-e" 403 0 "$FX/headers/plain-403.txt" "$FX/bodies/forbidden.json"
expect_ok "$(jq -nc --argjson a "$(logins 1 2)" '[{team:"tq-e",members:null},{team:"tq-a",members:$a},{team:"tq-b",members:null},{team:"tq-c",members:[]},{team:"tq-d",members:null}]')" 3

# R25 to R27: the total counts a team only after the second team read accepts it.
agg4() { local i; for i in 1 2 3 4; do accepted "tq-a$i" 1 500; done; }
agg4_exp() { jq -nc --argjson m "$(logins 1 500)" '[{team:"tq-a1",members:$m},{team:"tq-a2",members:$m},{team:"tq-a3",members:$m},{team:"tq-a4",members:$m},{team:"tq-b",members:null}]'; }
while IFS='|' read -r label st hd bd; do
  new_case "R25 total at 2000, then a team the second read refuses ($label): job passes, team is null"; TEAMS='["tq-a1","tq-a2","tq-a3","tq-a4","tq-b"]'
  agg4; team tq-b team-closed-101.json 1; pages tq-b 1 100
  route "GET $ORGP/tq-b#2" "$st" 0 "$FX/headers/$hd" "$FX/bodies/$bd"
  expect_ok "$(agg4_exp)" 1
done <<'EOF2'
turned secret|200|ok-200.txt|team-secret-101.json
404|404|plain-404.txt|not-found.json
EOF2
new_case "R27 control: total over 2000 with a team the second read accepts still fails"; TEAMS='["tq-a1","tq-a2","tq-a3","tq-a4","tq-b"]'
agg4; team tq-b team-closed-101.json 1; pages tq-b 1 100
route "GET $ORGP/tq-b#2" 200 0 "$FX/headers/ok-200.txt" "$FX/bodies/team-closed-101.json"
expect_fail_read "$E_TOTALCAP"
# Exactly 2000 with an accepted team is covered by R03.

echo "== Read step: failures (fail closed, no output)"
while IFS='|' read -r label st rc hd bd msg; do
  new_case "R30 team read: $label fails the job"; TEAMS='["tq-alpha","tq-bravo"]'; accepted tq-alpha 1 3
  route "GET $ORGP/tq-bravo" "$st" "$rc" "$FX/headers/$hd" "$FX/bodies/$bd"
  expect_fail_read "$msg"
done <<EOF
curl exit 6 (DNS)|000|6|ok-200.txt|empty.txt|$(e_team 000)
curl exit 7 (connect)|000|7|ok-200.txt|empty.txt|$(e_team 000)
curl exit 28 (timeout)|000|28|ok-200.txt|empty.txt|$(e_team 000)
curl exit 35 (TLS)|000|35|ok-200.txt|empty.txt|$(e_team 000)
curl exit 56 (recv)|000|56|ok-200.txt|empty.txt|$(e_team 000)
curl exit 22 with status|500|22|ok-200.txt|empty.txt|$(e_team 000)
HTTP 401|401|0|plain-403.txt|forbidden.json|$(e_team 401)
HTTP 429|429|0|403-retry-after.txt|forbidden.json|$(e_team 429)
HTTP 301|301|0|redirect-301.txt|empty.txt|$(e_team 301)
HTTP 302|302|0|redirect-301.txt|empty.txt|$(e_team 302)
HTTP 304|304|0|ok-200.txt|empty.txt|$(e_team 304)
HTTP 204|204|0|ok-200.txt|empty.txt|$(e_team 204)
HTTP 400|400|0|ok-200.txt|empty.txt|$(e_team 400)
HTTP 410|410|0|ok-200.txt|empty.txt|$(e_team 410)
HTTP 422|422|0|ok-200.txt|empty.txt|$(e_team 422)
HTTP 500|500|0|err-5xx.txt|empty.txt|$(e_team 500)
HTTP 502|502|0|err-5xx.txt|empty.txt|$(e_team 502)
HTTP 503|503|0|err-5xx.txt|empty.txt|$(e_team 503)
HTTP 504|504|0|err-5xx.txt|empty.txt|$(e_team 504)
403 with retry-after|403|0|403-retry-after.txt|forbidden.json|$E_RATE
403 secondary rate limit text in body, no rate-limit header|403|0|plain-403.txt|rate-limit-text.json|$E_RATE
403 X-RateLimit-Remaining: 0 mixed case CRLF|403|0|403-remaining-0-mixed-case-crlf.txt|forbidden.json|$E_RATE
403 x-ratelimit-remaining:0 no space LF|403|0|403-remaining-0-lf-nospace.txt|forbidden.json|$E_RATE
403 x-ratelimit-remaining: 0 lower case|403|0|403-remaining-0-lower.txt|forbidden.json|$E_RATE
200 empty body|200|0|ok-200.txt|empty.txt|$E_TEAMBAD
200 not JSON|200|0|ok-200.txt|not-json.txt|$E_TEAMBAD
200 two JSON values|200|0|ok-200.txt|team-two-values.json|$E_TEAMBAD
200 array body|200|0|ok-200.txt|team-array.json|$E_TEAMBAD
EOF
while IFS='|' read -r label pg st rc bd msg; do
  new_case "R31 member read: $label fails the job (no shorter list)"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
  if [ "$pg" = 2 ]; then jq -nc '[range(1;101) | {login: "example-user-\(.)"}]' >"$CASE/body/p1.json"; page tq-alpha 1 "$CASE/body/p1.json"; fi
  case "$bd" in /*) f="$bd" ;; *) f="$FX/bodies/$bd" ;; esac
  page tq-alpha "$pg" "$f" "$st" "$rc"
  expect_fail_read "$msg"
done <<EOF
page 1 HTTP 404|1|404|0|not-found.json|$(e_mem 404)
page 1 HTTP 403|1|403|0|forbidden.json|$(e_mem 403)
page 1 HTTP 500|1|500|0|empty.txt|$(e_mem 500)
page 1 curl exit 28|1|000|28|empty.txt|$(e_mem 000)
page 1 HTTP 302|1|302|0|empty.txt|$(e_mem 302)
page 2 HTTP 404|2|404|0|not-found.json|$(e_mem 404)
page 2 HTTP 502|2|502|0|empty.txt|$(e_mem 502)
page 2 curl exit 56|2|000|56|empty.txt|$(e_mem 000)
page 2 empty body|2|200|0|empty.txt|$E_MBAD
page 1 empty body|1|200|0|empty.txt|$E_MBAD
page 1 not JSON|1|200|0|not-json.txt|$E_MBAD
page 1 object body|1|200|0|members-object.json|$E_MBAD
page 1 row without login|1|200|0|members-no-login.json|$E_MBAD
page 1 login is a number|1|200|0|members-login-number.json|$E_MBAD
page 1 login is empty|1|200|0|members-login-empty.json|$E_MBAD
page 1 login is null|1|200|0|members-login-null.json|$E_MBAD
page 1 row is a string|1|200|0|members-row-string.json|$E_MBAD
page 1 row is null|1|200|0|members-row-null.json|$E_MBAD
page 1 two JSON values|1|200|0|members-two-values.json|$E_MBAD
EOF
new_case "R32 member read: page 2 with two JSON values fails the job (no shorter list)"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
jq -nc '[range(1;101) | {login: "example-user-\(.)"}]' >"$CASE/body/p1.json"; page tq-alpha 1 "$CASE/body/p1.json"
{ jq -nc '[range(101;151) | {login: "example-user-\(.)"}]'; jq -nc '[range(151;201) | {login: "example-user-\(.)"}]'; } >"$CASE/body/p2.json"
page tq-alpha 2 "$CASE/body/p2.json"
jq -nc '[range(201;211) | {login: "example-user-\(.)"}]' >"$CASE/body/p3.json"; page tq-alpha 3 "$CASE/body/p3.json"
expect_fail_read "$E_MBAD"
new_case "R33 empty token fails before any request"; TEAMS='["tq-alpha"]'; TOKEN=""
expect_fail_read "$E_TOKEN"
[ -s "$CASE/stub.log" ] && fail "R34 empty token: no request is made" "request made" || pass "R34 empty token: no request is made"
new_case "R35 failure after accepted teams writes no partial output"; TEAMS='["tq-a1","tq-a2","tq-a3"]'
accepted tq-a1 1 5; accepted tq-a2 10 5; route "GET $ORGP/tq-a3" 500 0 "$FX/headers/err-5xx.txt" "$FX/bodies/empty.txt"
expect_fail_read "$(e_team 500)"

# ------------------------------------------------------------------ revoke, finish, logs
echo "== Revoke and output steps"
new_case "F01 revoke answers 204: step passes, prints no token"; TEAMS='["tq-alpha"]'; accepted tq-alpha 1 1
route "DELETE /installation/token" 204 0 - -
expect_ok "$(one tq-alpha "$(logins 1 1)")" 0
grep -q '^Token revoked\.$' "$CASE/revoke.out" && pass "F02 revoke 204 prints 'Token revoked.'" || fail "F02 revoke 204 prints 'Token revoked.'" "$(cat "$CASE/revoke.out")"
new_case "F03 revoke fails (HTTP 401): warning only, output still written"; TEAMS='["tq-alpha"]'; accepted tq-alpha 1 1
route "DELETE /installation/token" 401 0 - -
expect_ok "$(one tq-alpha "$(logins 1 1)")" 0
grep -q '^::warning title=team-member-list::Token revoke answered HTTP 401\.$' "$CASE/revoke.out" && pass "F04 revoke 401 gives a warning" || fail "F04 revoke 401 gives a warning" "$(cat "$CASE/revoke.out")"
new_case "F05 revoke curl exit 7: warning HTTP 000, step exit 0"; TEAMS='["tq-alpha"]'; accepted tq-alpha 1 1
route "DELETE /installation/token" 000 7 - -
expect_ok "$(one tq-alpha "$(logins 1 1)")" 0
new_case "F06 revoke runs after a failed read step"; TEAMS='["tq-alpha"]'; route "GET $ORGP/tq-alpha" 500 0 - -
route "DELETE /installation/token" 204 0 - -
expect_fail_read "$(e_team 500)"
grep -q '^DELETE /installation/token$' "$CASE/state/calls" && pass "F07 revoke request is made after a failed read" || fail "F07 revoke request is made after a failed read" "no DELETE"
new_case "F08 finish step with collect outcome failure writes nothing and removes the folder"
TEAMS='["tq-alpha"]'; run_step guard "$GUARD" OWNER=tenstorrent EVENT_NAME=workflow_dispatch TEAMS="$TEAMS" ACTIONS_ID_TOKEN_REQUEST_URL=x >/dev/null
echo '{"team":"tq-alpha","members":["example-user-1"]}' >"$CASE/rt/team-member-list/entry.1.json"
rc=0; run_step finish "$FINISH" COLLECT=failure || rc=$?
[ "$rc" = 0 ] && [ ! -s "$CASE/output" ] && [ ! -e "$CASE/rt/team-member-list" ] && pass "$CNAME" || fail "$CNAME" "rc $rc"
for oc in cancelled skipped ""; do
  new_case "F09 finish step with collect outcome '$oc' writes nothing"
  TEAMS='["tq-alpha"]'; run_step guard "$GUARD" OWNER=tenstorrent EVENT_NAME=workflow_dispatch TEAMS="$TEAMS" ACTIONS_ID_TOKEN_REQUEST_URL=x >/dev/null
  echo '{"team":"tq-alpha","members":["example-user-1"]}' >"$CASE/rt/team-member-list/entry.1.json"
  rc=0; run_step finish "$FINISH" COLLECT="$oc" || rc=$?
  [ "$rc" = 0 ] && [ ! -s "$CASE/output" ] && [ ! -e "$CASE/rt/team-member-list" ] && pass "$CNAME" || fail "$CNAME" "rc $rc"
done
new_case "F10 finish step when the guard failed (no work folder): exit 0, nothing written"
rc=0; run_step finish "$FINISH" COLLECT=skipped || rc=$?
[ "$rc" = 0 ] && [ ! -s "$CASE/output" ] && pass "$CNAME" || fail "$CNAME" "rc $rc"
new_case "F11 read step removes body, headers and member files"; TEAMS='["tq-alpha"]'; accepted tq-alpha 1 3
run_step guard "$GUARD" OWNER=tenstorrent EVENT_NAME=workflow_dispatch TEAMS="$TEAMS" ACTIONS_ID_TOKEN_REQUEST_URL=x >/dev/null
run_step collect "$COLLECT" GH_TOKEN="$FAKE_TOKEN" ORG=tenstorrent
# shellcheck disable=SC2010 # file names here are fixed ASCII names
left="$(cd "$CASE/rt/team-member-list" && ls | grep -vE '^(input|slugs|entry\.[0-9]+)\.json$' | tr '\n' ' ')"
[ -z "$left" ] && pass "$CNAME" || fail "$CNAME" "left: $left"
new_case "F12 the work folder has mode 700"; TEAMS='["tq-alpha"]'
run_step guard "$GUARD" OWNER=tenstorrent EVENT_NAME=workflow_dispatch TEAMS="$TEAMS" ACTIONS_ID_TOKEN_REQUEST_URL=x >/dev/null
# shellcheck disable=SC2012 # one known path; the mode string is wanted
m="$(ls -ld "$CASE/rt/team-member-list" | cut -c1-10)"
[ "$m" = drwx------ ] && pass "$CNAME" || fail "$CNAME" "$m"
new_case "F13 log lines are counts only (guard and read step)"; TEAMS='["tq-alpha","tq-bravo"]'; accepted tq-alpha 1 3; team tq-bravo team-secret-101.json
route "DELETE /installation/token" 204 0 - -
run_job
bad="$(grep -vE '^(### [a-z]+|Caller and input checked\. Teams: [0-9]+\.|Teams asked: [0-9]+\. Accepted: [0-9]+\. Refused: [0-9]+\. Members in total: [0-9]+\.|Token revoked\.|Outputs written\.)$' "$CASE/log" | head -3 | tr '\n' ' ')"
[ -z "$bad" ] && pass "$CNAME" || fail "$CNAME" "other lines: $bad"
grep -q '^Teams asked: 2\. Accepted: 1\. Refused: 1\. Members in total: 3\.$' "$CASE/log" && pass "F14 count line is right" || fail "F14 count line is right" "$(grep Teams "$CASE/log")"

# ------------------------------------------------------------------ doc examples
echo "== Documentation examples"
mask="$($PY docblock "$DOC" 'add-mask' 2>&1)"
mrun="$(printf 'jobs:\n%s' "$mask" | $PY runtext 'Mask logins' 2>&1)"
if [ -n "$mrun" ] && bash -n <(printf '%s' "$mrun") 2>/dev/null; then pass "M01 mask example: YAML parses and the run body is valid bash"; else fail "M01 mask example parses" "$mrun"; fi
inp='[{"team":"tq-a","members":["example-user-1","example-user-2"]},{"team":"tq-b","members":null},{"team":"tq-c","members":[]},{"team":"tq-d","members":["example-user-3"]}]'
got="$(cd "$WORK" && env -i PATH="$PATH" TEAMS="$inp" bash --noprofile --norc -eo pipefail -c "$mrun" 2>&1)"
want="$(printf '::add-mask::example-user-1\n::add-mask::example-user-2\n::add-mask::example-user-3')"
[ "$got" = "$want" ] && pass "M02 mask example: one ::add-mask:: line per login, no other copy" || fail "M02 mask example output" "$(printf '%s' "$got" | tr '\n' ' ')"
inp2='[{"team":"tq-a","members":["example-user-1"]},{"team":"tq-b","members":["example-user-1"]}]'
got2="$(env -i PATH="$PATH" TEAMS="$inp2" bash --noprofile --norc -eo pipefail -c "$mrun" 2>&1 | grep -c 'add-mask')"
echo "INFO M03 mask example: a login in two teams gives $got2 ::add-mask:: lines (harmless repeat)"
inp3='[{"team":"tq-b","members":null}]'
got3="$(env -i PATH="$PATH" TEAMS="$inp3" bash --noprofile --norc -eo pipefail -c "$mrun" 2>&1; echo "rc=$?")"
[ "$got3" = "rc=0" ] && pass "M04 mask example: all teams refused gives no line and exit 0" || fail "M04 mask example all refused" "$got3"
usage="$($PY docblock "$DOC" 'needs.members.outputs.teams ==' 2>&1)"
if [ -n "$usage" ] && $PY jsontext <<<"$usage" >/dev/null 2>&1; then pass "M05 usage example: YAML parses"; else fail "M05 usage example parses" "$usage"; fi
u1="$($PY runtext 'Check the answer' <<<"$usage")"
u2="$($PY runtext 'Use the lists' <<<"$usage")"
r1="$(bash -e -c "$u1" 2>&1; echo "rc=$?")"
[ "$(printf '%s' "$r1" | tail -1)" = "rc=1" ] && printf '%s' "$r1" | grep -q '^::error::No answer from team-member-list\.$' && pass "M06 usage example: empty-answer step prints the error and exits 1" || fail "M06 usage empty step" "$r1"
r2="$(env -i PATH="$PATH" TEAMS="$inp" bash --noprofile --norc -eo pipefail -c "$u2" 2>&1)"
[ "$r2" = "$(printf 'tq-a\ntq-c\ntq-d')" ] && pass "M07 usage example: prints the accepted team slugs" || fail "M07 usage example" "$r2"
if command -v ruby >/dev/null && ruby -ryaml -e 1 2>/dev/null; then
  ok=1
  for b in "$mask" "$usage"; do printf '%s' "$b" | ruby -ryaml -e 'YAML.load(STDIN.read)' 2>/dev/null || ok=0; done
  [ $ok = 1 ] && pass "M08 doc YAML examples parse with Ruby YAML" || fail "M08 doc YAML examples parse with Ruby YAML" "parse error"
else
  skip "M08 doc YAML examples parse with Ruby YAML" "ruby not installed"
fi
if command -v actionlint >/dev/null; then
  ex="$WORK/doc-example.yml"
  { printf 'on: workflow_dispatch\npermissions: {}\n'; printf '%s\n' "$usage"; printf '%s\n' "$mask"; } |
    sed 's#tenstorrent/.github/.github/workflows/team-member-list.yml@<full-commit-sha>#tenstorrent/.github/.github/workflows/team-member-list.yml@0123456789abcdef0123456789abcdef01234567#' >"$ex"
  o="$(actionlint -no-color "$ex" 2>&1)"
  [ -z "$o" ] && pass "M09 doc examples together as one workflow: actionlint clean" || fail "M09 doc examples actionlint" "$(printf '%s' "$o" | head -3 | tr '\n' ' ')"
else
  skip "M09 doc examples together as one workflow: actionlint clean" "actionlint not installed"
fi

# ------------------------------------------------------------------ locale
# A range such as a-z or 0-9 can match letters such as e-acute on Linux under
# en_US.UTF-8. Each step that matches text sets LC_ALL=C. These cases add the
# static check and inputs with such letters. Only L01 detects a missing
# LC_ALL=C line. L02 to L06 pass without it on macOS, and the harness runs the
# steps with LANG=C.UTF-8. They guard against later breakage. They do not
# reproduce the Linux defect.
echo "== Locale: byte rules"
for st in "$GUARD" "$COLLECT"; do
  if grep -qx 'export LC_ALL=C' "$st"; then pass "L01 export LC_ALL=C in $(basename "$st")"; else fail "L01 export LC_ALL=C in $(basename "$st")" "line missing"; fi
done
PRINT="$WORK/step-print-refused.sh"
$PY run "$TEST_WF" "Print refused_count" >"$PRINT" 2>/dev/null
if grep -qx 'export LC_ALL=C' "$PRINT"; then pass "L01 export LC_ALL=C in the test caller step Print refused_count"; else fail "L01 export LC_ALL=C in the test caller step Print refused_count" "line missing"; fi
LC1="$(printf '\303\251')"      # e-acute
LC2="$(printf '\303\237')"      # sharp s
LC3="$(printf '\303\277')"      # y-diaeresis
LC4="$(printf 'e\314\201')"     # e and combining acute
LC5="$(printf '\305\277')"      # long s
LC6="$(printf '\342\204\252')"  # Kelvin sign
LC7="$(printf '\357\274\240')"  # full-width at sign
for pair in "e-acute alone:$LC1" "e-acute after letters:zz9$LC1" "e-acute before letters:${LC1}zz9" "sharp s:zz9$LC2" "y-diaeresis:zz9$LC3" "e and combining acute:zz9$LC4" "long s:zz9$LC5" "Kelvin sign:zz9$LC6" "full-width at sign:zz9$LC7"; do
  new_case "L02 slug form fails: ${pair%%:*}"; TEAMS="$(jq -nc --arg s "${pair#*:}" '[$s]')"; expect_fail_guard "$E_SLUG"
done
new_case "L03 non-ASCII logins pass through as data, unchanged and de-duplicated"; TEAMS='["tq-alpha"]'; team tq-alpha team-closed-101.json
jq -nc --arg a "example-user-$LC1" --arg b "example-user-$LC4" '[{login: $a}, {login: "example-user-e"}, {login: $b}, {login: $a}]' >"$CASE/body/p1.json"
page tq-alpha 1 "$CASE/body/p1.json"
expect_ok "$(jq -nc --arg a "example-user-$LC1" --arg b "example-user-$LC4" '[{team: "tq-alpha", members: [$a, "example-user-e", $b]}]')" 0
new_case "L04 403 headers with bytes that are not UTF-8 still give the rate-limit failure"; TEAMS='["tq-alpha"]'
printf 'HTTP/2 403\r\nx-note: \377\376 \351\r\nRetry-After: 60\r\n\r\n' >"$CASE/body/hdr-bytes.txt"
route "GET $ORGP/tq-alpha" 403 0 "$CASE/body/hdr-bytes.txt" "$FX/bodies/forbidden.json"
expect_fail_read "$E_RATE"
new_case "L05 403 with non-ASCII header bytes and no rate-limit header is a refusal"; TEAMS='["tq-alpha"]'
printf 'HTTP/2 403\r\nx-note: \377\376 \351\r\nx-ratelimit-remaining: 10\r\n\r\n' >"$CASE/body/hdr-bytes.txt"
route "GET $ORGP/tq-alpha" 403 0 "$CASE/body/hdr-bytes.txt" "$FX/bodies/forbidden.json"
expect_ok "$(one tq-alpha null)" 1
for v in "$LC1" "1$LC1" "${LC1}1" "$(printf '\331\243')" "$(printf '\357\274\223')" "" "1 " " 1" "-1" "1.5"; do
  rc=0; REFUSED_COUNT="$v" bash --noprofile --norc -eo pipefail "$PRINT" >"$WORK/print.out" 2>&1 || rc=$?
  if [ "$rc" -eq 1 ] && grep -qx '::error::refused_count is not a number\.' "$WORK/print.out"; then pass "L06 refused_count '$v' fails"; else fail "L06 refused_count '$v' fails" "rc $rc"; fi
done
for v in 0 3 40; do
  rc=0; REFUSED_COUNT="$v" bash --noprofile --norc -eo pipefail "$PRINT" >"$WORK/print.out" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ] && grep -qx "Refused count: $v" "$WORK/print.out"; then pass "L06 refused_count '$v' passes"; else fail "L06 refused_count '$v' passes" "rc $rc"; fi
done

echo "Cases run: $((PASSN + FAILN + SKIPN)). Checks passed: $PASSN. Checks failed: $FAILN. Skipped: $SKIPN."
[ "$FAILN" -eq 0 ]
