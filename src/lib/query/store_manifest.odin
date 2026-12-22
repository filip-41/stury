package query

import "base:intrinsics"
import "base:runtime"
import "core:hash"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Freestanding binary manifest codec, strict store-path validator, and alias assignment
// for `stury db` directory-backed stores (`manifest.stdb`).
//
// Invariants:
// - `freestanding_wasm32` clean: zero `core:os`, zero `context.temp_allocator`, zero mutable globals.
// - Wire integrity verified with hardware-accelerated IEEE CRC-32 (`core:hash.crc32`).
// - Every path is validated on both encode and decode so untrusted manifests can never escape `<dir>`.

STORE_MANIFEST_MAGIC   :: "STDBMAN\x00"
STORE_MANIFEST_VERSION :: u16(1)
STORE_DEFAULT_RAW_CAP  :: u64(16 << 20)

@(private = "file")
STORE_MANIFEST_MAX_FILES :: u32(1 << 22)
@(private = "file")
STORE_MANIFEST_MAX_INDEXES :: u32(1 << 16)
@(private = "file")
STORE_MANIFEST_MAX_TAGS :: u32(1 << 12)
@(private = "file")
STORE_MANIFEST_MAX_COLS :: u32(1 << 18)
@(private = "file")
STORE_MANIFEST_MAX_DELTAS :: u32(1 << 16)
@(private = "file")
STORE_PATH_MAX_BYTES :: 4096

Store_Manifest_Error :: enum u8 {
	None,
	Bad_Magic,
	Unsupported_Version,
	Bad_Checksum,
	Truncated,
	Trailing_Bytes,
	Bad_Data,
	Bad_Path,
	Bad_Utf8,
	Out_Of_Memory,
}

Store_Record_Mode :: enum u8 {
	Single_Doc   = 0,
	Tabular_Rows = 1,
	Framed_Docs  = 2,
}

Store_Index_Kind :: enum u8 {
	Hash    = 0,
	Trigram = 1,
}

Store_Delta_Seg :: struct {
	seg_gen:   u64,
	file_id:   u32,
	file_gen:  u64,
	tombstone: bool,
}

Store_File_Entry :: struct {
	file_id:            u32,
	generation:         u64,
	synced_gen:         u64,
	exported_gen:       u64,
	path:               string,
	alias:              string,
	origin_format:      tape.Format_Id,
	origin_framing:     u8,
	origin_compression: u8,
	record_mode:        Store_Record_Mode,
	row_count:          u64,
	byte_size:          u64,
	bstury_size:        u64,
	has_raw:            bool,
	tags:               []string,
	source_path:        string,
	source_mtime:       i64,
	source_size:        u64,
	source_hash:        u64,
	root_kind:          tape.Kind,
	columns:            []string,
}

Store_Index_Entry :: struct {
	idx_id:       u32,
	kind:         Store_Index_Kind,
	name:         string,
	file_id:      u32, // 0 = store-wide (trigram)
	path_expr:    string,
	unique:       bool,
	key_mode:     u8,
	seed:         u64,
	base_seg_gen: u64,
	delta_segs:   []Store_Delta_Seg,
}

Store_Manifest :: struct {
	version:       u16,
	manifest_gen:  u64,
	next_file_id:  u32,
	next_idx_id:   u32,
	next_seg_gen:  u64,
	raw_cap_bytes: u64,
	files:         [dynamic]Store_File_Entry,
	indexes:       [dynamic]Store_Index_Entry,
	allocator:     runtime.Allocator,
}

// Initializes an empty v1 `Store_Manifest` with default cap and starting sequence numbers.
@(require_results)
store_manifest_init :: proc(allocator := context.allocator) -> Store_Manifest {
	m := Store_Manifest {
		version       = STORE_MANIFEST_VERSION,
		manifest_gen  = 0,
		next_file_id  = 1,
		next_idx_id   = 1,
		next_seg_gen  = 1,
		raw_cap_bytes = STORE_DEFAULT_RAW_CAP,
		allocator     = allocator,
	}
	m.files.allocator = allocator
	m.indexes.allocator = allocator
	return m
}

destroy_file_entry :: proc(e: ^Store_File_Entry, allocator: runtime.Allocator) {
	if e == nil {
		return
	}
	if len(e.path) > 0        { delete(e.path, allocator) }
	if len(e.alias) > 0       { delete(e.alias, allocator) }
	if len(e.source_path) > 0 { delete(e.source_path, allocator) }
	for t in e.tags {
		if len(t) > 0 { delete(t, allocator) }
	}
	if len(e.tags) > 0 { delete(e.tags, allocator) }
	for c in e.columns {
		if len(c) > 0 { delete(c, allocator) }
	}
	if len(e.columns) > 0 { delete(e.columns, allocator) }
	e^ = {}
}

destroy_index_entry :: proc(e: ^Store_Index_Entry, allocator: runtime.Allocator) {
	if e == nil {
		return
	}
	if len(e.name) > 0      { delete(e.name, allocator) }
	if len(e.path_expr) > 0 { delete(e.path_expr, allocator) }
	if len(e.delta_segs) > 0 { delete(e.delta_segs, allocator) }
	e^ = {}
}

destroy_manifest :: proc(m: ^Store_Manifest) {
	if m == nil {
		return
	}
	a := m.allocator
	for &f in m.files {
		destroy_file_entry(&f, a)
	}
	delete(m.files)
	for &ix in m.indexes {
		destroy_index_entry(&ix, a)
	}
	delete(m.indexes)
	m^ = {}
}

@(private = "file")
clone_str :: proc(s: string, allocator: runtime.Allocator) -> (string, Store_Manifest_Error) {
	if len(s) == 0 {
		return "", .None
	}
	out, err := strings.clone(s, allocator)
	if err != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

@(private = "file")
clone_str_slice :: proc(xs: []string, allocator: runtime.Allocator) -> (out: []string, err: Store_Manifest_Error) {
	if len(xs) == 0 {
		return nil, .None
	}
	res, aerr := make([]string, len(xs), allocator)
	if aerr != nil {
		return nil, .Out_Of_Memory
	}
	for s, i in xs {
		cs, cerr := clone_str(s, allocator)
		if cerr != .None {
			for j in 0 ..< i {
				if len(res[j]) > 0 { delete(res[j], allocator) }
			}
			delete(res, allocator)
			return nil, cerr
		}
		res[i] = cs
	}
	return res, .None
}

@(require_results)
clone_file_entry :: proc(src: ^Store_File_Entry, allocator := context.allocator) -> (out: Store_File_Entry, err: Store_Manifest_Error) {
	res := src^
	res.path, res.alias, res.source_path = "", "", ""
	res.tags, res.columns = nil, nil
	defer if err != .None {
		destroy_file_entry(&res, allocator)
	}
	res.path = clone_str(src.path, allocator) or_return
	res.alias = clone_str(src.alias, allocator) or_return
	res.source_path = clone_str(src.source_path, allocator) or_return
	res.tags = clone_str_slice(src.tags, allocator) or_return
	res.columns = clone_str_slice(src.columns, allocator) or_return
	return res, .None
}

@(require_results)
clone_index_entry :: proc(src: ^Store_Index_Entry, allocator := context.allocator) -> (out: Store_Index_Entry, err: Store_Manifest_Error) {
	res := src^
	res.name, res.path_expr = "", ""
	res.delta_segs = nil
	defer if err != .None {
		destroy_index_entry(&res, allocator)
	}
	res.name = clone_str(src.name, allocator) or_return
	res.path_expr = clone_str(src.path_expr, allocator) or_return
	if len(src.delta_segs) > 0 {
		ds, derr := make([]Store_Delta_Seg, len(src.delta_segs), allocator)
		if derr != nil {
			return {}, .Out_Of_Memory
		}
		copy(ds, src.delta_segs)
		res.delta_segs = ds
	}
	return res, .None
}

@(require_results)
clone_manifest :: proc(src: ^Store_Manifest, allocator := context.allocator) -> (out: Store_Manifest, err: Store_Manifest_Error) {
	res := store_manifest_init(allocator)
	if src == nil {
		return res, .None
	}
	defer if err != .None {
		destroy_manifest(&res)
	}
	res.version = src.version
	res.manifest_gen = src.manifest_gen
	res.next_file_id = src.next_file_id
	res.next_idx_id = src.next_idx_id
	res.next_seg_gen = src.next_seg_gen
	res.raw_cap_bytes = src.raw_cap_bytes

	if len(src.files) > 0 {
		if rerr := reserve(&res.files, len(src.files)); rerr != nil {
			return {}, .Out_Of_Memory
		}
		for &f in src.files {
			cf := clone_file_entry(&f, allocator) or_return
			if _, aerr := append(&res.files, cf); aerr != nil {
				destroy_file_entry(&cf, allocator)
				return {}, .Out_Of_Memory
			}
		}
	}
	if len(src.indexes) > 0 {
		if rerr := reserve(&res.indexes, len(src.indexes)); rerr != nil {
			return {}, .Out_Of_Memory
		}
		for &ix in src.indexes {
			cix := clone_index_entry(&ix, allocator) or_return
			if _, aerr := append(&res.indexes, cix); aerr != nil {
				destroy_index_entry(&cix, allocator)
				return {}, .Out_Of_Memory
			}
		}
	}
	return res, .None
}

// --- Strict Store Path Validation ------------------------------------------------------------------------

@(private = "file")
is_ascii_alpha :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

@(private = "file")
is_windows_reserved_name :: proc "contextless" (seg: string) -> bool {
	// Strip optional extension after first dot (`CON.txt` is reserved on Windows), then trim trailing spaces/dots.
	base := seg
	for i in 0 ..< len(seg) {
		if seg[i] == '.' {
			base = seg[:i]
			break
		}
	}
	for len(base) > 0 && (base[len(base) - 1] == ' ' || base[len(base) - 1] == '.') {
		base = base[:len(base) - 1]
	}
	n := len(base)
	if n == 3 {
		return spell.ascii_eq_fold(base, "CON") ||
			spell.ascii_eq_fold(base, "PRN") ||
			spell.ascii_eq_fold(base, "AUX") ||
			spell.ascii_eq_fold(base, "NUL")
	}
	if n == 4 {
		last := base[3]
		if last >= '0' && last <= '9' {
			pref := base[:3]
			return spell.ascii_eq_fold(pref, "COM") || spell.ascii_eq_fold(pref, "LPT")
		}
	}
	return false
}

// Validates a canonical POSIX logical store path.
// Rejects empty paths, leading/trailing `/`, `//`, `.` and `..` segments, trailing spaces/dots
// on any segment, `\`, `:`, `< > " | ? *`, NUL/control chars, invalid UTF-8, Windows drive
// prefixes (`C:`), and Windows reserved device names (`CON`, `NUL`, `COM0`..`9`, `LPT0`..`9`).
@(require_results)
validate_store_path :: proc "contextless" (path: string) -> bool {
	if len(path) == 0 || len(path) > STORE_PATH_MAX_BYTES {
		return false
	}
	raw := transmute([]u8)path
	if valid, _ := kernel.utf8_valid(raw); !valid {
		return false
	}
	if path[0] == '/' || path[len(path) - 1] == '/' {
		return false
	}
	for b in raw {
		if b < 0x20 || b == 0x7F || b == '\\' ||
		   b == ':' || b == '<' || b == '>' || b == '"' || b == '|' || b == '?' || b == '*' {
			return false
		}
	}
	seg_start := 0
	for i := 0; i <= len(path); i += 1 {
		if i < len(path) && path[i] != '/' {
			continue
		}
		seg := path[seg_start:i]
		if len(seg) == 0 || seg == "." || seg == ".." {
			return false
		}
		if seg[len(seg) - 1] == ' ' || seg[len(seg) - 1] == '.' {
			return false
		}
		if len(seg) >= 2 && is_ascii_alpha(seg[0]) && seg[1] == ':' {
			return false
		}
		if is_windows_reserved_name(seg) {
			return false
		}
		seg_start = i + 1
	}
	return true
}

// Validates an explicit store entry alias (valid UTF-8, no control chars, no `/` or `\`).
@(require_results)
validate_store_alias :: proc "contextless" (alias: string) -> bool {
	if len(alias) == 0 || len(alias) > STORE_PATH_MAX_BYTES {
		return false
	}
	raw := transmute([]u8)alias
	if valid, _ := kernel.utf8_valid(raw); !valid {
		return false
	}
	for b in raw {
		if b < 0x20 || b == 0x7F || b == '/' || b == '\\' {
			return false
		}
	}
	return true
}

// --- Wire Encoding / Decoding ----------------------------------------------------------------------------

@(private = "file")
man_append_u8 :: proc(b: ^[dynamic]u8, v: u8) -> bool {
	_, err := append(b, v)
	return err == nil
}

@(private = "file")
man_append_u16 :: proc(b: ^[dynamic]u8, v: u16) -> bool {
	buf: [2]u8
	intrinsics.unaligned_store((^u16le)(&buf[0]), u16le(v))
	_, err := append(b, ..buf[:])
	return err == nil
}

@(private = "file")
man_append_u32 :: proc(b: ^[dynamic]u8, v: u32) -> bool {
	buf: [4]u8
	intrinsics.unaligned_store((^u32le)(&buf[0]), u32le(v))
	_, err := append(b, ..buf[:])
	return err == nil
}

@(private = "file")
man_append_u64 :: proc(b: ^[dynamic]u8, v: u64) -> bool {
	buf: [8]u8
	intrinsics.unaligned_store((^u64le)(&buf[0]), u64le(v))
	_, err := append(b, ..buf[:])
	return err == nil
}

@(private = "file")
man_append_str :: proc(b: ^[dynamic]u8, s: string) -> Store_Manifest_Error {
	if u64(len(s)) > u64(max(u32)) {
		return .Bad_Data
	}
	raw := transmute([]u8)s
	if len(raw) > 0 {
		if valid, _ := kernel.utf8_valid(raw); !valid {
			return .Bad_Utf8
		}
	}
	if !man_append_u32(b, u32(len(s))) {
		return .Out_Of_Memory
	}
	if len(raw) > 0 {
		_, err := append(b, ..raw)
		if err != nil {
			return .Out_Of_Memory
		}
	}
	return .None
}

@(private = "file")
man_read_u8 :: proc "contextless" (src: []u8, pos: ^int) -> (u8, bool) {
	if pos^ >= len(src) {
		return 0, false
	}
	v := src[pos^]
	pos^ += 1
	return v, true
}

@(private = "file")
man_read_u16 :: proc "contextless" (src: []u8, pos: ^int) -> (u16, bool) {
	if len(src) - pos^ < 2 {
		return 0, false
	}
	v := u16(intrinsics.unaligned_load((^u16le)(raw_data(src)[pos^:])))
	pos^ += 2
	return v, true
}

@(private = "file")
man_read_u32 :: proc "contextless" (src: []u8, pos: ^int) -> (u32, bool) {
	if len(src) - pos^ < 4 {
		return 0, false
	}
	v := u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos^:])))
	pos^ += 4
	return v, true
}

@(private = "file")
man_read_u64 :: proc "contextless" (src: []u8, pos: ^int) -> (u64, bool) {
	if len(src) - pos^ < 8 {
		return 0, false
	}
	v := u64(intrinsics.unaligned_load((^u64le)(raw_data(src)[pos^:])))
	pos^ += 8
	return v, true
}

@(private = "file")
man_read_str :: proc(src: []u8, pos: ^int, allocator: runtime.Allocator) -> (s: string, err: Store_Manifest_Error) {
	n, ok := man_read_u32(src, pos)
	if !ok || u64(n) > u64(len(src) - pos^) {
		return "", .Truncated
	}
	raw := src[pos^ : pos^ + int(n)]
	pos^ += int(n)
	if len(raw) == 0 {
		return "", .None
	}
	if valid, _ := kernel.utf8_valid(raw); !valid {
		return "", .Bad_Utf8
	}
	out, cerr := strings.clone(string(raw), allocator)
	if cerr != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

// Serializes `m` into a binary little-endian buffer with magic, header, entries, indexes, and
// trailing hardware-accelerated IEEE CRC-32 checksum.
@(require_results)
encode_manifest :: proc(m: ^Store_Manifest, allocator := context.allocator) -> (data: []u8, err: Store_Manifest_Error) {
	if m == nil {
		return nil, .Bad_Data
	}
	ver := m.version if m.version != 0 else STORE_MANIFEST_VERSION
	if ver != STORE_MANIFEST_VERSION {
		return nil, .Unsupported_Version
	}
	if u64(len(m.files)) > u64(STORE_MANIFEST_MAX_FILES) || u64(len(m.indexes)) > u64(STORE_MANIFEST_MAX_INDEXES) {
		return nil, .Bad_Data
	}

	buf, berr := make([dynamic]u8, 0, 128 + len(m.files) * 128 + len(m.indexes) * 64, allocator)
	if berr != nil {
		return nil, .Out_Of_Memory
	}
	defer if err != .None {
		delete(buf)
	}

	magic := STORE_MANIFEST_MAGIC
	if _, aerr := append(&buf, ..(transmute([]u8)magic)); aerr != nil {
		return nil, .Out_Of_Memory
	}
	if !man_append_u16(&buf, ver) ||
	   !man_append_u16(&buf, 0) ||
	   !man_append_u64(&buf, m.manifest_gen) ||
	   !man_append_u32(&buf, m.next_file_id) ||
	   !man_append_u32(&buf, m.next_idx_id) ||
	   !man_append_u64(&buf, m.next_seg_gen) ||
	   !man_append_u64(&buf, m.raw_cap_bytes) ||
	   !man_append_u32(&buf, u32(len(m.files))) ||
	   !man_append_u32(&buf, u32(len(m.indexes))) {
		return nil, .Out_Of_Memory
	}

	for &f in m.files {
		if !validate_store_path(f.path) {
			return nil, .Bad_Path
		}
		if len(f.alias) > 0 {
			if valid, _ := kernel.utf8_valid(transmute([]u8)f.alias); !valid {
				return nil, .Bad_Utf8
			}
			if !validate_store_alias(f.alias) {
				return nil, .Bad_Data
			}
		}
		if f.file_id == 0 || f.record_mode > max(Store_Record_Mode) || f.root_kind > max(tape.Kind) {
			return nil, .Bad_Data
		}
		if u64(len(f.tags)) > u64(STORE_MANIFEST_MAX_TAGS) || u64(len(f.columns)) > u64(STORE_MANIFEST_MAX_COLS) {
			return nil, .Bad_Data
		}
		if !man_append_u32(&buf, f.file_id) ||
		   !man_append_u64(&buf, f.generation) ||
		   !man_append_u64(&buf, f.synced_gen) ||
		   !man_append_u64(&buf, f.exported_gen) {
			return nil, .Out_Of_Memory
		}
		if serr := man_append_str(&buf, f.path); serr != .None { return nil, serr }
		if serr := man_append_str(&buf, f.alias); serr != .None { return nil, serr }
		if !man_append_u16(&buf, u16(f.origin_format)) ||
		   !man_append_u8(&buf, f.origin_framing) ||
		   !man_append_u8(&buf, f.origin_compression) ||
		   !man_append_u8(&buf, u8(f.record_mode)) ||
		   !man_append_u8(&buf, 1 if f.has_raw else 0) ||
		   !man_append_u8(&buf, u8(f.root_kind)) ||
		   !man_append_u8(&buf, 0) ||
		   !man_append_u64(&buf, f.row_count) ||
		   !man_append_u64(&buf, f.byte_size) ||
		   !man_append_u64(&buf, f.bstury_size) ||
		   !man_append_u32(&buf, u32(len(f.tags))) {
			return nil, .Out_Of_Memory
		}
		for t in f.tags {
			if serr := man_append_str(&buf, t); serr != .None { return nil, serr }
		}
		if serr := man_append_str(&buf, f.source_path); serr != .None { return nil, serr }
		if !man_append_u64(&buf, u64(f.source_mtime)) ||
		   !man_append_u64(&buf, f.source_size) ||
		   !man_append_u64(&buf, f.source_hash) ||
		   !man_append_u32(&buf, u32(len(f.columns))) {
			return nil, .Out_Of_Memory
		}
		for c in f.columns {
			if serr := man_append_str(&buf, c); serr != .None { return nil, serr }
		}
	}

	for &ix in m.indexes {
		if ix.idx_id == 0 || ix.kind > max(Store_Index_Kind) || len(ix.name) == 0 {
			return nil, .Bad_Data
		}
		if u64(len(ix.delta_segs)) > u64(STORE_MANIFEST_MAX_DELTAS) {
			return nil, .Bad_Data
		}
		if !man_append_u32(&buf, ix.idx_id) ||
		   !man_append_u8(&buf, u8(ix.kind)) ||
		   !man_append_u8(&buf, 1 if ix.unique else 0) ||
		   !man_append_u8(&buf, ix.key_mode) ||
		   !man_append_u8(&buf, 0) ||
		   !man_append_u32(&buf, ix.file_id) {
			return nil, .Out_Of_Memory
		}
		if serr := man_append_str(&buf, ix.name); serr != .None { return nil, serr }
		if serr := man_append_str(&buf, ix.path_expr); serr != .None { return nil, serr }
		if !man_append_u64(&buf, ix.seed) ||
		   !man_append_u64(&buf, ix.base_seg_gen) ||
		   !man_append_u32(&buf, u32(len(ix.delta_segs))) {
			return nil, .Out_Of_Memory
		}
		for ds in ix.delta_segs {
			if !man_append_u64(&buf, ds.seg_gen) ||
			   !man_append_u32(&buf, ds.file_id) ||
			   !man_append_u64(&buf, ds.file_gen) ||
			   !man_append_u8(&buf, 1 if ds.tombstone else 0) {
				return nil, .Out_Of_Memory
			}
		}
	}

	crc := hash.crc32(buf[:])
	if !man_append_u32(&buf, crc) {
		return nil, .Out_Of_Memory
	}
	shrink(&buf)
	return buf[:], .None
}

// Decodes and strictly validates a binary `manifest.stdb` payload (magic, version, IEEE CRC-32,
// bounds, UTF-8, path safety, enum ranges, and trailing bytes).
@(require_results)
decode_manifest :: proc(data: []u8, allocator := context.allocator) -> (m: Store_Manifest, err: Store_Manifest_Error) {
	// Minimum size: 8 magic + 44 header + 4 crc = 56 bytes.
	if len(data) < 56 {
		if len(data) >= 8 && string(data[:8]) != STORE_MANIFEST_MAGIC {
			return {}, .Bad_Magic
		}
		return {}, .Truncated
	}
	if string(data[:8]) != STORE_MANIFEST_MAGIC {
		return {}, .Bad_Magic
	}
	payload := data[:len(data) - 4]
	want_crc := u32(intrinsics.unaligned_load((^u32le)(raw_data(data)[len(data) - 4:])))
	if hash.crc32(payload) != want_crc {
		return {}, .Bad_Checksum
	}

	pos := 8
	ver, ok_v := man_read_u16(payload, &pos)
	res_u16, ok_r := man_read_u16(payload, &pos)
	if !ok_v || !ok_r {
		return {}, .Truncated
	}
	if ver != STORE_MANIFEST_VERSION {
		return {}, .Unsupported_Version
	}
	if res_u16 != 0 {
		return {}, .Bad_Data
	}

	manifest_gen, ok1 := man_read_u64(payload, &pos)
	next_file_id, ok2 := man_read_u32(payload, &pos)
	next_idx_id, ok3 := man_read_u32(payload, &pos)
	next_seg_gen, ok4 := man_read_u64(payload, &pos)
	raw_cap_bytes, ok5 := man_read_u64(payload, &pos)
	file_count, ok6 := man_read_u32(payload, &pos)
	index_count, ok7 := man_read_u32(payload, &pos)
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 || !ok7 {
		return {}, .Truncated
	}
	if file_count > STORE_MANIFEST_MAX_FILES || index_count > STORE_MANIFEST_MAX_INDEXES {
		return {}, .Bad_Data
	}
	// Pre-allocation lower bound: each file entry is at least 96 bytes; each index entry at least 36 bytes.
	if u64(file_count) * 96 > u64(len(payload) - pos) || u64(index_count) * 36 > u64(len(payload) - pos) {
		return {}, .Truncated
	}

	res := store_manifest_init(allocator)
	res.version = ver
	res.manifest_gen = manifest_gen
	res.next_file_id = next_file_id
	res.next_idx_id = next_idx_id
	res.next_seg_gen = next_seg_gen
	res.raw_cap_bytes = raw_cap_bytes
	defer if err != .None {
		destroy_manifest(&res)
	}

	if file_count > 0 {
		if rerr := reserve(&res.files, int(file_count)); rerr != nil {
			return {}, .Out_Of_Memory
		}
	}
	seen_file_ids, sferr := make(map[u32]bool, int(file_count), allocator)
	if sferr != nil { return {}, .Out_Of_Memory }
	defer delete(seen_file_ids)
	seen_paths, sperr := make(map[string]bool, int(file_count), allocator)
	if sperr != nil { return {}, .Out_Of_Memory }
	defer delete(seen_paths)
	seen_aliases, saerr := make(map[string]bool, int(file_count), allocator)
	if saerr != nil { return {}, .Out_Of_Memory }
	defer delete(seen_aliases)
	max_file_id := u32(0)

	for _ in 0 ..< file_count {
		fe: Store_File_Entry
		f_ok := false
		defer if !f_ok { destroy_file_entry(&fe, allocator) }

		ok: bool
		fe.file_id, ok = man_read_u32(payload, &pos); if !ok { return {}, .Truncated }
		if fe.file_id == 0 { return {}, .Bad_Data }
		if _, dup := seen_file_ids[fe.file_id]; dup { return {}, .Bad_Data }
		if fe.file_id > max_file_id { max_file_id = fe.file_id }
		fe.generation, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }
		fe.synced_gen, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }
		fe.exported_gen, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }
		fe.path = man_read_str(payload, &pos, allocator) or_return
		if !validate_store_path(fe.path) {
			return {}, .Bad_Path
		}
		if _, dup := seen_paths[fe.path]; dup { return {}, .Bad_Data }
		fe.alias = man_read_str(payload, &pos, allocator) or_return
		if len(fe.alias) > 0 {
			if !validate_store_alias(fe.alias) { return {}, .Bad_Data }
			if _, dup := seen_aliases[fe.alias]; dup { return {}, .Bad_Data }
		}
		ofmt, ok_of := man_read_u16(payload, &pos); if !ok_of { return {}, .Truncated }
		fe.origin_format = tape.Format_Id(ofmt)
		fe.origin_framing, ok = man_read_u8(payload, &pos); if !ok { return {}, .Truncated }
		fe.origin_compression, ok = man_read_u8(payload, &pos); if !ok { return {}, .Truncated }
		rm_b, ok_rm := man_read_u8(payload, &pos); if !ok_rm { return {}, .Truncated }
		if rm_b > u8(max(Store_Record_Mode)) { return {}, .Bad_Data }
		fe.record_mode = Store_Record_Mode(rm_b)
		hr_b, ok_hr := man_read_u8(payload, &pos); if !ok_hr { return {}, .Truncated }
		if hr_b > 1 { return {}, .Bad_Data }
		fe.has_raw = hr_b == 1
		rk_b, ok_rk := man_read_u8(payload, &pos); if !ok_rk { return {}, .Truncated }
		if rk_b > u8(max(tape.Kind)) { return {}, .Bad_Data }
		fe.root_kind = tape.Kind(rk_b)
		pad_b, ok_p := man_read_u8(payload, &pos); if !ok_p { return {}, .Truncated }
		if pad_b != 0 { return {}, .Bad_Data }

		fe.row_count, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }
		fe.byte_size, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }
		fe.bstury_size, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }

		tag_n, ok_tn := man_read_u32(payload, &pos); if !ok_tn { return {}, .Truncated }
		if tag_n > STORE_MANIFEST_MAX_TAGS || u64(tag_n) * 4 > u64(len(payload) - pos) {
			return {}, .Truncated if tag_n <= STORE_MANIFEST_MAX_TAGS else .Bad_Data
		}
		if tag_n > 0 {
			tags, terr := make([]string, int(tag_n), allocator)
			if terr != nil { return {}, .Out_Of_Memory }
			fe.tags = tags
			for ti in 0 ..< int(tag_n) {
				fe.tags[ti] = man_read_str(payload, &pos, allocator) or_return
			}
		}

		fe.source_path = man_read_str(payload, &pos, allocator) or_return
		mt_u, ok_mt := man_read_u64(payload, &pos); if !ok_mt { return {}, .Truncated }
		fe.source_mtime = i64(mt_u)
		fe.source_size, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }
		fe.source_hash, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }

		col_n, ok_cn := man_read_u32(payload, &pos); if !ok_cn { return {}, .Truncated }
		if col_n > STORE_MANIFEST_MAX_COLS || u64(col_n) * 4 > u64(len(payload) - pos) {
			return {}, .Truncated if col_n <= STORE_MANIFEST_MAX_COLS else .Bad_Data
		}
		if col_n > 0 {
			cols, cerr := make([]string, int(col_n), allocator)
			if cerr != nil { return {}, .Out_Of_Memory }
			fe.columns = cols
			for ci in 0 ..< int(col_n) {
				fe.columns[ci] = man_read_str(payload, &pos, allocator) or_return
			}
		}

		if _, aerr := append(&res.files, fe); aerr != nil {
			return {}, .Out_Of_Memory
		}
		f_ok = true
		seen_file_ids[fe.file_id] = true
		seen_paths[fe.path] = true
		if len(fe.alias) > 0 {
			seen_aliases[fe.alias] = true
		}
	}
	if res.next_file_id == 0 || res.next_file_id <= max_file_id {
		return {}, .Bad_Data
	}

	if index_count > 0 {
		if rerr := reserve(&res.indexes, int(index_count)); rerr != nil {
			return {}, .Out_Of_Memory
		}
	}
	seen_idx_ids, sierr := make(map[u32]bool, int(index_count), allocator)
	if sierr != nil { return {}, .Out_Of_Memory }
	defer delete(seen_idx_ids)
	seen_idx_names, sinerr := make(map[string]bool, int(index_count), allocator)
	if sinerr != nil { return {}, .Out_Of_Memory }
	defer delete(seen_idx_names)
	max_idx_id := u32(0)
	max_seg_gen := u64(0)

	for _ in 0 ..< index_count {
		ix: Store_Index_Entry
		ix_ok := false
		defer if !ix_ok { destroy_index_entry(&ix, allocator) }

		ok: bool
		ix.idx_id, ok = man_read_u32(payload, &pos); if !ok { return {}, .Truncated }
		if ix.idx_id == 0 { return {}, .Bad_Data }
		if _, dup := seen_idx_ids[ix.idx_id]; dup { return {}, .Bad_Data }
		if ix.idx_id > max_idx_id { max_idx_id = ix.idx_id }
		k_b, ok_k := man_read_u8(payload, &pos); if !ok_k { return {}, .Truncated }
		if k_b > u8(max(Store_Index_Kind)) { return {}, .Bad_Data }
		ix.kind = Store_Index_Kind(k_b)
		u_b, ok_u := man_read_u8(payload, &pos); if !ok_u { return {}, .Truncated }
		if u_b > 1 { return {}, .Bad_Data }
		ix.unique = u_b == 1
		ix.key_mode, ok = man_read_u8(payload, &pos); if !ok { return {}, .Truncated }
		p_b, ok_p := man_read_u8(payload, &pos); if !ok_p { return {}, .Truncated }
		if p_b != 0 { return {}, .Bad_Data }
		ix.file_id, ok = man_read_u32(payload, &pos); if !ok { return {}, .Truncated }
		if ix.kind == .Hash && ix.file_id == 0 { return {}, .Bad_Data }
		if ix.kind == .Trigram && ix.file_id != 0 { return {}, .Bad_Data }
		ix.name = man_read_str(payload, &pos, allocator) or_return
		if len(ix.name) == 0 { return {}, .Bad_Data }
		if _, dup := seen_idx_names[ix.name]; dup { return {}, .Bad_Data }
		ix.path_expr = man_read_str(payload, &pos, allocator) or_return
		ix.seed, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }
		ix.base_seg_gen, ok = man_read_u64(payload, &pos); if !ok { return {}, .Truncated }
		if ix.base_seg_gen > max_seg_gen { max_seg_gen = ix.base_seg_gen }

		dn, ok_dn := man_read_u32(payload, &pos); if !ok_dn { return {}, .Truncated }
		if dn > STORE_MANIFEST_MAX_DELTAS || u64(dn) * 21 > u64(len(payload) - pos) {
			return {}, .Truncated if dn <= STORE_MANIFEST_MAX_DELTAS else .Bad_Data
		}
		if dn > 0 {
			ds, derr := make([]Store_Delta_Seg, int(dn), allocator)
			if derr != nil { return {}, .Out_Of_Memory }
			ix.delta_segs = ds
			for di in 0 ..< int(dn) {
				sg, ok_sg := man_read_u64(payload, &pos); if !ok_sg { return {}, .Truncated }
				if sg > max_seg_gen { max_seg_gen = sg }
				fid, ok_fid := man_read_u32(payload, &pos); if !ok_fid { return {}, .Truncated }
				fg, ok_fg := man_read_u64(payload, &pos); if !ok_fg { return {}, .Truncated }
				tb, ok_tb := man_read_u8(payload, &pos); if !ok_tb { return {}, .Truncated }
				if tb > 1 { return {}, .Bad_Data }
				ix.delta_segs[di] = {seg_gen = sg, file_id = fid, file_gen = fg, tombstone = tb == 1}
			}
		}

		if _, aerr := append(&res.indexes, ix); aerr != nil {
			return {}, .Out_Of_Memory
		}
		ix_ok = true
		seen_idx_ids[ix.idx_id] = true
		seen_idx_names[ix.name] = true
	}
	if res.next_idx_id == 0 || res.next_idx_id <= max_idx_id {
		return {}, .Bad_Data
	}
	if res.next_seg_gen == 0 || res.next_seg_gen <= max_seg_gen {
		return {}, .Bad_Data
	}

	if pos != len(payload) {
		return {}, .Trailing_Bytes
	}
	return res, .None
}

// --- Path & Alias Resolution Helpers ---------------------------------------------------------------------

// Resolves `path_or_alias` deterministically: exact path match first, then exact alias match.
@(require_results)
store_find_entry :: proc "contextless" (m: ^Store_Manifest, path_or_alias: string) -> (idx: int, ok: bool) {
	if m == nil || len(path_or_alias) == 0 {
		return -1, false
	}
	for &f, i in m.files {
		if f.path == path_or_alias {
			return i, true
		}
	}
	for &f, i in m.files {
		if len(f.alias) > 0 && f.alias == path_or_alias {
			return i, true
		}
	}
	return -1, false
}

@(require_results)
store_find_by_path :: proc "contextless" (m: ^Store_Manifest, path: string) -> (idx: int, ok: bool) {
	if m == nil || len(path) == 0 {
		return -1, false
	}
	for &f, i in m.files {
		if f.path == path {
			return i, true
		}
	}
	return -1, false
}

// Extracts a clean default alias (filename stem) from a logical store path (caller strips any
// outer compression extension first when desired, e.g. `"data/users.csv"` -> `"users"`).
@(require_results)
store_default_alias_for_path :: proc "contextless" (path: string) -> string {
	base := path
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' {
			base = path[i + 1:]
			break
		}
	}
	if len(base) == 0 {
		return ""
	}
	// Strip final format extension (ignoring a leading dot like `.env`).
	dot := -1
	for i := len(base) - 1; i > 0; i -= 1 {
		if base[i] == '.' {
			dot = i
			break
		}
	}
	stem := base[:dot] if dot > 0 else base
	if len(stem) > 0 && stem[0] == '.' {
		stem = stem[1:]
	}
	return stem
}

// Resolves a unique alias for `path` inside `m`:
// - If `requested_alias != ""`, verifies no other entry (except `ignore_file_id`) uses that alias or path.
// - If `requested_alias == ""`, assigns `store_default_alias_for_path(path)` only if unique across other entries, else `""`.
@(require_results)
store_assign_unique_alias :: proc "contextless" (
	m: ^Store_Manifest,
	path: string,
	requested_alias: string,
	ignore_file_id: u32 = 0,
) -> (alias: string, conflict: bool) {
	cand := requested_alias if len(requested_alias) > 0 else store_default_alias_for_path(path)
	if len(cand) == 0 {
		return "", false
	}
	if m != nil {
		for &f in m.files {
			if f.file_id == ignore_file_id {
				continue
			}
			if f.alias == cand || f.path == cand {
				if len(requested_alias) > 0 {
					return "", true
				}
				return "", false
			}
		}
	}
	return cand, false
}
