#!/usr/bin/env python3
"""Compare two coppiz executables: what each command costs, and whether they agree.

Counts user instructions (perf), system calls and syncs (strace) and peak memory
(GNU time) per workload. None of them needs a quiet machine. Then lets each build
append to a journal the other one wrote and compares every answer, a damaged
journal's included. Exits nonzero when the builds disagree. Linux only. OLD must
be v0.8.0 or later; it writes the journals that both builds read.
"""

import argparse
import json
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile

GROUP = 512


def journal(directory):
    return ["--dir", str(directory), "--journal", "events"]


def frame(number, size):
    return struct.pack(">IQ", size, number) + b"x" * (size - 8)


def frames(count, size):
    return b"".join(frame(i, size) for i in range(count))


def groups(count, size):
    out = bytearray()
    for start in range(0, count, GROUP):
        part = range(start, min(start + GROUP, count))
        out += struct.pack(">II", 0xFFFFFFFE, len(part))
        for i in part:
            out += frame(i, size)
    return bytes(out)


READ = ["read", "--length-prefixed"]
BATCH = ["append-batch", "--payload-file", "-"]
# name: records and payload bytes already in the journal, command, stdin.
WORKLOADS = {
    "version": (None, ["--version"], b""),
    "init": (None, ["init"], b""),
    "append 1, empty": ((1, 64), ["append", "--payload", "hi"], b""),
    "append 1, 10k x 256 B": ((10_000, 256), ["append", "--payload", "hi"], b""),
    "append 200 x 256 B": ((1, 64), BATCH, frames(200, 256)),
    "group 10k x 256 B": ((1, 64), [*BATCH, "--group"], groups(10_000, 256)),
    "group 2k x 8 KiB": ((1, 64), [*BATCH, "--group"], groups(2_000, 8192)),
    "head, 10k x 256 B": ((10_000, 256), ["head"], b""),
    "read 1 of 10k x 256 B": ((10_000, 256), [*READ, "--limit", "1"], b""),
    "read 10k x 256 B": ((10_000, 256), READ, b""),
    "read 50k x 256 B": ((50_000, 256), READ, b""),
    "read 4k x 8 KiB": ((4_000, 8192), READ, b""),
}


class Bench:
    def __init__(self, work, old):
        self.work = work
        self.old = old
        self.out = work / "counts"

    def fixture(self, records, size):
        path = self.work / f"{records}x{size}"
        if not path.exists():
            made = pathlib.Path(tempfile.mkdtemp(dir=self.work))
            subprocess.run([self.old, "init", *journal(made)], check=True, stdout=subprocess.DEVNULL)
            subprocess.run(
                [self.old, "append-batch", *journal(made), "--payload-file", "-", "--group"],
                input=groups(records, size), check=True, stdout=subprocess.DEVNULL,
            )
            made.rename(path)
        return path

    def run(self, wrap, binary, name):
        """Runs one workload under a counting tool, on its own copy of the journal."""
        have, command, data = WORKLOADS[name]
        with tempfile.TemporaryDirectory(dir=self.work) as tmp, tempfile.TemporaryFile() as stdin:
            directory = pathlib.Path(tmp) / "data"
            if have:
                shutil.copytree(self.fixture(*have), directory)
            stdin.write(data)
            stdin.seek(0)
            args = [] if name == "version" else journal(directory)
            subprocess.run(
                [*wrap, "-o", self.out, binary, *command, *args],
                stdin=stdin, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
        return self.out.read_text().splitlines()

    def count(self, binary, name):
        rows = self.run(["perf", "stat", "-x,", "-e", "instructions:u"], binary, name)
        rows = [row.split(",") for row in rows if "instructions" in row]
        instructions = sum(int(row[0]) for row in rows if row[0].isdigit())
        rows = self.run(["strace", "-f", "-c", "-U", "calls,name"], binary, name)
        rows = [row.split() for row in rows]
        calls = {row[1]: int(row[0]) for row in rows if len(row) == 2 and row[0].isdigit()}
        peaks = [int(self.run(["time", "-f", "%M"], binary, name)[-1]) for _ in range(3)]
        return {
            "instructions": instructions,
            "calls": sum(n for call, n in calls.items() if call != "total"),
            "syncs": calls.get("fsync", 0) + calls.get("fdatasync", 0),
            "peak_kib": sorted(peaks)[1],
        }

    def agree(self, old, new):
        def answers(directory):
            commands = [[c, *journal(directory)] for c in ("head", "read")]
            commands += [["read", *journal(directory), "--length-prefixed"]]
            commands += [[c, "--dir", str(directory)] for c in ("status", "members", "doctor")]
            result = []
            for binary in (old, new):
                done = [subprocess.run([binary, *c], capture_output=True) for c in commands]
                result.append([(d.returncode, d.stdout, d.stderr) for d in done])
            if result[0] != result[1]:
                at = next(i for i, pair in enumerate(zip(*result)) if pair[0] != pair[1])
                raise SystemExit(f"DIFFERENT: {commands[at][0]} on {directory}")
            return result[0]

        for first, second in ((old, new), (new, old)):
            with tempfile.TemporaryDirectory(dir=self.work) as tmp:
                subprocess.run([first, "init", *journal(tmp)], check=True, stdout=subprocess.DEVNULL)
                for binary in (first, second, first):
                    subprocess.run(
                        [binary, "append-batch", *journal(tmp), "--payload-file", "-", "--group"],
                        input=groups(700, 3000), check=True, stdout=subprocess.DEVNULL,
                    )
                    subprocess.run(
                        [binary, "append", *journal(tmp), "--payload", "one"],
                        check=True, stdout=subprocess.DEVNULL,
                    )
                if any(code != 0 for code, _, _ in answers(tmp)):
                    raise SystemExit("an intact journal was refused")
                segment = max(pathlib.Path(tmp).rglob("seg-*"), key=lambda p: p.stat().st_size)
                with segment.open("r+b") as file:
                    file.seek(15_000)
                    file.write(b"XYZ")
                if answers(tmp)[0][0] == 0:
                    raise SystemExit("a damaged journal was accepted")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("old", type=pathlib.Path)
    parser.add_argument("new", type=pathlib.Path)
    parser.add_argument("--only", default="", help="workloads whose name contains this")
    parser.add_argument("--work", type=pathlib.Path, help="keep the journals here between runs")
    parser.add_argument("--json", type=pathlib.Path, help="also write the counts to this file")
    args = parser.parse_args()
    old, new = (str(p.resolve(strict=True)) for p in (args.old, args.new))
    with tempfile.TemporaryDirectory(prefix="compare-builds-") as tmp:
        work = args.work or pathlib.Path(tmp)
        work.mkdir(parents=True, exist_ok=True)
        bench = Bench(work.resolve(), old)
        results = {}
        columns = (("instructions", 1e6, "M instr"), ("calls", 1, "calls"), ("syncs", 1, "syncs"),
                   ("peak_kib", 1024, "peak MiB"))
        print(f"{'workload':24}" + "".join(f"{label:>22}" for _, _, label in columns))
        for name in (n for n in WORKLOADS if args.only in n):
            results[name] = a, b = [bench.count(binary, name) for binary in (old, new)]
            cells = []
            for key, unit, _ in columns:
                digits = 0 if unit == 1 else 1
                cells.append(f"{a[key] / unit:,.{digits}f} -> {b[key] / unit:,.{digits}f}")
            print(f"{name:24}" + "".join(f"{cell:>22}" for cell in cells), flush=True)
        if args.json:
            args.json.write_text(json.dumps(results, indent=1) + "\n")
        bench.agree(old, new)
    print("agree: each build reads and extends the other's journal, and both refuse the damaged one alike")


if __name__ == "__main__":
    sys.exit(main())
