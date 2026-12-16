#!/usr/bin/env bash
# Test helper for .github/workflows/vault-secrets-test.yml. Not used by the action.
# Release 1.2: in network-mode kernel, Vault requests never use a proxy from
# the environment. Runs wait-for-vault.sh, login.sh and read-token.sh with the
# real curl against the local fixture (test/proxy/fixture.py): a fake Vault
# (TLS, loopback), a fake OIDC endpoint that only the egress proxy can reach,
# and an egress proxy that answers 403 to a CONNECT for any other host (as the
# CIv2 Squid does for Vault). A curl wrapper on PATH adds only --connect-to
# (the Vault host goes to the fake Vault on loopback) and --cacert (the test
# CA). curl itself decides whether a request goes to a proxy.
# For each of https_proxy, HTTPS_PROXY, all_proxy and ALL_PROXY, with
# no_proxy and NO_PROXY not listing Vault, checks that:
#   - the wait, the login and the token read go to Vault directly and pass;
#   - the OIDC request of the same login goes to the egress proxy.
# One more case: lower-case no_proxy without Vault, upper-case NO_PROXY with
# Vault (curl reads no_proxy first: the CIv2 trap).
# Needs python3, openssl and curl. Uses fake values only, no network.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
action="$here/.."
work="$(mktemp -d)"
fixture="$work/vault-secrets-proxy-fixture"
trap 'RUNNER_TEMP="$work" python3 "$here/proxy/fixture.py" stop || true; rm -rf "$work"' EXIT

host='vault-ospo-staging.eng-svc.aws.tenstorrent.com'
url="https://$host"
oidc_host='oidc.fixture.invalid'
: >"$work/github_env"
: >"$work/github_output"
RUNNER_TEMP="$work" GITHUB_ENV="$work/github_env" GITHUB_OUTPUT="$work/github_output" \
  GITHUB_REPOSITORY=tenstorrent/test OIDC_ROUTE=corporate-proxy-strict \
  python3 "$here/proxy/fixture.py" start
vault_port="$(jq -r .vault "$fixture/ready.json")"
egress="http://127.0.0.1:$(jq -r .egress "$fixture/ready.json")"

# The curl wrapper. Arguments go after those of the script, so that a first
# argument of the script (for example -q) stays first.
real_curl="$(command -v curl)"
mkdir -p "$work/bin"
cat >"$work/bin/curl" <<EOF
#!/usr/bin/env bash
exec "$real_curl" "\$@" --connect-to "$host:443:127.0.0.1:$vault_port" --cacert "$fixture/cert.pem"
EOF
# A fake sleep: the wait does not wait between its tries.
printf '#!/usr/bin/env bash\n' >"$work/bin/sleep"
chmod +x "$work/bin/curl" "$work/bin/sleep"

status=0
# Runs script $1 with the environment NAME=value $2..., then compares the
# requests that the fixture saw with $want. Sets out.
run_case() {
  local title="$1" script="$2" want="$3"
  shift 3
  local rc=0 got
  : >"$fixture/requests.jsonl"
  : >"$work/out"
  out="$(env -i PATH="$work/bin:$PATH" HOME="$work" CURL_SSL_BACKEND=openssl \
    GITHUB_OUTPUT="$work/out" VAULT_URL="$url" \
    ROLE=tenstorrent--test--proxy-test ROLE_SOURCE=short ROLE_INPUT=proxy-test \
    PREFIX=tenstorrent--test REPOSITORY=tenstorrent/test \
    ACTIONS_ID_TOKEN_REQUEST_URL="https://$oidc_host/oidc?test=1" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN=fake-request-token \
    VAULT_TOKEN=fake-vault-token TOKEN_SET=tenstorrent--test--proxy-test TOKEN_INPUT=proxy-test \
    "$@" bash "$action/$script" 2>&1)" || rc=$?
  # The fixture writes its record after the answer: give it a moment.
  command sleep 0.3
  got="$(jq -r '.kind + (if (.kind | endswith("connect")) then "(" + .value + ")" else "" end)' \
    "$fixture/requests.jsonl" | tr '\n' ' ')"
  got="${got% }"
  if [ "$rc" -ne 0 ]; then
    echo "::error::$title: $script failed (exit $rc), expected exit 0. Requests: $got"
    printf '%s\n' "$out" | grep -v '^::add-mask::' | sed 's/^::/: :/'
    status=1
  elif [ "$got" != "$want" ]; then
    echo "::error::$title: requests '$got', expected '$want'"
    status=1
  else
    echo "OK: $title: $got"
  fi
}

# Runs the wait, the login and the token read with the proxy environment $2...
run_all() {
  local title="$1"
  shift
  run_case "$title: wait" wait-for-vault.sh 'health' "$@"
  run_case "$title: login" login.sh "egress-connect($oidc_host:443) oidc login" "$@"
  run_case "$title: token read" read-token.sh 'secret' "$@"
}

for name in https_proxy HTTPS_PROXY all_proxy ALL_PROXY; do
  run_all "kernel, $name to a proxy that refuses Vault" \
    "$name=$egress" no_proxy=example.invalid NO_PROXY=example.invalid
done
run_all 'kernel, no_proxy without Vault, NO_PROXY with Vault' \
  https_proxy="$egress" no_proxy=example.invalid NO_PROXY="$host"

exit "$status"
