#!/usr/bin/env bash
# shellcheck disable=SC2016 # Backticks are Markdown in the job summary, not commands.
# Step "exchange" of cloudsmith-publish. Runs only after a clean scan, and not
# in scan-only mode.
#
# Asks GitHub for the job's OIDC token (audience PP_AUDIENCE) and exchanges
# it at Cloudsmith (POST https://api.cloudsmith.io/openid/<org>/, JSON body
# {oidc_token, service_slug}) for a token of the service account. The
# Cloudsmith token is valid for 2 hours. No stored Cloudsmith key.
# Vendor reference: https://docs.cloudsmith.com/authentication/openid-connect
#
# Secrets: the OIDC JWT and the Cloudsmith token. Each gets '::add-mask::' at
# once. Neither is in argv or in a file: the request token goes in a header
# from a pipe, and the JWT goes in the request body from stdin. The
# Cloudsmith token goes to the step output token, which only the publish
# step reads. No composite output has it.
#
# Requests: the OIDC request is tried up to 3 times. The exchange is sent
# one time: a refused exchange does not get better on a second try.
#
# Reads:  PP_ORG PP_SERVICE PP_AUDIENCE ACTIONS_ID_TOKEN_REQUEST_URL
#         ACTIONS_ID_TOKEN_REQUEST_TOKEN GITHUB_OUTPUT GITHUB_STEP_SUMMARY
# Writes: output token
set -euo pipefail
set +x
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

API_URL='https://api.cloudsmith.io'
ISSUER='https://token.actions.githubusercontent.com'

org="${PP_ORG:-}"
service="${PP_SERVICE:-}"
audience="${PP_AUDIENCE:-}"
if ! [[ "$org" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$ ]] || ! [[ "$service" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$ ]]; then
  fail "internal error: the Cloudsmith org or service account is not valid."
fi
[ -n "$audience" ] || fail "internal error: the OIDC audience is empty."
if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
  fail "the job has no OIDC token. Add 'permissions: id-token: write' to this job."
fi

# ── 1. OIDC token from GitHub ──────────────────────────────────────────────
audience_q="$(printf '%s' "$audience" | jq -sRr @uri)"
rc=0
response="$(curl -q -sS --connect-timeout 5 --max-time 15 \
  --retry 2 --retry-delay 2 --retry-max-time 50 \
  -w '\n%{http_code}' \
  -H @<(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN") \
  "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${audience_q}")" || rc=$?
code="" body=""
[ "$rc" -ne 0 ] || split_response "$response"
jwt=""
if [ "$rc" -eq 0 ] && [ "$code" = 200 ]; then
  jwt="$(printf '%s' "$body" | jq -r '(.value // empty) | select(type == "string")' 2>/dev/null || true)"
fi
response="" body=""
[ -z "$jwt" ] || mask "$jwt"
if [ "$rc" -ne 0 ]; then
  fail "the action could not get the OIDC token from GitHub (curl exit $rc). Run the job again."
elif [ -z "$jwt" ]; then
  fail "GitHub did not give an OIDC token (HTTP $code). Check that the job has permissions: id-token: write."
fi

# ── 2. The claims of this run (not secret) ─────────────────────────────────
# Cloudsmith compares these with the claims of its OIDC provider.
claims="$(printf '%s' "$jwt" | jq -rR '
  split(".")[1] | gsub("-"; "+") | gsub("_"; "/")
  | (. + ("=" * ((4 - length % 4) % 4)))
  | @base64d | fromjson
  | [.iss, .aud, .repository, .repository_owner, .ref, .job_workflow_ref, .event_name, .environment, .sub]
  | map(if type == "array" then join(",") else ((. // "") | tostring) end | gsub("[\u0000-\u001f]"; " "))
  | join("\u001f")' 2>/dev/null || true)"
c_iss="" c_aud="" c_repo="" c_owner="" c_ref="" c_jwref="" c_event="" c_env="" c_sub=""
[ -z "$claims" ] || IFS=$'\x1f' read -r c_iss c_aud c_repo c_owner c_ref c_jwref c_event c_env c_sub <<<"$claims" || true
identity="repository=${c_repo:-?}, repository_owner=${c_owner:-?}, ref=${c_ref:-?}, job_workflow_ref=${c_jwref:-?}, aud=${c_aud:-?}"
[ -z "$c_iss" ] || [ "$c_iss" = "$ISSUER" ] \
  || warn "the OIDC issuer of this run is '$c_iss', not '$ISSUER'. The Cloudsmith OIDC provider must use the issuer of the token."

claims_summary() {
  summary "### cloudsmith-publish: $1" '' \
    "Cloudsmith org \`$org\`, service account \`$service\`. The OIDC provider in Cloudsmith must have:" '' \
    '| Field | Value of this run |' '| --- | --- |' \
    "| Provider URL (iss) | \`${c_iss:-?}\` |" \
    "| aud | \`${c_aud:-?}\` |" \
    "| repository | \`${c_repo:-?}\` |" \
    "| repository_owner | \`${c_owner:-?}\` |" \
    "| ref | \`${c_ref:-?}\` |" \
    "| job_workflow_ref | \`${c_jwref:-?}\` |" \
    "| sub | \`${c_sub:-?}\` |" \
    "| event_name | \`${c_event:-?}\` |" \
    "| environment | \`${c_env:--}\` |" \
    "| Service accounts | \`$service\` |" ''
}

# ── 3. Exchange at Cloudsmith ──────────────────────────────────────────────
rc=0
response="$(printf '%s' "$jwt" \
  | jq -Rc --arg service "$service" '{oidc_token: ., service_slug: $service}' \
  | curl -q -sS --connect-timeout 5 --max-time 30 \
    -w '\n%{http_code}' \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json' \
    -X POST --data-binary @- \
    "$API_URL/openid/$org/")" || rc=$?
jwt=""
code="" body=""
[ "$rc" -ne 0 ] || split_response "$response"
response=""
token=""
if [ "$rc" -eq 0 ] && { [ "$code" = 200 ] || [ "$code" = 201 ]; }; then
  token="$(printf '%s' "$body" | jq -r '(.token // empty) | select(type == "string")' 2>/dev/null || true)"
  if [ -n "$token" ]; then
    mask "$token"
    body=""
  fi
  # Without a token, the body stays for the error message below. It has
  # no token in it (.token is missing or not a string).
fi

if [ "$rc" -ne 0 ]; then
  fail "the action could not send the OIDC exchange to $API_URL (curl exit $rc). The runner must reach api.cloudsmith.io. Run the job again."
fi
if [ -z "$token" ]; then
  detail=""
  [ -z "$body" ] || detail="$(printf '%s' "$body" | jq -r '(.detail // .error // .message // empty) | tostring' 2>/dev/null || true)"
  body=""
  detail="$(clean "$detail")"
  said="Cloudsmith said: ${detail:-(no detail)} (HTTP ${code:-?})."
  case "$code" in
    200 | 201) fail "Cloudsmith answered the exchange without a token. Report this to OSPO. $said" ;;
    400 | 401 | 403 | 404 | 422)
      claims_summary "Cloudsmith refused the OIDC exchange"
      fail "Cloudsmith did not accept this run for service account '$service' in org '$org'. $said Likely causes: the org has no OIDC provider for GitHub; the claims of the provider do not match this run; the service account is not in the provider; or the service account slug is wrong. This run: $identity. The job summary has the values for the Cloudsmith admin."
      ;;
    429) fail "Cloudsmith refused the exchange: too many requests. Run the job again later. $said" ;;
    5*) fail "Cloudsmith had an error in the exchange. Run the job again. $said" ;;
    *) fail "Cloudsmith refused the exchange. $said This run: $identity." ;;
  esac
fi
if ! [[ "$token" =~ ^[A-Za-z0-9._~+/=-]+$ ]] || [ "${#token}" -gt 8192 ]; then
  fail "Cloudsmith gave a token in a form that the action does not expect. Report this to OSPO."
fi

set_output token "$token"
token=""
echo "Got a Cloudsmith token for service account '$service' in org '$org' (valid 2 hours). This run: $identity."
