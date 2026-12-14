#!/usr/bin/env bash
# shellcheck disable=SC2016 # Backticks are Markdown in the job summary, not commands.
# Step "unpack" of package-publish. No network request.
#
# Unpacks each package copy of the plan into <work>/scan/<id>-<name>/ for the
# secret scan. The Cycode CLI does not open archives, so the scan must see the
# unpacked files:
#   .deb  control/  the control files and install scripts (dpkg-deb --ctrl-tarfile)
#         data/     the files that the package installs (dpkg-deb --fsys-tarfile)
#   .rpm  payload/  the files that the package installs (rpm2cpio)
#         rpm-header.txt  the header text: information, change log, install
#                   scripts and triggers (rpm -qp --info --changelog --scripts
#                   --triggers --filetriggers)
# Before dpkg-deb, unpack.py checks the ar member list of a .deb: a member
# other than debian-binary, control.tar*, data.tar* and _gpg* stops the step.
# dpkg-deb and rpm2cpio only decompress. unpack.py writes the files, with
# the rules in its header (no links, no '..', no ignore files, large text
# files in pieces, single .gz files unpacked, no data after the end).
#
# Reads:  WORK_DIR GITHUB_ACTION_PATH GITHUB_STEP_SUMMARY
set -euo pipefail
set +x
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_plan
here="${GITHUB_ACTION_PATH:-$(dirname "${BASH_SOURCE[0]}")}"
unpack_py="$here/unpack.py"
scan_root="$WORK_DIR/scan"
reports="$WORK_DIR/unpack-reports"
rm -rf "$scan_root" "$reports"
mkdir -m 700 "$scan_root" "$reports"

# Runs "<producer> | unpack.py <kind> <dest> <report>" and fails with the
# name of the part that broke.
unpack_stream() {
  local label="$1" kind="$2" dest="$3" report="$4"; shift 4
  local errfile="$reports/stderr"
  local -a rc
  set +e
  "$@" 2>"$errfile" | python3 -I "$unpack_py" "$kind" "$dest" "$report" 2>>"$errfile"
  rc=("${PIPESTATUS[@]}")
  set -e
  if [ "${rc[0]}" -ne 0 ] || [ "${rc[1]}" -ne 0 ]; then
    local why
    why="$(clean "$(tail -c 600 "$errfile" 2>/dev/null | tr '\n' ' ')")"
    fail "cannot unpack $label (exit ${rc[0]}/${rc[1]}): ${why:-no message}. The file is not published."
  fi
}

summary '### package-publish: unpack for the scan' '' \
  '| File | Part | Files to scan | Bytes | Binary, not scanned | Large text files in pieces | Large binary, not scanned | Archives, not scanned | Links, not scanned | Renamed ignore names |' \
  '| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |'

total_binary=0
total_large_binary=0
total_archives=0
while IFS=$'\t' read -r id name format path sha; do
  [ "$(sha256_of "$path")" = "$sha" ] \
    || fail "the copy of $name changed after the check. Run the job again."
  dir="$scan_root/$id-$name"
  mkdir -m 700 "$dir"
  if [ "$format" = deb ]; then
    if ! python3 -I "$unpack_py" deb-members "$path" >/dev/null 2>"$reports/stderr"; then
      fail "cannot unpack $name: $(clean "$(tail -c 600 "$reports/stderr" | tr '\n' ' ')"). The file is not published."
    fi
    unpack_stream "$name (control files)" tar "$dir/control" "$reports/$id-control.json" dpkg-deb --ctrl-tarfile "$path"
    unpack_stream "$name (data files)" tar "$dir/data" "$reports/$id-data.json" dpkg-deb --fsys-tarfile "$path"
    parts="control data"
  else
    unpack_stream "$name (payload)" cpio "$dir/payload" "$reports/$id-payload.json" rpm2cpio "$path"
    if ! rpm -qp --info --changelog --scripts --triggers --filetriggers "$path" >"$dir/rpm-header.txt" 2>"$reports/stderr"; then
      fail "cannot read the header of $name with rpm: $(clean "$(tail -c 600 "$reports/stderr" | tr '\n' ' ')"). The file is not published."
    fi
    chmod 600 "$dir/rpm-header.txt"
    parts="payload"
  fi
  for part in $parts; do
    r="$reports/$id-$part.json"
    read -r files bytes binary split pieces large_binary gunzipped archives links renamed < <(jq -r '[.files, .bytes, .binary, .large_split, .pieces, .large_binary_not_scanned, .gunzipped, .archives_not_scanned, .links_not_written, .renamed] | @tsv' "$r")
    summary "| \`$name\` | $part | $files | $bytes | $binary | $split ($pieces pieces) | $large_binary | $archives | $links | $renamed |"
    echo "Unpacked $name ($part): $files file(s) to scan, $binary of them binary (the Cycode CLI does not scan binary files), $split large text file(s) in $pieces piece(s), $gunzipped .gz file(s) unpacked, $large_binary large binary file(s) and $archives archive(s) not scanned, $links link(s) not scanned."
    total_binary=$((total_binary + binary))
    total_large_binary=$((total_large_binary + large_binary))
    total_archives=$((total_archives + archives))
    jq -r --arg n "$name" --arg p "$part" '
      (.large_binary[] | "  not scanned (binary, over 5 MB): \($n) \($p)/\(.name) (\(.size) bytes)"),
      (.archives[] | "  not scanned (archive in the package): \($n) \($p)/\(.)")' "$r" \
      | while IFS= read -r l; do clean "$l"; echo; done
  done
done < <(jq -r '.files[] | [.id, .name, .format, .path, .sha256] | @tsv' "$PLAN")
rm -f "$reports/stderr"
summary ''
echo "Binary files: $total_binary. The Cycode CLI does not scan binary files."
[ "$total_large_binary" -eq 0 ] \
  || warn "$total_large_binary binary file(s) in the packages are over 5,000,000 bytes. They are not scanned. The log lists them."
[ "$total_archives" -eq 0 ] \
  || warn "$total_archives archive(s) in the packages (for example .zip, .jar, .whl, .tar.*) are not scanned: the Cycode CLI does not open archives. The log lists them."
