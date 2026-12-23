#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015 # Single quotes hold JSON and Markdown, not expansions.
# Test helper for .github/workflows/cloudsmith-publish-test.yml. Not used by the action.
# Runs exchange.sh with a fake curl (no GitHub, no Cloudsmith, no network).
# Checks:
#   - the OIDC request asks for the audience of the input (URL-encoded);
#   - the exchange: POST https://api.cloudsmith.io/openid/<org>/ with the
#     JSON body {oidc_token, service_slug}, the JWT from stdin;
#   - every '::add-mask::' comes before the token output; the JWT, the
#     Cloudsmith token and the request token are never in argv or in the
#     log outside the mask lines and the output line;
#   - each failure has its own message; a refused exchange puts the claims
#     of the run in the job summary;
#   - a token with a new line or a blank is refused; every curl call starts
#     with -q; one exchange request, no retry.
set -euo pipefail
# shellcheck source=helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

request_token='dummy-request-token-5a1d0c3e'
cs_token='eyJhbGciOiJIUzI1NiJ9.dummyCloudsmithToken0123.sig'
claims='{"iss":"https://token.actions.githubusercontent.com","aud":"https://github.com/tenstorrent","repository":"tenstorrent/scratch-package-publish","repository_owner":"tenstorrent","ref":"refs/heads/main","job_workflow_ref":"tenstorrent/scratch-package-publish/.github/workflows/publish-test.yml@refs/heads/main","event_name":"push","sub":"repo:tenstorrent/scratch-package-publish:ref:refs/heads/main"}'
jwt="$(b64url '{"alg":"RS256","typ":"JWT"}').$(b64url "$claims").dummysignature0123456789"

# run_exchange [VAR=value ...]: sets rc, log (stdout, stderr and GITHUB_OUTPUT
# in the order of the writes).
run_exchange() {
  local all="$work/all"
  : >"$all"; : >"$work/summary"
  reset_fake
  rc=0
  env -i PATH="$work/bin:$PATH" HOME="$work" \
    PP_ORG=tenstorrent PP_SERVICE=gha-cloudsmith-publish-test PP_AUDIENCE=https://github.com/tenstorrent \
    ACTIONS_ID_TOKEN_REQUEST_URL='https://token.invalid/oidc?api-version=2.0' \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="$request_token" \
    GITHUB_OUTPUT="$all" GITHUB_STEP_SUMMARY="$work/summary" \
    FAKE_JWT="$jwt" FAKE_CS_TOKEN="$cs_token" "${fake_env[@]}" \
    "$@" \
    bash "$action/exchange.sh" >>"$all" 2>&1 || rc=$?
  log="$(cat "$all")"
}

# no_leak <case>: no secret outside the mask lines and the output block.
no_leak() {
  local rest
  rest="$(printf '%s\n' "$log" | grep -v -e '^::add-mask::' -e '^token=')"
  for s in "$jwt" "$cs_token" "$request_token"; do
    [[ "$rest" != *"$s"* ]] && ok || bad "$1: a secret is in the log"
    [[ "$(cat "$work/argv")" != *"$s"* ]] && ok || bad "$1: a secret is in curl argv"
    [[ "$(cat "$work/summary")" != *"$s"* ]] && ok || bad "$1: a secret is in the job summary"
  done
  [ ! -s "$work/noq" ] && ok || bad "$1: a curl call does not start with -q"
}

run_exchange
expect_rc ok 0
no_leak ok
first_out="$(printf '%s\n' "$log" | grep -n '^token=' | head -1 | cut -d: -f1)"
last_mask="$(printf '%s\n' "$log" | grep -n '^::add-mask::' | tail -1 | cut -d: -f1)"
[ -n "$first_out" ] && [ -n "$last_mask" ] && [ "$last_mask" -lt "$first_out" ] && ok || bad "ok: a mask comes after the token output"
expect_has ok "::add-mask::$jwt"
expect_has ok "::add-mask::$cs_token"
expect_has ok $'\n'"token=$cs_token"$'\n'
argv="$(cat "$work/argv")"
[[ "$argv" == *"&audience=https%3A%2F%2Fgithub.com%2Ftenstorrent"* ]] && ok || bad "ok: the OIDC request has no encoded audience"
[[ "$argv" == *"-X POST --data-binary @- https://api.cloudsmith.io/openid/tenstorrent/"* ]] && ok || bad "ok: no POST to the openid endpoint"
[ "$(grep -c 'api.cloudsmith.io/openid' "$work/argv")" = 1 ] && ok || bad "ok: more than one exchange request"
! grep -q -- ' -D ' "$work/argv" && ok || bad "ok: a curl call writes a header file (-D)"
body="$(head -n 1 "$work/body")"
[ "$(printf '%s' "$body" | jq -c --arg j "$jwt" '. == {oidc_token: $j, service_slug: "gha-cloudsmith-publish-test"}')" = true ] && ok || bad "ok: the exchange body is wrong"
[[ "$(cat "$work/headers")" == *"Authorization: bearer $request_token"* ]] && ok || bad "ok: the request token is not in a header file"
expect_has ok "repository=tenstorrent/scratch-package-publish, repository_owner=tenstorrent, ref=refs/heads/main, job_workflow_ref=tenstorrent/scratch-package-publish/.github/workflows/publish-test.yml@refs/heads/main, aud=https://github.com/tenstorrent"

run_exchange FAKE_EXCHANGE=created
expect_rc "HTTP 201" 0

run_exchange ACTIONS_ID_TOKEN_REQUEST_TOKEN=
expect_rc "no id-token" 1
expect_has "no id-token" "Add 'permissions: id-token: write'"

run_exchange FAKE_OIDC=denied
expect_rc "OIDC refused" 1
expect_has "OIDC refused" "GitHub did not give an OIDC token (HTTP 403)"

run_exchange FAKE_OIDC=refused
expect_rc "OIDC no connection" 1
expect_has "OIDC no connection" "could not get the OIDC token from GitHub (curl exit 7)"

run_exchange FAKE_EXCHANGE=denied
expect_rc "exchange refused" 1
no_leak "exchange refused"
expect_has "exchange refused" "Cloudsmith did not accept this run for service account 'gha-cloudsmith-publish-test' in org 'tenstorrent'"
expect_has "exchange refused" "Cloudsmith said: Invalid error OIDC tokensecond line (HTTP 401)."
expect_not "exchange refused" $'\ntoken='
summary_text="$(cat "$work/summary")"
[[ "$summary_text" == *'| job_workflow_ref | `tenstorrent/scratch-package-publish/.github/workflows/publish-test.yml@refs/heads/main` |'* ]] && ok || bad "exchange refused: the summary has no claims table"

run_exchange FAKE_EXCHANGE=noorg
expect_rc "no org" 1
expect_has "no org" "(HTTP 404)"

run_exchange FAKE_EXCHANGE=e500
expect_rc "server error" 1
expect_has "server error" "Cloudsmith had an error in the exchange. Run the job again."

run_exchange FAKE_EXCHANGE=refused
expect_rc "no connection" 1
expect_has "no connection" "could not send the OIDC exchange to https://api.cloudsmith.io (curl exit 7)"

run_exchange FAKE_EXCHANGE=notoken
expect_rc "no token" 1
expect_has "no token" "answered the exchange without a token. Report this to OSPO. Cloudsmith said: ok (HTTP 200)."

run_exchange FAKE_EXCHANGE=objtoken
expect_rc "token not a string" 1
expect_has "token not a string" "answered the exchange without a token. Report this to OSPO. Cloudsmith said: (no detail) (HTTP 200)."
no_leak "token not a string"

run_exchange FAKE_EXCHANGE=badtoken
expect_rc "token with blank" 1
expect_has "token with blank" "in a form that the action does not expect"
expect_not "token with blank" $'\ntoken='

run_exchange FAKE_EXCHANGE=multiline
expect_rc "token with new line" 1
expect_not "token with new line" $'\ntoken='
expect_has "token with new line" "::add-mask::::set-env name=EVIL::1"

run_exchange PP_AUDIENCE='aud with&odd=chars'
[[ "$(cat "$work/argv")" == *"&audience=aud%20with%26odd%3Dchars"* ]] && ok || bad "audience: not URL-encoded"

finish
