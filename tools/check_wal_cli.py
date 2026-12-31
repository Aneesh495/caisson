#!/usr/bin/env python3
"""Exercise the actual read-only CLI against independent synthetic WAL bytes."""
import pathlib
import struct
import subprocess
import tempfile

BINARY = pathlib.Path("build/caisson").resolve()

def crc32c(data):
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if crc & 1 else 0)
    return crc ^ 0xFFFFFFFF

def record(key, value, tombstone=False):
    return struct.pack(">IqIQB3x", crc32c(key + value), 1700000000, len(key),
                       len(value), int(tombstone)) + key + value

def main():
    failed = []
    with tempfile.TemporaryDirectory(prefix="caisson-wal-") as td:
        root = pathlib.Path(td)
        data = root / "store"
        data.mkdir()
        valid = record(b"alpha", bytes(range(256)) * 20) + record(b"beta", b"", True)
        (data / "000000.data").write_bytes(valid)
        (data / "000001.data").write_bytes(record(b"gamma", b"payload"))
        before = {p.name: p.read_bytes() for p in data.iterdir()}
        def run(label, args, ok, required=None):
            r = subprocess.run([str(BINARY), *args], cwd=root, text=True,
                               capture_output=True, timeout=15)
            actual = r.returncode == 0
            if actual != ok or (required and required not in r.stdout):
                failed.append((label, r.returncode, r.stdout[-500:], r.stderr[-200:]))
        run("valid multi-chunk record", ["inspect", str(data / "000000.data")], True, "Total=2")
        run("valid two-segment scrub", ["scrub", "--data-dir", str(data)], True, "Segments=2")
        assert before == {p.name: p.read_bytes() for p in data.iterdir()}
        bad = data / "000002.data"
        bad.write_bytes(valid[:-1])
        run("truncated tombstone key", ["inspect", str(bad)], False)
        run("bad segment in directory", ["scrub", "--data-dir", str(data)], False)
        bad.unlink()
        bad.write_bytes(struct.pack(">IqIQB3x", 0, 1700000000, 5, 0, 1) + b"abc")
        run("short key with zero checksum", ["inspect", str(bad)], False)
        bad.write_bytes(record(b"key", b"value")[:-2])
        run("short value", ["inspect", str(bad)], False)
        corrupt = bytearray(record(b"key", b"value"))
        corrupt[-1] ^= 1
        bad.write_bytes(corrupt)
        run("checksum mismatch", ["inspect", str(bad)], False)
        bad.write_bytes(record(b"key", b"unexpected", True))
        run("tombstone with payload", ["inspect", str(bad)], False)
        missing = root / "missing"
        run("missing directory", ["scrub", "--data-dir", str(missing)], False)
        if missing.exists():
            failed.append(("scrub created a missing directory",))
        version = subprocess.run([str(BINARY), "version"], cwd=root, text=True,
                                 capture_output=True, check=True)
        if "darwin-aarch64" in version.stdout:
            failed.append(("hardcoded platform on Linux",))
    if failed:
        for item in failed:
            print(item)
        raise AssertionError(f"{len(failed)} CLI acceptance failures")
    print("Native WAL CLI: valid 5 KiB payload, 2 segments, malformed records, missing directory and read-only controls passed.")

if __name__ == "__main__":
    main()
