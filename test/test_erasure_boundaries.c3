module test_erasure_boundaries;

import caisson::core;
import caisson::erasure;

const usz SHARD_BYTES = 17;

fn char literal_mul(char left, char right) {
    uint a = (uint)left;
    uint b = (uint)right;
    uint product = 0;
    for (uint bit = 0; bit < 8; bit++) {
        if ((b & 1) != 0) product ^= a;
        b >>= 1;
        a <<= 1;
        if ((a & 0x100) != 0) a ^= 0x11D;
    }
    return (char)product;
}

fn char literal_inverse(char a) {
    for (uint candidate = 1; candidate < 256; candidate++) {
        if (literal_mul(a, (char)candidate) == 1) return (char)candidate;
    }
    return 0;
}

fn void verify_geometry(uint k, uint m, uint* recovered, uint* rejected, uint* compared) {
    uint n = k + m;
    erasure::ReedSolomon rs = erasure::reedsolomon_init(k, m);
    defer rs.free();

    char[153] original;
    char[153] working;
    char*[9] shards;
    bool[9] present;

    for (uint i = 0; i < n; i++) {
        shards[i] = &working[(usz)i * SHARD_BYTES];
        for (usz j = 0; j < SHARD_BYTES; j++) {
            working[(usz)i * SHARD_BYTES + j] = (char)(((usz)i * 61 + j * 37 + (usz)k * 11 + (usz)m) & 255);
        }
    }
    assert(rs.encode(&shards[0], SHARD_BYTES).is_ok());
    // Compare parity with a literal polynomial-based Cauchy product.
    for (uint p = 0; p < m; p++) {
        for (usz j = 0; j < SHARD_BYTES; j++) {
            char expected = 0;
            for (uint d = 0; d < k; d++) {
                char coefficient = literal_inverse((char)(p ^ (m + d)));
                expected ^= literal_mul(coefficient, working[(usz)d * SHARD_BYTES + j]);
            }
            assert(working[(usz)(k + p) * SHARD_BYTES + j] == expected);
        }
    }
    for (usz i = 0; i < (usz)n * SHARD_BYTES; i++) original[i] = working[i];

    for (uint mask = 0; mask < (1u << n); mask++) {
        uint lost = 0;
        for (uint i = 0; i < n; i++) {
            present[i] = (mask & (1u << i)) == 0;
            if (!present[i]) lost++;
            for (usz j = 0; j < SHARD_BYTES; j++) {
                usz at = (usz)i * SHARD_BYTES + j;
                working[at] = present[i] ? original[at] : (char)0xA5;
            }
        }
        core::Result result = rs.reconstruct(&shards[0], &present[0], SHARD_BYTES);
        if (lost > m) {
            assert(result.code == core::StorageError.UNRECOVERABLE_STRIPE);
            (*rejected)++;
            for (uint i = 0; i < n; i++) {
                bool expected = (mask & (1u << i)) == 0;
                assert(present[i] == expected);
                for (usz j = 0; j < SHARD_BYTES; j++) {
                    usz at = (usz)i * SHARD_BYTES + j;
                    assert(working[at] == (expected ? original[at] : (char)0xA5));
                }
            }
        } else {
            assert(result.is_ok());
            (*recovered)++;
            for (uint i = 0; i < n; i++) {
                assert(present[i], "Every recovered shard must be marked present");
                for (usz j = 0; j < SHARD_BYTES; j++) {
                    usz at = (usz)i * SHARD_BYTES + j;
                    assert(working[at] == original[at]);
                    (*compared)++;
                }
            }
        }
    }
}

fn void test_all_small_erasure_masks() @test {
    uint recovered = 0;
    uint rejected = 0;
    uint compared = 0;
    for (uint k = 2; k <= 6; k++) {
        for (uint m = 1; m <= 3; m++) {
            verify_geometry(k, m, &recovered, &rejected, &compared);
        }
    }
    assert(recovered == 500);
    assert(rejected == 1236);
    assert(compared == 62203);
}

fn void test_encode_invalid_buffer_leaves_parity_unchanged() @test {
    erasure::ReedSolomon rs = erasure::reedsolomon_init(2, 2);
    defer rs.free();
    char[4] first = { 1, 2, 3, 4 };
    char[4] parity1 = { 0xA5, 0xA5, 0xA5, 0xA5 };
    char[4] parity2 = { 0xC3, 0xC3, 0xC3, 0xC3 };
    char*[4] shards = { &first[0], null, &parity1[0], &parity2[0] };
    core::Result result = rs.encode(&shards[0], 4);
    assert(result.code == core::StorageError.INVALID_ARGUMENT);
    for (uint i = 0; i < 4; i++) {
        assert(parity1[i] == 0xA5 && parity2[i] == 0xC3);
    }
}

fn void test_invalid_stripe_geometry() @test {
    erasure::ReedSolomon invalid = erasure::reedsolomon_init(32, 1);
    defer invalid.free();
    assert(invalid.total_shards == 0);
}

fn void test_reconstruct_invalid_destination_preserves_flags() @test {
    erasure::ReedSolomon rs = erasure::reedsolomon_init(2, 1);
    defer rs.free();
    char[4] first = { 1, 2, 3, 4 };
    char[4] second = { 5, 6, 7, 8 };
    char*[3] shards = { &first[0], &second[0], null };
    bool[3] present = { true, true, false };
    core::Result result = rs.reconstruct(&shards[0], &present[0], 4);
    assert(result.code == core::StorageError.INVALID_ARGUMENT);
    assert(present[0] && present[1] && !present[2]);
    assert(first[0] == 1 && second[3] == 8);
}


fn void test_repair_plan_reuses_coefficients_across_distinct_stripes() @test {
    erasure::ReedSolomon rs = erasure::reedsolomon_init(6, 3);
    defer rs.free();
    bool[9] mask = { false, true, false, true, true, true, true, false, true };
    erasure::RepairPlan plan;
    assert(rs.prepare_repair(&mask[0], &plan).is_ok());
    assert(plan.matches(&rs, &mask[0]));

    char[153] original;
    char[153] working;
    char*[9] shards;
    bool[9] present;
    uint compared = 0;
    for (uint trial = 0; trial < 32; trial++) {
        for (uint i = 0; i < 9; i++) {
            shards[i] = &working[(usz)i * SHARD_BYTES];
            for (usz j = 0; j < SHARD_BYTES; j++) {
                working[(usz)i * SHARD_BYTES + j] =
                    (char)(((usz)i * 71 + j * 43 + (usz)trial * 19) & 255);
            }
            present[i] = mask[i];
        }
        assert(rs.encode(&shards[0], SHARD_BYTES).is_ok());
        for (uint i = 0; i < 9; i++) {
            for (usz j = 0; j < SHARD_BYTES; j++) {
                usz at = (usz)i * SHARD_BYTES + j;
                original[at] = working[at];
                if (!present[i]) working[at] = 0xA5;
            }
        }
        assert(plan.apply(&shards[0], &present[0], SHARD_BYTES).is_ok());
        for (uint i = 0; i < 9; i++) {
            assert(present[i]);
            for (usz j = 0; j < SHARD_BYTES; j++) {
                usz at = (usz)i * SHARD_BYTES + j;
                assert(working[at] == original[at]);
                compared++;
            }
        }
    }
    assert(compared == 4896);
}

fn void test_repair_plan_rejects_stale_mask_before_mutating() @test {
    erasure::ReedSolomon rs = erasure::reedsolomon_init(2, 1);
    defer rs.free();
    bool[3] mask = { false, true, true };
    erasure::RepairPlan plan;
    assert(rs.prepare_repair(&mask[0], &plan).is_ok());
    char[4] first = { 0xA5, 0xA5, 0xA5, 0xA5 };
    char[4] second = { 5, 6, 7, 8 };
    char[4] parity = { 0xC3, 0xC3, 0xC3, 0xC3 };
    char*[3] shards = { &first[0], &second[0], &parity[0] };
    bool[3] stale = { true, false, true };
    assert(!plan.matches(&rs, &stale[0]));
    assert(plan.apply(&shards[0], &stale[0], 4).code == core::StorageError.INVALID_ARGUMENT);
    assert(stale[0] && !stale[1] && stale[2]);
    for (uint i = 0; i < 4; i++) {
        assert(first[i] == 0xA5 && second[i] == (char)(5 + i) && parity[i] == 0xC3);
    }
    bool[3] excessive = { false, false, true };
    assert(rs.prepare_repair(&excessive[0], &plan).code ==
        core::StorageError.UNRECOVERABLE_STRIPE);
    assert(!plan.ready);
    assert(plan.apply(&shards[0], &mask[0], 4).code == core::StorageError.INVALID_ARGUMENT);
}
