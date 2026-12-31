#!/usr/bin/env python3
"""Verify the actual benchmark performs every claimed erasure repair."""
import pathlib
import subprocess
import tempfile
import re
binary = pathlib.Path("build/caisson").resolve()
with tempfile.TemporaryDirectory(prefix="caisson-bench-acceptance-") as directory:
    run = subprocess.run([str(binary), "bench"], cwd=directory, text=True,
                         capture_output=True, timeout=60)
    print(run.stdout)
    assert run.returncode == 0, run.stderr
    count = re.findall(r"(?m)^Verified 2-shard repairs: (\d+) / (\d+)\s*$", run.stdout)
    assert count == [("40", "40")], ("incomplete genuine repair campaign", count)
    print("Actual benchmark performed forty two-shard repairs.")
