#!/usr/bin/env bash
# Logs in to OSPO Vault (auth/jwt-github) with the job's GitHub OIDC token.
# The action does the login here and not in hashicorp/vault-action, so that it
# can show Vault's error text and the facts of the run when Vault refuses.
#
# Secrets: the OIDC JWT and the Vault token. Each gets '::add-mask::' at once,
# before anything else can print it. Release 1.2: before the mask, jq checks
# the form of each (json_string, JWT_FORM, VAULT_TOKEN_FORM). A value in
# another form, or an answer that is not one JSON document, is refused, and
# the value is never printed. Neither is ever echoed, in argv, or in a
# file. The one exception: the Vault token goes to the step output vault-token,
# which the token step (read-token.sh) and the read step (hashicorp/vault-action,
# method token) read. The action
# exposes no composite output with it. Do not use 'set -x' here.
#
# One login, no retry: each refused login is an audit entry and counts against
# the rate-limit quota on auth/jwt-github/. A login that curl sent is never
# sent again, also when Vault did not answer in time.
# The one exception (release 1.2): curl did not send the login, because the
# name lookup or the connection failed or timed out, or the proxy could not
# open a tunnel to Vault. Then Vault did not get the login, and the script
# sends it again: up to 3 tries, 2 seconds apart. See not_sent_cause.
#
# Proxy (release 1.2): when VAULT_PROXY is set (network-mode userspace), the
# Vault login goes through that Tailscale loopback proxy, also when NO_PROXY
# says otherwise. In network-mode kernel, the Vault login uses no proxy, also
# when the environment sets one (curl --noproxy '*'). The OIDC request to
# GitHub keeps the runner's own proxy environment (HTTPS_PROXY, NO_PROXY) in
# both modes.
#
# Reads:  VAULT_URL ROLE ROLE_SOURCE ROLE_INPUT PREFIX REPOSITORY
#         VAULT_PROXY (empty in network-mode kernel)
#         ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN GITHUB_OUTPUT
#         GITHUB_REF GITHUB_EVENT_NAME GITHUB_WORKFLOW_REF (only for messages,
#         when the OIDC token cannot be decoded)
# Writes: output vault-token
set -euo pipefail

# Seconds per HTTP request.
REQUEST_TIMEOUT=15
# Tries of the Vault login when curl did not send it, and seconds between them.
TRIES=3
RETRY_DELAY=2
# curl -w for Vault requests: the HTTP code, the CONNECT code of a proxy, and
# the times of the name lookup and of the start of the transfer. curl writes
# this line also when it fails.
WRITE_OUT='\n%{http_code} %{http_connect} %{time_namelookup} %{time_pretransfer}'
# The forms of the OIDC token (three base64url words) and of the Vault token
# (hvs./hvb./s./b. with base62 or base64url, Vault token_store.go, and a
# '.<namespace>' suffix). See json_string.
JWT_FORM='\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z'
VAULT_TOKEN_FORM='\A[A-Za-z0-9._-]+\z'

# Prints one error annotation and exits. Escapes the characters that end or
# change a workflow command.
fail() {
  local msg="$1"
  msg="${msg//'%'/%25}"
  msg="${msg//$'\r'/%0D}"
  msg="${msg//$'\n'/%0A}"
  printf '::error title=vault-secrets::%s\n' "$msg"
  exit 1
}

url="${VAULT_URL:-}"
role="${ROLE:-}"
role_source="${ROLE_SOURCE:-}"
prefix="${PREFIX:-}"
repository="${REPOSITORY:-}"

# The same allow-list as prepare.sh. The OIDC token of the job goes only to OSPO Vault.
case "$url" in
  https://vault-ospo.eng-svc.aws.tenstorrent.com | https://vault-ospo-staging.eng-svc.aws.tenstorrent.com) ;;
  *) fail "Vault URL '$url' is not an OSPO Vault URL. The action does not send the OIDC token to it." ;;
esac
# Vault requests go through the Tailscale proxy only, and only on loopback.
# Kernel mode (release 1.2): Vault requests use no proxy at all, also when the
# environment sets one (https_proxy, all_proxy and their upper-case forms).
vault_proxy=(--noproxy '*')
if [ -n "${VAULT_PROXY:-}" ]; then
  [[ "$VAULT_PROXY" =~ ^http://127\.0\.0\.1:([1-9][0-9]{0,4})$ ]] && [ "${BASH_REMATCH[1]}" -le 65535 ] \
    || fail "proxy URL '$VAULT_PROXY' is not a loopback Tailscale proxy. The action does not send the OIDC token through it."
  vault_proxy=(--proxy "$VAULT_PROXY" --noproxy '')
fi
[ -n "$role" ] || fail "no Vault role to log in with (output role of the prepare step is empty)."
[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] && [ -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ] \
  || fail "job needs permissions: id-token: write (not available on fork pull requests)"

# Reads the value at jq path $2 of the answer body $1, and prints one word, in
# one jq call that parses the whole body as a stream of JSON documents:
#   ok <value>  exactly one document, and the value is a string that matches
#               the regex $3 (use \A and \z: jq '$' also matches before a
#               line break)
#   none        exactly one document, and no value (null, false or "")
#   bad         exactly one document, and a string that does not match $3
#   type        exactly one document, and a value that is not a string
#   invalid     no document, more than one, a parse error, or a path error
# The value comes from the same parse that checked it. Command substitution
# drops a line break at the end of the output, but $3 refuses any line break.
json_string() {
  local out
  # shellcheck disable=SC2016 # $re and $v are jq variables.
  out="$(printf '%s' "$1" | jq -n -r --arg re "$3" '[inputs]
    | if length != 1 then "invalid" else
        (.[0] | '"$2"') as $v
        | if ($v // "") == "" then "none"
          elif ($v | type) != "string" then "type"
          elif ($v | test($re)) then "ok " + $v
          else "bad" end
      end' 2>/dev/null)" || out=""
  printf '%s' "${out:-invalid}"
}

# The first Vault error text of the body $1, or nothing. The same stream
# parse: no text when the body is not exactly one JSON document.
vault_error_text() {
  printf '%s' "$1" | jq -n -r '[inputs]
    | if length == 1 then (.[0].errors // [])[0] // empty | tostring else empty end' 2>/dev/null || true
}

# Splits "<body>\n<http code>" (curl -w '\n%{http_code}') into body and code.
split_response() {
  code="${1##*$'\n'}"
  body="${1%$'\n'*}"
  [ "$body" != "$1" ] || body=""
}

# Splits "<body>\n<WRITE_OUT line>" into body, code, proxy_code, t_lookup and
# t_start. All are empty when curl wrote no such line.
split_vault_response() {
  local line="${1##*$'\n'}"
  body="${1%$'\n'*}"
  [ "$body" != "$1" ] || body=""
  code="" proxy_code="" t_lookup="" t_start=""
  read -r code proxy_code t_lookup t_start _ <<<"$line" || true
}

# Prints why the request did not reach Vault, but only when it is certain that
# curl did not send it. Else prints nothing. Certain means all of:
#   - time_pretransfer is 0: curl did not get to the start of the transfer, so
#     no byte of the request went out. curl sets this time only after the
#     connection (with TLS, and with the CONNECT tunnel of a proxy) is ready.
#   - no HTTP answer (http_code 000).
#   - the curl error is one of: 5, 6 (name lookup failed), 7 (connection
#     failed), 28 (timeout; with time_pretransfer 0 this is a timeout of the
#     name lookup or of the connection), 56 with a 5xx answer of the proxy to
#     CONNECT (the proxy could not open a tunnel to Vault).
# Not retried: a request that curl started to send, any HTTP answer of Vault,
# TLS errors, a 4xx answer of the proxy, and a missing -w line.
not_sent_cause() {
  local zero='^0(\.0+)?$' proxy="the proxy"
  [ -z "${VAULT_PROXY:-}" ] || proxy="the Tailscale proxy"
  if ! [[ "$t_start" =~ $zero ]] || [ "$code" != 000 ]; then
    return 0
  fi
  case "$rc" in
    5) echo "name lookup of $proxy failed" ;;
    6) echo "name lookup failed" ;;
    7) if [ -n "${VAULT_PROXY:-}" ]; then echo "connection to $proxy failed"; else echo "connection failed"; fi ;;
    28)
      if [[ "$t_lookup" =~ $zero ]]; then
        echo "name lookup timed out"
      elif [ -n "${VAULT_PROXY:-}" ]; then
        echo "connection through $proxy timed out"
      else
        echo "connection timed out"
      fi
      ;;
    56) if [[ "$proxy_code" =~ ^5[0-9][0-9]$ ]]; then echo "$proxy could not connect to Vault, HTTP $proxy_code"; fi ;;
  esac
  return 0
}

# ── OIDC token ──────────────────────────────────────────────────────────────
# Audience: the Vault URL, as in vault-secrets 1.0 (jwtGithubAudience).
# The request token goes in a header read from a pipe, never in argv.
# Up to 3 tries of REQUEST_TIMEOUT seconds each, 2 seconds apart: about 50
# seconds in the worst case. The Vault login below is sent one time (see the
# header for the tries when curl did not send it).
audience="$(printf '%s' "$url" | jq -sRr @uri)"
rc=0
response="$(curl -sS --connect-timeout 5 --max-time "$REQUEST_TIMEOUT" \
  --retry 2 --retry-delay 2 --retry-max-time 50 \
  -w '\n%{http_code}' \
  -H @<(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN") \
  "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${audience}")" || rc=$?
code="" body=""
[ "$rc" -ne 0 ] || split_response "$response"
jwt=""
if [ "$rc" -eq 0 ] && [ "$code" = 200 ]; then
  # Check the value before any byte of it goes into a workflow command. A
  # GitHub OIDC token is three base64url words with '.' between them. Any
  # other value (a line break, '%', a JSON value that is not a string), and an
  # answer that is not exactly one JSON document, is refused before its mask,
  # without printing it. Check and value come from one parse (json_string).
  field="$(json_string "$body" .value "$JWT_FORM")"
  response="" body=""
  case "$field" in
    "ok "*) jwt="${field#ok }" ;;
    none) ;;
    invalid)
      fail "GitHub gave an answer to the OIDC token request that is not one JSON document. The action does not use it. Run the job again. If this occurs again, report it to OSPO."
      ;;
    *)
      field=""
      fail "GitHub gave an OIDC token in a form that the action does not expect. The action does not use it. Run the job again. If this occurs again, report it to OSPO."
      ;;
  esac
  field=""
fi
response="" body=""
if [ -n "$jwt" ]; then
  printf '::add-mask::%s\n' "$jwt"
fi
if [ "$rc" -eq 28 ]; then
  fail "GitHub did not give the OIDC token in 3 tries of $REQUEST_TIMEOUT seconds each. Run the job again."
elif [ "$rc" -ne 0 ]; then
  fail "the action could not get the OIDC token from GitHub (curl exit $rc). Run the job again."
elif [ -z "$jwt" ]; then
  fail "GitHub did not give an OIDC token (HTTP $code). Check that the job has permissions: id-token: write."
fi

# ── Facts of this run, for messages only ────────────────────────────────────
# From the OIDC token payload (claims are not secret), else from the runner env.
claims="$(printf '%s' "$jwt" | jq -rR '
  split(".")[1] | gsub("-"; "+") | gsub("_"; "/")
  | (. + ("=" * ((4 - length % 4) % 4)))
  | @base64d | fromjson
  | [.repository, .ref, (.environment // "none"), .event_name, .job_workflow_ref]
  | map((. // "") | tostring | gsub("[\u0000-\u001f]"; " "))
  | join("\u001f")' 2>/dev/null || true)"
c_repo="" c_ref="" c_env="" c_event="" c_workflow=""
if [ -n "$claims" ]; then
  IFS=$'\x1f' read -r c_repo c_ref c_env c_event c_workflow <<<"$claims" || true
else
  c_repo="$repository" c_ref="${GITHUB_REF:-}" c_env="unknown" c_event="${GITHUB_EVENT_NAME:-}" c_workflow="${GITHUB_WORKFLOW_REF:-}"
  # The same as for the claims above: control characters become blanks.
  c_repo="${c_repo//[[:cntrl:]]/ }" c_ref="${c_ref//[[:cntrl:]]/ }"
  c_event="${c_event//[[:cntrl:]]/ }" c_workflow="${c_workflow//[[:cntrl:]]/ }"
fi
run_facts="This run: repository=${c_repo:-?}, ref=${c_ref:-?}, environment=${c_env:-none}, event=${c_event:-?}, workflow=${c_workflow:-?}."

# ── Login ───────────────────────────────────────────────────────────────────
# The body comes from jq on stdin, so the JWT is never in argv.
# A new try only when curl did not send the login (not_sent_cause). Worst
# case: 2 failed tries of at most 5 seconds (--connect-timeout), 2 waits of
# 2 seconds, then one try of 15 seconds: 29 seconds, 14 more than one try.
try=1
while :; do
  rc=0
  response="$(printf '%s' "$jwt" \
    | jq -Rc --arg role "$role" '{role: $role, jwt: .}' \
    | curl -sS --connect-timeout 5 --max-time "$REQUEST_TIMEOUT" \
      "${vault_proxy[@]+"${vault_proxy[@]}"}" \
      -w "$WRITE_OUT" \
      -H 'Content-Type: application/json' \
      -X POST --data-binary @- \
      "$url/v1/auth/jwt-github/login")" || rc=$?
  split_vault_response "$response"
  response=""
  cause=""
  [ "$rc" -eq 0 ] || cause="$(not_sent_cause)"
  { [ -n "$cause" ] && [ "$try" -lt "$TRIES" ]; } || break
  try=$((try + 1))
  echo "Could not reach Vault ($cause). Try $try of $TRIES."
  sleep "$RETRY_DELAY"
done
jwt=""
vault_token=""
if [ "$rc" -eq 0 ] && [ "$code" = 200 ]; then
  # The same check as for the OIDC token above, before the mask.
  field="$(json_string "$body" .auth.client_token "$VAULT_TOKEN_FORM")"
  body=""
  case "$field" in
    "ok "*) vault_token="${field#ok }" ;;
    none) ;;
    invalid)
      fail "Vault gave an answer to the login that is not one JSON document (HTTP 200). The action does not use it. Report this to OSPO."
      ;;
    *)
      field=""
      fail "Vault gave a token in a form that the action does not expect. The action does not use it. Report this to OSPO."
      ;;
  esac
  field=""
  if [ -n "$vault_token" ]; then
    printf '::add-mask::%s\n' "$vault_token"
  fi
  body=""
fi

if [ -n "$cause" ]; then
  fail "the action could not reach Vault $url in $TRIES tries ($cause, curl exit $rc). Vault did not get the login. The likely cause is a short network problem on the tailnet. Run the job again."
elif [ "$rc" -eq 28 ]; then
  fail "Vault did not answer the login within $REQUEST_TIMEOUT seconds. The likely cause is a stalled network connection on the tailnet. Run the job again."
elif [ "$rc" -ne 0 ] && [[ "$t_start" =~ ^[0-9]+(\.[0-9]+)?$ ]] && ! [[ "$t_start" =~ ^0(\.0+)?$ ]]; then
  # time_pretransfer > 0: curl sent the login, then the connection broke.
  fail "the connection to Vault $url broke after the action sent the login (curl exit $rc). Vault may have got the login. The action does not send it again. Run the job again."
elif [ "$rc" -ne 0 ]; then
  fail "the action could not send the login to Vault $url (curl exit $rc). Run the job again."
fi

if [ -z "$vault_token" ]; then
  # Refused. Only the first Vault error text is printed, never the body.
  err="$(vault_error_text "$body")"
  # Every control character (also CR, LF and ESC) becomes a blank.
  err="${err//[[:cntrl:]]/ }"
  err="${err//::/}"
  err="${err:0:300}"
  said="Vault said: ${err:-(no error text)}."
  repo_file="grants/repos/${repository}.yaml"
  claim_re='claim "([A-Za-z0-9_.-]+)"'
  file_note=""
  if [ "$role_source" = workflow-file ]; then
    file_note=" The action made the role name $role from the name of the workflow file that started the run (role-from: workflow-file). In a called reusable workflow, this is the file of the caller."
  fi
  if [ "$code" = 200 ]; then
    fail "Vault answered the login with role $role without a token. Report this to OSPO. $run_facts"
  elif [ "$code" = 429 ]; then
    fail "Vault refused the login: too many logins (rate limit). Run the job again in a minute. Role tried: $role. $run_facts"
  elif [[ "$err" == *'could not be found'* ]]; then
    case "$role_source" in
      default)
        fail "This repository has no default Vault role ($prefix): every workflow entry in its grant has a name. Set role to the name of your entry, for example 'role: nightly'. The names are in $repo_file in github-vault-iac, or ask OSPO. $said $run_facts"
        ;;
      short)
        fail "Vault has no role $role (from role: ${ROLE_INPUT:-}). Check the name of the workflow entry in $repo_file. If you added it just now, OSPO may not have applied the grant yet. $said $run_facts"
        ;;
      workflow-file)
        fail "Vault has no role $role.$file_note Check that $repo_file has a workflow entry with the name '${role#"$prefix--"}', or remove role-from and set role. $said $run_facts"
        ;;
      *)
        suffix="${role#"$prefix"}"
        suffix="${suffix#--}"
        if [ -n "$suffix" ]; then
          hint="You can also use the short name '$suffix'."
        else
          hint="You can also leave role empty."
        fi
        fail "Vault has no role $role. Check the role name in $repo_file. $hint $said $run_facts"
        ;;
    esac
  elif [[ "$err" =~ $claim_re ]]; then
    claim="${BASH_REMATCH[1]}"
    reusable_note=""
    if [ "$role_source" = workflow-file ] && [ "$claim" = job_workflow_ref ]; then
      reusable_note=" If this job is in a called reusable workflow: the role of the caller file must bind the called workflow (grant keys for reusable workflows, not workflow_files alone). Ask OSPO."
    fi
    fail "This run does not match role $role: Vault refused claim $claim. $run_facts Run from the bound branch, environment or workflow file, or ask OSPO to change the grant. $said$file_note$reusable_note"
  else
    fail "Vault refused the login with role $role (HTTP ${code:-?}). $said $run_facts"
  fi
fi

# ── Pass the Vault token to the read step ───────────────────────────────────
delimiter="vault_secrets_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
[[ "$vault_token" != *"$delimiter"* ]] || fail "internal error: output delimiter collision. Run the job again."
printf 'vault-token<<%s\n%s\n%s\n' "$delimiter" "$vault_token" "$delimiter" >>"${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
vault_token=""
echo "Logged in to Vault with role $role ($role_source)."
