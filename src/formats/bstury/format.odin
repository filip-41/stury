package bstury

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Canonical `tape.Format` for loaded `.bstury` documents.
//
// Every string, plain scalar, byte string, and attribute in a loaded `.bstury` `Document` is already
// canonical decoded UTF-8 (or raw bytes for `.Bytes`) directly in `doc.src`, so `SPELLING_DECODE` is never
// set on strings/keys except synthetic `SPELLING_PLACED` column keys and `#text` markers. Numbers are stored
// as compact little-endian binary values (`i32`, `i64`, `u64`, `f32`, `f64`) or validated RFC 8259 ASCII
// decimal text (`NUM_TEXT | BINARY_NUM_TEXT`) for wide/exact decimals.

@(private) NUM_I32  :: u16(0)
@(private) NUM_I64  :: u16(1)
@(private) NUM_U64  :: u16(2)
@(private) NUM_F32  :: u16(3)
@(private) NUM_F64  :: u16(4)
@(private) NUM_TEXT :: u16(5) // always paired with `tape.BINARY_NUM_TEXT`

@(private)
CANONICAL_FACTS :: tape.COMMENTS + tape.Facts {
	.Tag,
	.Tag_Number,
	.Anchor,
	.Alias,
	.Instruction,
	.Instruction_Foot,
	.Doctype,
	.Directive,
	.Attribute,
	.Namespace,
	.Style,
	.Formula,
	.Merge,
	.Template_Syntax,
	.Link,
}

@(rodata)
SPEC_FORMATS := [Spec]tape.Format {
	.Bstury = {
		name      = "bstury",
		id        = tape.FORMAT_ID_BSTURY,
		caps      = {.Binary},
		dups      = .Last,
		facts     = CANONICAL_FACTS,
		room      = canonical_room,
		decode    = canonical_decode,
		number    = number_value,
		same_text = canonical_same_text,
		key_hash  = canonical_key_hash,
	},
}

// Static format table preserving source `dups` policy (.Last..=.Group) and 3-bit semantic caps
// (`bit0=Fold_Css`, `bit1=Ext_Tags`, `bit2=Plain_Exprs`) without mutable globals or heap allocations.
@(private = "file", rodata)
FORMATS := [5][8]tape.Format {
	{
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary},                                  dups = .Last, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css},                       dups = .Last, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags},                       dups = .Last, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags},            dups = .Last, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Plain_Exprs},                    dups = .Last, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Plain_Exprs},         dups = .Last, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags, .Plain_Exprs},         dups = .Last, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags, .Plain_Exprs}, dups = .Last, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
	},
	{
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary},                                  dups = .First, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css},                       dups = .First, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags},                       dups = .First, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags},            dups = .First, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Plain_Exprs},                    dups = .First, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Plain_Exprs},         dups = .First, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags, .Plain_Exprs},         dups = .First, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags, .Plain_Exprs}, dups = .First, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
	},
	{
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary},                                  dups = .All, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css},                       dups = .All, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags},                       dups = .All, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags},            dups = .All, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Plain_Exprs},                    dups = .All, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Plain_Exprs},         dups = .All, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags, .Plain_Exprs},         dups = .All, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags, .Plain_Exprs}, dups = .All, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
	},
	{
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary},                                  dups = .Refuse, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css},                       dups = .Refuse, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags},                       dups = .Refuse, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags},            dups = .Refuse, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Plain_Exprs},                    dups = .Refuse, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Plain_Exprs},         dups = .Refuse, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags, .Plain_Exprs},         dups = .Refuse, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags, .Plain_Exprs}, dups = .Refuse, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
	},
	{
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary},                                  dups = .Group, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css},                       dups = .Group, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags},                       dups = .Group, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags},            dups = .Group, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Plain_Exprs},                    dups = .Group, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Plain_Exprs},         dups = .Group, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Ext_Tags, .Plain_Exprs},         dups = .Group, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
		{name = "bstury", id = tape.FORMAT_ID_BSTURY, caps = {.Binary, .Fold_Css, .Ext_Tags, .Plain_Exprs}, dups = .Group, facts = CANONICAL_FACTS, room = canonical_room, decode = canonical_decode, number = number_value, same_text = canonical_same_text, key_hash = canonical_key_hash},
	},
}

@(private)
format_for :: #force_inline proc "contextless" (dups: tape.Duplicates, fold_css, ext_tags, plain_exprs: bool) -> ^tape.Format {
	row := 0 if dups == .Default else int(dups) - 1
	idx := (1 if fold_css else 0) | (2 if ext_tags else 0) | (4 if plain_exprs else 0)
	if row == 0 && idx == 0 {
		return &SPEC_FORMATS[.Bstury]
	}
	return &FORMATS[row][idx]
}

// Exported number parser for `ops/typed.read_via_build` and `engine`.
number_value :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	if t.kind != .Number {
		return {}
	}
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	p := raw_data(src)[t.lo:]
	switch t.spelling & tape.NUMBER_KIND {
	case NUM_I32:
		if t.n != 4 { return {} }
		v := i64(intrinsics.unaligned_load((^i32le)(p)))
		return {bits = u64(v), kind = .Int}
	case NUM_I64:
		if t.n != 8 { return {} }
		v := i64(intrinsics.unaligned_load((^i64le)(p)))
		return {bits = u64(v), kind = .Int}
	case NUM_U64:
		if t.n != 8 { return {} }
		v := kernel.load8(p)
		if v <= u64(max(i64)) {
			return {bits = v, kind = .Int}
		}
		return {bits = v, kind = .Uint}
	case NUM_F32:
		if t.n != 4 { return {} }
		f := f64(intrinsics.unaligned_load((^f32le)(p)))
		return {bits = transmute(u64)f, kind = .Float}
	case NUM_F64:
		if t.n != 8 { return {} }
		bits := kernel.load8(p)
		return {bits = bits, kind = .Float}
	case NUM_TEXT:
		if num, ok := spell.number_strict(src, t.lo, t.lo + u64(t.n)); ok {
			return num
		}
		return {kind = .Wide}
	}
	return {}
}

@(private = "file")
canonical_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_, _ = src, t
	if t.spelling & tape.SPELLING_TEXT_KEY != 0 {
		return 5
	}
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return 24
	}
	if t.kind == .Number {
		if t.spelling & tape.NUMBER_KIND == NUM_TEXT {
			return int(t.n)
		}
		return 40
	}
	if t.role == .Key {
		#partial switch t.kind {
		case .Null, .True: return 4
		case .False:       return 5
		case .Bytes:       return int(min((u64(t.n) + 2) / 3 * 4, u64(max(int))))
		}
	}
	return int(t.n)
}

@(private = "file")
placed_column_name :: proc "contextless" (col: u64, buf: []u8) -> (string, bool) #no_bounds_check {
	tmp: [24]u8 = ---
	n := spell.put_u64(&tmp[0], col)
	if len(buf) < n {
		return "", false
	}
	copy(buf[:n], tmp[:n])
	return string(buf[:n]), true
}

@(private)
doc_tabular_ext :: #force_inline proc "contextless" (doc: ^tape.Document) -> ^tape.Tabular_Ext {
	if doc != nil && doc.ext != nil {
		if ext, ok := &doc.ext.format.(tape.Tabular_Ext); ok {
			return ext
		}
	}
	return nil
}

@(private)
doc_markup_ext :: #force_inline proc "contextless" (doc: ^tape.Document) -> ^tape.Markup_Ext {
	if doc != nil && doc.ext != nil {
		if ext, ok := &doc.ext.format.(tape.Markup_Ext); ok {
			return ext
		}
	}
	return nil
}

@(private)
doc_node_number :: #force_inline proc "contextless" (doc: ^tape.Document, idx: tape.Node_Index) -> (spell.Number, bool) #no_bounds_check {
	if idx == tape.NO_NODE || int(idx) >= len(doc.nodes) {
		return {}, false
	}
	if doc.format != nil && doc.format.number != nil {
		return tape.node_number(doc, idx)
	}
	t := doc.nodes[idx]
	if t.kind != .Number {
		return {}, false
	}
	raw := tape.span_bytes(doc, t.lo, t.n)
	if len(raw) == 0 {
		return {}, false
	}
	return spell.number_loose(raw, 0, u64(len(raw)))
}

@(private)
number_inline :: #force_inline proc "contextless" (doc: ^tape.Document, src: []u8, idx: tape.Node_Index, t: tape.Token, fast_json_num, strict_num: bool) -> (spell.Number, bool) #no_bounds_check {
	if intrinsics.expect(fast_json_num, true) {
		return tape.fast_json_number(doc, src, t), true
	}
	if strict_num {
		return spell.number_strict(src, t.lo, t.lo + u64(t.n))
	}
	return doc_node_number(doc, idx)
}

@(private)
float_exp_special :: #force_inline proc "contextless" (bits: u64) -> bool {
	return (bits & 0x7FF0_0000_0000_0000) - 0x0010_0000_0000_0000 >= 0x7FE0_0000_0000_0000
}

@(private)
float_may_need_exact_text :: #force_inline proc "contextless" (is_bin: bool, t: tape.Token, bits: u64) -> bool {
	if is_bin {
		return t.spelling & tape.BINARY_NUM_TEXT != 0 || t.n >= 9 || float_exp_special(bits)
	}
	return t.n >= 17 || float_exp_special(bits)
}

@(private = "file")
canonical_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if t.spelling & tape.SPELLING_TEXT_KEY != 0 {
		if len(buf) < 5 {
			return "", false
		}
		copy(buf[:5], "#text")
		return string(buf[:5]), true
	}
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return placed_column_name(t.lo, buf)
	}
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return "", false
	}
	if t.kind == .Number {
		if t.spelling & tape.NUMBER_KIND == NUM_TEXT {
			// Zero-copy slice into `src` so wide numeric keys (>48 B) never truncate or fail on short `buf`.
			return string(src[t.lo:][:t.n]), true
		}
		if len(buf) < 40 {
			return "", false
		}
		num := number_value(src, t)
		switch num.kind {
		case .Int:
			n := spell.put_i64(&buf[0], i64(num.bits))
			return string(buf[:n]), true
		case .Uint:
			n := spell.put_u64(&buf[0], num.bits)
			return string(buf[:n]), true
		case .Float:
			n, fok := spell.put_f64(&buf[0], transmute(f64)num.bits)
			if fok {
				return string(buf[:n]), true
			}
			// Non-finite floats: allow deterministic key spelling for `.Key` (YAML `.nan`/`.inf` keys),
			// while leaving `.Value` non-finite decode as `false` so JSON writers refuse them cleanly.
			if t.role == .Key {
				exp := (num.bits >> 52) & 0x7FF
				frac := num.bits & 0x000F_FFFF_FFFF_FFFF
				if exp == 0x7FF {
					if frac != 0 { return "NaN", true }
					return "-Infinity" if (num.bits >> 63) != 0 else "Infinity", true
				}
			}
			return "", false
		case .Wide:
			return "", false
		}
		return "", false
	}
	#partial switch t.kind {
	case .Null:  return "null", true
	case .False: return "false", true
	case .True:  return "true", true
	case .Bytes:
		if t.role == .Key {
			need := (u64(t.n) + 2) / 3 * 4
			if u64(len(buf)) < need {
				return "", false
			}
			enc := spell.base64_encode(buf, src[t.lo:][:t.n])
			return string(enc), true
		}
	}
	return string(src[t.lo:][:t.n]), true
}

@(private = "file")
Bytes_Key_Run :: struct {
	src:      []u8,
	tok:      tape.Token,
	pos, end: u64,
	scratch:  [48]u8,
	is_bytes: bool,
	done:     bool,
}

@(private = "file")
key_run_init :: proc "contextless" (src: []u8, t: tape.Token) -> (r: Bytes_Key_Run) #no_bounds_check {
	r.src = src
	r.tok = t
	if t.kind == .Bytes && t.role == .Key && t.lo <= u64(len(src)) && u64(t.n) <= u64(len(src)) - t.lo {
		r.pos = t.lo
		r.end = t.lo + u64(t.n)
		r.is_bytes = true
	}
	return
}

@(private = "file")
key_run_next :: proc "contextless" (r: ^Bytes_Key_Run) -> ([]u8, bool) #no_bounds_check {
	if r.is_bytes {
		if r.pos >= r.end {
			return nil, false
		}
		k := min(r.end - r.pos, 36)
		out := spell.base64_encode(r.scratch[:], r.src[r.pos:r.pos + k])
		r.pos += k
		return out, true
	}
	if r.done {
		return nil, false
	}
	r.done = true
	if s, ok := key_text_of(r.src, r.tok, &r.scratch); ok && len(s) > 0 {
		return transmute([]u8)s, true
	}
	return nil, false
}

// Formats a canonical key token into `buf` when non-string, or slices `src` directly for strings/NUM_TEXT.
@(private)
key_text_of :: #force_inline proc "contextless" (src: []u8, t: tape.Token, buf: ^[48]u8) -> (s: string, ok: bool) #no_bounds_check {
	if u8(t.kind) - u8(tape.Kind.String) <= 1 && t.spelling & tape.SPELLING_DECODE == 0 {
		if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
			return "", false
		}
		return string(src[t.lo:][:t.n]), true
	}
	return canonical_decode(src, t, buf[:], nil)
}

@(private = "file")
canonical_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if u8(t.kind) - u8(tape.Kind.String) <= 1 && t.spelling & tape.SPELLING_DECODE == 0 &&
	   u8(o.kind) - u8(tape.Kind.String) <= 1 && o.spelling & tape.SPELLING_DECODE == 0 {
		if t.n != o.n {
			return false
		}
		if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo ||
		   o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo {
			return false
		}
		return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	if t.kind == .Bytes && t.role == .Key && o.kind == .Bytes && o.role == .Key {
		if t.n != o.n { return false }
		if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo ||
		   o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo {
			return false
		}
		return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	if (t.kind == .Bytes && t.role == .Key) || (o.kind == .Bytes && o.role == .Key) {
		if (t.spelling & (tape.SPELLING_TEXT_KEY | tape.SPELLING_PLACED) == 0 && (t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo)) ||
		   (o.spelling & (tape.SPELLING_TEXT_KEY | tape.SPELLING_PLACED) == 0 && (o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo)) {
			return false
		}
		return tape.stream_same_text(src, t, other, o, key_run_init, key_run_next)
	}
	b1, b2: [48]u8 = ---, ---
	s1, ok1 := key_text_of(src, t, &b1)
	s2, ok2 := key_text_of(other, o, &b2)
	return ok1 && ok2 && s1 == s2
}

@(private = "file")
canonical_key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if u8(t.kind) - u8(tape.Kind.String) <= 1 && t.spelling & tape.SPELLING_DECODE == 0 {
		if t.lo <= u64(len(src)) && u64(t.n) <= u64(len(src)) - t.lo {
			return tape.text_hash(src[t.lo:][:t.n], seed)
		}
		return 0
	}
	if t.kind == .Bytes && t.role == .Key {
		return tape.stream_key_hash(src, t, key_run_init, key_run_next, seed)
	}
	buf: [48]u8 = ---
	if s, ok := key_text_of(src, t, &buf); ok {
		return tape.text_hash(transmute([]u8)s, seed)
	}
	return 0
}

@(private = "file")
has_over_15_sig_digits :: proc "contextless" (raw: []u8) -> bool #no_bounds_check {
	sig := 0
	started := false
	for c in raw {
		if c == 'e' || c == 'E' {
			break
		}
		if c == '-' || c == '.' {
			continue
		}
		if c < '0' || c > '9' {
			return false
		}
		if !started {
			if c == '0' {
				continue
			}
			started = true
		}
		sig += 1
		if sig > 15 {
			return true
		}
	}
	return false
}

// Reports whether storing valid RFC 8259 decimal `raw` as binary64 `bits` loses its exact decimal value
// (e.g. underflow to ±0.0 like `1e-1010`, overflow to ±Inf, subnormal rounding, or >15-digit rounding).
@(private, cold)
float_loses_exact_decimal :: #force_no_inline proc "contextless" (raw: []u8, bits: u64) -> bool #no_bounds_check {
	if len(raw) == 0 || !tape.is_json_number(raw) {
		return false
	}
	if bits & 0x7FFF_FFFF_FFFF_FFFF == 0 {
		for c in raw {
			if c == 'e' || c == 'E' {
				return false
			}
			if c >= '1' && c <= '9' {
				return true
			}
		}
		return false
	}
	exp := (bits >> 52) & 0x7FF
	if exp == 0x7FF {
		return true
	}
	if exp != 0 && !has_over_15_sig_digits(raw) {
		return false
	}
	fbuf: [40]u8 = ---
	fn, fok := spell.put_f64(&fbuf[0], transmute(f64)bits)
	if !fok {
		return true
	}
	da, oka := spell.decimal_parse(string(raw))
	db, okb := spell.decimal_parse(string(fbuf[:fn]))
	if !oka || !okb {
		return true
	}
	return spell.decimal_compare(da, db) != 0
}
