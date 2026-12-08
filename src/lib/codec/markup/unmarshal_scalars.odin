package markup

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Fast and cold scalar decoders and token text readers for markup unmarshaling.

@(private)
store_string_span :: #force_inline proc(cx: ^Doc_Cx, span: []u8) -> (s: string, err: runtime.Allocator_Error) {
	if cx.read.borrow_strings || len(span) == 0 { return string(span), nil }
	out := alloc_tracked(cx, len(span), 1, zeroed = false) or_return
	intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(span), len(span))
	return string(out), nil
}

@(private = "file")
parse_i64_fast :: #force_inline proc "contextless" (s: []u8) -> (i64, bool) #no_bounds_check {
	n := len(s)
	if n == 0 { return 0, false }
	p := raw_data(s)
	neg, i := false, 0
	if p[0] == '-' {
		neg, i = true, 1
		if n == 1 { return 0, false }
	}
	digits := n - i
	if digits > 18 { return 0, false }
	c0 := p[i]
	if c0 == '0' { return 0, digits == 1 }
	if c0 < '1' || c0 > '9' { return 0, false }
	acc := u64(c0 - '0')
	for j := i + 1; j < n; j += 1 {
		d := p[j] - '0'
		if d >= 10 { return 0, false }
		acc = acc * 10 + u64(d)
	}
	return -i64(acc) if neg else i64(acc), true
}

@(private = "file")
parse_u64_fast :: #force_inline proc "contextless" (s: []u8) -> (u64, bool) #no_bounds_check {
	n := len(s)
	if n == 0 || n > 19 { return 0, false }
	p := raw_data(s)
	c0 := p[0]
	if c0 == '0' { return 0, n == 1 }
	if c0 < '1' || c0 > '9' { return 0, false }
	acc := u64(c0 - '0')
	for j := 1; j < n; j += 1 {
		d := p[j] - '0'
		if d >= 10 { return 0, false }
		acc = acc * 10 + u64(d)
	}
	return acc, true
}

@(private)
fill_scalar_fast :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, tok: tape.Token, dst: rawptr, fp: ^Field_Plan) -> tape.Error {
	if tok.kind == .Null { intrinsics.mem_zero(dst, int(fp.size)); return nil }
	raw_ok := tok.kind <= .Plain && !tape.text_decodes(tok) && .Held not_in cx.doc.flags
	switch fp.scalar_kind {
	case .String:
		if tok.kind == .String || tok.kind == .Plain || tok.kind == .Number {
			if raw_ok {
				(^string)(dst)^ = store_string_span(cx, cx.doc.src[tok.lo:][:tok.n]) or_return
				return nil
			}
			(^string)(dst)^ = clone_token(cx, tok) or_return
			return nil
		}
	case .Bool:
		if raw_ok {
			s := cx.doc.src[tok.lo:][:tok.n]
			if len(s) == 4 && s[0] == 't' && s[1] == 'r' && s[2] == 'u' && s[3] == 'e' { (^bool)(dst)^ = true; return nil }
			if len(s) == 5 && s[0] == 'f' && s[1] == 'a' && s[2] == 'l' && s[3] == 's' && s[4] == 'e' { (^bool)(dst)^ = false; return nil }
		}
	case .I32:
		if raw_ok {
			if v, ok := parse_i64_fast(cx.doc.src[tok.lo:][:tok.n]); ok && v >= i64(min(i32)) && v <= i64(max(i32)) {
				(^i32)(dst)^ = i32(v)
				return nil
			}
		}
	case .I64:
		if raw_ok {
			if v, ok := parse_i64_fast(cx.doc.src[tok.lo:][:tok.n]); ok { (^i64)(dst)^ = v; return nil }
		}
	case .U64:
		if raw_ok {
			if v, ok := parse_u64_fast(cx.doc.src[tok.lo:][:tok.n]); ok { (^u64)(dst)^ = v; return nil }
		}
	case .F64:
		if raw_ok && tok.n > 0 {
			if num, ok := spell.number_strict(cx.doc.src, tok.lo, tok.lo + u64(tok.n)); ok {
				#partial switch num.kind {
				case .Float:
					fv := transmute(f64)num.bits
					if !math.is_nan(fv) && !math.is_inf(fv) { (^f64)(dst)^ = fv; return nil }
				case .Int:
					fv := f64(i64(num.bits))
					if num.bits == 0 && cx.doc.src[tok.lo] == '-' { fv = -fv }
					(^f64)(dst)^ = fv
					return nil
				case .Uint:
					(^f64)(dst)^ = f64(num.bits)
					return nil
				}
			}
		}
	case .Other, .None:
	}
	return fill_token_scalar(cx, fr, tok, dst, fp.ti)
}

@(private)
fill_scalar :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, v: tape.Node_Index, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	node := cx.doc.nodes[v]
	if ti.id == typed.Raw {
		lo, hi := node.lo, node.lo + u64(node.n)
		if node.kind > .Plain {
			hi = lo
			if cx.doc.format != nil && cx.doc.format.close_end != nil {
				if end, ok := cx.doc.format.close_end(cx.doc, v); ok { hi = end }
			}
		}
		return store_raw_span(cx, dst, lo, hi)
	}
	return fill_token_scalar(cx, fr, node, dst, ti)
}

@(private = "file")
store_raw_span :: proc(cx: ^Doc_Cx, dst: rawptr, lo, hi: u64) -> tape.Error {
	if lo >= hi { (^string)(dst)^ = ""; return nil }
	(^string)(dst)^ = store_string_span(cx, cx.doc.src[lo:hi]) or_return
	return nil
}

@(private)
fill_token_scalar :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, tok: tape.Token, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	if ti.id == typed.Raw { return store_raw_span(cx, dst, tok.lo, tok.lo + u64(tok.n)) }
	if tok.kind == .Null { intrinsics.mem_zero(dst, ti.size); return nil }
	if ti.id == time.Time {
		#partial switch tok.kind {
		case .Number:
			if cx.doc.format != nil && cx.doc.format.number != nil {
				if nsec, ok := spell.epoch_to_nsec(cx.doc.format.number(cx.doc.src, tok)); ok {
					(^time.Time)(dst)^ = {_nsec = nsec}
					return nil
				}
				return doc_refuse(cx, fr, tok.lo, .Out_Of_Range)
			}
			fallthrough
		case .String, .Plain:
			s := read_token_tmp(cx, tok) or_return
			nsec, spelled, in_range := spell.date_time_nsec(s, false)
			if !spelled { return doc_refuse(cx, fr, tok.lo, .Bad_Date_Time) }
			if !in_range { return doc_refuse(cx, fr, tok.lo, .Out_Of_Range) }
			(^time.Time)(dst)^ = {_nsec = nsec}
			return nil
		case:
			return doc_refuse(cx, fr, tok.lo, .Expected_Date_Time)
		}
	}
	base := runtime.type_info_base(ti)
	#partial switch info in base.variant {
	case ^runtime.Type_Info_String:
		if info.is_cstring || info.encoding != .UTF_8 { return tape.Bad_Option{"type"} }
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_String) }
		if tok.kind == .True || tok.kind == .False {
			w := "true" if tok.kind == .True else "false"
			(^string)(dst)^ = store_string_span(cx, transmute([]u8)w) or_return
		} else {
			(^string)(dst)^ = clone_token(cx, tok) or_return
		}
		return nil
	case ^runtime.Type_Info_Boolean:
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Bool) }
		s := read_token_tmp(cx, tok) or_return
		val := tok.kind == .True || s == "true"
		if !val && tok.kind != .False && s != "false" { return doc_refuse(cx, fr, tok.lo, .Expected_Bool) }
		if !is_word_size(base.size) { return tape.Bad_Option{"type"} }
		typed.write_size(uintptr(dst), 1 if val else 0, base.size)
		return nil
	case ^runtime.Type_Info_Integer:
		if !is_native_endian(info.endianness) || !is_word_size(base.size) { return tape.Bad_Option{"type"} }
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Integer) }
		s := read_token_tmp(cx, tok) or_return
		n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
		if detail := typed.store_integer(n, ok, s, info.signed, base.size, uintptr(dst)); detail != .None {
			return doc_refuse(cx, fr, tok.lo, detail)
		}
		return nil
	case ^runtime.Type_Info_Float:
		if info.endianness != .Platform || (base.size != 4 && base.size != 8) { return tape.Bad_Option{"type"} }
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Number) }
		s := read_token_tmp(cx, tok) or_return
		n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
		if !ok { return doc_refuse(cx, fr, tok.lo, .Expected_Number) }
		if detail := typed.store_float(n, s, base.size == 4, false, uintptr(dst), context); detail != .None {
			return doc_refuse(cx, fr, tok.lo, detail)
		}
		return nil
	case ^runtime.Type_Info_Enum:
		if cx.read.plan != nil && cx.read.plan.options.enums == .Int {
			if bi, ok := runtime.type_info_base(info.base).variant.(^runtime.Type_Info_Integer); ok {
				if !is_native_endian(bi.endianness) { return tape.Bad_Option{"type"} }
				if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Integer) }
				s := read_token_tmp(cx, tok) or_return
				n, nok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
				if !nok || n.kind == .Float { return doc_refuse(cx, fr, tok.lo, .Expected_Integer) }
				ev, found := typed.enum_lookup_by_number(info, bi.signed, n)
				if !found { return doc_refuse(cx, fr, tok.lo, .Not_A_Member) }
				if !is_word_size(base.size) { return tape.Bad_Option{"type"} }
				typed.write_size(uintptr(dst), ev, base.size)
				return nil
			}
		}
		if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Name) }
		s := read_token_tmp(cx, tok) or_return
		ev, found := typed.enum_lookup_by_name(info, s)
		if !found { return doc_refuse(cx, fr, tok.lo, .Not_A_Member) }
		if !is_word_size(base.size) { return tape.Bad_Option{"type"} }
		typed.write_size(uintptr(dst), ev, base.size)
		return nil
	}
	return tape.Bad_Option{"type"}
}

@(private)
read_stable_or_buf_key :: proc(cx: ^Doc_Cx, ktok: ^tape.Token, src: []u8, held: bool) -> (s: string, in_buf: bool, err: runtime.Allocator_Error) {
	if !tape.text_decodes(ktok^) && !held { return string(src[ktok.lo:][:ktok.n]), false, nil }
	if tape.is_text_key(ktok^) { return tape.TEXT_KEY, false, nil }
	if !held && cx.cfg.table_key != nil {
		if fx := cx.cfg.table_key(src, ktok^); len(fx) > 0 { return fx, false, nil }
	}
	decoded := read_key_slow(cx, ktok) or_return
	return decoded, true, nil
}

@(private, cold)
read_key_slow :: #force_no_inline proc(cx: ^Doc_Cx, tok: ^tape.Token) -> (res: string, err: runtime.Allocator_Error) {
	t := tok^
	if tape.is_text_key(t) { return tape.TEXT_KEY, nil }
	if .Held not_in cx.doc.flags && cx.cfg.table_key != nil {
		if fx := cx.cfg.table_key(cx.doc.src, t); len(fx) > 0 { return fx, nil }
	}
	ensure_buf(cx, max(tape.text_room(cx.doc, t), int(t.n), 64)) or_return
	s, ok := tape.node_text(cx.doc, t, cx.buf[:])
	return s if ok else "", nil
}

@(private)
path_token_name :: proc "contextless" (cx: ^Doc_Cx, tok: tape.Token) -> string {
	if tape.is_text_key(tok) { return tape.TEXT_KEY }
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags && tok.n > 0 { return string(cx.doc.src[tok.lo:][:tok.n]) }
	if cx.cfg.table_key != nil {
		if fx := cx.cfg.table_key(cx.doc.src, tok); len(fx) > 0 { return fx }
	}
	return string(cx.doc.src[tok.lo:][:tok.n])
}

@(private)
read_token_tmp :: proc(cx: ^Doc_Cx, tok: tape.Token) -> (res: string, err: runtime.Allocator_Error) {
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags { return string(cx.doc.src[tok.lo:][:tok.n]), nil }
	t := tok
	if t.role == .Key { return read_key_slow(cx, &t) }
	ensure_buf(cx, max(tape.text_room(cx.doc, t), int(t.n), 64)) or_return
	s, ok := tape.node_text(cx.doc, t, cx.buf[:])
	return s if ok else "", nil
}

@(private)
clone_map_key :: proc(cx: ^Doc_Cx, key_str: string, owned_tmp: bool, alloc: runtime.Allocator) -> (s: string, cloned: bool, err: runtime.Allocator_Error) {
	if len(key_str) == 0 { return "", false, nil }
	if cx.read.borrow_strings && !owned_tmp && .Held not_in cx.doc.flags { return key_str, false, nil }
	out := runtime.mem_alloc_non_zeroed(len(key_str), 1, alloc) or_return
	intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(key_str), len(key_str))
	return string(out), true, nil
}

@(private = "file")
clone_token :: proc(cx: ^Doc_Cx, tok: tape.Token) -> (cloned: string, err: runtime.Allocator_Error) {
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags {
		return store_string_span(cx, cx.doc.src[tok.lo:][:tok.n])
	}
	room := max(tape.text_room(cx.doc, tok), int(tok.n))
	if room == 0 { return "", nil }
	ensure_buf(cx, room) or_return
	s, ok := tape.node_text(cx.doc, tok, cx.buf[:])
	if !ok || len(s) == 0 { return "", nil }
	if cx.read.borrow_strings && .Held not_in cx.doc.flags && u64(len(s)) == u64(tok.n) && tok.lo <= u64(len(cx.doc.src)) && u64(tok.n) <= u64(len(cx.doc.src)) - tok.lo {
		raw := string(cx.doc.src[tok.lo:][:tok.n])
		if s == raw { return raw, nil }
	}
	out := alloc_tracked(cx, len(s), 1, zeroed = false) or_return
	intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(s), len(s))
	return string(out), nil
}
