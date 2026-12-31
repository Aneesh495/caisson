// Bounded streaming record verification shared by restart and hint generation.
module caisson::storage;

import libc;
import caisson::core;
import caisson::hash;

struct VerifiedWalRecord {
    RecordHeader header;
    char[128] key_buf;
    ulong value_pos;
    ulong next_offset;
}

// A successful result identifies exactly one CRC-verified record. EOF is
// distinct from truncation; lengths never allocate payload-sized buffers.
fn core::Result read_verified_wal_record(libc::CFile fp, ulong offset, VerifiedWalRecord* record) {
    char[RECORD_HEADER_SIZE] hdr_buf;
    usz n = libc::fread(&hdr_buf[0], 1, RECORD_HEADER_SIZE, fp);
    if (n == 0 && libc::feof(fp) != 0) return core::result_err(core::StorageError.EOF_REACHED, "End of WAL segment");
    if (n != RECORD_HEADER_SIZE) return core::result_err(core::StorageError.CORRUPTED_DATA, "Incomplete WAL header");
    RecordHeader hdr = deserialize_record_header(&hdr_buf[0]);
    if (hdr.key_size > MAX_KEY_BYTES || hdr.is_deleted > 1 ||
        (hdr.is_deleted == 1 && hdr.val_size != 0) ||
        hdr_buf[25] != 0 || hdr_buf[26] != 0 || hdr_buf[27] != 0) {
        return core::result_err(core::StorageError.CORRUPTED_DATA, "Invalid WAL record shape");
    }
    ulong prefix = (ulong)RECORD_HEADER_SIZE + (ulong)hdr.key_size;
    if (offset > MAX_FILE_OFFSET - prefix || hdr.val_size > MAX_FILE_OFFSET - offset - prefix) {
        return core::result_err(core::StorageError.CORRUPTED_DATA, "WAL record exceeds seek range");
    }
    if (hdr.key_size > 0 && libc::fread(&record.key_buf[0], 1, (usz)hdr.key_size, fp) != (usz)hdr.key_size) {
        return core::result_err(core::StorageError.CORRUPTED_DATA, "Incomplete WAL key");
    }
    uint crc = hdr.key_size > 0 ? hash::crc32c_calculate(&record.key_buf[0], (usz)hdr.key_size) : 0;
    char[4096] value_buf;
    ulong remaining = hdr.val_size;
    while (remaining > 0) {
        usz take = remaining > 4096 ? 4096 : (usz)remaining;
        if (libc::fread(&value_buf[0], 1, take, fp) != take) {
            return core::result_err(core::StorageError.CORRUPTED_DATA, "Incomplete WAL payload");
        }
        crc = hash::crc32c_update(crc, &value_buf[0], take);
        remaining -= (ulong)take;
    }
    if (crc != hdr.checksum) return core::result_err(core::StorageError.CHECKSUM_MISMATCH, "WAL record checksum mismatch");
    record.header = hdr;
    record.value_pos = offset + prefix;
    record.next_offset = offset + prefix + hdr.val_size;
    return core::result_ok();
}
