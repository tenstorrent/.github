# vault-secrets

Gets an ephemeral GitHub token and secrets from OSPO Vault in one step.

The action does these steps:

1. It checks the job and the inputs.
2. It joins the tailnet, if the runner is not on it yet.
3. It waits until Vault answers.
4. It logs in to Vault with the job's GitHub OIDC token.
5. It reads the values.

The Vault grant for your repository must exist first. OSPO keeps the grants in
`github-vault-iac` (`grants/repos/<org>/<repo>.yaml`).

To change an existing workflow, read [RETROFIT.md](RETROFIT.md). To build a new
one, use the skill [vault-secrets-workflow](../../skills/vault-secrets-workflow/SKILL.md).

## Usage

The job needs this permission:

```yaml
    permissions:
      id-token: write
```

Pin the action to its release tag. The current release is
`vault-secrets-v1.2.0`. The section [Releases](#releases) tells why this is
safe. Never pin a branch name such as `@main`.

### 1. Get the values

Add the action as one step. Give the step an `id`, so that later steps can
name its outputs:

```yaml
      - id: vault
        uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
        with:
          github-token: lib-read
          secrets: |
            kv/data/tenstorrent/example-app/upload api_key | UPLOAD_API_KEY
```

This step only gets the values. It puts them in its outputs. It does not set
an environment variable, and no other step gets a value from it automatically.

### 2. Give the values to each step that needs them

Each step that uses a token or a secret must have its own `env:` section. In
that section, you choose a variable name and set it to an output of the action
step. The step then reads the value from that variable. A step without this
`env:` section does not get the value.

```yaml
      - name: Upload the package   # your own step
        env:
          GH_TOKEN: ${{ steps.vault.outputs.token }}
          UPLOAD_API_KEY: ${{ fromJSON(steps.vault.outputs.secrets).UPLOAD_API_KEY }}
        run: ./my_script_name.py  # your own script; the same form for a shell script or another language
```

`./my_script_name.py` is an example name for your own script. The action does
not supply it. The script reads the values from the variables `GH_TOKEN` and
`UPLOAD_API_KEY`. The form is the same for a shell script or a script in
another language, for example `run: ./my_script_name.sh`. If a second step
needs a value, add an `env:` section to that step too.

How you give the value depends on what the step runs. There are three cases.

**Case A: a script file, in any language.** This is the sample above. The
`env:` section is the same for all languages. Only the way the script reads
the variable is different:

```yaml
      - name: Run a Python script
        env:
          GH_TOKEN: ${{ steps.vault.outputs.token }}
        run: ./my_script_name.py   # in the script: os.environ["GH_TOKEN"]

      - name: Run a shell script
        env:
          GH_TOKEN: ${{ steps.vault.outputs.token }}
        run: ./my_script_name.sh   # in the script: "$GH_TOKEN"

      - name: Run a Node script
        env:
          GH_TOKEN: ${{ steps.vault.outputs.token }}
        run: node my_script_name.js   # in the script: process.env.GH_TOKEN
```

**Case B: commands written in the workflow file (inline `run:`).** The `env:`
section is the same. In the commands, use the shell variable (`$GH_TOKEN`).
Do not write the `${{ }}` expression in the commands:

```yaml
      - name: Call the GitHub API
        env:
          GH_TOKEN: ${{ steps.vault.outputs.token }}
        run: |
          gh api repos/tenstorrent/example-lib --jq .full_name   # gh reads GH_TOKEN itself
          curl -sS -H "Authorization: Bearer $GH_TOKEN" https://api.github.com/repos/tenstorrent/example-lib
```

**Case C: another action (`uses:`).** Most actions take the token as an input.
Then the value goes in `with:`, not in `env:`. The documentation of each
action gives the name of the input:

```yaml
      - name: Check out the other repository
        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          repository: tenstorrent/example-lib
          path: example-lib
          token: ${{ steps.vault.outputs.token }}
          persist-credentials: false

      - name: Run a script with actions/github-script
        uses: actions/github-script@<commit SHA> # pin a release commit
        env:
          UPLOAD_API_KEY: ${{ fromJSON(steps.vault.outputs.secrets).UPLOAD_API_KEY }}
        with:
          github-token: ${{ steps.vault.outputs.token }}   # the token is an input
          script: |
            const key = process.env.UPLOAD_API_KEY   // other values come from env:
            const repo = await github.rest.repos.get({ owner: 'tenstorrent', repo: 'example-lib' })
```

Some actions read an environment variable and have no input for the token.
For such an action, use `env:` on the step, as in case A.

> [!NOTE]
> The action does not set environment variables for the job. This is
> intentional.
>
> - **Transparency:** the workflow file shows which step gets which token or
>   secret, and under which variable name. A reviewer does not have to read the
>   code of the action to find this.
> - **Security:** a value reaches only the steps that name it. Other steps of
>   the job, and the actions and tools that they run, do not get it. A variable
>   for the full job would give each token to all later steps.
>
> For the same reason, do not put values in job-level `env:`, and do not put
> `${{ steps.vault.outputs.* }}` in `run:` text. Text in `run:` becomes part
> of the script before the shell starts, so a value there can change the
> command.

The example in step 1 has no `role`, so the action uses the default role of the
repository (`tenstorrent--example-app`). For a named workflow entry, set its
short name, for example `role: nightly`.

`github-token: lib-read` is the key of the token in the grant. The action
reads token set `tenstorrent--example-app--lib-read`. The full name and a full
Vault path also still work. See [Inputs](#inputs).

### More than one GitHub token (release 1.2)

**What a key is.** A key is the name of one token in the Vault grant of your
repository, for example `lib-read`. Each key is a different token. The grant
sets, for each key, which repositories the token can reach and which
permissions it has. The token from one key cannot do what the grant gives to
another key.

**Why a workflow has more than one key.** OSPO gives each token the smallest
access that does its task. If the tasks of a workflow need different access,
the grant has one key for each. Typical cases:

- Different permissions: one key reads repositories (`lib-read`), another key
  changes repository settings (`repo-admin`). Most steps get only the read
  token.
- Different target repositories: one key for repository A, another key for
  repository B.
- Different kinds of access: for example one key for repository contents and
  one key for organization members.

If all steps need the same access, the grant has one key, and you do not need
a list.

**How you know your keys.** You do not choose the keys. OSPO sets them up and
gives you the names:

- The reply on your OSPO ticket lists each token name (the key) and what it is
  for.
- The grant file of your repository in `github-vault-iac`
  (`grants/repos/<org>/<repo>.yaml`) has the same data. The section
  `github_tokens:` lists each key with a description, its repositories and
  its permissions. Each workflow entry lists the keys that it can read.

A workflow can read only the keys of its own workflow entry (its role). If a
step needs access that no key gives, ask OSPO on a ticket. Do not use a token
with more access in its place.

Since release 1.2, `github-token` takes more than one key. Before 1.2, a
workflow called the action one time for each token, or put the other tokens as
Vault paths in `secrets`. Put one key on each line (commas or blanks between
the keys also work):

```yaml
      - id: vault
        uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
        with:
          github-token: |
            lib-read
            repo-admin
```

The action step puts all tokens in output `tokens`. As with one token, each
step that uses a token must have its own `env:` section. Give a step only the
tokens that it needs:

```yaml
      - name: Read the library     # your own step; it gets one token
        env:
          GH_TOKEN: ${{ fromJSON(steps.vault.outputs.tokens)['lib-read'] }}
        run: ./my_script_name.py  # your own script; the same form for a shell script or another language

      - name: Change the settings  # your own step; it gets the other token
        env:
          ADMIN_TOKEN: ${{ fromJSON(steps.vault.outputs.tokens)['repo-admin'] }}
        run: ./my_other_script_name.py  # your own script; the same form for a shell script or another language
```

The script names are examples for your own scripts. The action does not
supply them. The first script reads `GH_TOKEN`, the second reads
`ADMIN_TOKEN`.

> [!NOTE]
> The action does not set environment variables for the tokens of a list. You
> give each token to a step in the `env:` section of that step, for the reasons
> in [Usage](#usage): the workflow file shows where each token goes, and a
> token with more access (here `repo-admin`) reaches only the step that needs
> it.

The workflow names the keys only. It does not name a Vault engine or a Vault
path. The rules for a list (two or more entries):

- Each entry is a key or a full token name `<org>--<repo>--<key>` of this
  repository. A Vault path with `/` is refused in a list: put a path in
  `secrets`.
- Each key one time. A key and its full name count as the same key.
- At most 10 entries.
- A token name of another repository is refused before any request to Vault.
- The action reads the token sets one after the other, in the order of the
  list. Each read follows the same rules as one key (see
  [Security notes](#security-notes)).
- All or nothing: if one read fails, the action fails and gives no token.
  `token` is empty and `tokens` is `{}`. The message names the token set that
  failed.
- Output `token` is the token of the first entry. Output `tokens` has all of
  them, under the short key (also for an entry that is a full name).

One entry works as in release 1.1. Output `tokens` then has that one key.

## Releases

Each release has a tag with the action name as prefix: `vault-secrets-vX.Y.Z`. The repository holds several actions, so the prefix is needed. There is no moving major tag such as `v1`.

Pin the release tag. Do not pin a branch name such as `@main`: a branch
moves.

```yaml
uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
```

Pinning the tag is safe because releases of this repository are immutable. A
release tag cannot be moved or deleted, so the tag always names the same code.

Use the tag of the action that you call. A tag of another action in this
repository (for example `hf-oidc-token-vX.Y.Z`) is not a release of this
action.

Existing workflows that pin the commit of a release, for example
`@8909e7247ace56b203bb0db68cc9dc8fd095c6bc # vault-secrets-v1.1.0`, still
work. They do not need a change. Use the tag form in new workflows, and when
you next change a workflow.

Current release: [`vault-secrets-v1.2.0`](https://github.com/tenstorrent/.github/releases/tag/vault-secrets-v1.2.0). New releases are listed on the [Releases page](https://github.com/tenstorrent/.github/releases).
To see the commit of a release, run
`gh api repos/tenstorrent/.github/commits/vault-secrets-v1.2.0 --jq .sha`.
This gives the commit also when the tag is an annotated tag.

| Release | Commit |
|---|---|
| `vault-secrets-v1.2.0` | `8f2f581a6813d822db3441fe22292b38fc5362bd` |
| `vault-secrets-v1.1.0` | `8909e7247ace56b203bb0db68cc9dc8fd095c6bc` |
| `vault-secrets-v1.0.0` | `a697f1bb22ad8b488b0ac63f9a261e462179fe13` |

### What is new in 1.2

- New input `role-from`. With `role-from: workflow-file`, the role is
  `<org>--<repo>--<file name of the workflow, without .yml or .yaml>`, in
  lower case. The file is the workflow that started the run. In a called
  reusable workflow, this is the file of the caller. Do not set `role`
  together with `role-from: workflow-file`; the action refuses that. The
  default `role-from: input` does the same as 1.1. See
  [Role from the workflow file name](#role-from-the-workflow-file-name-release-12).
- `github-token` takes up to 10 token keys, separated by new lines, commas or
  blanks. The action logs in one time and reads all tokens. Output `token` has
  the token of the first entry. New output `tokens` is a JSON object with one
  entry for each key. In a list, a Vault path with `/` is not allowed. If one
  read fails, the action fails and gives no token. See
  [More than one GitHub token](#more-than-one-github-token-release-12).
- New inputs `network-mode` and `proxy-port`. `network-mode: userspace` is for
  Linux runner pods without `/dev/net/tun` or `NET_ADMIN`. Tailscale then runs
  in userspace mode, and all Vault requests go through its proxy on
  `127.0.0.1:<proxy-port>` (default 1055). It needs Node 24.5 or newer on the
  runner. The default `network-mode: kernel` does the same as 1.1. See
  [Linux runner pods without TUN](#linux-runner-pods-without-tun-release-12).
- Vault requests ignore the proxy of the runner environment (`http_proxy`,
  `https_proxy`, `all_proxy`), in both network modes. In 1.1 they went to that
  proxy and could fail at "Wait for Vault" (for example HTTP 403). The GitHub
  OIDC request and the other steps of the job keep the proxy settings of the
  runner. See [Proxy settings of the runner](#proxy-settings-of-the-runner-release-12).
- The Vault login and the token read get a new try when the request did not
  leave the runner (for example a name lookup failure or a refused
  connection): up to 3 tries, 2 seconds apart. A request that was sent is not
  sent again. See [Time limit](#time-limit).
- New error messages for a login or token read that did not reach Vault, for a
  connection that broke after the action sent the request, and for answers in
  a form that the action does not expect. See [Failures](#failures).
- Stricter checks. The action checks the form of the GitHub OIDC token and of
  the Vault token before it uses them. It accepts exactly one JSON document as
  a Vault answer. It escapes names and values that it writes to the log or to
  error annotations. It masks each token before the token goes to an output.
- No input or output was removed. The values of `failed-step` did not change.
  The default role, short role names, short token keys, a full Vault path as a
  single `github-token`, the check for empty values and the allowed
  `vault-url` values did not change.

### Upgrade from 1.1

No change is required. Change the pin to `@vault-secrets-v1.2.0`. A workflow
that keeps the commit form changes the pin to the commit of
`vault-secrets-v1.2.0` (see the table above) and the comment to
`# vault-secrets-v1.2.0`.

All of these are optional:

- Use `role-from: workflow-file` when the grant has one role for each
  workflow file. Then remove `role`.
- Put more than one key in `github-token` in place of two calls of the action,
  or in place of token lines in `secrets`. Read the tokens from output
  `tokens`.
- Remove a `no_proxy` or `NO_PROXY` workaround for the Vault host. It is no
  longer necessary.

If a workflow reads the error text of the Vault step, check it against the new
messages in [Failures](#failures).

### Not proven in 1.2

These cases have no live test yet:

- A run on a CIv2 runner with the real proxy of that cluster. The proxy
  correction was tested with a proxy fixture only.
- `network-mode: userspace` on Exabox or CIv2 runner pods. It was tested on
  GitHub-hosted runners only.
- A login through a called reusable workflow (also with
  `role-from: workflow-file`).

If you use one of these cases, test the workflow on the target runner first,
and tell OSPO the result.

### What is new in 1.1

- `role` is optional. Without `role`, the action uses the default role
  `<org>--<repo>` of the repository that runs the workflow.
- `role` accepts a short name. `role: nightly` is the role
  `<org>--<repo>--nightly`. A full name `<org>--<repo>--<name>` still works.
  The action uses lower case.
- The action refuses a role of another repository before it logs in.
- The action logs in to Vault itself (`login.sh`). It asks GitHub for the
  OIDC token up to 3 times, with a limit of 15 seconds for each request. It
  sends the Vault login one time, with a limit of 15 seconds.
  `hashicorp/vault-action` then only reads the values with the Vault token.
- `github-token` accepts the key of the token only. `github-token: lib-read`
  is the token set `<org>--<repo>--lib-read`, with the same rules as `role`.
  The full name `<org>--<repo>--<key>` and a full Vault path with `/` still
  work.
- For `github-token` without `/`, the action finds the token itself
  (`read-token.sh`). It asks the token engines `github`, `github-members` and
  `github-admin` in this order and reads the token one time.
  `hashicorp/vault-action` now reads only `secrets`.
- The action refuses a token name of another repository before it sends a
  request to Vault.
- The error messages for a login failure or a token read failure are new.
  They name the role, the token set and the facts of the run. See
  [Failures](#failures).
- No input or output was removed. The values of `failed-step` did not change.

### Upgrade from 1.0

To upgrade, change the pin to `@vault-secrets-v1.1.0`. A workflow that keeps
the commit form changes the pin to the commit of `vault-secrets-v1.1.0` (see
the table above) and the comment to `# vault-secrets-v1.1.0`. No change to the
inputs or to the steps that use the outputs is required.

You can simplify the inputs. All of these are optional:

- Remove `role` when it is the default role of the repository
  (`<org>--<repo>`).
- Change a full role name to its short name, for example
  `tenstorrent--example-app--nightly` to `nightly`.
- Change a full token name to its key, for example
  `github-token: tenstorrent--example-app--lib-read` to
  `github-token: lib-read`.
- Move a token on another engine (for example
  `github-members/token/<org>--<repo>--<key>`) from `secrets` to
  `github-token: <key>`, when the step gets only one token.

These changes occur without action:

- A full token name in `github-token` now also finds a token in the engines
  `github-members` and `github-admin`. In 1.0 the action looked only in
  `github`.
- A token name of another repository in `github-token` is refused before any
  request to Vault. In 1.0 Vault refused it.
- A full Vault path with `/` in `github-token` is read as is, as in 1.0.

If a workflow reads the error text of the Vault step, check it against the new
messages in [Failures](#failures).

## Inputs

| Input | Required | Default | Meaning |
|---|---|---|---|
| `role` | no | | Vault role of the workflow. Empty: the default role `<org>--<repo>` of the repository that runs the workflow. A short name, for example `nightly`: the role `<org>--<repo>--nightly` of a named workflow entry. A full name `<org>--<repo>--<name>` is used as is. The action uses lower case. A role of another repository is refused. |
| `role-from` | no | `input` | Since release 1.2. `input`: the role comes from `role`, as in 1.1. `workflow-file`: the role is `<org>--<repo>--<stem>`, made from the name of the workflow file that started the run. Then `role` must be empty. See [Role from the workflow file name](#role-from-the-workflow-file-name-release-12). |
| `github-token` | no | | Key of the token in the grant of this repository, for example `lib-read`. The action reads token set `<org>--<repo>--<key>` and finds where Vault keeps it. Still accepted: the full name `<org>--<repo>--<key>`, and (1.0 form) a full Vault path with `/`, which the action reads as is. A name of another repository is refused. Since release 1.2: more than one key (at most 10), one on each line, or with commas or blanks between them. A list takes keys and full names only, each key one time. See [More than one GitHub token](#more-than-one-github-token-release-12). |
| `secrets` | no | | Secrets in [hashicorp/vault-action](https://github.com/hashicorp/vault-action) `secrets` syntax: `<path> <field> \| <NAME> ;` per line. |
| `vault-url` | no | `https://vault-ospo.eng-svc.aws.tenstorrent.com` | Vault URL. Only the OSPO Vault production URL (default) and the staging URL are allowed. The JWT audience is always this URL. |
| `join-tailnet` | no | `auto` | `auto` joins unless the runner is already on the tailnet. `true` always joins. `false` never joins. |
| `network-mode` | no | `kernel` | Since release 1.2. `kernel`: the runner reaches Vault through its own routes, as in 1.1. `userspace`: for Linux runner pods without `/dev/net/tun` or `NET_ADMIN`; all Vault requests go through a Tailscale proxy on 127.0.0.1. See [Linux runner pods without TUN](#linux-runner-pods-without-tun-release-12). |
| `proxy-port` | no | `1055` | Since release 1.2. Port of the Tailscale proxy on 127.0.0.1 in `userspace` mode, from 1 to 65535. Not used in `kernel` mode: there, a value other than 1055 gives a warning, and the job continues. |
| `tailscale-client-id` | no | value of org variable `TS_VAULT_OSPO_CLIENT_ID` | Tailscale OAuth client ID. Not a secret. |
| `tailscale-audience` | no | value of org variable `TS_VAULT_OSPO_AUDIENCE` | Tailscale OIDC audience. Not a secret. |
| `tailscale-tags` | no | `tag:tt-gha-vault-ospo` | Tags of the runner node. |
| `vault-timeout-seconds` | no | `120` | Time limit of the Vault read, in seconds (10 to 600). After this time the action stops the Vault step and fails. Each request of the Vault login has its own limit of 15 seconds; the OIDC token request is tried up to 3 times. |

Set `github-token`, `secrets`, or both. If both are empty, the action fails.

The two Tailscale defaults are the values of the org variables. They are the
same in all six orgs. A composite action cannot read `vars`, so the action
holds a copy. If an org variable changes, pass the new value:

```yaml
          tailscale-client-id: ${{ vars.TS_VAULT_OSPO_CLIENT_ID }}
          tailscale-audience: ${{ vars.TS_VAULT_OSPO_AUDIENCE }}
```

## Role from the workflow file name (release 1.2)

`role-from` comes with release 1.2. Release 1.1 does not have it.

Some grants have one role for each workflow file. Each role has the name of
its file, and Vault binds it to that file (claims `workflow_ref` and
`job_workflow_ref`). Example in `tenstorrent/internal-requests`: the file
`.github/workflows/create-repo.yml` uses the role
`tenstorrent--internal-requests--create-repo`. With `role-from:
workflow-file`, each workflow file can have the same lines:

```yaml
        with:
          role-from: workflow-file
          github-token: <token-key>
```

Rules:

- The role is `<org>--<repo>--<stem>`. `<stem>` is the file name of the
  workflow without `.yml` or `.yaml`, in lower case. `Create-Repo.yml` gives
  `create-repo`.
- The action reads the file name from the runner variable
  `GITHUB_WORKFLOW_REF` (`<owner>/<repo>/.github/workflows/<file>@<ref>`).
- In a job of a called reusable workflow, `GITHUB_WORKFLOW_REF` names the
  file of the caller, not the called file. The runner has no variable for the
  called file. So the role name always comes from the CALLER file. See
  [Reusable workflows](#reusable-workflows-and-role-from-workflow-file).
- `role` must be empty. The action refuses `role-from: workflow-file` with a
  `role`.
- The stem must be a valid short role name, with the same rule as a short
  `role`: only letters, digits, `.`, `_` and `-`; it starts and ends with a
  letter, digit or `_`; it has no `--`. Otherwise the action refuses it. Then
  remove `role-from` and set `role`.
- The repository in `GITHUB_WORKFLOW_REF` must be the repository that runs the
  workflow. Otherwise the action refuses it.
- Other values of `role-from` are refused. `input` (the default) and an empty
  value do the same as release 1.1.

The action does not try a second role. Vault needs the role name at the login.
A login with a wrong role is a refused login, an entry in the audit log, and
counts against the rate limit of the logins. So the action sends one login
with the one role, as for `role`, and has no fallback to the default role.
The log shows `Logged in to Vault with role <role> (workflow-file).`

### Reusable workflows and role-from workflow-file

In a job of a called reusable workflow, the OIDC claims are:

- `workflow_ref`: the caller file (the file that started the run).
- `job_workflow_ref`: the called file (the file that holds the job).

The action uses the role of the caller file. Vault accepts the login only if
the grant of that role binds the called workflow as the job's workflow. The
grant keys for this are `reusable_job_workflow_refs` (or `job_workflow_refs`
for a reusable file of the same repository) with `callers` or
`workflow_refs` for the caller files. A role that is pinned to the caller file
alone with `workflow_files` binds both claims to the caller file, so Vault
refuses a job in a called reusable workflow (claim `job_workflow_ref`). Ask
OSPO to set up the grant for a reusable workflow.

Not proven: a login through a called reusable workflow, with or without
`role-from: workflow-file`. It has no live test yet.

## Proxy settings of the runner (release 1.2)

Requests to Vault never use a proxy from the environment of the runner
(`https_proxy`, `HTTPS_PROXY`, `all_proxy`, `ALL_PROXY`), in both network
modes. In `kernel` mode they go directly to Vault: curl gets `--noproxy '*'`,
and the read step (`hashicorp/vault-action`) gets `NO_PROXY=*` and, except on
Windows, the Node preload `proxy-agent.cjs` without a proxy. This also applies
when the runner sets `NODE_USE_ENV_PROXY`. In `userspace` mode they go through the
Tailscale proxy on 127.0.0.1 only. The request for the GitHub OIDC token, the
Tailscale download and Tailscale itself use the proxy settings of the runner.

Release 1.1.0 sends the Vault requests to the proxy of the runner when
`no_proxy` does not list the Vault host. A proxy that refuses Vault then makes
"Wait for Vault" fail with `curl: (22) ... 403`. curl reads lower-case
`no_proxy` before `NO_PROXY`. Workaround for 1.1.0: set the Vault host in
lower-case `no_proxy` on the step with the action:

```yaml
        env:
          no_proxy: vault-ospo.eng-svc.aws.tenstorrent.com
```

This value replaces the `no_proxy` of the runner for that step. If the runner
needs other entries in it, add them to the value, separated by commas.

With 1.2.0 this workaround is no longer necessary. You can remove it when you
change the pin to `@vault-secrets-v1.2.0`.

Not proven: a run on a CIv2 runner with the real proxy of that cluster. The
proxy correction was tested with a proxy fixture only.

## Linux runner pods without TUN (release 1.2)

`network-mode` and `proxy-port` come with release 1.2. Release 1.1 does not
have them.

Use `network-mode: userspace` only on a Linux runner pod that has no
`/dev/net/tun` or no `NET_ADMIN`, for example Exabox and CIv2 runner pods. On
all other runners, do not set it: the default `kernel` does the same steps as
release 1.1.

```yaml
          network-mode: userspace
          # proxy-port: '1055' # Change only if this port is already in use.
```

In `userspace` mode:

- The action starts Tailscale with `--tun=userspace-networking` and
  `--outbound-http-proxy-listen=127.0.0.1:<proxy-port>`
  ([userspace networking](https://tailscale.com/kb/1112/userspace-networking)).
  Tailscale then opens an HTTP proxy on 127.0.0.1. The action starts no SOCKS5
  proxy.
- All requests to Vault go through this proxy: the wait for Vault, the login
  (`login.sh`, curl `--proxy`), the GitHub token read (`read-token.sh`, curl
  `--proxy`) and the read of `secrets` (`hashicorp/vault-action`). A
  `NO_PROXY` value of the runner, also `NO_PROXY=*`, does not change this.
- The request for the GitHub OIDC token does not use the Tailscale proxy. It
  uses the proxy settings of the runner (`HTTPS_PROXY`, `NO_PROXY`), the same
  as in `kernel` mode. This works on runners that need an outbound proxy for
  GitHub (CIv2) and on runners with direct access.
- `hashicorp/vault-action` has no proxy input. The action loads a small Node
  preload (`proxy-agent.cjs`) into the read step only, and only when that step
  runs (when there are `secrets` or a `github-token` path with `/`). It gives
  the Node HTTP client of that step the Tailscale proxy.

Limits:

- Linux only. The action fails on other runners.
- The Actions runner must run actions with Node 24.5 or newer. `setup-node`
  does not change this Node. The preload stops the read step on an older Node.
- The Tailscale action still needs `sudo` to install Tailscale. Userspace mode
  removes only the need for TUN and `NET_ADMIN`.
- The runner's outbound proxy must let the Tailscale downloads and the
  Tailscale control plane (`*.tailscale.com`) through.

`join-tailnet` in `userspace` mode:

- `true`, or `auto` on a runner that is not on the tailnet: the action joins
  and starts the proxy on `proxy-port`.
- `auto` on a runner that is already on the tailnet (for example a second call
  in the same job), or `false`: the action does not join. It uses the
  Tailscale HTTP proxy that already runs on `proxy-port`. If nothing answers
  on that port, the first step stops with an error. The action never starts a
  second Tailscale next to a running one. On a runner with a kernel-mode
  Tailscale connection, use `network-mode: kernel`.

The action does not change a connection that it did not make. If something
answers on `proxy-port` but it is not a Tailscale proxy with a route to
Vault, the wait for Vault fails.

The `userspace-proxy` test jobs run the action on Ubuntu and in an Ubuntu
container against a fake Vault, a fake OIDC endpoint and fake proxies on
127.0.0.1, with fake values only. They test the Vault route through the proxy,
the OIDC route (direct and through an outbound proxy), a refused login, empty
outputs on failure and the time limit. The `kernel-proxy` test job does the
same in `kernel` mode with an outbound proxy that refuses Vault, and checks
that no Vault request goes to that proxy. These jobs do not start Tailscale and do not
log in to OSPO Vault. The `userspace-live` and `fails-vault-denied-userspace`
jobs do that on a GitHub-hosted runner with the test role, after an approval
of the `vault-action-test` environment. Also test on the target runner.

Not proven: `userspace` mode on Exabox or CIv2 runner pods. It was tested on
GitHub-hosted runners only.

## Outputs

| Output | Meaning |
|---|---|
| `token` | The GitHub token from `github-token`. With a list: the token of the first entry. Empty if `github-token` is not set. |
| `tokens` | Since release 1.2. JSON object with one key per token key in `github-token`: the short key, also for an entry that is a full name. Read a token with `fromJSON(steps.<id>.outputs.tokens)['<key>']`. `{}` if `github-token` is not set or is a Vault path with `/`. |
| `secrets` | JSON object with one key per `<NAME>` in `secrets`. Read a value with `fromJSON(steps.<id>.outputs.secrets).<NAME>`. |
| `failed-step` | The step of the action that failed: `prepare` (input and job checks), `join` (Tailscale join), `wait` (Vault not reachable), `vault` (Vault login or read, also when it took longer than `vault-timeout-seconds`), `check` (empty value). Empty when the action succeeds. Use it with `continue-on-error: true`. |

When `github-token` is set, `secrets` also has the key
`VAULT_SECRETS_GITHUB_TOKEN` (the same value as `token`). Do not use that name
as an output name in `secrets`; the action refuses it. This applies to the
name after `|` (in any case), and to the name that hashicorp/vault-action makes
from the field when a line has no `| <NAME>`. A path that only contains the
text is accepted.

The values of the outputs when there is no value to give:

| Case | `token` | `secrets` | `tokens` |
|---|---|---|---|
| The action ran and failed (any `failed-step`) | `''` | `'{}'` | `'{}'` |
| The action ran without `github-token`, or with a Vault path in it | `''` | the values of `secrets` | `'{}'` |
| Your step with the action did not run (its `if:` is false, or an earlier step failed) | `''` | `''` | `''` |

The first two rows come from the output expressions in `action.yml`. The
failure jobs of the test workflow check the first row. The last row: the
action does not run at all, so it sets no output. The
[steps context](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts#steps-context)
of GitHub then has no output for the step, and a property that does not exist
gives an empty string. The test workflow does not test this row.
`fromJSON('')` is an error. If the step with the action can be skipped, or for a
login that is optional, read a value with
`fromJSON(steps.<id>.outputs.secrets || '{}').<NAME>` or
`fromJSON(steps.<id>.outputs.tokens || '{}')['<key>']`.

To get more than one GitHub token in one call, put the keys in `github-token`
(release 1.2), not Vault paths in `secrets`. See
[More than one GitHub token](#more-than-one-github-token-release-12).
In `secrets`, end each line except the last with `;`.

All values are masked in the log. hashicorp/vault-action registers a mask for
each value (and for each line of a multi-line value). `read-token.sh`
registers a mask for each GitHub token at once after its read, before the next
read and before any output. For a token with `"` or `\` it also registers a
mask for the JSON form of the token. So the JSON text of `tokens` shows `***`
for each token in the log. A token with a control character (for example a
line break, also at the end) is refused before any mask, and never printed.
Since release 1.2, `login.sh` also checks the form of the OIDC token (three
base64url parts) and of the Vault token (letters, digits, `.`, `_`, `-`)
before their masks. A token in another form is refused, and never printed.
The runner masks a value
everywhere in the job log, also when it comes through a composite output, a
JSON string or `fromJSON`. Do not print values anyway.

## Time limit

The GitHub token stays valid at most 1 hour (GitHub limit). Vault normally
revokes it after 15 minutes, when the Vault login ends. The action itself does
not revoke the token. Call the action just before the step that needs the
values. For a longer job, call it again later in the job.

Each request of the Vault login (OIDC token, login) stops after 15 seconds.
The OIDC token request is tried up to 3 times (about 50 seconds in the worst
case). Vault gets the login one time only, with no retry: a login that curl
sent is not sent again, also when Vault did not answer in time.

Since release 1.2, the action tries a Vault request again only when it is
certain that curl did not send it: the name lookup or the connection failed or
timed out, or the proxy could not open a connection to Vault (`userspace`
mode). curl reports that it did not start the transfer (`time_pretransfer` is
0), so Vault did not get the request. This applies to the login and to the
GitHub token read. Up to 3 tries, 2 seconds apart. The log shows one line for
each new try, for example `Could not reach Vault (name lookup timed out). Try
2 of 3.` A failed try that was not sent stops after 5 seconds or less, so the
tries add at most 14 seconds to the login, and at most 14 seconds to each of
the 3 token engines, for each token key. Any answer of Vault (also an HTTP error) and a request
that was sent get no new try.
The Vault read stops after `vault-timeout-seconds` (default 120).
Without this limit, one stalled network connection can hold the step for
about 16 minutes. A composite action step cannot have `timeout-minutes`, so
the action uses a background process for the limit. It needs `pgrep`. If
`pgrep` is not on the runner, the action writes a warning and runs without the
limit.

When the limit found the Vault step, the log shows `The time limit watched the
Vault step.` If it did not find the step, the action writes a warning and the
Vault step runs without the limit. The action does not fail in that case.

Also set `timeout-minutes` on the job (for example `timeout-minutes: 30`), so
that a stalled step in any part of the job cannot hold the runner for hours.

## Call it two times in one job

Give each call its own `id`. The second call sees that the runner is already
on the tailnet and does not join again (`join-tailnet: auto`).

```yaml
      - id: vault
        uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
        with:
          github-token: lib-read

      - id: vault_kv
        uses: tenstorrent/.github/actions/vault-secrets@vault-secrets-v1.2.0
        with:
          role: deploy
          secrets: |
            kv/data/_roles/tenstorrent--example-app--deploy/api key | API_KEY
```

A job that already joined the tailnet in another way (for example with
`tag:tt-github-actions-public-internet-outbound`) can also reach Vault. With
`auto`, the action does not join again. Do not join the tailnet two times in
one job.

## Failures

| Message | Cause | Action |
|---|---|---|
| `job needs permissions: id-token: write (not available on fork pull requests)` | The job has no OIDC token. | Add `id-token: write` to the job permissions. Fork pull requests never get it. |
| `this runner has no curl` / `no jq` | A self-hosted runner without these tools. | Install bash, curl and jq on the runner. |
| `refused on pull_request_target` | The workflow runs on `pull_request_target`. | Use another event. Vault never accepts this event. |
| `Vault gave an empty value for <NAME>` | The value stored in Vault is an empty string. | Ask the owner of the secret to store it again. |
| `Vault gave a token with a control character (for example a line break) for GitHub token set ...` | Release 1.2. Vault gave a token value with a line break or another control character. A GitHub token has none. The action does not print the value and does not use it. | Report it to OSPO. |
| `Vault gave an empty value for github-token` / `Vault gave an empty value for github-token key <key>` | The token step gave no token (for a list: for one key, release 1.2). This is not expected. | Report it to OSPO. |
| `nothing to get` | `github-token` and `secrets` are both empty. | Set one or both. |
| `input role has characters ...` / `input role '...' is not a role of <repo>` | `role` is not valid, or it is a role of another repository. | Use the short name of your workflow entry, or leave `role` empty for the default role. |
| `This repository has no default Vault role` | `role` is empty, and every workflow entry in the grant has a name. | Set `role` to the name of your entry, for example `role: nightly`. |
| `Vault has no role ...` | Wrong `role`, or the grant is not applied yet. With `role-from: workflow-file`, the message also says that the action made the role name from the workflow file name: the grant has no entry with the name of this file. | Check the name of the workflow entry in your grant file. |
| `This run does not match role ...: Vault refused claim ...` | The run does not match the role: wrong branch, wrong `environment:`, wrong workflow file, or an event the role does not allow. The message shows the facts of the run. With `role-from: workflow-file`, it also says that the role name came from the workflow file name. | Run from the bound ref, environment or workflow file, or ask OSPO to change the grant. |
| `input role-from must be input or workflow-file` | Wrong value (release 1.2). | Use `input` or `workflow-file`, in lower case, or remove the input. |
| `input role-from workflow-file makes the role name from the workflow file name, so input role must be empty` | `role-from: workflow-file` and `role` are both set. | Remove one of them. |
| `input role-from workflow-file: the name of the workflow file ... does not give a valid short role name` / `... does not end with .yml or .yaml` | The file name has characters that a role name cannot have, or has `--`. | Remove `role-from` and set `role`. |
| `input role-from workflow-file needs the runner variable GITHUB_WORKFLOW_REF` / `GITHUB_WORKFLOW_REF '...' is not in the form ...` / `the workflow file ... is not in <repo>` | The runner did not give a usable workflow file name. | Remove `role-from` and set `role`. Report it to OSPO. |
| `Vault refused the login: too many logins (rate limit)` | Too many logins in a short time. | Run the job again in a minute. |
| `Vault did not answer the login within 15 seconds` | The action sent the login, and Vault did not answer in time. A stalled network connection. The action does not send the login again. | Run the job again. |
| `the action could not reach Vault ... in 3 tries (<cause>, curl exit N). Vault did not get the login.` / `... for the read of GitHub token set ...` | Since release 1.2. The name lookup or the connection to Vault failed or timed out 3 times, or the Tailscale proxy could not connect to Vault. The cause is in the message. Vault did not get the request. | Run the job again. If it occurs again, read the "Join tailnet" and "Wait for Vault" step logs. |
| `the connection to Vault ... broke after the action sent the login (curl exit N). Vault may have got the login.` / `... after the action sent the read of GitHub token set ...` | Since release 1.2. curl sent the request, then the connection broke (for example curl exit 52 or 56). Vault may have got the request. The action does not send it again. | Run the job again. |
| `the action could not send the login to Vault ... (curl exit N)` / `the action could not send the read of GitHub token set ...` | curl failed for another reason. | Run the job again. If it occurs again, report it to OSPO. |
| `GitHub gave an answer to the OIDC token request that is not one JSON document` / `GitHub gave an OIDC token in a form that the action does not expect` | Since release 1.2. The OIDC answer of GitHub is not in the expected form. The action does not use it and does not print it. | Run the job again. If it occurs again, report it to OSPO. |
| `GitHub did not give the OIDC token in 3 tries ...` / `the action could not get the OIDC token from GitHub (curl exit N)` / `GitHub did not give an OIDC token (HTTP N)` | The OIDC request to GitHub failed. | Run the job again. For an HTTP error, check that the job has `id-token: write`. |
| `Vault gave an answer to the login that is not one JSON document (HTTP 200)` / `Vault gave a token in a form that the action does not expect` | Since release 1.2. The login answer of Vault is not in the expected form. The action does not use it and does not print it. | Report it to OSPO. |
| `Vault answered the login with role ... without a token` / `Vault answered the read of GitHub token set ... without a token` | Vault gave no token. This is not expected. | Report it to OSPO. |
| `Vault gave an answer for GitHub token set ... that the action does not expect` | Since release 1.2. The answer is not one JSON document, or the token is not a string. The action does not use it. | Report it to OSPO. |
| `Vault gave a token with characters that the action cannot put in output tokens, for GitHub token set ...` | Since release 1.2. A token of a list has characters that cannot go into the JSON of output `tokens`. | Report it to OSPO. |
| `proxy URL '...' is not a loopback Tailscale proxy` | Since release 1.2. Internal check in `userspace` mode. The action does not send a token through another proxy. | Report it to OSPO. |
| `internal error: ...` | A check inside the action failed. | Run the job again. If it occurs again, report it to OSPO. |
| `input github-token is not a valid token name or path` | Bad characters in `github-token`. | Use the key of the token only, for example `lib-read`. |
| `input github-token '...' is not a token of <repo>` / `entry '...' of input github-token is not a token of <repo>` | `github-token` (or one entry of the list) is the name of a token of another repository. A role gets only tokens of its own repository. | Use the key of a token in your grant. |
| `entry N of input github-token is a Vault path. A list in github-token takes token keys only` | Release 1.2. A list in `github-token` has an entry with `/`. | Use the key. For a token that has no key in your grant, put its path in `secrets`. |
| `input github-token has the token <key> more than one time` | Release 1.2. The same key is two times in the list (also as key and full name). | Give each key one time. |
| `input github-token has N entries. The maximum is 10.` | Release 1.2. More than 10 entries. | Use two calls of the action, each with its own `id`. |
| `entry N of input github-token is not a valid token name` / `entry '...' of input github-token does not give a valid token name` | Release 1.2. Bad characters in one entry of the list. | Use the key of the token only, for example `lib-read`. |
| `Role ... has no grant for GitHub token set ...` | Vault refused the token set in every place where a token can be. The role has no grant for it, the key is wrong, or the grant is not applied yet. | Check the key in `github_tokens` of your workflow entry in your grant. |
| `Vault did not answer the read of GitHub token set ...` / `Vault refused the read of GitHub token set ...` | A stalled network connection, or a Vault error other than "permission denied". | Run the job again. If it occurs again, report it to OSPO. |
| `input vault-url is not an OSPO Vault URL` | `vault-url` is not the production or staging URL of OSPO Vault. The action sends the OIDC token of the job to this URL, so no other host is allowed. | Remove `vault-url` to use the default. |
| `input join-tailnet must be auto, true or false` | Wrong value. | Use `auto`, `true` or `false`. |
| `input network-mode must be kernel or userspace` | Wrong value (release 1.2). | Use `kernel` or `userspace`, in lower case, or remove the input. |
| `input network-mode userspace needs a Linux runner` | `userspace` on a macOS or Windows runner. | Remove `network-mode`. |
| `input proxy-port must be a whole number from 1 to 65535` | Wrong value in `userspace` mode. | Use a free port, or remove the input to use 1055. |
| Warning: `input proxy-port has no effect without network-mode: userspace` | Release 1.2. `proxy-port` is set to a value other than 1055 in `kernel` mode. The job continues. | Remove `proxy-port`, or set `network-mode: userspace`. |
| `no Tailscale HTTP proxy answers on 127.0.0.1:<port>` | `userspace` mode without a join (`join-tailnet: false`, or `auto` on a runner already on the tailnet), and nothing listens on `proxy-port`. | See [Linux runner pods without TUN](#linux-runner-pods-without-tun-release-12). |
| `vault-secrets userspace mode requires Node 24.5 or newer` (read step) | The Actions runner runs actions with an older Node. | Update the runner. |
| `Vault ... is not reachable` | The runner is not on the tailnet, the join failed, the tag has no route to Vault, or the URL is wrong. | Read the "Join tailnet" step log. Use `join-tailnet: auto`. |
| `Vault did not answer within N seconds` | The Vault step took longer than `vault-timeout-seconds`. The likely cause is a stalled network connection on the tailnet. | Run the job again. If it occurs again, report it to OSPO. |
| `input vault-timeout-seconds must be a whole number from 10 to 600` | Wrong value. | Use a number from 10 to 600, or remove the input to use 120. |
| Vault: `permission denied` (403) on a `.../token/...` path | Only with a full path in `github-token` or `secrets`. The role may not mint that token, or the path is wrong. | Use `github-token: <key>`, or check `github_tokens` in your grant. |
| Vault: `permission denied` (403) or not found on a `kv/...` path, or field missing | Wrong path or field, or no read access. | Check the path (`kv/data/...`) and the field name. |

## Security notes

- Inputs reach the shell only through `env:`.
- The action does not export values to the job environment (`exportEnv: false`).
- Third-party actions are pinned by commit SHA.
- The action logs in with curl (`login.sh`). It masks the OIDC token and the
  Vault token before it prints anything, and never puts them in a command
  line. The Vault token goes to the read step as a step output inside the
  action. No output of the action has it.
- For `github-token` without `/`, the action reads the token with curl
  (`read-token.sh`). It asks the token engines in a fixed order, least
  privilege first, and stops at the first token. It masks the token at once and
  never reads it a second time. Each refused try is a `permission denied`
  entry in the Vault audit log. The role needs no access that it does not
  already have.
- With more than one key (release 1.2), the action does this for each key, in
  the order of the list. Each key can ask up to 3 engines, so a list of N keys
  sends up to 3 x N reads and can write up to 2 x N `permission denied`
  entries (more for a key without a grant). The engine of one key is not used
  as a hint for the next key: two keys can be in different engines. The action
  writes the outputs only after every read worked. A token read before a
  failure stays masked, but no output has it.
- Pin this action by its release tag `vault-secrets-vX.Y.Z`. Releases of this
  repository are immutable, so a release tag cannot be moved or deleted. Do
  not pin a branch. An existing pin of the commit of a release still works.

## Security of the test workflow

The workflow `.github/workflows/vault-secrets-test.yml` tests this action from
the pull request checkout. Its Vault jobs log in with the test role
`tenstorrent--.github--vault-action-test`. They run only when the repository
variable `VAULT_SECRETS_TEST_ENABLED` is `true`.

What a pull request can reach:

- A pull request from a branch in this repository can change the action, the
  test scripts and the workflow. Its Vault jobs then run that changed code with
  `id-token: write`, so the code can read what the test role can read.
- A check in the workflow cannot stop this. The pull request can change the
  check too.
- A pull request from a fork gets no OIDC token. It cannot log in to Vault.

Why the risk is low:

- The test role can get two read-only tokens of this public repository
  (`contents-read`: contents and metadata; `metadata-read`: metadata), and one
  dummy KV value. These give no more access
  than the public repository already gives.
- The test role must never get a token with write access, a token for another
  repository, or a real secret. Add new test values to the test role only.

Required protection (a repository setting, applied by a maintainer):

- The environment `vault-action-test` has required reviewers, with "Prevent
  self-review" on. A person reads the diff of the pull request and approves the
  deployment before a Vault job starts.
- The Vault role accepts only the environment `vault-action-test`. A job
  without the environment cannot log in with the test role.
