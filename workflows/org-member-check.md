# Org member check (reusable workflow)

**File:** `.github/workflows/org-member-check.yml`

## TL;DR

Call this workflow to find out if one GitHub account is a member of the
organization `tenstorrent`. You get `true` or `false`. Your repository needs no
stored token. OSPO sets up an ephemeral token for each calling repository.

Since `org-member-check-v1.1.0`, it can also tell if the account is an active
member of one team of `tenstorrent` (input `team`, output `team-member`). Only
the teams in the allowed list of the workflow can be checked.

## Terminology

| Term | Meaning |
|---|---|
| Caller | The workflow file in your repository that calls this workflow. |
| Release | A tag `org-member-check-vX.Y.Z` of `tenstorrent/.github` with an immutable GitHub release. |
| Member | An account that is a member of `tenstorrent`, public or private. |
| Team member | A member of `tenstorrent` with an active membership in the team. An open invitation is not a membership. |
| Allowed list | The teams that this workflow can check. It is one line, `ALLOWED_TEAMS`, at the top of the workflow file. |
| Setup name | The name of the OSPO setup that the job uses: `org-member-check` or `org-member-check-<name>`. Input `role`. |

## Steps

| Step | What to do |
|---|---|
| 1 | Open a ticket in the OSPO Jira project. Ask for "org member check" for your repository. |
| 2 | Add the calling job to your workflow (see [Usage](#usage)). |
| 3 | Wait until OSPO says on the ticket that the setup is ready. Then run the workflow. |

Put this in the ticket:

- the repository;
- the caller file name, for example `.github/workflows/community-issue-tagging.yml`;
- the branch the workflow runs on (normally the default branch);
- the events that start it, for example `issues`;
- the team, if you need the team check;
- a short reason.

OSPO tells you on the ticket which setup name to use. If OSPO gives you a name
other than `org-member-check`, pass it in `role`.

You can also point OSPO to a draft workflow on a branch or in a pull request.

## Usage

```yaml
jobs:
  member:
    permissions:
      id-token: write
    uses: tenstorrent/.github/.github/workflows/org-member-check.yml@430ce7b349249ebf0cce8616ddac810264e21c3d # org-member-check-v1.0.0
    secrets:
      user-id: ${{ github.event.issue.user.id }}

  label:
    needs: member
    if: needs.member.outputs.member != 'true'
    runs-on: ubuntu-latest
    permissions:
      issues: write
    steps:
      # An empty output is an error, never "not a member".
      - name: Check the answer
        if: needs.member.outputs.member != 'false'
        run: '{ echo "::error::No answer from org-member-check."; exit 1; }'
      - run: gh issue edit "$NUMBER" --repo "$GITHUB_REPOSITORY" --add-label community
        env:
          GH_TOKEN: ${{ github.token }}
          NUMBER: ${{ github.event.issue.number }}
```

Rules:

- Pin the full commit SHA of a release. Put the tag in the comment. Do not pin
  a branch or a tag name. OSPO sets up the token for that commit only. To get
  the commit of a release, run
  `gh api repos/tenstorrent/.github/commits/org-member-check-v1.0.0 --jq .sha`.
- The calling job needs `permissions: id-token: write`. It needs no other
  permission.
- Give the account in `secrets:`, not in `with:`. Use `user-id` (the numeric
  id). A login can change, the id cannot.
- `login` also works, with limits: a login that is part of the word `true` or
  `false` (for example `e` or `true`) fails the job; pass that account as
  `user-id`. The log masks the login everywhere in the job, so a login that is
  a common word can show by the pattern of `***`.
- If you give both, they must be valid and name the same user account, else
  the job fails.
- The values are secrets only so that the log masks them. They are not
  secret data.
- Call it once per calling job. Do not use a `matrix` on the calling job.
- `team` and `role` go in `with:`. They are not secret.

Example with a team and a setup name (since `org-member-check-v1.1.0`):

```yaml
jobs:
  member:
    permissions:
      id-token: write
    uses: tenstorrent/.github/.github/workflows/org-member-check.yml@4f9b59edca537cc449ac62f3aa67b336f26fd455 # org-member-check-v1.1.0
    with:
      team: your-team                # must be in the allowed list
      role: org-member-check-labels  # the setup name from your OSPO ticket
    secrets:
      user-id: ${{ github.event.issue.user.id }}

  label:
    needs: member
    runs-on: ubuntu-latest
    permissions:
      issues: write
    steps:
      # An empty output is an error, never "not a team member".
      - name: Check the answer
        if: needs.member.outputs.team-member != 'true' && needs.member.outputs.team-member != 'false'
        run: '{ echo "::error::No answer from org-member-check."; exit 1; }'
      - if: needs.member.outputs.team-member == 'true'
        run: gh issue edit "$NUMBER" --repo "$GITHUB_REPOSITORY" --add-label from-team
        env:
          GH_TOKEN: ${{ github.token }}
          NUMBER: ${{ github.event.issue.number }}
```

### Inputs (`with:`)

| Name | Required | Meaning |
|---|---|---|
| `role` | No. Default `org-member-check`. | The setup name. `org-member-check` or `org-member-check-<name>`, with `<name>` in lower case letters and digits (more parts with `-` are allowed). An empty value or another form fails the job before the sign-in. The token is the same for all setup names. |
| `team` | No | The slug of one team of `tenstorrent`, for example `my-team`: lower case letters, digits and `-`. It must be in the allowed list. Not secret: the slug can show in the run. |

### Secrets (inputs)

| Name | Required | Meaning |
|---|---|---|
| `user-id` | one of the two (preferred) | Numeric GitHub user id, for example `${{ github.event.issue.user.id }}`. |
| `login` | one of the two | GitHub login, for example `${{ github.event.issue.user.login }}`. See the limits above. |

### Output

| Name | Values |
|---|---|
| `member` | `true` or `false`, read with `needs.<job>.outputs.member`. |
| `team-member` | Empty when `team` is not given. Else `true` or `false`, read with `needs.<job>.outputs.team-member`. |

`true` only for a member of `tenstorrent`. With one value given, `false` for
an outside collaborator, a pending invitation, a bot, an organization, an
unknown login or id, and a value that is not a valid login or id. With both
values given, an invalid value, an unknown id, a bot or an organization fails
the job; an outside collaborator or a pending invitation is `false`. A
`user-id` that is part of the word `true` or `false` always fails the job.

If the check cannot get an answer (sign-in, network or GitHub error), the job
fails. It never answers `false` on an error. Jobs that need it do not run.
Do not use `if: always()` on those jobs, else they run without an answer.

An empty output is an error, never "not a member". Test for `true` and for
`false` explicitly, as in the example above.

### Team check

The team check runs only when `team` is given.

- `team-member` is `true` only when `member` is `true` and the account has an
  active membership in the team.
- `team-member` is `false` for an open invitation to the team, and when the
  account is not in the team.
- When `member` is `false`, `team-member` is `false`. Then the job sends no
  team request.
- The team must exist, and the token must see it. Else the job fails. A team
  error never gives `false`.
- Child teams: GitHub counts the members of child teams as members of the
  parent team. This workflow does not check a team that has child teams. The
  job fails for such a team.
- Without `team`, the job does the same as `org-member-check-v1.0.0`.

### Allowed teams

The allowed list is the line `ALLOWED_TEAMS` at the top of the workflow file.
A team that is not in it fails the job before the sign-in. OSPO decides the
list. A change of the list needs a new release.

| Release | Allowed teams |
|---|---|
| `org-member-check-v1.1.0` | `regression-approve` |
| `org-member-check-v1.1.1` | `regression-approve` |

### Token

The token that OSPO sets up for this workflow is read-only. It must give the
organization permission "Members: read". The organization check and the team
check need no other permission.

## Events

| Event | Works | Note |
|---|---|---|
| `issues`, `issue_comment`, `discussion`, `discussion_comment` | Yes | On the default branch. |
| `schedule`, `workflow_dispatch`, `push`, `workflow_run` | Yes | Only on the branch of your setup. |
| `pull_request` from the same repository | No | Not supported by this release. No setup for it exists yet. The workflow does not refuse it. |
| `pull_request` from a fork | No | GitHub gives a fork pull request no identity token. |
| `pull_request_target` | No | Not supported. The workflow refuses this event and the job fails. |
| `merge_group` | No | Not supported by this release. No setup for it exists yet. The workflow does not refuse it. |

## Privacy and limits

- The job prints no login, no id and no answer. Logs of a public repository
  are public.
- Your own jobs decide what they print. Do not print the answer, and do not
  print an account in the same log line.
- A job that runs or skips on the answer shows the answer in the run graph of
  a public repository.
- A person with write access can re-run a job with debug logging. Debug lines
  can show the answer.
- Anyone who can change your caller file can ask about any account, one
  account per calling job. Ask only about the account of the event.
- No team list, role, name or other data comes back. Only `true` or `false`.
- The team slug is not secret. Do not use a team slug that you must keep
  secret.
- The job sends a team request only for a member of `tenstorrent`. So a job
  that fails in the team check shows that the account is a member.
- Only repositories of `tenstorrent` can call this workflow.

## Failures

| Message | Cause | Action |
|---|---|---|
| `Only repositories of the organization tenstorrent can call this workflow.` | The caller is in another organization. | None. |
| `Give the secret login, the secret user-id, or both.` | Both are empty. | Pass one of them in `secrets:`. |
| The run fails at start with a permissions error about `id-token: write` | The calling job does not give `permissions: id-token: write`. | Add the permission to the calling job. |
| `This run has no GitHub identity token.` | A pull request from a fork. | Do not call it from a fork pull request. |
| `pull_request_target is not supported.` | See [Events](#events). | Use another event. |
| `This login cannot be checked by login.` | The login is part of the word `true` or `false`. | Pass the account as `user-id`. |
| `The input role is empty.` | `role` is given with an empty value. | Remove `role`, or give the setup name from your OSPO ticket. |
| `The input role is not valid.` | `role` is not `org-member-check` or `org-member-check-<name>`. | Give the setup name from your OSPO ticket. |
| `The input team is not a valid team slug.` | `team` has a character that a team slug cannot have, for example an upper case letter or a blank. | Give the slug of the team, not its name. |
| `The input team is not in the allowed list of this workflow.` | The team is not in `ALLOWED_TEAMS`. | Ask OSPO on your ticket. |
| `GitHub answered HTTP <code> to the team lookup.` | The team does not exist, the token cannot see it, or a GitHub error. | Check the slug. If it is correct, ask on your OSPO ticket. |
| `The team has child teams.` | The team has one or more child teams. See [Team check](#team-check). | Ask on your OSPO ticket. |
| `GitHub answered HTTP <code> to the child team lookup.` or `The child team lookup gave no valid answer.` | GitHub error or network error. | Run the job again. If it fails again, ask on your OSPO ticket. |
| `GitHub answered HTTP <code> to the team membership check.`, `The team membership check gave no known state.` or `... gave no valid answer.` | GitHub error or network error. | Run the job again. If it fails again, ask on your OSPO ticket. |
| `The secret user-id is not a numeric GitHub user id.` | The value is part of the word `true` or `false`. | Pass the numeric id. |
| A sign-in error from the step "Get token" | The setup for your repository is not ready, or the run does not match it (branch, event, caller file, pinned commit). | Ask on your OSPO ticket. |
| `The secrets login and user-id do not name the same user account.` | Both are given, and they do not match, or one is invalid, unknown or not a user. | Pass `user-id` only, or values of the same account. |
| `GitHub answered HTTP <code> ...` | GitHub error or network error. | Run the job again. If it fails again, ask on your OSPO ticket. |
| `The user id lookup gave a login that is not valid.` | GitHub gave a login with a character that a user login cannot have. | Run the job again. If it fails again, ask on your OSPO ticket. |

## Releases

Each release has a tag `org-member-check-vX.Y.Z` and an immutable GitHub
release. There is no moving tag such as `v1`. When OSPO publishes a new
release, OSPO also updates the setup of each caller. Move your pin when OSPO
tells you on the ticket.

`org-member-check-v1.1.1` moves the shared action `vault-secrets` to v1.2.1,
which starts Tailscale without the program cache.

| Release | Commit |
|---|---|
| `org-member-check-v1.0.0` | `430ce7b349249ebf0cce8616ddac810264e21c3d` |
| `org-member-check-v1.1.0` | `4f9b59edca537cc449ac62f3aa67b336f26fd455` |
| `org-member-check-v1.1.1` | Not released yet. |
