#!/usr/bin/env python3
"""Verify measured benchmark work and isolation from caller-owned files."""
import pathlib
import subprocess
import tempfile
import re
binary = pathlib.Path("build/caisson").resolve()
with tempfile.TemporaryDirectory(prefix="caisson-bench-acceptance-") as directory:
    root = pathlib.Path(directory)
    prior = root / "bench_bitcask_tmp"
    prior.mkdir()
    sentinel = prior / "000000.data"
    sentinel.write_bytes(b"caller-owned invalid WAL; do not touch")
    initial = sentinel.read_bytes()
    for iteration in range(2):
        run = subprocess.run([str(binary), "bench"], cwd=directory, text=True,
                             capture_output=True, timeout=60)
        print(run.stdout)
        assert run.returncode == 0, run.stderr
        count = re.findall(r"(?m)^Verified 2-shard repairs: (\d+) / (\d+)\s*$", run.stdout)
        assert count == [("40", "40")], ("incomplete genuine repair campaign", count)
        prepared = re.findall(r"(?m)^Verified matched short-stripe repairs: (\d+) on-demand / (\d+) prepared\s*$", run.stdout)
        assert prepared == [("256", "256")], ("unverified prepared repair campaign", prepared)
        resolution = re.findall(r"(?m)^Monotonic timer resolution \(ns\): (\d+)\s*$", run.stdout)
        assert len(resolution) == 1 and 0 < int(resolution[0]) < 1_000_000, resolution
        durations = re.findall(r"(?m)^Matched repair timings \(ns\): (\d+) setup / (\d+) on-demand / (\d+) prepared\s*$", run.stdout)
        assert len(durations) == 1 and all(int(value) > 0 for value in durations[0])
        storage = re.findall(r"(?m)^Verified Bitcask records: (\d+) writes / (\d+) reads / (\d+) bytes\s*$", run.stdout)
        assert storage == [("1000", "1000", "4096000")], ("unverified storage campaign", storage)
        assert sentinel.read_bytes() == initial
        assert sorted(x.name for x in root.iterdir()) == ["bench_bitcask_tmp"], "temporary benchmark data leaked"
        assert sorted(x.name for x in prior.iterdir()) == ["000000.data"]
    print("Two isolated actual runs: 40 repairs each plus 1000 writes, 1000 verified reads and 4096000 bytes each.")
