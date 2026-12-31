// Module: caisson::cli
// Read-only offline verification of regular Bitcask data segments.

module caisson::cli;

import std::io;
import std::io::path;
import std::core::mem;

fn int run_scrub_command(String data_dir) {
    io::printfn("CAISSON OFFLINE WAL SCRUB: %s", data_dir);
    if (try directory = path::tnew(data_dir)) {
        if (try segments = path::ls(tmem, directory, true, true, "*.data", false, false)) {
            if (segments.len() == 0) {
                io::printn("[ERROR] No regular WAL data segments found");
                return 1;
            }
            uint failures = 0;
            for (sz i = 0; i < segments.len(); i++) {
                String segment = (String)segments.get(i);
                if (run_inspect_command(segment) != 0) failures++;
            }
            io::printfn("SCRUB SUMMARY: Segments=%d | Failed=%d", segments.len(), failures);
            return failures > 0 ? 1 : 0;
        }
    }
    io::printn("[ERROR] Could not enumerate existing WAL directory");
    return 1;
}
