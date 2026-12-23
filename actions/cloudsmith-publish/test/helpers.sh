# shellcheck shell=bash disable=SC2034,SC2154 # The test scripts read these globals and set rc.
# Shared parts of the cloudsmith-publish test scripts. Sourced, not run. Not
# used by the action. No network, no real token: dummy values only.
#
# Gives: $here (the test folder), $action (the action folder), $work (a temp
# folder, removed at exit), status and pass counters, ok/bad/expect_* helpers,
# make_deb/make_rpm (files with the right first bytes) and a fake curl in
# $work/bin that answers GitHub and Cloudsmith from FAKE_* settings.

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
action="$(cd "$here/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
status=0
pass=0
log=""

ok() { pass=$((pass + 1)); }
bad() {
  echo "FAIL: $1"
  printf '%s\n' "$log" | sed 's/^::/: :/; s/^/  | /' | head -n 60
  status=1
}
# expect_has <case> <text>: the log of the last run has the text.
expect_has() {
  if [[ "$log" == *"$2"* ]]; then ok; else bad "$1: the log does not have '$2'"; fi
}
expect_not() {
  if [[ "$log" != *"$2"* ]]; then ok; else bad "$1: the log has '$2'"; fi
}
expect_rc() {
  if [ "$rc" -eq "$2" ]; then ok; else bad "$1: exit code $rc, expected $2"; fi
}
finish() {
  if [ "$status" -eq 0 ]; then
    echo "OK: $pass checks passed ($(basename "$0"))."
  else
    echo "FAILED ($(basename "$0")): see FAIL lines above. $pass checks passed."
  fi
  exit "$status"
}

# A file with the first bytes of a Debian package or an RPM package.
make_deb() { printf '!<arch>\ndebian-binary   0           0     0     100644  4         `\n2.0\n' >"$1"; }
make_rpm() { printf '\355\253\356\333\003\000\000\001dummy-rpm-lead' >"$1"; }

# Prints the SHA-256 of a file (hex).
sum256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

b64url() { printf '%s' "$1" | base64 | tr -d '\n=' | tr '+/' '-_'; }

# ── Fake curl ───────────────────────────────────────────────────────────────
# Records each call: argv (FAKE_ARGV), headers read from '-H @file'
# (FAKE_HEADERS), request bodies (FAKE_BODY), uploaded files (FAKE_UPLOADS:
# "<url> <sha256>"). Answers by URL; FAKE_* variables pick the answer.
# A counter file per URL kind lets an answer change on later calls.
mkdir -p "$work/bin"
cat >"$work/bin/curl" <<'FAKE'
#!/usr/bin/env bash
set +x
set -euo pipefail
printf '%s\n' "$*" >>"$FAKE_ARGV"
[ "${1:-}" = -q ] || printf '%s\n' "$*" >>"$FAKE_NOQ"
target="" prev="" dump="" upload="" bodyfile=""
for a in "$@"; do
  case "$a" in http://* | https://*) target="$a" ;; esac
  if [ "$prev" = -H ]; then
    if [ "${a#@}" != "$a" ]; then cat "${a#@}" >>"$FAKE_HEADERS"; else printf '%s\n' "$a" >>"$FAKE_HEADERS"; fi
  fi
  [ "$prev" = -D ] && dump="$a"
  [ "$prev" = --upload-file ] && upload="$a"
  [ "$prev" = --data-binary ] && bodyfile="${a#@}"
  prev="$a"
done
if [ -n "$bodyfile" ]; then
  if [ "$bodyfile" = - ]; then cat >>"$FAKE_BODY"; else cat "$bodyfile" >>"$FAKE_BODY"; fi
  printf '\n' >>"$FAKE_BODY"
fi
if [ -n "$upload" ]; then
  if command -v sha256sum >/dev/null; then s="$(sha256sum "$upload" | cut -d' ' -f1)"; else s="$(shasum -a 256 "$upload" | cut -d' ' -f1)"; fi
  printf '%s %s\n' "$target" "$s" >>"$FAKE_UPLOADS"
fi
answer() {
  local c="$1" b="$2"
  [ -z "$dump" ] || printf 'HTTP/2 %s\r\n\r\n' "$c" >"$dump"
  printf '%s\n%s' "$b" "$c"
}
# count <kind>: how many times this kind was called, this call included.
count() {
  local f="$FAKE_COUNT.$1" n=0
  [ -f "$f" ] && n="$(cat "$f")"
  n=$((n + 1)); echo "$n" >"$f"; echo "$n"
}
case "$target" in
  *'audience='*)
    case "${FAKE_OIDC:-ok}" in
      ok) answer 200 "{\"count\":1,\"value\":\"$FAKE_JWT\"}" ;;
      denied) answer 403 '{"message":"no"}' ;;
      refused) echo "curl: (7) Failed to connect" >&2; exit 7 ;;
    esac ;;
  https://api.cloudsmith.io/openid/*)
    case "${FAKE_EXCHANGE:-ok}" in
      ok) answer 200 "{\"token\":\"$FAKE_CS_TOKEN\"}" ;;
      created) answer 201 "{\"token\":\"$FAKE_CS_TOKEN\"}" ;;
      notoken) answer 200 '{"detail":"ok"}' ;;
      objtoken) answer 200 "{\"token\":{\"value\":\"$FAKE_CS_TOKEN\"}}" ;;
      badtoken) answer 200 '{"token":"has space"}' ;;
      multiline) answer 200 "{\"token\":\"$FAKE_CS_TOKEN\\n::set-env name=EVIL::1\"}" ;;
      denied) answer 401 '{"detail":"Invalid ::error:: OIDC token\nsecond line"}' ;;
      noorg) answer 404 '{"detail":"Not found."}' ;;
      e500) answer 503 '<html>bad gateway</html>' ;;
      refused) echo "curl: (7) Failed to connect" >&2; exit 7 ;;
    esac ;;
  https://upload.cloudsmith.io/*)
    n="$(count upload)"
    case "${FAKE_UPLOAD:-ok}" in
      ok) answer 200 "{\"identifier\":\"file$n\"}" ;;
      forbidden) answer 403 '{"detail":"You do not have permission to perform this action."}' ;;
      second403) if [ "$n" -ge 2 ]; then answer 403 '{"detail":"no"}'; else answer 200 "{\"identifier\":\"file$n\"}"; fi ;;
      refused) echo "curl: (7) Failed to connect" >&2; exit 7 ;;
    esac ;;
  https://api.cloudsmith.io/packages/*/validate-upload/*)
    case "${FAKE_VALIDATE:-ok}" in
      ok) answer 204 '' ;;
      baddist) answer 422 '{"detail":"Invalid input.","fields":{"distribution":["Not a valid distribution."]}}' ;;
    esac ;;
  https://api.cloudsmith.io/packages/*/upload/deb/ | https://api.cloudsmith.io/packages/*/upload/rpm/)
    n="$(count create)"
    case "${FAKE_CREATE:-ok}" in
      ok) answer 201 "{\"slug_perm\":\"Pkg$n\",\"self_html_url\":\"https://cloudsmith.io/~o/repos/r/packages/detail/Pkg$n/\"}" ;;
      e500) answer 500 '{"detail":"server error"}' ;;
      second-e500) if [ "$n" -ge 2 ]; then answer 500 '{"detail":"server error"}'; else answer 201 "{\"slug_perm\":\"Pkg$n\",\"self_html_url\":\"https://cloudsmith.io/~o/repos/r/packages/detail/Pkg$n/\"}"; fi ;;
    esac ;;
  https://api.cloudsmith.io/packages/*/status/)
    slug="${target%/status/}"; slug="${slug##*/}"
    n="$(count "status-$slug")"
    case "${FAKE_STATUS:-ok}" in
      ok) answer 200 '{"is_sync_completed":true,"is_sync_failed":false,"status_str":"Completed"}' ;;
      later) if [ "$n" -ge 2 ]; then answer 200 '{"is_sync_completed":true,"is_sync_failed":false}'; else answer 200 '{"is_sync_completed":false,"is_sync_failed":false,"status_str":"Awaiting Sync"}'; fi ;;
      second-fails)
        if [ "$slug" = Pkg2 ]; then answer 200 '{"is_sync_completed":false,"is_sync_failed":true,"status_str":"Failed","status_reason":"Duplicate package"}'
        else answer 200 '{"is_sync_completed":true,"is_sync_failed":false}'; fi ;;
      never) answer 200 '{"is_sync_completed":false,"is_sync_failed":false,"status_str":"Awaiting Sync"}' ;;
      first-gone) if [ "$slug" = Pkg1 ]; then answer 404 '{"detail":"Not found."}'; else answer 200 '{"is_sync_completed":true,"is_sync_failed":false}'; fi ;;
      busy) if [ "$n" -ge 2 ]; then answer 200 '{"is_sync_completed":true,"is_sync_failed":false}'; else answer 429 '{"detail":"slow down"}'; fi ;;
    esac ;;
  *) echo "fake curl: unexpected URL $target" >&2; exit 7 ;;
esac
FAKE
chmod +x "$work/bin/curl"

# Clears the fake curl records.
reset_fake() {
  : >"$work/argv"; : >"$work/headers"; : >"$work/body"; : >"$work/noq"; : >"$work/uploads"
  rm -f "$work"/count.*
}
fake_env=(
  FAKE_ARGV="$work/argv" FAKE_HEADERS="$work/headers" FAKE_BODY="$work/body"
  FAKE_NOQ="$work/noq" FAKE_UPLOADS="$work/uploads" FAKE_COUNT="$work/count"
)
