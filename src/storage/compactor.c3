// Verified historical WAL scan and atomic hint publication.
// The original data log is never rewritten or deleted by this operation.
module caisson::storage;

import libc;
import std::core::mem;
import caisson::core;

extern fn int mkstemp(char* path);
extern fn libc::CFile fdopen(int fd, ZString mode);
extern fn int close(int fd);
extern fn int rename(char* source, char* destination);
extern fn int unlink(char* path);

struct Compactor {
    ulong bytes_reclaimed; // Logical obsolete bytes; no physical reclamation.
    ulong records_compacted;
}

fn Compactor compactor_init() {
    return (Compactor){ .bytes_reclaimed = 0, .records_compacted = 0 };
}

fn core::Result Compactor.compact_file(&this, Bitcask* storage, uint file_id) {
    if (storage == null || storage.active_file == null) {
        return core::result_err(core::StorageError.CLOSED, "Storage engine not open");
    }
    if (file_id >= storage.active_file_id) return core::result_ok();

    char[280] data_path;
    format_file_path(&storage.dir_path[0], storage.dir_path_len, file_id, "data", &data_path[0]);
    libc::CFile fp = libc::fopen((ZString)&data_path[0], "rb");
    if (fp == null) return core::result_err(core::StorageError.NOT_FOUND, "Data file does not exist");
    defer libc::fclose(fp);

    char[280] hint_path;
    format_file_path(&storage.dir_path[0], storage.dir_path_len, file_id, "hint", &hint_path[0]);
    char[300] stage_path;
    usz prefix_len = 0;
    while (hint_path[prefix_len] != '\0') prefix_len++;
    String suffix = ".stage-XXXXXX";
    mem::copy(&stage_path[0], &hint_path[0], (sz)prefix_len);
    mem::copy(&stage_path[prefix_len], suffix.ptr, (sz)suffix.len);
    stage_path[prefix_len + suffix.len] = '\0';
    int fd = mkstemp(&stage_path[0]);
    if (fd < 0) return core::result_err(core::StorageError.IO_ERROR, "Could not create hint stage");
    bool published = false;
    defer {
        if (!published) unlink(&stage_path[0]);
    }
    libc::CFile staged = fdopen(fd, "wb");
    if (staged == null) {
        close(fd);
        return core::result_err(core::StorageError.IO_ERROR, "Could not open hint stage");
    }
    defer {
        if (staged != null) libc::fclose(staged);
    }

    ulong offset = 0;
    ulong obsolete_bytes = 0;
    ulong live_records = 0;
    while (true) {
        VerifiedWalRecord record;
        core::Result status = read_verified_wal_record(fp, offset, &record);
        if (status.code == core::StorageError.EOF_REACHED) break;
        if (status.is_err()) return status;
        String key = (String)record.key_buf[0:(usz)record.header.key_size];
        KeyDirEntry* entry = storage.keydir.get(key);
        if (record.header.is_deleted == 0 && entry != null &&
            entry.file_id == file_id && entry.val_pos == record.value_pos) {
            HintHeader hint = {
                .timestamp = record.header.timestamp,
                .key_size = record.header.key_size,
                .val_size = record.header.val_size,
                .val_pos = record.value_pos
            };
            char[HINT_HEADER_SIZE] encoded;
            serialize_hint_header(hint, &encoded[0]);
            if (libc::fwrite(&encoded[0], 1, HINT_HEADER_SIZE, staged) != HINT_HEADER_SIZE ||
                (key.len > 0 && libc::fwrite(key.ptr, 1, key.len, staged) != key.len)) {
                return core::result_err(core::StorageError.IO_ERROR, "Could not write complete hint");
            }
            live_records++;
        } else {
            obsolete_bytes += record.next_offset - offset;
        }
        offset = record.next_offset;
    }

    if (libc::fflush(staged) != 0) return core::result_err(core::StorageError.IO_ERROR, "Could not flush hint stage");
    int close_status = libc::fclose(staged);
    staged = null;
    if (close_status != 0 || rename(&stage_path[0], &hint_path[0]) != 0) {
        return core::result_err(core::StorageError.IO_ERROR, "Could not publish verified hint stage");
    }
    published = true;
    this.records_compacted += live_records;
    this.bytes_reclaimed += obsolete_bytes;
    return core::result_ok();
}
