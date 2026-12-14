#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2329 # ok never fails; backticks are Markdown; some functions run by name.
# Test helper for .github/workflows/package-publish-test.yml. Not used by the action.
# Checks of unpack.py with crafted tar and cpio streams:
#   - regular files and folders are written (mode 0600 / 0700); links,
#     FIFOs and devices are not; a link cannot make a later file go outside;
#   - '..' stops the unpack (exit 3); a leading '/' is removed;
#   - .gitignore, .cycodeignore, .git and .cycode get a suffix;
#   - files over 5,000,000 bytes are not written and are listed;
#   - a broken or cut stream and a wrong cpio magic stop the unpack.
# Checks of prepare.sh + unpack.sh with a real .deb (dpkg-deb --build) and a
# real .rpm (rpmbuild): control files, install scripts, data, payload; and a
# copy that changed after the prepare step stops the unpack.
# Needs python3, dpkg-deb, rpmbuild, rpm2cpio, rpm and jq (the test workflow
# installs rpm).
set -euo pipefail
# shellcheck source=helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

for t in python3 dpkg-deb rpmbuild rpm2cpio rpm jq; do
  command -v "$t" >/dev/null 2>&1 || { echo "FAIL: this test needs '$t'"; exit 1; }
done
unpack_py="$action/unpack.py"
outside="$work/outside"
mkdir -p "$outside"

# ── Crafted streams ────────────────────────────────────────────────────────
python3 -I - "$work" "$outside" <<'PY'
import io, os, sys, tarfile
work, outside = sys.argv[1], sys.argv[2]

def tar(path, members):
    with tarfile.open(path, "w", format=tarfile.GNU_FORMAT) as t:
        for m in members:
            info = tarfile.TarInfo(m[0])
            kind = m[1]
            data = None
            if kind == "dir":
                info.type = tarfile.DIRTYPE
            elif kind == "file":
                data = m[2]
                info.size = len(data)
            elif kind == "sym":
                info.type = tarfile.SYMTYPE
                info.linkname = m[2]
            elif kind == "hard":
                info.type = tarfile.LNKTYPE
                info.linkname = m[2]
            elif kind == "fifo":
                info.type = tarfile.FIFOTYPE
            t.addfile(info, io.BytesIO(data) if data is not None else None)

tar(os.path.join(work, "good.tar"), [
    ("./", "dir"),
    ("./usr/bin/tool", "file", b"#!/bin/sh\necho tool\n"),
    ("./etc/link", "sym", "/etc/hostname"),
    ("./etc/hard", "hard", "./usr/bin/tool"),
    ("./var/fifo", "fifo"),
    ("./src/.gitignore", "file", b"*\n"),
    ("./src/.cycodeignore", "file", b"*\n"),
    ("./repo/.git/config", "file", b"[core]\n"),
    ("/abs/file.txt", "file", b"absolute\n"),
    ("./big.bin", "file", b"x" * 5_000_001),
    ("./escape", "sym", outside),
    ("./escape/written.txt", "file", b"must stay inside\n"),
])
tar(os.path.join(work, "dotdot.tar"), [("./ok.txt", "file", b"ok\n"), ("./a/../../evil.txt", "file", b"evil\n")])
with open(os.path.join(work, "good.tar"), "rb") as f:
    data = f.read()
with open(os.path.join(work, "cut.tar"), "wb") as f:
    f.write(data[:1500])

def newc(entries):
    out = b""
    ino = 1
    for name, mode, data in entries + [("TRAILER!!!", 0, b"")]:
        n = name.encode() + b"\0"
        fields = [ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(n), 0]
        h = b"070701" + b"".join(b"%08X" % v for v in fields)
        out += h + n + b"\0" * ((4 - (len(h) + len(n)) % 4) % 4)
        out += data + b"\0" * ((4 - len(data) % 4) % 4)
        ino += 1
    return out

good = newc([
    ("./usr", 0o040755, b""),
    ("./usr/lib/x.conf", 0o100644, b"key=value\n"),
    ("./usr/lib/link", 0o120777, b"/etc/hostname"),
    ("./usr/lib/.cycode", 0o100644, b"hide\n"),
])
open(os.path.join(work, "good.cpio"), "wb").write(good)
open(os.path.join(work, "dotdot.cpio"), "wb").write(newc([("../evil", 0o100644, b"evil\n")]))
open(os.path.join(work, "cut.cpio"), "wb").write(good[:150])
open(os.path.join(work, "odc.cpio"), "wb").write(b"070707" + b"0" * 200)
PY

# unpack <kind> <stream> <dest>: sets rc and log.
unpack() {
  rc=0
  log="$(python3 -I "$unpack_py" "$1" "$3" "$3.json" <"$2" 2>&1)" || rc=$?
}
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

d="$work/t1"
unpack tar "$work/good.tar" "$d"
expect_rc "tar good" 0
[ "$(cat "$d/usr/bin/tool" 2>/dev/null)" = $'#!/bin/sh\necho tool' ] && ok || bad "tar good: usr/bin/tool is missing or wrong"
[ "$(mode_of "$d/usr/bin/tool")" = 600 ] && ok || bad "tar good: file mode is not 600"
[ "$(mode_of "$d/usr/bin")" = 700 ] && ok || bad "tar good: folder mode is not 700"
[ ! -e "$d/etc/link" ] && [ ! -L "$d/etc/link" ] && ok || bad "tar good: the symbolic link was written"
[ ! -e "$d/etc/hard" ] && ok || bad "tar good: the hard link was written"
[ ! -e "$d/var/fifo" ] && ok || bad "tar good: the FIFO was written"
[ -f "$d/src/.gitignore~package-publish" ] && [ ! -e "$d/src/.gitignore" ] && ok || bad "tar good: .gitignore was not renamed"
[ -f "$d/src/.cycodeignore~package-publish" ] && ok || bad "tar good: .cycodeignore was not renamed"
[ -f "$d/repo/.git~package-publish/config" ] && ok || bad "tar good: .git was not renamed"
[ -f "$d/abs/file.txt" ] && ok || bad "tar good: the absolute name was not written inside"
[ ! -e "$d/big.bin" ] && ok || bad "tar good: the file over 5 MB was written"
[ -f "$d/escape/written.txt" ] && [ -z "$(ls -A "$outside")" ] && ok || bad "tar good: a file went through a link to outside"
[ -z "$(find "$d" -type l)" ] && ok || bad "tar good: the unpack folder has a link"
got="$(jq -c '[.links_not_written, .special_not_written, .large_not_scanned, .large[0].name, .renamed]' "$d.json" 2>/dev/null || true)"
[ "$got" = '[3,1,1,"big.bin",3]' ] && ok || bad "tar good: report $got"

unpack tar "$work/dotdot.tar" "$work/t2"
expect_rc "tar with .." 3
expect_has "tar with .." "has '..'"
[ ! -e "$work/evil.txt" ] && ok || bad "tar with ..: a file was written outside"

unpack tar "$work/cut.tar" "$work/t3"
expect_rc "cut tar" 3

d="$work/c1"
unpack cpio "$work/good.cpio" "$d"
expect_rc "cpio good" 0
[ "$(cat "$d/usr/lib/x.conf" 2>/dev/null)" = "key=value" ] && ok || bad "cpio good: x.conf missing"
[ ! -e "$d/usr/lib/link" ] && ok || bad "cpio good: the link was written"
[ -f "$d/usr/lib/.cycode~package-publish" ] && ok || bad "cpio good: .cycode was not renamed"
unpack cpio "$work/dotdot.cpio" "$work/c2"
expect_rc "cpio with .." 3
unpack cpio "$work/cut.cpio" "$work/c3"
expect_rc "cut cpio" 3
unpack cpio "$work/odc.cpio" "$work/c4"
expect_rc "cpio wrong magic" 3
expect_has "cpio wrong magic" "not a newc cpio stream"

# ── Real packages through prepare.sh and unpack.sh ─────────────────────────
ws="$work/ws"
mkdir -p "$ws/dist"
root="$work/debroot"
mkdir -p "$root/DEBIAN" "$root/usr/share/demo" "$root/etc/demo"
printf 'Package: demo\nVersion: 1.0-1\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: demo\n' >"$root/DEBIAN/control"
printf '#!/bin/sh\necho postinst-marker-deb\n' >"$root/DEBIAN/postinst"
chmod 755 "$root/DEBIAN/postinst"
printf 'data-marker-deb\n' >"$root/usr/share/demo/readme.txt"
printf 'build/\n' >"$root/usr/share/demo/.gitignore"
ln -s /etc/hostname "$root/etc/demo/link"
dpkg-deb --root-owner-group --build "$root" "$ws/dist/demo_1.0-1_all.deb" >/dev/null

top="$work/rpmbuild"
mkdir -p "$top/SPECS"
cat >"$top/SPECS/demo.spec" <<'SPEC'
Name: demo
Version: 1.0
Release: 1
Summary: demo
License: MIT
BuildArch: noarch
%description
demo
%install
mkdir -p %{buildroot}/usr/share/demo
printf 'data-marker-rpm\n' > %{buildroot}/usr/share/demo/readme.txt
%post
echo postinst-marker-rpm
%files
/usr/share/demo/readme.txt
SPEC
rpmbuild --quiet --define "_topdir $top" -bb "$top/SPECS/demo.spec" >/dev/null 2>&1 \
  || { echo "FAIL: rpmbuild could not build the test package"; exit 1; }
cp "$top"/RPMS/noarch/demo-1.0-1.noarch.rpm "$ws/dist/"

run_chain() {
  local out="$work/out.txt" all="$work/all"
  : >"$out"; : >"$all"; : >"$work/summary"
  rm -rf "$work/rt"; mkdir -p "$work/rt"
  rc=0
  env -i PATH="$PATH" HOME="$work" RUNNER_OS=Linux RUNNER_TEMP="$work/rt" GITHUB_WORKSPACE="$ws" \
    GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$work/summary" EVENT_NAME=push \
    IN_FILES='dist/*' IN_SCAN_ONLY=true IN_REPUBLISH=false IN_SYNC_TIMEOUT=600 \
    IN_CLOUDSMITH_ORG=tenstorrent IN_OIDC_AUDIENCE=https://github.com/tenstorrent \
    IN_CYCODE_CLIENT_ID=dummy IN_CYCODE_SECRET_SET=true IN_CYCODE_API_URL=https://api.cycode.com \
    bash "$action/prepare.sh" >>"$all" 2>&1 || rc=$?
  wdir="$(sed -n 's/^work-dir=//p' "$out")"
  if [ "$rc" -eq 0 ]; then
    [ -z "${1:-}" ] || "$1" "$wdir"
    env -i PATH="$PATH" HOME="$work" WORK_DIR="$wdir" GITHUB_ACTION_PATH="$action" \
      GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="$work/summary" \
      bash "$action/unpack.sh" >>"$all" 2>&1 || rc=$?
  fi
  log="$(cat "$all")"
}

run_chain
expect_rc "real packages" 0
deb_dir="$(echo "$wdir"/scan/*-demo_1.0-1_all.deb)"
rpm_dir="$(echo "$wdir"/scan/*-demo-1.0-1.noarch.rpm)"
grep -q postinst-marker-deb "$deb_dir/control/postinst" 2>/dev/null && ok || bad "real deb: control/postinst missing"
grep -q data-marker-deb "$deb_dir/data/usr/share/demo/readme.txt" 2>/dev/null && ok || bad "real deb: data file missing"
[ -f "$deb_dir/data/usr/share/demo/.gitignore~package-publish" ] && ok || bad "real deb: .gitignore not renamed"
[ ! -e "$deb_dir/data/etc/demo/link" ] && [ ! -L "$deb_dir/data/etc/demo/link" ] && ok || bad "real deb: the link was written"
grep -q data-marker-rpm "$rpm_dir/payload/usr/share/demo/readme.txt" 2>/dev/null && ok || bad "real rpm: payload file missing"
grep -q postinst-marker-rpm "$rpm_dir/rpm-scripts.txt" 2>/dev/null && ok || bad "real rpm: install script missing in rpm-scripts.txt"
expect_has "real packages" "Unpacked demo_1.0-1_all.deb (data)"
[[ "$(cat "$work/summary")" == *"| \`demo-1.0-1.noarch.rpm\` | payload |"* ]] && ok || bad "real packages: summary row missing"

change_copy() { printf 'x' >>"$(jq -r '.files[] | select(.format == "deb") | .path' "$1/plan.json")"; }
run_chain change_copy
expect_rc "changed copy" 1
expect_has "changed copy" "changed after the check"

printf '!<arch>\nbroken' >"$ws/dist/broken_1.0_all.deb"
run_chain
expect_rc "broken deb" 1
expect_has "broken deb" "cannot unpack broken_1.0_all.deb"
rm -f "$ws/dist/broken_1.0_all.deb"

finish
