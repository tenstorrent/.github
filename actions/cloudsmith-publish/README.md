# cloudsmith-publish

**Renamed.** This action was named `package-publish`. The release
`package-publish-v1.0.0` stays valid at the old path,
`tenstorrent/.github/actions/package-publish`.

The current release is `cloudsmith-publish-v1.0.0` (commit
`c41f678bb8c7b4b4be479e096e7c416a53b6f2d0`, immutable).

Pin the action to a release tag. The section [Releases](#releases) tells why
this is safe. Never pin a branch name such as `@main`. See also
[What is proven](#what-is-proven-and-what-is-not).

Scans Linux packages (`.deb`, `.rpm`) for secrets with the Cycode CLI. Only
when every file passes, it publishes them to Cloudsmith. The action signs in
to Cloudsmith with the job's GitHub OIDC token. No Cloudsmith key is stored in
GitHub.

The action does these steps, in this order:

1. **prepare**: checks the runner (Linux only), the event and all inputs. It
   finds the files, checks their names and first bytes, and copies each file
   into a private work folder. It records the SHA-256 of each copy. No
   network request.
2. **install**: installs the Cycode CLI 3.28.3 into a new Python virtual
   environment. Every wheel is pinned by SHA-256.
3. **unpack**: unpacks each copy for the scan. The Cycode CLI does not open
   archives. Large text files are cut into pieces that the CLI can scan.
4. **scan**: runs one Cycode secret scan on all unpacked files. A finding, an
   error, or a scan that the action cannot prove stops the action. Nothing
   is published (fail closed).
5. **exchange**: gets the job's OIDC token from GitHub and exchanges it at
   Cloudsmith for a token of the service account (valid 2 hours).
6. **publish**: uploads the scanned copies, checks them at Cloudsmith, makes
   the packages, and waits until Cloudsmith has processed them. All of this
   must end within the 2 hours of the token (see [Limits of the
   publish](#limits-of-the-publish)).

A last step removes the work folder, also after a failure.

With `scan-only: true`, the action stops after step 4 and publishes nothing.

## Usage

```yaml
on:
  push:
    tags: ["v*"]

permissions: {}

jobs:
  publish:
    runs-on: ubuntu-24.04
    permissions:
      contents: read
      id-token: write # for the Cloudsmith OIDC exchange
    steps:
      - uses: actions/checkout@<full commit SHA> # <version>
        with:
          persist-credentials: false
      - run: make packages # writes build/*.deb and build/*.rpm

      - id: publish
        uses: tenstorrent/.github/actions/cloudsmith-publish@cloudsmith-publish-v1.0.0
        with:
          files: |
            build/*.deb
            build/*.rpm
          repository: main
          deb-distributions: |
            ubuntu/jammy
            ubuntu/noble
          rpm-distributions: el/10
          service-account: <Cloudsmith service account slug>
          cycode-client-id: ${{ secrets.CYCODE_CLIENT_ID }}
          cycode-client-secret: ${{ secrets.CYCODE_CLIENT_SECRET }}

      - name: Show what was published
        env:
          PUBLISHED: ${{ steps.publish.outputs.published }}
        run: jq . <<<"$PUBLISHED"
```

Each `.deb` file goes to each entry of `deb-distributions`, and each `.rpm`
file to each entry of `rpm-distributions`. In the sample, each `.deb` file
makes two packages and each `.rpm` file makes one.

Scan only (for example on pull requests, with no publish):

```yaml
      - uses: tenstorrent/.github/actions/cloudsmith-publish@cloudsmith-publish-v1.0.0
        with:
          files: build/*.deb
          scan-only: "true"
          cycode-client-id: ${{ secrets.CYCODE_CLIENT_ID }}
          cycode-client-secret: ${{ secrets.CYCODE_CLIENT_SECRET }}
```

Cycode sign-in with OIDC (no client secret). Leave `cycode-client-secret`
empty: the action asks GitHub for a second OIDC token, with the audience
`cycode-oidc-audience` (default `cycode`), and the Cycode CLI exchanges it
at Cycode. The job needs `id-token: write`, also with `scan-only`. See
[Setup in Cycode](#setup-in-cycode).

```yaml
    permissions:
      contents: read
      id-token: write # Cycode sign-in (and Cloudsmith, when it publishes)
    steps:
      - uses: tenstorrent/.github/actions/cloudsmith-publish@cloudsmith-publish-v1.0.0
        with:
          files: build/*.deb
          scan-only: "true"
          cycode-client-id: ${{ vars.CYCODE_CLIENT_ID }}
          # No cycode-client-secret: OIDC sign-in.
```

A pull request from a fork gets no secrets and no `id-token: write`, so the
scan fails there.

The action refuses the events `pull_request_target` and `workflow_run`. Both
run with the secrets of the repository, and both can run code or use files
from a pull request (also from a fork). Publish from `push` (branch or tag),
`release` or `workflow_dispatch` runs.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `files` | (required) | Paths or glob patterns, one per line, relative to the workspace. Each file must be inside the workspace, also after symbolic links (an absolute path, a `../` path or a link to a file outside is refused). `**` matches folders at any depth. Each file must end in `.deb` or `.rpm` and have only letters, digits and `. _ + ~ -` in its name. A pattern that matches no file is an error. At most 100 files. |
| `repository` | | Slug of the Cloudsmith repository, for example `example`. Required unless `scan-only`. |
| `deb-distributions` | | Distributions for every `.deb` file: `<distro>/<version>`, one per line or separated by commas. For example `ubuntu/jammy`, `ubuntu/noble`, `any-distro/any-version`. Required when there is a `.deb` file (not for `scan-only`). |
| `rpm-distributions` | | As above, for every `.rpm` file. For example `el/10`, `fedora/41`, `fedora/42`, `any-distro/any-version`. |
| `service-account` | | Slug of the Cloudsmith service account. Required unless `scan-only`. |
| `cloudsmith-org` | `tenstorrent` | Slug of the Cloudsmith org (workspace). |
| `oidc-audience` | `https://github.com/tenstorrent` | Audience (`aud`) of the OIDC token for Cloudsmith. |
| `republish` | `false` | `true`: a package with the same name and version replaces the one in the repository. `false`: it fails as a duplicate. |
| `scan-only` | `false` | `true`: scan and publish nothing. Needs no Cloudsmith input. Needs `id-token: write` only for the Cycode OIDC sign-in (when `cycode-client-secret` is empty). |
| `sync-timeout-seconds` | `600` | Time (30 to 3600) to wait until Cloudsmith has processed all packages. |
| `cycode-client-id` | | Client ID of the Cycode service account. Always required (the scan cannot be turned off). From a secret or a variable. |
| `cycode-client-secret` | | Client secret of the Cycode service account. Empty: OIDC sign-in to Cycode with the job's GitHub token (needs `id-token: write`). |
| `cycode-oidc-audience` | `cycode` | Audience (`aud`) of the GitHub OIDC token for the Cycode sign-in. Used only when `cycode-client-secret` is empty. Must match the Cycode service account, and must differ from `oidc-audience`. |
| `cycode-api-url` | `https://api.cycode.com` | `https://api.cycode.com` (US tenant) or `https://api.eu.cycode.com` (EU tenant). No other value. |

Why two distribution inputs: the distribution names of the two formats are
different (`ubuntu/noble` is for `.deb`, `el/10` is for `.rpm`). Two inputs
let one call publish both formats, and each file goes only to the
distributions of its format. The file names do not show the distribution, so
the caller must name them.

Cycode sign-in: with `cycode-client-secret` set, the CLI signs in with the
client ID and the client secret. With it empty, the CLI signs in with the
client ID and a GitHub OIDC token of the job (`CYCODE_CLIENT_ID` and
`CYCODE_ID_TOKEN`, Cycode CLI 3.8.0 and later). This token is a second token,
separate from the Cloudsmith token, with the audience
`cycode-oidc-audience`. It is masked, and it is only in the environment of
the CLI, never in argv, a file or the log. The scan stays fail closed in both
modes: a sign-in error (the CLI exits 0 with `auth_error`) stops the action.

## Outputs

| Output | Description |
| --- | --- |
| `published` | JSON list of the packages that Cloudsmith has processed. Each entry: `file`, `sha256`, `format`, `distribution`, `repository` (`<org>/<repository>`), `package` (Cloudsmith `slug_perm`), `url`. `[]` in scan-only mode and when nothing was published. Also set when the publish step fails: after a failed create request, the action still waits for the packages made before it, and lists those that Cloudsmith processed. |
| `scan-status` | Result of the secret scan: `clean`, `found` (secrets found) or `error` (the scan did not run, or its result cannot be proven). Empty when an earlier step failed and the scan did not start. |
| `scan-findings` | Number of secrets that the scan found, when `scan-status` is `found` (also when the scan had errors as well). `0` when `scan-status` is `clean` or `error`. Empty when the scan did not start. |
| `failed-step` | `prepare`, `install`, `unpack`, `scan`, `exchange` or `publish`. Empty when the action succeeds. |

The action sets no environment variable for the job and adds nothing to
`PATH`.

## Setup in Cloudsmith (admin)

A Cloudsmith org Owner or Manager does this one time for each publishing
workflow.

1. **Service account.** Make a service account (Settings, Services). The
   action does not use its API key: it gets a new token for each run.
2. **Write on the repository.** Give the service account Write on the
   target repository (Repository settings, Access Control). Write is enough
   to upload. With `republish: true`, the repository setting for replacing
   packages must also allow Write (in `main` and `testing` this is
   `replace_packages: Write`).
3. **OIDC provider.** Settings, Authentication, OpenID Connect
   (`https://app.cloudsmith.com/<org>/settings/authentication/openid`):
   - Provider URL: `https://token.actions.githubusercontent.com`
   - Required claims: set claims that name the publishing workflow, not only
     the org. Without claims, any GitHub workflow that knows the service
     account slug gets a token. Recommended:
     - `repository`: for example `tenstorrent/tt-metal`
     - `job_workflow_ref`: for example
       `tenstorrent/tt-metal/.github/workflows/release.yml@refs/heads/main`
       (for a tag push, the ref part is the tag)
     - `aud`: `https://github.com/tenstorrent` (or the value of
       `oidc-audience`). Always require `aud`. The Cycode service account
       must require its own, other `aud` (see below): then a token for
       one service is not valid at the other. The action refuses the same
       value for `oidc-audience` and `cycode-oidc-audience`.
     - optional `ref` (for example `refs/heads/main`) or `environment`.
     Check in Cloudsmith whether a claim value can be a pattern (for example
     for many tags). This README does not assume it.
   - Service accounts: the service account of step 1.

When the exchange fails, the job summary shows the claim values of that run.
Give them to the Cloudsmith admin.

The test workflow in `tenstorrent/scratch-package-publish`
(`.github/workflows/publish-test.yml`) publishes test packages (names
`scratch-test-*`) to the public repository `testing` with the service
account `tt-github-action`. Its OIDC provider requires `repository` and
`repository_owner`. A manual run (`workflow_dispatch`) on `main` has these
claims:

| Claim | Value |
| --- | --- |
| `iss` | `https://token.actions.githubusercontent.com` |
| `aud` | `https://github.com/tenstorrent` |
| `repository` | `tenstorrent/scratch-package-publish` |
| `repository_owner` | `tenstorrent` |
| `ref` | `refs/heads/main` |
| `job_workflow_ref` | `tenstorrent/scratch-package-publish/.github/workflows/publish-test.yml@refs/heads/main` |

## Setup in Cycode

Make a Cycode service account that can run secret scans. For an EU tenant,
set `cycode-api-url: https://api.eu.cycode.com`. Then use one of the two
sign-in modes:

- **Client secret:** store the client ID and the client secret as secrets of
  the calling repository (for example `CYCODE_CLIENT_ID` and
  `CYCODE_CLIENT_SECRET`).
- **OIDC (no stored secret):** in the service account, enable OIDC with:

  | Field | Value |
  | --- | --- |
  | Issuer (`iss`) | `https://token.actions.githubusercontent.com` |
  | Audience (`aud`) | `cycode` (or the value of `cycode-oidc-audience`) |
  | Claim `repository_owner` | `tenstorrent` |
  | Claim `repository` | `tenstorrent/<repository>` (the calling repository) |

  Always require the `aud` claim, with a value that differs from the
  Cloudsmith audience: then a token for Cloudsmith is not valid at Cycode,
  and the reverse. More claims (for example `ref` or `job_workflow_ref`)
  make the rule tighter. Store only the client ID (a secret or a variable). The job needs
  `permissions: id-token: write`. When Cycode refuses the token, the log of
  the scan step shows the claims of the token (not the token).

## Runner requirements

- Linux (GitHub-hosted `ubuntu-22.04` and `ubuntu-24.04`, or a Linux
  self-hosted runner). Other systems fail in `prepare` with a clear message.
- `python3` 3.10 or newer with `venv` (Ubuntu package `python3-venv`),
  `jq`, and coreutils `timeout`.
- For `.deb` files: `dpkg-deb`. For `.rpm` files: `rpm2cpio` and `rpm`
  (Ubuntu package `rpm` gives both). For publishing: `curl`.
- Network: `pypi.org` and `files.pythonhosted.org` (the pinned wheels), the
  Cycode API and its upload storage, `api.cloudsmith.io` and
  `upload.cloudsmith.io`, and the GitHub OIDC service. Proxy settings of the
  job (`HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY`) and CA settings
  (`SSL_CERT_FILE`, `SSL_CERT_DIR`, `REQUESTS_CA_BUNDLE`) are passed to the
  Cycode CLI. pip reads its own settings (for example `PIP_INDEX_URL`); the
  hashes decide what it installs.
- Disk: one copy of each package, plus its unpacked files (large text files
  a little more, because the pieces overlap; at most 8 GiB for each part of
  a package).

The action does not install system packages. If a tool is missing,
`prepare` names it and the Ubuntu package that gives it.

## The scan and its limits

What the scan sees:

| Format | Folder in the scan | Content |
| --- | --- | --- |
| `.deb` | `control/` | control files and install scripts (`dpkg-deb --ctrl-tarfile`) |
| `.deb` | `data/` | files that the package installs (`dpkg-deb --fsys-tarfile`) |
| `.deb` | `signatures/` | the `_gpg*` members (signatures), if the `.deb` has any |
| `.rpm` | `payload/` | files that the package installs (`rpm2cpio`) |
| `.rpm` | `header/rpm-header.txt` | header text: information, change log, install scripts and triggers (`rpm -qp --info --changelog --scripts --triggers --filetriggers`); always handled as text (made UTF-8), never as binary |

Before `dpkg-deb`, the action reads the member list of each `.deb`. A member
other than `debian-binary`, `control.tar*`, `data.tar*` and `_gpg*` (or a
second `control.tar*` or `data.tar*`) stops the action: `dpkg-deb` would not
give that member to the scan. `dpkg-deb` also does not give the `_gpg*`
members to the scan, so the action writes them to `signatures/`. (They are
signatures of signed packages, for example from `debsigs`, so the action
does not refuse them.) Data after the end of the tar or cpio stream (other
than zero bytes) also stops the action, and so does a sparse tar member
(`dpkg-deb` does not make them). One part of a package can give at
most 8 GiB (bytes read, with unpacked `.gz` data) and write at most 8 GiB;
more stops the action.

How the unpack helps the CLI. These rules change only the copies for the
scan, never the published files:

- **Text is always UTF-8 for the scan.** The Cycode CLI 3.28.3 reads each
  file as strict UTF-8. With `--stop-on-error`, which the action uses, one
  file that is not valid UTF-8 stops the whole scan (`Failed to read
  file`). So the action writes text in UTF-8: UTF-16 or UTF-32 with a byte
  order mark (BOM) is decoded by its BOM, and in other text each byte that
  is not part of valid UTF-8 is read as Latin-1 (ISO 8859-1). Valid UTF-8
  stays the same. This lets packages with Latin-1 files (for example man
  pages and copyright files) pass the scan.
- **Large text files are cut into pieces.** The Cycode CLI skips files over
  5,000,000 bytes. A larger text file (as UTF-8) is written as pieces
  `<name>~part-001`, `~part-002`, ... of at most 4,000,000 bytes. Each cut
  is between two characters. Each piece starts at least 64 KiB before the
  end of the piece before it, so a secret of up to 64 KiB on a boundary is
  whole in one piece.
- **Single `.gz` files are unpacked.** A file `*.gz` (not `*.tar.gz`) of at
  most 64 MiB is unpacked to `<name>~gunzip` (at most 256 MiB unpacked). A
  larger or broken `.gz` stays as it is, and is listed as not scanned.

Limits. Read these before you trust a clean result:

- **The Cycode CLI skips binary files.** A secret in a compiled program or
  library is not found. The log gives the number of binary files. A binary
  file over 5,000,000 bytes is not unpacked; the log lists it and the
  action writes a warning. A piece of a large text file, or the output of
  a `.gz` file, that the CLI sees as binary (for example a piece that
  starts with zero bytes, or a tar file in a `.gz`) is also not scanned;
  the log lists it and the action writes a warning.
- **Archives in a package are not opened.** `.zip`, `.jar`, `.whl`,
  `.tar.*`, `.tgz`, `.xz`, `.bz2`, `.zst`, `.7z` and other compressed or
  archive files in a package are binary to the CLI, so their content is not
  scanned (only single `.gz` files are unpacked, see above). The log lists
  them and the action writes a warning.
- **Some text encodings are binary to the CLI.** UTF-16 and UTF-32 text
  without a byte order mark (BOM) has zero bytes, so the CLI skips it. (With
  a BOM, the action writes it as UTF-8, see above.) A file that starts with
  a UTF-16 or UTF-32 BOM is decoded with that encoding to its end: text in
  another encoding later in the file (for example ASCII) becomes wrong
  characters in the scan copy, and the scan cannot find a secret in it.
  Text in which most bytes
  are above 127 (for example much CJK text) can also look binary to the
  CLI.
- The Cycode CLI skips some file types by name, for example images, `.css`,
  `.lock` and `.pdf`. The Cycode tenant can also exclude paths.
- Symbolic links, hard links, devices and FIFOs are not unpacked. The data
  of a hard link is in its first copy, so it is scanned.
- Files named `.gitignore` or `.cycodeignore`, and folders named `.git` or
  `.cycode`, get the suffix `~cloudsmith-publish`. Then a package cannot hide
  its own files from the scan, and the content of these files is scanned.
- **OIDC sign-in and long scans.** In OIDC mode, the CLI exchanges the
  GitHub token for a Cycode access token at the start. If a scan lasts
  longer than that access token, the CLI asks again with the same GitHub
  token, which can have ended by then (GitHub tokens are valid for a short
  time). Then the scan fails with an auth error, and the action stops (fail
  closed). Run the job again, or use the client-secret mode for very large
  scans.
- The scan finds secrets only. It does not look for malware or
  vulnerabilities.
- **The Cycode CLI sends the content of the scanned files to Cycode.**

The output `scan-status` gives the result (`clean`, `found` or `error`), and
`scan-findings` the number of findings.

Fail closed: the Cycode CLI exits with code 0 also for some errors (for
example a wrong client secret, a time-out or an upload error). The action
does not trust the exit code alone. The scan passes only when all of these
are true: exit code 0, a scan result with an empty error list, no
detection, and at least one scan ID. Anything else stops the action.

The CLI runs with a clean environment (only `PATH`, the proxy and CA
settings, a new empty `HOME`, and the Cycode values). A job variable such as
`CYCODE_API_URL`, or a file in the home folder, cannot change the scan.
A finding is listed by package, file and line, never with its value.

## Tool pins

- **Cycode CLI: pip with a hash lock.** `cycode-requirements.txt` pins
  `cycode==3.28.3` and all its dependencies, each with its SHA-256. The
  install uses `--require-hashes --no-deps --only-binary=:all:`: pip installs
  exactly these wheels or fails, resolves nothing at run time, and builds no
  source package. The wheel of `cycode` 3.28.3 has the SHA-256
  `c7e04a98c53649b6a68a6b1bc229535ebab95ae3b707e550bb034755d9ff6a25`.
  Why not the Docker image (`cycodehq/cycode_cli` by digest): the image
  needs a Docker daemon in the job. Jobs that run in a container on
  self-hosted runners often have none. The image also comes from Docker
  Hub (pull limits), and it runs as another user, which cannot read all
  unpacked files. pip needs only `python3` with `venv`.
  The `pip` program that does the install comes from the runner's Python
  (`ensurepip`); it is not pinned, but it cannot change what is installed.
- **Cloudsmith: no CLI.** The action calls the Cloudsmith API with `curl`
  and `jq`. These are on the runner. This removes a second Python tool and
  its dependencies from the publish path. The requests are the same that
  `cloudsmith push` sends: upload, check (`validate-upload`), create, and
  status.

## Limits of the publish

The Cloudsmith token from the exchange is valid for 2 hours. The publish
step uploads, checks, makes the packages and waits for Cloudsmith with this
one token. A very large publish (many or very large files, a slow network,
or a long Cloudsmith queue) can take longer. Then Cloudsmith refuses the
next requests, and the step fails. A status answer 4xx other than 429
stops the wait at once; output `published` lists the packages that were
processed before. Split a very large publish into more jobs.

## Failures

| `failed-step` | Typical cause | Fix |
| --- | --- | --- |
| `prepare` | Not a Linux runner; event `pull_request_target` or `workflow_run`; an input is wrong; no file matches; a file is not a real `.deb`/`.rpm`; a tool is missing; no `id-token: write` (for Cloudsmith, or for the Cycode OIDC sign-in) | Read the error. It names the input or tool and the fix. |
| `install` | No access to PyPI; no wheel for this Python version or CPU; a hash mismatch | Check the network to `pypi.org`. A hash mismatch means a changed file: report it to OSPO. |
| `unpack` | A broken package; a name with `..` in the package; an extra member in a `.deb`; data after the end of the archive | Check the build of the package. |
| `scan` | A secret was found; wrong Cycode credentials or tenant (`auth_error`); OIDC token refused by Cycode (issuer, audience or claims do not match); Cycode not reachable; scan longer than 60 minutes | For a finding: remove the secret from the package and rotate it, or ask the Cycode admins about a false positive. For other errors: check the secrets and `cycode-api-url`, then run the job again. |
| `exchange` | No OIDC provider in Cloudsmith; the claims do not match this run; the service account is not in the provider | Give the claim table from the job summary to the Cloudsmith admin. |
| `publish` | No Write on the repository (403); wrong repository (404); a wrong distribution (refused at the check); a duplicate without `republish`; Cloudsmith did not process a package in time; the token ended (2 hours) | Read the error. A failure in the upload or check publishes nothing. A failure after that can leave some packages: output `published` lists those that Cloudsmith processed. |

## What is proven and what is not

Proven live, in four runs of `tenstorrent/scratch-package-publish`
(GitHub-hosted `ubuntu-24.04`, 2026-12-15 and 2026-12-23). Each run had the
same 6 jobs, and all jobs passed. The three runs of 2026-12-15 are from before
the rename, so they used the name `package-publish`. The run of 2026-12-23
used the release tag `cloudsmith-publish-v1.0.0`:

| Run | Action ref | Cycode service account |
|---|---|---|
| [49430733963](https://github.com/tenstorrent/scratch-package-publish/actions/runs/49430733963) | branch, commit `4f0c439` | one repository (claims `repository_owner` and `repository`) |
| [49434323284](https://github.com/tenstorrent/scratch-package-publish/actions/runs/49434323284) | branch, commit `1573086` | all repositories (claim `repository_owner` only) |
| [49436755100](https://github.com/tenstorrent/scratch-package-publish/actions/runs/49436755100) | `@package-publish-v1.0.0` (commit `9a8a5ae`) | all repositories (claim `repository_owner` only) |
| [51375965549](https://github.com/tenstorrent/scratch-package-publish/actions/runs/51375965549) | `@cloudsmith-publish-v1.0.0` (commit `c41f678`) | all repositories (claim `repository_owner` only) |

All runs used the **Cycode OIDC sign-in** (no secret
`CYCODE_CLIENT_SECRET`; each job log has the line `Cycode sign-in with OIDC:
client ID and the job's OIDC token (iss=..., aud=cycode, ...)`). They prove:

- Cycode OIDC sign-in with a real service account (issuer, `aud` `cycode`),
  both for a service account of one repository and for a service account of
  all repositories of the organization.
- Real Cycode scans: a clean result with a scan ID, and real findings that
  stop the action (`scan-status` `found`). A private key made at run time
  was found in each of these places: a small `.pem` file, only piece 2 of a
  7 MB UTF-8 text file (`~part-002`), a single `.gz` file (`~gunzip`), and
  the `%changelog` of an `.rpm` (`header/rpm-header.txt`).
- A Latin-1 file and a UTF-16 file with a BOM in every package did not stop
  the scan.
- The Cloudsmith OIDC exchange (provider with the claims `repository` and
  `repository_owner`), the upload with `Content-Sha256` and the header
  `X-Api-Key: Bearer <token>`, `validate-upload`, the create request, the
  status wait, and the output `published`: one `.deb` to `ubuntu/jammy` and
  `ubuntu/noble`, one `.rpm` to `el/10`, all `Completed` in Cloudsmith.
- `scan-only` with OIDC sign-in publishes nothing.
- No token and no key text is in the job logs.

Proven offline (in `.github/workflows/cloudsmith-publish-test.yml` and on
Ubuntu 22.04 and 24.04 containers):

- Input checks, glob rules, the plan, and the copies with their SHA-256.
- Unpack of real `.deb` files (`dpkg-deb --build`) and real `.rpm` files
  (`rpmbuild`), with control files, payload and the rpm header text; and
  the rules with crafted archives (links, `..`, FIFOs, ignore files, large
  text files in pieces cut between characters, Latin-1 and UTF-16 text,
  binary pieces, large binary files, `.gz` files, nested archives, data
  after the end, extra and `_gpg*` `.deb` members, the 8 GiB limit with a
  lower test limit).
- The file reader of the Cycode CLI 3.28.3 (`get_relevant_documents` with
  `stop_on_error`, called directly): a Latin-1 file and a UTF-16 file with
  a BOM stop it with `Failed to read file`; the same files after the unpack
  are read.
- The install of the pinned Cycode CLI 3.28.3 with `--require-hashes` on
  Python 3.10 (Ubuntu 22.04, x86_64) and 3.12 (Ubuntu 24.04, x86_64 and
  arm64).
- The real Cycode CLI 3.28.3 with a wrong client secret exits 0 with an
  `auth_error`; the scan step fails on it.
- The scan decision with a fake CLI (clean, findings, soft-fail errors, no
  output, no scan ID, broken detections), the outputs `scan-status` and
  `scan-findings`, the clean environment, and the mask of the secret.
- The OIDC exchange and the publish requests with a fake `curl`: URLs,
  bodies, headers, masks, the order (all checks before the first create),
  a failed create after other creates, a 4xx status answer, and the outputs.
- Both Cycode sign-in modes with a fake CLI and a fake token service.

Not proven yet:

- The Cycode client-secret mode against the real Cycode service (the live
  runs used OIDC).
- Failure paths against the real services: Cycode refusing an OIDC token,
  a duplicate package without `republish`, a Cloudsmith token that ends
  after 2 hours, a Cycode access token that ends during a long OIDC scan.
- Whether a claim value in Cloudsmith can be a pattern.
- A self-hosted runner, and a job that runs in a container.
- Packages with very many files or very large files.

The live test is `publish-test.yml` in `tenstorrent/scratch-package-publish`.
It needs the Cloudsmith setup above and the Cycode client ID. Delete its
test packages in `testing` after a run.

## Releases

Each release has a tag with the action name as prefix:
`cloudsmith-publish-vX.Y.Z`. The repository holds several actions, so the
prefix is needed. There is no moving major tag such as `v1`.

Pin the release tag. Do not pin a branch name such as `@main`: a branch
moves.

```yaml
uses: tenstorrent/.github/actions/cloudsmith-publish@cloudsmith-publish-v1.0.0
```

Pinning the tag is safe because releases of this repository are immutable. A
release tag cannot be moved or deleted, so the tag always names the same code.

Use the tag of the action that you call. A tag of another action in this
repository (for example `vault-secrets-vX.Y.Z`) is not a release of this
action.

| Release | Commit | Use it with |
|---|---|---|
| [`cloudsmith-publish-v1.0.0`](https://github.com/tenstorrent/.github/releases/tag/cloudsmith-publish-v1.0.0) | `c41f678bb8c7b4b4be479e096e7c416a53b6f2d0` | `tenstorrent/.github/actions/cloudsmith-publish` |
| [`package-publish-v1.0.0`](https://github.com/tenstorrent/.github/releases/tag/package-publish-v1.0.0) | `9a8a5ae8146de1994a25301ea4946aae13948a7a` | `tenstorrent/.github/actions/package-publish` (old name) |

`cloudsmith-publish-v1.0.0` has the same code as `package-publish-v1.0.0`,
with the names changed. `package-publish-v1.0.0` stays valid at the old path.

New releases are listed on the
[Releases page](https://github.com/tenstorrent/.github/releases). To see the
commit of a release, run
`gh api repos/tenstorrent/.github/commits/cloudsmith-publish-v1.0.0 --jq .sha`.
This gives the commit also when the tag is an annotated tag.

## Maintaining

- **Update the Cycode CLI:** change the version in the command in the
  header of `cycode-requirements.txt` and in `install-cycode.sh`
  (`CYCODE_VERSION`), make the file again with the command in its header,
  and run the offline tests and a `scan-only` run. Read the release notes
  for changes to the JSON output and exit codes.
- **Tests:** `bash actions/cloudsmith-publish/test/<name>-cases.sh` for
  `static`, `prepare`, `unpack`, `scan`, `exchange` and `publish`. They need
  Linux with bash 4 or newer, `python3`, `jq`, `dpkg-deb`, `rpmbuild` (Ubuntu
  package `rpm`) and `ruby` (static checks).
- **Releases:** tags `cloudsmith-publish-vX.Y.Z`, see [Releases](#releases).
  Update this README (the current release, the samples, the table of
  releases) after the release is published.
