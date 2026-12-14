#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015,SC2329 # Single quotes hold JSON and Markdown, not expansions.
# Test helper for .github/workflows/package-publish-test.yml. Not used by the action.
# Runs publish.sh with a fake curl (no Cloudsmith, no network). Checks:
#   - each (file, distribution) pair: PUT to upload.cloudsmith.io with the
#     SHA-256 of the scanned copy in Content-Sha256, then validate-upload;
#     only when all pairs pass, the create requests; then the status polls;
#   - the token goes in 'X-Api-Key: Bearer' from a header file, never in argv;
#   - request bodies: package_file, distribution, republish;
#   - a refused upload or check publishes nothing (no create request);
#   - a package that Cloudsmith cannot process fails the step, and output
#     published lists only the processed packages (also on failure);
#   - a copy that changed after the scan is not uploaded;
#   - every curl call starts with -q.
set -euo pipefail
# shellcheck source=helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

token='eyJhbGciOiJIUzI1NiJ9.dummyCloudsmithToken0123.sig'

# make_work <folder> <republish>: a work folder as prepare.sh leaves it, with
# one .deb for two distributions and one .rpm for one.
make_work() {
  local w="$1" rp="$2"
  mkdir -p "$w/files/001" "$w/files/002"
  make_deb "$w/files/001/tool_1.0-1_amd64.deb"
  make_rpm "$w/files/002/tool-1.0-1.x86_64.rpm"
  local s1 s2
  s1="$(sum256 "$w/files/001/tool_1.0-1_amd64.deb")"
  s2="$(sum256 "$w/files/002/tool-1.0-1.x86_64.rpm")"
  jq -n --arg w "$w" --arg s1 "$s1" --arg s2 "$s2" --argjson rp "$rp" '
    {org: "tenstorrent", repository: "example", service: "svc", republish: $rp, scan_only: false,
     files: [
       {id: "001", name: "tool_1.0-1_amd64.deb", format: "deb", path: "\($w)/files/001/tool_1.0-1_amd64.deb", sha256: $s1},
       {id: "002", name: "tool-1.0-1.x86_64.rpm", format: "rpm", path: "\($w)/files/002/tool-1.0-1.x86_64.rpm", sha256: $s2}],
     uploads: [
       {name: "tool_1.0-1_amd64.deb", format: "deb", path: "\($w)/files/001/tool_1.0-1_amd64.deb", sha256: $s1, distribution: "ubuntu/jammy"},
       {name: "tool_1.0-1_amd64.deb", format: "deb", path: "\($w)/files/001/tool_1.0-1_amd64.deb", sha256: $s1, distribution: "ubuntu/noble"},
       {name: "tool-1.0-1.x86_64.rpm", format: "rpm", path: "\($w)/files/002/tool-1.0-1.x86_64.rpm", sha256: $s2, distribution: "el/10"}]}' \
    >"$w/plan.json"
  sha_deb="$s1" sha_rpm="$s2"
}

# run_publish [VAR=value ...]: sets rc, log, published (the output value).
run_publish() {
  local all="$work/all" out="$work/out.txt" rp=false a
  for a in "$@"; do [ "$a" != REPUBLISH=true ] || rp=true; done
  wdir="$work/w"
  rm -rf "$wdir"
  make_work "$wdir" "$rp"
  [ -z "${BEFORE:-}" ] || "$BEFORE" "$wdir"
  : >"$all"; : >"$out"; : >"$work/summary"
  reset_fake
  rc=0
  env -i PATH="$work/bin:$PATH" HOME="$work" \
    WORK_DIR="$wdir" PP_TOKEN="$token" PP_SYNC_TIMEOUT=600 \
    GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$work/summary" \
    "${fake_env[@]}" "$@" \
    bash "$action/publish.sh" >>"$all" 2>&1 || rc=$?
  log="$(cat "$all")"
  published="$(sed -n 's/^published=//p' "$out")"
}

creates() { grep -c '/upload/deb/\|/upload/rpm/' "$work/argv" || true; }

# ── Success ────────────────────────────────────────────────────────────────
run_publish
expect_rc ok 0
expect_has ok "Published 3 package(s) to tenstorrent/example."
[ "$(grep -c '^https://upload.cloudsmith.io/tenstorrent/example/' "$work/uploads")" = 3 ] && ok || bad "ok: expected 3 uploads"
grep -qx "https://upload.cloudsmith.io/tenstorrent/example/tool_1.0-1_amd64.deb $sha_deb" "$work/uploads" && ok || bad "ok: the deb upload has the wrong URL or bytes"
grep -qx "https://upload.cloudsmith.io/tenstorrent/example/tool-1.0-1.x86_64.rpm $sha_rpm" "$work/uploads" && ok || bad "ok: the rpm upload has the wrong URL or bytes"
grep -qx "Content-Sha256: $sha_deb" "$work/headers" && ok || bad "ok: no Content-Sha256 header for the deb"
[ "$(grep -c "^X-Api-Key: Bearer $token\$" "$work/headers")" -ge 9 ] && ok || bad "ok: the requests do not all have the X-Api-Key header"
[[ "$(cat "$work/argv")" != *"$token"* ]] && ok || bad "ok: the token is in curl argv"
[[ "$(printf '%s\n' "$log" | grep -v '^::add-mask::')" != *"$token"* ]] && ok || bad "ok: the token is in the log"
[ "$(printf '%s\n' "$log" | head -n 1)" = "::add-mask::$token" ] && ok || bad "ok: the first line is not the mask of the token"
[ ! -s "$work/noq" ] && ok || bad "ok: a curl call does not start with -q"
# All validate requests come before the first create request.
last_validate="$(grep -n 'validate-upload' "$work/argv" | tail -1 | cut -d: -f1)"
first_create="$(grep -n '/upload/deb/\|/upload/rpm/' "$work/argv" | head -1 | cut -d: -f1)"
[ "$last_validate" -lt "$first_create" ] && ok || bad "ok: a create request came before the last check"
grep -q 'https://api.cloudsmith.io/packages/tenstorrent/example/validate-upload/deb/' "$work/argv" && ok || bad "ok: no deb validate request"
grep -q 'https://api.cloudsmith.io/packages/tenstorrent/example/upload/rpm/' "$work/argv" && ok || bad "ok: no rpm create request"
grep -q 'https://api.cloudsmith.io/packages/tenstorrent/example/Pkg3/status/' "$work/argv" && ok || bad "ok: no status request"
bodies="$(jq -sc '[.[] | [.package_file, .distribution, .republish]]' "$work/body")"
want='[["file1","ubuntu/jammy",false],["file2","ubuntu/noble",false],["file3","el/10",false],["file1","ubuntu/jammy",false],["file2","ubuntu/noble",false],["file3","el/10",false]]'
[ "$bodies" = "$want" ] && ok || bad "ok: request bodies $bodies"
got="$(printf '%s' "$published" | jq -c '[.[] | [.file, .distribution, .package, .repository, .format]]' 2>/dev/null || echo invalid)"
want='[["tool_1.0-1_amd64.deb","ubuntu/jammy","Pkg1","tenstorrent/example","deb"],["tool_1.0-1_amd64.deb","ubuntu/noble","Pkg2","tenstorrent/example","deb"],["tool-1.0-1.x86_64.rpm","el/10","Pkg3","tenstorrent/example","rpm"]]'
[ "$got" = "$want" ] && ok || bad "ok: output published $got"
[ "$(printf '%s' "$published" | jq -r '.[0].url')" = "https://cloudsmith.io/~o/repos/r/packages/detail/Pkg1/" ] && ok || bad "ok: no url in published"
[ "$(printf '%s' "$published" | jq -r '.[0].sha256')" = "$sha_deb" ] && ok || bad "ok: no sha256 in published"
[[ "$(cat "$work/summary")" == *'| `tool-1.0-1.x86_64.rpm` | `el/10` | [Pkg3](https://cloudsmith.io/~o/repos/r/packages/detail/Pkg3/) | published |'* ]] && ok || bad "ok: summary row missing"

run_publish REPUBLISH=true
expect_rc republish 0
[ "$(jq -s '[.[] | .republish] | all' "$work/body")" = true ] && ok || bad "republish: a body has republish false"

run_publish FAKE_STATUS=later
expect_rc "sync later" 0
expect_has "sync later" "Published 3 package(s)"

# ── Failures before any package is made ────────────────────────────────────
run_publish FAKE_VALIDATE=baddist
expect_rc "validate refused" 1
expect_has "validate refused" "Cloudsmith refused tool_1.0-1_amd64.deb for ubuntu/jammy. Cloudsmith said: Invalid input.; distribution: Not a valid distribution. (HTTP 422). Nothing was published."
[ "$(creates)" = 0 ] && ok || bad "validate refused: a create request was sent"
[ "$published" = "[]" ] && ok || bad "validate refused: published is '$published'"

run_publish FAKE_UPLOAD=forbidden
expect_rc "upload 403" 1
expect_has "upload 403" "The service account has no Write permission on the repository tenstorrent/example"
[ "$(creates)" = 0 ] && ok || bad "upload 403: a create request was sent"

run_publish FAKE_UPLOAD=second403
expect_rc "second upload 403" 1
[ "$(creates)" = 0 ] && ok || bad "second upload 403: a create request was sent"
[ "$published" = "[]" ] && ok || bad "second upload 403: published is '$published'"

run_publish FAKE_UPLOAD=refused
expect_rc "upload no connection" 1
expect_has "upload no connection" "cannot upload tool_1.0-1_amd64.deb to https://upload.cloudsmith.io (curl exit 7)"

change_copy() { printf 'x' >>"$1/files/002/tool-1.0-1.x86_64.rpm"; }
BEFORE=change_copy run_publish
expect_rc "changed copy" 1
expect_has "changed copy" "the copy of tool-1.0-1.x86_64.rpm changed after the scan"
[ "$(grep -c 'tool-1.0-1.x86_64.rpm' "$work/uploads" || true)" = 0 ] && ok || bad "changed copy: the changed file was uploaded"
[ "$(creates)" = 0 ] && ok || bad "changed copy: a create request was sent"

run_publish PP_TOKEN=
expect_rc "no token" 1
expect_has "no token" "no Cloudsmith token"

# ── Failures after packages were made ──────────────────────────────────────
run_publish FAKE_CREATE=e500
expect_rc "create error" 1
expect_has "create error" "Cloudsmith did not make the package tool_1.0-1_amd64.deb for ubuntu/jammy. Cloudsmith said: server error (HTTP 500). Cloudsmith had an error."

run_publish FAKE_STATUS=second-fails
expect_rc "sync failed" 1
expect_has "sync failed" "Cloudsmith did not process tool_1.0-1_amd64.deb for ubuntu/noble (Pkg2): Failed / Duplicate package"
expect_has "sync failed" "1 of 3 package(s) were not published"
got="$(printf '%s' "$published" | jq -c '[.[].package]' 2>/dev/null || echo invalid)"
[ "$got" = '["Pkg1","Pkg3"]' ] && ok || bad "sync failed: published $got"
[[ "$(cat "$work/summary")" == *'| `tool_1.0-1_amd64.deb` | `ubuntu/noble` | [Pkg2]('*') | not processed |'* ]] && ok || bad "sync failed: summary row missing"

run_publish FAKE_STATUS=never PP_SYNC_TIMEOUT=1
expect_rc "sync timeout" 1
expect_has "sync timeout" "not processed within 1 s"
[ "$published" = "[]" ] && ok || bad "sync timeout: published is '$published'"

finish
