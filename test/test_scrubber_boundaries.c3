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


fn void test_scrubber_reuses_only_matching_plans_and_validates_every_stripe() @test {
    erasure::ReedSolomon rs = erasure::reedsolomon_init(3, 1);
    defer rs.free();
    char[32] data;
    char[32] original;
    char*[4] shards = { &data[0], &data[8], &data[16], &data[24] };
    uint[4] checksums;
    bool[4] repaired;
    cluster::Scrubber scrub = cluster::scrubber_init();

    for (uint trial = 0; trial < 6; trial++) {
        for (usz i = 0; i < 24; i++) data[i] = (char)((i * 17 + (usz)trial * 29) & 255);
        assert(rs.encode(&shards[0], 8).is_ok());
        for (usz i = 0; i < 32; i++) original[i] = data[i];
        for (uint i = 0; i < 4; i++) checksums[i] = hash::crc32c_calculate(shards[i], 8);
        uint failed = (trial == 3 || trial == 4) ? 2 : 0;
        data[(usz)failed * 8] ^= 0xFF;
        assert(scrub.scrub_stripe(&rs, &shards[0], &checksums[0], &repaired[0], 8).is_ok());
        for (uint i = 0; i < 4; i++) assert(repaired[i] == (i == failed));
        for (usz i = 0; i < 32; i++) assert(data[i] == original[i]);
    }
    assert(scrub.metrics.repair_plans_built == 3);
    assert(scrub.metrics.repair_plan_reuses == 3);
    assert(scrub.metrics.shards_repaired == 6);

    // A healthy stripe does not consume a repair plan.
    assert(scrub.scrub_stripe(&rs, &shards[0], &checksums[0], &repaired[0], 8).is_ok());
    for (uint i = 0; i < 4; i++) assert(!repaired[i]);
    assert(scrub.metrics.repair_plan_reuses == 3);

    // Even a matching prepared plan must not publish an incorrect candidate
    // against immutable trusted integrity metadata.
    data[0] ^= 0xFF;
    checksums[0] ^= 1;
    char[32] before;
    for (usz i = 0; i < 32; i++) before[i] = data[i];
    core::Result bad = scrub.scrub_stripe(&rs, &shards[0], &checksums[0], &repaired[0], 8);
    assert(bad.code == core::StorageError.CHECKSUM_MISMATCH);
    assert(scrub.metrics.repair_plans_built == 3);
    assert(scrub.metrics.repair_plan_reuses == 4);
    assert(scrub.metrics.shards_repaired == 6);
    for (uint i = 0; i < 4; i++) assert(!repaired[i]);
    for (usz i = 0; i < 32; i++) assert(data[i] == before[i]);
}

fn void test_repair_cache_checks_generator_snapshot() @test {
    erasure::ReedSolomon rs = erasure::reedsolomon_init(2, 1);
    defer rs.free();
    bool[3] valid = { false, true, true };
    erasure::RepairPlan plan;
    assert(rs.prepare_repair(&valid[0], &plan).is_ok());
    assert(plan.matches(&rs, &valid[0]));
    char original = rs.matrix.get(2, 0);
    rs.matrix.set(2, 0, (char)(original ^ 1));
    assert(!plan.matches(&rs, &valid[0]));
    rs.matrix.set(2, 0, original);
    assert(plan.matches(&rs, &valid[0]));
}
