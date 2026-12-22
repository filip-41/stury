package query

import "base:runtime"
import "core:hash"
import "core:unicode"
import "core:unicode/utf8"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"

// Freestanding binary store-wide UTF-8 rune trigram inverted index codec (`indexes/<idx_id>.<seg_gen>.idx`),
// document indexer, layered base+delta top-K candidate prober, and segment merger.
//
// Invariants:
// - `freestanding_wasm32` clean: zero `core:os`, zero `context.temp_allocator`, zero mutable globals.
// - Wire integrity verified with hardware-accelerated IEEE CRC-32 (`core:hash.crc32`).
// - Every count, offset, varint, delta, flag bit, and Unicode scalar is validated before/during decode.
// - Each indexed string is capped to a 512-byte UTF-8 rune-aligned prefix, folded via `unicode.to_lower`.
// - Within each `(file_id, record_ref)` record, duplicate trigrams are merged into one posting with OR'd flags.

@(private = "file")
STORE_TRIGRAM_IDX_MAGIC :: "STDBTRIG"
@(private = "file")
STORE_TRIGRAM_IDX_VERSION :: u16(1)
@(private = "file")
STORE_TRIGRAM_MAX_STR_BYTES :: 512

@(private = "file")
STORE_TRIGRAM_HEADER_SIZE :: 24 // 8 magic + 2 ver + 2 reserved + 4 entries + 4 total_postings + 4 postings_bytes
@(private = "file")
STORE_TRIGRAM_ENTRY_SIZE :: 16 // 8 gram + 4 post_byte_off + 4 post_count
@(private = "file")
STORE_TRIGRAM_MAX_ENTRIES :: u32(1 << 24)
@(private = "file")
STORE_TRIGRAM_MAX_POSTINGS :: u32(1 << 26)
@(private = "file")
STORE_TRIGRAM_MAX_POSTING_BYTES :: u32(1 << 29)
@(private = "file")
STORE_TRIGRAM_MAX_WALK_DEPTH :: 512

Store_Trigram_Error :: enum u8 {
	None,
	Bad_Magic,
	Unsupported_Version,
	Bad_Checksum,
	Truncated,
	Trailing_Bytes,
	Bad_Data,
	Out_Of_Memory,
	Budget_Exceeded,
}

Store_Trigram_Flag :: enum u8 {
	Key   = 0,
	Value = 1,
}

Store_Trigram_Flags :: bit_set[Store_Trigram_Flag; u8]

STORE_TRIGRAM_ALL_FLAGS :: Store_Trigram_Flags{.Key, .Value}

Store_Trigram_Posting :: struct {
	file_id:    u32,
	record_ref: u32,
	flags:      Store_Trigram_Flags,
}

Store_Trigram_Entry :: struct {
	gram:     u64,
	post_off: u32,
	post_len: u32,
}

Store_Trigram_Segment :: struct {
	version:   u16,
	entries:   []Store_Trigram_Entry,
	postings:  []Store_Trigram_Posting,
	allocator: runtime.Allocator,
}

Store_Trigram_Loaded_Delta :: struct {
	meta: Store_Delta_Seg,
	seg:  ^Store_Trigram_Segment, // nil when `meta.tombstone == true`
}

Store_Trigram_Candidate :: struct {
	file_id:    u32,
	record_ref: u32,
	hits:       u32,
}

// --- Trigram Packing & Validation ------------------------------------------------------------------------

@(private = "file")
valid_unicode_scalar :: #force_inline proc "contextless" (v: u64) -> bool {
	return v <= 0x10FFFF && (v < 0xD800 || v > 0xDFFF)
}

@(require_results)
store_trigram_pack :: #force_inline proc "contextless" (r0, r1, r2: rune) -> u64 {
	return (u64(u32(r0) & 0x1FFFFF) << 42) | (u64(u32(r1) & 0x1FFFFF) << 21) | u64(u32(r2) & 0x1FFFFF)
}

@(private = "file", require_results)
store_trigram_valid_gram :: #force_inline proc "contextless" (gram: u64) -> bool {
	if (gram >> 63) != 0 {
		return false
	}
	r0 := (gram >> 42) & 0x1FFFFF
	r1 := (gram >> 21) & 0x1FFFFF
	r2 := gram & 0x1FFFFF
	return valid_unicode_scalar(r0) && valid_unicode_scalar(r1) && valid_unicode_scalar(r2)
}

destroy_store_trigram_segment :: proc(seg: ^Store_Trigram_Segment) {
	if seg == nil {
		return
	}
	a := seg.allocator
	if len(seg.entries) > 0  { delete(seg.entries, a) }
	if len(seg.postings) > 0 { delete(seg.postings, a) }
	seg^ = {}
}

// Extracts deduplicated lowercase UTF-8 rune 3-grams from `s` (capped to a 512-byte rune-aligned prefix).
@(require_results)
store_extract_trigrams :: proc(
	s: string,
	allocator := context.allocator,
) -> (grams: []u64, err: Store_Trigram_Error) {
	if len(s) == 0 {
		return nil, .None
	}
	out := make([dynamic]u64, 0, min(len(s), 64), allocator)
	defer if err != .None { delete(out) }

	pos := 0
	n_runes := 0
	r0, r1: rune
	for pos < len(s) && pos < STORE_TRIGRAM_MAX_STR_BYTES {
		r, w := utf8.decode_rune_in_string(s[pos:])
		if w <= 0 { break }
		if pos + w > STORE_TRIGRAM_MAX_STR_BYTES {
			break
		}
		pos += w
		lr := unicode.to_lower(r)
		if !valid_unicode_scalar(u64(u32(lr))) {
			lr = utf8.RUNE_ERROR
		}
		if n_runes >= 2 {
			if _, aerr := append(&out, store_trigram_pack(r0, r1, lr)); aerr != nil {
				return nil, .Out_Of_Memory
			}
		}
		r0 = r1
		r1 = lr
		n_runes += 1
	}
	if len(out) == 0 {
		delete(out)
		return nil, .None
	}
	if len(out) > 1 {
		base_sort.by(out[:], proc(a, b: u64) -> bool { return a < b })
		w := 1
		for i in 1 ..< len(out) {
			if out[i] != out[w - 1] {
				out[w] = out[i]
				w += 1
			}
		}
		resize(&out, w)
	}
	shrink(&out)
	return out[:], .None
}

// --- Incremental Builder ---------------------------------------------------------------------------------

@(private = "file")
Tri_Raw_Item :: struct {
	gram:       u64,
	file_id:    u32,
	record_ref: u32,
	flags:      Store_Trigram_Flags,
}

Store_Trigram_Builder :: struct {
	items:      [dynamic]Tri_Raw_Item,
	rec_active: bool,
	rec_file:   u32,
	rec_ref:    u32,
	rec_grams:  map[u64]Store_Trigram_Flags,
	allocator:  runtime.Allocator,
}

store_trigram_builder_init :: proc(b: ^Store_Trigram_Builder, allocator := context.allocator) {
	if b == nil {
		return
	}
	b^ = {allocator = allocator}
	b.items.allocator = allocator
	b.rec_grams = make(map[u64]Store_Trigram_Flags, 64, allocator)
}

store_trigram_builder_destroy :: proc(b: ^Store_Trigram_Builder) {
	if b == nil {
		return
	}
	delete(b.items)
	delete(b.rec_grams)
	b^ = {}
}

@(private = "file")
trigram_builder_flush_record :: proc(b: ^Store_Trigram_Builder) -> Store_Trigram_Error {
	if !b.rec_active || len(b.rec_grams) == 0 {
		b.rec_active = false
		return .None
	}
	if u64(len(b.items)) + u64(len(b.rec_grams)) > u64(STORE_TRIGRAM_MAX_POSTINGS) {
		return .Out_Of_Memory
	}
	if rerr := reserve(&b.items, len(b.items) + len(b.rec_grams)); rerr != nil {
		return .Out_Of_Memory
	}
	for gram, fl in b.rec_grams {
		if fl == {} { continue }
		if _, aerr := append(&b.items, Tri_Raw_Item{
			gram       = gram,
			file_id    = b.rec_file,
			record_ref = b.rec_ref,
			flags      = fl,
		}); aerr != nil {
			return .Out_Of_Memory
		}
	}
	clear(&b.rec_grams)
	b.rec_active = false
	return .None
}

// Adds one raw `(gram, posting)` directly to `b` (used during segment merging).
@(private = "file", require_results)
store_trigram_builder_add_posting :: proc(
	b: ^Store_Trigram_Builder,
	gram: u64,
	p: Store_Trigram_Posting,
) -> Store_Trigram_Error {
	if b == nil || !store_trigram_valid_gram(gram) || p.flags == {} {
		return .Bad_Data
	}
	if b.rec_active {
		if ferr := trigram_builder_flush_record(b); ferr != .None {
			return ferr
		}
	}
	if u64(len(b.items)) >= u64(STORE_TRIGRAM_MAX_POSTINGS) {
		return .Out_Of_Memory
	}
	if _, aerr := append(&b.items, Tri_Raw_Item{
		gram       = gram,
		file_id    = p.file_id,
		record_ref = p.record_ref,
		flags      = p.flags,
	}); aerr != nil {
		return .Out_Of_Memory
	}
	return .None
}

// Extracts lowercase UTF-8 rune 3-grams from `text` (capped to a 512-byte rune-aligned prefix) and
// deduplicates them per `(file_id, record_ref)`, merging `.Key`/`.Value` flags into one posting.
@(require_results)
store_trigram_builder_add_string :: proc(
	b: ^Store_Trigram_Builder,
	file_id: u32,
	record_ref: u32,
	text: string,
	flags: Store_Trigram_Flags,
) -> Store_Trigram_Error {
	if b == nil || flags == {} || len(text) == 0 {
		return .None
	}
	if b.rec_active && (b.rec_file != file_id || b.rec_ref != record_ref) {
		if ferr := trigram_builder_flush_record(b); ferr != .None {
			return ferr
		}
	}
	b.rec_active = true
	b.rec_file = file_id
	b.rec_ref = record_ref

	pos := 0
	n_runes := 0
	r0, r1: rune
	for pos < len(text) && pos < STORE_TRIGRAM_MAX_STR_BYTES {
		r, w := utf8.decode_rune_in_string(text[pos:])
		if w <= 0 { break }
		if pos + w > STORE_TRIGRAM_MAX_STR_BYTES {
			break
		}
		pos += w
		lr := unicode.to_lower(r)
		if !valid_unicode_scalar(u64(u32(lr))) {
			lr = utf8.RUNE_ERROR
		}
		if n_runes >= 2 {
			g := store_trigram_pack(r0, r1, lr)
			if existing, ok := b.rec_grams[g]; ok {
				b.rec_grams[g] = existing | flags
			} else {
				b.rec_grams[g] = flags
			}
		}
		r0 = r1
		r1 = lr
		n_runes += 1
	}
	return .None
}

@(private = "file")
index_tape_subtree :: proc(
	b: ^Store_Trigram_Builder,
	doc: ^tape.Document,
	root_idx: tape.Node_Index,
	file_id: u32,
	record_ref: u32,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Store_Trigram_Error {
	if doc == nil || uint(root_idx) >= uint(len(doc.nodes)) {
		return .None
	}
	Frame :: struct {
		ch:     tape.Children,
		is_obj: bool,
	}
	r := tape.Reader{doc = doc}
	root_tok := doc.nodes[root_idx]
	if root_tok.kind == .String || root_tok.kind == .Plain {
		txt, st := tape.decode_text_into(doc, root_tok, scratch)
		if st == .Out_Of_Memory { return .Out_Of_Memory }
		if st == .Ok {
			return store_trigram_builder_add_string(b, file_id, record_ref, txt, {.Value})
		}
		return .None
	}
	if root_tok.kind != .Object && root_tok.kind != .Array {
		return .None
	}

	stack := make([dynamic]Frame, 0, 16, allocator)
	defer {
		for &fr in stack { tape.destroy_children(&fr.ch) }
		delete(stack)
	}

	ch0, pres0, cerr0 := tape.children(r, root_idx, allocator)
	if cerr0 != nil { return .Out_Of_Memory }
	if pres0 != .Found { return .None }
	if _, aerr := append(&stack, Frame{ch = ch0, is_obj = root_tok.kind == .Object}); aerr != nil {
		tape.destroy_children(&ch0)
		return .Out_Of_Memory
	}

	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		kn, vn, np := tape.next_child(r, &top.ch)
		if np != .Found {
			tape.destroy_children(&top.ch)
			pop(&stack)
			continue
		}
		if top.is_obj {
			ktok := tape.cell_key(r, top.ch) if kn == tape.NO_NODE else doc.nodes[kn]
			ks, kst := tape.decode_text_into(doc, ktok, scratch)
			if kst == .Out_Of_Memory { return .Out_Of_Memory }
			if kst == .Ok && len(ks) > 0 {
				if aerr := store_trigram_builder_add_string(b, file_id, record_ref, ks, {.Key}); aerr != .None {
					return aerr
				}
			}
		}
		if vn == tape.NO_NODE || uint(vn) >= uint(len(doc.nodes)) {
			continue
		}
		vtok := doc.nodes[vn]
		if vtok.kind == .String || vtok.kind == .Plain {
			vs, vst := tape.decode_text_into(doc, vtok, scratch)
			if vst == .Out_Of_Memory { return .Out_Of_Memory }
			if vst == .Ok && len(vs) > 0 {
				if aerr := store_trigram_builder_add_string(b, file_id, record_ref, vs, {.Value}); aerr != .None {
					return aerr
				}
			}
		} else if (vtok.kind == .Object || vtok.kind == .Array) && len(stack) < STORE_TRIGRAM_MAX_WALK_DEPTH {
			cch, cpres, ccerr := tape.children(r, vn, allocator)
			if ccerr != nil { return .Out_Of_Memory }
			if cpres == .Found {
				if _, aerr := append(&stack, Frame{ch = cch, is_obj = vtok.kind == .Object}); aerr != nil {
					tape.destroy_children(&cch)
					return .Out_Of_Memory
				}
			}
		}
	}
	return .None
}

// Indexes all keys and string values of `doc` into `b` according to `record_mode`:
// - `.Tabular_Rows`: each row `i` in root array is indexed under `(file_id, record_ref = i)`.
// - `.Single_Doc` / `.Framed_Docs`: entire document is indexed under `(file_id, record_ref = record_ref_override)`.
@(require_results)
store_trigram_builder_index_document :: proc(
	b: ^Store_Trigram_Builder,
	doc: ^tape.Document,
	file_id: u32,
	record_mode: Store_Record_Mode,
	record_ref_override := u32(0),
) -> Store_Trigram_Error {
	if b == nil || doc == nil || len(doc.nodes) == 0 {
		return .None
	}
	scratch := make([dynamic]u8, 0, 256, b.allocator)
	defer delete(scratch)

	if record_mode == .Tabular_Rows && doc.nodes[tape.ROOT].kind == .Array {
		r := tape.Reader{doc = doc}
		ch, pres, cerr := tape.children(r, tape.ROOT, b.allocator)
		if cerr != nil { return .Out_Of_Memory }
		if pres != .Found { return .None }
		defer tape.destroy_children(&ch)

		row_ref := u32(0)
		for {
			_, vn, np := tape.next_child(r, &ch)
			if np != .Found { break }
			if ierr := index_tape_subtree(b, doc, vn, file_id, row_ref, &scratch, b.allocator); ierr != .None {
				return ierr
			}
			row_ref += 1
		}
		return .None
	}

	return index_tape_subtree(b, doc, tape.ROOT, file_id, record_ref_override, &scratch, b.allocator)
}

// Seals `b` into an immutable sorted `Store_Trigram_Segment`. Caller frees with `destroy_store_trigram_segment`.
@(require_results)
store_trigram_builder_finish :: proc(
	b: ^Store_Trigram_Builder,
	allocator := context.allocator,
) -> (seg: Store_Trigram_Segment, err: Store_Trigram_Error) {
	if b == nil {
		return {}, .Bad_Data
	}
	if ferr := trigram_builder_flush_record(b); ferr != .None {
		return {}, ferr
	}

	res := Store_Trigram_Segment {
		version   = STORE_TRIGRAM_IDX_VERSION,
		allocator = allocator,
	}
	if len(b.items) == 0 {
		return res, .None
	}

	if len(b.items) > 1 {
		base_sort.by(b.items[:], proc(a, c: Tri_Raw_Item) -> bool {
			if a.gram != c.gram { return a.gram < c.gram }
			if a.file_id != c.file_id { return a.file_id < c.file_id }
			return a.record_ref < c.record_ref
		})
	}

	// Deduplicate `(gram, file_id, record_ref)` by OR-ing flags and count distinct trigrams.
	w := 0
	n_entries := 0
	for it in b.items {
		if w > 0 &&
		   b.items[w - 1].gram == it.gram &&
		   b.items[w - 1].file_id == it.file_id &&
		   b.items[w - 1].record_ref == it.record_ref {
			b.items[w - 1].flags |= it.flags
			continue
		}
		if w == 0 || b.items[w - 1].gram != it.gram {
			n_entries += 1
		}
		b.items[w] = it
		w += 1
	}
	if u64(n_entries) > u64(STORE_TRIGRAM_MAX_ENTRIES) || u64(w) > u64(STORE_TRIGRAM_MAX_POSTINGS) {
		return {}, .Out_Of_Memory
	}

	defer if err != .None {
		destroy_store_trigram_segment(&res)
	}
	entries, eerr := make([]Store_Trigram_Entry, n_entries, allocator)
	if eerr != nil { return {}, .Out_Of_Memory }
	res.entries = entries

	postings, perr := make([]Store_Trigram_Posting, w, allocator)
	if perr != nil { return {}, .Out_Of_Memory }
	res.postings = postings

	ei := 0
	i := 0
	for i < w {
		g := b.items[i].gram
		start := i
		for i < w && b.items[i].gram == g {
			postings[i] = {
				file_id    = b.items[i].file_id,
				record_ref = b.items[i].record_ref,
				flags      = b.items[i].flags,
			}
			i += 1
		}
		entries[ei] = {
			gram     = g,
			post_off = u32(start),
			post_len = u32(i - start),
		}
		ei += 1
	}
	return res, .None
}

// --- Binary Wire Codec (Header + Sorted Trigram Table + Varint/Delta Postings + IEEE CRC-32) -------------

@(private = "file")
tri_append_uleb32 :: proc(dst: ^[dynamic]u8, v: u32) -> bool {
	x := v
	for {
		b := u8(x & 0x7F)
		x >>= 7
		if x != 0 {
			b |= 0x80
		}
		if _, err := append(dst, b); err != nil {
			return false
		}
		if x == 0 {
			return true
		}
	}
}

@(private = "file")
tri_read_uleb32 :: proc "contextless" (src: []u8, pos: ^int) -> (val: u32, ok: bool) {
	shift := u32(0)
	res := u32(0)
	for step in 0 ..< 5 {
		if pos^ >= len(src) {
			return 0, false
		}
		b := src[pos^]
		pos^ += 1
		if step == 4 && (b & 0xF0) != 0 {
			return 0, false // 5th byte overflow (> u32)
		}
		if step > 0 && b == 0 {
			return 0, false // non-canonical overlong varint
		}
		res |= u32(b & 0x7F) << shift
		if (b & 0x80) == 0 {
			return res, true
		}
		shift += 7
	}
	return 0, false
}

// Serializes `seg` with delta+varint encoded postings and trailing IEEE CRC-32 checksum.
@(require_results)
encode_store_trigram_segment :: proc(
	seg: ^Store_Trigram_Segment,
	allocator := context.allocator,
) -> (data: []u8, err: Store_Trigram_Error) {
	if seg == nil {
		return nil, .Bad_Data
	}
	ver := seg.version if seg.version != 0 else STORE_TRIGRAM_IDX_VERSION
	if ver != STORE_TRIGRAM_IDX_VERSION {
		return nil, .Unsupported_Version
	}
	ne := len(seg.entries)
	np := len(seg.postings)
	if u64(ne) > u64(STORE_TRIGRAM_MAX_ENTRIES) || u64(np) > u64(STORE_TRIGRAM_MAX_POSTINGS) {
		return nil, .Bad_Data
	}
	if ne == 0 && np != 0 {
		return nil, .Bad_Data
	}

	// Encode varint/delta postings stream first so exact byte offsets are known for the sorted table.
	pstream := make([dynamic]u8, 0, np * 4, allocator)
	defer delete(pstream)

	offsets, oerr := make([]u32, ne, allocator)
	if oerr != nil { return nil, .Out_Of_Memory }
	defer delete(offsets, allocator)

	total_p := u64(0)
	for e, ei in seg.entries {
		if !store_trigram_valid_gram(e.gram) || e.post_len == 0 {
			return nil, .Bad_Data
		}
		if ei > 0 && seg.entries[ei - 1].gram >= e.gram {
			return nil, .Bad_Data
		}
		if u64(e.post_off) + u64(e.post_len) > u64(np) {
			return nil, .Bad_Data
		}
		if u64(len(pstream)) > u64(STORE_TRIGRAM_MAX_POSTING_BYTES) {
			return nil, .Out_Of_Memory
		}
		offsets[ei] = u32(len(pstream))

		ps := seg.postings[e.post_off : e.post_off + e.post_len]
		prev_fid := u32(0)
		prev_ref := u32(0)
		for p, pi in ps {
			fl_b := transmute(u8)p.flags
			if fl_b == 0 || (fl_b & ~transmute(u8)STORE_TRIGRAM_ALL_FLAGS) != 0 {
				return nil, .Bad_Data
			}
			df: u32
			dr: u32
			if pi == 0 {
				df = p.file_id
				dr = p.record_ref
			} else {
				if p.file_id < prev_fid || (p.file_id == prev_fid && p.record_ref <= prev_ref) {
					return nil, .Bad_Data
				}
				df = p.file_id - prev_fid
				dr = (p.record_ref - prev_ref) if df == 0 else p.record_ref
			}
			if !tri_append_uleb32(&pstream, df) || !tri_append_uleb32(&pstream, dr) {
				return nil, .Out_Of_Memory
			}
			if _, ferr := append(&pstream, fl_b); ferr != nil {
				return nil, .Out_Of_Memory
			}
			prev_fid = p.file_id
			prev_ref = p.record_ref
		}
		total_p += u64(e.post_len)
	}
	if total_p != u64(np) || u64(len(pstream)) > u64(STORE_TRIGRAM_MAX_POSTING_BYTES) {
		return nil, .Bad_Data
	}

	total_bytes := u64(STORE_TRIGRAM_HEADER_SIZE) + u64(ne) * STORE_TRIGRAM_ENTRY_SIZE + u64(len(pstream)) + 4
	if total_bytes > u64(max(int)) {
		return nil, .Out_Of_Memory
	}
	buf, berr := make([dynamic]u8, 0, int(total_bytes), allocator)
	if berr != nil { return nil, .Out_Of_Memory }
	defer if err != .None { delete(buf) }

	magic := STORE_TRIGRAM_IDX_MAGIC
	if _, aerr := append(&buf, ..(transmute([]u8)magic)); aerr != nil { return nil, .Out_Of_Memory }
	if !append_u16le(&buf, ver) ||
	   !append_u16le(&buf, 0) ||
	   !append_u32le(&buf, u32(ne)) ||
	   !append_u32le(&buf, u32(np)) ||
	   !append_u32le(&buf, u32(len(pstream))) {
		return nil, .Out_Of_Memory
	}
	for e, ei in seg.entries {
		if !append_u64le(&buf, e.gram) ||
		   !append_u32le(&buf, offsets[ei]) ||
		   !append_u32le(&buf, e.post_len) {
			return nil, .Out_Of_Memory
		}
	}
	if len(pstream) > 0 {
		if _, aerr := append(&buf, ..pstream[:]); aerr != nil {
			return nil, .Out_Of_Memory
		}
	}
	crc := hash.crc32(buf[:])
	if !append_u32le(&buf, crc) {
		return nil, .Out_Of_Memory
	}
	shrink(&buf)
	return buf[:], .None
}

// Decodes and strictly validates a binary `STDBTRIG` segment before/during every allocation.
@(require_results)
decode_store_trigram_segment :: proc(
	data: []u8,
	allocator := context.allocator,
) -> (seg: Store_Trigram_Segment, err: Store_Trigram_Error) {
	if len(data) < STORE_TRIGRAM_HEADER_SIZE + 4 {
		if len(data) >= 8 && string(data[:8]) != STORE_TRIGRAM_IDX_MAGIC {
			return {}, .Bad_Magic
		}
		return {}, .Truncated
	}
	if string(data[:8]) != STORE_TRIGRAM_IDX_MAGIC {
		return {}, .Bad_Magic
	}
	payload := data[:len(data) - 4]
	want_crc := read_u32le_at(data, len(data) - 4)
	if hash.crc32(payload) != want_crc {
		return {}, .Bad_Checksum
	}

	ver := read_u16le_at(payload, 8)
	if ver != STORE_TRIGRAM_IDX_VERSION {
		return {}, .Unsupported_Version
	}
	reserved := read_u16le_at(payload, 10)
	if reserved != 0 {
		return {}, .Bad_Data
	}
	ne := read_u32le_at(payload, 12)
	np := read_u32le_at(payload, 16)
	pbytes := read_u32le_at(payload, 20)

	if ne > STORE_TRIGRAM_MAX_ENTRIES || np > STORE_TRIGRAM_MAX_POSTINGS || pbytes > STORE_TRIGRAM_MAX_POSTING_BYTES {
		return {}, .Bad_Data
	}
	if ne == 0 {
		if np != 0 || pbytes != 0 {
			return {}, .Bad_Data
		}
	} else {
		// Every entry has >= 1 posting, and every posting encodes to at least 3 bytes (df, dr, flags).
		if np < ne || u64(np) * 3 > u64(pbytes) {
			return {}, .Bad_Data
		}
	}

	expected_payload := u64(STORE_TRIGRAM_HEADER_SIZE) + u64(ne) * STORE_TRIGRAM_ENTRY_SIZE + u64(pbytes)
	if u64(len(payload)) < expected_payload {
		return {}, .Truncated
	}
	if u64(len(payload)) > expected_payload {
		return {}, .Trailing_Bytes
	}

	res := Store_Trigram_Segment {
		version   = ver,
		allocator = allocator,
	}
	if ne == 0 {
		return res, .None
	}
	defer if err != .None {
		destroy_store_trigram_segment(&res)
	}

	entries, eerr := make([]Store_Trigram_Entry, int(ne), allocator)
	if eerr != nil { return {}, .Out_Of_Memory }
	res.entries = entries

	postings, perr := make([]Store_Trigram_Posting, int(np), allocator)
	if perr != nil { return {}, .Out_Of_Memory }
	res.postings = postings

	table_pos := STORE_TRIGRAM_HEADER_SIZE
	pstream := payload[STORE_TRIGRAM_HEADER_SIZE + int(ne) * STORE_TRIGRAM_ENTRY_SIZE:]
	spos := 0
	pcur := u32(0)

	for ei in 0 ..< int(ne) {
		gram := read_u64le_at(payload, table_pos)
		poff := read_u32le_at(payload, table_pos + 8)
		pcnt := read_u32le_at(payload, table_pos + 12)
		table_pos += STORE_TRIGRAM_ENTRY_SIZE

		if !store_trigram_valid_gram(gram) || pcnt == 0 {
			return {}, .Bad_Data
		}
		if ei > 0 && entries[ei - 1].gram >= gram {
			return {}, .Bad_Data
		}
		if u64(pcur) + u64(pcnt) > u64(np) {
			return {}, .Bad_Data
		}
		if int(poff) != spos {
			return {}, .Bad_Data
		}

		entries[ei] = {gram = gram, post_off = pcur, post_len = pcnt}
		prev_fid := u32(0)
		prev_ref := u32(0)
		for k in u32(0) ..< pcnt {
			df, ok1 := tri_read_uleb32(pstream, &spos)
			if !ok1 { return {}, .Bad_Data }
			dr, ok2 := tri_read_uleb32(pstream, &spos)
			if !ok2 { return {}, .Bad_Data }
			if spos >= len(pstream) {
				return {}, .Truncated
			}
			fl_b := pstream[spos]
			spos += 1
			if fl_b == 0 || (fl_b & ~transmute(u8)STORE_TRIGRAM_ALL_FLAGS) != 0 {
				return {}, .Bad_Data
			}

			fid: u32
			rref: u32
			if k == 0 {
				fid = df
				rref = dr
			} else {
				if df == 0 {
					if dr == 0 { return {}, .Bad_Data }
					if u64(prev_ref) + u64(dr) > u64(max(u32)) { return {}, .Bad_Data }
					fid = prev_fid
					rref = prev_ref + dr
				} else {
					if u64(prev_fid) + u64(df) > u64(max(u32)) { return {}, .Bad_Data }
					fid = prev_fid + df
					rref = dr
				}
			}
			postings[pcur] = {
				file_id    = fid,
				record_ref = rref,
				flags      = transmute(Store_Trigram_Flags)fl_b,
			}
			pcur += 1
			prev_fid = fid
			prev_ref = rref
		}
	}

	if pcur != np || spos != int(pbytes) {
		return {}, .Bad_Data
	}
	return res, .None
}

// --- Probing & Merging -----------------------------------------------------------------------------------

// Binary-searches `seg` for `gram` and returns its sorted posting slice (or `nil` if absent).
@(require_results)
store_trigram_segment_lookup :: proc "contextless" (seg: ^Store_Trigram_Segment, gram: u64) -> []Store_Trigram_Posting {
	if seg == nil || len(seg.entries) == 0 {
		return nil
	}
	lo := 0
	hi := len(seg.entries)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		mg := seg.entries[mid].gram
		if mg == gram {
			e := seg.entries[mid]
			return seg.postings[e.post_off : e.post_off + e.post_len]
		}
		if mg < gram {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return nil
}

// Builds an O(1) lookup map from `file_id` -> owning layer:
//   -1 = inactive / tombstoned / stale
//    0 = base segment owns `file_id`
//  di+1 = delta at index `di` owns `file_id`
@(require_results)
store_trigram_owner_map :: proc(
	delta_metas: []Store_Delta_Seg,
	active_files: []Store_Active_File,
	allocator := context.allocator,
) -> (owners: map[u32]int, base_needed: bool, ok: bool) {
	oerr: runtime.Allocator_Error
	owners, oerr = make(map[u32]int, len(active_files) * 2 + 4, allocator)
	if oerr != nil { return nil, false, false }
	active_gen, gerr := make(map[u32]u64, len(active_files) * 2 + 4, allocator)
	if gerr != nil {
		delete(owners)
		return nil, false, false
	}
	defer delete(active_gen)

	for af in active_files {
		owners[af.file_id] = 0
		active_gen[af.file_id] = af.file_gen
	}
	for dm, di in delta_metas {
		fid := dm.file_id
		want_gen, is_act := active_gen[fid]
		if !is_act {
			continue
		}
		if dm.tombstone {
			owners[fid] = -1
		} else if dm.file_gen == want_gen && dm.seg_gen > 0 {
			owners[fid] = di + 1
		} else {
			owners[fid] = -1
		}
	}
	for _, layer in owners {
		if layer == 0 {
			base_needed = true
			break
		}
	}
	return owners, base_needed, true
}

@(private = "file")
build_trigram_owner_map :: proc(
	deltas: []Store_Trigram_Loaded_Delta,
	active_files: []Store_Active_File,
	allocator: runtime.Allocator,
) -> (owners: map[u32]int, base_needed: bool, ok: bool) {
	metas, merr := make([]Store_Delta_Seg, len(deltas), allocator)
	if merr != nil { return nil, false, false }
	defer delete(metas, allocator)
	for d, i in deltas {
		m := d.meta
		if !m.tombstone && d.seg == nil {
			m.seg_gen = 0
		}
		metas[i] = m
	}
	return store_trigram_owner_map(metas, active_files, allocator)
}

// Probes layered `base + deltas` for `query_str` respecting active `(file_id, file_gen)`, tombstones,
// and `flag_mask` (`{.Key, .Value}`, `{.Key}`, or `{.Value}`).
// Scores candidates by trigram overlap count and returns at most `top_k` candidates sorted by
// `(hits DESC, file_id ASC, record_ref ASC)` BEFORE any `.bstury` blobs are opened.
@(require_results)
store_trigram_probe_layered :: proc(
	base: ^Store_Trigram_Segment,
	deltas: []Store_Trigram_Loaded_Delta,
	active_files: []Store_Active_File,
	query_str: string,
	flag_mask: Store_Trigram_Flags,
	top_k: int,
	allocator := context.allocator,
	step_limit: u64 = 0,
	steps_used: ^u64 = nil,
) -> (cands: []Store_Trigram_Candidate, err: Store_Trigram_Error) {
	if len(active_files) == 0 || flag_mask == {} || top_k <= 0 {
		return nil, .None
	}
	q_grams, gerr := store_extract_trigrams(query_str, allocator)
	if gerr != .None { return nil, gerr }
	if len(q_grams) == 0 {
		return nil, .None
	}
	defer delete(q_grams, allocator)

	owners, base_needed, ook := build_trigram_owner_map(deltas, active_files, allocator)
	if !ook { return nil, .Out_Of_Memory }
	defer delete(owners)

	Rec_Key :: struct {
		file_id:    u32,
		record_ref: u32,
	}
	counts, cerr := make(map[Rec_Key]u32, 64, allocator)
	if cerr != nil { return nil, .Out_Of_Memory }
	defer delete(counts)

	score_seg :: proc(
		seg: ^Store_Trigram_Segment,
		q_grams: []u64,
		owners: ^map[u32]int,
		want_layer: int,
		flag_mask: Store_Trigram_Flags,
		counts: ^map[Rec_Key]u32,
		step_limit: u64,
		steps_used: ^u64,
		only_file_id: u32 = 0,
		filter_file := false,
	) -> Store_Trigram_Error {
		if seg == nil || len(seg.entries) == 0 {
			return .None
		}
		for g in q_grams {
			if step_limit > 0 && steps_used != nil {
				if steps_used^ >= step_limit {
					return .Budget_Exceeded
				}
				steps_used^ += 1
			}
			ps := store_trigram_segment_lookup(seg, g)
			for p in ps {
				if step_limit > 0 && steps_used != nil {
					if steps_used^ >= step_limit {
						return .Budget_Exceeded
					}
					steps_used^ += 1
				}
				if filter_file && p.file_id != only_file_id {
					continue
				}
				if (p.flags & flag_mask) == {} {
					continue
				}
				layer, active := owners^[p.file_id]
				if !active || layer != want_layer {
					continue
				}
				rk := Rec_Key{file_id = p.file_id, record_ref = p.record_ref}
				counts^[rk] = counts^[rk] + 1
			}
		}
		return .None
	}

	if base_needed && base != nil {
		if serr := score_seg(base, q_grams, &owners, 0, flag_mask, &counts, step_limit, steps_used); serr != .None {
			return nil, serr
		}
	}
	for d, di in deltas {
		if d.meta.tombstone || d.seg == nil {
			continue
		}
		if layer, active := owners[d.meta.file_id]; !active || layer != di + 1 {
			continue
		}
		if serr := score_seg(d.seg, q_grams, &owners, di + 1, flag_mask, &counts, step_limit, steps_used, d.meta.file_id, true); serr != .None {
			return nil, serr
		}
	}

	if len(counts) == 0 {
		return nil, .None
	}

	all, aerr := make([]Store_Trigram_Candidate, len(counts), allocator)
	if aerr != nil { return nil, .Out_Of_Memory }
	ci := 0
	for rk, hits in counts {
		all[ci] = {file_id = rk.file_id, record_ref = rk.record_ref, hits = hits}
		ci += 1
	}
	if len(all) > 1 {
		base_sort.by(all, proc(a, b: Store_Trigram_Candidate) -> bool {
			if a.hits != b.hits { return a.hits > b.hits }
			if a.file_id != b.file_id { return a.file_id < b.file_id }
			return a.record_ref < b.record_ref
		})
	}
	if len(all) <= top_k {
		return all, .None
	}
	capped, kerr := make([]Store_Trigram_Candidate, top_k, allocator)
	if kerr != nil {
		delete(all, allocator)
		return nil, .Out_Of_Memory
	}
	copy(capped, all[:top_k])
	delete(all, allocator)
	return capped, .None
}

// Copies all live postings for `active_files` from `base + deltas` into `b` in O(total postings).
store_trigram_builder_merge_layers :: proc(
	b: ^Store_Trigram_Builder,
	base: ^Store_Trigram_Segment,
	deltas: []Store_Trigram_Loaded_Delta,
	active_files: []Store_Active_File,
) -> Store_Trigram_Error {
	if b == nil || len(active_files) == 0 {
		return .None
	}
	owners, base_needed, ook := build_trigram_owner_map(deltas, active_files, b.allocator)
	if !ook { return .Out_Of_Memory }
	defer delete(owners)

	if base_needed && base != nil {
		for e in base.entries {
			for p in base.postings[e.post_off : e.post_off + e.post_len] {
				if layer, active := owners[p.file_id]; active && layer == 0 {
					if aerr := store_trigram_builder_add_posting(b, e.gram, p); aerr != .None {
						return aerr
					}
				}
			}
		}
	}

	for d, di in deltas {
		if d.meta.tombstone || d.seg == nil {
			continue
		}
		if layer, active := owners[d.meta.file_id]; !active || layer != di + 1 {
			continue
		}
		for e in d.seg.entries {
			for p in d.seg.postings[e.post_off : e.post_off + e.post_len] {
				if p.file_id == d.meta.file_id {
					if aerr := store_trigram_builder_add_posting(b, e.gram, p); aerr != .None {
						return aerr
					}
				}
			}
		}
	}
	return .None
}

// Merges `base + deltas` into a fresh base `Store_Trigram_Segment`, dropping all tombstoned,
// stale-generation, and inactive file postings.
@(require_results)
store_trigram_merge_segments :: proc(
	base: ^Store_Trigram_Segment,
	deltas: []Store_Trigram_Loaded_Delta,
	active_files: []Store_Active_File,
	allocator := context.allocator,
) -> (merged: Store_Trigram_Segment, err: Store_Trigram_Error) {
	if len(active_files) == 0 {
		return Store_Trigram_Segment{version = STORE_TRIGRAM_IDX_VERSION, allocator = allocator}, .None
	}
	b: Store_Trigram_Builder
	store_trigram_builder_init(&b, allocator)
	defer store_trigram_builder_destroy(&b)
	if merr := store_trigram_builder_merge_layers(&b, base, deltas, active_files); merr != .None {
		return {}, merr
	}
	return store_trigram_builder_finish(&b, allocator)
}
