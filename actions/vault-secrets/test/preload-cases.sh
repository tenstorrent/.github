#!/usr/bin/env bash
# Test helper for .github/workflows/vault-secrets-test.yml. Not used by the action.
# Runs proxy-agent.cjs (network-mode userspace) with the node on PATH, without
# the network. Checks:
#   - the preload refuses a missing proxy and a proxy that is not on loopback;
#   - the new global agents have the same options as Node's own global agents
#     (no timeout of the preload), plus only the proxy;
#   - a request to Vault goes to the proxy, also with NO_PROXY=*;
#   - kernel mode (release 1.2): with the env that prepare.sh gives the read
#     step (direct mode of the preload), a request to Vault does not go to
#     HTTPS_PROXY, also with NODE_USE_ENV_PROXY=1 or --use-env-proxy and a
#     no_proxy without Vault that the step env cannot change.
# Needs Node 24.5 or newer on PATH. Uses no token and no secret.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
preload="$here/../proxy-agent.cjs"
status=0

version="$(node -p 'process.versions.node')"
IFS=. read -r major minor _ <<<"$version"
if [ "$major" -lt 24 ] || { [ "$major" -eq 24 ] && [ "$minor" -lt 5 ]; }; then
  echo "::error::preload-cases.sh needs Node 24.5 or newer on PATH (found $version)"
  exit 1
fi

# The preload refuses a bad proxy setting before any request.
for proxy in '' http://10.0.0.1:1055 http://localhost:1055 socks5://127.0.0.1:1055 http://127.0.0.1:1055/x \
  http://127.0.0.1:0 http://127.0.0.1:01055 http://127.0.0.1:65536; do
  rc=0
  out="$(env -i PATH="$PATH" VAULT_SECRETS_PROXY_URL="$proxy" node --require="$preload" -e '' 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ] || [[ "$out" != *'proxy setting is missing or invalid'* ]]; then
    echo "::error::preload accepted proxy '$proxy'"
    status=1
  else
    echo "OK: refused: proxy '$proxy'"
  fi
done

# Options: the same as Node's own global agents, plus proxyEnv.
rc=0
out="$(env -i PATH="$PATH" PRELOAD="$preload" node -e '
  const http = require("node:http"), https = require("node:https");
  const before = [http.globalAgent.options, https.globalAgent.options].map((o) => JSON.stringify(o));
  process.env.VAULT_SECRETS_PROXY_URL = "http://127.0.0.1:1055";
  require(process.env.PRELOAD);
  const after = [http.globalAgent.options, https.globalAgent.options].map((o) => {
    const { proxyEnv, ...rest } = o;
    if (proxyEnv.https_proxy !== "http://127.0.0.1:1055" || proxyEnv.no_proxy !== "") throw new Error("proxyEnv " + JSON.stringify(proxyEnv));
    return JSON.stringify(rest);
  });
  if (before.join() !== after.join()) throw new Error("options changed: " + before + " -> " + after);
  console.log(after.join(" "));
' 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "::error::the preload changed the agent options: $out"
  status=1
else
  echo "OK: agent options are Node's defaults plus the proxy: $out"
fi

# Routing: with NO_PROXY=*, a request to Vault still goes to the proxy. The
# fake proxy records the CONNECT target and refuses it; nothing leaves the host.
rc=0
out="$(env -i PATH="$PATH" PRELOAD="$preload" NO_PROXY='*' no_proxy='*' node -e '
  const net = require("node:net");
  const server = net.createServer((s) => {
    s.once("data", (d) => {
      console.log(String(d).split("\r\n")[0]);
      s.end("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
      server.close();
    });
  });
  server.listen(0, "127.0.0.1", () => {
    process.env.VAULT_SECRETS_PROXY_URL = "http://127.0.0.1:" + server.address().port;
    require(process.env.PRELOAD);
    require("node:https")
      .get("https://vault-ospo.eng-svc.aws.tenstorrent.com/v1/sys/health", () => {})
      .on("error", () => {});
  });
  setTimeout(() => { console.log("no request at the proxy"); process.exit(1); }, 5000).unref();
' 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] || [ "$out" != 'CONNECT vault-ospo.eng-svc.aws.tenstorrent.com:443 HTTP/1.1' ]; then
  echo "::error::the Vault request did not go to the proxy: $out"
  status=1
else
  echo "OK: with NO_PROXY=*, the Vault request goes to the proxy ($out)"
fi

# Kernel mode (release 1.2): the read step gets the env of output proxy-env of
# prepare.sh. The job env has HTTPS_PROXY, https_proxy and both no_proxy and
# NO_PROXY without Vault, plus NODE_USE_ENV_PROXY=1 (or --use-env-proxy). The
# runner does not change a job variable that has the same name in another
# case, so the test leaves NO_PROXY and no_proxy of proxy-env out (the worst
# case). A Vault request must still go directly to Vault, not to the proxy.
# One local server is both the proxy and Vault: a CONNECT line means the proxy
# route, anything else (a TLS hello) the direct route. The request runs in a
# child Node, which reads the proxy env at its start. A test-only dns.lookup
# gives 127.0.0.1 for the Vault host, so nothing leaves the host.
route_of() {
  env -i PATH="$PATH" no_proxy=example.invalid NO_PROXY=example.invalid "$@" node -e '
    const child = `
      const dns = require("node:dns");
      dns.lookup = (host, opts, cb) => {
        if (typeof opts === "function") { cb = opts; opts = {}; }
        return opts && opts.all ? cb(null, [{ address: "127.0.0.1", family: 4 }]) : cb(null, "127.0.0.1", 4);
      };
      require("node:https")
        .get("https://vault-ospo.eng-svc.aws.tenstorrent.com:" + process.env.PORT + "/v1/sys/health", () => {})
        .on("error", () => process.exit(0));
    `;
    const server = require("node:net").createServer((s) => {
      s.once("data", (d) => {
        console.log(String(d).startsWith("CONNECT ") ? "proxy" : "direct");
        process.exit(0);
      });
    });
    server.listen(0, "127.0.0.1", () => {
      const port = String(server.address().port);
      const proxy = "http://127.0.0.1:" + port;
      require("node:child_process").spawn(process.execPath, ["-e", child], {
        env: { ...process.env, PORT: port, HTTPS_PROXY: proxy, https_proxy: proxy },
        stdio: "ignore",
      });
    });
    setTimeout(() => { console.log("no request"); process.exit(1); }, 5000).unref();
  ' 2>&1
}
kernel_out="$(mktemp)"
rc=0
env -i PATH="$PATH" ACTIONS_ID_TOKEN_REQUEST_URL=https://example.invalid/x REPOSITORY=tenstorrent/.github \
  IN_GITHUB_TOKEN=contents-read IN_JOIN_TAILNET=false RUNNER_OS=Linux GITHUB_OUTPUT="$kernel_out" \
  bash "$here/../prepare.sh" >/dev/null 2>&1 || rc=$?
kernel_env=()
while IFS= read -r line; do kernel_env+=("$line"); done \
  < <(sed -n 's/^proxy-env=//p' "$kernel_out" \
    | jq -r 'to_entries[] | select(.key | ascii_downcase != "no_proxy") | "\(.key)=\(.value)"')
rm -f "$kernel_out"
for switch in NODE_USE_ENV_PROXY=1 NODE_OPTIONS=--use-env-proxy; do
  # Without proxy-env, the request goes to the proxy: the test sees the difference.
  plain="$(route_of "$switch")"
  # proxy-env replaces NODE_OPTIONS of the job; with the switch in NODE_OPTIONS,
  # prepare.sh keeps it in front of --require.
  step_env=("$switch")
  for line in "${kernel_env[@]+"${kernel_env[@]}"}"; do
    [ "$switch" != NODE_OPTIONS=--use-env-proxy ] || line="${line/#NODE_OPTIONS=/NODE_OPTIONS=--use-env-proxy }"
    step_env+=("$line")
  done
  kernel="$(route_of "${step_env[@]}")"
  if [ "$rc" -ne 0 ] || [ "$plain" != proxy ]; then
    echo "::error::kernel read step, $switch: the test setup did not work (prepare.sh exit $rc, route without proxy-env '$plain')"
    status=1
  elif [ "$kernel" != direct ]; then
    echo "::error::kernel read step, $switch: the Vault request went to '$kernel', expected direct (proxy-env without NO_PROXY: ${kernel_env[*]-none})"
    status=1
  else
    echo "OK: kernel read step, $switch: the Vault request goes directly to Vault"
  fi
done
# Direct mode needs no Node version: it loads and keeps the agent options
# without proxyEnv.
rc=0
out="$(env -i PATH="$PATH" VAULT_SECRETS_PROXY_URL=direct NODE_USE_ENV_PROXY=1 HTTPS_PROXY=http://127.0.0.1:9 \
  node --require="$preload" -e '
  const https = require("node:https");
  if ("proxyEnv" in https.globalAgent.options) throw new Error("proxyEnv is still set");
  console.log("ok");
' 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] || [ "$out" != ok ]; then
  echo "::error::direct mode of the preload: $out"
  status=1
else
  echo "OK: direct mode of the preload: no proxyEnv in the agent options"
fi

exit "$status"
