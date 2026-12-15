#!/usr/bin/env python3
"""Remove Debian packages from an image that has neither a shell nor dpkg.

The hardened runtime base ships pip, setuptools and wheel for the system
Python. The app runs from its own virtualenv and needs none of them, yet
scanners report what they carry: pip vendors `pkg_resources` from setuptools
70.3.0 and declares it in `pip/_vendor/bom.cdx.json`, so Docker Scout lists
setuptools CVEs against the image. The Dockerfile runs this script with the
image's own Python, bind-mounted from the build context so it leaves no trace:

    python3 remove_debian_packages.py python3-pip python3-setuptools ...

Each package goes the way `dpkg --remove` would take it: the files its
`/var/lib/dpkg/info/<package>.list` names, the directories that leaves empty,
then its dpkg records, so the image's package list matches its files.
A directory no other package lists goes whole: the base's lists cut names at
the first space (`Lorem ipsum.txt` is listed as `Lorem`), so such files are
found only through the directory that holds them.
A package without a list is an error: the base changed, and the Dockerfile
should be looked at again. Standard library only.
"""

import argparse
import contextlib
import shutil
import sys
from pathlib import Path


def remove_package(root: Path, package: str) -> int:
    """Remove one package's files and dpkg records; return the files removed."""
    info = root / "var/lib/dpkg/info"
    listing = info / f"{package}.list"
    if not listing.is_file():
        msg = f"{package}: {listing} not found"
        raise FileNotFoundError(msg)
    lines = {line.rstrip("/") for line in listing.read_text().splitlines() if line.strip("/")}
    shared = {
        line.rstrip("/")
        for other in info.glob("*.list")
        if other != listing
        for line in other.read_text().splitlines()
    }
    removed = 0
    for line in lines:
        path = root / line.lstrip("/")
        if path.is_symlink() or (path.exists() and not path.is_dir()):
            path.unlink()
            removed += 1
    # Deepest first, so a parent is empty once its children are gone. Bytecode
    # caches are not in the lists; they go with the directory that held them.
    for line in sorted(lines, reverse=True):
        path = root / line.lstrip("/")
        if not path.is_dir() or path.is_symlink():
            continue
        if line not in shared:
            shutil.rmtree(path)
            continue
        shutil.rmtree(path / "__pycache__", ignore_errors=True)
        with contextlib.suppress(OSError):  # still holds another package's files
            path.rmdir()
    for record in info.glob(f"{package}.*"):
        record.unlink()
    (root / "var/lib/dpkg/status.d" / package).unlink(missing_ok=True)
    return removed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("packages", nargs="+", help="Debian package names")
    parser.add_argument("--root", type=Path, default=Path("/"), help="filesystem root (default /)")
    args = parser.parse_args(argv)
    for package in args.packages:
        try:
            removed = remove_package(args.root, package)
        except FileNotFoundError as exc:
            print(exc, file=sys.stderr)
            return 1
        print(f"{package}: removed {removed} files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
