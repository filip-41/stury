package bstury

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// General tree encoder: turns any `tape.Document` into compact preorder bytecode (`STREAM_TREE`) plus
// contiguous `STREAM_DICT`, `STREAM_STRINGS`, `STREAM_BYTES`, and `STREAM_NUMS`.
//
// Performance design:
// - Hoists format capabilities (`strict_num`, `is_bin`, `unheld`, `has_dates`, `has_tmpls`) outside the loop.
// - Inline SWAR `strict_number_inline` (~6 cycles) for standard decimal formats.
// - Seen-once filter (`[1024]u32`) for short string values so unique timestamps/IDs never pollute `tb.dict`,
//   keeping dictionary lookup L1-hot while still interning repeated categorical strings across the whole file.
// - Markov key predictor (`key_next: [64]u32`) predicts the next key in repeated objects with 1 inline compare.

@(private)
Tree_Buffers :: struct {
	dict:           String_Dict,
	strings:        [dynamic]u8,
	bytes:          [dynamic]u8,
	nums:           [dynamic]u8,
	tree:           [dynamic]u8,
	scratch:        [dynamic]u8,
	out_nodes:      u32,
	count_overflow: u32,
	has_dates:      bool,
	has_templates:  bool,
	// Non-nil only when non-uniform `Tabular_Ext` rows had synthetic keys materialized.
	node_remap:     []u32,
	allocator:      runtime.Allocator,
}

@(private)
tree_buffers_destroy :: proc(tb: ^Tree_Buffers) {
	dict_destroy(&tb.dict)
	delete(tb.strings)
	delete(tb.bytes)
	delete(tb.nums)
	delete(tb.tree)
	delete(tb.scratch)
	if len(tb.node_remap) > 0 {
		delete(tb.node_remap, tb.allocator)
	}
	tb^ = {}
}

// Decodes one string/plain/bytes token into a canonical byte slice (zero-copy when `!SPELLING_DECODE`,
// including `.Held` documents via `tape.span_bytes`).
@(private)
decode_scalar :: #force_inline proc(doc: ^tape.Document, t: tape.Token, scratch: ^[dynamic]u8) -> (raw: []u8, ok: bool, oom: bool) #no_bounds_check {
	if intrinsics.expect(t.spelling & tape.SPELLING_DECODE == 0, true) {
		if intrinsics.expect(.Held not_in doc.flags, true) {
			if t.lo > u64(len(doc.src)) || u64(t.n) > u64(len(doc.src)) - t.lo {
				return nil, false, false
			}
			return doc.src[t.lo:][:t.n], true, false
		}
		if t.n == 0 {
			return nil, true, false
		}
		sp := tape.span_bytes(doc, t.lo, t.n)
		return sp, len(sp) == int(t.n), false
	}
	return decode_scalar_slow(doc, t, scratch)
}

@(private, cold)
decode_scalar_slow :: #force_no_inline proc(doc: ^tape.Document, t: tape.Token, scratch: ^[dynamic]u8) -> (raw: []u8, ok: bool, oom: bool) {
	room := tape.text_room(doc, t)
	if room < 0 {
		return nil, false, false
	}
	if room == 0 {
		s, dok := tape.node_text(doc, t, nil)
		if !dok {
			return nil, false, false
		}
		return transmute([]u8)s, true, false
	}
	if len(scratch^) < room {
		if err := resize(scratch, max(room, 256)); err != nil {
			return nil, false, true
		}
	}
	s, dok := tape.node_text(doc, t, scratch[:room])
	if !dok {
		return nil, false, false
	}
	return transmute([]u8)s, true, false
}

// Encodes one `.Number` token into `nums` (binary LE) or `strings` (validated RFC 8259 `NUM_TEXT`).
@(private)
encode_number_token :: #force_inline proc(
	doc: ^tape.Document,
	idx: tape.Node_Index,
	t: tape.Token,
	is_binary_fmt: bool,
	fast_json_num: bool,
	strict_num: bool,
	exact_numbers: bool,
	nums: ^[dynamic]u8,
	strings: ^[dynamic]u8,
	tree: ^[dynamic]u8,
	scratch: ^[dynamic]u8,
) -> (ok: bool, oom: bool) #no_bounds_check {
	if intrinsics.expect(exact_numbers, false) && (!is_binary_fmt || t.spelling & tape.BINARY_NUM_TEXT != 0) {
		raw := tape.span_bytes(doc, t.lo, t.n)
		if len(raw) > 0 && tape.is_json_number(raw) {
			if !append_byte(tree, OP_VAL_NUM_TEXT) || !append_uvarint(tree, u64(len(raw))) || !append_slice(strings, raw) {
				return false, true
			}
			return true, false
		}
	}
	num: spell.Number
	nok: bool
	if intrinsics.expect(fast_json_num, true) {
		num, nok = fast_json_number_inline(doc, doc.src, t)
	} else if strict_num {
		num, nok = strict_number_inline(doc.src, t)
	} else {
		num, nok = doc_node_number(doc, idx)
	}
	if intrinsics.expect(!nok, false) {
		return encode_number_fallback(doc, t, is_binary_fmt, strings, tree, scratch)
	}
	switch num.kind {
	case .Int:
		v := i64(num.bits)
		if v >= i64(min(i32)) && v <= i64(max(i32)) {
			if !append_byte(tree, OP_VAL_I32) || !append_u32(nums, u32(i32(v))) {
				return false, true
			}
		} else {
			if !append_byte(tree, OP_VAL_I64) || !append_u64(nums, u64(v)) {
				return false, true
			}
		}
		return true, false
	case .Uint:
		if !append_byte(tree, OP_VAL_U64) || !append_u64(nums, num.bits) {
			return false, true
		}
		return true, false
	case .Float:
		// Preserve >64-bit integers, >17-digit decimals, pre-spelled binary decimals (Arrow/Parquet DECIMAL),
		// and folded binary bignums / 9-byte CBOR negative ints (`is_binary_fmt && t.n >= 9`) as exact decimal text automatically.
		if intrinsics.expect((is_binary_fmt && (t.spelling & tape.BINARY_NUM_TEXT != 0 || t.n >= 9)) || (!is_binary_fmt && t.n >= 19), false) {
			if is_binary_fmt && t.spelling & tape.BINARY_NUM_TEXT == 0 {
				var_raw, dok, doom := decode_scalar_slow(doc, t, scratch)
				if doom { return false, true }
				if dok && needs_exact_decimal(var_raw) && tape.is_json_number(var_raw) {
					if !append_byte(tree, OP_VAL_NUM_TEXT) || !append_uvarint(tree, u64(len(var_raw))) || !append_slice(strings, var_raw) {
						return false, true
					}
					return true, false
				}
			} else {
				raw := tape.span_bytes(doc, t.lo, t.n)
				if (is_binary_fmt || needs_exact_decimal(raw)) && tape.is_json_number(raw) {
					if !append_byte(tree, OP_VAL_NUM_TEXT) || !append_uvarint(tree, u64(len(raw))) || !append_slice(strings, raw) {
						return false, true
					}
					return true, false
				}
			}
		}
		f := transmute(f64)num.bits
		f32_val := f32(f)
		if transmute(u64)f64(f32_val) == num.bits {
			if !append_byte(tree, OP_VAL_F32) || !append_u32(nums, transmute(u32)f32_val) {
				return false, true
			}
		} else {
			if !append_byte(tree, OP_VAL_F64) || !append_u64(nums, num.bits) {
				return false, true
			}
		}
		return true, false
	case .Wide:
		return encode_number_fallback(doc, t, is_binary_fmt, strings, tree, scratch)
	}
	return false, false
}

@(private = "file", cold)
encode_number_fallback :: #force_no_inline proc(
	doc: ^tape.Document,
	t: tape.Token,
	is_binary_fmt: bool,
	strings, tree, scratch: ^[dynamic]u8,
) -> (ok: bool, oom: bool) {
	raw: []u8
	if !is_binary_fmt || t.spelling & tape.BINARY_NUM_TEXT != 0 {
		raw = tape.span_bytes(doc, t.lo, t.n)
	} else {
		// Binary numbers (e.g. CBOR bignums/decimals) decode via `doc.format.decode` even when `SPELLING_DECODE == 0`.
		var_raw, dok, doom := decode_scalar_slow(doc, t, scratch)
		if doom { return false, true }
		if dok { raw = var_raw }
	}
	if len(raw) == 0 || !tape.is_json_number(raw) {
		return false, false
	}
	if !append_byte(tree, OP_VAL_NUM_TEXT) || !append_uvarint(tree, u64(len(raw))) || !append_slice(strings, raw) {
		return false, true
	}
	return true, false
}

@(private = "file")
Tree_Enc_Ctx :: struct {
	tb:            ^Tree_Buffers,
	doc:           ^tape.Document,
	is_binary_fmt: bool,
	fast_json_num: bool,
	strict_num:    bool,
	exact_numbers: bool,
	has_dates:     bool,
	has_tmpls:     bool,
	// Markov predictor: `key_next[prev_key]` stores `next_key + 1` (0 = unset); index 64 predicts the
	// first key of an `.Object`, lifting hit rate on uniform record streams from ~87% to ~100%.
	prev_key:      u32,
	key_next:      [65]u32,
	// Per-key streak of consecutive unique short-string misses; skips `seen_val` hashing for high-card keys (e.g. `ts`, `id`).
	key_str_miss:  [65]u8,
	// Seen-once hash filter for short string values (<= 24 B): only intern on 2nd occurrence so unique
	// IDs/timestamps never pollute `tb.dict`.
	seen_val:      [1024]u32,
}

// Encodes one `.Key` token into `ctx.tb`.
@(private = "file")
encode_key_token :: #force_inline proc(ctx: ^Tree_Enc_Ctx, idx: tape.Node_Index, t: tape.Token) -> Error #no_bounds_check {
	tb := ctx.tb
	if intrinsics.expect(t.kind == .String && t.spelling & (tape.SPELLING_PLACED | tape.SPELLING_TEXT_KEY) == 0, true) {
		raw, ok, oom := decode_scalar(ctx.doc, t, &tb.scratch)
		if intrinsics.expect(oom, false) { return ierr(.Out_Of_Memory, "decode key") }
		if intrinsics.expect(!ok, false) { return ierr(.Bad_Data, "decode key") }

		// Fast path: check Markov-predicted key ID before hashing (inline `fast_bytes_eq`, not out-of-line memcmp).
		prev := ctx.prev_key
		if prev <= 64 {
			pred := ctx.key_next[prev]
			if pred != 0 {
				pid := pred - 1
				ent := tb.dict.spans[pid]
				if int(ent.n) == len(raw) && fast_bytes_eq(raw_data(tb.dict.bytes)[ent.lo:], raw_data(raw), len(raw)) {
					ctx.prev_key = pid
					if !append_byte(&tb.tree, u8(pid)) {
						return ierr(.Out_Of_Memory, "tree key inline")
					}
					return {}
				}
			}
		}

		id, interned, doom := dict_intern(&tb.dict, raw)
		if intrinsics.expect(doom, false) { return ierr(.Out_Of_Memory, "dict key") }
		if intrinsics.expect(interned, true) {
			if id <= u32(OP_KEY_DICT_MAX) {
				if prev <= 64 {
					ctx.key_next[prev] = id + 1
				}
				ctx.prev_key = id
				if !append_byte(&tb.tree, u8(id)) {
					return ierr(.Out_Of_Memory, "tree key inline")
				}
			} else if id <= u32(max(u16)) {
				ctx.prev_key = 65
				if !append_byte(&tb.tree, OP_KEY_DICT_U16) || !append_u16(&tb.tree, u16(id)) {
					return ierr(.Out_Of_Memory, "tree key u16")
				}
			} else {
				ctx.prev_key = 65
				if !append_byte(&tb.tree, OP_KEY_DICT_U32) || !append_u32(&tb.tree, id) {
					return ierr(.Out_Of_Memory, "tree key u32")
				}
			}
			return {}
		}
		ctx.prev_key = 65
		if !append_byte(&tb.tree, OP_KEY_STR_VAR) || !append_uvarint(&tb.tree, u64(len(raw))) || !append_slice(&tb.strings, raw) {
			return ierr(.Out_Of_Memory, "tree key raw")
		}
		return {}
	}
	return encode_key_token_slow(ctx, idx, t)
}

@(private = "file", cold)
encode_key_token_slow :: #force_no_inline proc(ctx: ^Tree_Enc_Ctx, idx: tape.Node_Index, t: tape.Token) -> Error {
	tb := ctx.tb
	ctx.prev_key = 65
	if t.spelling & tape.SPELLING_PLACED != 0 {
		if !append_byte(&tb.tree, OP_KEY_PLACED) || !append_uvarint(&tb.tree, t.lo) {
			return ierr(.Out_Of_Memory, "tree key placed")
		}
		return {}
	}
	if tape.is_doc_text_key(ctx.doc, t) {
		if !append_byte(&tb.tree, OP_KEY_TEXT_MARKER) {
			return ierr(.Out_Of_Memory, "tree text key")
		}
		return {}
	}
	if t.kind == .String || t.kind == .Plain {
		raw, ok, oom := decode_scalar(ctx.doc, t, &tb.scratch)
		if oom { return ierr(.Out_Of_Memory, "decode key") }
		if !ok { return ierr(.Bad_Data, "decode key") }
		id, interned, doom := dict_intern(&tb.dict, raw)
		if doom { return ierr(.Out_Of_Memory, "dict key") }
		if interned {
			if t.kind == .Plain {
				if !append_byte(&tb.tree, OP_KEY_PLAIN_DICT) || !append_uvarint(&tb.tree, u64(id)) {
					return ierr(.Out_Of_Memory, "tree plain key")
				}
			} else if id <= u32(OP_KEY_DICT_MAX) {
				if !append_byte(&tb.tree, u8(id)) { return ierr(.Out_Of_Memory, "tree key inline") }
			} else if id <= u32(max(u16)) {
				if !append_byte(&tb.tree, OP_KEY_DICT_U16) || !append_u16(&tb.tree, u16(id)) { return ierr(.Out_Of_Memory, "tree key u16") }
			} else {
				if !append_byte(&tb.tree, OP_KEY_DICT_U32) || !append_u32(&tb.tree, id) { return ierr(.Out_Of_Memory, "tree key u32") }
			}
			return {}
		}
		op := OP_KEY_PLAIN_VAR if t.kind == .Plain else OP_KEY_STR_VAR
		if !append_byte(&tb.tree, op) || !append_uvarint(&tb.tree, u64(len(raw))) || !append_slice(&tb.strings, raw) {
			return ierr(.Out_Of_Memory, "tree key raw")
		}
		return {}
	}
	// Non-string key (YAML null/bool/number, CBOR int/bytes): OP_KEY_TYPED followed by scalar value opcode.
	if !append_byte(&tb.tree, OP_KEY_TYPED) {
		return ierr(.Out_Of_Memory, "tree typed key")
	}
	return encode_scalar_value(ctx, idx, t, false)
}

// Encodes one scalar value token (`.Null ..= .Plain`) into `ctx.tb`.
@(private = "file")
encode_scalar_value :: #force_inline proc(ctx: ^Tree_Enc_Ctx, idx: tape.Node_Index, t: tape.Token, allow_date_tmpl: bool) -> Error #no_bounds_check {
	tb := ctx.tb
	#partial switch t.kind {
	case .String:
		raw, ok, oom := decode_scalar(ctx.doc, t, &tb.scratch)
		if intrinsics.expect(oom, false) { return ierr(.Out_Of_Memory, "decode string") }
		if intrinsics.expect(!ok, false) { return ierr(.Bad_Data, "decode string") }
		if intrinsics.expect(allow_date_tmpl && (ctx.has_dates || ctx.has_tmpls), false) {
			if ctx.has_dates && t.spelling & tape.TEXT_STYLE == tape.STYLE_DATED {
				dk := u8(t.spelling >> tape.DATE_SHIFT)
				tb.has_dates = true
				if !append_byte(&tb.tree, OP_VAL_DATE_LO + dk) || !append_uvarint(&tb.tree, u64(len(raw))) || !append_slice(&tb.strings, raw) {
					return ierr(.Out_Of_Memory, "tree date")
				}
				return {}
			}
			if ctx.has_tmpls && t.spelling & tape.SPELLING_TEMPLATE != 0 {
				tb.has_templates = true
				if !append_byte(&tb.tree, OP_VAL_STR_TMPL) || !append_uvarint(&tb.tree, u64(len(raw))) || !append_slice(&tb.strings, raw) {
					return ierr(.Out_Of_Memory, "tree template")
				}
				return {}
			}
		}
		n := len(raw)
		if n == 0 {
			if !append_byte(&tb.tree, OP_VAL_STR_EMPTY) { return ierr(.Out_Of_Memory, "tree empty str") }
			return {}
		}
		// Seen-once filter for short categorical strings (<= 24 B): only intern after hash repeats,
		// and stop hashing keys that consistently produce unique strings (e.g. timestamps/UUIDs).
		if n <= 24 && len(tb.dict.spans) < 4096 {
			kslot := ctx.prev_key
			if kslot > 64 || ctx.key_str_miss[kslot] < 16 {
				h := fast_str_hash(raw)
				if h == 0 { h = 1 }
				slot := h & 1023
				if ctx.seen_val[slot] == h {
					id, interned, doom := dict_intern_hash(&tb.dict, raw, h)
					if doom { return ierr(.Out_Of_Memory, "dict str") }
					if interned {
						if kslot <= 64 { ctx.key_str_miss[kslot] = 0 }
						if id <= u32(max(u8)) {
							if !append_two_bytes(&tb.tree, OP_VAL_STR_DICT_U8, u8(id)) {
								return ierr(.Out_Of_Memory, "tree str dict u8")
							}
						} else if id <= u32(max(u16)) {
							if !append_byte(&tb.tree, OP_VAL_STR_DICT_U16) || !append_u16(&tb.tree, u16(id)) {
								return ierr(.Out_Of_Memory, "tree str dict u16")
							}
						} else {
							if !append_byte(&tb.tree, OP_VAL_STR_DICT_U32) || !append_u32(&tb.tree, id) {
								return ierr(.Out_Of_Memory, "tree str dict u32")
							}
						}
						return {}
					}
				} else {
					ctx.seen_val[slot] = h
					if kslot <= 64 { ctx.key_str_miss[kslot] += 1 }
				}
			}
		}
		if n <= 32 {
			if !append_byte(&tb.tree, OP_VAL_STR_LEN_LO + u8(n - 1)) || !append_slice(&tb.strings, raw) {
				return ierr(.Out_Of_Memory, "tree short str")
			}
		} else {
			if !append_byte(&tb.tree, OP_VAL_STR_VAR) || !append_uvarint(&tb.tree, u64(n)) || !append_slice(&tb.strings, raw) {
				return ierr(.Out_Of_Memory, "tree var str")
			}
		}
	case .Number:
		ok, oom := encode_number_token(ctx.doc, idx, t, ctx.is_binary_fmt, ctx.fast_json_num, ctx.strict_num, ctx.exact_numbers, &tb.nums, &tb.strings, &tb.tree, &tb.scratch)
		if oom { return ierr(.Out_Of_Memory, "tree number") }
		if !ok { return ierr(.Bad_Data, "tree number") }
	case .Null:
		if !append_byte(&tb.tree, OP_VAL_NULL) { return ierr(.Out_Of_Memory, "tree null") }
	case .False:
		if !append_byte(&tb.tree, OP_VAL_FALSE) { return ierr(.Out_Of_Memory, "tree false") }
	case .True:
		if !append_byte(&tb.tree, OP_VAL_TRUE) { return ierr(.Out_Of_Memory, "tree true") }
	case .Plain:
		raw, ok, oom := decode_scalar(ctx.doc, t, &tb.scratch)
		if oom { return ierr(.Out_Of_Memory, "decode plain") }
		if !ok { return ierr(.Bad_Data, "decode plain") }
		if len(raw) <= 24 && len(tb.dict.spans) < 4096 {
			h := fast_str_hash(raw)
			if h == 0 { h = 1 }
			slot := h & 1023
			if ctx.seen_val[slot] == h {
				id, interned, doom := dict_intern_hash(&tb.dict, raw, h)
				if doom { return ierr(.Out_Of_Memory, "dict plain") }
				if interned {
					if !append_byte(&tb.tree, OP_VAL_PLAIN_DICT) || !append_uvarint(&tb.tree, u64(id)) {
						return ierr(.Out_Of_Memory, "tree plain dict")
					}
					return {}
				}
			} else {
				ctx.seen_val[slot] = h
			}
		}
		if !append_byte(&tb.tree, OP_VAL_PLAIN_VAR) || !append_uvarint(&tb.tree, u64(len(raw))) || !append_slice(&tb.strings, raw) {
			return ierr(.Out_Of_Memory, "tree plain")
		}
	case .Bytes:
		// Always extract raw binary payload (never base64 key text even when `t.role == .Key`).
		vt := t
		vt.role = .Value
		raw, ok, oom := decode_scalar(ctx.doc, vt, &tb.scratch)
		if oom { return ierr(.Out_Of_Memory, "decode bytes") }
		if !ok { return ierr(.Bad_Data, "decode bytes") }
		if !append_byte(&tb.tree, OP_VAL_BYTES) || !append_uvarint(&tb.tree, u64(len(raw))) || !append_slice(&tb.bytes, raw) {
			return ierr(.Out_Of_Memory, "tree bytes")
		}
	case:
		return ierr(.Bad_Data, "unexpected scalar kind")
	}
	return {}
}

@(private = "file")
fast_child_count :: #force_inline proc "contextless" (doc: ^tape.Document, idx: tape.Node_Index, t: tape.Token) -> int #no_bounds_check {
	sat := t.spelling & tape.MAX_CHILDREN
	if intrinsics.expect(sat < tape.MAX_CHILDREN, true) {
		return int(sat)
	}
	return tape.child_count(doc, idx, t)
}

@(private = "file")
encode_container_open :: #force_inline proc(tb: ^Tree_Buffers, is_obj: bool, child_count: u32) -> Error {
	if child_count >= u32(tape.MAX_CHILDREN) {
		tb.count_overflow += 1
	}
	if child_count <= 15 {
		base := OP_OBJ_INLINE_LO if is_obj else OP_ARR_INLINE_LO
		if !append_byte(&tb.tree, base + u8(child_count)) {
			return ierr(.Out_Of_Memory, "tree container inline")
		}
		return {}
	}
	op := OP_OBJ_VAR if is_obj else OP_ARR_VAR
	if !append_byte(&tb.tree, op) || !append_uvarint(&tb.tree, u64(child_count)) {
		return ierr(.Out_Of_Memory, "tree container var")
	}
	return {}
}

// Encodes `doc` into preorder bytecode + string/bytes/nums/dict streams.
@(private)
encode_tree_document :: proc(doc: ^tape.Document, opts: Save_Options, allocator: runtime.Allocator) -> (tb: Tree_Buffers, err: Error) #no_bounds_check {
	nodes := doc.nodes
	n := len(nodes)
	if n == 0 {
		return {}, ierr(.Bad_Data, "empty document")
	}
	if u64(n) > u64(MAX_SAFE_NODES) {
		return {}, ierr(.Limit, "too many nodes")
	}
	tb.allocator = allocator
	tb.strings.allocator = allocator
	tb.bytes.allocator = allocator
	tb.nums.allocator = allocator
	tb.tree.allocator = allocator
	tb.scratch.allocator = allocator
	if !dict_init(&tb.dict, 1 << 20, 256, allocator) {
		return {}, ierr(.Out_Of_Memory, "dict init")
	}
	defer if err.kind != .None {
		tree_buffers_destroy(&tb)
	}
	// Pre-size output buffers to avoid repeated reallocs on large trees (3/4 of `doc.src` avoids late realloc).
	_ = non_zero_reserve(&tb.tree, max(n * 2, 64))
	_ = non_zero_reserve(&tb.strings, max(len(doc.src) * 3 / 4, 64))
	_ = non_zero_reserve(&tb.nums, max(n, 64))

	tab_ext := doc_tabular_ext(doc)
	has_tables := tab_ext != nil && len(tab_ext.tables) > 0
	if has_tables {
		rm, aerr := make([]u32, n, allocator)
		if aerr != nil {
			err = ierr(.Out_Of_Memory, "node remap")
			return
		}
		tb.node_remap = rm
	}

	ctx := Tree_Enc_Ctx {
		tb            = &tb,
		doc           = doc,
		is_binary_fmt = doc.format != nil && .Binary in doc.format.caps,
		fast_json_num = tape.has_fast_text_numbers(doc),
		strict_num    = .Held not_in doc.flags && doc.format != nil && doc.format.number == tape.number_strict,
		exact_numbers = opts.exact_numbers,
		has_dates     = .Dates in doc.flags,
		has_tmpls     = .Templates in doc.flags,
		prev_key      = 64,
	}

	out_n := u32(0)

	if !has_tables {
		// Fast linear preorder pass: 1:1 node correspondence (zero remap, zero table checks).
		for i in 0 ..< n {
			t := nodes[i]
			if t.role == .Key {
				err = encode_key_token(&ctx, tape.Node_Index(i), t)
				if err.kind != .None { return }
				out_n += 1
				continue
			}
			if t.kind >= .Array {
				cc := fast_child_count(doc, tape.Node_Index(i), t)
				if cc < 0 {
					err = ierr(.Bad_Data, "partial container", u64(i))
					return
				}
				if t.kind == .Object {
					ctx.prev_key = 64
				}
				err = encode_container_open(&tb, t.kind == .Object, u32(cc))
				if err.kind != .None { return }
				out_n += 1
				continue
			}
			err = encode_scalar_value(&ctx, tape.Node_Index(i), t, true)
			if err.kind != .None { return }
			out_n += 1
		}
		tb.out_nodes = out_n
		return tb, {}
	}

	// Table-aware preorder pass: materializes header keys for non-uniform / multi-table `Tabular_Ext` rows.
	tbl_idx := 0
	in_table_end := -1
	cur_tbl: tape.Table
	in_row_end := -1
	cell_end := -1
	row_col := 0

	for i := 0; i < n; i += 1 {
		if i == in_table_end {
			in_table_end = -1
		}
		if i == in_row_end {
			in_row_end = -1
			cell_end = -1
		}
		t := nodes[i]

		if in_table_end < 0 && tbl_idx < len(tab_ext.tables) && int(tab_ext.tables[tbl_idx].node) == i {
			cur_tbl = tab_ext.tables[tbl_idx]
			tbl_idx += 1
			in_table_end = i + int(t.n)
		}

		if in_table_end >= 0 && in_row_end < 0 && i >= int(cur_tbl.first_row) && t.kind == .Object {
			tb.node_remap[i] = out_n
			cc := fast_child_count(doc, tape.Node_Index(i), t)
			if cc < 0 {
				err = ierr(.Bad_Data, "partial tabular row", u64(i))
				return
			}
			ctx.prev_key = 64
			err = encode_container_open(&tb, true, u32(cc))
			if err.kind != .None { return }
			out_n += 1
			in_row_end = i + int(t.n)
			cell_end = i + 1
			row_col = 0
			continue
		}

		if in_row_end >= 0 && i >= cell_end && t.role == .Value {
			key_tok: tape.Token
			if u32(row_col) < cur_tbl.keys_n {
				key_tok = tab_ext.keys[int(cur_tbl.keys_lo) + row_col]
			} else {
				key_tok = tape.Token{lo = u64(row_col + 1), n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
			}
			row_col += 1
			cell_end = i + (int(t.n) if t.kind >= .Array else 1)
			err = encode_key_token(&ctx, tape.NO_NODE, key_tok)
			if err.kind != .None { return }
			out_n += 1
		}

		tb.node_remap[i] = out_n
		if t.role == .Key {
			err = encode_key_token(&ctx, tape.Node_Index(i), t)
			if err.kind != .None { return }
			out_n += 1
			continue
		}
		if t.kind >= .Array {
			cc := fast_child_count(doc, tape.Node_Index(i), t)
			if cc < 0 {
				err = ierr(.Bad_Data, "partial container", u64(i))
				return
			}
			if t.kind == .Object {
				ctx.prev_key = 64
			}
			err = encode_container_open(&tb, t.kind == .Object, u32(cc))
			if err.kind != .None { return }
			out_n += 1
			continue
		}
		err = encode_scalar_value(&ctx, tape.Node_Index(i), t, true)
		if err.kind != .None { return }
		out_n += 1
	}
	tb.out_nodes = out_n
	return tb, {}
}
