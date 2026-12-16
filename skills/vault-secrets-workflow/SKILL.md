---
name: vault-secrets-workflow
description: >-
  Build a NEW GitHub Actions workflow that needs a GitHub token with more
  access than GITHUB_TOKEN, or another secret, from OSPO Vault, with the
  shared action tenstorrent/.github/actions/vault-secrets. Use when a new
  workflow needs a cross-repo token, when a personal access token (PAT) must be
  replaced, when a workflow needs an API key from Vault. Triggers:
  "vault-secrets", "ephemeral GitHub token", "replace PAT", "cross-repo token
  in Actions", "secret from OSPO Vault", "GITHUB_TOKEN is not enough".
  To change an existing workflow, use RETROFIT.md instead.
---

# New workflow with vault-secrets

The action logs in to OSPO Vault with the job's OIDC token. It returns a
short-lived GitHub token and/or secrets. Read the
[action README](../../actions/vault-secrets/README.md) for inputs and outputs.
To change an existing workflow, read
[RETROFIT.md](../../actions/vault-secrets/RETROFIT.md).

## 1. Settle these questions first

Ask the developer. Do not guess.

1. Which repository holds the workflow?
2. Which branches or which environment run it?
3. Which events start it (push, schedule, manual, tag, pull request)?
4. Which repositories must the token reach? Which permissions on each
   (for example `contents: read`)?
5. Which other secrets does it need (API keys, passwords)?

## 2. Get the names from OSPO

OSPO sets up the Vault side. The developer asks in an OSPO ticket and gives the
answers from section 1. OSPO replies with:

- the role name
- the GitHub token key (for example `lib-read`)
- the secret paths and field names

Do not invent these names. Use placeholders (`<role-short-name>`, `<token-key>`,
`<secret-path>`, `<field>`) until the ticket gives the real values. Do not
change a name that OSPO gave.

## 3. Workflow template

```yaml
name: Example
on:
  push:
    branches: [main]
  workflow_dispatch:

permissions: {}

jobs:
  build:
    runs-on: ubuntu-latest
    timeout-minutes: 30
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - id: vault
        uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
        with:
          role: <role-short-name>
          github-token: <token-key>
          secrets: |
            <secret-path> <field> | API_KEY

      - name: Check out the other repository
        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          repository: <org>/<other-repo>
          token: ${{ steps.vault.outputs.token }}
          path: other
          persist-credentials: false

      - name: Use the secret       # a step of the workflow
        env:
          API_KEY: ${{ fromJSON(steps.vault.outputs.secrets).API_KEY }}
        run: ./my_script_name.py   # a script of the workflow; it reads API_KEY; the same form for a shell script or another language
```

The step `vault` only gets the values and puts them in its outputs. It does
not set an environment variable. Each later step that uses a token or a secret
must name the output itself: in `with:` for an action input (as the checkout
step above), or in its own `env:` section for a script. A step that does not
name the output does not get the value. Write one `env:` section for each such
step, and give a step only the values that it needs.
The form depends on what the step runs:

- A script file in any language (`run: ./my_script_name.py`,
  `run: ./my_script_name.sh`): `env:` on the step. The script reads the
  variable.
- Commands in the workflow file (inline `run:`): `env:` on the step, and the
  shell variable (`"$API_KEY"`) in the commands. Never the `${{ }}` expression
  in the commands.
- Another action (`uses:`): the input of that action in `with:`, for example
  `token:` of `actions/checkout` or `github-token:` of `actions/github-script`.
  Use `env:` only if the action reads an environment variable.

The README of the action has one sample for each case.

> [!NOTE]
> The action does not set environment variables for the job. This is
> intentional.
>
> - **Transparency:** the workflow file shows which step gets which token or
>   secret, and under which variable name.
> - **Security:** a value reaches only the steps that name it. Other steps of
>   the job, and the actions and tools that they run, do not get it.
>
> Do not put a value in job-level `env:` or in `$GITHUB_ENV`, and do not put
> `${{ steps.vault.outputs.* }}` in `run:` text.

Pin the action by its release tag. The current release is
`vault-secrets-v1.2.0`. Releases of this repository are immutable: a release
tag cannot be moved or deleted. Never pin a branch such as `@main`. The section
[Releases](../../actions/vault-secrets/README.md#releases) of the README gives
the details. A workflow that already pins the commit of a release still works
and does not need a change.
Remove `secrets:` if there is no other secret. Remove `github-token:` if there
is no token. Remove `role:` if OSPO gave the default role `<org>--<repo>` of
this repository. For a named workflow entry, the short name is enough, for
example `role: nightly`. A full role name also works.
If the grant has one role for each workflow file, named after the file (for
example role `<org>--<repo>--create-repo` for `create-repo.yml`), you can use
`role-from: workflow-file` (release 1.2) instead of `role:`. Then do not set
`role:`. The action uses the file that started the run. In a called reusable
workflow, this is the caller file, and the login works only if OSPO made the
grant of that role for the reusable workflow (not with `workflow_files`
alone). A login through a called reusable workflow is not proven yet. See the
action README.

```yaml
      - id: vault
        uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
        with:
          role-from: workflow-file
          github-token: <token-key>
```

`github-token` takes the key of the token in the grant, not a Vault path. The
action finds where Vault keeps it. A full name `<org>--<repo>--<key>` or a full
path with `/` also works, but do not write new workflows with them.
A key is the name of one token in the grant. Each key is a different token,
with its own target repositories and permissions. The grant has more than one
key when the tasks of the workflow need different access, for example one
token that reads and one token that changes settings. The keys come from OSPO:
the reply on the OSPO ticket lists them, and the grant file
`grants/repos/<org>/<repo>.yaml` in `github-vault-iac` has them in the section
`github_tokens:`. Do not invent a key. Use only the keys of the workflow entry
(role) of this workflow.
Since release 1.2, `github-token` takes more than one key, one on each line (at
most 10). Then output `token` is the token of the first key, and output
`tokens` has all of them: `${{ fromJSON(steps.vault.outputs.tokens)['<key>'] }}`.
Do not put a second token as a Vault path in `secrets`. Each entry of a list is
a key or a full name `<org>--<repo>--<key>` of this repository. A list does not
take Vault paths (values with `/`).
If one key fails, the action fails and gives no token.

```yaml
      - id: vault
        uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
        with:
          github-token: |
            <token-key-1>
            <token-key-2>
```

Each step that uses a token of the list gets it in its own `env:` section.
Give a step only the tokens that it needs:

```yaml
      - name: <first step>         # a step of the workflow; it gets one token
        env:
          TOKEN_1: ${{ fromJSON(steps.vault.outputs.tokens)['<token-key-1>'] }}
        run: ./my_script_name.py         # reads TOKEN_1

      - name: <second step>        # a step of the workflow; it gets the other token
        env:
          TOKEN_2: ${{ fromJSON(steps.vault.outputs.tokens)['<token-key-2>'] }}
        run: ./my_other_script_name.py   # reads TOKEN_2
```

Vault requests of the action do not use the proxy of the runner
(`https_proxy` and the other proxy variables). Do not add `no_proxy` for the
Vault host. The OIDC request to GitHub and the other steps of the job keep the
proxy settings of the runner.

## 4. Which events can log in

The role in the grant decides. The claims of the run must match it.

| Event | Login | Note |
|---|---|---|
| `push` to a named branch | Yes | The role binds to that branch. |
| `workflow_dispatch` from a named branch | Yes | Run it from the bound branch. |
| `schedule` | Yes | Runs on the default branch. |
| Tag push or release | Needs an environment | Add `environment:` to the job. |
| `pull_request` from the same repository | Needs an environment | Add `environment:`. |
| `pull_request` from a fork | No | A fork gets no OIDC token. |
| `pull_request_target` | Never | The action refuses it. |
| Publish or deploy job | Protected environment | Set required reviewers on the environment. |

## 5. Rules

1. Keep `permissions: id-token: write` at job level. List the other
   permissions the job needs.
2. Pin the action by its release tag (`@vault-secrets-vX.Y.Z`), not a branch.
3. Put values in step-level `env:` only. Never put
   `${{ steps.<id>.outputs.* }}` in `run:` text.
4. Never print a value.
5. Do not add `continue-on-error`, except for a login that is optional by
   design. Then use `fromJSON(steps.<id>.outputs.secrets || '{}').<NAME>`.
6. Use `persist-credentials: false` on checkout steps. Do not leave the token in
   `.git/config`.
7. Call the action just before the step that needs the values. The GitHub
   token stays valid at most 1 hour (GitHub limit). Vault normally revokes it
   after 15 minutes, when the Vault login ends. The action itself does not
   revoke the token.
8. A job can call the action two times. Give each call its own `id`. The second
   call does not join the tailnet again.
9. Do not set `join-tailnet`, `network-mode`, `proxy-port` or the Tailscale
   inputs unless OSPO or the runner owner asks. `network-mode: userspace`
   (release 1.2) is only for Linux runner pods without TUN or NET_ADMIN. It
   needs Node 24.5 or newer on the runner. Not proven: userspace mode on
   Exabox or CIv2 runner pods, and a run on a CIv2 runner with the real proxy
   of that cluster. Test on the target runner first.
10. The action stops a Vault step that does not answer within 120 seconds
    (`vault-timeout-seconds`) and fails. Run the job again. The limit needs
    `pgrep` on the runner. GitHub-hosted Linux runners have it. Without `pgrep`,
    the action writes a warning and the Vault step has no limit. For such a
    runner, also set `timeout-minutes` on the job.
11. Do not set `vault-url`. Only OSPO Vault URLs are allowed.
12. The output `failed-step` names the step that failed. Use it with
    `continue-on-error: true` for an optional login.

## 6. Common failures

The README lists every message in
[Failures](../../actions/vault-secrets/README.md#failures). The usual ones:

| Message | Cause | See README |
|---|---|---|
| `job needs permissions: id-token: write` | No `id-token: write`, or a fork pull request. | Failures |
| `refused on pull_request_target` | Wrong event. | Failures |
| `Vault has no role ...` | Wrong role, or the grant is not applied. | Failures |
| `This repository has no default Vault role` | `role` is empty, and the grant has no default role. | Failures |
| `input role '...' is not a role of <repo>` | `role` names a role of another repository. | Failures |
| `This run does not match role ...` | Wrong branch, environment, workflow file or event. | Failures |
| `input role-from ...` | `role-from` has a wrong value, `role` is also set, or the workflow file name does not give a valid role name. | Failures |
| `input github-token '...' is not a token of <repo>` | `github-token` names a token of another repository. | Failures |
| `Role ... has no grant for GitHub token set ...` | Wrong token key, no grant for it, or the grant is not applied. | Failures |
| `permission denied` on a token or `kv` path | Wrong name or path, or no access. | Failures |
| `Vault ... is not reachable` | Runner not on the tailnet. | Failures |
| `Vault did not answer within N seconds` | The Vault step took longer than the time limit. | Failures |
| `the action could not reach Vault ... in 3 tries` | Network problem. Vault did not get the request. Run the job again. | Failures |
| `input github-token has the token ... more than one time` / `entry N of input github-token is a Vault path` | Wrong token list. | Failures |
| `input vault-url is not an OSPO Vault URL` | `vault-url` is set. Remove it. | Failures |

For a role, claim or permission error, ask OSPO in the ticket. Do not change
names to try other values.

## 7. Final checklist

- [ ] Questions in section 1 answered
- [ ] OSPO ticket gave the role, token name and secret paths
- [ ] No placeholder left in the workflow
- [ ] Action pinned by its release tag, not a branch
- [ ] `id-token: write` and the other permissions set at job level
- [ ] Values only in step-level `env:`
- [ ] No value printed
- [ ] `actionlint` passes
- [ ] First run is on a ref and event the role allows
- [ ] Log checked: no value visible
