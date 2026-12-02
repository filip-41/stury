package xml

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

@(private)
Scalar_Kind :: enum u8 {
	None,
	String,
	Bool,
	I32,
	I64,
	U64,
	F64,
	Other,
}

@(private)
Field_Plan :: struct {
	name:        string,
	offset:      uintptr,
	ti:          ^runtime.Type_Info,
	size:        int,
	scalar_kind: Scalar_Kind,
	required:    bool,
	is_text:     bool,
	is_list:     bool,
}

@(private)
Struct_Plan :: struct {
	info:         ^runtime.Type_Info_Struct,
	fields:       []Field_Plan,
	slots:        []i32,
	mask:         u32,
	text_field:   i32,
	req_mask_lo:  u64,
	has_required: bool,
	has_text:     bool,
}

@(private = "file")
classify_scalar :: proc "contextless" (ti: ^runtime.Type_Info) -> Scalar_Kind {
	if ti.id == typed.Raw { return .None }
	if ti.id == time.Time { return .Other }
	base := runtime.type_info_base(ti)
	#partial switch info in base.variant {
	case ^runtime.Type_Info_String:
		if !info.is_cstring && info.encoding == .UTF_8 { return .String }
		return .Other
	case ^runtime.Type_Info_Boolean:
		if base.size == 1 { return .Bool }
		return .Other
	case ^runtime.Type_Info_Integer:
		if info.endianness == .Platform || info.endianness == (.Little if ODIN_ENDIAN == .Little else .Big) {
			if info.signed {
				if base.size == 4 { return .I32 }
				if base.size == 8 { return .I64 }
			} else if base.size == 8 {
				return .U64
			}
		}
		return .Other
	case ^runtime.Type_Info_Float:
		if info.endianness == .Platform && base.size == 8 { return .F64 }
		return .Other
	case ^runtime.Type_Info_Enum:
		return .Other
	}
	return .None
}

@(private = "file")
fnv1a_32 :: #force_inline proc "contextless" (s: string) -> u32 #no_bounds_check {
	h := u32(2166136261)
	b := raw_data(s)
	for i in 0 ..< len(s) {
		h = (h ~ u32(b[i])) * 16777619
	}
	return h
}

@(private)
get_struct_plan :: proc(cx: ^Unmarshal_Cx, info: ^runtime.Type_Info_Struct) -> (plan: ^Struct_Plan, err: runtime.Allocator_Error) {
	for &sp in cx.plans {
		if sp.info == info { return &sp, nil }
	}
	n := int(info.field_count)
	fields := make([]Field_Plan, n, cx.tmp) or_return
	count := 0
	text_field := i32(-1)
	req_mask_lo := u64(0)
	has_required := false
	has_text := false
	for i in 0 ..< n {
		name, req, skip := struct_field_name(info, i)
		if skip { continue }
		ti := info.types[i]
		is_txt := is_text_field_name(name)
		if is_txt {
			has_text = true
			if text_field < 0 { text_field = i32(count) }
		}
		if req {
			has_required = true
			if count < 64 { req_mask_lo |= u64(1) << uint(count) }
		}
		fields[count] = Field_Plan {
			name        = name,
			offset      = info.offsets[i],
			ti          = ti,
			size        = ti.size,
			scalar_kind = classify_scalar(ti),
			required    = req,
			is_text     = is_txt,
			is_list     = can_be_list(ti),
		}
		count += 1
	}
	used := fields[:count]
	slots: []i32
	mask := u32(0)
	if count > 8 {
		cap_slots := 16
		for cap_slots < count * 2 { cap_slots <<= 1 }
		slots_alloc, serr := make([]i32, cap_slots, cx.tmp)
		if serr != nil {
			delete(fields, cx.tmp)
			return nil, serr
		}
		slots = slots_alloc
		mask = u32(cap_slots - 1)
		for i in 0 ..< cap_slots { slots[i] = -1 }
		for &fp, fi in used {
			s := fnv1a_32(fp.name) & mask
			for {
				cur := slots[s]
				if cur < 0 {
					slots[s] = i32(fi)
					break
				}
				if used[cur].name == fp.name { break }
				s = (s + 1) & mask
			}
		}
	}
	if _, aerr := append(&cx.plans, Struct_Plan{
		info = info, fields = used, slots = slots, mask = mask,
		text_field = text_field, req_mask_lo = req_mask_lo,
		has_required = has_required, has_text = has_text,
	}); aerr != nil {
		delete(slots, cx.tmp)
		delete(fields, cx.tmp)
		return nil, aerr
	}
	return &cx.plans[len(cx.plans) - 1], nil
}

@(private)
plan_find_field :: #force_inline proc "contextless" (sp: ^Struct_Plan, name: string) -> int #no_bounds_check {
	if sp.has_text && len(name) == 5 && raw_data(name)[0] == '#' && name == tape.TEXT_KEY {
		return int(sp.text_field)
	}
	if len(sp.slots) == 0 {
		n := len(name)
		if n == 0 { return -1 }
		c0 := raw_data(name)[0]
		for &fp, i in sp.fields {
			if len(fp.name) == n && raw_data(fp.name)[0] == c0 && fp.name == name {
				return i
			}
		}
		return -1
	}
	mask := sp.mask
	slot := fnv1a_32(name) & mask
	for {
		idx := sp.slots[slot]
		if idx < 0 { return -1 }
		if sp.fields[idx].name == name { return int(idx) }
		slot = (slot + 1) & mask
	}
}

@(private = "file")
parse_i64_fast :: #force_inline proc "contextless" (s: []u8) -> (i64, bool) #no_bounds_check {
	n := len(s)
	if n == 0 { return 0, false }
	p := raw_data(s)
	neg := false
	i := 0
	if p[0] == '-' {
		neg = true
		i = 1
		if n == 1 { return 0, false }
	}
	digits := n - i
	if digits > 18 { return 0, false }
	c0 := p[i]
	if c0 == '0' {
		return 0, digits == 1
	}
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
fill_scalar_fast :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, tok: tape.Token, dst: rawptr, fp: ^Field_Plan) -> tape.Error {
	if tok.kind == .Null {
		intrinsics.mem_zero(dst, fp.size)
		return nil
	}
	raw_ok := !tape.text_decodes(tok) && .Held not_in cx.doc.flags
	switch fp.scalar_kind {
	case .String:
		if tok.kind == .String || tok.kind == .Plain || tok.kind == .Number {
			if raw_ok {
				span := cx.doc.src[tok.lo:][:tok.n]
				if cx.read.borrow_strings || len(span) == 0 {
					(^string)(dst)^ = string(span)
					return nil
				}
				out := runtime.mem_alloc_non_zeroed(len(span), 1, work_alloc(cx)) or_return
				intrinsics.mem_copy_non_overlapping(raw_data(out), raw_data(span), len(span))
				(^string)(dst)^ = string(out)
				return nil
			}
			(^string)(dst)^ = clone_token(cx, tok) or_return
			return nil
		}
	case .Bool:
		if raw_ok {
			s := cx.doc.src[tok.lo:][:tok.n]
			if len(s) == 4 && s[0] == 't' && s[1] == 'r' && s[2] == 'u' && s[3] == 'e' {
				(^bool)(dst)^ = true
				return nil
			}
			if len(s) == 5 && s[0] == 'f' && s[1] == 'a' && s[2] == 'l' && s[3] == 's' && s[4] == 'e' {
				(^bool)(dst)^ = false
				return nil
			}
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
			if v, ok := parse_i64_fast(cx.doc.src[tok.lo:][:tok.n]); ok {
				(^i64)(dst)^ = v
				return nil
			}
		}
	case .U64:
		if raw_ok {
			if v, ok := parse_u64_fast(cx.doc.src[tok.lo:][:tok.n]); ok {
				(^u64)(dst)^ = v
				return nil
			}
		}
	case .F64:
		if raw_ok && tok.n > 0 {
			num, ok := spell.number_strict(cx.doc.src, tok.lo, tok.lo + u64(tok.n))
			if ok {
				#partial switch num.kind {
				case .Float:
					fv := transmute(f64)num.bits
					if !math.is_nan(fv) && !math.is_inf(fv) {
						(^f64)(dst)^ = fv
						return nil
					}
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
Seen_Fields :: struct { lo: u64, hi: []bool }

@(private)
mark_seen :: #force_inline proc "contextless" (s: ^Seen_Fields, idx: int) {
	if idx < 64 { s.lo |= u64(1) << uint(idx) } else if idx - 64 < len(s.hi) { s.hi[idx - 64] = true }
}

@(private)
is_seen :: #force_inline proc "contextless" (s: ^Seen_Fields, idx: int) -> bool {
	return (s.lo & (u64(1) << uint(idx))) != 0 if idx < 64 else (idx - 64 < len(s.hi) && s.hi[idx - 64])
}

@(private)
check_required_plan :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, sp: ^Struct_Plan, seen: ^Seen_Fields, at: u64) -> tape.Error {
	if !sp.has_required {
		return nil
	}
	if len(sp.fields) <= 64 && (seen.lo & sp.req_mask_lo) == sp.req_mask_lo {
		return nil
	}
	for &fp, fi in sp.fields {
		if fp.required && !is_seen(seen, fi) {
			return refuse_typed(cx, fr, at, .Missing_Field, tape.Step(tape.Name(fp.name)))
		}
	}
	return nil
}

@(private)
fill_bit_set :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, info: ^runtime.Type_Info_Bit_Set) -> tape.Error {
	lo, hi := collect_list_elems(cx, fr) or_return
	intrinsics.mem_zero(fr.dst, fr.ti.size)
	einfo, is_enum := runtime.type_info_base(info.elem).variant.(^runtime.Type_Info_Enum)
	count := info.upper - info.lower + 1
	for idx in int(lo) ..< int(hi) {
		tok := cx.doc.nodes[cx.group_pool[idx]]
		step := tape.Step(tape.Index(idx - int(lo)))
		val: i64
		if is_enum {
			if tok.kind > .Plain { return refuse_typed(cx, fr, tok.lo, .Expected_Name, step) }
			s := read_token_tmp(cx, tok) or_return
			found := false
			for ename, ei in einfo.names { if ename == s { val, found = i64(einfo.values[ei]), true; break } }
			if !found { return refuse_typed(cx, fr, tok.lo, .Not_A_Member, step) }
		} else {
			if tok.kind > .Plain { return refuse_typed(cx, fr, tok.lo, .Expected_Integer, step) }
			s := read_token_tmp(cx, tok) or_return
			n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
			if !ok || n.kind == .Float { return refuse_typed(cx, fr, tok.lo, .Expected_Integer, step) }
			if n.kind != .Int {
				return refuse_typed(cx, fr, tok.lo, .Below_Minimum if len(s) > 0 && s[0] == '-' else .Above_Maximum, step)
			}
			val = i64(n.bits)
		}
		bit := val - info.lower
		if bit < 0 { return refuse_typed(cx, fr, tok.lo, .Below_Minimum, step) }
		if bit >= count { return refuse_typed(cx, fr, tok.lo, .Above_Maximum, step) }
		(^u8)(uintptr(fr.dst) + uintptr(bit / 8))^ |= 1 << uint(bit % 8)
	}
	return nil
}

@(private)
fill_scalar :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, v: tape.Node_Index, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	node := cx.doc.nodes[v]
	if ti.id == typed.Raw {
		lo := node.lo
		hi := lo + u64(node.n)
		if node.kind > .Plain {
			end, ok := close_end(cx.doc, v)
			hi = end if ok else lo
		}
		if lo < hi {
			raw_s := string(cx.doc.src[lo:hi])
			(^string)(dst)^ = raw_s if cx.read.borrow_strings else (strings.clone(raw_s, work_alloc(cx)) or_return)
		} else {
			(^string)(dst)^ = ""
		}
		return nil
	}
	return fill_token_scalar(cx, fr, node, dst, ti)
}

@(private)
fill_token_scalar :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, tok: tape.Token, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	if ti.id == typed.Raw {
		if tok.n > 0 {
			raw_s := string(cx.doc.src[tok.lo:][:tok.n])
			(^string)(dst)^ = raw_s if cx.read.borrow_strings else (strings.clone(raw_s, work_alloc(cx)) or_return)
		} else {
			(^string)(dst)^ = ""
		}
		return nil
	}
	if tok.kind == .Null {
		intrinsics.mem_zero(dst, ti.size)
		return nil
	}
	if ti.id == time.Time {
		if tok.kind > .Plain { return refuse_typed(cx, fr, tok.lo, .Expected_Date_Time) }
		s := read_token_tmp(cx, tok) or_return
		nsec, spelled, in_range := spell.date_time_nsec(s)
		if !spelled { return refuse_typed(cx, fr, tok.lo, .Bad_Date_Time) }
		if !in_range { return refuse_typed(cx, fr, tok.lo, .Out_Of_Range) }
		(^time.Time)(dst)^ = {nsec}
		return nil
	}
	base := runtime.type_info_base(ti)
	#partial switch info in base.variant {
	case ^runtime.Type_Info_String:
		if info.is_cstring || info.encoding != .UTF_8 { return tape.Bad_Option{"type"} }
		if tok.kind > .Plain { return refuse_typed(cx, fr, tok.lo, .Expected_String) }
		if tok.kind == .True || tok.kind == .False {
			w := "true" if tok.kind == .True else "false"
			(^string)(dst)^ = w if cx.read.borrow_strings else (strings.clone(w, work_alloc(cx)) or_return)
		} else {
			(^string)(dst)^ = clone_token(cx, tok) or_return
		}
		return nil
	case ^runtime.Type_Info_Boolean:
		if tok.kind > .Plain { return refuse_typed(cx, fr, tok.lo, .Expected_Bool) }
		s := read_token_tmp(cx, tok) or_return
		val := tok.kind == .True || s == "true"
		if !val && tok.kind != .False && s != "false" { return refuse_typed(cx, fr, tok.lo, .Expected_Bool) }
		return nil if write_word(dst, 1 if val else 0, base.size) else tape.Bad_Option{"type"}
	case ^runtime.Type_Info_Integer:
		if info.endianness != .Platform && info.endianness != (.Little if ODIN_ENDIAN == .Little else .Big) { return tape.Bad_Option{"type"} }
		if tok.kind > .Plain { return refuse_typed(cx, fr, tok.lo, .Expected_Integer) }
		s := read_token_tmp(cx, tok) or_return
		n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
		if !ok || n.kind == .Float { return refuse_typed(cx, fr, tok.lo, .Expected_Integer) }
		if n.kind == .Wide {
			if !is_int_digits(s) { return refuse_typed(cx, fr, tok.lo, .Expected_Integer) }
			return refuse_typed(cx, fr, tok.lo, .Below_Minimum if len(s) > 0 && s[0] == '-' else .Above_Maximum)
		}
		if n.kind == .Uint {
			if !info.signed && base.size == 8 {
				(^u64)(dst)^ = n.bits
				return nil
			}
			return refuse_typed(cx, fr, tok.lo, .Above_Maximum)
		}
		iv := i64(n.bits)
		if info.signed {
			lo_lim := i64(min(i8)) if base.size == 1 else i64(min(i16)) if base.size == 2 else i64(min(i32)) if base.size == 4 else min(i64)
			hi_lim := i64(max(i8)) if base.size == 1 else i64(max(i16)) if base.size == 2 else i64(max(i32)) if base.size == 4 else max(i64)
			if base.size != 1 && base.size != 2 && base.size != 4 && base.size != 8 { return tape.Bad_Option{"type"} }
			if iv < lo_lim { return refuse_typed(cx, fr, tok.lo, .Below_Minimum) }
			if iv > hi_lim { return refuse_typed(cx, fr, tok.lo, .Above_Maximum) }
		} else {
			if iv < 0 { return refuse_typed(cx, fr, tok.lo, .Below_Minimum) }
			hi_lim := u64(max(u8)) if base.size == 1 else u64(max(u16)) if base.size == 2 else u64(max(u32)) if base.size == 4 else max(u64)
			if base.size != 1 && base.size != 2 && base.size != 4 && base.size != 8 { return tape.Bad_Option{"type"} }
			if u64(iv) > hi_lim { return refuse_typed(cx, fr, tok.lo, .Above_Maximum) }
		}
		_ = write_word(dst, n.bits, base.size)
		return nil
	case ^runtime.Type_Info_Float:
		if info.endianness != .Platform { return tape.Bad_Option{"type"} }
		if tok.kind > .Plain { return refuse_typed(cx, fr, tok.lo, .Expected_Number) }
		s := read_token_tmp(cx, tok) or_return
		n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
		if !ok { return refuse_typed(cx, fr, tok.lo, .Expected_Number) }
		minus := len(s) > 0 && s[0] == '-'
		fv: f64
		switch n.kind {
		case .Int:
			fv = f64(i64(n.bits))
			if n.bits == 0 && minus { fv = -fv }
		case .Uint:
			fv = f64(n.bits)
		case .Float:
			fv = transmute(f64)n.bits
		case .Wide:
			parsed, pok := strconv.parse_f64(s)
			if !pok || math.is_nan(parsed) || math.is_inf(parsed) {
				return refuse_typed(cx, fr, tok.lo, .Below_Minimum if minus else .Above_Maximum)
			}
			fv = parsed
		}
		if math.is_nan(fv) { return refuse_typed(cx, fr, tok.lo, .Expected_Number) }
		if math.is_inf(fv) { return refuse_typed(cx, fr, tok.lo, .Below_Minimum if fv < 0 else .Above_Maximum) }
		switch base.size {
		case 4:
			v32 := f32(fv)
			if math.is_inf(f64(v32)) { return refuse_typed(cx, fr, tok.lo, .Below_Minimum if v32 < 0 else .Above_Maximum) }
			(^f32)(dst)^ = v32
		case 8:
			(^f64)(dst)^ = fv
		case:
			return tape.Bad_Option{"type"}
		}
		return nil
	case ^runtime.Type_Info_Enum:
		if tok.kind > .Plain { return refuse_typed(cx, fr, tok.lo, .Expected_Name) }
		s := read_token_tmp(cx, tok) or_return
		for name, i in info.names {
			if name == s {
				return nil if write_word(dst, u64(info.values[i]), base.size) else tape.Bad_Option{"type"}
			}
		}
		return refuse_typed(cx, fr, tok.lo, .Not_A_Member)
	}
	return tape.Bad_Option{"type"}
}

@(private)
is_int_digits :: proc "contextless" (s: string) -> bool {
	t := s[1:] if len(s) > 0 && s[0] == '-' else s
	if len(t) == 0 { return false }
	for c in transmute([]u8)t { if c < '0' || c > '9' { return false } }
	return true
}

@(private)
read_token_tmp :: proc(cx: ^Unmarshal_Cx, tok: tape.Token) -> (res: string, err: runtime.Allocator_Error) {
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags { return string(cx.doc.src[tok.lo:][:tok.n]), nil }
	room := max(tape.text_room(cx.doc, tok), int(tok.n), 64)
	if len(cx.buf) < room { resize(&cx.buf, room) or_return }
	s, ok := tape.node_text(cx.doc, tok, cx.buf[:])
	return s if ok else "", nil
}

@(private)
clone_key :: proc(cx: ^Unmarshal_Cx, tok: tape.Token, alloc: runtime.Allocator) -> (s: string, cloned: bool, err: runtime.Allocator_Error) {
	raw := key_text(cx.doc.src, tok)
	if cx.read.borrow_strings || len(raw) == 0 { return raw, false, nil }
	out := runtime.mem_alloc_non_zeroed(len(raw), 1, alloc) or_return
	copy(out, raw)
	return string(out), true, nil
}

@(private)
clone_token :: proc(cx: ^Unmarshal_Cx, tok: tape.Token) -> (cloned: string, err: runtime.Allocator_Error) {
	alloc := work_alloc(cx)
	if !tape.text_decodes(tok) && .Held not_in cx.doc.flags {
		span := cx.doc.src[tok.lo:][:tok.n]
		if cx.read.borrow_strings || len(span) == 0 { return string(span), nil }
		out := runtime.mem_alloc_non_zeroed(len(span), 1, alloc) or_return
		copy(out, span)
		return string(out), nil
	}
	room := max(tape.text_room(cx.doc, tok), int(tok.n))
	if room == 0 { return "", nil }
	if len(cx.buf) < room { resize(&cx.buf, room) or_return }
	s, ok := tape.node_text(cx.doc, tok, cx.buf[:])
	if !ok || len(s) == 0 { return "", nil }
	if cx.read.borrow_strings && .Held not_in cx.doc.flags && s == string(cx.doc.src[tok.lo:][:tok.n]) {
		return string(cx.doc.src[tok.lo:][:tok.n]), nil
	}
	return strings.clone(s, alloc)
}

@(private)
can_be_list :: proc "contextless" (ti: ^runtime.Type_Info) -> bool {
	work: [16]^runtime.Type_Info
	work[0] = ti
	n := 1
	for n > 0 {
		n -= 1
		#partial switch v in runtime.type_info_base(work[n]).variant {
		case ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Slice, ^runtime.Type_Info_Array, ^runtime.Type_Info_Enumerated_Array, ^runtime.Type_Info_Bit_Set:
			return true
		case ^runtime.Type_Info_Pointer:
			if v.elem != nil && n < len(work) {
				work[n] = v.elem
				n += 1
			}
		case ^runtime.Type_Info_Union:
			for arm in v.variants {
				if n < len(work) {
					work[n] = arm
					n += 1
				}
			}
		}
	}
	return false
}

@(private)
is_text_field_name :: #force_inline proc "contextless" (name: string) -> bool {
	return name == tape.TEXT_KEY || name == "$text"
}

@(private)
struct_field_name :: proc(info: ^runtime.Type_Info_Struct, idx: int) -> (name: string, required: bool, skip: bool) {
	raw_val, has := typed.tag_lookup(info.tags[idx], TAG)
	if !has { raw_val, has = typed.tag_lookup(info.tags[idx], "stury") }
	if !has { return info.names[idx], false, false }
	if raw_val == "-" { return "", false, true }
	comma := strings.index_byte(raw_val, ',')
	head := raw_val[:comma] if comma >= 0 else raw_val
	req := false
	if comma >= 0 {
		flags := raw_val[comma + 1:]
		for len(flags) > 0 {
			k := strings.index_byte(flags, ',')
			part := flags[:k] if k >= 0 else flags
			if part == "required" {
				req = true
				break
			}
			if k < 0 { break }
			flags = flags[k + 1:]
		}
	}
	return head if len(head) > 0 else info.names[idx], req, false
}

@(private)
Trial_Block :: struct { ptr: rawptr, size, align: int }
@(private)
Deferred_Free :: struct { ptr: rawptr, size: int, alloc: runtime.Allocator }
@(private)
Trial_Alloc :: struct { backing: runtime.Allocator, blocks: [dynamic]Trial_Block }

@(private)
trial_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	ta := (^Trial_Alloc)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		res, err := ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil { return nil, err }
		if size > 0 {
			if _, perr := append(&ta.blocks, Trial_Block{raw_data(res), size, alignment}); perr != nil {
				_, _ = ta.backing.procedure(ta.backing.data, .Free, 0, 0, raw_data(res), size, loc)
				return nil, .Out_Of_Memory
			}
		}
		return res, nil
	case .Resize, .Resize_Non_Zeroed:
		res, err := ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil { return nil, err }
		if old_memory != nil {
			for &b, idx in ta.blocks {
				if b.ptr == old_memory {
					if size == 0 { unordered_remove(&ta.blocks, idx) } else { b = {raw_data(res), size, alignment} }
					return res, nil
				}
			}
		}
		if size > 0 {
			if _, perr := append(&ta.blocks, Trial_Block{raw_data(res), size, alignment}); perr != nil {
				if old_memory == nil { _, _ = ta.backing.procedure(ta.backing.data, .Free, 0, 0, raw_data(res), size, loc) }
				return res if old_memory != nil else nil, .Out_Of_Memory
			}
		}
		return res, nil
	case .Free:
		if old_memory != nil {
			for b, idx in ta.blocks { if b.ptr == old_memory { unordered_remove(&ta.blocks, idx); break } }
		}
		return ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
	case .Free_All, .Query_Features, .Query_Info:
		return ta.backing.procedure(ta.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	return nil, .Mode_Not_Implemented
}

@(private)
rollback_blocks :: proc(ta: ^Trial_Alloc) {
	if ta == nil { return }
	#reverse for b in ta.blocks { runtime.mem_free_with_size(b.ptr, b.size, ta.backing) }
	clear(&ta.blocks)
}

@(private)
free_trial :: proc(cx: ^Unmarshal_Cx, tr: ^Union_Trial) {
	if tr.alloc != nil {
		delete(tr.alloc.blocks)
		free(tr.alloc, cx.tmp)
		tr.alloc = nil
	}
	if tr.work != nil {
		delete(tr.work, cx.tmp)
		tr.work = nil
	}
}

@(private)
write_word :: #force_inline proc "contextless" (dst: rawptr, val: u64, size: int) -> bool {
	switch size {
	case 1: (^u8)(dst)^ = u8(val)
	case 2: (^u16)(dst)^ = u16(val)
	case 4: (^u32)(dst)^ = u32(val)
	case 8: (^u64)(dst)^ = val
	case:   return false
	}
	return true
}

@(private)
set_union_tag :: #force_inline proc "contextless" (dst: rawptr, info: ^runtime.Type_Info_Union, ti_size: int, tag_val: u64) {
	if info.tag_type != nil && info.tag_offset < uintptr(ti_size) {
		_ = write_word(rawptr(uintptr(dst) + uintptr(info.tag_offset)), tag_val, info.tag_type.size)
	}
}

@(private)
refuse_typed :: proc(cx: ^Unmarshal_Cx, fr: ^Unmarshal_Frame, at: u64, detail: Typed_Refusal, step: Maybe(tape.Step) = nil) -> tape.Error {
	if s, ok := step.?; ok { fr.path_idx = push_path_node(cx, fr.path_idx, s) }
	return tape.Fault{at = at, rules = &typed.RULES, kind = .Refused, detail = u8(detail)}
}
