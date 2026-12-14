"""Unpacks one archive stream from stdin into a folder for the secret scan.

Usage: python3 -I unpack.py tar|cpio <dest> <report>

  tar   a plain (not compressed) tar stream, from dpkg-deb --ctrl-tarfile or
        dpkg-deb --fsys-tarfile
  cpio  a "newc" cpio stream, from rpm2cpio

Only for the scan. The rules make the result safe to scan and complete:
  - Only regular files and folders are written. Symbolic links, hard links,
    devices and FIFOs are not written: a link could point at a file of the
    runner (and the scanner sends file content to Cycode), and a FIFO could
    stop the scan. The data of a hard link is in its first copy.
  - A name with '..' stops the unpack (exit 3): a real package has no such
    name. A leading '/' or './' is removed.
  - Files are made new (O_EXCL, O_NOFOLLOW), mode 0600, folders 0700.
  - A name part that the scanner reads as an ignore rule, or that it never
    scans (.gitignore, .cycodeignore, .git, .cycode), gets the suffix
    '~package-publish'. Then the package cannot hide its own files from the
    scan, and the scanner still reads these files.
  - Files over 5,000,000 bytes are not written: the Cycode CLI skips them.
    The report lists them.

Writes a JSON report to <report>: counts and the names that were not
scanned. Exit 0 on success, 3 for an unsafe or broken archive, 2 for usage.
"""

import json
import os
import sys
import tarfile

MAX_SCAN_BYTES = 5_000_000
MAX_ENTRIES = 500_000
MAX_LISTED = 200
RENAME = {b".gitignore", b".cycodeignore", b".git", b".cycode"}
SUFFIX = b"~package-publish"


class Unsafe(Exception):
    pass


class Unpacker:
    def __init__(self, dest):
        self.dest = os.fsencode(dest)
        self.entries = 0
        self.written = 0
        self.written_bytes = 0
        self.folders = 0
        self.links = 0
        self.special = 0
        self.renamed = 0
        self.large = []
        self.large_count = 0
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
            if len(part) > 240:
                raise Unsafe("a member name part is longer than 240 bytes")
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

    def folder(self, parts):
        path = self.dest
        for part in parts:
            path = os.path.join(path, part)
            if os.path.islink(path):
                raise Unsafe("internal error: a link in the unpack folder")
            if not os.path.isdir(path):
                if os.path.lexists(path):
                    # A file has this name already: keep both.
                    raise Unsafe("a folder and a file have the same name: %r" % os.fsdecode(path))
                os.mkdir(path, 0o700)
                self.folders += 1
        return path

    def regular(self, parts, size, stream):
        """Writes one regular file. stream.read(n) gives its data."""
        if not parts:
            raise Unsafe("a file member has an empty name")
        if size > MAX_SCAN_BYTES:
            self.large_count += 1
            if len(self.large) < MAX_LISTED:
                self.large.append({"name": os.fsdecode(b"/".join(parts)), "size": size})
            self.skip(size, stream)
            return
        parent = self.folder(parts[:-1])
        target = os.path.join(parent, parts[-1])
        n = 1
        while os.path.lexists(target):
            n += 1
            target = os.path.join(parent, parts[-1] + b"~%d" % n)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(target, flags, 0o600)
        with os.fdopen(fd, "wb") as out:
            left = size
            while left > 0:
                chunk = stream.read(min(left, 1 << 20))
                if not chunk:
                    raise Unsafe("the archive ends inside a file")
                out.write(chunk)
                left -= len(chunk)
        self.written += 1
        self.written_bytes += size

    @staticmethod
    def skip(size, stream):
        left = size
        while left > 0:
            chunk = stream.read(min(left, 1 << 20))
            if not chunk:
                raise Unsafe("the archive ends inside a file")
            left -= len(chunk)

    def report(self):
        return {
            "entries": self.entries,
            "files": self.written,
            "bytes": self.written_bytes,
            "folders": self.folders,
            "links_not_written": self.links,
            "special_not_written": self.special,
            "renamed": self.renamed,
            "large_not_scanned": self.large_count,
            "large": self.large,
        }


def unpack_tar(u, stream):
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
                elif member.isreg():
                    data = archive.extractfile(member)
                    u.regular(parts, member.size, data)
                elif member.issym() or member.islnk():
                    u.links += 1
                else:
                    u.special += 1
        except tarfile.TarError as err:
            raise Unsafe("broken tar stream: %s" % err)


def read_exact(stream, n):
    buf = b""
    while len(buf) < n:
        chunk = stream.read(n - len(buf))
        if not chunk:
            raise Unsafe("the cpio stream ends too early")
        buf += chunk
    return buf


def unpack_cpio(u, stream):
    """Reads the cpio "newc" form (magic 070701 or 070702)."""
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
            return
        u.count()
        parts = u.parts(name)
        kind = mode & 0o170000
        if kind == 0o100000:
            u.regular(parts, filesize, stream)
        elif kind == 0o040000:
            u.folder(parts)
            u.skip(filesize, stream)
        else:
            if kind == 0o120000:
                u.links += 1
            else:
                u.special += 1
            u.skip(filesize, stream)
        read_exact(stream, (4 - filesize % 4) % 4)


def main(argv):
    if len(argv) != 4 or argv[1] not in ("tar", "cpio"):
        print("usage: unpack.py tar|cpio <dest> <report>", file=sys.stderr)
        return 2
    kind, dest, report = argv[1], argv[2], argv[3]
    try:
        u = Unpacker(dest)
        if kind == "tar":
            unpack_tar(u, sys.stdin.buffer)
        else:
            unpack_cpio(u, sys.stdin.buffer)
    except (Unsafe, OSError) as err:
        print("unpack: %s" % err, file=sys.stderr)
        return 3
    with open(report, "w", encoding="utf-8") as out:
        json.dump(u.report(), out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
