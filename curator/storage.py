#!/usr/bin/env python3
"""Storage breakdown for the Flows console (plan: gmail-flows-v4 S8).

Walks the gmail-workflows data dir and writes console/storage.json, the
app-facing snapshot the Flows tab's Storage section reads:

  console/storage.json
      {"generated": ..., "root": <data dir>, "total_bytes": N,
       "entries": [{"name": "state", "bytes": N, "files": 3, "is_dir": true},
                    ...],                # one per direct child, biggest first
       "fs": {"total_bytes":, "used_bytes":, "free_bytes":, "path":}}

Numbers are plain os.scandir walks / os.statvfs, so they match `du` and `df`
on the same tree (the tests cross-check both). The snapshot is refreshed by
console.snapshot() on every engine cycle; nothing here ever deletes data.

Usage:
  storage.py show [--json] [--root DIR]
"""
import argparse
import json
import os
import sys
import tempfile

import paths
import runlog


def tree_size(path):
    """Recursive (bytes, files) under path. Symlinks not followed."""
    total = 0
    files = 0
    try:
        for entry in os.scandir(path):
            try:
                if entry.is_symlink():
                    files += 1
                    continue
                if entry.is_dir(follow_symlinks=False):
                    b, n = tree_size(entry.path)
                    total += b
                    files += n
                elif entry.is_file(follow_symlinks=False):
                    total += entry.stat(follow_symlinks=False).st_size
                    files += 1
            except OSError:
                continue  # a vanished entry must not kill the scan
    except OSError:
        pass
    return total, files


def scan(root):
    """One entry per direct child of root, plus the total. Biggest first."""
    entries = []
    total = 0
    try:
        names = sorted(os.listdir(root))
    except OSError:
        names = []
    for name in names:
        path = os.path.join(root, name)
        if os.path.isdir(path) and not os.path.islink(path):
            b, n = tree_size(path)
            entries.append({"name": name, "bytes": b, "files": n,
                            "is_dir": True})
        else:
            try:
                b = os.path.getsize(path)
            except OSError:
                b = 0
            entries.append({"name": name, "bytes": b, "files": 1,
                            "is_dir": False})
        total += entries[-1]["bytes"]
    entries.sort(key=lambda e: (-e["bytes"], e["name"]))
    return entries, total


def filesystem(path):
    """df-style totals for the filesystem holding path (os.statvfs)."""
    st = os.statvfs(path)
    frsize = st.f_frsize or st.f_bsize
    total = st.f_blocks * frsize
    free = st.f_bavail * frsize          # available to this user
    used = total - st.f_bfree * frsize
    return {"path": path, "total_bytes": total, "used_bytes": used,
            "free_bytes": free}


def snapshot(root=None, out_path=None):
    """Build (and write, unless out_path is None) the storage snapshot."""
    root = os.path.realpath(root or paths.data_dir())
    entries, total = scan(root)
    doc = {
        "generated": runlog.now(),
        "root": root,
        "total_bytes": total,
        "entries": entries,
        "fs": filesystem(root),
    }
    if out_path is not None:
        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(out_path),
                                   suffix=".tmp")
        with os.fdopen(fd, "w") as f:
            json.dump(doc, f, indent=1)
        os.replace(tmp, out_path)
    return doc


def main():
    ap = argparse.ArgumentParser(description="data-dir storage breakdown")
    ap.add_argument("--root", default=None)
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    doc = snapshot(root=a.root, out_path=None)
    if a.json:
        print(json.dumps(doc, indent=1))
        return 0
    print("root %s: %d bytes" % (doc["root"], doc["total_bytes"]))
    for e in doc["entries"]:
        print("  %-14s %10d B  %4d file(s) %s"
              % (e["name"], e["bytes"], e["files"],
                 "(dir)" if e["is_dir"] else ""))
    fs = doc["fs"]
    print("fs %s: %d used / %d free of %d"
          % (fs["path"], fs["used_bytes"], fs["free_bytes"],
             fs["total_bytes"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
