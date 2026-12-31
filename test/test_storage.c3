// Module: test_storage
// Unit tests for Bitcask storage engine, Robin Hood KeyDir, and CAS deduplication.
//
// Part of the Caisson distributed object storage engine.

module test_storage;

import libc;
import std::core::mem;
import caisson::core;
import caisson::storage;

extern fn char* mkdtemp(char* path);
extern fn int unlink(char* path);
extern fn int rmdir(char* path);

fn String fresh_storage_dir(char* buffer) {
    String pattern = "/tmp/caisson-replay-XXXXXX";
    mem::copy(buffer, pattern.ptr, (sz)pattern.len);
    buffer[pattern.len] = '\0';
    assert(mkdtemp(buffer) != null);
    return (String)buffer[0:pattern.len];
}

fn void clean_storage_dir(String path) {
    char[280] file_path;
    for (uint id = 0; id < 32; id++) {
        storage::format_file_path(path.ptr, path.len, id, "data", &file_path[0]);
        unlink(&file_path[0]);
        storage::format_file_path(path.ptr, path.len, id, "hint", &file_path[0]);
        unlink(&file_path[0]);
    }
    rmdir(path.ptr);
}

fn void test_keydir_robin_hood_operations() @test {
    storage::KeyDir kd = storage::keydir_init(8);
    defer kd.free();

    kd.put("alpha", 1, 100, 50, 1000);
    kd.put("beta", 1, 150, 60, 1001);
    kd.put("gamma", 2, 210, 70, 1002);

    assert(kd.count == 3);
    char[128] too_long;
    for (usz i = 0; i < too_long.len; i++) too_long[i] = 'q';
    assert(!kd.put((String)too_long[0:128], 0, 0, 0, 0));
    assert(kd.count == 3);

    storage::KeyDirEntry* e_alpha = kd.get("alpha");
    assert(e_alpha != null);
    assert(e_alpha.file_id == 1);
    assert(e_alpha.val_pos == 100);

    storage::KeyDirEntry* e_beta = kd.get("beta");
    assert(e_beta != null);
    assert(e_beta.val_pos == 150);

    // Test update in place
    kd.put("alpha", 3, 500, 80, 2000);
    assert(kd.count == 3);
    storage::KeyDirEntry* e_alpha2 = kd.get("alpha");
    assert(e_alpha2.val_pos == 500);

    // Test backward-shift deletion
    bool del_beta = kd.delete("beta");
    assert(del_beta == true);
    assert(kd.count == 2);
    assert(kd.get("beta") == null);
    assert(kd.get("gamma") != null);
}

fn void test_bitcask_put_get_delete_lifecycle() @test {
    char[64] dir_buffer;
    String test_dir = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(test_dir);
    storage::Bitcask bc = storage::bitcask_open(test_dir, 1024 * 1024);
    defer bc.close();

    String val1 = "Hello, Bitcask storage engine in C3!";
    core::Result put_res = bc.put("test_key_1", val1.ptr, val1.len);
    assert(put_res.is_ok());

    core::Buffer read_buf = core::buffer_init(64);
    defer read_buf.free();

    core::Result get_res = bc.get("test_key_1", &read_buf);
    assert(get_res.is_ok());
    assert(read_buf.as_string() == val1);

    // Test deletion
    core::Result del_res = bc.delete("test_key_1");
    assert(del_res.is_ok());

    core::Result get_del = bc.get("test_key_1", &read_buf);
    assert(get_del.is_err());
    assert(get_del.code == core::StorageError.NOT_FOUND);
}

fn void test_cas_deduplication() @test {
    storage::CasTable cas = storage::cas_init();

    String payload = "Identical binary payload block";
    char[128] out_key;
    usz out_klen = 0;

    bool dedup1 = cas.put(payload.ptr, payload.len, "obj_v1", &out_key[0], &out_klen);
    assert(dedup1 == false, "First insertion must be unique");

    bool dedup2 = cas.put(payload.ptr, payload.len, "obj_v2", &out_key[0], &out_klen);
    assert(dedup2 == true, "Second insertion with same content must be deduplicated");
    assert(out_klen == 6);
    String existing_key = (String)out_key[0:6];
    assert(existing_key == "obj_v1");
    assert(cas.duplicate_bytes_saved == payload.len);
}

fn void test_bitcask_restart_rotated_segments_and_tombstones() @test {
    char[64] dir_buffer;
    String directory = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(directory);
    String original = "first version of a deliberately rotated record";
    String latest = "last version of a deliberately rotated record";
    storage::Bitcask bc = storage::bitcask_open(directory, 100);
    assert(bc.put("alive", original.ptr, original.len).is_ok());
    assert(bc.put("gone", original.ptr, original.len).is_ok());
    assert(bc.put("alive", latest.ptr, latest.len).is_ok());
    assert(bc.put("empty", null, 0).is_ok());
    assert(bc.delete("gone").is_ok());
    uint last_id = bc.active_file_id;
    assert(last_id >= 2);
    bc.close();

    bc = storage::bitcask_open(directory, 100);
    defer bc.close();
    assert(bc.active_file != null);
    assert(bc.active_file_id == last_id, "reopen must resume highest segment");
    core::Buffer read_buf = core::buffer_init(64);
    defer read_buf.free();
    assert(bc.get("alive", &read_buf).is_ok(), "reopen must replay live keys");
    assert(read_buf.as_string() == latest);
    assert(bc.get("gone", &read_buf).code == core::StorageError.NOT_FOUND);
    assert(bc.get("empty", &read_buf).is_ok() && read_buf.len == 0);
    assert(bc.put("after", latest.ptr, latest.len).is_ok());
    bc.close();
    bc = storage::bitcask_open(directory, 100);
    assert(bc.get("after", &read_buf).is_ok());
    assert(read_buf.as_string() == latest);
    assert(bc.get("gone", &read_buf).code == core::StorageError.NOT_FOUND);
}

fn void test_bitcask_exact_key_bound_no_append_on_invalid_input() @test {
    char[64] dir_buffer;
    String directory = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(directory);
    storage::Bitcask bc = storage::bitcask_open(directory, 1024);
    defer bc.close();
    char[128] key;
    for (usz i = 0; i < key.len; i++) key[i] = 'x';
    String value = "v";
    assert(bc.put((String)key[0:127], value.ptr, value.len).is_ok());
    ulong offset = bc.active_offset;
    assert(bc.put((String)key[0:128], value.ptr, value.len).is_err(), "oversized key must not be silently truncated");
    assert(bc.active_offset == offset);
    assert(bc.put("missing-value", null, 1).is_err());
    assert(bc.active_offset == offset);
    core::Buffer buffer = core::buffer_init(16);
    defer buffer.free();
    assert(bc.get((String)key[0:127], &buffer).is_ok());
    assert(buffer.as_string() == value);
}

fn void test_bitcask_reopen_rejects_incomplete_tail_without_rewriting() @test {
    char[64] dir_buffer;
    String directory = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(directory);
    storage::Bitcask bc = storage::bitcask_open(directory, 1024);
    String value = "valid";
    assert(bc.put("key", value.ptr, value.len).is_ok());
    bc.close();
    char[280] file_path;
    storage::format_file_path(directory.ptr, directory.len, 0, "data", &file_path[0]);
    libc::CFile fp = libc::fopen((ZString)&file_path[0], "ab");
    assert(fp != null);
    char extra = 'x';
    assert(libc::fwrite(&extra, 1, 1, fp) == 1);
    libc::fclose(fp);
    fp = libc::fopen((ZString)&file_path[0], "rb");
    assert(fp != null);
    libc::fseek(fp, 0, 2);
    long before = libc::ftell(fp);
    libc::fclose(fp);
    bc = storage::bitcask_open(directory, 1024);
    defer bc.close();
    assert(bc.active_file == null, "incomplete tail must fail closed");
    assert(bc.put("other", value.ptr, value.len).is_err());
    fp = libc::fopen((ZString)&file_path[0], "rb");
    assert(fp != null);
    defer libc::fclose(fp);
    libc::fseek(fp, 0, 2);
    assert(libc::ftell(fp) == before);
}

// Independent storage replay controls: corrupt a valid local payload without
// changing its size and verify that the current read never returns it.
fn void test_bitcask_get_checks_current_record_crc() @test {
    char[64] dir_buffer;
    String directory = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(directory);
    storage::Bitcask bc = storage::bitcask_open(directory, 1024);
    defer bc.close();
    char[5] payload = { 'a', 0, 'b', 0, 'c' };
    assert(bc.put("binary", &payload[0], payload.len).is_ok());
    core::Buffer out = core::buffer_init(16);
    defer out.free();
    assert(bc.get("binary", &out).is_ok());
    assert(out.len == payload.len && out.data[1] == 0 && out.data[4] == 'c');
    char[280] file_path;
    storage::format_file_path(directory.ptr, directory.len, 0, "data", &file_path[0]);
    libc::CFile fp = libc::fopen((ZString)&file_path[0], "r+b");
    assert(fp != null);
    assert(libc::fseek(fp, -1, 2) == 0);
    char altered = 'd';
    assert(libc::fwrite(&altered, 1, 1, fp) == 1);
    assert(libc::fclose(fp) == 0);
    core::Result read = bc.get("binary", &out);
    assert(read.code == core::StorageError.CHECKSUM_MISMATCH, "read must not publish corrupted payload");
    assert(out.len == 0);
    bc.close();
    bc = storage::bitcask_open(directory, 1024);
    assert(bc.active_file == null);
    assert(bc.open_status.code == core::StorageError.CHECKSUM_MISMATCH);
}

fn void test_bitcask_missing_segment_does_not_create_or_repair() @test {
    char[64] dir_buffer;
    String directory = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(directory);
    char[280] file_path;
    storage::format_file_path(directory.ptr, directory.len, 2, "data", &file_path[0]);
    libc::CFile fp = libc::fopen((ZString)&file_path[0], "wb");
    assert(fp != null);
    assert(libc::fclose(fp) == 0);
    storage::Bitcask bc = storage::bitcask_open(directory, 1024);
    defer bc.close();
    assert(bc.active_file == null);
    assert(bc.open_status.code == core::StorageError.CORRUPTED_DATA);
    storage::format_file_path(directory.ptr, directory.len, 0, "data", &file_path[0]);
    fp = libc::fopen((ZString)&file_path[0], "rb");
    assert(fp == null);
}

fn String numbered_key(uint id, char* buffer) {
    buffer[0] = 'k';
    buffer[1] = (char)('0' + id / 100);
    buffer[2] = (char)('0' + (id / 10) % 10);
    buffer[3] = (char)('0' + id % 10);
    return (String)buffer[0:4];
}

fn void test_bitcask_replay_independent_mutation_model() @test {
    char[64] dir_buffer;
    String directory = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(directory);
    storage::Bitcask bc = storage::bitcask_open(directory, 2048);
    defer bc.close();
    char[4] key;
    String initial = "first";
    String changed = "changed";
    for (uint i = 0; i < 300; i++) {
        assert(bc.put(numbered_key(i, &key[0]), initial.ptr, initial.len).is_ok());
    }
    for (uint i = 0; i < 300; i += 3) {
        assert(bc.put(numbered_key(i, &key[0]), changed.ptr, changed.len).is_ok());
    }
    for (uint i = 0; i < 300; i += 5) {
        assert(bc.delete(numbered_key(i, &key[0])).is_ok());
    }
    char[5001] large;
    for (usz i = 0; i < large.len; i++) large[i] = (char)(i & 255);
    assert(bc.put("large", &large[0], large.len).is_ok());
    uint last_id = bc.active_file_id;
    assert(last_id >= 6 && last_id < 32);
    bc.close();
    bc = storage::bitcask_open(directory, 2048);
    assert(bc.active_file_id == last_id);
    assert(bc.keydir.count == 241);
    core::Buffer out = core::buffer_init(32);
    defer out.free();
    for (uint i = 0; i < 300; i++) {
        core::Result result = bc.get(numbered_key(i, &key[0]), &out);
        if (i % 5 == 0) {
            assert(result.code == core::StorageError.NOT_FOUND);
        } else {
            assert(result.is_ok());
            String expect = i % 3 == 0 ? changed : initial;
            assert(out.as_string() == expect);
        }
    }
    assert(bc.get("large", &out).is_ok());
    assert(out.len == large.len);
    for (usz i = 0; i < large.len; i++) assert(out.data[i] == large[i]);
}

fn void test_compactor_staged_verified_hint_preserves_previous_on_corruption() @test {
    char[64] dir_buffer;
    String directory = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(directory);
    storage::Bitcask bc = storage::bitcask_open(directory, 64);
    defer bc.close();
    String value = "this record intentionally exceeds the rotation target";
    assert(bc.put("seed", value.ptr, value.len).is_ok());
    assert(bc.put("next", value.ptr, value.len).is_ok());
    assert(bc.active_file_id == 1);
    storage::Compactor compact = storage::compactor_init();
    assert(compact.compact_file(&bc, 0).is_ok());
    assert(compact.records_compacted == 1 && compact.bytes_reclaimed == 0);

    char[280] hint_path;
    storage::format_file_path(directory.ptr, directory.len, 0, "hint", &hint_path[0]);
    libc::CFile hint = libc::fopen((ZString)&hint_path[0], "rb");
    assert(hint != null);
    char[32] before;
    assert(libc::fread(&before[0], 1, before.len, hint) == before.len);
    assert(libc::fclose(hint) == 0);
    storage::HintHeader header = storage::deserialize_hint_header(&before[0]);
    assert(header.key_size == 4 && header.val_pos == 32 && header.val_size == value.len);
    assert((String)before[28:4] == "seed");

    char[280] data_path;
    storage::format_file_path(directory.ptr, directory.len, 0, "data", &data_path[0]);
    libc::CFile old_data = libc::fopen((ZString)&data_path[0], "r+b");
    assert(old_data != null);
    assert(libc::fseek(old_data, -1, 2) == 0);
    char changed = 'x';
    assert(libc::fwrite(&changed, 1, 1, old_data) == 1);
    assert(libc::fclose(old_data) == 0);
    assert(compact.compact_file(&bc, 0).is_err(), "invalid segment must not replace a verified hint");
    assert(compact.records_compacted == 1 && compact.bytes_reclaimed == 0);
    hint = libc::fopen((ZString)&hint_path[0], "rb");
    assert(hint != null);
    defer libc::fclose(hint);
    char[32] after;
    assert(libc::fread(&after[0], 1, after.len, hint) == after.len);
    for (usz i = 0; i < before.len; i++) assert(before[i] == after[i]);
}

fn void test_compactor_classifies_obsolete_record_without_rewriting_data() @test {
    char[64] dir_buffer;
    String directory = fresh_storage_dir(&dir_buffer[0]);
    defer clean_storage_dir(directory);
    storage::Bitcask bc = storage::bitcask_open(directory, 64);
    defer bc.close();
    String original = "original payload intentionally forces rotation";
    String updated = "updated payload intentionally forces rotation";
    assert(bc.put("key", original.ptr, original.len).is_ok());
    assert(bc.put("key", updated.ptr, updated.len).is_ok());
    assert(bc.active_file_id == 1);
    storage::Compactor compact = storage::compactor_init();
    assert(compact.compact_file(&bc, 0).is_ok());
    assert(compact.records_compacted == 0);
    assert(compact.bytes_reclaimed == storage::RECORD_HEADER_SIZE + 3 + original.len);
    char[280] data_path;
    storage::format_file_path(directory.ptr, directory.len, 0, "data", &data_path[0]);
    libc::CFile fp = libc::fopen((ZString)&data_path[0], "rb");
    assert(fp != null);
    defer libc::fclose(fp);
    assert(libc::fseek(fp, 0, 2) == 0);
    assert(libc::ftell(fp) == (long)compact.bytes_reclaimed);
}
