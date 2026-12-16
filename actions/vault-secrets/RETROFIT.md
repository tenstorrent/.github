# Retrofit a workflow to vault-secrets

This document is for a coding agent. It tells you how to change an existing
workflow from the copied steps (Tailscale join, Vault wait, `hashicorp/vault-action`)
to the `vault-secrets` action. Read [README.md](README.md) for the action itself.

A retrofit changes how the workflow gets its values. It does not change which
values it gets.

## 1. Find the candidates

Run these commands in the repository root:

```bash
grep -rn "hashicorp/vault-action" .github/
grep -rn "tailscale/github-action" .github/
grep -rn "VAULT_URL" .github/
```

Each file that matches is a candidate. Open each one and read the full job.
Stop and go to section 4 if the job is on the list there.

## 2. Map old to new

The current release is `vault-secrets-v1.2.0`. Pin its release tag:
`@vault-secrets-v1.2.0`. The section [Releases](README.md#releases) of the
README tells why this is safe. A workflow that already uses
`@vault-secrets-v1.1.0` needs no other change for 1.2.0. See
[Upgrade from 1.1](README.md#upgrade-from-11).

| Old | New |
|---|---|
| Step `Join tailnet` (`tailscale/github-action`) | Removed. The action joins when needed. |
| Step `Wait for Vault` (curl loop) | Removed. The action waits. |
| Step with `hashicorp/vault-action` | One step with `uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0`. |
| `role: <org>--<repo>` (the default role) | Remove `role`. The action uses the default role of the repository that runs the workflow. `role: <org>--<repo>` still works. |
| `role: <org>--<repo>--<name>` | `role: <name>` (the short name). The full name still works. Do not change the role itself. |
| `url`, `method`, `path`, `jwtGithubAudience` | Removed. The action sets them. |
| `exportEnv: false`, `exportToken: false`, `outputToken: false` | Removed. The action always sets these values. |
| No `exportEnv`, or `exportEnv: true` | Removed, but do step 2a first. vault-action exports by default; the action does not. |
| Any other `hashicorp/vault-action` input | Stop. See section 4. |
| `github/token/<org>--<repo>--<key> token \| GH_TOKEN` | `github-token: <key>` (the part after `<org>--<repo>--`). Read it with `steps.<id>.outputs.token`. The full name and the full path still work, but use the key. |
| Other lines in `secrets` | Same lines in the `secrets:` input. Read them with `fromJSON(steps.<id>.outputs.secrets).<NAME>`. |
| Token on another mount, for example `github-members/token/<org>--<repo>--<key> token \| NAME` | `github-token: <key>`. The action finds the mount. |
| Two or more token lines `<engine>/token/<org>--<repo>--<key> token \| NAME` of this repository | `github-token:` with one key on each line (at most 10). The action finds the mount of each key. Read each token with `fromJSON(steps.<id>.outputs.tokens)['<key>']`. You can also keep the lines in `secrets:`. |
| `role: <org>--<repo>--<stem>`, where `<stem>` is the file name of this workflow without `.yml` or `.yaml` | You can use `role-from: workflow-file` and remove `role`. Do this only when the grant has one role for each workflow file. Keep `role` when you are not sure, and for a job in a called reusable workflow (the role then comes from the caller file). |
| `no_proxy` or `NO_PROXY` with the Vault host on the Vault step | Remove it. Since 1.2.0, Vault requests ignore the proxy of the runner. |
| `steps.<id>.outputs.<NAME>` | `fromJSON(steps.<id>.outputs.secrets).<NAME>`. Use `steps.<id>.outputs.token` for the `github-token` value, and `fromJSON(steps.<id>.outputs.tokens)['<key>']` for a list. |

Keep the `;` at the end of each `secrets` line except the last. A `;` after the last line is optional.
vault-action splits entries on `;`, not on lines. Without the `;`, two lines
become one bad entry and the step fails.

### 2a. Values in the job environment

vault-action has `exportEnv: true` as its default. The action always sets
`exportEnv: false`. If the old step has no `exportEnv`, or has
`exportEnv: true`, later steps can read each value as a shell variable
(`$NAME`) or as `${{ env.NAME }}`. After the retrofit these values are empty,
and the step does not always fail.

Do these steps before you remove the old step:

1. For each entry in `secrets`, write down two names. They can be different.
   - The output key. With `| NAME`, it is `NAME`. Without `| NAME`, it is
     made from the selector: each `.` becomes `__`, and each `-` and each
     other character that is not a letter, a digit or `_` is removed. The
     case does not change. Example: `api_key`.
   - The exported name, which is the environment variable. With `| NAME`,
     it is `NAME`. Without `| NAME`, it is the output key in upper case.
     Example: `API_KEY`.
2. In each later step of the same job, find each use of an exported name:
   `$API_KEY`, `${API_KEY}`, `${{ env.API_KEY }}`, and use by a script or a
   tool that reads the environment. Read the scripts that the steps call.
3. For each step that uses an exported name, add it to the step-level `env:`
   of that step. The left side is the exported name. The right side reads
   the output key:
   `API_KEY: ${{ fromJSON(steps.<id>.outputs.secrets).api_key }}`, or
   `NAME: ${{ steps.<id>.outputs.token }}` for the `github-token` value.
4. If you cannot find all uses (for example, a tool reads an unknown
   variable), stop and ask a human.

### Before

```yaml
steps:
  - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

  - name: Join tailnet
    uses: tailscale/github-action@064b10558093f38325e838ddea35486bdc6b1d5c # v4.4.0
    with:
      oauth-client-id: ${{ vars.TS_VAULT_OSPO_CLIENT_ID }}
      audience: ${{ vars.TS_VAULT_OSPO_AUDIENCE }}
      tags: tag:tt-gha-vault-ospo

  - name: Wait for Vault
    run: |
      for attempt in 1 2 3 4 5 6; do
        curl -fsS --max-time 5 "${VAULT_URL}/v1/sys/health?standbyok=true&uninitcode=204&sealedcode=204" >/dev/null && exit 0
        sleep 2
      done
      echo "Vault ${VAULT_URL} did not become reachable" >&2
      exit 1

  - name: Get secrets
    id: vault
    uses: hashicorp/vault-action@892a26828f195e65540a40b4768ae4571f51ebfc # v4.0.0
    with:
      url: ${{ env.VAULT_URL }}
      method: jwt
      path: jwt-github
      role: example-org--example-app
      jwtGithubAudience: ${{ env.VAULT_URL }}
      exportEnv: false
      secrets: |
        github/token/example-org--example-app--lib-read token | GH_TOKEN ;
        kv/data/example-org/example-app/upload api_key | UPLOAD_API_KEY

  - name: Upload
    env:
      GH_TOKEN: ${{ steps.vault.outputs.GH_TOKEN }}
      UPLOAD_API_KEY: ${{ steps.vault.outputs.UPLOAD_API_KEY }}
    run: ./my_script_name.py
```

### After

The change has two parts.

Part 1. One step with the action replaces the three old steps (join, wait,
`hashicorp/vault-action`). This step only gets the values and puts them in its
outputs. It does not set an environment variable:

```yaml
steps:
  - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

  - name: Get secrets
    id: vault
    uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
    with:
      github-token: lib-read
      secrets: |
        kv/data/example-org/example-app/upload api_key | UPLOAD_API_KEY
```

Part 2. Each step that uses a token or a secret keeps its own `env:` section.
Change only the right side of each line to the new output. Keep the variable
names, so the script of the step does not change. A step without this `env:`
section does not get the value:

```yaml
  - name: Upload               # the step of the workflow, as before
    env:
      GH_TOKEN: ${{ steps.vault.outputs.token }}
      UPLOAD_API_KEY: ${{ fromJSON(steps.vault.outputs.secrets).UPLOAD_API_KEY }}
    run: ./my_script_name.py   # the script of the workflow, not changed; the same form for a shell script or another language
```

> [!NOTE]
> The action does not set environment variables for the job. This is
> intentional.
>
> - **Transparency:** the workflow file shows which step gets which token or
>   secret, and under which variable name.
> - **Security:** a value reaches only the steps that name it. Other steps of
>   the job, and the actions and tools that they run, do not get it.
>
> If the old workflow used `exportEnv: true` or job-level `env:` for a value,
> do not keep that. Add an `env:` section to each step that reads the value.

A step that gives the value to another action in `with:` (for example
`token:` of `actions/checkout`) changes in the same way: only the expression
changes. The README has one sample for each case (script file, inline
commands, another action) in [Usage](README.md#usage).

The old role `example-org--example-app` is the default role of the
repository, so the new step has no `role`.

### Tokens on another mount

A key is the name of one token in the Vault grant of the repository. Each key
is a different token, with its own target repositories and permissions. A
workflow has more than one key when its tasks need different access, for
example one token that reads and one token that changes settings. Keep the
keys that the old workflow reads: do not add or remove one. The section
[More than one GitHub token](README.md#more-than-one-github-token-release-12)
of the README tells how to find the keys of a repository.

Use `github-token` with the keys: the action finds the mount of each key. Since
1.2.0, `github-token` takes more than one key, one on each line (at most 10).
Each entry of a list is a key or a full token name `<org>--<repo>--<key>` of
this repository. A list does not take Vault paths. If one read fails, the action fails
and gives no token.

```yaml
steps:
  - id: vault
    uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
    with:
      role: nightly
      github-token: |
        read-a
        read-b
```

The action step puts all tokens in output `tokens`. Each step that uses a
token must have its own `env:` section. Give a step only the tokens that it
needs:

```yaml
  - name: Read repository A    # a step of the workflow; it gets one token
    env:
      TOKEN_A: ${{ fromJSON(steps.vault.outputs.tokens)['read-a'] }}
    run: ./my_script_name.py         # a script of the workflow; it reads TOKEN_A

  - name: Read repository B    # a step of the workflow; it gets the other token
    env:
      TOKEN_B: ${{ fromJSON(steps.vault.outputs.tokens)['read-b'] }}
    run: ./my_other_script_name.py   # a script of the workflow; it reads TOKEN_B
```

> [!NOTE]
> The action does not set environment variables for the tokens of a list. You
> give each token to a step in the `env:` section of that step. The workflow
> file then shows where each token goes, and a token reaches only the step
> that needs it.

The old form with full paths in `secrets` still works. A token path with `/`
is a full path. The action does not add `github/token/`.

### Role from the workflow file name

Since 1.2.0, `role-from: workflow-file` makes the role
`<org>--<repo>--<stem>` from the file name of the workflow that started the
run. Use it only when the old `role` is exactly that name. Then remove `role`:

```yaml
  - id: vault
    uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
    with:
      role-from: workflow-file
      github-token: <token-key>
```

In a called reusable workflow, the role comes from the caller file, not from
the called file. Not proven: a login through a called reusable workflow. Keep
`role` there and ask OSPO.

## 3. Rules

1. Keep `permissions: id-token: write` at job level. List the other
   permissions the job needs. A job-level `permissions` block replaces the
   workflow-level block.
2. Pin the action by its release tag, for example `@vault-secrets-v1.2.0`.
   Releases of this repository are immutable: a release tag cannot be moved or
   deleted. Do not pin a branch such as `@main`. A workflow that already pins
   the commit of a release still works and does not need a change.
3. Put values in step-level `env:` only. Do not put
   `${{ steps.<id>.outputs.* }}` in `run:` text. Do not use job-level or
   workflow-level `env:` for values.
4. Do not add `continue-on-error`. Add it only for a login that is optional by
   design. Then guard `fromJSON` against an empty output:

   ```yaml
   env:
     OPTIONAL: ${{ fromJSON(steps.vault_opt.outputs.secrets || '{}').OPTIONAL_VALUE }}
   ```

   A skipped step has an empty `secrets` output. `fromJSON('')` fails. The
   guard gives an empty value instead.
5. A job that is already on the tailnet needs nothing extra. The default
   `join-tailnet: auto` does not join a second time.
6. A second login in one job: give each call its own `id`. Use the role of the
   second login. Example:

   ```yaml
   steps:
     - id: vault
       uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
       with:
         github-token: lib-read

     - id: vault_deploy
       uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
       with:
         role: deploy
         secrets: |
           kv/data/_roles/example-org--example-app--deploy/api key | API_KEY
   ```

7. The GitHub token stays valid at most 1 hour (GitHub limit). Vault normally
   revokes it after 15 minutes, when the Vault login ends. The action itself
   does not revoke the token. Put the action directly before the first step
   that needs a value. For a longer job, call it again later.
8. Remove the job-level or workflow-level `VAULT_URL` when nothing else uses it.
   Search the file first: `grep -n VAULT_URL <file>`.
9. Do not change the role name, the token names, or the secret paths. OSPO sets
   them in the grant (see the OSPO ticket). If a name looks wrong, ask OSPO.
   These changes of form are not a change of name:
   - `github-token` takes the token key, the part of the token name after
     `<org>--<repo>--`.
   - You may remove `role` for the default role `<org>--<repo>`, or write a
     named role as its short name (the part after `<org>--<repo>--`). Keep
     the full role name when you are not sure.
   - You may replace `role` with `role-from: workflow-file` when the role is
     `<org>--<repo>--<file name of this workflow without .yml or .yaml>`.
   - You may move two or more token lines of this repository from `secrets`
     to a list of keys in `github-token`.
10. Never print a value. Do not use `echo`, `set -x`, or debug output on a
    value. Print lengths or key names only.

## 4. Do not convert: ask a human

Stop. Do not change the workflow. Tell the human why, and ask OSPO.

- The workflow uses `pull_request_target`. The action refuses it, and Vault
  never accepts it.
- The workflow runs on fork pull requests. Fork pull requests get no OIDC
  token.
- The job runs on a self-hosted runner. The runner may already have its own
  network path to Vault. Ask the runner owner which connection to use: the
  default `network-mode: kernel` for a runner with a route, or
  `network-mode: userspace` (release 1.2 and later) for a Linux pod without
  TUN or NET_ADMIN. `join-tailnet: false` uses a route or proxy that the runner
  already has; `auto` uses an active connection or joins. For userspace, the
  runner must run actions with Node 24.5 or newer. When the action does not
  join (`join-tailnet: false`, or `auto` on a runner already on the tailnet),
  `proxy-port` must match a Tailscale HTTP proxy that already runs, else the
  action stops at once; when the action joins, it starts the proxy on
  `proxy-port` itself. Read the README section "Linux runner pods without TUN" before you
  replace inline userspace or curl blocks. Not proven: userspace mode on
  Exabox or CIv2 runner pods, and a run on a CIv2 runner with the real proxy of
  that cluster. Test on the target runner first.
- The Vault step is in a called reusable workflow. Not proven: a login through
  a called reusable workflow. The grant needs a special form for it.
- The job sets its own tailnet tags (for example, it joins with a different
  tag for other access). A second join can break the first.
- The old `hashicorp/vault-action` step uses an input that the action does not
  support. The action supports only `role` and `secrets` from vault-action,
  and sets `url`, `method`, `path`, `jwtGithubAudience`, `exportEnv`,
  `exportToken` and `outputToken` itself. Examples of inputs to stop on:
  `ignoreNotFound`, `outputToken: true`, `exportToken: true`, `namespace`,
  `extraHeaders`, `tlsSkipVerify`, `caCertificate`, `clientCertificate`,
  `clientKey`, `secretEncodingType`, `pki`, `jwtTtl`, `jwtPrivateKey`,
  `jwtKeyPassword`, and other login methods (`method` other than `jwt`, or
  `token`, `roleId`, `secretId`, `githubToken`, `kubernetesTokenPath`,
  `username`, `password`, `authPayload`).

## 5. Check the result

Complete each item before you open the pull request.

- [ ] Run `actionlint` on each changed file. It must report no error.
- [ ] Search for old references. Run
      `grep -n "steps\.<id>\.outputs\." <file>` for each Vault step `id`.
      Each result must be `outputs.token`, `outputs.tokens` or `outputs.secrets`.
- [ ] If the old step exported values (section 2a): search for each
      exported name (not the output key), for example
      `grep -n "API_KEY" <file>`. Each use must read the value from
      step-level `env:`.
- [ ] Search for the removed steps: `grep -n "tailscale/github-action\|hashicorp/vault-action\|VAULT_URL" <file>`.
      The result must be empty, unless a step is out of scope (section 4).
- [ ] Run the workflow on a ref that the Vault role allows (branch,
      environment, event). A run on another ref fails with a claim error. That
      is correct.
- [ ] Compare with the last good run: the same steps pass, the same files are
      written, the same calls succeed.
- [ ] Check the log. No value is visible.

Use this checklist in the pull request description:

```markdown
## vault-secrets retrofit

- [ ] Copied Tailscale, wait and `vault-action` steps replaced by one `vault-secrets` step
- [ ] Action pinned by its release tag (`@vault-secrets-vX.Y.Z`), not a branch
- [ ] `permissions: id-token: write` kept at job level; other permissions listed
- [ ] Role, token names and secret paths unchanged
- [ ] Values only in step-level `env:`
- [ ] Each use of a value that `exportEnv` put in the job environment is now mapped in step-level `env:`
- [ ] No leftover `steps.<id>.outputs.<NAME>` references
- [ ] Job-level `VAULT_URL` removed when unused
- [ ] Job has `timeout-minutes` (for example 30)
- [ ] `actionlint` passes
- [ ] Run on the permitted ref passes and behaves as before
- [ ] No value in the log
```
