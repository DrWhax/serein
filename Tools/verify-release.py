#!/usr/bin/env python3
"""Replay a trusted Serein ARM64 proof archive without a source checkout."""
import argparse
import hashlib
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile


def unpack(data, expected, dest):
    if hashlib.sha256(data).hexdigest() != expected.lower():
        raise ValueError("archive SHA-256 mismatch")
    with zipfile.ZipFile(io.BytesIO(data)) as bundle:
        for item in bundle.infolist():
            path = Path(item.filename)
            if (not path.parts or path.is_absolute() or ".." in path.parts
                    or item.is_dir() or path.as_posix() != item.filename):
                raise ValueError("unexpected archive path")
            target = dest/path
            target.parent.mkdir(parents=True,exist_ok=True)
            # Write regular files only. Reject repeated names and aliases.
            with target.open("xb") as output:
                output.write(bundle.read(item))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive",type=Path)
    parser.add_argument("app",type=Path,help="Serein.app or the extracted Serein executable")
    parser.add_argument("--sha256",required=True,help="archive digest obtained from a trusted publisher")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="serein-verify-") as tmp:
        dest = Path(tmp)
        unpack(args.archive.read_bytes(),args.sha256,dest)
        subprocess.run([sys.executable,"-I",dest/"Tools/arm64-bundle.py","replay",args.app.resolve(strict=True)],
                       cwd=dest,check=True)


if __name__ == "__main__":
    main()
