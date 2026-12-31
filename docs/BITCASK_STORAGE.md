# Bitcask storage: checked local replay and indexed reads

Caisson's native C3 storage core uses append-only log segments and an in-memory Robin Hood KeyDir. This document describes the implemented local single-writer contract. Distributed transactions, power-loss durability and production S3 security are not established by these tests.

## Records and byte order

Every `.data` segment contains a sequence of 28-byte big-endian headers followed by key bytes and value bytes:

| Offset | Bytes | Field |
|---:|---:|---|
| 0 | 4 | CRC32C (Castagnoli) of key concatenated with value |
| 4 | 8 | Timestamp in seconds |
| 12 | 4 | Key length K |
| 16 | 8 | Value length V |
| 24 | 1 | Tombstone flag, exactly 0 or 1 |
| 25 | 3 | Reserved, zero |
| 28 | K + V | Key and value payload |

The current KeyDir stores at most 127 key bytes, not 256; the writer rejects longer keys and inconsistent value pointer/length inputs before appending. A tombstone has zero value bytes. Empty values are distinct from deletion. Record offsets must fit the signed 64-bit seek API: for each accepted record at offset o, the next offset is o + 28 + K + V.

The checksum is an integrity check, not an authentication code. It covers only key and value bytes; header structure is validated separately. An adversary or a structurally plausible change to uncovered metadata is not addressed by CRC32C.

## Restart as a deterministic reduction

Segment IDs are six-digit nonnegative integers in filenames such as `000000.data`. An existing archive must have contiguous regular segments from zero through its highest ID. Missing, malformed or nonregular segment entries fail recovery rather than silently reviving records whose intervening tombstones disappeared.

Order records by (segment ID, byte offset). Let S represent the KeyDir mapping from keys to the latest live record location. For each record r:

- Validate complete header, bounded key length, tombstone/reserved fields, seek-range arithmetic and complete payload checksum.
- If r is a live record, set S[r.key] to its segment, value offset, length and timestamp.
- If r is a tombstone, remove S[r.key] if present.

This maintains the invariant that after processing any prefix, S contains exactly the latest non-deleted record for each key in that prefix. The proof is induction on the next record: only its own key's mapping changes. Timestamps are metadata, not the replay ordering authority; adjacent updates can share a second.

Payload validation uses a 4 KiB streaming scratch buffer so record lengths do not directly allocate a value during recovery. Recovery scans all bytes once, uses expected hash-map operations per record and stores O(number of live keys) entries. Success resumes the highest segment at its verified end. Failure frees the partial index, leaves the writer closed and preserves all existing log bytes. The offline inspector can report an incomplete final record; it does not truncate or repair it automatically.

## Indexed reads

The KeyDir records exact key bytes, file ID, value offset, value length and timestamp. A read seeks back to the complete record, matches header/key metadata against the selected entry, reads the declared payload and recomputes its CRC. Corrupted or incomplete records return an error and leave the output's visible length zero; no corrupt bytes are published as a successful value. Successful reads perform one seek and consume the record header/key and payload.

Robin Hood open addressing stores each entry's probe sequence length. In insertion, an entry displaces a resident only when its current probe distance is larger; backward-shift deletion preserves probe search boundaries. The early-out condition is that an empty slot or smaller resident distance proves absence along the current probe sequence. Expected lookups are constant time under a reasonable hash distribution and bounded load; worst-case probe length is not constant. Resizing at around 70% redistributes live entries. The actual entry includes an inline 128-byte key buffer, not a 40-byte packed descriptor.

## Writer and durability boundary

Writes are sequential append operations. A record is published to the in-memory index only after checked writes and `fflush` succeed. A failed or ambiguous append closes the writer; a later reopen must re-validate the bytes rather than continue after an unknown tail. Rotation occurs before appending to a nonempty segment whose configured size limit would be exceeded; a single record may exceed the target segment size. Segment IDs cannot exceed 999999.

`fflush` is not `fsync`: the supported evidence is clean close/reopen and checked stream I/O, not a guarantee against sudden power loss. No cross-process write coordination or distributed commit protocol is asserted. Hint generation is separate from authoritative replay: the current reopen path ignores hints and verifies the original segments. The historical scanner shares the same bounded CRC validation, writes live index locations into a private staging file and renames it over the previous hint only after the entire source segment is verified and the stage is flushed/closed. Failure preserves the old hint and original data and does not publish partial counters. The obsolete-byte counter describes logical bytes that could be reclaimed by a future compactor, not bytes physically deleted. No new data segments are consolidated or removed by hint generation.

## Reproducible evidence

Run `make test` using the pinned C3 compiler, followed by `make build` and `python3 tools/check_wal_cli.py`. Native tests exercise overwrite/delete/empty values across rotated segments, a 300-key independent mutation model (300 inserts, 100 updates, 60 deletes and one 5,001-byte binary record), exact key bounds, missing segments, incomplete tails and read-time checksum rejection. The offline suite independently encodes CRC32C WAL fixtures. These are local correctness checks; `make bench` is a separate synthetic measurement, not a fixed hardware-independent throughput claim.
