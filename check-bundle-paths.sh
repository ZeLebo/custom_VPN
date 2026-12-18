#!/bin/sh
set -eu
exec python3 -I - "$1" <<'PY'
import getpass
import os
from pathlib import Path
import re
import subprocess
import sys


def check(data):
    # A string may begin at any byte offset in a compiled resource.
    folded = data.lower()
    for encoding in ("utf-8", "utf-16le", "utf-16be"):
        prefix = "/users/".encode(encoding)
        if prefix in folded:
            for match in re.finditer(prefix, folded):
                tail = data[match.end():match.end() + 1024].decode(encoding, "replace")
                # Zapret contains a literal /Users/*/ glob and a bare /Users/ prefix.
                if re.match(r"[\w.%+-][^/*\x00-\x1f]*/", tail):
                    sys.exit("Local user path in application bundle.")
        marker = login.encode(encoding).lower()
        if marker in folded:
            for match in re.finditer(re.escape(marker), folded):
                start = match.start()
                before = data[max(0, start - 48):start].decode(encoding, "replace")
                after = data[match.end():match.end() + 4].decode(encoding, "replace")
                # Short logins often coincide with common words in bundled libraries.
                if len(login) < 10 and (before or after) and not re.search(
                    r"\b(user(name)?|login|owner|author)\s*[:=]\s*$", before, re.I
                ):
                    continue
                if not re.search(r"\w$", before) and not re.match(r"\w", after):
                    sys.exit("Local account name in application bundle.")


def scan(folder):
    with os.scandir(folder) as entries:
        for entry in entries:
            check(os.fsencode(entry.name))
            if entry.is_symlink():
                check(os.fsencode(os.readlink(entry.path)))
            elif entry.is_dir():
                scan(entry.path)
            elif entry.is_file():
                check(Path(entry.path).read_bytes())
            else:
                raise OSError


try:
    login = getpass.getuser()
    app = Path(sys.argv[1]).absolute()
    if not (app / "Contents/MacOS").is_dir() or not login:
        raise OSError
    attributes = subprocess.run(["/usr/bin/xattr", "-rs", app], capture_output=True, check=True)
    if b"com.apple.metadata:kMDItemWhereFroms" in attributes.stdout:
        sys.exit("Download source metadata in application bundle.")
    scan(app)
except (OSError, KeyError, subprocess.CalledProcessError):
    sys.exit("Cannot verify application bundle.")
PY
