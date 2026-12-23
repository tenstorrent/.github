# Tests of the team-member-list workflow

Offline tests of `.github/workflows/team-member-list.yml`.

## Run

From the repository root:

```bash
bash workflows/tests/team-member-list/cases.sh
```

The script can take a path of the workflow file as its first argument. The
last line is `Cases run: N. Checks passed: P. Checks failed: F. Skipped: S.`
The exit code is 1 if a check fails. A skipped check is not a pass and not a
failure.

Needs `bash`, `jq` and `python3` (standard library only). It uses `actionlint`
and `ruby` only if they are installed. Without them, the cases that need them
print `SKIP`. Without `ruby`, the YAML check A02 uses only the test
extractor (a weaker check). The CI workflow `.github/workflows/team-member-list-offline-test.yml`
does not install them.

## What it tests

- `wfcheck.py` takes the real `run:` blocks out of the workflow file. The
  script runs them with `bash -eo pipefail` against a fake `curl`
  (`stub/curl`). The fake `curl` answers from fixtures in `fixtures/`.
- Guard step: events, owner, identity token, input form, slug form, limits,
  de-duplication.
- Read step: paging, refused teams (404, 403, secret, bad fields), second team
  read, error classes, rate limit, size caps, output form.
- Revoke and output steps, and the log lines (counts only).
- Static checks: trigger, permissions, pinned actions, CODEOWNERS lines, the
  examples and the failure messages of `workflows/team-member-list.md`.
- Locale: byte rules for slugs and logins.

## What it does not prove

- No real sign-in and no real identity token.
- No real GitHub API: the answers come from the fixtures. A change in the real
  API is not seen.
- No real `curl`: the options of `curl` are only checked as text.
- It does not run the workflow on a GitHub runner as a called workflow.

Logins in the fixtures are `example-user-N`. The token is a dummy string.
