#!/usr/bin/env python3
"""Build an exact native source capsule and verify the detached engine."""
import argparse
import hashlib
import io
import json
import pathlib
import subprocess
import tarfile
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
PATHS = ("src", "test", "tools", "docs", "lib", "README.md", "LICENSE", "Makefile", "project.json")

def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)

def source_records():
    records = []
    for entry in git("ls-tree", "-rz", "HEAD", "--", *PATHS).split(b"\0"):
        if not entry:
            continue
        meta, rawpath = entry.split(b"\t", 1)
        mode, kind, oid = meta.decode().split()
        path = rawpath.decode()
        assert kind == "blob" and mode in {"100644", "100755"}, (path, mode)
        data = git("cat-file", "blob", oid)
        assert (ROOT / path).read_bytes() == data, path
        records.append((path, int(mode[-3:], 8), data))
    assert records and len(records) == len({p for p, _, _ in records})
    return sorted(records)

def archive(records):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for path, mode, data in records:
            meta = tarfile.TarInfo(path)
            meta.size = len(data)
            meta.mode = mode
            meta.uid = meta.gid = meta.mtime = 0
            tar.addfile(meta, io.BytesIO(data))
    return output.getvalue()

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=pathlib.Path, required=True)
    output = parser.parse_args().output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    records = source_records()
    packed = archive(records)
    assert packed == archive(records)
    sha = hashlib.sha256(packed).hexdigest()
    (output / "caisson-native-source.tar").write_bytes(packed)
    (output / "SHA256SUMS").write_text(f"{sha}  caisson-native-source.tar\n")
    receipt = [{"path": p, "mode": oct(m), "size": len(d), "sha256": hashlib.sha256(d).hexdigest()}
               for p, m, d in records]
    (output / "manifest.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(f"Caisson source capsule: {len(records)} Git blobs, {len(packed)} bytes, SHA256 {sha}", flush=True)
    with tempfile.TemporaryDirectory(prefix="caisson-source-") as directory:
        source = pathlib.Path(directory)
        with tarfile.open(fileobj=io.BytesIO(packed), mode="r:") as tar:
            members = tar.getmembers()
            assert [m.name for m in members] == [p for p, _, _ in records]
            for member, (_, mode, data) in zip(members, records):
                assert member.isfile() and member.mode == mode
                assert tar.extractfile(member).read() == data
            tar.extractall(source, filter="data")
        for path, _, data in records:
            assert (source / path).read_bytes() == data
        assert not (source / ".git").exists()
        subprocess.run(["make", "test"], cwd=source, check=True, timeout=180)
        subprocess.run(["make", "build"], cwd=source, check=True, timeout=180)
        subprocess.run(["python3", "tools/check_wal_cli.py"], cwd=source, check=True, timeout=120)
        subprocess.run(["python3", "tools/check_benchmark.py"], cwd=source, check=True, timeout=120)
        subprocess.run(["python3", "tools/check_repair_plan_cli.py"], cwd=source, check=True, timeout=120)
        print("Detached native C3 suite and read-only WAL CLI passed.", flush=True)

if __name__ == "__main__":
    main()
