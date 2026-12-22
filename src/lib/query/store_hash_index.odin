package query

import "base:intrinsics"
import "base:runtime"
import "core:hash"
import "core:math"
import "stury:lib/base/kernel"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Freestanding binary equality hash index codec (`indexes/<idx_id>.<seg_gen>.idx`), canonical
// scalar key encoder, layered base+delta probing/merging, and `Store_Join_Provider` interface
// for batched lazy SQL and `sq` joins.
//
// Invariants:
// - `freestanding_wasm32` clean: zero `core:os`, zero `context.temp_allocator`, zero mutable globals.
// - Wire integrity verified with hardware-accelerated IEEE CRC-32 (`core:hash.crc32`).
// - Every count and offset is bounds-checked before allocation on decode.
// - Keys are stored in canonical typed byte form alongside their 64-bit hash so probes verify exact
//   equality under the querying language's `Key_Mode` and resolve hash collisions cleanly.

STORE_HASH_IDX_MAGIC   :: "STDBHIDX"
STORE_HASH_IDX_VERSION :: u16(1)
STORE_HASH_KEY_MODE    :: Key_Mode{.Temporal, .Distinct_Absent, .Nan_Equal}
STORE_INDEX_MAX_DELTAS :: 16

STORE_HASH_FLAG_HAS_TEMPORAL :: u16(1 << 0)

@(private = "file")
STORE_HASH_HEADER_SIZE :: 40 // 8 magic + 2 ver + 2 flags + 8 seed + 1 key_mode + 1 unique + 2 pad + 4*4 counts
@(private = "file")
STORE_HASH_ENTRY_SIZE :: 24 // 8 hash + 4*4 offsets/lens
@(private = "file")
STORE_HASH_POSTING_SIZE :: 8 // 4 file_id + 4 record_ref
@(private = "file")
STORE_HASH_MAX_BUCKETS :: u32(1 << 26)
@(private = "file")
STORE_HASH_MAX_ENTRIES :: u32(1 << 25)
@(private = "file")
STORE_HASH_MAX_POSTINGS :: u32(1 << 26)
@(private = "file")
STORE_HASH_MAX_ARENA :: u32(1 << 29)

Store_Hash_Index_Error :: enum u8 {
	None,
	Bad_Magic,
	Unsupported_Version,
	Bad_Checksum,
	Truncated,
	Trailing_Bytes,
	Bad_Data,
	Bad_Path,
	Non_Scalar_Key,
	Unique_Violation,
	Out_Of_Memory,
}

Store_Key_Tag :: enum u8 {
	Absent       = 0,
	Null         = 1,
	False        = 2,
	True         = 3,
	Int64        = 4,  // + i64le
	NaN          = 5,
	BigInt       = 6,  // + u8(neg: 0|1) + canonical base-10 ASCII digits
	F64          = 7,  // + u64le IEEE bits (non-NaN, non-neg-zero, non-i64-integral)
	Str_Plain    = 8,  // + UTF-8 bytes
	Str_Temporal = 9,  // + u8(Date_Kind) + i64le(sec) + u32le(nsec)
	Str_Temp_Raw = 10, // + u8(Date_Kind) + UTF-8 bytes (unparseable temporal fallback)
	Bytes        = 11, // + raw bytes
}

Store_Posting :: struct {
	file_id:    u32,
	record_ref: u32,
}

Store_Hash_Entry :: struct {
	hash:     u64,
	key_off:  u32,
	key_len:  u32,
	post_off: u32,
	post_len: u32,
}

Store_Hash_Segment :: struct {
	version:   u16,
	flags:     u16,
	seed:      u64,
	key_mode:  Key_Mode,
	unique:    bool,
	buckets:   []u32, // 0 = empty; entry_idx + 1 = occupied
	entries:   []Store_Hash_Entry,
	postings:  []Store_Posting,
	key_arena: []u8,
	allocator: runtime.Allocator,
}

Store_Active_File :: struct {
	file_id:  u32,
	file_gen: u64,
}

Store_Loaded_Delta :: struct {
	meta: Store_Delta_Seg,
	seg:  ^Store_Hash_Segment, // nil when `meta.tombstone == true`
}

// --- Store Join Provider Interface (Layer 4, consumed by `lang/sql` and `lang/sq`, implemented by `stury`) ---

Store_Join_Dialect :: enum u8 {
	Sql,
	Sq,
}

Store_Join_Index_Handle :: struct {
	file_id: u32,
	idx_id:  u32,
	empty:   bool,
}

Store_Join_Col_Req :: struct {
	name:      string,
	case_fold: bool,
}

// Matched right-side rows fetched in one batch from a persistent store index.
// Caller owns every `Value` in `rows` (on caller's `Heap`) and frees `rows` and `refs` via `heap_allocator(h)`.
Store_Join_Batch_Result :: struct {
	rows: []Value,
	refs: []u32, // parallel `record_ref` for each row in `rows`
}

Store_Join_Provider :: struct {
	ctx: rawptr,

	find_index: proc(
		ctx: rawptr,
		table_name: string,
		path_expr: string,
		case_fold_path: bool,
		strict_path: bool,
		dialect: Store_Join_Dialect,
		permissive: bool,
		req_cols: []Store_Join_Col_Req,
	) -> (handle: Store_Join_Index_Handle, ok: bool),

	probe_batch: proc(
		ctx: rawptr,
		handle: Store_Join_Index_Handle,
		dialect: Store_Join_Dialect,
		h: ^Heap,
		keys: []Value,
		proj_cols: []string,
	) -> (res: Store_Join_Batch_Result, status: Status),

	load_table: proc(
		ctx: rawptr,
		table_name: string,
		dialect: Store_Join_Dialect,
		h: ^Heap,
	) -> (val: Value, found: bool, status: Status),
}

// --- Deterministic Seed & Segment Lifecycle --------------------------------------------------------------

// Derives a deterministic non-zero 64-bit segment seed for an equality hash index.
@(require_results)
store_hash_default_seed :: proc "contextless" (idx_id: u32) -> u64 {
	s := spell.mix64(u64(idx_id) ~ 0x5354_4442_4849_4458) // "STDBHIDX"
	return s if s != 0 else 0x9E37_79B9_7F4A_7C15
}

destroy_store_hash_segment :: proc(seg: ^Store_Hash_Segment) {
	if seg == nil {
		return
	}
	a := seg.allocator
	if len(seg.buckets) > 0   { delete(seg.buckets, a) }
	if len(seg.entries) > 0   { delete(seg.entries, a) }
	if len(seg.postings) > 0  { delete(seg.postings, a) }
	if len(seg.key_arena) > 0 { delete(seg.key_arena, a) }
	seg^ = {}
}

// --- Key Path Parsing & Record Extraction ----------------------------------------------------------------

Store_Key_Path :: struct {
	is_pointer: bool,
	plain:      string, // borrowed when `!is_pointer`
	ptr:        spell.Pointer,
	allocator:  runtime.Allocator,
}

store_key_path_destroy :: proc(kp: ^Store_Key_Path) {
	if kp == nil {
		return
	}
	if kp.is_pointer {
		spell.pointer_destroy(kp.ptr, kp.allocator)
	}
	kp^ = {}
}

// Validates and parses a v1 index key path: either a plain column/field name (`user_id`)
// or an RFC 6901 JSON Pointer (`/meta/owner`).
@(require_results)
store_parse_key_path :: proc(path_expr: string, allocator := context.allocator) -> (kp: Store_Key_Path, err: Store_Hash_Index_Error) {
	if len(path_expr) == 0 {
		return {}, .Bad_Path
	}
	if valid, _ := kernel.utf8_valid(transmute([]u8)path_expr); !valid {
		return {}, .Bad_Path
	}
	if path_expr[0] == '/' {
		p, perr := spell.pointer_split(path_expr, allocator)
		switch perr {
		case .None:
			return Store_Key_Path{is_pointer = true, ptr = p, allocator = allocator}, .None
		case .Out_Of_Memory:
			return {}, .Out_Of_Memory
		case .Missing_Slash, .Bad_Escape:
			return {}, .Bad_Path
		}
		return {}, .Bad_Path
	}
	return Store_Key_Path{is_pointer = false, plain = path_expr, allocator = allocator}, .None
}

@(private = "file")
parse_rfc6901_index :: proc "contextless" (tok: string) -> (idx: int, ok: bool) {
	if len(tok) == 0 {
		return 0, false
	}
	if len(tok) > 1 && tok[0] == '0' {
		return 0, false
	}
	val := u64(0)
	for b in transmute([]u8)tok {
		if b < '0' || b > '9' {
			return 0, false
		}
		d := u64(b - '0')
		if val > (u64(max(int)) - d) / 10 {
			return 0, false
		}
		val = val * 10 + d
	}
	return int(val), true
}

// Extracts the value at `kp` from a record `Value` (returning `ABSENT` when missing or out of bounds).
// Caller releases the returned `Value` via `query.release(h, val)`.
@(require_results)
store_extract_key_value :: proc(h: ^Heap, record: Value, kp: ^Store_Key_Path) -> (val: Value, status: Status) {
	if kp == nil {
		return ABSENT, .Ok
	}
	if !kp.is_pointer {
		if type_of(record) != .Object {
			return ABSENT, .Ok
		}
		return member(h, record, kp.plain)
	}
	cur := retain(record)
	for tok in kp.ptr.tokens {
		t := type_of(cur)
		next: Value
		st: Status
		if t == .Object {
			next, st = member(h, cur, tok)
		} else if t == .Array {
			if idx, ok := parse_rfc6901_index(tok); ok {
				n := length_of(h, cur)
				if idx >= 0 && idx < n {
					next, st = element(h, cur, idx)
				} else {
					next, st = ABSENT, .Ok
				}
			} else {
				next, st = ABSENT, .Ok
			}
		} else {
			release(h, cur)
			return ABSENT, .Ok
		}
		release(h, cur)
		if st != .Ok {
			return ABSENT, st
		}
		if next.kind == .Absent {
			return ABSENT, .Ok
		}
		cur = next
	}
	return cur, .Ok
}

// --- Canonical Key Encoding & Deterministic Hashing ------------------------------------------------------

// Computes the deterministic 64-bit hash of canonical key bytes under non-zero `seed`.
@(private, require_results)
store_hash_canonical_key :: proc "contextless" (key_bytes: []u8, seed: u64) -> u64 {
	s := seed if seed != 0 else u64(0x9E37_79B9_7F4A_7C15)
	if len(key_bytes) == 0 {
		return spell.mix64(s)
	}
	return hash_bytes(key_bytes, s)
}

@(private)
append_u32le :: proc(dst: ^[dynamic]u8, v: u32) -> bool {
	buf: [4]u8
	intrinsics.unaligned_store((^u32le)(&buf[0]), u32le(v))
	_, err := append(dst, ..buf[:])
	return err == nil
}

@(private)
append_u64le :: proc(dst: ^[dynamic]u8, v: u64) -> bool {
	buf: [8]u8
	intrinsics.unaligned_store((^u64le)(&buf[0]), u64le(v))
	_, err := append(dst, ..buf[:])
	return err == nil
}

@(private = "file")
append_i64le :: proc(dst: ^[dynamic]u8, v: i64) -> bool {
	return append_u64le(dst, u64(v))
}

@(private)
append_u16le :: proc(dst: ^[dynamic]u8, v: u16) -> bool {
	buf: [2]u8
	intrinsics.unaligned_store((^u16le)(&buf[0]), u16le(v))
	_, err := append(dst, ..buf[:])
	return err == nil
}

// Encodes scalar `v` into its canonical typed byte representation appended to `dst` (which is cleared first).
// Guarantees identical byte encodings for equal values across representations:
// - `42` (Int) and `42.0` (Double) and `-0.0`/`0` -> identical `Int64` bytes
// - Huge integral `f64` and `BigInt` -> identical `BigInt` bytes
// - Equivalent temporal instants of the same `Date_Kind` -> identical `Str_Temporal` bytes
// Rejects `.Array`/`.Object` with `.Non_Scalar_Key`.
@(private, require_results)
store_encode_canonical_key :: proc(
	h: ^Heap,
	v: Value,
	dst: ^[dynamic]u8,
	force_plain_string := false,
) -> (is_temporal: bool, err: Store_Hash_Index_Error) {
	clear(dst)
	t := type_of(v)
	switch t {
	case .Absent:
		if _, aerr := append(dst, u8(Store_Key_Tag.Absent)); aerr != nil { return false, .Out_Of_Memory }
		return false, .None
	case .Null:
		if _, aerr := append(dst, u8(Store_Key_Tag.Null)); aerr != nil { return false, .Out_Of_Memory }
		return false, .None
	case .False:
		if _, aerr := append(dst, u8(Store_Key_Tag.False)); aerr != nil { return false, .Out_Of_Memory }
		return false, .None
	case .True:
		if _, aerr := append(dst, u8(Store_Key_Tag.True)); aerr != nil { return false, .Out_Of_Memory }
		return false, .None
	case .Number:
		if iv, ok := as_i64(v); ok {
			if _, aerr := append(dst, u8(Store_Key_Tag.Int64)); aerr != nil { return false, .Out_Of_Memory }
			if !append_i64le(dst, iv) { return false, .Out_Of_Memory }
			return false, .None
		}
		if is_nan_value(v) {
			if _, aerr := append(dst, u8(Store_Key_Tag.NaN)); aerr != nil { return false, .Out_Of_Memory }
			return false, .None
		}
		if is_integer(v) {
			num_buf: [320]u8
			alloc := heap_allocator(h)
			neg, digits, owned, fst := format_decimal_int(h, v, num_buf[:], alloc)
			defer if len(owned) > 0 { delete(owned, alloc) }
			if fst != .Ok {
				return false, .Out_Of_Memory
			}
			// Trim any leading zeros defensively so representation is unique.
			d := digits
			for len(d) > 1 && d[0] == '0' { d = d[1:] }
			is_neg := neg && d != "0"
			if _, aerr := append(dst, u8(Store_Key_Tag.BigInt), u8(1 if is_neg else 0)); aerr != nil {
				return false, .Out_Of_Memory
			}
			if _, aerr := append(dst, ..(transmute([]u8)d)); aerr != nil {
				return false, .Out_Of_Memory
			}
			return false, .None
		}
		f := as_f64(v)
		if iv, ok := as_i64(double_value(f)); ok {
			if _, aerr := append(dst, u8(Store_Key_Tag.Int64)); aerr != nil { return false, .Out_Of_Memory }
			if !append_i64le(dst, iv) { return false, .Out_Of_Memory }
			return false, .None
		}
		if !math.is_inf(f, 0) && !math.is_nan(f) && math.trunc(f) == f {
			num_buf: [320]u8
			alloc := heap_allocator(h)
			neg, digits, owned, fst := format_decimal_int(h, double_value(f), num_buf[:], alloc)
			defer if len(owned) > 0 { delete(owned, alloc) }
			if fst != .Ok {
				return false, .Out_Of_Memory
			}
			d := digits
			for len(d) > 1 && d[0] == '0' { d = d[1:] }
			is_neg := neg && d != "0"
			if _, aerr := append(dst, u8(Store_Key_Tag.BigInt), u8(1 if is_neg else 0)); aerr != nil {
				return false, .Out_Of_Memory
			}
			if _, aerr := append(dst, ..(transmute([]u8)d)); aerr != nil {
				return false, .Out_Of_Memory
			}
			return false, .None
		}
		if _, aerr := append(dst, u8(Store_Key_Tag.F64)); aerr != nil { return false, .Out_Of_Memory }
		if !append_u64le(dst, transmute(u64)f) { return false, .Out_Of_Memory }
		return false, .None

	case .String:
		s := text_of(v)
		if !force_plain_string && value_may_have_facts(v) {
			dk := value_date_kind(h, v)
			if dk != .None {
				if tk, tok := parse_temporal_key(s, dk); tok {
					if _, aerr := append(dst, u8(Store_Key_Tag.Str_Temporal), u8(tk.kind)); aerr != nil {
						return false, .Out_Of_Memory
					}
					if !append_i64le(dst, tk.sec) || !append_u32le(dst, tk.nsec) {
						return false, .Out_Of_Memory
					}
					return true, .None
				}
				if _, aerr := append(dst, u8(Store_Key_Tag.Str_Temp_Raw), u8(dk)); aerr != nil {
					return false, .Out_Of_Memory
				}
				if len(s) > 0 {
					if _, aerr := append(dst, ..(transmute([]u8)s)); aerr != nil {
						return false, .Out_Of_Memory
					}
				}
				return true, .None
			}
		}
		if _, aerr := append(dst, u8(Store_Key_Tag.Str_Plain)); aerr != nil { return false, .Out_Of_Memory }
		if len(s) > 0 {
			if _, aerr := append(dst, ..(transmute([]u8)s)); aerr != nil {
				return false, .Out_Of_Memory
			}
		}
		return false, .None

	case .Bytes:
		bs := bytes_of(v)
		if _, aerr := append(dst, u8(Store_Key_Tag.Bytes)); aerr != nil { return false, .Out_Of_Memory }
		if len(bs) > 0 {
			if _, aerr := append(dst, ..bs); aerr != nil {
				return false, .Out_Of_Memory
			}
		}
		return false, .None

	case .Array, .Object:
		return false, .Non_Scalar_Key
	}
	return false, .Bad_Data
}

@(private = "file")
validate_canonical_key_bytes :: proc "contextless" (kb: []u8) -> bool {
	if len(kb) == 0 || kb[0] > u8(max(Store_Key_Tag)) {
		return false
	}
	switch Store_Key_Tag(kb[0]) {
	case .Absent, .Null, .False, .True, .NaN:
		return len(kb) == 1
	case .Int64:
		return len(kb) == 9
	case .F64:
		if len(kb) != 9 { return false }
		bits := read_u64le_at(kb, 1)
		f := transmute(f64)bits
		if math.is_nan(f) || bits == 0 || bits == 0x8000_0000_0000_0000 { return false }
		if !math.is_inf(f, 0) && math.trunc(f) == f { return false }
		return true
	case .BigInt:
		if len(kb) < 3 || kb[1] > 1 || kb[2] == '0' { return false }
		for b in kb[2:] {
			if b < '0' || b > '9' { return false }
		}
		return true
	case .Str_Plain:
		if len(kb) > 1 {
			valid, _ := kernel.utf8_valid(kb[1:])
			return valid
		}
		return true
	case .Str_Temporal:
		if len(kb) != 14 { return false }
		if kb[1] < 1 || kb[1] > u8(max(tape.Date_Kind)) { return false }
		return read_u32le_at(kb, 10) < 1_000_000_000
	case .Str_Temp_Raw:
		if len(kb) < 2 || kb[1] < 1 || kb[1] > u8(max(tape.Date_Kind)) { return false }
		if len(kb) > 2 {
			valid, _ := kernel.utf8_valid(kb[2:])
			return valid
		}
		return true
	case .Bytes:
		return true
	}
	return false
}

@(private = "file")
canonical_key_is_null_or_absent :: #force_inline proc "contextless" (kb: []u8) -> bool {
	return len(kb) == 0 || kb[0] == u8(Store_Key_Tag.Absent) || kb[0] == u8(Store_Key_Tag.Null)
}

// --- Incremental Segment Builder -------------------------------------------------------------------------

@(private = "file")
Builder_Group :: struct {
	hash:    u64,
	key_off: u32,
	key_len: u32,
	head:    i32,
	tail:    i32,
	count:   u32,
}

Store_Hash_Builder :: struct {
	seed:      u64,
	unique:    bool,
	flags:     u16,
	key_arena: [dynamic]u8,
	groups:    [dynamic]Builder_Group,
	buckets:   []u32, // 0 = empty; group_idx + 1 = occupied
	postings:  [dynamic]Store_Posting,
	next:      [dynamic]i32,
	key_tmp:   [dynamic]u8,
	allocator: runtime.Allocator,
}

store_hash_builder_init :: proc(b: ^Store_Hash_Builder, seed: u64, unique: bool, allocator := context.allocator) {
	if b == nil {
		return
	}
	s := seed if seed != 0 else u64(0x9E37_79B9_7F4A_7C15)
	b^ = {
		seed      = s,
		unique    = unique,
		allocator = allocator,
	}
	b.key_arena.allocator = allocator
	b.groups.allocator = allocator
	b.postings.allocator = allocator
	b.next.allocator = allocator
	b.key_tmp.allocator = allocator
}

store_hash_builder_destroy :: proc(b: ^Store_Hash_Builder) {
	if b == nil {
		return
	}
	delete(b.key_arena)
	delete(b.groups)
	if len(b.buckets) > 0 { delete(b.buckets, b.allocator) }
	delete(b.postings)
	delete(b.next)
	delete(b.key_tmp)
	b^ = {}
}

@(private = "file")
builder_rehash :: proc(b: ^Store_Hash_Builder, new_cap: int) -> Store_Hash_Index_Error {
	if u64(new_cap) > u64(STORE_HASH_MAX_BUCKETS) {
		return .Out_Of_Memory
	}
	nb, err := make([]u32, new_cap, b.allocator)
	if err != nil {
		return .Out_Of_Memory
	}
	mask := new_cap - 1
	for g, gi in b.groups {
		at := int(g.hash) & mask
		for nb[at] != 0 {
			at = (at + 1) & mask
		}
		nb[at] = u32(gi + 1)
	}
	if len(b.buckets) > 0 {
		delete(b.buckets, b.allocator)
	}
	b.buckets = nb
	return .None
}

// Adds a canonical `(key_bytes, posting)` pair to `b`, enforcing `b.unique` on non-null keys.
@(private, require_results)
store_hash_builder_add_raw :: proc(b: ^Store_Hash_Builder, key_bytes: []u8, posting: Store_Posting) -> Store_Hash_Index_Error {
	if b == nil || !validate_canonical_key_bytes(key_bytes) {
		return .Bad_Data
	}
	if key_bytes[0] == u8(Store_Key_Tag.Str_Temporal) || key_bytes[0] == u8(Store_Key_Tag.Str_Temp_Raw) {
		b.flags |= STORE_HASH_FLAG_HAS_TEMPORAL
	}
	if len(b.groups) >= len(b.buckets) / 2 {
		new_cap := max(16, len(b.buckets) * 2)
		if rerr := builder_rehash(b, new_cap); rerr != .None {
			return rerr
		}
	}
	kh := store_hash_canonical_key(key_bytes, b.seed)
	mask := len(b.buckets) - 1
	at := int(kh) & mask
	for {
		slot := b.buckets[at]
		if slot == 0 {
			break
		}
		gi := int(slot - 1)
		g := &b.groups[gi]
		if g.hash == kh && int(g.key_len) == len(key_bytes) {
			existing := b.key_arena[g.key_off : g.key_off + g.key_len]
			if compare_bytes(existing, key_bytes) == 0 {
				if b.unique && !canonical_key_is_null_or_absent(key_bytes) {
					return .Unique_Violation
				}
				if u64(len(b.postings)) >= u64(STORE_HASH_MAX_POSTINGS) {
					return .Out_Of_Memory
				}
				pidx := i32(len(b.postings))
				if _, aerr := append(&b.postings, posting); aerr != nil { return .Out_Of_Memory }
				if _, nerr := append(&b.next, i32(-1)); nerr != nil {
					pop(&b.postings)
					return .Out_Of_Memory
				}
				b.next[g.tail] = pidx
				g.tail = pidx
				g.count += 1
				return .None
			}
		}
		at = (at + 1) & mask
	}

	if u64(len(b.groups)) >= u64(STORE_HASH_MAX_ENTRIES) || u64(len(b.postings)) >= u64(STORE_HASH_MAX_POSTINGS) {
		return .Out_Of_Memory
	}
	if u64(len(b.key_arena)) + u64(len(key_bytes)) > u64(STORE_HASH_MAX_ARENA) {
		return .Out_Of_Memory
	}
	koff := u32(len(b.key_arena))
	if _, kerr := append(&b.key_arena, ..key_bytes); kerr != nil {
		return .Out_Of_Memory
	}
	pidx := i32(len(b.postings))
	if _, perr := append(&b.postings, posting); perr != nil {
		resize(&b.key_arena, int(koff))
		return .Out_Of_Memory
	}
	if _, nerr := append(&b.next, i32(-1)); nerr != nil {
		pop(&b.postings)
		resize(&b.key_arena, int(koff))
		return .Out_Of_Memory
	}
	if _, gerr := append(&b.groups, Builder_Group{
		hash    = kh,
		key_off = koff,
		key_len = u32(len(key_bytes)),
		head    = pidx,
		tail    = pidx,
		count   = 1,
	}); gerr != nil {
		pop(&b.next)
		pop(&b.postings)
		resize(&b.key_arena, int(koff))
		return .Out_Of_Memory
	}
	b.buckets[at] = u32(len(b.groups))
	return .None
}

// Encodes scalar `key_val` canonically and inserts `(key_val, posting)` into `b`.
@(require_results)
store_hash_builder_add_value :: proc(b: ^Store_Hash_Builder, h: ^Heap, key_val: Value, posting: Store_Posting) -> Store_Hash_Index_Error {
	if b == nil {
		return .Bad_Data
	}
	is_temp, eerr := store_encode_canonical_key(h, key_val, &b.key_tmp)
	if eerr != .None {
		return eerr
	}
	if is_temp {
		b.flags |= STORE_HASH_FLAG_HAS_TEMPORAL
	}
	return store_hash_builder_add_raw(b, b.key_tmp[:], posting)
}

// Materializes a sealed `Store_Hash_Segment` from `b`. Caller destroys with `destroy_store_hash_segment`.
@(require_results)
store_hash_builder_finish :: proc(b: ^Store_Hash_Builder, allocator := context.allocator) -> (seg: Store_Hash_Segment, err: Store_Hash_Index_Error) {
	if b == nil {
		return {}, .Bad_Data
	}
	res := Store_Hash_Segment {
		version   = STORE_HASH_IDX_VERSION,
		flags     = b.flags,
		seed      = b.seed,
		key_mode  = STORE_HASH_KEY_MODE,
		unique    = b.unique,
		allocator = allocator,
	}
	defer if err != .None {
		destroy_store_hash_segment(&res)
	}

	ng := len(b.groups)
	if ng == 0 {
		return res, .None
	}

	// Choose clean power-of-2 bucket table size with <= 50% load factor.
	bcap := 16
	for bcap < ng * 2 {
		if bcap > int(STORE_HASH_MAX_BUCKETS) / 2 {
			return {}, .Out_Of_Memory
		}
		bcap <<= 1
	}
	buckets, berr := make([]u32, bcap, allocator)
	if berr != nil { return {}, .Out_Of_Memory }
	res.buckets = buckets

	entries, eerr := make([]Store_Hash_Entry, ng, allocator)
	if eerr != nil { return {}, .Out_Of_Memory }
	res.entries = entries

	postings, perr := make([]Store_Posting, len(b.postings), allocator)
	if perr != nil { return {}, .Out_Of_Memory }
	res.postings = postings

	if len(b.key_arena) > 0 {
		ka, kerr := make([]u8, len(b.key_arena), allocator)
		if kerr != nil { return {}, .Out_Of_Memory }
		copy(ka, b.key_arena[:])
		res.key_arena = ka
	}

	mask := bcap - 1
	pcur := u32(0)
	for g, gi in b.groups {
		pstart := pcur
		for cur := g.head; cur >= 0; cur = b.next[cur] {
			res.postings[pcur] = b.postings[cur]
			pcur += 1
		}
		// Keep postings in strictly ascending `(file_id, record_ref)` order within each key group.
		n_post := g.count
		if n_post > 1 {
			sl := res.postings[pstart : pstart + n_post]
			base_sort.by(sl, proc(a, b: Store_Posting) -> bool {
				return a.file_id < b.file_id || (a.file_id == b.file_id && a.record_ref < b.record_ref)
			})
			w := u32(1)
			for i in u32(1) ..< n_post {
				if sl[i] != sl[w - 1] {
					sl[w] = sl[i]
					w += 1
				}
			}
			n_post = w
			pcur = pstart + n_post
		}
		res.entries[gi] = {
			hash     = g.hash,
			key_off  = g.key_off,
			key_len  = g.key_len,
			post_off = pstart,
			post_len = n_post,
		}
		at := int(g.hash) & mask
		for res.buckets[at] != 0 {
			at = (at + 1) & mask
		}
		res.buckets[at] = u32(gi + 1)
	}
	if int(pcur) < len(res.postings) {
		trimmed, terr := make([]Store_Posting, int(pcur), allocator)
		if terr != nil { return {}, .Out_Of_Memory }
		copy(trimmed, res.postings[:pcur])
		delete(res.postings, allocator)
		res.postings = trimmed
	}
	return res, .None
}

// --- Binary LE Wire Codec (Magic + Header + Tables + IEEE CRC-32) ----------------------------------------

@(require_results)
encode_store_hash_segment :: proc(seg: ^Store_Hash_Segment, allocator := context.allocator) -> (data: []u8, err: Store_Hash_Index_Error) {
	if seg == nil {
		return nil, .Bad_Data
	}
	ver := seg.version if seg.version != 0 else STORE_HASH_IDX_VERSION
	if ver != STORE_HASH_IDX_VERSION {
		return nil, .Unsupported_Version
	}
	if seg.seed == 0 {
		return nil, .Bad_Data
	}
	nb := len(seg.buckets)
	ne := len(seg.entries)
	np := len(seg.postings)
	nk := len(seg.key_arena)
	if ne == 0 {
		if nb != 0 || np != 0 || nk != 0 {
			return nil, .Bad_Data
		}
	} else {
		if nb == 0 || (nb & (nb - 1)) != 0 || nb < ne {
			return nil, .Bad_Data
		}
	}
	if u64(nb) > u64(STORE_HASH_MAX_BUCKETS) || u64(ne) > u64(STORE_HASH_MAX_ENTRIES) ||
	   u64(np) > u64(STORE_HASH_MAX_POSTINGS) || u64(nk) > u64(STORE_HASH_MAX_ARENA) {
		return nil, .Bad_Data
	}

	total_bytes := u64(STORE_HASH_HEADER_SIZE) + u64(nb) * 4 + u64(ne) * STORE_HASH_ENTRY_SIZE + u64(np) * STORE_HASH_POSTING_SIZE + u64(nk) + 4
	if total_bytes > u64(max(int)) {
		return nil, .Out_Of_Memory
	}
	buf, berr := make([dynamic]u8, 0, int(total_bytes), allocator)
	if berr != nil {
		return nil, .Out_Of_Memory
	}
	defer if err != .None {
		delete(buf)
	}

	magic := STORE_HASH_IDX_MAGIC
	if _, aerr := append(&buf, ..(transmute([]u8)magic)); aerr != nil { return nil, .Out_Of_Memory }
	if !append_u16le(&buf, ver) ||
	   !append_u16le(&buf, seg.flags) ||
	   !append_u64le(&buf, seg.seed) {
		return nil, .Out_Of_Memory
	}
	km_b := transmute(u8)seg.key_mode
	if _, aerr := append(&buf, km_b, u8(1 if seg.unique else 0)); aerr != nil { return nil, .Out_Of_Memory }
	if !append_u16le(&buf, 0) ||
	   !append_u32le(&buf, u32(nb)) ||
	   !append_u32le(&buf, u32(ne)) ||
	   !append_u32le(&buf, u32(np)) ||
	   !append_u32le(&buf, u32(nk)) {
		return nil, .Out_Of_Memory
	}

	for bslot in seg.buckets {
		if bslot > u32(ne) { return nil, .Bad_Data }
		if !append_u32le(&buf, bslot) { return nil, .Out_Of_Memory }
	}
	for e in seg.entries {
		if u64(e.key_off) + u64(e.key_len) > u64(nk) || u64(e.post_off) + u64(e.post_len) > u64(np) {
			return nil, .Bad_Data
		}
		if !append_u64le(&buf, e.hash) ||
		   !append_u32le(&buf, e.key_off) ||
		   !append_u32le(&buf, e.key_len) ||
		   !append_u32le(&buf, e.post_off) ||
		   !append_u32le(&buf, e.post_len) {
			return nil, .Out_Of_Memory
		}
	}
	for p in seg.postings {
		if !append_u32le(&buf, p.file_id) || !append_u32le(&buf, p.record_ref) {
			return nil, .Out_Of_Memory
		}
	}
	if nk > 0 {
		if _, aerr := append(&buf, ..seg.key_arena); aerr != nil { return nil, .Out_Of_Memory }
	}

	crc := hash.crc32(buf[:])
	if !append_u32le(&buf, crc) {
		return nil, .Out_Of_Memory
	}
	shrink(&buf)
	return buf[:], .None
}

@(private)
read_u16le_at :: #force_inline proc "contextless" (src: []u8, pos: int) -> u16 {
	return u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[pos:])))
}

@(private)
read_u32le_at :: #force_inline proc "contextless" (src: []u8, pos: int) -> u32 {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:])))
}

@(private)
read_u64le_at :: #force_inline proc "contextless" (src: []u8, pos: int) -> u64 {
	return u64(intrinsics.unaligned_load((^u64le)(raw_data(src)[pos:])))
}

// Decodes and strictly validates a binary equality hash index segment before allocating.
@(require_results)
decode_store_hash_segment :: proc(data: []u8, allocator := context.allocator) -> (seg: Store_Hash_Segment, err: Store_Hash_Index_Error) {
	if len(data) < STORE_HASH_HEADER_SIZE + 4 {
		if len(data) >= 8 && string(data[:8]) != STORE_HASH_IDX_MAGIC {
			return {}, .Bad_Magic
		}
		return {}, .Truncated
	}
	if string(data[:8]) != STORE_HASH_IDX_MAGIC {
		return {}, .Bad_Magic
	}
	payload := data[:len(data) - 4]
	want_crc := read_u32le_at(data, len(data) - 4)
	if hash.crc32(payload) != want_crc {
		return {}, .Bad_Checksum
	}

	ver := read_u16le_at(payload, 8)
	if ver != STORE_HASH_IDX_VERSION {
		return {}, .Unsupported_Version
	}
	flags := read_u16le_at(payload, 10)
	if (flags & ~STORE_HASH_FLAG_HAS_TEMPORAL) != 0 {
		return {}, .Bad_Data
	}
	seed := read_u64le_at(payload, 12)
	if seed == 0 {
		return {}, .Bad_Data
	}
	km_b := payload[20]
	if (km_b & ~transmute(u8)STORE_HASH_KEY_MODE) != 0 {
		return {}, .Bad_Data
	}
	uniq_b := payload[21]
	if uniq_b > 1 {
		return {}, .Bad_Data
	}
	pad_u16 := read_u16le_at(payload, 22)
	if pad_u16 != 0 {
		return {}, .Bad_Data
	}
	nb := read_u32le_at(payload, 24)
	ne := read_u32le_at(payload, 28)
	np := read_u32le_at(payload, 32)
	nk := read_u32le_at(payload, 36)

	if nb > STORE_HASH_MAX_BUCKETS || ne > STORE_HASH_MAX_ENTRIES || np > STORE_HASH_MAX_POSTINGS || nk > STORE_HASH_MAX_ARENA {
		return {}, .Bad_Data
	}
	if ne == 0 {
		if nb != 0 || np != 0 || nk != 0 {
			return {}, .Bad_Data
		}
	} else {
		if nb == 0 || (nb & (nb - 1)) != 0 || nb < ne {
			return {}, .Bad_Data
		}
	}

	b_bytes := u64(nb) * 4
	e_bytes := u64(ne) * STORE_HASH_ENTRY_SIZE
	p_bytes := u64(np) * STORE_HASH_POSTING_SIZE
	expected_payload := u64(STORE_HASH_HEADER_SIZE) + b_bytes + e_bytes + p_bytes + u64(nk)
	if u64(len(payload)) < expected_payload {
		return {}, .Truncated
	}
	if u64(len(payload)) > expected_payload {
		return {}, .Trailing_Bytes
	}

	res := Store_Hash_Segment {
		version   = ver,
		flags     = flags,
		seed      = seed,
		key_mode  = transmute(Key_Mode)km_b,
		unique    = uniq_b == 1,
		allocator = allocator,
	}
	defer if err != .None {
		destroy_store_hash_segment(&res)
	}

	pos := STORE_HASH_HEADER_SIZE
	if nb > 0 {
		buckets, berr := make([]u32, int(nb), allocator)
		if berr != nil { return {}, .Out_Of_Memory }
		res.buckets = buckets
		for i in 0 ..< int(nb) {
			slot := read_u32le_at(payload, pos)
			pos += 4
			if slot > ne {
				return {}, .Bad_Data
			}
			buckets[i] = slot
		}
	}
	if ne > 0 {
		entries, eerr := make([]Store_Hash_Entry, int(ne), allocator)
		if eerr != nil { return {}, .Out_Of_Memory }
		res.entries = entries
		for i in 0 ..< int(ne) {
			eh := read_u64le_at(payload, pos)
			koff := read_u32le_at(payload, pos + 8)
			klen := read_u32le_at(payload, pos + 12)
			poff := read_u32le_at(payload, pos + 16)
			plen := read_u32le_at(payload, pos + 20)
			pos += STORE_HASH_ENTRY_SIZE
			if u64(koff) + u64(klen) > u64(nk) || u64(poff) + u64(plen) > u64(np) || klen == 0 {
				return {}, .Bad_Data
			}
			entries[i] = {hash = eh, key_off = koff, key_len = klen, post_off = poff, post_len = plen}
		}
	}
	if np > 0 {
		postings, perr := make([]Store_Posting, int(np), allocator)
		if perr != nil { return {}, .Out_Of_Memory }
		res.postings = postings
		for i in 0 ..< int(np) {
			fid := read_u32le_at(payload, pos)
			rref := read_u32le_at(payload, pos + 4)
			pos += STORE_HASH_POSTING_SIZE
			postings[i] = {file_id = fid, record_ref = rref}
		}
	}
	if nk > 0 {
		ka, kerr := make([]u8, int(nk), allocator)
		if kerr != nil { return {}, .Out_Of_Memory }
		copy(ka, payload[pos : pos + int(nk)])
		res.key_arena = ka
	}
	// Validate every canonical key tag/payload, hash consistency, posting order, and unique/temporal invariants.
	saw_temporal := false
	for e in res.entries {
		if e.post_len == 0 {
			return {}, .Bad_Data
		}
		kb := res.key_arena[e.key_off : e.key_off + e.key_len]
		if !validate_canonical_key_bytes(kb) {
			return {}, .Bad_Data
		}
		if e.hash != store_hash_canonical_key(kb, res.seed) {
			return {}, .Bad_Data
		}
		if kb[0] == u8(Store_Key_Tag.Str_Temporal) || kb[0] == u8(Store_Key_Tag.Str_Temp_Raw) {
			saw_temporal = true
		}
		if res.unique && e.post_len > 1 && !canonical_key_is_null_or_absent(kb) {
			return {}, .Bad_Data
		}
		ps := res.postings[e.post_off : e.post_off + e.post_len]
		for i in 1 ..< len(ps) {
			prev, cur := ps[i - 1], ps[i]
			if !(prev.file_id < cur.file_id || (prev.file_id == cur.file_id && prev.record_ref < cur.record_ref)) {
				return {}, .Bad_Data
			}
		}
	}
	if saw_temporal && (res.flags & STORE_HASH_FLAG_HAS_TEMPORAL) == 0 {
		return {}, .Bad_Data
	}
	return res, .None
}

// --- Single-Segment & Layered Probing + Base/Delta Merging -----------------------------------------------

// Probes a single segment for exact canonical key bytes, resolving hash collisions by full byte comparison.
@(private, require_results)
store_hash_segment_probe_raw :: proc "contextless" (seg: ^Store_Hash_Segment, key_bytes: []u8) -> []Store_Posting {
	if seg == nil || len(seg.buckets) == 0 || len(seg.entries) == 0 || len(key_bytes) == 0 {
		return nil
	}
	kh := store_hash_canonical_key(key_bytes, seg.seed)
	mask := len(seg.buckets) - 1
	for step := 0; step < len(seg.buckets); step += 1 {
		at := (int(kh) + step) & mask
		slot := seg.buckets[at]
		if slot == 0 {
			return nil
		}
		e := &seg.entries[slot - 1]
		if e.hash == kh && int(e.key_len) == len(key_bytes) {
			cand := seg.key_arena[e.key_off : e.key_off + e.key_len]
			if compare_bytes(cand, key_bytes) == 0 {
				return seg.postings[e.post_off : e.post_off + e.post_len]
			}
		}
	}
	return nil
}

@(private = "file")
append_probe_postings :: proc(dst: ^[dynamic]Store_Posting, hits: []Store_Posting, filter_file_id: u32, use_filter: bool) -> bool {
	for p in hits {
		if use_filter && p.file_id != filter_file_id {
			continue
		}
		if _, err := append(dst, p); err != nil {
			return false
		}
	}
	return true
}

@(private = "file")
probe_single_seg_for_value :: proc(
	seg: ^Store_Hash_Segment,
	h: ^Heap,
	key_val: Value,
	mode: Key_Mode,
	skip_null: bool,
	sql_cross_temporal: bool,
	key_tmp: ^[dynamic]u8,
	out: ^[dynamic]Store_Posting,
	filter_file_id: u32 = 0,
	use_filter := false,
) -> Status {
	if seg == nil || len(seg.entries) == 0 {
		return .Ok
	}
	t := type_of(key_val)
	if t == .Absent {
		if skip_null || .Distinct_Absent not_in mode {
			return .Ok
		}
	} else if t == .Null {
		if skip_null {
			return .Ok
		}
	} else if t == .Number && is_nan_value(key_val) {
		if .Nan_Equal not_in mode {
			return .Ok
		}
	} else if t == .Array || t == .Object {
		return .Ok
	}

	is_temp, eerr := store_encode_canonical_key(h, key_val, key_tmp)
	if eerr == .Out_Of_Memory {
		return fail_memory(h)
	}
	if eerr != .None {
		return .Ok
	}
	if hits := store_hash_segment_probe_raw(seg, key_tmp[:]); len(hits) > 0 {
		if !append_probe_postings(out, hits, filter_file_id, use_filter) {
			return fail_memory(h)
		}
	}

	// SQL cross-format temporal-vs-plain and cross-Date_Kind parity: `sql_equal` equates a temporal
	// string with a plain string (or with an incomparable Date_Kind / unparseable temporal string)
	// when their raw texts match. Probe every counterpart representation so fetched rows can be
	// verified with exact `sql_equal`.
	if sql_cross_temporal && t == .String {
		s := text_of(key_val)
		dks := [4]tape.Date_Kind{.Datetime, .Local_Datetime, .Local_Date, .Local_Time}
		own_dk := value_date_kind(h, key_val) if is_temp else tape.Date_Kind.None
		if is_temp {
			_, perr := store_encode_canonical_key(h, key_val, key_tmp, force_plain_string = true)
			if perr == .Out_Of_Memory { return fail_memory(h) }
			if perr == .None {
				if hits := store_hash_segment_probe_raw(seg, key_tmp[:]); len(hits) > 0 {
					if !append_probe_postings(out, hits, filter_file_id, use_filter) {
						return fail_memory(h)
					}
				}
			}
		}
		if (seg.flags & STORE_HASH_FLAG_HAS_TEMPORAL) != 0 {
			for dk in dks {
				if dk == own_dk {
					continue
				}
				if tk, tok := parse_temporal_key(s, dk); tok {
					clear(key_tmp)
					if _, aerr := append(key_tmp, u8(Store_Key_Tag.Str_Temporal), u8(tk.kind)); aerr != nil {
						return fail_memory(h)
					}
					if !append_i64le(key_tmp, tk.sec) || !append_u32le(key_tmp, tk.nsec) {
						return fail_memory(h)
					}
					if hits := store_hash_segment_probe_raw(seg, key_tmp[:]); len(hits) > 0 {
						if !append_probe_postings(out, hits, filter_file_id, use_filter) {
							return fail_memory(h)
						}
					}
				}
				clear(key_tmp)
				if _, aerr := append(key_tmp, u8(Store_Key_Tag.Str_Temp_Raw), u8(dk)); aerr != nil {
					return fail_memory(h)
				}
				if len(s) > 0 {
					if _, aerr := append(key_tmp, ..(transmute([]u8)s)); aerr != nil {
						return fail_memory(h)
					}
				}
				if hits := store_hash_segment_probe_raw(seg, key_tmp[:]); len(hits) > 0 {
					if !append_probe_postings(out, hits, filter_file_id, use_filter) {
						return fail_memory(h)
					}
				}
			}
		}
	}
	return .Ok
}

// Probes a single `Store_Hash_Segment` for `key_val` under `mode` (`skip_null = true` for SQL,
// `skip_null = false` for `sq`). Appends matching postings to `out`.
@(require_results)
store_hash_segment_probe_value :: proc(
	seg: ^Store_Hash_Segment,
	h: ^Heap,
	key_val: Value,
	mode: Key_Mode,
	skip_null: bool,
	sql_cross_temporal: bool,
	out: ^[dynamic]Store_Posting,
) -> Status {
	key_tmp: [dynamic]u8
	key_tmp.allocator = heap_allocator(h)
	defer delete(key_tmp)
	return probe_single_seg_for_value(seg, h, key_val, mode, skip_null, sql_cross_temporal, &key_tmp, out)
}

@(private = "file")
file_is_active :: proc "contextless" (active_files: []Store_Active_File, file_id: u32) -> (gen: u64, ok: bool) {
	for af in active_files {
		if af.file_id == file_id {
			return af.file_gen, true
		}
	}
	return 0, false
}

// Determines which layer owns live postings for `file_id`:
// - `-1`: no layer (file is inactive or latest delta is a tombstone)
// - `0`: base segment owns `file_id` (no delta references `file_id`, and `file_id` is active)
// - `di + 1`: delta at index `di` owns `file_id` (latest delta for `file_id`, not tombstone, matches active gen)
@(private = "file")
store_hash_file_owner :: proc "contextless" (
	deltas: []Store_Loaded_Delta,
	active_files: []Store_Active_File,
	file_id: u32,
) -> int {
	active_gen, is_active := file_is_active(active_files, file_id)
	if !is_active {
		return -1
	}
	for i := len(deltas) - 1; i >= 0; i -= 1 {
		d := deltas[i].meta
		if d.file_id != file_id {
			continue
		}
		if d.tombstone {
			return -1
		}
		if d.file_gen == active_gen && deltas[i].seg != nil {
			return i + 1
		}
		return -1
	}
	return 0
}

// Probes `base + deltas` respecting tombstones and active `(file_id, file_gen)` filtering.
// Appends deduplicated live postings in deterministic `(file_id, record_ref)` order to `out`.
@(require_results)
store_hash_probe_layered :: proc(
	base: ^Store_Hash_Segment,
	deltas: []Store_Loaded_Delta,
	active_files: []Store_Active_File,
	h: ^Heap,
	key_val: Value,
	mode: Key_Mode,
	skip_null: bool,
	sql_cross_temporal: bool,
	out: ^[dynamic]Store_Posting,
) -> Status {
	alloc := heap_allocator(h)
	key_tmp: [dynamic]u8
	key_tmp.allocator = alloc
	defer delete(key_tmp)

	raw: [dynamic]Store_Posting
	raw.allocator = alloc
	defer delete(raw)

	// Probe base segment if at least one active file is still owned by base.
	if base != nil && len(base.entries) > 0 {
		base_used := false
		for af in active_files {
			if store_hash_file_owner(deltas, active_files, af.file_id) == 0 {
				base_used = true
				break
			}
		}
		if base_used {
			b_hits: [dynamic]Store_Posting
			b_hits.allocator = alloc
			defer delete(b_hits)
			probe_single_seg_for_value(base, h, key_val, mode, skip_null, sql_cross_temporal, &key_tmp, &b_hits) or_return
			for p in b_hits {
				if store_hash_file_owner(deltas, active_files, p.file_id) == 0 {
					if _, aerr := append(&raw, p); aerr != nil { return fail_memory(h) }
				}
			}
		}
	}

	// Probe only live owning deltas.
	for d, di in deltas {
		if d.meta.tombstone || d.seg == nil {
			continue
		}
		if store_hash_file_owner(deltas, active_files, d.meta.file_id) != di + 1 {
			continue
		}
		probe_single_seg_for_value(d.seg, h, key_val, mode, skip_null, sql_cross_temporal, &key_tmp, &raw, d.meta.file_id, true) or_return
	}

	if len(raw) == 0 {
		return .Ok
	}
	if len(raw) > 1 {
		base_sort.by(raw[:], proc(a, b: Store_Posting) -> bool {
			return a.file_id < b.file_id || (a.file_id == b.file_id && a.record_ref < b.record_ref)
		})
	}
	for p, i in raw {
		if i > 0 && p == raw[i - 1] {
			continue
		}
		if _, aerr := append(out, p); aerr != nil {
			return fail_memory(h)
		}
	}
	return .Ok
}

// Merges `base + deltas` into a clean base `Store_Hash_Segment`, dropping tombstoned and inactive
// postings and re-enforcing `unique` across all surviving live postings.
@(require_results)
store_hash_merge_segments :: proc(
	base: ^Store_Hash_Segment,
	deltas: []Store_Loaded_Delta,
	active_files: []Store_Active_File,
	seed: u64,
	unique: bool,
	allocator := context.allocator,
) -> (merged: Store_Hash_Segment, err: Store_Hash_Index_Error) {
	b: Store_Hash_Builder
	store_hash_builder_init(&b, seed, unique, allocator)
	defer store_hash_builder_destroy(&b)

	if base != nil {
		for e in base.entries {
			kb := base.key_arena[e.key_off : e.key_off + e.key_len]
			for p in base.postings[e.post_off : e.post_off + e.post_len] {
				if store_hash_file_owner(deltas, active_files, p.file_id) == 0 {
					if aerr := store_hash_builder_add_raw(&b, kb, p); aerr != .None {
						return {}, aerr
					}
				}
			}
		}
	}

	for d, di in deltas {
		if d.meta.tombstone || d.seg == nil {
			continue
		}
		if store_hash_file_owner(deltas, active_files, d.meta.file_id) != di + 1 {
			continue
		}
		for e in d.seg.entries {
			kb := d.seg.key_arena[e.key_off : e.key_off + e.key_len]
			for p in d.seg.postings[e.post_off : e.post_off + e.post_len] {
				if p.file_id == d.meta.file_id {
					if aerr := store_hash_builder_add_raw(&b, kb, p); aerr != .None {
						return {}, aerr
					}
				}
			}
		}
	}

	return store_hash_builder_finish(&b, allocator)
}
