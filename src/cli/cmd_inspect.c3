// Module: caisson::cli
// Read-only Bitcask record and checksum inspection.

module caisson::cli;

import libc;
import std::io;
import std::core::mem;
import caisson::core;
import caisson::hash;
import caisson::storage;

// Consume exactly the declared payload length with bounded memory.
// The checksum is chained across each chunk and across the key/value boundary.
fn bool consume_wal_payload(libc::CFile fp, ulong length, uint* crc) {
    char[4096] buffer;
    while (length > 0) {
        usz take = length > 4096 ? 4096 : (usz)length;
        usz read = libc::fread(&buffer[0], 1, take, fp);
        if (read != take) return false;
        *crc = hash::crc32c_update(*crc, &buffer[0], take);
        length -= (ulong)take;
    }
    return true;
}

fn int run_inspect_command(String path) {
    if (path.len == 0 || path.len >= 512) {
        io::printn("[ERROR] Missing or oversized WAL file path");
        return 1;
    }

    char[512] cpath;
    mem::copy(&cpath[0], path.ptr, (sz)path.len);
    cpath[path.len] = '\0';
    libc::CFile fp = libc::fopen((ZString)&cpath[0], "rb");
    if (fp == null) {
        io::printfn("[ERROR] Could not open file '%s' for inspection", path);
        return 1;
    }
    defer libc::fclose(fp);

    io::printfn("CAISSON BITCASK WAL INSPECTOR: %s", path);
    ulong offset = 0;
    uint total_records = 0;
    uint active_records = 0;
    uint tombstone_records = 0;
    uint corrupt_records = 0;
    char[storage::RECORD_HEADER_SIZE] hdr_buf;

    while (true) {
        usz r_hdr = libc::fread(&hdr_buf[0], 1, storage::RECORD_HEADER_SIZE, fp);
        if (r_hdr == 0 && libc::feof(fp) != 0) break;
        if (r_hdr != storage::RECORD_HEADER_SIZE) {
            io::printfn("[CORRUPT] Incomplete header or read failure at offset %d", offset);
            corrupt_records++;
            break;
        }

        storage::RecordHeader hdr = storage::deserialize_record_header(&hdr_buf[0]);
        if (hdr.is_deleted > 1 || (hdr.is_deleted == 1 && hdr.val_size != 0)
            || hdr_buf[25] != 0 || hdr_buf[26] != 0 || hdr_buf[27] != 0) {
            io::printfn("[CORRUPT] Invalid record shape at offset %d", offset);
            corrupt_records++;
            break;
        }

        uint computed_crc = 0;
        if (!consume_wal_payload(fp, (ulong)hdr.key_size, &computed_crc)
            || !consume_wal_payload(fp, hdr.val_size, &computed_crc)) {
            io::printfn("[CORRUPT] Incomplete payload at offset %d", offset);
            corrupt_records++;
            break;
        }
        bool ok = computed_crc == hdr.checksum;
        if (!ok) corrupt_records++;
        if (hdr.is_deleted == 1) {
            tombstone_records++;
        } else {
            active_records++;
        }
        total_records++;

        io::printfn("[offset=%d] CRC=%s KEY_BYTES=%d VAL_BYTES=%d DEL=%d",
                    offset, ok ? "OK" : "ERR", hdr.key_size, hdr.val_size, (int)hdr.is_deleted);
        offset += (ulong)storage::RECORD_HEADER_SIZE + (ulong)hdr.key_size + hdr.val_size;
    }

    io::printfn("SUMMARY: Total=%d | Active=%d | Tombstones=%d | Corrupt=%d",
                total_records, active_records, tombstone_records, corrupt_records);
    return corrupt_records > 0 ? 1 : 0;
}
