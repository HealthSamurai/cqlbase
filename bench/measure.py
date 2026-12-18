"""Measure one local command under a delegated Linux cgroup v2 memory limit."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import signal
import statistics
import subprocess
import sys
import time


def size(path):
    if path is None or not path.exists():
        return None
    if path.is_file():
        return path.stat().st_size
    return sum(f.stat().st_size for f in path.rglob("*") if f.is_file())


def sample(args, group, name):
    """Start with fresh counters. Only the child and its descendants enter the group."""
    group.mkdir()
    try:
        limit = args.memory_mib * 1024**2
        (group / "memory.max").write_text(str(limit))
        (group / "memory.swap.max").write_text("0")
        if int((group / "memory.max").read_text()) != limit or int((group / "memory.swap.max").read_text()):
            raise RuntimeError("The kernel did not apply the requested RAM and swap limits")

        def enter():
            (group / "cgroup.procs").write_text("0")

        def timeout(*_):
            nonlocal expired
            expired = True
            (group / "cgroup.kill").write_text("1")

        expired = False
        with (args.out / (name + ".out")).open("wb") as out, (args.out / (name + ".err")).open("wb") as err:
            start = time.monotonic_ns()
            proc = subprocess.Popen(args.command, stdout=out, stderr=err, preexec_fn=enter)
            signal.signal(signal.SIGALRM, timeout)
            signal.setitimer(signal.ITIMER_REAL, args.timeout)
            try:
                _, status, usage = os.wait4(proc.pid, 0)
                proc.returncode = os.waitstatus_to_exitcode(status)
            finally:
                signal.setitimer(signal.ITIMER_REAL, 0)
            elapsed = time.monotonic_ns() - start
        events = dict(line.split() for line in (group / "memory.events").read_text().splitlines())
        outcome = "ok" if proc.returncode == 0 else "error"
        if expired:
            outcome = "timeout"
        if int(events["oom_kill"]):
            outcome = "oom"
        return dict(sample=name, outcome=outcome, exit_code=proc.returncode,
                    wall_ns=elapsed, max_rss_kib=usage.ru_maxrss,
                    cgroup_peak_bytes=int((group / "memory.peak").read_text()),
                    database_bytes=size(args.database), index_bytes=size(args.index))
    finally:
        (group / "cgroup.kill").write_text("1")
        group.rmdir()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--input", type=Path, required=True, help="Patient, Observation and optional Condition NDJSON")
    parser.add_argument("--build", required=True)
    parser.add_argument("--stage", choices=["import", "translate", "first", "changed", "repeat", "total", "resident"], required=True)
    parser.add_argument("--mode", choices=["load", "sql", "elm", "ids", "count", "patient"], required=True)
    parser.add_argument("--query", required=True, help="query parameters or 'none' for imports")
    parser.add_argument("--threads", type=int, required=True)
    parser.add_argument("--memory-mib", type=int, required=True)
    parser.add_argument("--timeout", type=float, default=120)
    parser.add_argument("--database", type=Path)
    parser.add_argument("--index", type=Path)
    parser.add_argument("--file-cache", default="uncontrolled")
    parser.add_argument("--result-cache", default="unknown")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command[:1] == ["--"]:
        args.command = args.command[1:]
    if not args.command or min(args.timeout, args.memory_mib, args.threads) <= 0:
        parser.error("Provide a command and positive timeout, memory and thread limits")
    inputs = [args.input / name for name in ("Patient.ndjson", "Observation.ndjson")]
    if (args.input / "Condition.ndjson").exists():
        inputs.append(args.input / "Condition.ndjson")
    if not all(path.is_file() for path in inputs):
        parser.error("Input must contain Patient.ndjson and Observation.ndjson")
    current = Path("/sys/fs/cgroup") / Path("/proc/self/cgroup").read_text().strip().split("::")[1].lstrip("/")
    if current.name != "runner" or not os.access(current.parent / "cgroup.subtree_control", os.W_OK):
        parser.error("Run inside a delegated service with DelegateSubgroup=runner (see bench/README.md)")
    (current.parent / "cgroup.subtree_control").write_text("+memory")
    group = current.parent / f"sample-{os.getpid()}"
    args.out.mkdir(parents=True)
    info = dict(vars(args), platform=platform.platform(), host=os.uname().nodename,
                cpu_ids=sorted(os.sched_getaffinity(0)),
                host_ram_bytes=os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE"),
                parent_limit=(current.parent / "memory.max").read_text().strip(),
                input_bytes=sum(path.stat().st_size for path in inputs))
    (args.out / "run.json").write_text(json.dumps(info, default=str, indent=2) + "\n")

    names = ["run-1"]
    if args.stage == "repeat":
        names = ["warmup-1", "warmup-2"] + [f"run-{n}" for n in range(1, 8)]
    measured = []
    with (args.out / "samples.jsonl").open("w") as log:
        for name in names:
            row = sample(args, group, name)
            print(json.dumps(row), file=log, flush=True)
            if row["outcome"] != "ok":
                print(json.dumps(row), file=sys.stderr)
                break
            if name.startswith("run-"):
                measured.append(row)

    # Hash after the samples so the driver does not warm input pages before the first run.
    info["input_sha256"] = {}
    for path in inputs:
        with path.open("rb") as f:
            info["input_sha256"][path.name] = hashlib.file_digest(f, "sha256").hexdigest()
    (args.out / "run.json").write_text(json.dumps(info, default=str, indent=2) + "\n")
    if row["outcome"] != "ok":
        return 1
    summary = {}
    for field in ("wall_ns", "cgroup_peak_bytes", "max_rss_kib"):
        values = [item[field] for item in measured]
        summary[field] = dict(median=statistics.median(values), minimum=min(values), maximum=max(values))
    (args.out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(json.dumps(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
