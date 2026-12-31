// Module: caisson::erasure
// Systematic Reed-Solomon (K, M) erasure coding engine with Cauchy generator matrices.
//
// Part of the Caisson distributed object storage engine.

module caisson::erasure;

import caisson::core;
import caisson::math;

// Systematic Reed-Solomon encoder and reconstructor over GF(2^8).
struct ReedSolomon {
    uint data_shards;
    uint parity_shards;
    uint total_shards;
    math::Matrix matrix;
}

fn ReedSolomon reedsolomon_init(uint data_shards, uint parity_shards) {
    uint k = data_shards > 0 ? data_shards : 4;
    uint m = parity_shards > 0 ? parity_shards : 2;
    if ((ulong)k + (ulong)m > (ulong)core::MAX_SHARDS_PER_STRIPE) {
        return (ReedSolomon){ .data_shards = 0, .parity_shards = 0,
            .total_shards = 0, .matrix = math::matrix_init(0, 0) };
    }
    uint total = k + m;

    math::gf_init();

    // Construct systematic generator matrix:
    // Top K x K block is Identity matrix I_K.
    // Bottom M x K block is Cauchy matrix C.
    math::Matrix gen = math::matrix_init(total, k);

    for (uint r = 0; r < k; r++) {
        gen.set(r, r, 1);
    }

    math::Matrix cauchy = math::cauchy_matrix(m, k);
    defer cauchy.free();

    for (uint r = 0; r < m; r++) {
        for (uint c = 0; c < k; c++) {
            gen.set(k + r, c, cauchy.get(r, c));
        }
    }

    return (ReedSolomon){
        .data_shards = k,
        .parity_shards = m,
        .total_shards = total,
        .matrix = gen
    };
}

fn void ReedSolomon.free(&this) {
    this.matrix.free();
    this.data_shards = 0;
    this.parity_shards = 0;
    this.total_shards = 0;
}

// A stripe descriptor is valid only within the native storage geometry.
fn bool ReedSolomon.is_valid(this) {
    return this.data_shards > 0 && this.parity_shards > 0
        && (ulong)this.data_shards + (ulong)this.parity_shards == (ulong)this.total_shards
        && this.total_shards <= core::MAX_SHARDS_PER_STRIPE
        && this.matrix.data != null && this.matrix.rows == this.total_shards
        && this.matrix.cols == this.data_shards;
}

// All buffers must be non-null and disjoint, including writable missing shards.
// Length and non-overlap remain caller preconditions for this pointer API.
fn bool ReedSolomon.buffers_present(this, char** shards) {
    for (uint i = 0; i < this.total_shards; i++) {
        if (shards[i] == null) return false;
    }
    return true;
}

// Encodes K data shards into M parity shards.
// shards array must have size K + M, with shards[0..K-1] pointing to input data
// and shards[K..K+M-1] pointing to pre-allocated parity buffers of shard_size bytes.
fn core::Result ReedSolomon.encode(this, char** shards, usz shard_size) {
    if (!this.is_valid() || shards == null || shard_size == 0 || !this.buffers_present(shards)) {
        return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid shard buffers");
    }

    uint k = this.data_shards;
    uint m = this.parity_shards;

    for (uint p = 0; p < m; p++) {
        char* parity_buf = shards[k + p];
        // Zero out parity buffer prior to accumulation
        for (usz i = 0; i < shard_size; i++) {
            parity_buf[i] = 0;
        }

        uint matrix_row = k + p;
        for (uint d = 0; d < k; d++) {
            char* data_buf = shards[d];
            char factor = this.matrix.get(matrix_row, d);
            math::gf_vec_mul_add(parity_buf, data_buf, factor, shard_size);
        }
    }

    return core::result_ok();
}

// A prepared operation owns only bounded coefficients and survivor indices.
// It is independent of shard addresses and can be reused for equal erasure masks.
struct RepairPlan {
    bool ready;
    uint data_shards;
    uint total_shards;
    bool[32] present;
    uint[32] survivor;
    char[1024] coefficients;
    char[1024] generator;
}

fn bool RepairPlan.matches(&this, ReedSolomon* rs, bool* shard_present) {
    if (!this.ready || rs == null || shard_present == null || !rs.is_valid()
        || this.data_shards != rs.data_shards || this.total_shards != rs.total_shards) return false;
    for (uint i = 0; i < this.total_shards; i++) {
        if (this.present[i] != shard_present[i]) return false;
        for (uint d = 0; d < this.data_shards; d++) {
            if (this.generator[i * 32 + d] != rs.matrix.get(i, d)) return false;
        }
    }
    return true;
}

// Prepare the linear map from the first K available shards to every missing
// shard. Nothing here reads or mutates shard data or the caller's presence flags.
fn core::Result ReedSolomon.prepare_repair(this, bool* shard_present, RepairPlan* out) {
    if (out == null) {
        return core::result_err(core::StorageError.INVALID_ARGUMENT, "Null repair plan");
    }
    out.ready = false;
    if (!this.is_valid() || shard_present == null) {
        return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid repair geometry");
    }
    uint k = this.data_shards;
    uint total = this.total_shards;
    uint selected = 0;
    uint surviving = 0;
    bool all_data_present = true;
    out.data_shards = k;
    out.total_shards = total;

    for (uint i = 0; i < total; i++) {
        out.present[i] = shard_present[i];
        if (shard_present[i]) {
            surviving++;
            if (selected < k) out.survivor[selected++] = i;
        } else if (i < k) {
            all_data_present = false;
        }
        for (uint d = 0; d < k; d++) {
            out.generator[i * 32 + d] = this.matrix.get(i, d);
        }
    }
    if (surviving < k) {
        return core::result_err(core::StorageError.UNRECOVERABLE_STRIPE,
                                "Insufficient surviving shards to reconstruct stripe");
    }
    if (surviving == total) {
        out.ready = true;
        return core::result_ok();
    }
    if (all_data_present) {
        // The selected systematic rows are identity, so parity is already
        // represented in survivor coordinates.
        for (uint i = k; i < total; i++) {
            if (out.present[i]) continue;
            for (uint d = 0; d < k; d++) {
                out.coefficients[i * 32 + d] = this.matrix.get(i, d);
            }
        }
    } else {
        math::Matrix sub = math::matrix_init(k, k);
        defer sub.free();
        for (uint r = 0; r < k; r++) {
            for (uint d = 0; d < k; d++) {
                sub.set(r, d, this.matrix.get(out.survivor[r], d));
            }
        }
        math::Matrix inverse = sub.invert();
        defer inverse.free();
        if (inverse.rows == 0 || inverse.data == null) {
            return core::result_err(core::StorageError.INTERNAL_ERROR, "Singular submatrix encountered");
        }
        // Generator row times inverse maps directly from the original survivor
        // buffers. Missing parity need not depend on newly recovered data.
        for (uint i = 0; i < total; i++) {
            if (out.present[i]) continue;
            for (uint d = 0; d < k; d++) {
                char coefficient = 0;
                for (uint j = 0; j < k; j++) {
                    coefficient ^= math::gf_mul(this.matrix.get(i, j), inverse.get(j, d));
                }
                out.coefficients[i * 32 + d] = coefficient;
            }
        }
    }
    out.ready = true;
    return core::result_ok();
}

// All buffers must be non-null and disjoint, including writable destinations.
// The exact mask is checked again before any output bytes are written.
fn core::Result RepairPlan.apply(&this, char** shards, bool* shard_present, usz shard_size) {
    uint k = this.data_shards;
    uint total = this.total_shards;
    if (!this.ready || k == 0 || k >= total || total > core::MAX_SHARDS_PER_STRIPE
        || shards == null || shard_present == null || shard_size == 0) {
        return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid repair plan arguments");
    }
    for (uint i = 0; i < total; i++) {
        if (shards[i] == null || shard_present[i] != this.present[i]) {
            return core::result_err(core::StorageError.INVALID_ARGUMENT, "Repair mask or buffers changed");
        }
    }
    for (uint i = 0; i < k; i++) {
        uint selected = this.survivor[i];
        if (selected >= total || !this.present[selected]) {
            return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid selected survivor");
        }
        for (uint j = 0; j < i; j++) {
            if (this.survivor[j] == selected) {
                return core::result_err(core::StorageError.INVALID_ARGUMENT, "Duplicate selected survivor");
            }
        }
    }
    for (uint i = 0; i < total; i++) {
        if (this.present[i]) continue;
        char* dst = shards[i];
        for (usz b = 0; b < shard_size; b++) dst[b] = 0;
        for (uint d = 0; d < k; d++) {
            math::gf_vec_mul_add(dst, shards[this.survivor[d]],
                                 this.coefficients[i * 32 + d], shard_size);
        }
    }
    for (uint i = 0; i < total; i++) shard_present[i] = true;
    return core::result_ok();
}

// Compatibility entrypoint: prepare once for this stripe and apply the exact map.
fn core::Result ReedSolomon.reconstruct(this, char** shards, bool* shard_present, usz shard_size) {
    if (!this.is_valid() || shards == null || shard_present == null || shard_size == 0) {
        return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid arguments");
    }
    RepairPlan plan;
    core::Result prepared = this.prepare_repair(shard_present, &plan);
    if (prepared.is_err()) return prepared;
    return plan.apply(shards, shard_present, shard_size);
}
