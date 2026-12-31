module test_scrubber_boundaries;

import caisson::core;
import caisson::hash;
import caisson::erasure;
import caisson::cluster;

fn void test_scrubber_preserves_trusted_checksum_on_failed_repair() @test {
    erasure::ReedSolomon rs = erasure::reedsolomon_init(2, 1);
    defer rs.free();
    char[24] bytes;
    char*[3] shards = { &bytes[0], &bytes[8], &bytes[16] };
    for (usz i = 0; i < 16; i++) bytes[i] = (char)(i * 13 + 9);
    assert(rs.encode(&shards[0], 8).is_ok());

    uint[3] checksums;
    for (uint i = 0; i < 3; i++) checksums[i] = hash::crc32c_calculate(shards[i], 8);

    // A damaged shard cannot be marked repaired unless reconstruction agrees
    // with its independently supplied expected checksum.
    bytes[0] ^= 0xFF;
    checksums[0] ^= 1;
    uint trusted = checksums[0];
    char[24] before;
    for (usz i = 0; i < 24; i++) before[i] = bytes[i];

    cluster::Scrubber scrub = cluster::scrubber_init();
    bool[3] repaired = { false, false, false };
    core::Result result = scrub.scrub_stripe(&rs, &shards[0], &checksums[0], &repaired[0], 8);
    assert(result.code == core::StorageError.CHECKSUM_MISMATCH);
    assert(checksums[0] == trusted);
    assert(scrub.metrics.shards_repaired == 0);
    for (uint i = 0; i < 3; i++) assert(!repaired[i]);
    for (usz i = 0; i < 24; i++) assert(bytes[i] == before[i]);
}

fn void test_scrubber_healthy_and_parity_only_receipts() @test {
    erasure::ReedSolomon rs = erasure::reedsolomon_init(2, 1);
    defer rs.free();
    char[24] bytes;
    char*[3] shards = { &bytes[0], &bytes[8], &bytes[16] };
    for (usz i = 0; i < 16; i++) bytes[i] = (char)(i * 7 + 5);
    assert(rs.encode(&shards[0], 8).is_ok());

    uint[3] checksums;
    for (uint i = 0; i < 3; i++) checksums[i] = hash::crc32c_calculate(shards[i], 8);
    uint expected_parity_crc = checksums[2];
    char[24] original;
    for (usz i = 0; i < 24; i++) original[i] = bytes[i];

    cluster::Scrubber scrub = cluster::scrubber_init();
    bool[3] repaired = { true, true, true };
    assert(scrub.scrub_stripe(&rs, &shards[0], &checksums[0], &repaired[0], 8).is_ok());
    for (uint i = 0; i < 3; i++) assert(!repaired[i]);

    bytes[16] ^= 0xFF;
    assert(scrub.scrub_stripe(&rs, &shards[0], &checksums[0], &repaired[0], 8).is_ok());
    assert(!repaired[0] && !repaired[1] && repaired[2]);
    assert(scrub.metrics.shards_repaired == 1);
    assert(checksums[2] == expected_parity_crc);
    for (usz i = 0; i < 24; i++) assert(bytes[i] == original[i]);
}
