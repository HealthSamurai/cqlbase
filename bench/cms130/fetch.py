"""Download the pinned CMS130 sources and verify every file against sources.sha256."""
import argparse
import hashlib
import sys
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
LOCK = HERE / "sources.sha256"
# The first path component in sources.sha256 selects the repository.
BASES = {
    "cqframework": "https://raw.githubusercontent.com/cqframework/dqm-content-qicore-2025/"
                   "c0d733412bcc868feaba91d0f87b2e6e607e57a7/",
    "aidbox": "https://raw.githubusercontent.com/Aidbox/examples/"
              "24bb4bb16de75d3c4ad9d88c8c360dfa6ace785d/aidbox-custom-operations/measure-evaluate/",
}


def entries():
    for line in LOCK.read_text().splitlines():
        checksum, path = line.split("  ", 1)
        yield checksum, path


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def fetch(entry, dest):
    checksum, path = entry
    target = dest / path
    if target.is_file() and sha256(target.read_bytes()) == checksum:
        return 0
    repo, remote = path.split("/", 1)
    with urllib.request.urlopen(BASES[repo] + urllib.parse.quote(remote), timeout=60) as response:
        data = response.read()
    if sha256(data) != checksum:
        raise ValueError(f"{path}: checksum mismatch")
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(data)
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dest", type=Path, default=HERE / "work/source")
    args = parser.parse_args()
    wanted = list(entries())
    with ThreadPoolExecutor(12) as pool:
        downloaded = sum(pool.map(lambda entry: fetch(entry, args.dest), wanted))
    # A stray file could silently change translation or the clinical input.
    present = {str(p.relative_to(args.dest)) for p in args.dest.rglob("*") if p.is_file()}
    extra = present - {path for _, path in wanted}
    if extra:
        sys.exit(f"Files not listed in sources.sha256: {sorted(extra)[:5]}")
    print(f"{len(wanted)} pinned files verified, {downloaded} downloaded")


if __name__ == "__main__":
    main()
