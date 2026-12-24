#!/usr/bin/env python3
"""
Performance and latency percentile benchmarking harness for Caisson S3 gateway.
Measures p50, p95, p99 latencies, concurrency scaling, and throughput.

Part of the Caisson distributed object storage engine.
"""

import sys
import argparse
import math
import time
import urllib.request
import urllib.error
import threading
import statistics

class BenchmarkRunner:
    def __init__(self, base_url="http://127.0.0.1:9000", *, timeout=5.0):
        if not math.isfinite(timeout) or timeout <= 0:
            raise ValueError("socket timeout must be finite and positive")
        self.timeout = timeout
        self.base_url = base_url
        self.bucket = "bench-bucket"

    def setup(self):
        req = urllib.request.Request(f"{self.base_url}/{self.bucket}", method="PUT")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                pass
        except Exception:
            pass

    def run_workload(self, name, method, payload, num_requests, concurrency):
        latencies = []
        transferred_bytes = 0
        lock = threading.Lock()
        counter = [0]

        def worker():
            nonlocal transferred_bytes
            while True:
                with lock:
                    if counter[0] >= num_requests:
                        break
                    idx = counter[0]
                    counter[0] += 1

                url = f"{self.base_url}/{self.bucket}/obj_{idx}.bin"
                t0 = time.perf_counter()
                try:
                    req = urllib.request.Request(url, data=payload if method == "PUT" else None, method=method)
                    with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                        response = resp.read()
                    response_bytes = len(response)
                    # A same-length corrupt object is not a completed transfer.
                    if method == "GET" and payload is not None and response != payload:
                        continue
                    elapsed = (time.perf_counter() - t0) * 1000.0 # ms
                    with lock:
                        latencies.append(elapsed)
                        transferred_bytes += len(payload or b"") if method == "PUT" else response_bytes
                except Exception as e:
                    pass

        t_start = time.perf_counter()
        threads = [threading.Thread(target=worker) for _ in range(concurrency)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        total_time = time.perf_counter() - t_start

        if not latencies:
            return None

        latencies.sort()
        count = len(latencies)
        # Empirical nearest rank: the smallest observation at or above the
        # requested cumulative probability. Indexing is zero based.
        p50 = latencies[math.ceil(count * 0.50) - 1]
        p95 = latencies[math.ceil(count * 0.95) - 1]
        p99 = latencies[math.ceil(count * 0.99) - 1]
        avg = statistics.mean(latencies)
        rps = count / total_time
        mb_sec = transferred_bytes / (1024.0 * 1024.0 * total_time)

        return {
            "name": name,
            "method": method,
            "size": len(payload or b""),
            "concurrency": concurrency,
            "count": count,
            "total_time": total_time,
            "rps": rps,
            "mb_sec": mb_sec,
            "avg": avg,
            "p50": p50,
            "p95": p95,
            "p99": p99
        }

def main():
    parser = argparse.ArgumentParser(description="Measure local Caisson object transfer performance")
    parser.add_argument("url", nargs="?", default="http://127.0.0.1:9000")
    parser.add_argument("--timeout", type=float, default=5.0,
                        help="socket timeout per blocking operation in seconds (default: 5)")
    args = parser.parse_args()
    url = args.url
    try:
        bench = BenchmarkRunner(url, timeout=args.timeout)
    except ValueError as error:
        parser.error(str(error))
    bench.setup()

    print("\n" + "=" * 80)
    print("           CAISSON DISTRIBUTED OBJECT STORAGE BENCHMARK")
    print("=" * 80)
    print(f"Target: {url}\n")

    results = []
    incomplete = False
    for label, payload, count in (
        ("1KB", b"X" * 1024, 500),
        ("64KB", b"M" * 65536, 200),
    ):
        for method in ("PUT", "GET"):
            name = f"{label} Objects {method}"
            result = bench.run_workload(name, method, payload, count, 8)
            succeeded = result["count"] if result else 0
            if succeeded != count:
                print(f"{name}: {succeeded}/{count} succeeded; benchmark incomplete.",
                      file=sys.stderr)
                incomplete = True
            if result:
                results.append(result)

    print(f"{'Workload':<20} | {'Req/s':>9} | {'MiB/s':>12} | {'Avg (ms)':>9} | {'p50 (ms)':>9} | {'p95 (ms)':>9} | {'p99 (ms)':>9}")
    print("-" * 92)
    for res in results:
        print(f"{res['name']:<20} | {res['rps']:>9.1f} | {res['mb_sec']:>9.2f} MB/s | {res['avg']:>9.2f} | {res['p50']:>9.2f} | {res['p95']:>9.2f} | {res['p99']:>9.2f}")
    print("=" * 92 + "\n")
    return 1 if incomplete else 0

if __name__ == "__main__":
    sys.exit(main())
