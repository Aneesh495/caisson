// Module: caisson::storage
// Bitcask log-structured merge storage engine with append-only WAL and KeyDir indexing.
//
// Part of the Caisson distributed object storage engine.

module caisson::storage;

import libc;
import std::core::mem;
import std::io::path;
import caisson::core;
import caisson::hash;

extern fn int mkdir(char* path, int mode);

struct Bitcask {
    char[256] dir_path;
    usz dir_path_len;
    uint active_file_id;
    libc::CFile active_file;
    ulong active_offset;
    ulong max_file_size;
    KeyDir keydir;
    ulong total_writes;
    ulong total_reads;
    core::Result open_status;
}

// Builds file path: "<dir>/<file_id:06d>.<ext>"
fn void format_file_path(
    char* dir,
    usz dir_len,
    uint file_id,
    String ext,
    char* out_path
) {
    mem::copy(out_path, dir, (sz)dir_len);
    usz idx = dir_len;
    if (idx > 0 && out_path[idx - 1] != '/') {
        out_path[idx++] = '/';
    }

    // Format 6-digit zero-padded file ID
    uint divisor = 100000;
    uint temp_id = file_id;
    for (int i = 0; i < 6; i++) {
        uint digit = temp_id / divisor;
        out_path[idx++] = (char)('0' + digit);
        temp_id %= divisor;
        divisor /= 10;
    }

    out_path[idx++] = '.';
    for (usz i = 0; i < ext.len; i++) {
        out_path[idx++] = ext[i];
    }
    out_path[idx] = '\0';
}

// The on-disk segment names and seek API use finite, explicit domains.
const uint MAX_DATA_FILE_ID = 999999;
const ulong MAX_FILE_OFFSET = 0x7fffffffffffffff;

// Read a complete record into bounded scratch space, validate the CRC, and
// only then apply its index effect. Segment order, then offset, is recency.
fn core::Result Bitcask.replay_segment(&this, uint file_id) {
    char[280] file_path;
    format_file_path(&this.dir_path[0], this.dir_path_len, file_id, "data", &file_path[0]);
    libc::CFile fp = libc::fopen((ZString)&file_path[0], "rb");
    if (fp == null) return core::result_err(core::StorageError.IO_ERROR, "Cannot read WAL segment");
    defer libc::fclose(fp);
    ulong offset = 0;
    char[RECORD_HEADER_SIZE] hdr_buf;
    char[128] key_buf;
    char[4096] value_buf;
    while (true) {
        usz n = libc::fread(&hdr_buf[0], 1, RECORD_HEADER_SIZE, fp);
        if (n == 0 && libc::feof(fp) != 0) {
            this.active_offset = offset;
            return core::result_ok();
        }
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
        if (hdr.key_size > 0 && libc::fread(&key_buf[0], 1, (usz)hdr.key_size, fp) != (usz)hdr.key_size) {
            return core::result_err(core::StorageError.CORRUPTED_DATA, "Incomplete WAL key");
        }
        uint crc = hdr.key_size > 0 ? hash::crc32c_calculate(&key_buf[0], (usz)hdr.key_size) : 0;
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
        String key = (String)key_buf[0:(usz)hdr.key_size];
        if (hdr.is_deleted == 1) {
            this.keydir.delete(key);
        } else if (!this.keydir.put(key, file_id, offset + prefix, hdr.val_size, hdr.timestamp)) {
            return core::result_err(core::StorageError.INTERNAL_ERROR, "Could not reconstruct WAL index");
        }
        offset += prefix + hdr.val_size;
    }
}

fn core::Result Bitcask.recover(&this, String directory_name) {
    if (try directory = path::tnew(directory_name)) {
        // Include non-regular matching names in the first listing; a missing
        // segment is not an empty archive or a license to resurrect keys.
        if (try all_segments = path::ls(tmem, directory, false, false, "*.data", false, false)) {
            if (try regular = path::ls(tmem, directory, true, true, "*.data", false, false)) {
                if (all_segments.len() != regular.len()) {
                    return core::result_err(core::StorageError.CORRUPTED_DATA, "Non-regular WAL segment");
                }
                uint highest = 0;
                for (sz i = 0; i < regular.len(); i++) {
                    if (!path::is_file(regular.get(i))) {
                        return core::result_err(core::StorageError.CORRUPTED_DATA, "Non-file WAL segment");
                    }
                    String full = (String)regular.get(i);
                    usz start = full.len;
                    while (start > 0 && full[start - 1] != '/') start--;
                    if (full.len - start != 11 || full[start + 6:5] != ".data") {
                        return core::result_err(core::StorageError.CORRUPTED_DATA, "Invalid WAL segment name");
                    }
                    uint id = 0;
                    for (usz j = 0; j < 6; j++) {
                        char digit = full[start + j];
                        if (digit < '0' || digit > '9') {
                            return core::result_err(core::StorageError.CORRUPTED_DATA, "Invalid WAL segment number");
                        }
                        id = id * 10 + (uint)(digit - '0');
                    }
                    if (id > highest) highest = id;
                }
                if (regular.len() > 0) {
                    if ((usz)regular.len() != (usz)highest + 1) {
                        return core::result_err(core::StorageError.CORRUPTED_DATA, "Missing WAL segment");
                    }
                    for (uint id = 0; id <= highest; id++) {
                        core::Result status = this.replay_segment(id);
                        if (status.is_err()) return status;
                    }
                }
                this.active_file_id = highest;
                return core::result_ok();
            }
        }
    }
    return core::result_err(core::StorageError.IO_ERROR, "Cannot enumerate WAL directory");
}

fn Bitcask bitcask_open(String dir_path, ulong max_file_size) {
    Bitcask b = {};
    b.open_status = core::result_err(core::StorageError.CLOSED, "Storage engine not open");
    if (dir_path.len == 0 || dir_path.len >= b.dir_path.len) {
        b.open_status = core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid data directory length");
        return b;
    }
    for (usz i = 0; i < dir_path.len; i++) {
        if (dir_path[i] == '\0') {
            b.open_status = core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid data directory");
            return b;
        }
    }
    b.dir_path_len = dir_path.len;
    mem::copy(&b.dir_path[0], dir_path.ptr, (sz)dir_path.len);
    b.dir_path[dir_path.len] = '\0';
    b.max_file_size = max_file_size > 0 ? max_file_size : (64 * 1024 * 1024);
    b.keydir = keydir_init(1024);

    // The configured local directory is single-writer. Never append before
    // every existing segment has passed exact streaming verification.
    mkdir(&b.dir_path[0], 0o755);
    b.open_status = b.recover(dir_path);
    if (b.open_status.is_err()) {
        b.keydir.free();
        return b;
    }
    char[280] file_path;
    format_file_path(&b.dir_path[0], b.dir_path_len, b.active_file_id, "data", &file_path[0]);
    b.active_file = libc::fopen((ZString)&file_path[0], "a+b");
    if (b.active_file == null || libc::fseek(b.active_file, 0, 2) != 0 ||
        libc::ftell(b.active_file) != (long)b.active_offset) {
        if (b.active_file != null) libc::fclose(b.active_file);
        b.active_file = null;
        b.keydir.free();
        b.open_status = core::result_err(core::StorageError.IO_ERROR, "Cannot resume verified WAL segment");
    }
    return b;
}

fn void Bitcask.close(&this) {
    if (this.active_file != null) {
        libc::fflush(this.active_file);
        libc::fclose(this.active_file);
        this.active_file = null;
    }
    this.keydir.free();
}

fn core::Result Bitcask.fail_write(&this, String message) {
    // An ambiguous or short append poisons the current writer. Preserve the
    // bytes for inspection; the next open must independently validate them.
    if (this.active_file != null) libc::fclose(this.active_file);
    this.active_file = null;
    this.open_status = core::result_err(core::StorageError.IO_ERROR, message);
    return this.open_status;
}

fn core::Result Bitcask.rotate_file(&this) {
    if (this.active_file_id == MAX_DATA_FILE_ID) {
        return core::result_err(core::StorageError.CAPACITY_EXCEEDED, "WAL segment ID exhausted");
    }
    if (this.active_file == null) return core::result_err(core::StorageError.CLOSED, "Storage engine not open");
    if (libc::fflush(this.active_file) != 0) return this.fail_write("Failed to flush previous segment");
    int closed = libc::fclose(this.active_file);
    this.active_file = null;
    if (closed != 0) return this.fail_write("Failed to close previous segment");
    uint next_id = this.active_file_id + 1;
    char[280] file_path;
    format_file_path(&this.dir_path[0], this.dir_path_len, next_id, "data", &file_path[0]);
    this.active_file = libc::fopen((ZString)&file_path[0], "a+b");
    if (this.active_file == null || libc::fseek(this.active_file, 0, 2) != 0 || libc::ftell(this.active_file) != 0) {
        return this.fail_write("Cannot create empty next WAL segment");
    }
    this.active_file_id = next_id;
    this.active_offset = 0;
    return core::result_ok();
}

fn core::Result Bitcask.append_record(&this, String key, char* val_data, usz val_len, bool tombstone) {
    if (this.active_file == null) return core::result_err(core::StorageError.CLOSED, "Storage engine not open");
    if (key.len > MAX_KEY_BYTES || (val_len > 0 && val_data == null)) {
        return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid key or value");
    }
    ulong prefix = (ulong)RECORD_HEADER_SIZE + (ulong)key.len;
    if ((ulong)val_len > MAX_FILE_OFFSET - prefix) {
        return core::result_err(core::StorageError.CAPACITY_EXCEEDED, "Record exceeds seek range");
    }
    ulong record_total = prefix + (ulong)val_len;
    if (this.active_offset > 0 &&
        (record_total > this.max_file_size || this.active_offset > this.max_file_size - record_total ||
         this.active_offset > MAX_FILE_OFFSET - record_total)) {
        core::Result rotated = this.rotate_file();
        if (rotated.is_err()) return rotated;
    }

    long now = core::current_time_seconds();
    uint crc = key.len > 0 ? hash::crc32c_calculate(key.ptr, key.len) : 0;
    if (val_len > 0) crc = hash::crc32c_update(crc, val_data, val_len);
    RecordHeader header = {
        .checksum = crc, .timestamp = now, .key_size = (uint)key.len,
        .val_size = (ulong)val_len, .is_deleted = tombstone ? 1 : 0
    };
    char[RECORD_HEADER_SIZE] hdr_buf;
    serialize_record_header(header, &hdr_buf[0]);
    if (libc::fwrite(&hdr_buf[0], 1, RECORD_HEADER_SIZE, this.active_file) != RECORD_HEADER_SIZE ||
        (key.len > 0 && libc::fwrite(key.ptr, 1, key.len, this.active_file) != key.len) ||
        (val_len > 0 && libc::fwrite(val_data, 1, val_len, this.active_file) != val_len) ||
        libc::fflush(this.active_file) != 0) {
        return this.fail_write("Incomplete or unflushed WAL append");
    }

    if (tombstone) {
        this.keydir.delete(key);
    } else if (!this.keydir.put(key, this.active_file_id, this.active_offset + prefix, (ulong)val_len, now)) {
        return this.fail_write("Could not update the WAL index");
    }
    this.active_offset += record_total;
    this.total_writes++;
    return core::result_ok();
}

fn core::Result Bitcask.put(&this, String key, char* val_data, usz val_len) {
    return this.append_record(key, val_data, val_len, false);
}

// Retrieve the current verified index location. The index is never exposed
// after a failed open or ambiguous append.
fn core::Result Bitcask.get(&this, String key, core::Buffer* out_val) {
    if (out_val == null || key.len > MAX_KEY_BYTES) return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid read");
    out_val.clear();
    if (this.active_file == null) return core::result_err(core::StorageError.CLOSED, "Storage engine not open");
    KeyDirEntry* entry = this.keydir.get(key);
    if (entry == null) return core::result_err(core::StorageError.NOT_FOUND, "Key does not exist in storage");

    char[280] file_path;
    format_file_path(&this.dir_path[0], this.dir_path_len, entry.file_id, "data", &file_path[0]);
    libc::CFile fp = libc::fopen((ZString)&file_path[0], "rb");
    if (fp == null) return core::result_err(core::StorageError.IO_ERROR, "Failed to open data file for reading");
    defer libc::fclose(fp);

    // Resolve the complete record, not merely its value. Replay validates
    // old bytes once; this check prevents later media damage from escaping.
    ulong prefix = (ulong)RECORD_HEADER_SIZE + (ulong)key.len;
    if (entry.val_pos < prefix || entry.val_pos > MAX_FILE_OFFSET ||
        entry.val_size > MAX_FILE_OFFSET - entry.val_pos ||
        libc::fseek(fp, (long)(entry.val_pos - prefix), 0) != 0) {
        return core::result_err(core::StorageError.CORRUPTED_DATA, "Invalid indexed record offset");
    }
    char[RECORD_HEADER_SIZE] hdr_buf;
    if (libc::fread(&hdr_buf[0], 1, RECORD_HEADER_SIZE, fp) != RECORD_HEADER_SIZE) {
        return core::result_err(core::StorageError.CORRUPTED_DATA, "Incomplete indexed record header");
    }
    RecordHeader hdr = deserialize_record_header(&hdr_buf[0]);
    if (hdr.key_size != key.len || hdr.val_size != entry.val_size ||
        hdr.timestamp != entry.timestamp || hdr.is_deleted != 0 ||
        hdr_buf[25] != 0 || hdr_buf[26] != 0 || hdr_buf[27] != 0) {
        return core::result_err(core::StorageError.CORRUPTED_DATA, "Indexed record metadata mismatch");
    }
    char[128] key_buf;
    if (key.len > 0 && libc::fread(&key_buf[0], 1, key.len, fp) != key.len) {
        return core::result_err(core::StorageError.CORRUPTED_DATA, "Incomplete indexed record key");
    }
    if ((String)key_buf[0:key.len] != key) {
        return core::result_err(core::StorageError.CORRUPTED_DATA, "Indexed record key mismatch");
    }

    uint computed = key.len > 0 ? hash::crc32c_calculate(&key_buf[0], key.len) : 0;
    out_val.ensure_capacity((usz)hdr.val_size);
    if (hdr.val_size > 0) {
        usz bytes_read = libc::fread(out_val.data, 1, (usz)hdr.val_size, fp);
        if (bytes_read != (usz)hdr.val_size) {
            return core::result_err(core::StorageError.CORRUPTED_DATA, "Incomplete indexed value");
        }
        computed = hash::crc32c_update(computed, out_val.data, bytes_read);
    }
    if (computed != hdr.checksum) return core::result_err(core::StorageError.CHECKSUM_MISMATCH, "Indexed record checksum mismatch");
    out_val.len = (usz)hdr.val_size;
    this.total_reads++;
    return core::result_ok();
}

fn core::Result Bitcask.delete(&this, String key) {
    if (this.active_file == null) return core::result_err(core::StorageError.CLOSED, "Storage engine not open");
    if (key.len > MAX_KEY_BYTES) return core::result_err(core::StorageError.INVALID_ARGUMENT, "Invalid key");
    if (this.keydir.get(key) == null) return core::result_err(core::StorageError.NOT_FOUND, "Key does not exist");
    return this.append_record(key, null, 0, true);
}
