#!/usr/bin/env bash
# Pre-checks for the vault-secrets action. Fails early with a plain message.
# Every input arrives through env (never through ${{ }} in shell text).
#
# Reads:  IN_ROLE IN_ROLE_FROM GITHUB_WORKFLOW_REF IN_GITHUB_TOKEN IN_SECRETS IN_VAULT_URL IN_JOIN_TAILNET
#         IN_TS_CLIENT_ID IN_TS_AUDIENCE IN_TS_TAGS IN_VAULT_TIMEOUT EVENT_NAME
#         REPOSITORY (github.repository) ACTIONS_ID_TOKEN_REQUEST_URL GITHUB_OUTPUT
# Optional: IN_NETWORK_MODE IN_PROXY_PORT RUNNER_OS NODE_OPTIONS
# Writes: outputs url, join, spec, vault-timeout, role, role-source, prefix,
#         token-set, token-list, tailscaled-args, proxy-url, proxy-env
set -euo pipefail

DEFAULT_URL='https://vault-ospo.eng-svc.aws.tenstorrent.com'
TOKEN_OUTPUT='VAULT_SECRETS_GITHUB_TOKEN'

# Prints one error annotation and exits. Escapes the characters that end or
# change a workflow command, as fail() in login.sh does.
fail() {
  local msg="$1"
  msg="${msg//'%'/%25}"
  msg="${msg//$'\r'/%0D}"
  msg="${msg//$'\n'/%0A}"
  printf '::error title=vault-secrets::%s\n' "$msg"
  exit 1
}

if [ "${EVENT_NAME:-}" = pull_request_target ]; then
  fail "refused on pull_request_target: that event runs with base-branch rights on untrusted pull request code. Use pull_request, push, workflow_dispatch or schedule."
fi

if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]; then
  fail "job needs permissions: id-token: write (not available on fork pull requests)"
fi

for tool in curl jq; do
  command -v "$tool" >/dev/null 2>&1 || fail "this runner has no $tool; the action needs bash, curl and jq."
done

lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# Vault role (jwt-github). The grant module names roles
#   <org>--<repo>          first workflow entry without a name (default role)
#   <org>--<repo>--<name>  entry with a name (or --<i+1> for a later entry without one)
# always in lower case. Vault binds the OIDC claim `repository`, which is
# github.repository (also in a called reusable workflow), so only roles with
# this prefix can work. The action builds one name and tries one login.
repository="${REPOSITORY:-}"
[ -n "$repository" ] || fail "github.repository is empty. The action needs it to build the Vault role name."
[[ "$repository" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]] \
  || fail "github.repository '$repository' is not in the form <owner>/<repo>."
prefix="$(lower "${repository/\//--}")"

role_in="${IN_ROLE:-}"
role_in="${role_in#"${role_in%%[![:space:]]*}"}"
role_in="${role_in%"${role_in##*[![:space:]]}"}"
role_lower="$(lower "$role_in")"
# Display copy of a value for a message of fail(): changes the control
# characters other than CR and LF to blanks. fail() escapes '%', CR and LF.
# Only for messages; checks use the raw value.
CNTRL_NOT_CR_LF=$'\001\002\003\004\005\006\a\b\t\v\f\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\177'
show() {
  printf '%s' "${1//[$CNTRL_NOT_CR_LF]/ }"
}
# role-from (release 1.2). input: the role comes from input role, as in 1.1.
# workflow-file: the role is <prefix>--<stem>, with the stem of the workflow
# file that started the run (GITHUB_WORKFLOW_REF, set by the runner). In a job
# of a called reusable workflow, this is the file of the caller. The action
# still sends one login, with this one role, and has no fallback.
role_from="${IN_ROLE_FROM:-input}"
if [ "$role_from" = workflow-file ]; then
  [ -z "$role_in" ] \
    || fail "input role-from workflow-file makes the role name from the workflow file name, so input role must be empty (role: '$(show "$role_in")'). Remove role, or remove role-from to use role."
  workflow_ref="${GITHUB_WORKFLOW_REF:-}"
  [ -n "$workflow_ref" ] \
    || fail "input role-from workflow-file needs the runner variable GITHUB_WORKFLOW_REF, but it is empty. Set role explicitly and remove role-from."
  # Split at the first '@': a ref can hold '@'. The ref after it must not be
  # empty. A control character anywhere is refused.
  workflow_path="${workflow_ref%%@*}"
  if [ "$workflow_path" = "$workflow_ref" ] || [ -z "${workflow_ref#*@}" ] \
    || [[ "$workflow_ref" == *[[:cntrl:]]* ]] \
    || ! [[ "$workflow_path" =~ ^([^/]+/[^/]+)/\.github/workflows/([^/]+)$ ]]; then
    fail "input role-from workflow-file: GITHUB_WORKFLOW_REF '$(show "$workflow_ref")' is not in the form <owner>/<repo>/.github/workflows/<file>@<ref>. Set role explicitly and remove role-from."
  fi
  workflow_file="${BASH_REMATCH[2]}"
  [ "$(lower "${BASH_REMATCH[1]}")" = "$(lower "$repository")" ] \
    || fail "input role-from workflow-file: the workflow file $(show "$workflow_path") is not in $repository. Set role explicitly and remove role-from."
  stem="$(lower "$workflow_file")"
  case "$stem" in
    *.yml) stem="${stem%.yml}" ;;
    *.yaml) stem="${stem%.yaml}" ;;
    *) fail "input role-from workflow-file: the workflow file $(show "$workflow_file") does not end with .yml or .yaml. Set role explicitly and remove role-from." ;;
  esac
  # The same rule as for a short role name below: allowed characters, no
  # '--', starts and ends with a letter, digit or '_'.
  if [[ "$stem" == *--* ]] || ! [[ "$stem" =~ ^[a-z0-9_]([a-z0-9._-]*[a-z0-9_])?$ ]] \
    || [ "${#prefix}" -gt $((255 - 2 - ${#stem})) ]; then
    fail "input role-from workflow-file: the name of the workflow file $(show "$workflow_file") does not give a valid short role name ('$(show "$stem")'). A short role name has only letters, digits, '.', '_' and '-', starts and ends with a letter, digit or '_', and has no '--'. Set role explicitly and remove role-from."
  fi
  role="$prefix--$stem"
  role_source=workflow-file
elif [ "$role_from" != input ]; then
  fail "input role-from must be input or workflow-file."
elif [ -z "$role_in" ]; then
  role="$prefix"
  role_source=default
elif ! [[ "$role_in" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$role_in" == [-.]* ]]; then
  fail "input role has characters that a Vault role name cannot have. Allowed: letters, digits, '.', '_', '-'. Use the short name of your workflow entry (for example nightly) or leave role empty."
elif [ "$role_lower" = "$prefix" ] || [[ "$role_lower" == "$prefix--"* ]]; then
  role="$role_lower"
  role_source=full
elif [[ "$role_in" == *--* ]]; then
  fail "input role '$role_in' is not a role of $repository. Its roles start with $prefix. Use the short name, the part after '$prefix--'."
else
  role="$prefix--$role_lower"
  role_source=short
fi
# Strict check of the result: the prefix, optionally '--' and a name that
# starts and ends with a letter, digit or '_'.
suffix="${role#"$prefix"}"
if [ -n "$suffix" ] && ! [[ "$suffix" =~ ^--[a-z0-9_]([a-z0-9._-]*[a-z0-9_])?$ ]]; then
  fail "input role '$role_in' does not give a valid Vault role name ($role). Use the short name of your workflow entry (for example nightly) or leave role empty."
fi
[ "${#role}" -le 255 ] || fail "input role is too long for a Vault role name."

# Trim trailing blanks and ';' so that the token line can be appended.
secrets="${IN_SECRETS:-}"
while [[ "$secrets" =~ [[:space:]\;]$ ]]; do secrets="${secrets%?}"; done
while [[ "$secrets" =~ ^[[:space:]\;] ]]; do secrets="${secrets#?}"; done

github_token="${IN_GITHUB_TOKEN:-}"
github_token="${github_token#"${github_token%%[![:space:]]*}"}"
github_token="${github_token%"${github_token##*[![:space:]]}"}"
# Release 1.2: github-token can hold more than one entry, separated by new
# lines, commas or blanks. Empty entries are ignored. One entry is the value
# of release 1.1 and follows its rules exactly.
token_entries=()
read -r -d '' -a token_entries <<<"${github_token//,/ }" || true
[ "${#token_entries[@]}" -ne 1 ] || github_token="${token_entries[0]}"
[ "${#token_entries[@]}" -ne 0 ] || github_token=""
if [ -z "$github_token" ] && [ -z "$secrets" ]; then
  fail "nothing to get: set github-token, secrets, or both."
fi

# The output name that hashicorp/vault-action v4.0.0 gives one `secrets` entry
# (src/action.js parseSecretsInput, src/utils.js normalizeOutputKey):
# - Entries are split on ';', not on lines.
# - With '|', the name is the text after the last '|', trimmed. It is used as is.
# - Without '|', the name is the selector (second word) without '"', with '.'
#   changed to '__', '-' removed, and other characters that are not letters,
#   digits or '_' removed.
# A wildcard selector ('*') takes its names from the keys in Vault. This
# check cannot see those names.
output_name() {
  local entry="$1" name selector
  local -a words=()
  if [[ "$entry" == *'|'* ]]; then
    name="${entry##*|}"
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
  else
    read -r -d '' -a words <<<"$entry" || true
    selector="${words[1]:-}"
    name="${selector//\"/}"
    name="${name//./__}"
    name="${name//-/}"
    name="${name//[^[:alnum:]_]/}"
  fi
  printf '%s' "$name"
}

# Step output names do not depend on case in expressions, so compare in upper case.
entries=()
IFS=';' read -r -d '' -a entries <<<"$secrets" || true
for entry in "${entries[@]+"${entries[@]}"}"; do
  [[ "$entry" =~ [^[:space:]] ]] || continue
  name="$(output_name "$entry" | tr '[:lower:]' '[:upper:]')"
  if [ "$name" = "$TOKEN_OUTPUT" ]; then
    fail "secrets uses the output name $TOKEN_OUTPUT, which this action keeps for github-token. Choose another name."
  fi
done

# GitHub token. The grant module names token sets <org>--<repo>--<key> (lower
# case), and a role can only have token sets of its own repository. So the
# rules are the same as for role:
#   key (no '--')            <prefix>--<key>; read-token.sh finds the engine
#   <prefix>--<key>          full name; read-token.sh finds the engine
#   name of another repo     refused here, before any request
#   value with '/'           full Vault path, read as is by vault-action (1.0 form)
# A list (two or more entries, release 1.2): every entry is a key or a full
# name of this repository, each key one time, at most MAX_TOKENS entries. A
# path is refused in a list. The output token-list gives read-token.sh the
# token set, key and input of each entry, in the order of the input.

# Sets token_set (the full token set name) from the entry $1, or fails. $2
# names the entry in a message where the entry may have bad characters, $3
# where its characters are valid, and $4 says what the entry can be.
resolve_token_set() {
  local entry="$1" plain="$2" named="$3" what="$4" entry_lower key
  if ! [[ "$entry" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$entry" == [-.]* ]]; then
    fail "$plain is not a valid $what. Allowed: letters, digits, '.', '_', '-'. Use the key of the token in your grant, for example contents-read."
  fi
  entry_lower="$(lower "$entry")"
  if [[ "$entry_lower" == "$prefix--"* ]]; then
    token_set="$entry_lower"
  elif [ "$entry_lower" = "$prefix" ] || [[ "$entry_lower" == *--* ]]; then
    fail "$named is not a token of $repository. Its token names start with $prefix--. Use the key of the token in your grant, the part after '$prefix--'."
  else
    token_set="$prefix--$entry_lower"
  fi
  key="${token_set#"$prefix--"}"
  if ! [[ "$key" =~ ^[a-z0-9_]([a-z0-9._-]*[a-z0-9_])?$ ]]; then
    fail "$named does not give a valid token name ($token_set). Use the key of the token in your grant, for example contents-read."
  fi
  [ "${#token_set}" -le 255 ] || fail "$plain is too long for a token name."
}

MAX_TOKENS=10
token_set=""
token_list=""
spec="$secrets"
if [ "${#token_entries[@]}" -gt 1 ]; then
  [ "${#token_entries[@]}" -le "$MAX_TOKENS" ] \
    || fail "input github-token has ${#token_entries[@]} entries. The maximum is $MAX_TOKENS."
  token_list='[]'
  first_set=""
  n=0
  for entry in "${token_entries[@]}"; do
    n=$((n + 1))
    if [[ "$entry" == */* ]]; then
      fail "entry $n of input github-token is a Vault path. A list in github-token takes token keys only, for example contents-read. Put a Vault path in secrets."
    fi
    resolve_token_set "$entry" "entry $n of input github-token" \
      "entry '$entry' of input github-token" "token name"
    if jq -e --arg s "$token_set" 'any(.[]; .set == $s)' <<<"$token_list" >/dev/null; then
      fail "input github-token has the token ${token_set#"$prefix--"} more than one time. Give each token key one time."
    fi
    token_list="$(jq -c --arg s "$token_set" --arg k "${token_set#"$prefix--"}" --arg i "$entry" \
      '. + [{set: $s, key: $k, input: $i}]' <<<"$token_list")"
    [ -n "$first_set" ] || first_set="$token_set"
  done
  token_set="$first_set"
elif [[ "$github_token" == */* ]]; then
  [[ "$github_token" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] \
    || fail "input github-token is not a valid token name or path. Use the key of the token in your grant, for example contents-read."
  token_line="$github_token token | $TOKEN_OUTPUT"
  if [ -n "$spec" ]; then
    spec="$spec ;"$'\n'"$token_line"
  else
    spec="$token_line"
  fi
elif [ -n "$github_token" ]; then
  resolve_token_set "$github_token" "input github-token" \
    "input github-token '$github_token'" "token name or path"
  token_list="$(jq -c -n --arg s "$token_set" --arg k "${token_set#"$prefix--"}" --arg i "$github_token" \
    '[{set: $s, key: $k, input: $i}]')"
fi

url="${IN_VAULT_URL:-$DEFAULT_URL}"
while [[ "$url" == */ ]]; do url="${url%/}"; done
# The action sends the OIDC token of the job to this URL. Only OSPO Vault gets it.
case "$url" in
  https://vault-ospo.eng-svc.aws.tenstorrent.com | https://vault-ospo-staging.eng-svc.aws.tenstorrent.com) ;;
  *) fail "input vault-url is not an OSPO Vault URL. Remove the input to use the default. Allowed: https://vault-ospo.eng-svc.aws.tenstorrent.com, https://vault-ospo-staging.eng-svc.aws.tenstorrent.com." ;;
esac

# Time limit of the Vault step, in seconds (see watchdog.sh).
vault_timeout="${IN_VAULT_TIMEOUT:-120}"
if ! [[ "$vault_timeout" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$vault_timeout" -lt 10 ] || [ "$vault_timeout" -gt 600 ]; then
  fail "input vault-timeout-seconds must be a whole number from 10 to 600."
fi

join="${IN_JOIN_TAILNET:-auto}"
case "$join" in
  true | false) ;;
  auto)
    if command -v tailscale >/dev/null 2>&1 && tailscale status >/dev/null 2>&1; then
      echo "This runner is already on the tailnet. The action does not join again."
      join=false
    else
      join=true
    fi
    ;;
  *) fail "input join-tailnet must be auto, true or false." ;;
esac

if [ "$join" = true ]; then
  [ -n "${IN_TS_CLIENT_ID:-}" ] || fail "input tailscale-client-id is empty. It is needed to join the tailnet."
  [ -n "${IN_TS_AUDIENCE:-}" ] || fail "input tailscale-audience is empty. It is needed to join the tailnet."
  [ -n "${IN_TS_TAGS:-}" ] || fail "input tailscale-tags is empty. It is needed to join the tailnet."
fi

# Network mode (release 1.2). kernel: the runner reaches Vault through its own
# routes (default, as in 1.1). userspace: tailscaled runs without TUN and
# NET_ADMIN, and Vault traffic goes through its loopback HTTP proxy. The
# action starts no SOCKS5 proxy: no client of the action uses one.
# The GitHub OIDC request keeps the runner's own proxy environment.
# Vault requests never use a proxy from the environment (release 1.2). Every
# request of the read step (vault-action, Node) goes to Vault (method token:
# no login, no OIDC request). With NODE_USE_ENV_PROXY or --use-env-proxy, Node
# would send them to HTTPS_PROXY. So in kernel mode the read step gets
# NO_PROXY=*, and (not on Windows) the preload proxy-agent.cjs in direct mode,
# which gives Node's global agents no proxy. NO_PROXY alone is not enough: the
# runner does not change a job env variable that has the same name in another
# case (for example no_proxy next to NO_PROXY).
network_mode="${IN_NETWORK_MODE:-kernel}"
proxy_port="${IN_PROXY_PORT:-1055}"
proxy_url=""
tailscaled_args=""
proxy_env='{"NO_PROXY":"*","no_proxy":"*"}'
case "$network_mode" in
  kernel)
    # proxy-port has no effect in kernel mode. Not set gives 1055 (the default
    # in action.yml) or empty (prepare.sh run directly): no warning for these.
    if [ -n "${IN_PROXY_PORT:-}" ] && [ "$IN_PROXY_PORT" != 1055 ]; then
      printf '::warning title=vault-secrets::%s\n' "input proxy-port has no effect without network-mode: userspace. The action ignores it in kernel mode."
    fi
    # Git Bash on Windows gives a path that Node cannot load: NO_PROXY only.
    if [ "${RUNNER_OS:-}" != Windows ]; then
      preload="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/proxy-agent.cjs"
      preload="${preload//\\/\\\\}"
      preload="${preload//\"/\\\"}"
      proxy_env="$(jq -cn --arg options "${NODE_OPTIONS:+$NODE_OPTIONS }--require=\"$preload\"" \
        '{NO_PROXY:"*", no_proxy:"*", VAULT_SECRETS_PROXY_URL:"direct", NODE_OPTIONS:$options}')"
    fi
    ;;
  userspace)
    [ "${RUNNER_OS:-}" = Linux ] || fail "input network-mode userspace needs a Linux runner (this runner: ${RUNNER_OS:-unknown})."
    if ! [[ "$proxy_port" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$proxy_port" -gt 65535 ]; then
      fail "input proxy-port must be a whole number from 1 to 65535."
    fi
    proxy_url="http://127.0.0.1:$proxy_port"
    tailscaled_args="--tun=userspace-networking --outbound-http-proxy-listen=127.0.0.1:$proxy_port"
    # hashicorp/vault-action has no proxy input. A step-local Node preload
    # gives its HTTP client (got, Node global agents) the Tailscale proxy.
    preload="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/proxy-agent.cjs"
    # NODE_OPTIONS accepts double-quoted paths; escape quotes and backslashes.
    preload="${preload//\\/\\\\}"
    preload="${preload//\"/\\\"}"
    proxy_env="$(jq -cn --arg proxy "$proxy_url" \
      --arg options "${NODE_OPTIONS:+$NODE_OPTIONS }--require=\"$preload\"" \
      '{VAULT_SECRETS_PROXY_URL:$proxy, NODE_OPTIONS:$options}')"
    ;;
  *) fail "input network-mode must be kernel or userspace." ;;
esac

# Userspace without a join (join-tailnet false, or auto on a runner that is
# already on the tailnet): the action uses a Tailscale HTTP proxy that already
# runs. Something must answer on that port now, else the later steps fail. The
# action never starts a second tailscaled next to a running one. curl exit 7
# (refused) and 28 (no answer in 2 seconds) mean that nothing listens; any
# other result means a listener. The wait step then checks the route to Vault.
if [ "$network_mode" = userspace ] && [ "$join" = false ]; then
  probe_rc=0
  curl -s --noproxy '*' --connect-timeout 2 --max-time 2 -o /dev/null "$proxy_url/" || probe_rc=$?
  if [ "$probe_rc" -eq 7 ] || [ "$probe_rc" -eq 28 ]; then
    if [ "${IN_JOIN_TAILNET:-auto}" = auto ]; then
      fail "network-mode userspace: this runner is already on the tailnet, but no Tailscale HTTP proxy answers on 127.0.0.1:$proxy_port. The action does not start a second Tailscale. Use join-tailnet: true on a runner without Tailscale, or set proxy-port to the port of the running Tailscale HTTP proxy (with join-tailnet: false), or use network-mode: kernel for a runner with a route to Vault."
    else
      fail "network-mode userspace with join-tailnet false: no Tailscale HTTP proxy answers on 127.0.0.1:$proxy_port. Set proxy-port to the port of the running Tailscale HTTP proxy, or use join-tailnet: true on a runner without Tailscale."
    fi
  fi
fi

delimiter="vault_secrets_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
[[ "$spec" != *"$delimiter"* ]] || fail "internal error: output delimiter collision. Run the job again."
{
  printf 'url=%s\n' "$url"
  printf 'join=%s\n' "$join"
  printf 'vault-timeout=%s\n' "$vault_timeout"
  printf 'role=%s\n' "$role"
  printf 'role-source=%s\n' "$role_source"
  printf 'prefix=%s\n' "$prefix"
  printf 'token-set=%s\n' "$token_set"
  printf 'token-list=%s\n' "$token_list"
  printf 'tailscaled-args=%s\n' "$tailscaled_args"
  printf 'proxy-url=%s\n' "$proxy_url"
  printf 'proxy-env=%s\n' "$proxy_env"
  printf 'spec<<%s\n%s\n%s\n' "$delimiter" "$spec" "$delimiter"
} >>"$GITHUB_OUTPUT"
