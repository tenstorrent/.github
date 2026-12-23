"""Unpacks one archive for the secret scan.

Usage:
  python3 -I unpack.py tar|cpio|rpm-header <dest> <report>   (data on stdin)
  python3 -I unpack.py deb-members <file.deb> <dest> <report>

  tar   a plain (not compressed) tar stream, from dpkg-deb --ctrl-tarfile or
        dpkg-deb --fsys-tarfile
  cpio  a "newc" cpio stream, from rpm2cpio
  rpm-header  the header text of an .rpm (from rpm -qp), written as
        <dest>/rpm-header.txt with the rules below; it is always text
  deb-members  reads the ar member list of a .deb. Only debian-binary,
        control.tar*, data.tar* and _gpg* are allowed, and debian-binary,
        control.tar* and data.tar* each exactly one time. Any other member
        could carry data that dpkg-deb does not give to the scan. The _gpg*
        members (signatures) are written to <dest> for the scan, with the
        rules below. Prints the member names.

Rules. They make the result safe to scan, and complete:
  - Only regular files and folders are written. Symbolic links, hard links,
    devices and FIFOs are not written: a link could point at a file of the
    runner (and the scanner sends file content to Cycode), and a FIFO could
    stop the scan. The data of a hard link is in its first copy.
  - A name with '..' stops the unpack (exit 3): a real package has no such
    name. A leading '/' or './' is removed.
  - Files are made new (O_EXCL, O_NOFOLLOW), mode 0600, folders 0700.
  - A name part that the scanner reads as an ignore rule, or that it never
    scans (.gitignore, .cycodeignore, .git, .cycode), gets the suffix
    '~cloudsmith-publish'. Then the package cannot hide its own files from the
    scan, and the scanner still reads these files.
  - "Binary" is the rule of the Cycode CLI 3.28.3 (binary_utils.py,
    is_binary_string) on the first 1024 bytes. The CLI does not scan binary
    files. A binary file is written as it is; over 5,000,000 bytes it is not
    written, and it is listed.
  - Text (not binary): the CLI reads each file as strict UTF-8, and with
    --stop-on-error a file that is not valid UTF-8 stops the whole scan. So
    the scan copy of a text file is always UTF-8: UTF-16 or UTF-32 with a
    byte order mark is decoded by that mark; in other text, each byte that
    is not part of valid UTF-8 is read as Latin-1. Valid UTF-8 stays
    unchanged. Only the scan copy changes, never the published file.
  - The CLI does not scan a file over 5,000,000 bytes. Text that is larger
    (as UTF-8) is written as pieces '<name>~part-NNN' of at most 4,000,000
    bytes, cut between two characters. Each piece starts at least 65,536
    bytes before the end of the one before it, so a secret of up to 65,536
    bytes on a boundary is whole in one piece.
  - A single-file gzip member (name '*.gz', not '*.tar.gz') of at most
    64 MiB is unpacked to '<name>~gunzip' (at most 256 MiB), so the scan
    sees its text. A .gz that is larger, broken or bigger when unpacked is
    written as it is and listed as an archive that is not scanned.
  - Other nested archives (.zip, .jar, .whl, .tar.*, .xz, ...) are written
    as they are; the CLI sees them as binary. They are listed.
  - A piece, a '~gunzip' file or a converted text file that the CLI will
    see as binary (for example a piece that starts with zero bytes, or a
    tar file in a .gz) is listed as not scanned.
  - Data after the end of the archive (other than zero bytes) stops the
    unpack: a reader can stop early, and the rest would not be scanned.
  - A sparse tar member stops the unpack: its holes are not in the stream,
    so the byte limit would not stop a huge one.
  - At most 8 GiB are read from one archive (with the unpacked .gz data),
    and at most 8 GiB are written; more stops the unpack.

Writes a JSON report to <report>. Exit 0 on success, 3 for an unsafe or
broken archive, 2 for usage.
"""

import codecs
import json
import os
import re
import sys
import tarfile
import zlib

MAX_SCAN_BYTES = 5_000_000
PIECE_BYTES = 4_000_000
OVERLAP_BYTES = 65_536
GZ_IN_MAX = 64 * 1024 * 1024
GZ_OUT_MAX = 256 * 1024 * 1024
MAX_BYTES = 8 * 1024 * 1024 * 1024
MAX_ENTRIES = 500_000
MAX_LISTED = 200
CHUNK = 1 << 20
RING_BYTES = 1 << 20
RENAME = {b".gitignore", b".cycodeignore", b".git", b".cycode"}
SUFFIX = b"~cloudsmith-publish"
ARCHIVE_SUFFIXES = (
    b".tar", b".tgz", b".tbz", b".tbz2", b".txz", b".tlz", b".zip", b".jar",
    b".war", b".ear", b".whl", b".egg", b".nupkg", b".xz", b".bz2", b".zst",
    b".lz4", b".lzma", b".lz", b".7z", b".rar", b".deb", b".rpm", b".cpio",
    b".z", b".gz",
)

# The binary rule of the Cycode CLI 3.28.3 (cycode/cli/utils/binary_utils.py).
_TEXT_BYTES = b"\n\r\t\f\b" + bytes(range(32, 127))
_HIGH_BYTES = bytes(range(127, 256))
_BOMS = (
    (b"\xff\xfe\x00\x00", "utf-32-le"),
    (b"\x00\x00\xfe\xff", "utf-32-be"),
    (b"\xff\xfe", "utf-16-le"),
    (b"\xfe\xff", "utf-16-be"),
)


def bom_codec(head):
    """Returns (BOM, codec) when the CLI reads head as BOM-marked UTF-16/32."""
    for bom, encoding in _BOMS:
        if head.startswith(bom):
            try:
                head.decode(encoding)
                return bom, encoding
            except UnicodeDecodeError:
                pass
    return None


# Error handler for the UTF-8 decoder: a byte that is not part of valid
# UTF-8 is read as Latin-1 (this cannot fail). The counter shows if it ran.
FALLBACK = "cloudsmith-publish-latin1"
FALLBACK_HITS = [0]


def _latin1_fallback(err):
    FALLBACK_HITS[0] += 1
    return err.object[err.start:err.end].decode("latin-1"), err.end


codecs.register_error(FALLBACK, _latin1_fallback)


def utf8_start(buf, pos):
    """The nearest position at or before pos that starts a UTF-8 character."""
    while pos > 0 and (buf[pos] & 0xC0) == 0x80:
        pos -= 1
    return pos


def looks_binary(chunk, name=b""):
    if name.endswith(b".pyc"):
        return True
    if not chunk:
        return False
    ratio_low = len(chunk.translate(None, _TEXT_BYTES)) / len(chunk)
    ratio_high = len(chunk.translate(None, _HIGH_BYTES)) / len(chunk)
    likely = (ratio_low > 0.3 and ratio_high < 0.05) or (ratio_low > 0.8 and ratio_high > 0.8)
    for bom, encoding in _BOMS:
        if chunk.startswith(bom):
            try:
                chunk.decode(encoding)
                return False
            except UnicodeDecodeError:
                pass
    zero_or_ff = b"\x00" in chunk or b"\xff" in chunk
    if likely:
        if zero_or_ff:
            return True
        try:
            chunk.decode("utf-8")
            return False
        except UnicodeDecodeError:
            return True
    return zero_or_ff


class Unsafe(Exception):
    pass


def chunks_of(stream, size):
    """Yields exactly size bytes of stream, in chunks."""
    left = size
    while left > 0:
        chunk = stream.read(min(left, CHUNK))
        if not chunk:
            raise Unsafe("the archive ends inside a file")
        left -= len(chunk)
        yield chunk


def chunks_of_bytes(data):
    for i in range(0, len(data), CHUNK):
        yield data[i:i + CHUNK]


class BadGzip(Exception):
    pass


def inflate(data, count):
    """Yields the unpacked chunks of a gzip file (also with more than one
    member). Raises BadGzip when the data is broken or unpacks to more than
    GZ_OUT_MAX bytes. count(n) is called for each chunk."""
    total = 0
    rest = data
    try:
        while rest:
            d = zlib.decompressobj(16 + zlib.MAX_WBITS)
            while True:
                chunk = d.decompress(rest, CHUNK)
                total += len(chunk)
                count(len(chunk))
                if total > GZ_OUT_MAX:
                    raise BadGzip("too large")
                if chunk:
                    yield chunk
                rest = d.unconsumed_tail
                if d.eof:
                    break
                if not rest and not chunk:
                    raise BadGzip("cut")
            rest = d.unused_data
            if rest and not rest.strip(b"\x00"):
                break
    except zlib.error as err:
        raise BadGzip(str(err))


def gunzip_ok(data, count):
    """True when inflate(data) gives all its data without an error. A first
    pass, so that the unpacked data is not kept in memory."""
    try:
        for _ in inflate(data, count):
            pass
    except BadGzip:
        return False
    return True


def is_single_gz(name):
    low = name.lower()
    return low.endswith(b".gz") and not low.endswith(b".tar.gz")


def is_archive(name):
    return name.lower().endswith(ARCHIVE_SUFFIXES)


class Unpacker:
    def __init__(self, dest):
        self.dest = os.fsencode(dest)
        self.entries = 0
        self.processed = 0
        self.written = 0
        self.written_bytes = 0
        self.folders = 0
        self.links = 0
        self.special = 0
        self.renamed = 0
        self.binary = 0
        self.converted = 0
        self.large_split = 0
        self.pieces = 0
        self.gunzipped = 0
        self.large_binary = []
        self.large_binary_count = 0
        self.binary_parts = []
        self.binary_parts_count = 0
        self.archives = []
        self.archive_count = 0
        os.makedirs(self.dest, mode=0o700, exist_ok=False)

    def parts(self, name):
        """Returns the safe name parts (bytes) of an archive member name."""
        if isinstance(name, str):
            name = os.fsencode(name)
        if b"\x00" in name:
            raise Unsafe("a member name has a NUL byte")
        out = []
        for part in name.split(b"/"):
            if part in (b"", b"."):
                continue
            if part == b"..":
                raise Unsafe("the member name %r has '..'" % os.fsdecode(name))
            if len(part) > 220:
                raise Unsafe("a member name part is longer than 220 bytes")
            if part in RENAME:
                part += SUFFIX
                self.renamed += 1
            out.append(part)
        if len(b"/".join(out)) > 3800:
            raise Unsafe("a member name is longer than 3800 bytes")
        return out

    def count(self):
        self.entries += 1
        if self.entries > MAX_ENTRIES:
            raise Unsafe("the archive has more than %d members" % MAX_ENTRIES)

    def add_processed(self, n):
        """Counts bytes read from the archive and unpacked from .gz files."""
        self.processed += n
        if self.processed > MAX_BYTES:
            raise Unsafe("the archive unpacks to more than %d bytes" % MAX_BYTES)

    def folder(self, parts):
        path = self.dest
        for part in parts:
            path = os.path.join(path, part)
            if os.path.islink(path):
                raise Unsafe("internal error: a link in the unpack folder")
            if not os.path.isdir(path):
                if os.path.lexists(path):
                    raise Unsafe("a folder and a file have the same name: %r" % os.fsdecode(path))
                os.mkdir(path, 0o700)
                self.folders += 1
        return path

    def listed(self, items, entry):
        if len(items) < MAX_LISTED:
            items.append(entry)

    def write_file(self, parts, data, must_scan):
        """Writes one file. must_scan: list it as not scanned if the CLI
        will see it as binary (a piece, a '~gunzip' file, converted text)."""
        parent = self.folder(parts[:-1])
        target = os.path.join(parent, parts[-1])
        n = 1
        while os.path.lexists(target):
            n += 1
            target = os.path.join(parent, parts[-1] + b"~%d" % n)
        self.written_bytes += len(data)
        if self.written_bytes > MAX_BYTES:
            raise Unsafe("the archive unpacks to more than %d bytes" % MAX_BYTES)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(target, flags, 0o600)
        with os.fdopen(fd, "wb") as out:
            out.write(data)
        self.written += 1
        if looks_binary(bytes(data[:1024]), os.path.basename(target)):
            self.binary += 1
            if must_scan:
                self.binary_parts_count += 1
                self.listed(self.binary_parts, os.path.relpath(target, self.dest).decode("utf-8", "replace"))

    def emit(self, parts, chunks, derived=False):
        """Writes one file from its chunks. derived: the data is not a file
        of the package as it is (the output of a .gz)."""
        it = iter(chunks)
        head = bytearray()
        for chunk in it:
            head += chunk
            if len(head) >= 1024:
                break
        if looks_binary(bytes(head[:1024]), parts[-1]):
            self.emit_binary(parts, head, it, derived)
        else:
            self.emit_text(parts, head, it)

    def emit_binary(self, parts, buf, it, derived):
        while len(buf) <= MAX_SCAN_BYTES:
            chunk = next(it, None)
            if chunk is None:
                break
            buf += chunk
        if len(buf) <= MAX_SCAN_BYTES:
            self.write_file(parts, bytes(buf), derived)
            return
        size = len(buf) + sum(len(c) for c in it)
        self.large_binary_count += 1
        self.listed(self.large_binary, {"name": os.fsdecode(b"/".join(parts)), "size": size})

    def utf8_chunks(self, head, it, state):
        """Yields the text as UTF-8. Sets state["converted"] when the output
        is not the same as the input."""
        found = bom_codec(bytes(head[:1024]))
        if found:
            bom, encoding = found
            state["converted"] = True
            decoder = codecs.getincrementaldecoder(encoding)(errors="replace")
            first = bytes(head[len(bom):])
        else:
            decoder = codecs.getincrementaldecoder("utf-8")(errors=FALLBACK)
            first = bytes(head)
        hits = FALLBACK_HITS[0]
        text = decoder.decode(first)
        if text:
            yield text.encode("utf-8", "replace")
        for chunk in it:
            text = decoder.decode(chunk)
            if text:
                yield text.encode("utf-8", "replace")
        text = decoder.decode(b"", True)
        if text:
            yield text.encode("utf-8", "replace")
        if FALLBACK_HITS[0] != hits:
            state["converted"] = True

    def emit_text(self, parts, head, it):
        state = {"converted": False}
        out = self.utf8_chunks(head, it, state)
        buf = bytearray()
        for chunk in out:
            buf += chunk
            if len(buf) > MAX_SCAN_BYTES:
                break
        if len(buf) <= MAX_SCAN_BYTES:
            self.write_file(parts, bytes(buf), True)
            if state["converted"]:
                self.converted += 1
            return
        self.large_split += 1
        pending = buf
        done = False
        n = 0
        while True:
            while len(pending) <= PIECE_BYTES and not done:
                chunk = next(out, None)
                if chunk is None:
                    done = True
                else:
                    pending += chunk
            n += 1
            piece = parts[:-1] + [parts[-1] + b"~part-%03d" % n]
            self.pieces += 1
            if done and len(pending) <= PIECE_BYTES:
                self.write_file(piece, bytes(pending), True)
                break
            # The output is valid UTF-8: cut only between two characters.
            cut = utf8_start(pending, PIECE_BYTES)
            self.write_file(piece, bytes(pending[:cut]), True)
            del pending[:utf8_start(pending, cut - OVERLAP_BYTES)]
        if state["converted"]:
            self.converted += 1

    def regular(self, parts, size, stream):
        """Handles one regular file member. stream.read(n) gives its data."""
        if not parts:
            raise Unsafe("a file member has an empty name")
        name = parts[-1]
        if is_single_gz(name) and size <= GZ_IN_MAX:
            data = b"".join(chunks_of(stream, size))
            # The first pass counts the unpacked bytes; the second pass
            # unpacks the same bytes again, so it does not count them.
            if gunzip_ok(data, self.add_processed):
                self.gunzipped += 1
                self.emit(parts[:-1] + [name + b"~gunzip"], inflate(data, lambda n: None), derived=True)
                return
            self.archive_count += 1
            self.listed(self.archives, os.fsdecode(b"/".join(parts)))
            self.emit(parts, chunks_of_bytes(data))
            return
        if is_archive(name):
            self.archive_count += 1
            self.listed(self.archives, os.fsdecode(b"/".join(parts)))
        self.emit(parts, chunks_of(stream, size))

    def report(self):
        return {
            "entries": self.entries,
            "processed": self.processed,
            "files": self.written,
            "bytes": self.written_bytes,
            "folders": self.folders,
            "binary": self.binary,
            "converted": self.converted,
            "large_split": self.large_split,
            "pieces": self.pieces,
            "binary_parts_not_scanned": self.binary_parts_count,
            "binary_parts": self.binary_parts,
            "large_binary_not_scanned": self.large_binary_count,
            "large_binary": self.large_binary,
            "gunzipped": self.gunzipped,
            "archives_not_scanned": self.archive_count,
            "archives": self.archives,
            "links_not_written": self.links,
            "special_not_written": self.special,
            "renamed": self.renamed,
        }


class TailReader:
    """Reads from a stream, counts the bytes, and keeps the last ones."""

    def __init__(self, raw, count):
        self.raw = raw
        self.count = count
        self.total = 0
        self.ring = bytearray()

    def read(self, n=-1):
        data = self.raw.read(n)
        self.total += len(data)
        self.count(len(data))
        self.ring += data
        if len(self.ring) > RING_BYTES:
            del self.ring[:len(self.ring) - RING_BYTES]
        return data


def only_zeros_left(stream, already=b""):
    """True when `already` and the rest of the stream are only zero bytes."""
    if already.strip(b"\x00"):
        return False
    while True:
        chunk = stream.read(CHUNK)
        if not chunk:
            return True
        if chunk.strip(b"\x00"):
            return False


def unpack_tar(u, raw):
    stream = TailReader(raw, u.add_processed)
    try:
        archive = tarfile.open(fileobj=stream, mode="r|")
    except tarfile.TarError as err:
        raise Unsafe("not a tar stream: %s" % err)
    with archive:
        try:
            for member in archive:
                u.count()
                parts = u.parts(member.name)
                if member.isdir():
                    u.folder(parts)
                elif member.issparse():
                    # tarfile makes the zero bytes of the holes itself, so
                    # the byte limit on the stream does not stop a huge
                    # sparse file. dpkg-deb does not make sparse members.
                    raise Unsafe("the tar stream has a sparse member (%r); the action refuses sparse members"
                                 % member.name)
                elif member.isreg():
                    u.regular(parts, member.size, archive.extractfile(member))
                elif member.issym() or member.islnk():
                    u.links += 1
                else:
                    u.special += 1
        except tarfile.TarError as err:
            raise Unsafe("broken tar stream: %s" % err)
        # tarfile stops at the end mark, and also at a broken header after
        # the first member. Everything after that point must be zero bytes.
        read_ahead = stream.total - archive.offset
        if read_ahead < 0 or read_ahead > len(stream.ring):
            raise Unsafe("internal error: cannot check the end of the tar stream")
        seen = bytes(stream.ring[len(stream.ring) - read_ahead:]) if read_ahead else b""
        if not only_zeros_left(stream, seen):
            raise Unsafe("the tar stream has data after its end mark")


def read_exact(stream, n):
    buf = b""
    while len(buf) < n:
        chunk = stream.read(n - len(buf))
        if not chunk:
            raise Unsafe("the cpio stream ends too early")
        buf += chunk
    return buf


def unpack_cpio(u, raw):
    """Reads the cpio "newc" form (magic 070701 or 070702)."""
    stream = TailReader(raw, u.add_processed)
    while True:
        header = read_exact(stream, 110)
        magic = header[:6]
        if magic not in (b"070701", b"070702"):
            raise Unsafe("not a newc cpio stream (magic %r)" % magic)
        try:
            fields = [int(header[6 + 8 * i:14 + 8 * i], 16) for i in range(13)]
        except ValueError:
            raise Unsafe("a cpio header is broken")
        mode, filesize, namesize = fields[1], fields[6], fields[11]
        if namesize < 1 or namesize > 4096:
            raise Unsafe("a cpio name size is out of range")
        name = read_exact(stream, namesize)
        if name[-1:] != b"\x00":
            raise Unsafe("a cpio name has no end mark")
        name = name[:-1]
        read_exact(stream, (4 - (110 + namesize) % 4) % 4)
        if name == b"TRAILER!!!":
            if not only_zeros_left(stream):
                raise Unsafe("the cpio stream has data after its TRAILER!!! entry")
            return
        u.count()
        parts = u.parts(name)
        kind = mode & 0o170000
        if kind == 0o100000:
            u.regular(parts, filesize, stream)
        elif kind == 0o040000:
            u.folder(parts)
            for _ in chunks_of(stream, filesize):
                pass
        else:
            if kind == 0o120000:
                u.links += 1
            else:
                u.special += 1
            for _ in chunks_of(stream, filesize):
                pass
        read_exact(stream, (4 - filesize % 4) % 4)


DEB_MEMBER = re.compile(rb"\A(debian-binary|control\.tar.*|data\.tar.*|_gpg.*)\Z", re.S)


def deb_members(path, u):
    """Checks the ar member list of a .deb (raises Unsafe for a bad list),
    writes the _gpg* members with u, and returns the member names."""
    names = []
    signatures = []
    with open(path, "rb") as f:
        end = os.fstat(f.fileno()).st_size
        if f.read(8) != b"!<arch>\n":
            raise Unsafe("not an ar archive")
        while True:
            header = f.read(60)
            if not header:
                break
            if len(header) < 60 or header[58:60] != b"`\n":
                raise Unsafe("a broken ar member header")
            name = header[:16].rstrip(b" ")
            try:
                size = int(header[48:58].strip())
            except ValueError:
                raise Unsafe("a broken ar member size")
            if size < 0:
                raise Unsafe("a broken ar member size")
            if name.startswith(b"#1/"):
                try:
                    length = int(name[3:])
                except ValueError:
                    raise Unsafe("a broken BSD ar member name")
                if length < 0 or length > size:
                    raise Unsafe("a broken BSD ar member name")
                name = f.read(length).rstrip(b"\x00")
                size -= length
            elif name.endswith(b"/") and name != b"/":
                name = name[:-1]
            if f.tell() + size > end:
                raise Unsafe("an ar member is longer than the file")
            if name.startswith(b"_gpg"):
                signatures.append((name, f.tell(), size))
            f.seek(min(f.tell() + size + size % 2, end))
            names.append(name)
        bad = [n for n in names if not DEB_MEMBER.match(n)]
        if bad:
            raise Unsafe("the .deb has members that dpkg-deb does not unpack: %s. Only debian-binary, "
                         "control.tar*, data.tar* and _gpg* are allowed"
                         % ", ".join(repr(os.fsdecode(n)) for n in bad[:5]))
        for label, test in (("debian-binary", lambda n: n == b"debian-binary"),
                            ("control.tar*", lambda n: n.startswith(b"control.tar")),
                            ("data.tar*", lambda n: n.startswith(b"data.tar"))):
            count = sum(1 for n in names if test(n))
            if count != 1:
                raise Unsafe("the .deb has %d %s members, not 1" % (count, label))
        # dpkg-deb does not give the signatures to the scan: write them here.
        for name, offset, size in signatures:
            u.count()
            f.seek(offset)
            u.add_processed(size)
            u.regular(u.parts(name), size, f)
    return names


def unpack_text(u, raw, name):
    """Writes the whole stream as one text file <name>. It is always text
    (made UTF-8), also when one odd byte (for example 0xFF in a Summary)
    would make the binary test say binary."""
    stream = TailReader(raw, u.add_processed)
    u.count()
    u.emit_text(u.parts(name), bytearray(), iter(lambda: stream.read(CHUNK), b""))


def main(argv):
    if len(argv) == 4 and argv[1] in ("tar", "cpio", "rpm-header"):
        pass
    elif not (len(argv) == 5 and argv[1] == "deb-members"):
        print("usage: unpack.py tar|cpio|rpm-header <dest> <report> | deb-members <file> <dest> <report>",
              file=sys.stderr)
        return 2
    kind = argv[1]
    dest, report = argv[-2], argv[-1]
    try:
        u = Unpacker(dest)
        if kind == "tar":
            unpack_tar(u, sys.stdin.buffer)
        elif kind == "cpio":
            unpack_cpio(u, sys.stdin.buffer)
        elif kind == "rpm-header":
            unpack_text(u, sys.stdin.buffer, b"rpm-header.txt")
        else:
            print(" ".join(os.fsdecode(n) for n in deb_members(argv[2], u)))
    except (Unsafe, OSError) as err:
        print("unpack: %s" % err, file=sys.stderr)
        return 3
    with open(report, "w", encoding="utf-8") as out:
        json.dump(u.report(), out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
