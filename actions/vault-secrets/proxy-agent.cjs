'use strict';

// Loaded with --require only into the "Read from Vault" step. Got (the HTTP
// library of the pinned hashicorp/vault-action) uses Node's global agents.
// vault-action has no proxy input. Since release 1.1 the step uses method
// token and makes no GitHub OIDC request, so every request of this step goes
// to Vault.
//
// VAULT_SECRETS_PROXY_URL=direct (network-mode kernel, release 1.2): the
// global agents get no proxy, also when NODE_USE_ENV_PROXY or --use-env-proxy
// is set and the environment has HTTPS_PROXY. A NO_PROXY in the step env is
// not enough: the runner does not change a variable of the job env that has
// the same name in another case (no_proxy next to NO_PROXY).
//
// Else (network-mode userspace): the global agents get the Tailscale loopback
// proxy. An inherited NO_PROXY cannot bypass the proxy: the agents read only
// proxyEnv below.
const http = require('node:http');
const https = require('node:https');
const proxy = process.env.VAULT_SECRETS_PROXY_URL;
if (proxy === 'direct') {
  // Copy the options of Node's own global agents without proxyEnv. A Node
  // older than 24.5 has no proxyEnv: the agents are then the same as before.
  const direct = (Agent, agent) => {
    const { proxyEnv: _proxyEnv, ...options } = agent.options;
    return new Agent(options);
  };
  http.globalAgent = direct(http.Agent, http.globalAgent);
  https.globalAgent = direct(https.Agent, https.globalAgent);
} else {
  const [major, minor] = process.versions.node.split('.').map(Number);
  if (major < 24 || (major === 24 && minor < 5)) {
    throw new Error('vault-secrets userspace mode requires Node 24.5 or newer in the Actions runner');
  }
  // The same rule as prepare.sh, login.sh and read-token.sh: loopback, port 1 to 65535.
  const port = /^http:\/\/127\.0\.0\.1:([1-9]\d{0,4})$/.exec(proxy || '');
  if (!port || Number(port[1]) > 65535) {
    throw new Error('vault-secrets userspace proxy setting is missing or invalid');
  }
  // Copy the options of Node's own global agents and add only the proxy. The
  // preload sets no timeout of its own: the agents keep the same options as in
  // network-mode kernel, and the action's watchdog (vault-timeout-seconds)
  // stays the time limit of the step.
  const proxyEnv = { http_proxy: proxy, https_proxy: proxy, no_proxy: '', NO_PROXY: '' };
  http.globalAgent = new http.Agent({ ...http.globalAgent.options, proxyEnv });
  https.globalAgent = new https.Agent({ ...https.globalAgent.options, proxyEnv });
}
