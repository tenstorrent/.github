# Team member list (reusable workflow)

**File:** `.github/workflows/team-member-list.yml`

## TL;DR

Call this workflow to get the member logins of public teams of the
organization `tenstorrent`. You name the teams. You get one list of logins for
each team. Your repository needs no stored token. OSPO sets up a short-lived
token for each calling repository.

The output is plain text. It shows in the run log of your workflow. Read
[Privacy and limits](#privacy-and-limits) before you use it.

## Terminology

| Term | Meaning |
|---|---|
| Caller | The workflow file in your repository that calls this workflow. |
| Release | A tag `team-member-list-vX.Y.Z` of `tenstorrent/.github` with an immutable GitHub release. |
| Public team | A team with the privacy `closed`. Every member of the organization can see it and its members. |
| Refused team | A team that the workflow does not list. It has `"members": null` in the output. |

## Steps

| Step | What to do |
|---|---|
| 1 | Open a ticket in the OSPO Jira project. Ask for "team member list" for your repository. |
| 2 | Add the calling job to your workflow (see [Usage](#usage)). |
| 3 | Wait until OSPO says on the ticket that the setup is ready. Then run the workflow. |

Put this in the ticket:

- the repository;
- the caller file name, for example `.github/workflows/codeowners.yml`;
- the branch the workflow runs on (normally the default branch);
- the events that start it, for example `issue_comment`;
- a short reason.

You can also point OSPO to a draft workflow on a branch or in a pull request.

## Usage

```yaml
jobs:
  members:
    permissions:
      id-token: write
    uses: tenstorrent/.github/.github/workflows/team-member-list.yml@<full-commit-sha> # team-member-list-v1.0.0
    with:
      teams: '["team-a","team-b"]'

  use:
    needs: members
    runs-on: ubuntu-latest
    permissions: {}
    steps:
      # An empty output is an error, never "no members".
      - name: Check the answer
        if: needs.members.outputs.teams == ''
        run: '{ echo "::error::No answer from team-member-list."; exit 1; }'
      - name: Use the lists
        env:
          TEAMS: ${{ needs.members.outputs.teams }}
        run: jq -r '.[] | select(.members != null) | .team' <<<"$TEAMS"
```

Rules:

- Pin the full commit SHA of a release. Put the tag in the comment. Do not pin
  a branch or a tag name. OSPO sets up the token for that commit only. To get
  the commit of a release, run
  `gh api repos/tenstorrent/.github/commits/team-member-list-v1.0.0 --jq .sha`.
  The test caller in this repository calls the workflow by local path. It has
  its own access setup, bound to `main`, so it is not pinned to a release
  commit.
- The calling job needs `permissions: id-token: write`. It needs no other
  permission.
- The input is data. Set it in the caller file. Do not build it from comment
  text, an issue title, a branch name or other free input of a user.
- Call it once per calling job. Do not use a `matrix` on the calling job.

### Input

| Name | Required | Meaning |
|---|---|---|
| `teams` | yes | A JSON array of team slugs, for example `["team-a","team-b"]`. |

- Give bare lowercase slugs. Remove the prefix `@tenstorrent/`. Leave out
  teams of other organizations. The workflow does not change the case. A slug
  with a capital letter fails the job.
- A slug matches `^[a-z0-9][a-z0-9_.-]{0,99}$`.
- A slug given more than once gives one entry, at the place of its first
  occurrence.
- At most 40 teams, counted after the removal of duplicates. An empty array
  fails the job.
- The organization is always `tenstorrent`.
- Any other value fails the job before any sign-in.

### Output

| Name | Values |
|---|---|
| `teams` | A JSON array. Read it with `needs.<job>.outputs.teams`. |
| `refused_count` | The number of refused teams. |

`teams` has one entry for each team, in the order of your input, without
duplicates. Example:

```json
[
  {"team": "team-a", "members": ["example-user-1", "example-user-2"]},
  {"team": "team-b", "members": null}
]
```

Here `refused_count` is `1`.

- `members` holds logins only. No id, e-mail, name or role comes back.
- A team with no members has `"members": []`.
- A refused team has `"members": null`. The workflow gives no reason.
- Members of child teams are in the list of the parent team.
- Members whose membership of the organization is private are in the list
  (to be confirmed in the first test run).
- To find the teams of one account, look for the login in each `members`
  array.
- If the workflow cannot get an answer (sign-in, network, GitHub error or a
  limit), the job fails and there is no output. Jobs that need it do not run.
  Do not use `if: always()` on those jobs.

## Events

| Event | Works | Note |
|---|---|---|
| `issue_comment`, `workflow_dispatch` | Yes | On the branch of your setup. |
| `workflow_run` | Yes | On the branch of your setup. |
| Any other event | No | The job fails. |
| `pull_request`, `pull_request_target`, `merge_group` | No | Never supported. |

A workflow started by the `pull_request` event of a fork never has an identity token.

## Privacy and limits

- The output is plain. It cannot be masked in the workflow, because GitHub
  drops a job output that holds a masked value. The logins show in the run log
  of your workflow when your jobs use the output. Logs of a public repository
  are public.
- Anyone who can change your caller file on the branch of your setup can ask
  for any public team of the organization.
- Only public teams are listed. A secret team, a team that does not exist and a
  team that cannot be read are all refused in the same way. The workflow gives
  no reason.
- A team is read twice, before and after its members. If the team changed in
  between (a new id, or it is no longer public), it is refused.
- Limits: 40 teams, 500 members for each team, 2000 members in total. A team
  or a total above a limit fails the job.
  A team counts to the total only after the second read accepts it. A refused
  team adds nothing.
- The workflow reads the members page by page. If a team changes during the
  read, the list can miss a member that moved between pages.
- A login that GitHub gives twice for one team is listed once.
- The workflow prints counts only in its own log. It prints no login.
- Only repositories of `tenstorrent` can call this workflow.

## Masking the logins in your job (`::add-mask::`)

You can reduce how often the logins show in your log. Print one
`::add-mask::<login>` line for each login, as early as you can. This is a
reduction. It is not a protection.

- A mask hides the logins in later steps only. The header of the first step
  that takes the output in still shows the list.
- A mask hides exact strings only. A short login used as a mask also replaces
  the same text in other places of the log.
- This behavior is not tested yet. It is to be confirmed in the first test run.
- A job that masks the logins cannot pass them on in its own job outputs,
  because GitHub drops an output that holds a masked value.
- The workflow cannot do this for you. A mask in the shared workflow is not
  possible: GitHub drops a job output that holds a masked value.

Example for a caller job:

```yaml
  mask:
    needs: members
    runs-on: ubuntu-latest
    permissions: {}
    steps:
      - name: Mask logins
        env:
          TEAMS: ${{ needs.members.outputs.teams }}
        run: |
          jq -r '[.[].members // [] | .[]] | unique | .[]' <<<"$TEAMS" |
            while IFS= read -r login; do
              echo "::add-mask::$login"
            done
```

A mask is per job. Do the masking in each job that uses the output, before
the first step that prints it.

## Failures

| Message | Cause | Action |
|---|---|---|
| `Only repositories of the organization tenstorrent can call this workflow.` | The caller is in another organization. | None. |
| `This event is not supported.` | The event is not in the table above. | Use an allowed event. |
| The run fails at start with a permissions error about `id-token: write` | The calling job does not give `permissions: id-token: write`. | Add the permission to the calling job. |
| `This run has no GitHub identity token. Give the calling job 'permissions: id-token: write'.` | The permission is missing. | Add the permission to the calling job. |
| `The input teams is empty.` or `The input teams must be a JSON array of team slugs. It must not be empty.` | The input is empty, not valid JSON, not an array of strings, or an empty array. | Fix the input. |
| `A team slug is not valid. Use bare lowercase slugs.` | A slug does not match the form. | Fix the slug. |
| `Too many teams. The limit is 40, after removal of duplicates.` | More than 40 teams. | Ask for fewer teams. |
| A sign-in error from the step "Get token" | The setup for your repository is not ready, or the run does not match it (branch, event, caller file, pinned commit). | Ask on your OSPO ticket. |
| `A team has more than 500 members.` or `The teams have more than 2000 members in total.` | A limit. | Ask for fewer or smaller teams. |
| `The token is empty.` | The sign-in gave no token. | Ask on your OSPO ticket. |
| `GitHub answered HTTP <code> to a team read.` | GitHub error or network error on the read of a team. (HTTP 404 and 403 are not a failure. They refuse the team. A 403 with a rate limit is a failure, see below.) | Run the job again. If it fails again, ask on your OSPO ticket. |
| `GitHub answered with a rate limit to a team read.` | GitHub answered HTTP 403 with a rate-limit header (`retry-after`, or `x-ratelimit-remaining: 0`). A 403 whose JSON message has the text "rate limit" counts in the same way. | Run the job again later. If it fails again, ask on your OSPO ticket. |
| `A team read gave an unexpected answer.` | GitHub answered HTTP 200, but the body is empty, has more than one JSON value, or is not one JSON object. | Run the job again. If it fails again, ask on your OSPO ticket. |
| `A member read has too many pages.` | A team read of members did not end at the expected size. | Run the job again. If it fails again, ask on your OSPO ticket. |
| `GitHub answered HTTP <code> to a member read.` | GitHub error or network error. | Run the job again. If it fails again, ask on your OSPO ticket. |
| `A member read gave an unexpected answer.` | GitHub gave a member list in an unexpected form. | Run the job again. If it fails again, ask on your OSPO ticket. |

## Tests

Offline tests of the workflow are in `workflows/tests/team-member-list/`. They
run the real `run:` blocks against a fake `curl`. Run them from the repository
root with `bash workflows/tests/team-member-list/cases.sh`. The workflow
`team-member-list-offline-test.yml` runs them on a pull request. They make no sign-in
and no GitHub API request.

## Releases

Each release has a tag `team-member-list-vX.Y.Z` and an immutable GitHub
release. There is no moving tag such as `v1`. When OSPO publishes a new
release, OSPO also updates the setup of each caller. Move your pin when OSPO
tells you on the ticket.

| Release | Commit |
|---|---|
| `team-member-list-v1.0.0` | To be filled at release. |
