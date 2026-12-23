#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016 # ok never fails; backticks are Markdown.
# Test helper for .github/workflows/cloudsmith-publish-test.yml. Not used by the action.
# Runs prepare.sh directly, without GitHub. Checks:
#   - the runner (Linux only), the event (pull_request_target and
#     workflow_run refused) and
#     each input rule, each with its own message;
#   - globs ('**'), no match, duplicate names, extensions, first bytes;
#   - files only inside the workspace: an absolute path, a '../' path and a
#     symbolic link to a file outside are refused; a link inside is read;
#   - per-format distributions: each file to each distribution of its format;
#   - copies in a private work folder with the SHA-256 of each copy;
#   - scan-only needs no Cloudsmith input and no OIDC;
#   - Cycode sign-in: client secret, or (secret empty) OIDC with the audience
#     cycode-oidc-audience, which must differ from oidc-audience; OIDC
#     sign-in needs id-token: write, also in scan-only mode;
#   - a missing tool (rpm2cpio) and a missing id-token permission;
#   - the script makes no network request (the fake curl is never called).
set -euo pipefail
# shellcheck source=helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

prepare="$action/prepare.sh"
ws="$work/ws"
mkdir -p "$ws/out/deb" "$ws/out/rpm" "$ws/other"
make_deb "$ws/out/deb/tool_1.0-1_amd64.deb"
make_rpm "$ws/out/rpm/tool-1.0-1.x86_64.rpm"
make_deb "$ws/other/tool_1.0-1_amd64.deb"
printf 'not a package\n' >"$ws/out/fake_1.0_amd64.deb"
make_deb "$ws/out/bad name.deb"
printf 'x' >"$ws/out/tool.tar.gz"
mkdir -p "$work/outside" "$ws/links"
make_deb "$work/outside/away_1.0_all.deb"
ln -s "$work/outside/away_1.0_all.deb" "$ws/links/away_1.0_all.deb"
ln -s ../out/deb/tool_1.0-1_amd64.deb "$ws/links/inside_1.0_all.deb"
ln -s "$work/outside/missing_1.0_all.deb" "$ws/links/broken_1.0_all.deb"

# Stubs for the unpack tools, so that the tool check passes on any host.
for t in dpkg-deb rpm2cpio rpm; do
  printf '#!/bin/sh\nexit 0\n' >"$work/bin/$t"
  chmod +x "$work/bin/$t"
done
command -v timeout >/dev/null 2>&1 || { printf '#!/bin/sh\nexit 0\n' >"$work/bin/timeout"; chmod +x "$work/bin/timeout"; }

# run_prepare [VAR=value ...]: runs prepare.sh with valid inputs, changed by
# the arguments. Sets rc, log, outputs (the GITHUB_OUTPUT text) and wdir.
run_prepare() {
  local all="$work/all" out="$work/out.txt"
  : >"$all"; : >"$out"; : >"$work/summary"
  rm -rf "$work/rt"; mkdir -p "$work/rt"
  reset_fake
  rc=0
  env -i PATH="${TEST_PATH:-$work/bin:$PATH}" HOME="$work" \
    RUNNER_OS=Linux RUNNER_TEMP="$work/rt" GITHUB_WORKSPACE="$ws" \
    GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$work/summary" \
    ACTIONS_ID_TOKEN_REQUEST_URL='https://token.invalid/oidc?api-version=2.0' \
    EVENT_NAME=push \
    IN_FILES=$'out/deb/*.deb\nout/rpm/*.rpm' \
    IN_REPOSITORY=example IN_SERVICE_ACCOUNT=gha-cloudsmith-publish-test \
    IN_DEB_DISTRIBUTIONS=$'ubuntu/jammy\nubuntu/noble' IN_RPM_DISTRIBUTIONS=el/10 \
    IN_CLOUDSMITH_ORG=tenstorrent IN_OIDC_AUDIENCE=https://github.com/tenstorrent \
    IN_REPUBLISH=false IN_SCAN_ONLY=false IN_SYNC_TIMEOUT=600 \
    IN_CYCODE_CLIENT_ID=dummy-client-id IN_CYCODE_SECRET_SET=true \
    IN_CYCODE_API_URL=https://api.cycode.com IN_CYCODE_OIDC_AUDIENCE=cycode \
    "${fake_env[@]}" \
    "$@" \
    bash "$prepare" >>"$all" 2>&1 || rc=$?
  outputs="$(cat "$out")"
  log="$(cat "$all")"$'\n'"$outputs"
  wdir="$(sed -n 's/^work-dir=//p' "$out")"
}

# expect_fail <case> <text> [VAR=value ...]
expect_fail() {
  local name="$1" text="$2"; shift 2
  run_prepare "$@"
  expect_rc "$name" 1
  expect_has "$name" "$text"
}

# ── Valid calls ────────────────────────────────────────────────────────────
run_prepare
expect_rc valid 0
expect_has valid "publish=true"
expect_has valid "cycode-app-url=https://app.cycode.com"
expect_has valid $'\ncycode-auth=secret\n'
expect_has valid "Cycode sign-in: client ID and client secret."
plan="$wdir/plan.json"
if [ -f "$plan" ]; then
  got="$(jq -c '[(.files | length), (.uploads | map("\(.name)@\(.distribution)") | sort)]' "$plan")"
  want='[2,["tool-1.0-1.x86_64.rpm@el/10","tool_1.0-1_amd64.deb@ubuntu/jammy","tool_1.0-1_amd64.deb@ubuntu/noble"]]'
  [ "$got" = "$want" ] && ok || bad "valid: plan uploads $got, expected $want"
  copy="$(jq -r '.files[] | select(.format == "deb") | .path' "$plan")"
  sha="$(jq -r '.files[] | select(.format == "deb") | .sha256' "$plan")"
  case "$copy" in "$wdir"/files/*) ok ;; *) bad "valid: the copy is not in the work folder: $copy" ;; esac
  [ -f "$copy" ] && [ "$(sum256 "$copy")" = "$sha" ] \
    && ok || bad "valid: the SHA-256 of the copy does not agree with the plan"
  perm="$(stat -c %a "$wdir" 2>/dev/null || stat -f %Lp "$wdir")"
  [ "$perm" = 700 ] && ok || bad "valid: the work folder has mode $perm, not 700"
  [ "$(jq -r '.republish, .scan_only' "$plan" | tr '\n' ' ')" = "false false " ] && ok || bad "valid: republish/scan_only in the plan"
else
  bad "valid: no plan.json"
fi
summary_text="$(cat "$work/summary")"
[[ "$summary_text" == *'`ubuntu/jammy`, `ubuntu/noble`'* ]] && ok || bad "valid: the job summary does not list the distributions"

run_prepare IN_FILES='out/**/tool_*.deb' IN_RPM_DISTRIBUTIONS=
expect_rc "globstar" 0
[ "$(jq '.files | length' "$wdir/plan.json" 2>/dev/null)" = 1 ] && ok || bad "globstar: expected 1 file (the deb under out/deb)"

run_prepare IN_FILES=$'out/deb/tool_1.0-1_amd64.deb\nout/deb/*.deb' IN_RPM_DISTRIBUTIONS=
expect_rc "same file twice" 0
[ "$(jq '.files | length' "$wdir/plan.json" 2>/dev/null)" = 1 ] && ok || bad "same file twice: expected one entry"

run_prepare IN_DEB_DISTRIBUTIONS='ubuntu/jammy, ubuntu/noble any-distro/any-version'
expect_rc "list with commas and blanks" 0
[ "$(jq '[.uploads[] | select(.format == "deb")] | length' "$wdir/plan.json" 2>/dev/null)" = 3 ] && ok || bad "list with commas and blanks: expected 3 deb uploads"

run_prepare IN_SCAN_ONLY=true IN_REPOSITORY= IN_SERVICE_ACCOUNT= IN_DEB_DISTRIBUTIONS= IN_RPM_DISTRIBUTIONS= ACTIONS_ID_TOKEN_REQUEST_URL=
expect_rc "scan-only" 0
expect_has "scan-only" "publish=false"
expect_has "scan-only" "publishes nothing"
[ "$(jq '.uploads | length' "$wdir/plan.json" 2>/dev/null)" = 0 ] && ok || bad "scan-only: the plan has uploads"

run_prepare IN_CYCODE_API_URL=https://api.eu.cycode.com
expect_has "EU tenant" "cycode-app-url=https://app.eu.cycode.com"

# Cycode sign-in with OIDC: the client secret is empty.
run_prepare IN_CYCODE_SECRET_SET=false
expect_rc "cycode oidc" 0
expect_has "cycode oidc" $'\ncycode-auth=oidc\n'
expect_has "cycode oidc" $'\ncycode-oidc-audience=cycode'
expect_has "cycode oidc" "Cycode sign-in: client ID and the job's OIDC token (audience 'cycode')"
run_prepare IN_CYCODE_SECRET_SET=false IN_CYCODE_OIDC_AUDIENCE=https://cycode.example/aud
expect_rc "cycode oidc, other audience" 0
expect_has "cycode oidc, other audience" $'\ncycode-oidc-audience=https://cycode.example/aud'
run_prepare IN_CYCODE_SECRET_SET=false IN_SCAN_ONLY=true IN_REPOSITORY= IN_SERVICE_ACCOUNT= IN_DEB_DISTRIBUTIONS= IN_RPM_DISTRIBUTIONS=
expect_rc "cycode oidc, scan-only" 0
expect_fail "cycode oidc, scan-only, no id-token" "the job has no OIDC token for the Cycode sign-in. cycode-client-secret is empty" \
  IN_CYCODE_SECRET_SET=false IN_SCAN_ONLY=true IN_REPOSITORY= IN_SERVICE_ACCOUNT= IN_DEB_DISTRIBUTIONS= IN_RPM_DISTRIBUTIONS= ACTIONS_ID_TOKEN_REQUEST_URL=
expect_fail "cycode oidc, no id-token" "Add 'permissions: id-token: write' to this job (and 'contents: read' if the job checks out code), or pass cycode-client-secret." \
  IN_CYCODE_SECRET_SET=false ACTIONS_ID_TOKEN_REQUEST_URL=
expect_fail "cycode oidc, bad audience" "cycode-oidc-audience must be" IN_CYCODE_SECRET_SET=false 'IN_CYCODE_OIDC_AUDIENCE=a b'
expect_fail "cycode oidc, empty audience" "cycode-oidc-audience must be" IN_CYCODE_SECRET_SET=false IN_CYCODE_OIDC_AUDIENCE=
expect_fail "cycode oidc, same audience as Cloudsmith" "cycode-oidc-audience and oidc-audience are both 'https://github.com/tenstorrent'" \
  IN_CYCODE_SECRET_SET=false IN_CYCODE_OIDC_AUDIENCE=https://github.com/tenstorrent
expect_fail "cycode oidc, same audience, scan-only" "must have different audiences" \
  IN_CYCODE_SECRET_SET=false IN_CYCODE_OIDC_AUDIENCE=cycode IN_OIDC_AUDIENCE=cycode IN_SCAN_ONLY=true IN_REPOSITORY= IN_SERVICE_ACCOUNT= IN_DEB_DISTRIBUTIONS= IN_RPM_DISTRIBUTIONS=
run_prepare IN_CYCODE_OIDC_AUDIENCE=https://github.com/tenstorrent
expect_rc "secret sign-in, cycode audience not used" 0

# ── Runner and event ───────────────────────────────────────────────────────
expect_fail "Windows runner" "runs only on Linux runners (this runner: Windows)" RUNNER_OS=Windows
expect_fail "macOS runner" "runs only on Linux runners (this runner: macOS)" RUNNER_OS=macOS
expect_fail "pull_request_target" "refuses the event pull_request_target" EVENT_NAME=pull_request_target
expect_fail "workflow_run" "refuses the event workflow_run" EVENT_NAME=workflow_run
expect_fail "no id-token" "Add 'permissions: id-token: write'" ACTIONS_ID_TOKEN_REQUEST_URL=

# ── Inputs ─────────────────────────────────────────────────────────────────
expect_fail "repository with org" "Give the slug only" IN_REPOSITORY=tenstorrent/example
expect_fail "no repository" "repository is not set" IN_REPOSITORY=
expect_fail "no service account" "service-account is not set" IN_SERVICE_ACCOUNT=
expect_fail "bad service account" "is not a Cloudsmith service account slug" "IN_SERVICE_ACCOUNT=a b"
expect_fail "bad org" "is not a Cloudsmith slug" IN_CLOUDSMITH_ORG=../x
expect_fail "distribution without version" "is not a distribution in the form" IN_DEB_DISTRIBUTIONS=noble
expect_fail "distribution upper case" "is not a distribution in the form" IN_DEB_DISTRIBUTIONS=Ubuntu/Noble
expect_fail "distribution glob" "is not a distribution in the form" 'IN_DEB_DISTRIBUTIONS=*'
expect_fail "distribution twice" "more than one time" IN_DEB_DISTRIBUTIONS=$'ubuntu/noble\nubuntu/noble'
expect_fail "deb without distributions" "deb-distributions is empty" IN_DEB_DISTRIBUTIONS=
expect_fail "rpm without distributions" "rpm-distributions is empty" IN_RPM_DISTRIBUTIONS=
expect_fail "rpm distributions without rpm" "rpm-distributions is set, but files has no .rpm file" IN_FILES='out/deb/*.deb'
expect_fail "republish" "republish must be 'true' or 'false'" IN_REPUBLISH=yes
expect_fail "scan-only" "scan-only must be 'true' or 'false'" IN_SCAN_ONLY=1
expect_fail "sync timeout" "sync-timeout-seconds must be a whole number from 30 to 3600" IN_SYNC_TIMEOUT=5
expect_fail "audience with blank" "oidc-audience must be" "IN_OIDC_AUDIENCE=a b"
expect_fail "no cycode client id" "cycode-client-id is not set. The scan always runs (it cannot be turned off) and needs the client ID of a Cycode service account." IN_CYCODE_CLIENT_ID=
expect_fail "no cycode client id, OIDC" "cycode-client-id is not set" IN_CYCODE_CLIENT_ID= IN_CYCODE_SECRET_SET=false
expect_fail "other cycode url" "cycode-api-url must be" IN_CYCODE_API_URL=https://evil.example.com

# ── Files ──────────────────────────────────────────────────────────────────
expect_fail "no files" "files is empty" IN_FILES=

# Package files only inside the workspace.
expect_fail "absolute path outside" "is outside the workspace" IN_FILES="$work/outside/away_1.0_all.deb" IN_RPM_DISTRIBUTIONS=
expect_fail "../ path outside" "files: '../outside/away_1.0_all.deb' is outside the workspace" IN_FILES='../outside/away_1.0_all.deb' IN_RPM_DISTRIBUTIONS=
expect_fail "link to outside" "files: 'links/away_1.0_all.deb' is outside the workspace" IN_FILES='links/away_1.0_all.deb' IN_RPM_DISTRIBUTIONS=
[ ! -d "$wdir/files/001" ] && ok || bad "link to outside: the file was copied"
expect_fail "broken link" "does not exist or is a broken symbolic link" IN_FILES='links/broken_1.0_all.deb' IN_RPM_DISTRIBUTIONS=
run_prepare IN_FILES='links/inside_1.0_all.deb' IN_RPM_DISTRIBUTIONS=
expect_rc "link inside" 0
[ "$(jq -r '.files[0].name' "$wdir/plan.json" 2>/dev/null)" = inside_1.0_all.deb ] \
  && [ "$(jq -r '.files[0].sha256' "$wdir/plan.json" 2>/dev/null)" = "$(sum256 "$ws/out/deb/tool_1.0-1_amd64.deb")" ] \
  && ok || bad "link inside: not copied from the link target"
expect_fail "no match" "no file matches 'dist/*.deb'" IN_FILES='dist/*.deb'
expect_fail "no match literal" "no file matches 'out/missing.deb'" IN_FILES='out/missing.deb'
expect_fail "wrong extension" "must end in .deb or .rpm" IN_FILES=out/tool.tar.gz
expect_fail "blank in name" "is not accepted" "IN_FILES=out/bad name.deb" IN_RPM_DISTRIBUTIONS=
expect_fail "not a deb" "is not a Debian package" IN_FILES=out/fake_1.0_amd64.deb IN_RPM_DISTRIBUTIONS=
expect_fail "same name twice" "two files have the name 'tool_1.0-1_amd64.deb'" IN_FILES=$'out/deb/*.deb\nother/*.deb' IN_RPM_DISTRIBUTIONS=
cp "$ws/out/rpm/tool-1.0-1.x86_64.rpm" "$ws/out/rpm/bad.rpm"
printf 'xxxx' | dd of="$ws/out/rpm/bad.rpm" bs=1 count=4 conv=notrunc 2>/dev/null
expect_fail "not an rpm" "is not an RPM package" IN_FILES=out/rpm/bad.rpm IN_DEB_DISTRIBUTIONS=
rm -f "$ws/out/rpm/bad.rpm"

# ── A missing tool ─────────────────────────────────────────────────────────
# A PATH with only the commands that prepare.sh needs, without rpm2cpio.
mkdir -p "$work/minbin"
for c in bash env dirname basename mktemp chmod mkdir realpath head od tr cp wc \
  sha256sum shasum perl awk jq python3 python3.10 rm cat sed timeout uname; do
  p="$(command -v "$c" 2>/dev/null || true)"
  [ -z "$p" ] || ln -sf "$p" "$work/minbin/$c"
done
for t in dpkg-deb rpm timeout curl; do [ -e "$work/minbin/$t" ] || ln -sf "$work/bin/$t" "$work/minbin/$t"; done
TEST_PATH="$work/minbin" expect_fail "no rpm2cpio" "the runner has no 'rpm2cpio'"
TEST_PATH="$work/minbin" run_prepare IN_FILES='out/deb/*.deb' IN_RPM_DISTRIBUTIONS=
expect_rc "no rpm2cpio, deb only" 0

# ── No network ─────────────────────────────────────────────────────────────
run_prepare
[ ! -s "$work/argv" ] && ok || bad "prepare.sh called curl"

finish
