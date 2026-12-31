# Caisson

[![Language](https://img.shields.io/badge/Language-C3-00599C.svg)](https://c3-lang.org)
[![Native C3 CI](https://github.com/Aneesh495/caisson/actions/workflows/native-c3.yml/badge.svg)](https://github.com/Aneesh495/caisson/actions/workflows/native-c3.yml)
[![License](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

Caisson is a C3 object storage engine prototype. It combines log-structured append storage (Bitcask WAL), systematic Reed-Solomon erasure coding over finite fields ($GF(2^8)$), consistent hashing with 256 virtual nodes, and a native S3-style REST handler implementation.

```text
   ____      _                            
  / ___|__ _(_)___ ___  ___  _ __         
 | |   / _` | / __/ __|/ _ \| '_ \        
 | |__| (_| | \__ \__ \ (_) | | | |       
  \____\__,_|_|___/___/\___/|_| |_|       
  Distributed Object Storage Engine v1.0.0
```

---

## Architectural Highlights

* **Native C3 Core**: Core storage and finite-field arithmetic use C3, its standard library and the host C runtime.
* **Systematic Reed-Solomon Erasure Coding**: Cauchy generator matrix over $GF(2^8)$, with validated bounded stripe geometry and recovery of up to $M$ known erasures. The in-memory scrubber stages repairs and validates them against supplied CRC32C metadata before publishing bytes.
* **Local Bitcask WAL**: Append-only records with CRC32C, verified replay of contiguous segments on reopen, and record checks before returning indexed values. The local engine assumes one writer and flushes the C stream; sudden power-loss durability and multi-node consistency are separate requirements.
* **Robin Hood In-Memory KeyDir**: Open addressing in-memory hash table for key location lookup.
* **Native S3 REST Protocol Engine**: S3-style handlers implementing bucket management, object CRUD, ListObjectsV2 delimiter queries, multipart upload staging, and RFC 7233 byte-range streaming.
* **S3 Protocol Prototype**: Includes AWS Signature Version 4 (SigV4) HMAC-SHA256 handling; the local storage acceptance suite is not a production security audit.
* **Quorum Intersection Model**: Local quorum calculations ($W + R > N$). Intersection is not by itself a proof of distributed linearizability or fault-tolerant consensus.
* **Embedded Interactive Console & Metrics**: Built-in dark-theme operational dashboard with a live Reed-Solomon recovery playground and Prometheus `/metrics` exposition.

---

## Architecture Overview

```mermaid
flowchart TD
    Client["S3 Client (aws-cli / boto3 / curl)"] -->|HTTP/1.1| Gateway["S3 Protocol Gateway (Port 9000)"]
    Gateway --> Parser["Zero-Copy RFC 7230 Parser"]
    Parser --> SigV4["AWS SigV4 HMAC-SHA256 Auth"]
    SigV4 --> Router["REST Router & XML Engine"]

    Router --> Catalog["Object Catalog & Prefix Trie"]
    Router --> Storage["Bitcask Storage WAL"]
    Router --> EC["Reed-Solomon RS(4, 2) Engine"]
    Router --> MP["Multipart Staging Pipeline"]

    EC --> Ring["Consistent Hash Ring (256 Vnodes)"]
    Ring --> Drives["Physical Storage Drives"]
    
    Scrubber["Background Bit-Rot Scrubber"] -.->|CRC32C Verification| Drives
    Scrubber -.->|Gauss-Jordan Auto-Healing| EC
```

---

## Microbenchmarks and verification

Use `make build && ./build/caisson bench` with the pinned compiler to measure the included synthetic storage and arithmetic workloads on your machine. The Bitcask benchmark creates a fresh private directory per invocation, reads back each key-specific 4 KiB payload, and counts only verified completed operations. Reported local call times exclude fixture generation and byte comparison, include the native call's own record checks and C-stream flush, and do not imply fsync durability. No fixed latency or cross-machine throughput guarantee is made. The native Linux workflow runs the C3 tests, builds the executable, and validates offline WAL commands against independently encoded checksum fixtures.

The native arithmetic suite compares all 65,536 GF products with a literal polynomial oracle, enumerates 1,736 erasure masks across 15 small configurations and verifies staged repair receipts. The prepared repair path now exposes a read-only coefficient plan. In the installed native acceptance, an independent polynomial oracle verifies 174 plans and ten invalid inputs, including maximum-size masks. The same checks run after building the detached source archive. Local storage tests cover rotated restart, 300-key mutation replay, tombstones, larger binary records, incomplete tails and read-time checksum rejection. These tests exercise in-memory coding and local storage validation, not a distributed S3 deployment.


## Quickstart

### Prerequisites
* C3 compiler (`c3c` v0.8.7, pinned in CI)
* Python 3.8+ (for integration tests and client demo tools)

### 1. Build and Run Unit Tests
```bash
# Run the complete test suite (native tests across all layers)
c3c test

# Compile production release binary
c3c build
```

### 2. Run Built-In Microbenchmarks
```bash
./build/caisson bench
```

### 3. Launch the prototype storage daemon

Use only for local development in a trusted environment; the local WAL acceptance suite does not establish production network security or distributed consistency.
```bash
./build/caisson server --port 9000 --data-dir ./caisson_data
```

Once running, access the services:
* **S3 REST Gateway**: `http://127.0.0.1:9000`
* **Interactive Administrative Console**: `http://127.0.0.1:9000/console`
* **Prometheus Metrics**: `http://127.0.0.1:9000/metrics`
* **Health Check**: `http://127.0.0.1:9000/api/health`

### 4. Run Automated Verification Suite
```bash
./tools/verify_all.sh
```

---

## Inspect a reusable erasure repair plan

```sh
make build
./build/caisson repair-plan 6 3 010111101
```

The mask marks missing (0) and present (1) shards in index order. The output lists the selected survivors and each missing shard's finite-field coefficient row. It reads no shard file and makes no storage changes. See [erasure coding and the survivor-coordinate map](docs/ERASURE_CODING.md) for the derivation, checked geometry and integrity boundary.

The installed short-stripe benchmark compares on-demand and prepared repairs on the same 256 changing RS(6,3) stripes per path with all output bytes checked. The two direct Linux final-CI runs for commit `d09f1a68e06703373e5b42d1a43f5baa0c0b3d59` observed 1.436 ms versus 0.957 ms, and 0.874 ms versus 0.617 ms, with approximately 2.4 microseconds of separate one-time plan setup. These are specific 257-byte synthetic shard workloads, excluding encode, damage injection, checksums and storage I/O; they are not general acceleration claims. [Exact CI observation](https://github.com/Aneesh495/caisson/actions/runs/53051883612).

## Read-only offline WAL inspection

```bash
./build/caisson inspect ./caisson_data/000000.data
./build/caisson scrub --data-dir ./caisson_data
```

The offline scrubber checks existing regular `.data` segments without creating a storage directory, allocating from record lengths, or rewriting records. Inspect detects truncated headers/payloads, invalid tombstone shape and CRC mismatches. This command does not attempt distributed shard repair or modify the index, and should be used on a quiescent directory. For the actual local reopen contract, see [Bitcask storage invariants](docs/BITCASK_STORAGE.md).

## Native source artifact

The native CI workflow also creates a normalized tar of the committed source, tests, local verification tools and MIT license; it rebuilds the extracted tree and reruns the full native and WAL CLI acceptance suite. A SHA-256 and per-file manifest accompany the CI artifact. This is source evidence, not a versioned release.

## Using with Amazon S3 Clients

### Using `curl`
```bash
# Create a bucket
curl -X PUT http://127.0.0.1:9000/my-bucket

# Upload an object
curl -X PUT http://127.0.0.1:9000/my-bucket/sample.txt \
     -H "Content-Type: text/plain" \
     -d "Hello from Caisson distributed storage!"

# Download the object
curl http://127.0.0.1:9000/my-bucket/sample.txt

# Perform an RFC 7233 partial byte-range read (bytes 0 to 4)
curl -i http://127.0.0.1:9000/my-bucket/sample.txt -H "Range: bytes=0-4"

# Query objects with prefix filtering (ListObjectsV2)
curl http://127.0.0.1:9000/my-bucket?list-type=2
```

### Using Python `boto3`
```python
import boto3

s3 = boto3.client(
    "s3",
    endpoint_url="http://127.0.0.1:9000",
    aws_access_key_id="minioadmin",
    aws_secret_access_key="minioadmin",
    region_name="us-east-1"
)

# Create bucket and upload
s3.create_bucket(Bucket="datasets")
s3.put_object(Bucket="datasets", Key="model.bin", Body=b"\x00" * 1048576)

# Read back payload
response = s3.get_object(Bucket="datasets", Key="model.bin")
payload = response["Body"].read()
print(f"Retrieved {len(payload)} bytes, ETag: {response['ETag']}")
```

---

## Interactive Administrative Console

Caisson serves a single-page dark-theme operational dashboard directly from the binary at `/console`:

* **Live Telemetry Cards**: Real-time read/write counters, registered bucket counts, active storage drives, and background bit-rot repair statistics.
* **Storage Topology View**: Visual representation of consistent hash ring virtual nodes mapped to physical storage mount points.
* **Interactive Reed-Solomon Playground**: A visual tool allowing you to simulate drive corruptions and watch the Cauchy generator matrix reconstruct lost data live in the browser using Gauss-Jordan elimination.
* **API Documentation**: Built-in endpoint reference with copy-paste code snippets for quick testing.

---

To check a particular pair of missing shards without building the native server,
run `python3 tools/cluster_sim.py --lost-shards 1 2` from the repository root.
The simulator reconstructs the original bytes using the surviving shards. It assumes
the missing indices are known; it does not detect silent corruption or prove
distributed consistency.

## Project Structure

```text
caisson/
├── project.json              # C3 project manifest, dependencies, and build targets
├── README.md                 # Flagship project documentation and overview
├── docs/                     # Technical architecture specifications
│   ├── ARCHITECTURE.md       # Comprehensive system architecture and data flows
│   ├── ERASURE_CODING.md     # Galois Field GF(2^8) math and Cauchy matrices
│   ├── BITCASK_STORAGE.md    # Log-structured append WAL and Robin Hood KeyDir
│   ├── SIGV4_SPEC.md         # AWS Signature Version 4 protocol specification
│   ├── S3_API_REFERENCE.md   # Complete S3 REST API endpoint reference
│   └── BENCHMARKS.md         # Detailed latency distributions and throughput
├── src/                      # C3 source codebase
│   ├── main.c3               # Application entrypoint and subcommand dispatcher
│   ├── core/                 # Foundation systems (types, buffer, arena, pool, time, log)
│   ├── math/                 # Finite field GF(2^8) arithmetic, vector kernels, matrix algebra
│   ├── erasure/              # Systematic Reed-Solomon (K, M) encoder and reconstructor
│   ├── hash/                 # Checksums and cryptography (CRC32C, SHA-256, HMAC, MD5)
│   ├── auth/                 # Credentials store and AWS SigV4 request verification
│   ├── storage/              # Log-structured merge storage (Bitcask WAL, KeyDir, compaction)
│   ├── index/                # Object metadata catalog, Radix prefix trie, MVCC versioning
│   ├── multipart/            # Streaming multipart upload pipeline and composite ETags
│   ├── cluster/              # Consistent hash ring, vnodes, quorum, and bit-rot scrubber
│   ├── http/                 # Zero-copy HTTP/1.1 stream parser, sockets, and server loop
│   ├── s3/                   # S3 protocol gateway, XML serializers, and REST handlers
│   ├── web/                  # Embedded administrative dashboard and Prometheus exporter
│   └── cli/                  # CLI command implementations (server, bench, inspect, scrub)
├── test/                     # Comprehensive test suites (native tests)
│   ├── test_core.c3          # Tests for arena, buffer, pool, endianness, UUID
│   ├── test_math.c3          # Tests for GF(256) axioms, vector kernels, Gauss-Jordan
│   ├── test_erasure.c3       # Tests for RS(4, 2) and RS(6, 3) multi-failure recovery
│   ├── test_crypto.c3        # Tests for CRC32C, SHA-256, HMAC, MD5, and SigV4
│   ├── test_storage.c3       # Tests for Bitcask WAL, Robin Hood KeyDir, and CAS
│   ├── test_index.c3         # Tests for bucket catalog, Radix trie, and MVCC
│   ├── test_multipart.c3     # Tests for multipart staging and composite ETags
│   ├── test_cluster.c3       # Tests for hash ring, quorum intersection, scrubber
│   ├── test_http.c3          # Tests for HTTP parser, byte ranges, response serialization
│   ├── test_s3_xml.c3        # Tests for S3 XML formatting and multipart XML parsing
│   ├── test_s3_router.c3     # Tests for S3 path routing and end-to-end REST lifecycle
│   └── test_web.c3           # Tests for HTML dashboard, Prometheus metrics, telemetry
└── tools/                    # Python and Bash tooling and verification harnesses
    ├── s3_client_demo.py     # Python S3 client demonstration and integration test suite
    ├── benchmark.py          # Latency percentile (p50/p95/p99) and concurrency benchmark
    ├── cluster_sim.py        # Distributed fault injection and Reed-Solomon simulator
    └── verify_all.sh         # End-to-end automated validation and verification script
```

---

## License

Caisson is licensed under the MIT License.
