#!/usr/bin/env bash
# shellcheck disable=SC2016 # Backticks are Markdown in the job summary, not commands.
# Step "publish" of cloudsmith-publish. Runs only after a clean scan and a
# Cloudsmith token from the exchange step.
#
# Uses the Cloudsmith API with curl (no Cloudsmith CLI). For each pair
# (file, distribution) of the plan:
#   A. upload the scanned copy:
#        PUT https://upload.cloudsmith.io/<org>/<repo>/<name>
#        header Content-Sha256 = the SHA-256 from the prepare step;
#        Cloudsmith checks it, so it gets exactly the bytes that were scanned.
#        The answer has a one-time file identifier.
#      and check the package with it:
#        POST https://api.cloudsmith.io/packages/<org>/<repo>/validate-upload/<format>/
#   B. only when every pair passed A, make the packages:
#        POST https://api.cloudsmith.io/packages/<org>/<repo>/upload/<format>/
#        body {package_file, distribution, republish}
#   C. wait until Cloudsmith has processed each package:
#        GET https://api.cloudsmith.io/packages/<org>/<repo>/<slug_perm>/status/
#      a 4xx answer other than 429 stops the wait at once.
# A failure in A publishes nothing. A failure in B stops making packages,
# but C still waits for the packages made before it. Output published lists
# every package that Cloudsmith processed, also when the step fails.
# Vendor reference: https://docs.cloudsmith.com/artifact-management/package-upload
# and the Cloudsmith CLI (cloudsmith push).
#
# Secrets: the Cloudsmith token. It is masked by the exchange step and again
# here, and goes in the X-Api-Key header from a pipe, never in argv.
#
# Reads:  WORK_DIR PP_TOKEN PP_SYNC_TIMEOUT GITHUB_OUTPUT GITHUB_STEP_SUMMARY
# Writes: output published (JSON list), also when the step fails
set -euo pipefail
set +x
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

API_URL='https://api.cloudsmith.io'
UPLOAD_URL='https://upload.cloudsmith.io'

token="${PP_TOKEN:-}"
unset PP_TOKEN
[ -n "$token" ] || fail "internal error: no Cloudsmith token from the exchange step."
mask "$token"
[[ "${PP_SYNC_TIMEOUT:-}" =~ ^[0-9]+$ ]] || fail "internal error: sync timeout is not set."
sync_timeout="$PP_SYNC_TIMEOUT"

load_plan
org="$(jq -r .org "$PLAN")"
repo="$(jq -r .repository "$PLAN")"
republish="$(jq -r .republish "$PLAN")"
if ! [[ "$org" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$ ]] || ! [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$ ]]; then
  fail "internal error: the plan has no valid org or repository."
fi
state="$WORK_DIR/publish-state.jsonl"
: >"$state"

# Output published: the packages that Cloudsmith has processed. Written on
# every exit, so that a caller sees what was published before a failure.
write_published() {
  local list
  list="$(jq -sc '[.[] | select(.synced == true)
    | {file: .name, sha256, format, distribution, repository: .repository,
       package: .slug_perm, url: .url}]' "$state" 2>/dev/null || echo '[]')"
  set_output published "$list"
}
trap write_published EXIT

auth_header() { printf 'X-Api-Key: Bearer %s\n' "$token"; }

# request <method> <url> <max seconds> [curl args...]
# Sets rc (curl exit), code (HTTP status) and body.
request() {
  local method="$1" url="$2" max="$3" response
  shift 3
  rc=0
  response="$(curl -q -sS --connect-timeout 10 --max-time "$max" \
    -w '\n%{http_code}' \
    -H @<(auth_header) \
    -H 'Accept: application/json' \
    -X "$method" "$@" "$url")" || rc=$?
  code="" body=""
  [ "$rc" -ne 0 ] || split_response "$response"
}

# Text of a Cloudsmith error answer: detail and field errors.
said() {
  local d=""
  [ -z "$body" ] || d="$(printf '%s' "$body" | jq -r '
    [ (.detail // .error // .message // empty | tostring),
      (.fields // {} | to_entries[]? | "\(.key): \(.value | if type == "array" then join(" ") else tostring end)") ]
    | join("; ")' 2>/dev/null || true)"
  d="$(clean "$d")"
  printf 'Cloudsmith said: %s (HTTP %s).' "${d:-(no detail)}" "${code:-?}"
}

http_hint() {
  case "$code" in
    401) printf ' The token was not accepted. Run the job again; if it fails again, report it to OSPO.' ;;
    403) printf " The service account has no Write permission on the repository %s/%s. A Cloudsmith admin must give it Write." "$org" "$repo" ;;
    404) printf " The repository %s/%s does not exist, or the service account cannot see it." "$org" "$repo" ;;
    429) printf ' Too many requests. Run the job again later.' ;;
    5*) printf ' Cloudsmith had an error. Run the job again.' ;;
  esac
}

package_json() {
  jq -nc --arg file "$1" --arg dist "$2" --argjson republish "$republish" \
    '{package_file: $file, distribution: $dist, republish: $republish}'
}

total="$(jq '.uploads | length' "$PLAN")"
[ "$total" -gt 0 ] || fail "internal error: the plan has no upload."
echo "Publishing $total package upload(s) to Cloudsmith $org/$repo (republish: $republish)."

# ── A. Upload and check every pair ─────────────────────────────────────────
ids=()
names=() formats=() dists=() shas=()
k=0
while IFS=$'\t' read -r name format path sha dist; do
  [ "$(sha256_of "$path")" = "$sha" ] || fail "the copy of $name changed after the scan. Nothing was published. Run the job again."
  request PUT "$UPLOAD_URL/$org/$repo/$name" 3600 \
    --retry 3 --retry-delay 5 --speed-limit 1024 --speed-time 120 \
    -H "Content-Sha256: $sha" --upload-file "$path"
  [ "$rc" -eq 0 ] || fail "cannot upload $name to $UPLOAD_URL (curl exit $rc). Nothing was published. Run the job again."
  ident=""
  if [ "$code" = 200 ] || [ "$code" = 201 ]; then
    ident="$(printf '%s' "$body" | jq -r '(.identifier // empty) | select(type == "string")' 2>/dev/null || true)"
  fi
  [[ "$ident" =~ ^[A-Za-z0-9_-]{1,100}$ ]] \
    || fail "Cloudsmith did not accept the upload of $name. $(said)$(http_hint) Nothing was published."
  body=""
  request POST "$API_URL/packages/$org/$repo/validate-upload/$format/" 60 \
    -H 'Content-Type: application/json' --data-binary @<(package_json "$ident" "$dist")
  [ "$rc" -eq 0 ] || fail "cannot check $name for $dist at Cloudsmith (curl exit $rc). Nothing was published. Run the job again."
  case "$code" in
    200 | 201 | 202 | 204) ;;
    *) fail "Cloudsmith refused $name for $dist. $(said)$(http_hint) Nothing was published." ;;
  esac
  echo "Uploaded and checked $name for $dist."
  ids+=("$ident") names+=("$name") formats+=("$format") dists+=("$dist") shas+=("$sha")
  k=$((k + 1))
done < <(jq -r '.uploads[] | [.name, .format, .path, .sha256, .distribution] | @tsv' "$PLAN")
[ "$k" -eq "$total" ] || fail "internal error: $k of $total uploads were made. Nothing was published."

# ── B. Make the packages ───────────────────────────────────────────────────
# A failure here stops the creation of more packages. The packages made
# before it are still polled in C, so that output published lists them.
slugs=()
create_error=""
for i in "${!ids[@]}"; do
  request POST "$API_URL/packages/$org/$repo/upload/${formats[$i]}/" 120 \
    -H 'Content-Type: application/json' --data-binary @<(package_json "${ids[$i]}" "${dists[$i]}")
  if [ "$rc" -ne 0 ]; then
    create_error="the request to make the package ${names[$i]} for ${dists[$i]} failed (curl exit $rc). Cloudsmith can have made it: look in $org/$repo before you run the job again."
    break
  fi
  slug="" url=""
  if [ "$code" = 200 ] || [ "$code" = 201 ]; then
    slug="$(printf '%s' "$body" | jq -r '(.slug_perm // empty) | select(type == "string")' 2>/dev/null || true)"
    url="$(printf '%s' "$body" | jq -r '(.self_html_url // empty) | select(type == "string")' 2>/dev/null || true)"
  fi
  if ! [[ "$slug" =~ ^[A-Za-z0-9_-]{1,100}$ ]]; then
    create_error="Cloudsmith did not make the package ${names[$i]} for ${dists[$i]}. $(said)$(http_hint)"
    body=""
    break
  fi
  body=""
  slugs+=("$slug")
  jq -nc --arg name "${names[$i]}" --arg sha256 "${shas[$i]}" --arg format "${formats[$i]}" \
    --arg distribution "${dists[$i]}" --arg repository "$org/$repo" --arg slug_perm "$slug" \
    --arg url "$(clean "$url")" \
    '{name: $name, sha256: $sha256, format: $format, distribution: $distribution,
      repository: $repository, slug_perm: $slug_perm, url: $url, synced: false}' >>"$state"
  echo "Made package ${names[$i]} for ${dists[$i]} ($slug). Cloudsmith processes it now."
done
[ -z "$create_error" ] || printf '::error title=%s::%s\n' "$TITLE" "$(escape "$create_error")"

# ── C. Wait until Cloudsmith has processed every package that was made ────
# A status answer 4xx (not 429) stops the wait at once: asking again does not
# help (for example 401 when the token has ended, or 404).
deadline=$(($(date +%s) + sync_timeout))
pending=("${!slugs[@]}")
failed=()
poll_error=""
delay=3
while [ "${#pending[@]}" -gt 0 ]; do
  next=()
  for i in "${pending[@]}"; do
    request GET "$API_URL/packages/$org/$repo/${slugs[$i]}/status/" 30
    done_ok="" done_bad="" reason=""
    if [ "$rc" -eq 0 ] && [ "$code" = 200 ]; then
      done_ok="$(printf '%s' "$body" | jq -r '.is_sync_completed == true' 2>/dev/null || echo false)"
      done_bad="$(printf '%s' "$body" | jq -r '.is_sync_failed == true' 2>/dev/null || echo false)"
      reason="$(printf '%s' "$body" | jq -r '[.status_str, .stage_str, .status_reason] | map(select(. != null and . != "")) | join(" / ")' 2>/dev/null || true)"
    elif [ "$rc" -eq 0 ] && [[ "$code" =~ ^4[0-9][0-9]$ ]] && [ "$code" != 429 ]; then
      poll_error="Cloudsmith refused the status request for ${names[$i]} for ${dists[$i]} (${slugs[$i]}). $(said)$(http_hint)"
      body=""
      break
    fi
    body=""
    if [ "$done_bad" = true ]; then
      failed+=("${names[$i]} for ${dists[$i]} (${slugs[$i]}): $(clean "$reason")")
    elif [ "$done_ok" = true ]; then
      jq -c --arg s "${slugs[$i]}" 'if .slug_perm == $s then .synced = true else . end' "$state" >"$state.new"
      mv "$state.new" "$state"
      echo "Published ${names[$i]} for ${dists[$i]} ($org/$repo, ${slugs[$i]})."
    else
      # Not done yet, a 429 or 5xx answer, or no connection: ask again later.
      next+=("$i")
    fi
  done
  [ -z "$poll_error" ] || break
  pending=(${next[@]+"${next[@]}"})
  [ "${#pending[@]}" -gt 0 ] || break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    for i in "${pending[@]}"; do
      failed+=("${names[$i]} for ${dists[$i]} (${slugs[$i]}): not processed within $sync_timeout s")
    done
    break
  fi
  sleep "$delay"
  [ "$delay" -ge 30 ] || delay=$((delay * 2))
done

published="$(jq -s '[.[] | select(.synced == true)] | length' "$state")"
summary '### cloudsmith-publish: published' '' \
  "Cloudsmith repository \`$org/$repo\`. republish: \`$republish\`." '' \
  '| File | Distribution | Package | State |' '| --- | --- | --- | --- |'
jq -r '"| `\(.name)` | `\(.distribution)` | [\(.slug_perm)](\(.url)) | \(if .synced then "published" else "not processed" end) |"' "$state" \
  | while IFS= read -r row; do summary "$row"; done
summary ''

for f in ${failed[@]+"${failed[@]}"}; do printf '::error title=%s::%s\n' "$TITLE" "$(escape "Cloudsmith did not process $f")"; done
if [ -n "$create_error" ] || [ -n "$poll_error" ] || [ "${#failed[@]}" -gt 0 ]; then
  [ -z "$poll_error" ] || printf '::error title=%s::%s\n' "$TITLE" "$(escape "$poll_error")"
  fail "not all packages were published: $published of $total are published (output published lists them). See the errors above. Without republish: true, a package with the same name and version as one in the repository fails as a duplicate."
fi
echo "Published $published package(s) to $org/$repo."
