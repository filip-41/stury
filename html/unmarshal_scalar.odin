package html

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strings"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Scalar decoding, token cloning, struct tag parsing, and refusal helpers for HTML5 unmarshaling.

@(private)
fill_scalar :: proc(cx: ^Unmarshal_Cx, v: tape.Node_Index, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	node := cx.doc.nodes[v]
	if ti.id == typed.Raw {
		lo := node.lo
		hi, ok := close_end(cx.doc, v)
		if !ok || node.kind <= .Plain { hi = lo + u64(node.n) }
		if lo < hi {
			raw_s := string(cx.doc.src[lo:hi])
			(^string)(dst)^ = raw_s if cx.read.borrow_strings else (strings.clone(raw_s, caller_alloc(cx)) or_return)
		} else {
			(^string)(dst)^ = ""
		}
		return nil
	}
	return fill_token_scalar(cx, node, dst, ti)
}

@(private)
fill_token_scalar :: proc(cx: ^Unmarshal_Cx, tok: tape.Token, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	if tok.kind == .Null { intrinsics.mem_zero(dst, ti.size); return nil }
	if ti.id == time.Time {
		#partial switch tok.kind {
		case .Number:
			n := number_value(cx.doc.src, tok)
			#partial switch n.kind {
			case .Int:
				nsec, past := intrinsics.overflow_mul(i64(n.bits), 1_000_000_000)
				if past { return refuse_typed(cx, tok.lo, .Out_Of_Range) }
				(^time.Time)(dst)^ = {_nsec = nsec}
				return nil
			case .Float:
				nsec := transmute(f64)n.bits * 1e9
				if !(abs(nsec) < f64(max(i64))) { return refuse_typed(cx, tok.lo, .Out_Of_Range) }
				(^time.Time)(dst)^ = {_nsec = i64(nsec)}
				return nil
			}
			return refuse_typed(cx, tok.lo, .Out_Of_Range)
		case .String, .Plain:
			s := read_token_tmp(cx, tok) or_return
			nsec, spelled, in_range := spell.date_time_nsec(s, false)
			if !spelled { return refuse_typed(cx, tok.lo, .Bad_Date_Time) }
			if !in_range { return refuse_typed(cx, tok.lo, .Out_Of_Range) }
			(^time.Time)(dst)^ = {_nsec = nsec}
			return nil
		case:
			return refuse_typed(cx, tok.lo, .Expected_Date_Time)
		}
	}
	base := runtime.type_info_base(ti)
	#partial switch info in base.variant {
	case ^runtime.Type_Info_String:
		if tok.kind > .Plain && tok.kind != .Number && tok.kind != .True && tok.kind != .False { return refuse_typed(cx, tok.lo, .Expected_String) }
		if tok.kind == .True || tok.kind == .False {
			w := "true" if tok.kind == .True else "false"
			(^string)(dst)^ = w if cx.read.borrow_strings else (strings.clone(w, caller_alloc(cx)) or_return)
		} else {
			(^string)(dst)^ = clone_token(cx, tok) or_return
		}
		return nil
	case ^runtime.Type_Info_Boolean:
		if tok.kind > .Plain { return refuse_typed(cx, tok.lo, .Expected_Bool) }
		s := read_token_tmp(cx, tok) or_return
		val := tok.kind == .True || s == "true"
		if !val && tok.kind != .False && s != "false" { return refuse_typed(cx, tok.lo, .Expected_Bool) }
		switch base.size {
		case 1: (^bool)(dst)^ = val
		case 2: (^b16)(dst)^ = b16(val)
		case 4: (^b32)(dst)^ = b32(val)
		case 8: (^b64)(dst)^ = b64(val)
		}
		return nil
	case ^runtime.Type_Info_Integer:
		if tok.kind > .Plain { return refuse_typed(cx, tok.lo, .Expected_Integer) }
		s := read_token_tmp(cx, tok) or_return
		n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
		if !ok || n.kind == .Float { return refuse_typed(cx, tok.lo, .Expected_Integer) }
		if n.kind == .Wide { return refuse_typed(cx, tok.lo, .Below_Minimum if len(s) > 0 && s[0] == '-' else .Above_Maximum) }
		if n.kind == .Uint {
			if !info.signed && base.size == 8 { (^u64)(dst)^ = n.bits; return nil }
			return refuse_typed(cx, tok.lo, .Above_Maximum)
		}
		iv := i64(n.bits)
		if info.signed {
			lo_lim := i64(min(i8)) if base.size == 1 else i64(min(i16)) if base.size == 2 else i64(min(i32)) if base.size == 4 else min(i64)
			hi_lim := i64(max(i8)) if base.size == 1 else i64(max(i16)) if base.size == 2 else i64(max(i32)) if base.size == 4 else max(i64)
			if base.size != 1 && base.size != 2 && base.size != 4 && base.size != 8 { return tape.Bad_Option{"type"} }
			if iv < lo_lim { return refuse_typed(cx, tok.lo, .Below_Minimum) }
			if iv > hi_lim { return refuse_typed(cx, tok.lo, .Above_Maximum) }
			switch base.size {
			case 1: (^i8)(dst)^ = i8(iv)
			case 2: (^i16)(dst)^ = i16(iv)
			case 4: (^i32)(dst)^ = i32(iv)
			case 8: (^i64)(dst)^ = iv
			}
		} else {
			if iv < 0 { return refuse_typed(cx, tok.lo, .Below_Minimum) }
			uv := u64(iv)
			hi_lim := u64(max(u8)) if base.size == 1 else u64(max(u16)) if base.size == 2 else u64(max(u32)) if base.size == 4 else max(u64)
			if base.size != 1 && base.size != 2 && base.size != 4 && base.size != 8 { return tape.Bad_Option{"type"} }
			if uv > hi_lim { return refuse_typed(cx, tok.lo, .Above_Maximum) }
			switch base.size {
			case 1: (^u8)(dst)^ = u8(uv)
			case 2: (^u16)(dst)^ = u16(uv)
			case 4: (^u32)(dst)^ = u32(uv)
			case 8: (^u64)(dst)^ = uv
			}
		}
		return nil
	case ^runtime.Type_Info_Float:
		if tok.kind > .Plain { return refuse_typed(cx, tok.lo, .Expected_Number) }
		s := read_token_tmp(cx, tok) or_return
		n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
		if !ok { return refuse_typed(cx, tok.lo, .Expected_Number) }
		if n.kind == .Wide { return refuse_typed(cx, tok.lo, .Below_Minimum if len(s) > 0 && s[0] == '-' else .Above_Maximum) }
		fv := f64(i64(n.bits)) if n.kind == .Int else (f64(n.bits) if n.kind == .Uint else transmute(f64)n.bits)
		if math.is_nan(fv) { return refuse_typed(cx, tok.lo, .Expected_Number) }
		if math.is_inf(fv) { return refuse_typed(cx, tok.lo, .Below_Minimum if fv < 0 else .Above_Maximum) }
		switch base.size {
		case 4:
			v32 := f32(fv)
			if math.is_inf(f64(v32)) { return refuse_typed(cx, tok.lo, .Below_Minimum if v32 < 0 else .Above_Maximum) }
			(^f32)(dst)^ = v32
		case 8: (^f64)(dst)^ = fv
		case:   return tape.Bad_Option{"type"}
		}
		return nil
	case ^runtime.Type_Info_Enum:
		if tok.kind > .Plain { return refuse_typed(cx, tok.lo, .Expected_Name) }
		s := read_token_tmp(cx, tok) or_return
		for name, i in info.names {
			if name == s {
				val := info.values[i]
				switch base.size {
				case 1: (^i8)(dst)^ = i8(val)
				case 2: (^i16)(dst)^ = i16(val)
				case 4: (^i32)(dst)^ = i32(val)
				case 8: (^i64)(dst)^ = i64(val)
				}
				return nil
			}
		}
		return refuse_typed(cx, tok.lo, .Not_A_Member)
	}
	return refuse_typed(cx, tok.lo, .None)
}

@(private)
ensure_buf :: #force_inline proc(cx: ^Unmarshal_Cx, room: int) -> runtime.Allocator_Error {
	if cap(cx.buf) < room {
		new_cap := cap(cx.buf) * 2
		if new_cap < room { new_cap = room }
		if new_cap < 64 { new_cap = 64 }
		reserve(&cx.buf, new_cap) or_return
	}
	(^runtime.Raw_Dynamic_Array)(&cx.buf).len = cap(cx.buf)
	return nil
}

@(private)
read_token_tmp :: proc(cx: ^Unmarshal_Cx, tok: tape.Token) -> (res: string, err: runtime.Allocator_Error) {
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags { return string(cx.doc.src[tok.lo:][:tok.n]), nil }
	if tok.role == .Key && .Held not_in cx.doc.flags {
		if fx := table_key_text(cx.doc.src, tok); len(fx) > 0 { return fx, nil }
	}
	room := max(tape.text_room(cx.doc, tok), int(tok.n), 64)
	ensure_buf(cx, room) or_return
	s, ok := tape.node_text(cx.doc, tok, cx.buf[:])
	return s if ok else "", nil
}

@(private)
path_token_name :: proc(cx: ^Unmarshal_Cx, tok: tape.Token) -> string {
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags && tok.n > 0 { return string(cx.doc.src[tok.lo:][:tok.n]) }
	if fx := table_key_text(cx.doc.src, tok); len(fx) > 0 { return fx }
	return string(cx.doc.src[tok.lo:][:tok.n])
}

@(private)
record_step :: proc(cx: ^Unmarshal_Cx, step: tape.Step) {
	if cx.read.path != nil { _, _ = inject_at(cx.read.path, 0, step) }
}

@(private)
clone_token :: proc(cx: ^Unmarshal_Cx, tok: tape.Token) -> (cloned: string, err: runtime.Allocator_Error) {
	alloc := caller_alloc(cx)
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags {
		span := cx.doc.src[tok.lo:][:tok.n]
		if cx.read.borrow_strings || len(span) == 0 { return string(span), nil }
		out := runtime.mem_alloc_non_zeroed(len(span), 1, alloc) or_return
		copy(out, span)
		return string(out), nil
	}
	room := max(tape.text_room(cx.doc, tok), int(tok.n))
	if room == 0 { return "", nil }
	ensure_buf(cx, room) or_return
	s, ok := tape.node_text(cx.doc, tok, cx.buf[:])
	if !ok || len(s) == 0 { return "", nil }
	if cx.read.borrow_strings && s == string(cx.doc.src[tok.lo:][:tok.n]) { return string(cx.doc.src[tok.lo:][:tok.n]), nil }
	return strings.clone(s, alloc)
}

@(private)
is_list_type :: #force_inline proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	#partial switch _ in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Slice, ^runtime.Type_Info_Array: return true
	}
	return false
}

@(private)
is_scalar_type :: #force_inline proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	if ti.id == time.Time || ti.id == typed.Raw { return true }
	#partial switch _ in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_String, ^runtime.Type_Info_Boolean, ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_Enum:
		return true
	}
	return false
}

@(private)
struct_field_name :: proc(info: ^runtime.Type_Info_Struct, idx: int) -> (name: string, required: bool, skip: bool) {
	raw_val, has := typed.tag_lookup(info.tags[idx], TAG)
	if !has { raw_val, has = typed.tag_lookup(info.tags[idx], "stury") }
	if !has { return info.names[idx], false, false }
	comma := strings.index_byte(raw_val, ',')
	head := raw_val[:comma] if comma >= 0 else raw_val
	if head == "-" { return "", false, true }
	req := false
	if comma >= 0 {
		rest := raw_val[comma + 1:]
		for len(rest) > 0 {
			next := strings.index_byte(rest, ',')
			opt := rest[:next] if next >= 0 else rest
			if opt == "required" {
				req = true
				break
			}
			if next < 0 { break }
			rest = rest[next + 1:]
		}
	}
	return head if len(head) > 0 else info.names[idx], req, false
}

@(private)
refuse_typed :: proc(cx: ^Unmarshal_Cx, at: u64, detail: Typed_Refusal, step: Maybe(tape.Step) = nil) -> tape.Error {
	if s, ok := step.?; ok { record_step(cx, s) }
	return tape.Fault{at = at, rules = &typed.RULES, kind = .Refused, detail = u8(detail)}
}
