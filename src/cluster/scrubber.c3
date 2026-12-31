// Module: caisson::cluster
// Background bit-rot integrity scrubber and automated Reed-Solomon auto-healing.
//
// Part of the Caisson distributed object storage engine.

module caisson::cluster;

import std::core::mem;
import caisson::core;
import caisson::hash;
import caisson::erasure;

struct ScrubberMetrics {
    ulong stripes_scanned;
    ulong corrupt_shards_detected;
    ulong shards_repaired;
    ulong scan_duration_ms;
    ulong repair_plans_built;
    ulong repair_plan_reuses;
}

struct Scrubber {
    ScrubberMetrics metrics;
    bool is_running;
    erasure::RepairPlan repair_plan;
}

fn Scrubber scrubber_init() {
    return (Scrubber){
        .metrics = (ScrubberMetrics){
            .stripes_scanned = 0,
            .corrupt_shards_detected = 0,
            .shards_repaired = 0,
            .scan_duration_ms = 0,
            .repair_plans_built = 0,
            .repair_plan_reuses = 0
        },
        .is_running = false,
        .repair_plan = (erasure::RepairPlan){ .ready = false }
    };
}

// Scans an in-memory stripe, verifies each shard against expected CRC32C,
// and auto-heals corrupted shards using the Reed-Solomon engine.
fn core::Result Scrubber.scrub_stripe(
    &this,
    erasure::ReedSolomon* rs,
    char** shards,
    uint* expected_crcs,
    bool* out_repaired,
    usz shard_size
) {
    if (rs == null || shards == null || expected_crcs == null || shard_size == 0
        || (sz)shard_size <= 0 || !rs.is_valid() || !rs.buffers_present(shards)) {
        return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid arguments to scrubber");
    }

    uint total = rs.total_shards;
    bool[32] shard_valid;
    bool[32] was_corrupt;
    uint healthy_count = 0;

    this.metrics.stripes_scanned++;

    for (uint i = 0; i < total; i++) {
        uint computed = hash::crc32c_calculate(shards[i], shard_size);
        if (computed == expected_crcs[i]) {
            shard_valid[i] = true;
            was_corrupt[i] = false;
            healthy_count++;
        } else {
            shard_valid[i] = false;
            was_corrupt[i] = true;
            this.metrics.corrupt_shards_detected++;
        }
    }

    if (healthy_count == total) {
        if (out_repaired != null) {
            for (uint i = 0; i < total; i++) out_repaired[i] = false;
        }
        return core::result_ok();
    }

    if (healthy_count < rs.data_shards) {
        return core::result_err(core::StorageError.UNRECOVERABLE_STRIPE,
                                "Too many corrupted shards to repair stripe");
    }

    // Stage only missing/corrupt shards. Healthy buffers are read-only
    // inputs to reconstruction; do not publish partial repairs.
    char*[32] candidate;
    for (uint i = 0; i < total; i++) {
        candidate[i] = was_corrupt[i] ? null : shards[i];
    }
    defer {
        for (uint i = 0; i < total; i++) {
            if (was_corrupt[i] && candidate[i] != null) mem::free(candidate[i]);
        }
    }

    for (uint i = 0; i < total; i++) {
        if (was_corrupt[i]) {
            candidate[i] = (char*)mem::malloc((sz)shard_size);
            if (candidate[i] == null) {
                return core::result_err(core::StorageError.OUT_OF_MEMORY, "Repair buffer unavailable");
            }
        }
    }

    // Adjacent stripes often lose the same drive. Reuse only an exact
    // generator/mask match, never just the shard counts.
    if (this.repair_plan.matches(rs, &shard_valid[0])) {
        this.metrics.repair_plan_reuses++;
    } else {
        core::Result prepared = rs.prepare_repair(&shard_valid[0], &this.repair_plan);
        if (prepared.is_err()) return prepared;
        this.metrics.repair_plans_built++;
    }
    core::Result rec_res = this.repair_plan.apply(&candidate[0], &shard_valid[0], shard_size);
    if (rec_res.is_err()) return rec_res;

    // Expected CRCs are inputs from the caller, not repair outputs. Validate
    // the entire staged result before changing any original bytes or flags.
    for (uint i = 0; i < total; i++) {
        if (!shard_valid[i] || hash::crc32c_calculate(candidate[i], shard_size) != expected_crcs[i]) {
            return core::result_err(core::StorageError.CHECKSUM_MISMATCH,
                                    "Reconstructed stripe did not match expected checksums");
        }
    }

    for (uint i = 0; i < total; i++) {
        if (was_corrupt[i]) {
            mem::copy(shards[i], candidate[i], (sz)shard_size);
            this.metrics.shards_repaired++;
        }
        if (out_repaired != null) out_repaired[i] = was_corrupt[i];
    }

    return core::result_ok();
}
