#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016 # ok never fails; backticks are Markdown.
# Test helper for .github/workflows/cloudsmith-publish-test.yml. Not used by the action.
# Checks of unpack.py with crafted tar and cpio streams:
#   - regular files and folders are written (mode 0600 / 0700); links,
#     FIFOs and devices are not; a link cannot make a later file go outside;
#   - '..' stops the unpack (exit 3); a leading '/' is removed;
#   - .gitignore, .cycodeignore, .git and .cycode get a suffix;
#   - a text file over 5,000,000 bytes is written as pieces with an overlap,
#     cut between characters (a marker on a piece boundary is whole in one
#     piece, each piece is valid UTF-8, and the pieces give the full file);
#     a binary file over 5,000,000 bytes is not written and is listed;
#     binary files are counted; a piece or .gz output that is binary is
#     listed as not scanned;
#   - text that is not UTF-8 (Latin-1, UTF-16 with a BOM) is written as
#     UTF-8; valid UTF-8 stays the same;
#   - the 8 GiB limit counts all bytes read and unpacked, unpacked .gz data
#     one time (tested with a lower limit);
#   - a single .gz file is unpacked; a broken or too large .gz and other
#     archives are written as they are and listed;
#   - a broken or cut stream, a wrong cpio magic, and data after the end of
#     a tar or cpio stream stop the unpack;
#   - the .deb member check: only debian-binary, control.tar*, data.tar*,
#     _gpg*, each of the first three one time; _gpg* members are written;
#   - the rpm header text is written as UTF-8, also with a 0xFF byte that
#     would make it binary;
#   - a sparse tar member stops the unpack.
# Checks of prepare.sh + unpack.sh with a real .deb (dpkg-deb --build) and a
# real .rpm (rpmbuild): control files, install scripts, data, payload, rpm
# header text; a copy that changed after the prepare step stops the unpack;
# a .deb with an extra ar member stops the unpack; the _gpg* member of a
# signed .deb is scanned.
# Needs python3, dpkg-deb, rpmbuild, rpm2cpio, rpm, jq and iconv (the test workflow
# installs rpm).
set -euo pipefail
# shellcheck source=helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

for t in python3 dpkg-deb rpmbuild rpm2cpio rpm jq iconv; do
  command -v "$t" >/dev/null 2>&1 || { echo "FAIL: this test needs '$t'"; exit 1; }
done
unpack_py="$action/unpack.py"
outside="$work/outside"
mkdir -p "$outside"

# ── Crafted streams ────────────────────────────────────────────────────────
python3 -I - "$work" "$outside" <<'PY'
import codecs, gzip, io, os, sys, tarfile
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
    ("./big.bin", "file", b"\x00" * 5_000_001),
    ("./small.bin", "file", b"\x7fELF\x02\x01\x01\x00" + b"\x00" * 100),
    ("./escape", "sym", outside),
    ("./escape/written.txt", "file", b"must stay inside\n"),
])
tar(os.path.join(work, "dotdot.tar"), [("./ok.txt", "file", b"ok\n"), ("./a/../../evil.txt", "file", b"evil\n")])
with open(os.path.join(work, "good.tar"), "rb") as f:
    data = f.read()
with open(os.path.join(work, "cut.tar"), "wb") as f:
    f.write(data[:1500])
with open(os.path.join(work, "trailing.tar"), "wb") as f:
    f.write(data + b"data after the end")
with open(os.path.join(work, "zeros.tar"), "wb") as f:
    f.write(data + b"\x00" * 20000)

# Text of 9,500,000 bytes with a marker over the first piece boundary
# (4,000,000) and one at the end.
# The first cut (4,000,000) is inside the 3-byte character of the marker.
def lines(size, form):
    out = bytearray()
    n = 0
    while len(out) < size:
        out += form % n
        n += 1
    return out[:size]
text = lines(9_500_000, "line %08d of the large text, Größe €\n".encode())
marker = "BOUNDARY-€€€€-MARKER".encode()
text[3_999_990:3_999_990 + len(marker)] = marker
text[-len(marker):] = marker.lower()
text = bytes(text)
text.decode("utf-8")
assert (text[4_000_000] & 0xC0) == 0x80
open(os.path.join(work, "big.txt"), "wb").write(text)
latin1 = bytes(lines(6_000_000, b"caf\xe9 line %08d \xa9 J\xfcrgen\n"))
open(os.path.join(work, "big-latin1.txt"), "wb").write(latin1)
nul = lines(6_000_000, b"line %08d before and after zero bytes\n")
nul[3_934_000:3_936_000] = b"\x00" * 2000
inner = io.BytesIO()
with tarfile.open(fileobj=inner, mode="w") as t:
    info = tarfile.TarInfo("inner.txt")
    info.size = 6
    t.addfile(info, io.BytesIO(b"inner\n"))
two_members = gzip.compress(b"first gz member\n") + gzip.compress(b"GZ-MARKER-0123 in the second member\n")
tar(os.path.join(work, "nested.tar"), [
    ("./doc/big.txt", "file", text),
    ("./doc/big-latin1.txt", "file", latin1),
    ("./doc/nul.txt", "file", bytes(nul)),
    ("./doc/inner.gz", "file", gzip.compress(inner.getvalue())),
    ("./doc/latin1.txt", "file", b"Copyright \xa9 2026 J\xfcrgen M\xfcller LATIN1-MARKER\n"),
    ("./doc/utf16.txt", "file", codecs.BOM_UTF16_LE + "UTF16-MARKER Größe\n".encode("utf-16-le")),
    ("./doc/plain.txt", "file", "plain UTF-8 Größe €\n".encode()),
    ("./doc/changes.txt.gz", "file", two_members),
    ("./doc/broken.gz", "file", b"\x1f\x8b\x08\x00broken"),
    ("./doc/bomb.gz", "file", gzip.compress(b"\x00" * (257 * 1024 * 1024), 9)),
    ("./lib/app.jar", "file", b"PK\x03\x04 not scanned"),
    ("./lib/data.tar.gz", "file", gzip.compress(b"not unpacked")),
])

# A broken header after the first member: tarfile stops there without an error.
tar(os.path.join(work, "two.tar"), [("./a.txt", "file", b"a\n"), ("./b.txt", "file", b"SECOND-MEMBER\n")])
raw = bytearray(open(os.path.join(work, "two.tar"), "rb").read())
raw[1024 + 148:1024 + 156] = b"0000000\x00"
open(os.path.join(work, "badheader.tar"), "wb").write(bytes(raw))

def ar(members, bsd=()):
    out = b"!<arch>\n"
    for name, data in members:
        if name in bsd:
            field = b"#1/%d" % len(name)
            data = name + data
        else:
            field = name + b"/"
        out += field.ljust(16) + b"0".ljust(12) + b"0".ljust(6) + b"0".ljust(6) + b"100644".ljust(8)
        out += str(len(data)).encode().ljust(10) + b"`\n" + data + (b"\n" if len(data) % 2 else b"")
    return out
ok_members = [(b"debian-binary", b"2.0\n"), (b"control.tar.xz", b"c"), (b"data.tar.xz", b"d")]
open(os.path.join(work, "ok.ar"), "wb").write(ar(ok_members + [(b"_gpgbuilder", b"sig")]))
open(os.path.join(work, "bsd.ar"), "wb").write(ar(ok_members, bsd=(b"data.tar.xz",)))
open(os.path.join(work, "extra.ar"), "wb").write(ar(ok_members + [(b"payload.bin", b"hidden")]))
open(os.path.join(work, "twodata.ar"), "wb").write(ar(ok_members + [(b"data.tar.gz", b"d2")]))
open(os.path.join(work, "nodata.ar"), "wb").write(ar(ok_members[:2]))
open(os.path.join(work, "cut.ar"), "wb").write(ar(ok_members)[:-3])
open(os.path.join(work, "junk.ar"), "wb").write(ar(ok_members) + b"junk")

# For the byte limit (run with a lower limit): 6 MB of binary data that is
# not written, and a small .gz that unpacks to 4 MB.
tar(os.path.join(work, "capbin.tar"), [("./big.bin", "file", b"\x00" * 6_000_000)])
tar(os.path.join(work, "capgz.tar"), [("./big.txt.gz", "file", gzip.compress(b"a" * 4_000_000))])
tar(os.path.join(work, "capgz-ok.tar"), [("./mid.txt.gz", "file", gzip.compress(b"a" * 2_000_000))])
open(os.path.join(work, "header-ff.txt"), "wb").write(b"Name        : demo\nSummary     : caf\xff HEADER-FF-MARKER\n")

# A GNU sparse member: 512 bytes of data at offset 10 GiB, so tarfile would
# make 10 GiB of zero bytes that are not in the stream.
info = tarfile.TarInfo("./hole.bin")
info.type = tarfile.GNUTYPE_SPARSE
info.size = 512
head = bytearray(info.tobuf(tarfile.GNU_FORMAT))
hole = 10 * 1024 ** 3
head[386:398] = b"%011o\0" % hole
head[398:410] = b"%011o\0" % 512
head[482] = 0
head[483:495] = b"%011o\0" % (hole + 512)
head[148:156] = b" " * 8
head[148:156] = b"%06o\0 " % sum(head)
with open(os.path.join(work, "sparse.tar"), "wb") as f:
    f.write(bytes(head) + b"x" * 512 + b"\0" * 10240)
with tarfile.open(os.path.join(work, "sparse.tar")) as t:
    assert t.getmembers()[0].issparse()
open(os.path.join(work, "header-latin1.txt"), "wb").write(b"Name        : demo\n* Mon Dec 14 2026 J\xfcrgen - 1.0-1\n- caf\xe9 HEADER-MARKER\n")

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
open(os.path.join(work, "trailing.cpio"), "wb").write(good + b"data after the trailer")
open(os.path.join(work, "zeros.cpio"), "wb").write(good + b"\x00" * 512)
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
[ -f "$d/src/.gitignore~cloudsmith-publish" ] && [ ! -e "$d/src/.gitignore" ] && ok || bad "tar good: .gitignore was not renamed"
[ -f "$d/src/.cycodeignore~cloudsmith-publish" ] && ok || bad "tar good: .cycodeignore was not renamed"
[ -f "$d/repo/.git~cloudsmith-publish/config" ] && ok || bad "tar good: .git was not renamed"
[ -f "$d/abs/file.txt" ] && ok || bad "tar good: the absolute name was not written inside"
[ -z "$(find "$d" -name 'big.bin*')" ] && ok || bad "tar good: the binary file over 5 MB was written"
[ -f "$d/escape/written.txt" ] && [ -z "$(ls -A "$outside")" ] && ok || bad "tar good: a file went through a link to outside"
[ -z "$(find "$d" -type l)" ] && ok || bad "tar good: the unpack folder has a link"
got="$(jq -c '[.links_not_written, .special_not_written, .large_binary_not_scanned, .large_binary[0].name, .large_binary[0].size, .renamed, .binary, .large_split]' "$d.json" 2>/dev/null || true)"
[ "$got" = '[3,1,1,"big.bin",5000001,3,1,0]' ] && ok || bad "tar good: report $got"

unpack tar "$work/trailing.tar" "$work/t4"
expect_rc "tar with data after the end" 3
expect_has "tar with data after the end" "data after its end mark"
unpack tar "$work/zeros.tar" "$work/t5"
expect_rc "tar with zero bytes after the end" 0
unpack tar "$work/badheader.tar" "$work/t6"
expect_rc "tar with a broken second header" 3
expect_has "tar with a broken second header" "data after its end mark"

d="$work/t7"
unpack tar "$work/nested.tar" "$d"
expect_rc "tar nested" 0
# pieces <name> <original as UTF-8>: checks the pieces of doc/<name>.
pieces() {
  python3 -I - "$d" "$1" "$2" 2>&1 <<'PY' || true
import glob, os, sys
d, name, original = sys.argv[1], sys.argv[2], open(sys.argv[3], "rb").read()
names = sorted(glob.glob(os.path.join(d, "doc", name + "~part-*")))
pieces = [open(n, "rb").read() for n in names]
print("count", len(pieces))
print("size", all(len(p) <= 4_000_000 for p in pieces))
utf8 = True
for p in pieces:
    try:
        p.decode("utf-8")
    except UnicodeDecodeError:
        utf8 = False
print("utf8", utf8)
# Each piece is a part of the original; each starts at least 65,536 bytes
# before the end of the one before it; together they give all of it.
end, full = 0, bool(pieces)
for i, p in enumerate(pieces):
    at = original.find(p, max(0, end - 65_536 - 8))
    if (i == 0 and at != 0) or (i > 0 and not (0 <= at <= end - 65_536)):
        full = False
    end = at + len(p)
print("full", full and end == len(original))
print("original-absent", not os.path.exists(os.path.join(d, "doc", name)))
PY
}
got="$(pieces big.txt "$work/big.txt")"
[ "$got" = $'count 3\nsize True\nutf8 True\nfull True\noriginal-absent True' ] \
  && ok || bad "tar nested: large text pieces: $(tr '\n' ' ' <<<"$got")"
grep -q "BOUNDARY-€€€€-MARKER" "$d/doc/big.txt~part-002" && ok || bad "tar nested: the marker over the first cut is not whole in piece 2"
grep -q "boundary-€€€€-marker" "$d/doc/big.txt~part-003" && ok || bad "tar nested: the end marker is not in piece 3"
iconv -f latin1 -t utf-8 "$work/big-latin1.txt" >"$work/big-latin1.utf8"
got="$(pieces big-latin1.txt "$work/big-latin1.utf8")"
[ "$got" = $'count 2\nsize True\nutf8 True\nfull True\noriginal-absent True' ] \
  && ok || bad "tar nested: Latin-1 large text pieces: $(tr '\n' ' ' <<<"$got")"
grep -q "LATIN1-MARKER" "$d/doc/latin1.txt" && [ "$(iconv -f latin1 -t utf-8 <<<$'Copyright \xa9 2026 J\xfcrgen M\xfcller LATIN1-MARKER')" = "$(cat "$d/doc/latin1.txt")" ] \
  && ok || bad "tar nested: the Latin-1 file is not UTF-8"
[ "$(cat "$d/doc/utf16.txt")" = "UTF16-MARKER Größe" ] && ok || bad "tar nested: the UTF-16 file is not UTF-8 without BOM"
[ "$(cat "$d/doc/plain.txt")" = "plain UTF-8 Größe €" ] && ok || bad "tar nested: the UTF-8 file changed"
grep -q GZ-MARKER-0123 "$d/doc/changes.txt.gz~gunzip" 2>/dev/null && grep -q "first gz member" "$d/doc/changes.txt.gz~gunzip" \
  && ok || bad "tar nested: the .gz file (two members) was not unpacked"
[ ! -e "$d/doc/changes.txt.gz" ] && ok || bad "tar nested: the unpacked .gz file was also written as it is"
[ -f "$d/doc/broken.gz" ] && [ -f "$d/doc/bomb.gz" ] && [ ! -e "$d/doc/bomb.gz~gunzip" ] && ok || bad "tar nested: broken or too large .gz not written as it is"
n_pieces="$(find "$d" -name '*~part-*' | wc -l | tr -d ' ')"
got="$(jq -c '[.large_split, .pieces, .gunzipped, .converted, .binary, .binary_parts_not_scanned, (.binary_parts | sort), .archives_not_scanned, (.archives | sort)]' "$d.json" 2>/dev/null || true)"
[ "$got" = '[3,'"$n_pieces"',2,3,5,2,["doc/inner.gz~gunzip","doc/nul.txt~part-002"],4,["doc/bomb.gz","doc/broken.gz","lib/app.jar","lib/data.tar.gz"]]' ] \
  && [ "$n_pieces" = 7 ] && ok || bad "tar nested: report $got ($n_pieces pieces)"

# The byte limit counts data that is not written and unpacked .gz data.
# limited <tar> <dest>: unpack.py with a limit of 3,000,000 bytes.
limited() {
  rc=0
  log="$(python3 -I - "$unpack_py" "$1" "$2" 2>&1 <<'PY'
import importlib.util, io, sys
spec = importlib.util.spec_from_file_location("unpack", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
m.MAX_BYTES = 3_000_000
sys.stdin = io.TextIOWrapper(open(sys.argv[2], "rb"))
sys.exit(m.main(["unpack.py", "tar", sys.argv[3], sys.argv[3] + ".json"]))
PY
)" || rc=$?
}
limited "$work/capbin.tar" "$work/t8"
expect_rc "byte limit, large binary" 3
expect_has "byte limit, large binary" "unpacks to more than 3000000 bytes"
limited "$work/capgz.tar" "$work/t9"
expect_rc "byte limit, .gz" 3
expect_has "byte limit, .gz" "unpacks to more than 3000000 bytes"
limited "$work/two.tar" "$work/t10"
expect_rc "byte limit, small archive" 0
limited "$work/capgz-ok.tar" "$work/t12"
expect_rc "byte limit, .gz counted once" 0
[ "$(jq .processed "$work/t12.json" 2>/dev/null)" -lt 2100000 ] 2>/dev/null && ok || bad "byte limit, .gz counted once: processed is $(jq .processed "$work/t12.json" 2>/dev/null)"

unpack rpm-header "$work/header-latin1.txt" "$work/h1"
expect_rc "rpm header" 0
[ "$(cat "$work/h1/rpm-header.txt")" = "$(iconv -f latin1 -t utf-8 "$work/header-latin1.txt")" ] && ok || bad "rpm header: not written as UTF-8"
[ "$(jq .converted "$work/h1.json")" = 1 ] && ok || bad "rpm header: not counted as converted"
unpack rpm-header "$work/header-ff.txt" "$work/h2"
expect_rc "rpm header with 0xFF" 0
[ "$(cat "$work/h2/rpm-header.txt")" = $'Name        : demo\nSummary     : caf\xc3\xbf HEADER-FF-MARKER' ] && ok || bad "rpm header with 0xFF: not written as UTF-8 text"
[ "$(jq -c '[.binary, .binary_parts_not_scanned, .converted]' "$work/h2.json")" = '[0,0,1]' ] && ok || bad "rpm header with 0xFF: report $(jq -c . "$work/h2.json")"

timeout 60 python3 -I "$unpack_py" tar "$work/t11" "$work/t11.json" <"$work/sparse.tar" >"$work/sparse.log" 2>&1 && rc=0 || rc=$?
log="$(cat "$work/sparse.log")"
expect_rc "sparse member" 3
expect_has "sparse member" "refuses sparse members"

# deb-members <ar file>: sets rc, log and dm (the folder for _gpg* members).
deb_members() {
  rc=0
  dm="$work/dm-$(basename "$1")"
  log="$(python3 -I "$unpack_py" deb-members "$1" "$dm" "$dm.json" 2>&1)" || rc=$?
}
deb_members "$work/ok.ar"
expect_rc "ar with _gpg member" 0
expect_has "ar with _gpg member" "debian-binary control.tar.xz data.tar.xz _gpgbuilder"
[ "$(cat "$dm/_gpgbuilder" 2>/dev/null)" = sig ] && ok || bad "ar with _gpg member: the member was not written"
[ "$(jq -c '[.entries, .files]' "$dm.json" 2>/dev/null)" = '[1,1]' ] && ok || bad "ar with _gpg member: report"
deb_members "$work/bsd.ar"
expect_rc "ar with BSD name" 0
expect_has "ar with BSD name" "data.tar.xz"
deb_members "$work/extra.ar"
expect_rc "ar with extra member" 3
expect_has "ar with extra member" "members that dpkg-deb does not unpack: 'payload.bin'"
deb_members "$work/twodata.ar"
expect_rc "ar with two data members" 3
expect_has "ar with two data members" "2 data.tar* members"
deb_members "$work/nodata.ar"
expect_rc "ar without data member" 3
deb_members "$work/cut.ar"
expect_rc "cut ar" 3
deb_members "$work/junk.ar"
expect_rc "ar with junk after the members" 3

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
[ -f "$d/usr/lib/.cycode~cloudsmith-publish" ] && ok || bad "cpio good: .cycode was not renamed"
unpack cpio "$work/dotdot.cpio" "$work/c2"
expect_rc "cpio with .." 3
unpack cpio "$work/cut.cpio" "$work/c3"
expect_rc "cut cpio" 3
unpack cpio "$work/odc.cpio" "$work/c4"
expect_rc "cpio wrong magic" 3
expect_has "cpio wrong magic" "not a newc cpio stream"
unpack cpio "$work/trailing.cpio" "$work/c5"
expect_rc "cpio with data after the trailer" 3
expect_has "cpio with data after the trailer" "data after its TRAILER!!! entry"
unpack cpio "$work/zeros.cpio" "$work/c6"
expect_rc "cpio with zero bytes after the trailer" 0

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
%changelog
* Mon Dec 14 2026 Test <test@example.invalid> - 1.0-1
- changelog-marker-rpm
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
    IN_CYCODE_CLIENT_ID=dummy IN_CYCODE_SECRET_SET=true IN_CYCODE_API_URL=https://api.cycode.com IN_CYCODE_OIDC_AUDIENCE=cycode \
    bash "$action/prepare.sh" >>"$all" 2>&1 || rc=$?
  wdir="$(sed -n 's/^work-dir=//p' "$out")"
  if [ "$rc" -eq 0 ]; then
    [ "${1:-}" != change-copy ] || printf 'x' >>"$(jq -r '.files[] | select(.format == "deb") | .path' "$wdir/plan.json")"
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
[ -f "$deb_dir/data/usr/share/demo/.gitignore~cloudsmith-publish" ] && ok || bad "real deb: .gitignore not renamed"
[ ! -e "$deb_dir/data/etc/demo/link" ] && [ ! -L "$deb_dir/data/etc/demo/link" ] && ok || bad "real deb: the link was written"
grep -q data-marker-rpm "$rpm_dir/payload/usr/share/demo/readme.txt" 2>/dev/null && ok || bad "real rpm: payload file missing"
grep -q postinst-marker-rpm "$rpm_dir/header/rpm-header.txt" 2>/dev/null && ok || bad "real rpm: install script missing in rpm-header.txt"
grep -q changelog-marker-rpm "$rpm_dir/header/rpm-header.txt" 2>/dev/null && ok || bad "real rpm: change log missing in rpm-header.txt"
grep -q '^Name *: demo' "$rpm_dir/header/rpm-header.txt" 2>/dev/null && ok || bad "real rpm: information missing in rpm-header.txt"
[[ "$(cat "$work/summary")" == *"| \`demo-1.0-1.noarch.rpm\` | header |"* ]] && ok || bad "real packages: summary row for the rpm header missing"
expect_has "real packages" "Unpacked demo_1.0-1_all.deb (data)"
[[ "$(cat "$work/summary")" == *"| \`demo-1.0-1.noarch.rpm\` | payload |"* ]] && ok || bad "real packages: summary row missing"

run_chain change-copy
expect_rc "changed copy" 1
expect_has "changed copy" "changed after the check"

printf '!<arch>\nbroken' >"$ws/dist/broken_1.0_all.deb"
run_chain
expect_rc "broken deb" 1
expect_has "broken deb" "cannot unpack broken_1.0_all.deb"
rm -f "$ws/dist/broken_1.0_all.deb"

# A real .deb with one more ar member: dpkg-deb would not give it to the scan.
python3 -I - "$ws/dist/demo_1.0-1_all.deb" "$ws/dist/extra_1.0_all.deb" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if len(data) % 2:
    data += b"\n"
extra = b"hidden payload\n"
data += b"payload.bin/".ljust(16) + b"0".ljust(12) + b"0".ljust(6) + b"0".ljust(6) + b"100644".ljust(8)
data += str(len(extra)).encode().ljust(10) + b"`\n" + extra + (b"\n" if len(extra) % 2 else b"")
open(sys.argv[2], "wb").write(data)
PY
dpkg-deb --info "$ws/dist/extra_1.0_all.deb" >/dev/null 2>&1 && ok || bad "extra member: dpkg-deb does not accept the test package"
run_chain
expect_rc "deb with extra member" 1
expect_has "deb with extra member" "cannot unpack extra_1.0_all.deb: unpack: the .deb has members that dpkg-deb does not unpack: 'payload.bin'"
rm -f "$ws/dist/extra_1.0_all.deb"

# A signed .deb: dpkg-deb does not unpack the _gpgorigin member, so it is
# written for the scan.
python3 -I - "$ws/dist/demo_1.0-1_all.deb" "$ws/dist/signed_1.0_all.deb" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if len(data) % 2:
    data += b"\n"
sig = b"-----BEGIN PGP SIGNATURE-----\nGPG-MARKER\n-----END PGP SIGNATURE-----\n"
data += b"_gpgorigin/".ljust(16) + b"0".ljust(12) + b"0".ljust(6) + b"0".ljust(6) + b"100644".ljust(8)
data += str(len(sig)).encode().ljust(10) + b"`\n" + sig + (b"\n" if len(sig) % 2 else b"")
open(sys.argv[2], "wb").write(data)
PY
run_chain
expect_rc "signed deb" 0
grep -q GPG-MARKER "$(echo "$wdir"/scan/*-signed_1.0_all.deb)/signatures/_gpgorigin" 2>/dev/null && ok || bad "signed deb: _gpgorigin not written for the scan"
[[ "$(cat "$work/summary")" == *"| \`signed_1.0_all.deb\` | signatures |"* ]] && ok || bad "signed deb: summary row missing"
[[ "$(cat "$work/summary")" != *"| \`demo_1.0-1_all.deb\` | signatures |"* ]] && ok || bad "signed deb: a signatures row for a .deb without signatures"
rm -f "$ws/dist/signed_1.0_all.deb"

finish
