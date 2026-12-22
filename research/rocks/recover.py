"""Check process recovery on fresh copies of the closed, unmodified probe DB."""
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile

snapshot, rocks, plans = map(Path, sys.argv[1:])
for acknowledged in (0, 1, 15, 31):
    with tempfile.TemporaryDirectory() as work:
        copy = Path(work, "copy")
        shutil.copytree(rocks, copy)
        command = ["sbcl", "--script", "research/rocks/recover.lisp", snapshot, copy,
                   plans / "original.json", plans / "absent.json", str(acknowledged)]
        writer = subprocess.run([*command, "write"], timeout=60, stdout=subprocess.PIPE)
        if writer.returncode != -signal.SIGKILL or writer.stdout.splitlines()[-1:] != [b"SYNC-COMPLETE"]:
            raise RuntimeError(f"Writer did not reach the crash boundary ({writer.returncode})")
        subprocess.run([*command, "verify"], timeout=60, check=True)
