// Module: caisson::cli
// Storage engine and Galois Field erasure coding microbenchmark harness.
//
// Part of the Caisson distributed object storage engine.

module caisson::cli;

import std::io;
import std::core::mem;
import caisson::core;
import caisson::http;
import caisson::math;
import caisson::erasure;
import caisson::hash;
import caisson::storage;

extern fn char* mkdtemp(char* path);
extern fn int unlink(char* path);
extern fn int rmdir(char* path);

// Each key has distinct deterministic bytes; validation is outside timed calls.
fn char benchmark_byte(int record, usz offset) {
    if (offset < 4) return (char)(((usz)record >> (offset * 8)) & 0xff);
    return (char)(((usz)record * 131 + offset) & 0xff);
}

fn int bitcask_benchmark_workload(String directory) {
    storage::Bitcask bc = storage::bitcask_open(directory, 64 * 1024 * 1024);
    defer bc.close();
    if (bc.open_status.is_err() || bc.active_offset != 0) return 1;

    const int NUM_RECORDS = 1000;
    const usz VAL_SIZE = 4096;
    char* val = (char*)mem::malloc((sz)VAL_SIZE);
    defer mem::free(val);
    core::Buffer read_buf = core::buffer_init(VAL_SIZE);
    defer read_buf.free();
    char[64] key_buf;
    int writes = 0;
    int reads = 0;
    usz verified_bytes = 0;
    ulong write_ns = 0;
    ulong read_ns = 0;

    for (int i = 0; i < NUM_RECORDS; i++) {
        for (usz j = 0; j < VAL_SIZE; j++) val[j] = benchmark_byte(i, j);
        usz k_len = http::int_to_ascii((long)i, &key_buf[0]);
        String k = (String)key_buf[0:k_len];
        ulong start = core::monotonic_nanos();
        core::Result status = bc.put(k, val, VAL_SIZE);
        write_ns += core::monotonic_nanos() - start;
        if (status.is_err()) break;
        writes++;
    }

    if (writes == NUM_RECORDS) {
        for (int i = 0; i < NUM_RECORDS; i++) {
            usz k_len = http::int_to_ascii((long)i, &key_buf[0]);
            String k = (String)key_buf[0:k_len];
            ulong start = core::monotonic_nanos();
            core::Result status = bc.get(k, &read_buf);
            read_ns += core::monotonic_nanos() - start;
            if (status.is_err() || read_buf.len != VAL_SIZE) break;
            bool exact = true;
            for (usz j = 0; j < VAL_SIZE; j++) {
                if (read_buf.data[j] != benchmark_byte(i, j)) exact = false;
            }
            if (!exact) break;
            reads++;
            verified_bytes += read_buf.len;
        }
    }

    io::printfn("Verified Bitcask records: %d writes / %d reads / %d bytes", writes, reads, (int)verified_bytes);
    if (writes != NUM_RECORDS || reads != NUM_RECORDS || write_ns == 0 || read_ns == 0) return 1;
    double write_secs = (double)write_ns / 1000000000.0;
    double read_secs = (double)read_ns / 1000000000.0;
    double mb = (double)verified_bytes / (1024.0 * 1024.0);
    io::printfn("[BENCH] Bitcask Append WAL (1,000 x 4 KiB): %8.2f ms | %6.2f MiB/s (%0.0f IOPS)",
        write_secs * 1000.0, mb / write_secs, (double)writes / write_secs);
    io::printfn("[BENCH] Bitcask KeyDir Point Read:          %8.2f ms | %6.1f us latency (%0.0f IOPS)",
        read_secs * 1000.0, (double)read_ns / 1000.0 / (double)reads, (double)reads / read_secs);
    return 0;
}

fn int run_isolated_bitcask_benchmark() {
    // mkdtemp creates this directory exclusively with private permissions.
    // The fixed workload is under 64 MiB, so only segment zero can exist.
    // Delete only our known segment and empty private directory, never a
    // caller-selected directory or recursive path.
    String pattern = "caisson-bench-XXXXXX";
    char[64] dir_buffer;
    mem::copy(&dir_buffer[0], pattern.ptr, (sz)pattern.len);
    dir_buffer[pattern.len] = '\0';
    if (mkdtemp(&dir_buffer[0]) == null) return 1;
    String directory = (String)dir_buffer[0:pattern.len];
    int status = bitcask_benchmark_workload(directory);
    char[280] path;
    storage::format_file_path(directory.ptr, directory.len, 0, "data", &path[0]);
    int removed_file = unlink(&path[0]);
    int removed_dir = rmdir(&dir_buffer[0]);
    if (status != 0 || removed_file != 0 || removed_dir != 0) return 1;
    return 0;
}

// Compare two execution paths on the same distinct short-stripe workloads.
// Timings exclude encoding, damage injection and byte verification in both paths.
fn int benchmark_prepared_repairs() {
    const usz SIZE = 257;
    const int ITERS = 256;
    erasure::ReedSolomon rs = erasure::reedsolomon_init(6, 3);
    defer rs.free();
    bool[9] mask = { false, true, false, true, true, true, true, false, true };
    erasure::RepairPlan plan;
    ulong begin = core::monotonic_nanos();
    core::Result prepared = rs.prepare_repair(&mask[0], &plan);
    ulong end = core::monotonic_nanos();
    ulong resolution = core::monotonic_resolution_nanos();
    if (prepared.is_err() || begin == 0 || end < begin || resolution == 0) return 1;
    ulong setup_ns = end - begin;
    io::printfn("Monotonic timer resolution (ns): %d", resolution);

    char[2313] bytes;
    char[2313] expected;
    char*[9] shards;
    bool[9] present;
    ulong[2] elapsed = { 0, 0 };
    uint[2] verified = { 0, 0 };
    for (uint trial = 0; trial < ITERS; trial++) {
        for (uint i = 0; i < 9; i++) {
            shards[i] = &bytes[(usz)i * SIZE];
            for (usz j = 0; j < SIZE; j++) {
                bytes[(usz)i * SIZE + j] =
                    (char)(((usz)i * 17 + j * 13 + (usz)trial * 29) & 255);
            }
        }
        if (rs.encode(&shards[0], SIZE).is_err()) return 1;
        for (usz i = 0; i < 2313; i++) expected[i] = bytes[i];

        for (uint pass = 0; pass < 2; pass++) {
            // Alternate which method runs first, with identical per-stripe contents.
            uint mode = (trial + pass) % 2;
            for (uint i = 0; i < 9; i++) {
                present[i] = mask[i];
                if (!present[i]) {
                    for (usz j = 0; j < SIZE; j++) shards[i][j] = 0xA5;
                }
            }
            ulong start = core::monotonic_nanos();
            core::Result result;
            if (mode == 0) {
                result = rs.reconstruct(&shards[0], &present[0], SIZE);
            } else {
                result = plan.apply(&shards[0], &present[0], SIZE);
            }
            ulong stop = core::monotonic_nanos();
            if (result.is_err() || start == 0 || stop < start) return 1;
            elapsed[mode] += stop - start;
            for (uint i = 0; i < 9; i++) if (!present[i]) return 1;
            for (usz i = 0; i < 2313; i++) if (bytes[i] != expected[i]) return 1;
            verified[mode]++;
        }
    }
    if (verified[0] != ITERS || verified[1] != ITERS || elapsed[0] == 0 ||
        elapsed[1] == 0 || setup_ns == 0) return 1;
    io::printfn("Verified matched short-stripe repairs: %d on-demand / %d prepared", verified[0], verified[1]);
    io::printfn("Matched repair timings (ns): %d setup / %d on-demand / %d prepared",
                setup_ns, elapsed[0], elapsed[1]);
    return 0;
}

fn int run_bench_command() {
    io::printn("");
    io::printn("================================================================================");
    io::printn("               CAISSON STORAGE ENGINE MICROBENCHMARK SUITE                      ");
    io::printn("================================================================================");
    io::printn("");

    // 1. GF(2^8) Vector Multiplication Benchmark
    {
        const usz BUF_SIZE = 16 * 1024 * 1024; // 16 MB
        char* src = (char*)mem::malloc((sz)BUF_SIZE);
        char* dst = (char*)mem::malloc((sz)BUF_SIZE);

        for (usz i = 0; i < BUF_SIZE; i++) src[i] = (char)(i & 0xFF);

        ulong t0 = core::monotonic_nanos();
        math::gf_vec_mul(src, dst, 0x57, BUF_SIZE);
        ulong t1 = core::monotonic_nanos();

        ulong elapsed_ns = t1 - t0;
        double secs = (double)elapsed_ns / 1000000000.0;
        double mb = (double)BUF_SIZE / (1024.0 * 1024.0);
        double gb_sec = (mb / 1024.0) / secs;

        io::printfn("[BENCH] GF(2^8) Vector Multiply (16 MB):    %8.2f ms  |  %6.2f GB/s", secs * 1000.0, gb_sec);

        mem::free(src);
        mem::free(dst);
    }

    // 2. CRC32C Hashing Throughput
    {
        const usz BUF_SIZE = 16 * 1024 * 1024; // 16 MB
        char* buf = (char*)mem::malloc((sz)BUF_SIZE);
        for (usz i = 0; i < BUF_SIZE; i++) buf[i] = (char)(i & 0x7F);

        ulong t0 = core::monotonic_nanos();
        uint crc = hash::crc32c_calculate(buf, BUF_SIZE);
        ulong t1 = core::monotonic_nanos();

        ulong elapsed_ns = t1 - t0;
        double secs = (double)elapsed_ns / 1000000000.0;
        double mb = (double)BUF_SIZE / (1024.0 * 1024.0);
        double gb_sec = (mb / 1024.0) / secs;

        io::printfn("[BENCH] CRC32C Hardware Checksum (16 MB):   %8.2f ms  |  %6.2f GB/s (CRC=0x%08X)", secs * 1000.0, gb_sec, crc);
        mem::free(buf);
    }

    // 3. SHA-256 Hashing Throughput
    {
        const usz BUF_SIZE = 8 * 1024 * 1024; // 8 MB
        char* buf = (char*)mem::malloc((sz)BUF_SIZE);
        for (usz i = 0; i < BUF_SIZE; i++) buf[i] = (char)(i & 0x3F);

        char[32] digest;
        ulong t0 = core::monotonic_nanos();
        hash::sha256_hash(buf, BUF_SIZE, &digest[0]);
        ulong t1 = core::monotonic_nanos();

        ulong elapsed_ns = t1 - t0;
        double secs = (double)elapsed_ns / 1000000000.0;
        double mb = (double)BUF_SIZE / (1024.0 * 1024.0);
        double mb_sec = mb / secs;

        io::printfn("[BENCH] SHA-256 Cryptographic Hash (8 MB):  %8.2f ms  |  %6.2f MB/s", secs * 1000.0, mb_sec);
        mem::free(buf);
    }

    // 4. Reed-Solomon RS(4, 2) Cauchy Encoding Throughput
    {
        erasure::ReedSolomon rs = erasure::reedsolomon_init(4, 2);
        const usz SHARD_SZ = 256 * 1024; // 256 KB per shard -> 1 MB data per stripe
        char*[6] shards;
        for (int i = 0; i < 6; i++) {
            shards[i] = (char*)mem::malloc((sz)SHARD_SZ);
            for (usz j = 0; j < SHARD_SZ; j++) shards[i][j] = (char)(((usz)i + j) & 0xFF);
        }

        const int ITERS = 40; // 40 MB data encoded
        ulong t0 = core::monotonic_nanos();
        for (int it = 0; it < ITERS; it++) {
            rs.encode(&shards[0], SHARD_SZ);
        }
        ulong t1 = core::monotonic_nanos();

        ulong elapsed_ns = t1 - t0;
        double secs = (double)elapsed_ns / 1000000000.0;
        double mb = (double)(ITERS * 4 * SHARD_SZ) / (1024.0 * 1024.0);
        double mb_sec = mb / secs;

        io::printfn("[BENCH] RS(4, 2) Cauchy Encode (40 MB):     %8.2f ms  |  %6.2f MB/s", secs * 1000.0, mb_sec);

        // 5. Reed-Solomon RS(4, 2) Dual Shard Failure Reconstruction
        bool[6] valid = { true, false, true, false, true, true };
        int verified_repairs = 0;
        ulong relapsed_ns = 0;
        for (int it = 0; it < ITERS; it++) {
            // Reinject both erasures before every measured invocation.
            valid[1] = false;
            valid[3] = false;
            for (usz i = 0; i < SHARD_SZ; i++) {
                shards[1][i] = 0;
                shards[3][i] = 0;
            }
            ulong start_repair = core::monotonic_nanos();
            core::Result repaired = rs.reconstruct(&shards[0], &valid[0], SHARD_SZ);
            relapsed_ns += core::monotonic_nanos() - start_repair;
            if (repaired.is_err() || !valid[1] || !valid[3]) break;
            bool exact = true;
            for (usz i = 0; i < SHARD_SZ; i++) {
                if (shards[1][i] != (char)((1 + i) & 0xFF) ||
                    shards[3][i] != (char)((3 + i) & 0xFF)) exact = false;
            }
            if (!exact) break;
            verified_repairs++;
        }

        double rsecs = (double)relapsed_ns / 1000000000.0;
        double recovered_mb = (double)((usz)verified_repairs * 2 * SHARD_SZ) / (1024.0 * 1024.0);
        double rmb_sec = rsecs > 0.0 ? recovered_mb / rsecs : 0.0;

        io::printfn("[BENCH] RS(4, 2) recovered payload (%0.0f MiB): %8.2f ms | %6.2f MiB/s", recovered_mb, rsecs * 1000.0, rmb_sec);
        io::printfn("Verified 2-shard repairs: %d / %d", verified_repairs, ITERS);
        if (verified_repairs != ITERS || relapsed_ns == 0) {
            for (int i = 0; i < 6; i++) mem::free(shards[i]);
            return 1;
        }

        for (int i = 0; i < 6; i++) mem::free(shards[i]);
    }

    // 6. Matched short-stripe plan preparation and application.
    if (benchmark_prepared_repairs() != 0) return 1;

    // 7. Bitcask append and independently byte-verified point reads.
    if (run_isolated_bitcask_benchmark() != 0) return 1;

    io::printn("");
    io::printn("================================================================================");
    io::printn("                 MICROBENCHMARK SUITE COMPLETED SUCCESSFULLY                    ");
    io::printn("================================================================================");
    io::printn("");

    return 0;
}
