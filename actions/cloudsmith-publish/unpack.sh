#!/usr/bin/env bash
# shellcheck disable=SC2016 # Backticks are Markdown in the job summary, not commands.
# Step "unpack" of cloudsmith-publish. No network request.
#
# Unpacks each package copy of the plan into <work>/scan/<id>-<name>/ for the
# secret scan. The Cycode CLI does not open archives, so the scan must see the
# unpacked files:
#   .deb  control/  the control files and install scripts (dpkg-deb --ctrl-tarfile)
#         data/     the files that the package installs (dpkg-deb --fsys-tarfile)
#         signatures/  the _gpg* members (signatures), if the .deb has any
#   .rpm  payload/  the files that the package installs (rpm2cpio)
#         header/rpm-header.txt  the header text: information, change log,
#                   install scripts and triggers (rpm -qp --info --changelog
#                   --scripts --triggers --filetriggers)
# Before dpkg-deb, unpack.py checks the ar member list of a .deb: a member
# other than debian-binary, control.tar*, data.tar* and _gpg* stops the step.
# dpkg-deb, rpm2cpio and rpm only decompress or print. unpack.py writes the
# files, with the rules in its header (no links, no '..', no ignore files,
# text as UTF-8, large text files in pieces, single .gz files unpacked, no
# data after the end, at most 8 GiB).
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

summary '### cloudsmith-publish: unpack for the scan' '' \
  '| File | Part | Files written | Bytes | Binary, not scanned | Text made UTF-8 | Large text files in pieces | Binary pieces or .gz output, not scanned | Large binary, not scanned | Archives, not scanned | Links, not scanned | Renamed ignore names |' \
  '| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |'

total_binary=0
total_parts=0
total_large_binary=0
total_archives=0
while IFS=$'\t' read -r id name format path sha; do
  [ "$(sha256_of "$path")" = "$sha" ] \
    || fail "the copy of $name changed after the check. Run the job again."
  dir="$scan_root/$id-$name"
  mkdir -m 700 "$dir"
  if [ "$format" = deb ]; then
    # Checks the member list, and writes the _gpg* members (signatures):
    # dpkg-deb does not give them to the scan.
    if ! python3 -I "$unpack_py" deb-members "$path" "$dir/signatures" "$reports/$id-signatures.json" \
      >/dev/null 2>"$reports/stderr"; then
      fail "cannot unpack $name: $(clean "$(tail -c 600 "$reports/stderr" | tr '\n' ' ')"). The file is not published."
    fi
    unpack_stream "$name (control files)" tar "$dir/control" "$reports/$id-control.json" dpkg-deb --ctrl-tarfile "$path"
    unpack_stream "$name (data files)" tar "$dir/data" "$reports/$id-data.json" dpkg-deb --fsys-tarfile "$path"
    parts="control data"
    [ "$(jq .entries "$reports/$id-signatures.json")" -eq 0 ] || parts="$parts signatures"
  else
    unpack_stream "$name (payload)" cpio "$dir/payload" "$reports/$id-payload.json" rpm2cpio "$path"
    unpack_stream "$name (header)" rpm-header "$dir/header" "$reports/$id-header.json" \
      rpm -qp --info --changelog --scripts --triggers --filetriggers "$path"
    parts="payload header"
  fi
  for part in $parts; do
    r="$reports/$id-$part.json"
    read -r files bytes binary converted split pieces binary_parts large_binary gunzipped archives links renamed < <(jq -r '[.files, .bytes, .binary, .converted, .large_split, .pieces, .binary_parts_not_scanned, .large_binary_not_scanned, .gunzipped, .archives_not_scanned, .links_not_written, .renamed] | @tsv' "$r")
    summary "| \`$name\` | $part | $files | $bytes | $binary | $converted | $split ($pieces pieces) | $binary_parts | $large_binary | $archives | $links | $renamed |"
    echo "Unpacked $name ($part): $files file(s) written, $binary of them binary (the Cycode CLI does not scan binary files), $converted text file(s) made UTF-8 for the scan, $split large text file(s) in $pieces piece(s), $gunzipped .gz file(s) unpacked; not scanned: $binary_parts binary piece(s) or .gz output(s), $large_binary large binary file(s), $archives archive(s), $links link(s)."
    total_binary=$((total_binary + binary))
    total_parts=$((total_parts + binary_parts))
    total_large_binary=$((total_large_binary + large_binary))
    total_archives=$((total_archives + archives))
    jq -r --arg n "$name" --arg p "$part" '
      (.binary_parts[] | "  not scanned (binary piece or .gz output): \($n) \($p)/\(.)"),
      (.large_binary[] | "  not scanned (binary, over 5 MB): \($n) \($p)/\(.name) (\(.size) bytes)"),
      (.archives[] | "  not scanned (archive in the package): \($n) \($p)/\(.)")' "$r" \
      | while IFS= read -r l; do clean "$l"; echo; done
  done
done < <(jq -r '.files[] | [.id, .name, .format, .path, .sha256] | @tsv' "$PLAN")
rm -f "$reports/stderr"
summary ''
echo "Binary files: $total_binary. The Cycode CLI does not scan binary files."
[ "$total_parts" -eq 0 ] \
  || warn "$total_parts piece(s) of large text files or .gz output(s) look binary to the Cycode CLI (for example zero bytes at the start, or a tar file in a .gz). They are not scanned. The log lists them."
[ "$total_large_binary" -eq 0 ] \
  || warn "$total_large_binary binary file(s) in the packages are over 5,000,000 bytes. They are not scanned. The log lists them."
[ "$total_archives" -eq 0 ] \
  || warn "$total_archives archive(s) in the packages (for example .zip, .jar, .whl, .tar.*) are not scanned: the Cycode CLI does not open archives. The log lists them."
