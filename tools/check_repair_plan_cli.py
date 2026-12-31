#!/usr/bin/env python3
"""Independent literal polynomial verification of installed repair-plan output."""
import itertools
import pathlib
import re
import subprocess
import tempfile

BINARY = pathlib.Path("build/caisson").resolve()


def mul(a, b):
    result = 0
    for _ in range(8):
        if b & 1:
            result ^= a
        b >>= 1
        a <<= 1
        if a & 256:
            a ^= 0x11D
    return result


def inverse(value):
    return next(candidate for candidate in range(1, 256) if mul(value, candidate) == 1)


def generator(k, m):
    return [
        [int(row == column) if row < k else inverse((row - k) ^ (m + column))
         for column in range(k)]
        for row in range(k + m)
    ]


def run(root, *args):
    return subprocess.run([str(BINARY), "repair-plan", *map(str, args)], cwd=root,
                          text=True, capture_output=True, timeout=10)


def verify(root, k, m, lost, matrix):
    mask = "".join("0" if i in lost else "1" for i in range(k + m))
    result = run(root, k, m, mask)
    assert result.returncode == 0, result.stdout + result.stderr
    rows = result.stdout.strip().splitlines()
    assert rows[0] == f"PLAN data={k} parity={m}"
    selected = [i for i in range(k + m) if i not in lost][:k]
    assert rows[1:k + 1] == [f"SURVIVOR {col} {i}" for col, i in enumerate(selected)]
    got = {}
    for line in rows[k + 1:]:
        match = re.fullmatch(r"COEFFICIENT (\d+) (\d+) (\d+)", line)
        assert match, line
        row, col, value = map(int, match.groups())
        assert (row, col) not in got and value < 256
        got[row, col] = value
    assert set(got) == {(row, col) for row in lost for col in range(k)}
    for row in lost:
        for col in range(k):
            total = 0
            for idx, survivor in enumerate(selected):
                total ^= mul(got[row, idx], matrix[survivor][col])
            assert total == matrix[row][col], (k, m, lost, row, col, total)


def main():
    count = 0
    with tempfile.TemporaryDirectory(prefix="caisson-plan-acceptance-") as root:
        for k, m in ((2, 1), (3, 2), (4, 2), (6, 3)):
            matrix = generator(k, m)
            for losses in range(m + 1):
                for combination in itertools.combinations(range(k + m), losses):
                    verify(root, k, m, set(combination), matrix)
                    count += 1
        for lost in ({0, 2, 4, 6, 8, 10, 12, 31}, {24, 25, 26, 27, 28, 29, 30, 31}):
            verify(root, 24, 8, lost, generator(24, 8))
            count += 1
        invalid = [(), ("0", "1", "1"), ("2", "0", "11"), ("32", "1", "1" * 33),
                   ("2x", "1", "111"), ("-2", "1", "111"), ("2", "1", "11"),
                   ("2", "1", "10x"), ("2", "1", "001"), ("999999999", "1", "111")]
        for args in invalid:
            result = run(root, *args)
            assert result.returncode != 0 and "PLAN data=" not in result.stdout, args
        assert not list(pathlib.Path(root).iterdir()), "read-only plan command created files"
    assert count == 174
    print(f"Verified {count} installed C3 coefficient plans and {len(invalid)} invalid inputs.")


if __name__ == "__main__":
    main()
