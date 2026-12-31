// Read-only finite-field coefficient inspection for a declared erasure mask.
module caisson::cli;

import std::io;
import caisson::core;
import caisson::erasure;

fn uint parse_repair_dimension(String text) {
    if (text.len == 0 || text.len > 2) return 0;
    uint value = 0;
    for (usz i = 0; i < text.len; i++) {
        if (text[i] < '0' || text[i] > '9') return 0;
        value = value * 10 + (uint)(text[i] - '0');
    }
    return value <= 32 ? value : 0;
}

fn int run_repair_plan_command(String[] args) {
    if (args.len != 5) {
        io::printn("[ERROR] Usage: caisson repair-plan K M mask (1=present, 0=missing)");
        return 1;
    }
    uint k = parse_repair_dimension(args[2]);
    uint m = parse_repair_dimension(args[3]);
    if (k == 0 || m == 0 || k + m > core::MAX_SHARDS_PER_STRIPE ||
        args[4].len != (usz)(k + m)) {
        io::printn("[ERROR] Invalid geometry or mask length");
        return 1;
    }
    bool[32] present;
    for (uint i = 0; i < k + m; i++) {
        char bit = args[4][i];
        if (bit != '0' && bit != '1') {
            io::printn("[ERROR] Mask must contain only 0 and 1");
            return 1;
        }
        present[i] = bit == '1';
    }
    erasure::ReedSolomon rs = erasure::reedsolomon_init(k, m);
    defer rs.free();
    erasure::RepairPlan plan;
    core::Result result = rs.prepare_repair(&present[0], &plan);
    if (result.is_err()) {
        io::printfn("[ERROR] %s", result.message);
        return 1;
    }
    io::printfn("PLAN data=%d parity=%d", k, m);
    for (uint column = 0; column < k; column++) {
        io::printfn("SURVIVOR %d %d", column, plan.survivor[column]);
    }
    for (uint target = 0; target < k + m; target++) {
        if (present[target]) continue;
        for (uint column = 0; column < k; column++) {
            io::printfn("COEFFICIENT %d %d %d", target, column,
                        (uint)plan.coefficients[target * 32 + column]);
        }
    }
    return 0;
}
