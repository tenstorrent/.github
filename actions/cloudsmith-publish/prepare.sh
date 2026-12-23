#!/usr/bin/env bash
# shellcheck disable=SC2016 # Backticks are Markdown in the job summary, not commands.
# Step "prepare" of cloudsmith-publish. No network request.
#
# Checks the runner, the event and every input. Finds the package files,
# checks their form, and copies each one into a private work folder. The scan
# and the upload use only these copies, so the bytes that Cloudsmith gets are
# the bytes that the scan saw. Writes the plan (files, SHA-256, upload list)
# to <work>/plan.json.
#
# Reads:  IN_FILES IN_REPOSITORY IN_DEB_DISTRIBUTIONS IN_RPM_DISTRIBUTIONS
#         IN_SERVICE_ACCOUNT IN_CLOUDSMITH_ORG IN_OIDC_AUDIENCE
#         IN_CYCODE_CLIENT_ID IN_CYCODE_SECRET_SET IN_CYCODE_API_URL
#         IN_CYCODE_OIDC_AUDIENCE
#         IN_REPUBLISH IN_SCAN_ONLY IN_SYNC_TIMEOUT EVENT_NAME
#         RUNNER_OS RUNNER_TEMP GITHUB_WORKSPACE ACTIONS_ID_TOKEN_REQUEST_URL
#         GITHUB_OUTPUT GITHUB_STEP_SUMMARY
# Writes: outputs work-dir, publish, cycode-api-url, cycode-app-url,
#         cycode-auth (secret or oidc), cycode-oidc-audience
set -euo pipefail
set +x
# First, before anything that needs a Linux runner (also before lib.sh).
os="${RUNNER_OS:-$(uname -s)}"
if [ "$os" != Linux ]; then
  printf '::error title=cloudsmith-publish::%s\n' "cloudsmith-publish runs only on Linux runners (this runner: $os). Use runs-on: ubuntu-22.04, ubuntu-24.04 or a Linux self-hosted runner."
  exit 1
fi
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MAX_FILES=100
MAX_DISTRIBUTIONS=20
MAX_UPLOADS=500
SLUG_RE='^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$'
DIST_RE='^[a-z0-9][a-z0-9._-]{0,63}/[a-z0-9][a-z0-9._-]{0,63}$'
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._+~-]{0,199}\.(deb|rpm)$'

# ── 1. Event ───────────────────────────────────────────────────────────────
case "${EVENT_NAME:-}" in
  pull_request_target)
    fail "cloudsmith-publish refuses the event pull_request_target: that event runs with secrets and can run code from a pull request. Publish from push (branch or tag), release or workflow_dispatch runs." ;;
  workflow_run)
    fail "cloudsmith-publish refuses the event workflow_run: that event runs with secrets after another workflow, often one that a pull request (also from a fork) started, and its packages can come from that run. Publish from push (branch or tag), release or workflow_dispatch runs." ;;
esac
if [ -z "${RUNNER_TEMP:-}" ] || [ ! -d "$RUNNER_TEMP" ]; then
  fail "RUNNER_TEMP is not set or is not a folder. Run the action in a GitHub Actions job."
fi

# ── 2. Inputs ──────────────────────────────────────────────────────────────
is_bool() { [ "$1" = true ] || [ "$1" = false ]; }

scan_only="${IN_SCAN_ONLY:-false}"
republish="${IN_REPUBLISH:-false}"
is_bool "$scan_only" || fail "scan-only must be 'true' or 'false', not '$scan_only'."
is_bool "$republish" || fail "republish must be 'true' or 'false', not '$republish'."

# Splits a list input (new lines, commas or blanks) into the array `items`.
split_list() {
  items=()
  local line parts
  while IFS= read -r line || [ -n "$line" ]; do
    # read -a splits at blanks and commas and never expands a glob.
    IFS=$' \t\r,' read -r -a parts <<<"$line" || true
    items+=(${parts[@]+"${parts[@]}"})
  done <<<"$1"
}

split_list "${IN_DEB_DISTRIBUTIONS:-}"
deb_dists=(${items[@]+"${items[@]}"})
split_list "${IN_RPM_DISTRIBUTIONS:-}"
rpm_dists=(${items[@]+"${items[@]}"})

check_dists() {
  local input="$1"; shift
  local d seen=" "
  [ "$#" -le "$MAX_DISTRIBUTIONS" ] || fail "$input has $# entries; at most $MAX_DISTRIBUTIONS are allowed."
  for d in "$@"; do
    [[ "$d" =~ $DIST_RE ]] \
      || fail "$input: '$d' is not a distribution in the form <distro>/<version>, for example ubuntu/noble, el/10 or any-distro/any-version (lower case)."
    [[ "$seen" != *" $d "* ]] || fail "$input: '$d' is in the list more than one time."
    seen+="$d "
  done
}
check_dists deb-distributions ${deb_dists[@]+"${deb_dists[@]}"}
check_dists rpm-distributions ${rpm_dists[@]+"${rpm_dists[@]}"}

org="${IN_CLOUDSMITH_ORG:-}"
repository="${IN_REPOSITORY:-}"
service="${IN_SERVICE_ACCOUNT:-}"
audience="${IN_OIDC_AUDIENCE:-}"
[[ "$org" =~ $SLUG_RE ]] || fail "cloudsmith-org '$org' is not a Cloudsmith slug (letters, digits, '-' and '_')."
if [ "$scan_only" = false ]; then
  [ -n "$repository" ] || fail "repository is not set. Give the slug of the Cloudsmith repository, for example 'example'. (With scan-only: true it is not needed.)"
  [ -n "$service" ] || fail "service-account is not set. Give the slug of the Cloudsmith service account that the OIDC provider allows."
fi
[ -z "$repository" ] || [[ "$repository" =~ $SLUG_RE ]] \
  || fail "repository '$repository' is not a Cloudsmith repository slug (letters, digits, '-' and '_'). Give the slug only, not '<org>/<repository>'."
[ -z "$service" ] || [[ "$service" =~ $SLUG_RE ]] \
  || fail "service-account '$service' is not a Cloudsmith service account slug (letters, digits, '-' and '_')."
[[ "$audience" =~ ^[!-~]{1,255}$ ]] \
  || fail "oidc-audience must be 1 to 255 printable characters without blanks."

if ! [[ "${IN_SYNC_TIMEOUT:-}" =~ ^[0-9]{1,5}$ ]] || [ "$IN_SYNC_TIMEOUT" -lt 30 ] || [ "$IN_SYNC_TIMEOUT" -gt 3600 ]; then
  fail "sync-timeout-seconds must be a whole number from 30 to 3600, not '${IN_SYNC_TIMEOUT:-}'."
fi

# Cycode: the scan always runs. Sign-in with the client ID and either the
# client secret, or (cycode-client-secret empty) the job's OIDC token.
[ -n "${IN_CYCODE_CLIENT_ID:-}" ] \
  || fail "cycode-client-id is not set. The scan always runs (it cannot be turned off) and needs the client ID of a Cycode service account. Pass it from a secret or a variable, for example cycode-client-id: \${{ secrets.CYCODE_CLIENT_ID }}. If it exists, check that this workflow can read it (a pull request from a fork gets no secrets)."
[[ "$IN_CYCODE_CLIENT_ID" =~ ^[!-~]{1,256}$ ]] \
  || fail "cycode-client-id has a form that the action does not accept (1 to 256 printable characters without blanks)."
if [ "${IN_CYCODE_SECRET_SET:-false}" = true ]; then
  cycode_auth=secret
else
  cycode_auth=oidc
fi
cycode_audience="${IN_CYCODE_OIDC_AUDIENCE:-}"
[[ "$cycode_audience" =~ ^[!-~]{1,255}$ ]] \
  || fail "cycode-oidc-audience must be 1 to 255 printable characters without blanks."
# Two services, two audiences: a token for one must not be valid at the other.
[ "$cycode_auth" = secret ] || [ "$cycode_audience" != "$audience" ] \
  || fail "cycode-oidc-audience and oidc-audience are both '$audience'. The OIDC token for Cycode and the one for Cloudsmith must have different audiences, so that a token for one service is not valid at the other. Keep the defaults (cycode and https://github.com/tenstorrent) or set two different values."
case "${IN_CYCODE_API_URL:-}" in
  https://api.cycode.com) cycode_app_url=https://app.cycode.com ;;
  https://api.eu.cycode.com) cycode_app_url=https://app.eu.cycode.com ;;
  *) fail "cycode-api-url must be https://api.cycode.com (US tenant) or https://api.eu.cycode.com (EU tenant), not '${IN_CYCODE_API_URL:-}'." ;;
esac

# ── 3. Package files ───────────────────────────────────────────────────────
# Patterns are relative to the workspace. '**' matches folders at any depth.
# Every file must be inside the workspace, also after symbolic links.
[ -z "${GITHUB_WORKSPACE:-}" ] || cd "$GITHUB_WORKSPACE"
ws_real="$(realpath -e -- "$(pwd)")" || fail "cannot read the real path of the workspace $(pwd)."
shopt -s nullglob globstar
files=()
pattern_count=0
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%$'\r'}"
  # Trim blanks at both ends.
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [ -n "$line" ] || continue
  pattern_count=$((pattern_count + 1))
  # IFS empty: the pattern is expanded as a glob, never split at blanks.
  old_ifs="$IFS"
  IFS=''
  # shellcheck disable=SC2206 # The glob expansion is the purpose here.
  matches=($line)
  IFS="$old_ifs"
  [ "${#matches[@]}" -gt 0 ] || fail "files: no file matches '$line' (relative to the workspace $(pwd))."
  for m in "${matches[@]}"; do
    # A pattern without glob characters stays as it is when no file has the name.
    [ -e "$m" ] || [ -L "$m" ] || fail "files: no file matches '$line' (relative to the workspace $(pwd))."
    [ -d "$m" ] && continue
    files+=("$m")
  done
done <<<"${IN_FILES:-}"
shopt -u nullglob globstar
[ "$pattern_count" -gt 0 ] || fail "files is empty. Give the paths or glob patterns of the .deb and .rpm files, one per line."
[ "${#files[@]}" -gt 0 ] || fail "files: the patterns match only folders, no package file."

work="$(mktemp -d "$RUNNER_TEMP/cloudsmith-publish.XXXXXXXX")"
chmod 700 "$work"
mkdir -m 700 "$work/files"
# Output at once: the cleanup step removes the folder also when a later check fails.
set_output work-dir "$work"

deb_count=0 rpm_count=0 index=0
seen_names=" " seen_paths=$'\n'
entries="$work/entries.jsonl"
: >"$entries"
for f in "${files[@]}"; do
  real="$(realpath -e -- "$f" 2>/dev/null)" \
    || fail "files: '$f' does not exist or is a broken symbolic link."
  case "$real" in
    "$ws_real"/*) ;;
    *) fail "files: '$f' is outside the workspace $ws_real (its real path is '$real'). The action reads package files only inside the workspace, also through symbolic links. Build or copy the packages into the workspace." ;;
  esac
  # The same file from two patterns: one entry.
  [[ "$seen_paths" != *$'\n'"$real"$'\n'* ]] || continue
  seen_paths+="$real"$'\n'
  [ -f "$real" ] || fail "files: '$f' is not a regular file."
  [ -r "$real" ] || fail "files: '$f' cannot be read."
  name="$(basename -- "$f")"
  [[ "$name" =~ $NAME_RE ]] \
    || fail "files: the name '$name' is not accepted. The name must end in .deb or .rpm (lower case) and have only letters, digits and . _ + ~ -."
  [[ "$seen_names" != *" $name "* ]] \
    || fail "files: two files have the name '$name'. Cloudsmith keeps one file per name: give each file once."
  seen_names+="$name "
  format="${name##*.}"
  [ -s "$real" ] || fail "files: '$f' is empty."
  if [ "$format" = deb ]; then
    [ "$(head -c 8 -- "$real" | od -An -tx1 | tr -d ' \n')" = 213c617263683e0a ] \
      || fail "files: '$f' is not a Debian package (no ar header)."
    deb_count=$((deb_count + 1))
  else
    [ "$(head -c 4 -- "$real" | od -An -tx1 | tr -d ' \n')" = edabeedb ] \
      || fail "files: '$f' is not an RPM package (no RPM lead)."
    rpm_count=$((rpm_count + 1))
  fi
  index=$((index + 1))
  [ "$index" -le "$MAX_FILES" ] || fail "files: more than $MAX_FILES package files. Call the action more than one time."
  id="$(printf '%03d' "$index")"
  mkdir -m 700 "$work/files/$id"
  copy="$work/files/$id/$name"
  cp -- "$real" "$copy"
  chmod 600 "$copy"
  sha="$(sha256_of "$copy")"
  size="$(wc -c <"$copy" | tr -d ' ')"
  jq -nc --arg id "$id" --arg source "$f" --arg name "$name" --arg format "$format" \
    --arg path "$copy" --arg sha256 "$sha" --argjson size "$size" \
    '{id: $id, source: $source, name: $name, format: $format, path: $path, sha256: $sha256, size: $size}' >>"$entries"
done

# Each format with files needs distributions, and the reverse.
if [ "$scan_only" = false ]; then
  [ "$deb_count" -eq 0 ] || [ "${#deb_dists[@]}" -gt 0 ] \
    || fail "deb-distributions is empty, but files has $deb_count .deb file(s). Name the distributions, for example ubuntu/jammy and ubuntu/noble, or any-distro/any-version."
  [ "$rpm_count" -eq 0 ] || [ "${#rpm_dists[@]}" -gt 0 ] \
    || fail "rpm-distributions is empty, but files has $rpm_count .rpm file(s). Name the distributions, for example el/10 or fedora/42, or any-distro/any-version."
fi
[ "${#deb_dists[@]}" -eq 0 ] || [ "$deb_count" -gt 0 ] \
  || fail "deb-distributions is set, but files has no .deb file. Check the patterns in files."
[ "${#rpm_dists[@]}" -eq 0 ] || [ "$rpm_count" -gt 0 ] \
  || fail "rpm-distributions is set, but files has no .rpm file. Check the patterns in files."
uploads=$((deb_count * ${#deb_dists[@]} + rpm_count * ${#rpm_dists[@]}))
[ "$scan_only" = true ] || [ "$uploads" -le "$MAX_UPLOADS" ] \
  || fail "this call makes $uploads uploads (files x distributions); at most $MAX_UPLOADS are allowed. Call the action more than one time."

# ── 4. Tools on the runner ─────────────────────────────────────────────────
need() {
  command -v "$1" >/dev/null 2>&1 || fail "the runner has no '$1'. $2"
}
need jq "Install it, for example: sudo apt-get install -y jq"
need python3 "Install Python 3.10 or newer, for example: sudo apt-get install -y python3 python3-venv"
python3 -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' \
  || fail "the Cycode CLI needs Python 3.10 or newer; python3 on this runner is $(python3 -I -c 'import platform; print(platform.python_version())' 2>/dev/null || echo unknown)."
python3 -I -c 'import ensurepip, venv' 2>/dev/null \
  || fail "python3 on this runner cannot make a virtual environment (no ensurepip). Install it, for example: sudo apt-get install -y python3-venv"
need timeout "Install coreutils."
if [ "$deb_count" -gt 0 ]; then
  need dpkg-deb "It unpacks .deb files for the scan. Install dpkg."
fi
if [ "$rpm_count" -gt 0 ]; then
  need rpm2cpio "It unpacks .rpm files for the scan. Install it, for example: sudo apt-get install -y rpm2cpio rpm"
  need rpm "It reads the install scripts of .rpm files for the scan. Install it, for example: sudo apt-get install -y rpm"
fi
if [ "$scan_only" = false ] || [ "$cycode_auth" = oidc ]; then
  need curl "Install curl."
fi
if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]; then
  [ "$cycode_auth" = secret ] \
    || fail "the job has no OIDC token for the Cycode sign-in. cycode-client-secret is empty, so the action signs in to Cycode with the job's OIDC token (audience '$cycode_audience'). Add 'permissions: id-token: write' to this job (and 'contents: read' if the job checks out code), or pass cycode-client-secret."
  [ "$scan_only" = true ] \
    || fail "the job has no OIDC token. Add 'permissions: id-token: write' to this job (and 'contents: read' if the job checks out code)."
fi

# ── 5. Plan ────────────────────────────────────────────────────────────────
deb_json="$(printf '%s\n' ${deb_dists[@]+"${deb_dists[@]}"} | jq -Rnc '[inputs | select(length > 0)]')"
rpm_json="$(printf '%s\n' ${rpm_dists[@]+"${rpm_dists[@]}"} | jq -Rnc '[inputs | select(length > 0)]')"
jq -sc \
  --arg org "$org" --arg repository "$repository" --arg service "$service" \
  --argjson republish "$republish" --argjson scan_only "$scan_only" \
  --argjson deb "$deb_json" --argjson rpm "$rpm_json" \
  '{
     org: $org, repository: $repository, service: $service,
     republish: $republish, scan_only: $scan_only,
     files: .,
     uploads: (if $scan_only then [] else
       [ .[] as $f | (if $f.format == "deb" then $deb else $rpm end)[]
         | {id: $f.id, name: $f.name, format: $f.format, path: $f.path,
            sha256: $f.sha256, distribution: .} ] end)
   }' "$entries" >"$work/plan.json"
rm -f "$entries"

set_output publish "$([ "$scan_only" = true ] && echo false || echo true)"
set_output cycode-api-url "$IN_CYCODE_API_URL"
set_output cycode-app-url "$cycode_app_url"
set_output cycode-auth "$cycode_auth"
set_output cycode-oidc-audience "$cycode_audience"

# ── 6. Report ──────────────────────────────────────────────────────────────
count="$(jq '.files | length' "$work/plan.json")"
if [ "$cycode_auth" = oidc ]; then
  echo "Cycode sign-in: client ID and the job's OIDC token (audience '$cycode_audience'), because cycode-client-secret is empty."
else
  echo "Cycode sign-in: client ID and client secret."
fi
if [ "$scan_only" = true ]; then
  echo "Checked $count package file(s). Mode scan-only: the action scans them and publishes nothing."
else
  echo "Checked $count package file(s). After the scan, the action makes $uploads upload(s) to $org/$repository."
fi
summary '### cloudsmith-publish: files' '' \
  '| File | Format | Size (bytes) | SHA-256 | Distributions |' '| --- | --- | --- | --- | --- |'
jq -r --argjson scan_only "$scan_only" --argjson deb "$deb_json" --argjson rpm "$rpm_json" '
  .files[] | "| `\(.name)` | \(.format) | \(.size) | `\(.sha256)` | \(
    if $scan_only then "(scan only)"
    else ((if .format == "deb" then $deb else $rpm end) | map("`\(.)`") | join(", ")) end) |"' \
  "$work/plan.json" | while IFS= read -r row; do summary "$row"; done
summary ''
