"""Reads the output of 'cycode -o json scan ...' and decides: clean, found or error.

Usage: python3 -I scan-result.py <stdout file> <exit code> <scan root>

Prints one JSON object:
  {"status": "clean" | "found" | "error",
   "messages": [...], "findings": [...], "scan_ids": [...], "report_urls": [...]}

The Cycode CLI exits 0 also for some errors (sign-in refused, time-out,
network or upload error): it marks them "soft fail". So the exit code alone
cannot show that a scan ran. "clean" needs all of these:
  - exit code 0;
  - a scan result object (keys scan_ids, detections, errors);
  - no error object, and an empty "errors" list in every result;
  - no detection;
  - at least one scan ID.
Anything else is "found" (detections) or "error". A detection that is not
a JSON object, or scan_ids that is not a list of non-empty strings (also
after control characters and '::' are removed), is an error, not ignored.
A finding never carries the secret value: only the package, the file in
the package, the line and the type.
"""

import json
import os
import sys


def documents(text):
    """Every JSON object that starts at the start of a line."""
    decoder = json.JSONDecoder()
    found = []
    pos = 0
    while pos < len(text):
        start = text.find("{", pos)
        if start < 0:
            break
        line_start = text.rfind("\n", 0, start) + 1
        if text[line_start:start].strip():
            pos = start + 1
            continue
        try:
            obj, end = decoder.raw_decode(text, start)
        except ValueError:
            pos = start + 1
            continue
        if isinstance(obj, dict):
            found.append(obj)
        pos = end
    return found


def clean(value, limit=300):
    s = "" if value is None else str(value)
    s = "".join(ch for ch in s if ch >= " " and ch != "\x7f")
    return s.replace("::", "")[:limit]


def finding(detection, scan_root):
    details = detection.get("detection_details") or {}
    if not isinstance(details, dict):
        details = {}
    folder = str(details.get("file_path") or "")
    name = str(details.get("file_name") or "")
    path = folder if (not name or folder.endswith(name)) else os.path.join(folder, name)
    for root in (scan_root, os.path.realpath(scan_root)):
        root = root.rstrip("/") + "/"
        if path.startswith(root):
            path = path[len(root):]
            break
    path = path.lstrip("/")
    package, _, inner = path.partition("/")
    # "<id>-<name>" is the folder of one package; see unpack.sh.
    if len(package) > 4 and package[:3].isdigit() and package[3] == "-":
        package = package[4:]
    else:
        package, inner = "", path
    line = details.get("line_in_file", details.get("line"))
    return {
        "package": clean(package, 200),
        "file": clean(inner, 400),
        "line": line if isinstance(line, int) else None,
        "type": clean(detection.get("type") or detection.get("detection_type_id"), 100),
        "message": clean(detection.get("message"), 200),
    }


def main(argv):
    if len(argv) != 4:
        print("usage: scan-result.py <stdout file> <exit code> <scan root>", file=sys.stderr)
        return 2
    out_file, rc_text, scan_root = argv[1], argv[2], argv[3]
    try:
        rc = int(rc_text)
    except ValueError:
        rc = -1
    try:
        with open(out_file, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except OSError:
        text = ""

    docs = documents(text)
    errors = [d for d in docs if "error" in d]
    results = [d for d in docs if {"scan_ids", "detections", "errors"} <= d.keys()]
    messages = []
    for d in errors:
        messages.append("%s: %s" % (clean(d.get("error"), 60), clean(d.get("message"))))
    for r in results:
        errs = r.get("errors")
        if not isinstance(errs, list):
            messages.append("the scan result has no valid errors list")
            continue
        for e in errs:
            if isinstance(e, dict):
                messages.append("%s: %s" % (clean(e.get("code"), 60), clean(e.get("message"))))
            else:
                messages.append(clean(e))

    detections = []
    scan_ids = []
    report_urls = []
    for r in results:
        dets = r.get("detections")
        if isinstance(dets, list):
            for d in dets:
                if isinstance(d, dict):
                    detections.append(d)
                else:
                    messages.append("the scan result has a detection that is not an object")
        else:
            messages.append("the scan result has no valid detections list")
        ids = r.get("scan_ids")
        # Check the IDs after clean(): an ID that is only control
        # characters or '::' becomes empty and proves no scan.
        cleaned = None
        if isinstance(ids, list) and all(isinstance(i, str) for i in ids):
            cleaned = [clean(i, 80) for i in ids]
        if cleaned is not None and all(cleaned):
            scan_ids.extend(cleaned)
        else:
            messages.append("the scan result has no valid scan_ids list (a list of non-empty strings)")
        urls = r.get("report_urls")
        if isinstance(urls, list):
            report_urls.extend(clean(u, 400) for u in urls if isinstance(u, str) and u)

    findings = [finding(d, scan_root) for d in detections]
    if findings:
        status = "found"
    elif messages:
        status = "error"
    elif not results:
        status = "error"
        messages.append("the Cycode CLI gave no scan result (exit code %s)" % rc_text)
    elif rc != 0:
        status = "error"
        messages.append("the Cycode CLI ended with exit code %s and no finding" % rc_text)
    elif not scan_ids:
        status = "error"
        messages.append("the Cycode CLI reported no scan ID, so it is not proven that a scan ran")
    else:
        status = "clean"

    json.dump(
        {
            "status": status,
            "messages": messages,
            "findings": findings,
            "scan_ids": scan_ids,
            "report_urls": report_urls,
        },
        sys.stdout,
    )
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
