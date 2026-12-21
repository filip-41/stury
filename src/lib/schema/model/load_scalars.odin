// Unified scalar, enum, map-key, and bit-set decoders shared by document loading and streaming loading.
package model

import "base:runtime"
import "core:encoding/uuid"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:time"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

@(private)
Scalar_Kind :: enum u8 { Wrong, Null, String, Number, True, False, Non_Finite }

@(private)
Scalar_Env :: struct {
	plan: ^Type_Plan, re_scratch: ^regex.Scratch, stream: ^Stream_Loader, stream_sf: ^Stream_Field,
	steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, fail_count: ^u64,
	allocator, err_alloc, scratch: runtime.Allocator, silent, secret, has_val, opt_sec, wrote: bool,
}

@(private = "file")
scalar_want_text :: proc(plan: ^Type_Plan, tn: ^Type_Node) -> string {
	#partial switch tn.kind {
	case .Uuid:              return "uuid"
	case .Base64:            return "base64"
	case .Hex:               return "hex"
	case .Time:              return "date-time"
	case .Decimal:           return "decimal"
	case .Number_Text:       return "number"
	case .Bool, .Bool_Wide:  return "bool"
	case .Enum:              return "string" if plan.enums[tn.enum_idx].by_name else "integer"
	case .I8 ..= .F64:       return type_name_short(tn.ti)
	}
	return "string"
}

@(private = "file")
scalar_emit_fails :: proc(e: ^Scalar_Env, leaf: ^rules.Leaf, fails: bit_set[rules.Error_Kind; u64], at: u64) -> bool {
	if fails == {} { return true }
	if e.stream != nil { return stream_emit_leaf_fails(e.stream, e.stream.sp, leaf, fails, false, at, e.stream_sf) }
	e.fail_count^ += 1
	return emit_leaf_fails(leaf, fails, false, at, e.steps, e.sink, e.first, e.oom, e.err_alloc, e.scratch, e.silent, e.secret)
}

@(private = "file")
scalar_fail :: proc(e: ^Scalar_Env, kind: Error_Kind, at: u64, want := Want{}) -> bool {
	if e.stream != nil { return stream_fail(e.stream, kind, at, "", want, sf = e.stream_sf) }
	e.fail_count^ += 1
	return record_failure(e.sink, e.first, e.oom, e.err_alloc, kind, at, e.steps, "", want, e.silent, e.secret)
}

@(private = "file")
scalar_check_string :: proc(e: ^Scalar_Env, rule_idx: i32, s: string, at: u64) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &e.plan.leaves[rule_idx - 1]
	if leaf.pattern == nil && leaf.formats == {} {
		if n := u64(len(s)); leaf.min_length <= 1 && n >= leaf.min_length && n <= leaf.max_length { return true }
	}
	rs: ^regex.Scratch
	if leaf.pattern != nil { if e.stream != nil && !stream_ensure_re(e.stream) { return false }; rs = e.re_scratch }
	fails, _ := rules.judge_string(leaf, s, rs, 0, e.scratch)
	return scalar_emit_fails(e, leaf, fails, at)
}

@(private = "file")
scalar_check_number :: proc(e: ^Scalar_Env, rule_idx: i32, text: string, small: Maybe(i64), at: u64) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &e.plan.leaves[rule_idx - 1]
	if v, is_small := small.?; is_small && .Fast in leaf.flags {
		if (!leaf.minimum.set || (v > leaf.minimum.int if leaf.minimum.exclusive else v >= leaf.minimum.int)) &&
		   (!leaf.maximum.set || (v < leaf.maximum.int if leaf.maximum.exclusive else v <= leaf.maximum.int)) {
			return true
		}
	}
	return scalar_emit_fails(e, leaf, rules.judge_number(leaf, text, small), at)
}

@(private = "file")
decode_time_stored :: proc(e: ^Scalar_Env, tm: time.Time, dest: rawptr, rule_idx: i32, at: u64) -> bool {
	(^time.Time)(dest)^ = tm
	if rule_idx <= 0 { return true }
	fbuf: [40]u8 = ---
	if canon, cok := format_rfc3339_utc(tm, &fbuf); cok { return scalar_check_string(e, rule_idx, canon, at) }
	return scalar_fail(e, .Bad_Format, at)
}

@(private)
decode_scalar_common :: proc(e: ^Scalar_Env, tn: ^Type_Node, dest: rawptr, rule_idx: i32, not_null: bool, at: u64, vk: Scalar_Kind, text: string) -> bool {
	if (tn.kind == .Cstring || tn.kind == .Number_Text) && vk == .Null {
		if not_null { _ = scalar_fail(e, .Wrong_Kind, at, {tn.type, scalar_want_text(e.plan, tn)}); return false }
		return true
	}
	want_num := (tn.kind >= .I8 && tn.kind <= .F64) || tn.kind == .Number_Text || (tn.kind == .Enum && !e.plan.enums[tn.enum_idx].by_name)
	want_str := tn.kind == .String || tn.kind == .Email || tn.kind == .Cstring || tn.kind == .Bytes || tn.kind == .Uuid || tn.kind == .Base64 || tn.kind == .Hex || (tn.kind == .Time && vk != .Number) || (tn.kind == .Enum && e.plan.enums[tn.enum_idx].by_name)
	if (want_num || tn.kind == .Decimal) && vk == .Non_Finite { _ = scalar_fail(e, .Non_Finite, at); return false }
	if (want_num && vk != .Number) || (want_str && vk != .String) || (tn.kind == .Decimal && vk != .Number && vk != .String) || ((tn.kind == .Bool || tn.kind == .Bool_Wide) && vk != .True && vk != .False) {
		_ = scalar_fail(e, .Wrong_Kind, at, {tn.type, scalar_want_text(e.plan, tn)}); return false
	}

	#partial switch tn.kind {
	case .Bool, .Bool_Wide:
		typed.write_size(uintptr(dest), u64(vk == .True), tn.size)
		return true
	case .String, .Email, .Cstring, .Uuid, .Base64, .Hex:
		if !scalar_check_string(e, rule_idx, text, at) { return false }
		ck := Error_Kind.None
		#partial switch tn.kind {
		case .String, .Email:
			if (e.first.kind == .None || e.has_val) && len(text) > 0 { cl, cerr := strings.clone(text, e.allocator); if cerr != nil { e.oom^ = true; return false }; (^string)(dest)^ = cl; e.wrote = true }
		case .Cstring:
			if e.first.kind == .None || e.has_val { cs, cerr := strings.clone_to_cstring(text, e.allocator); if cerr != nil { e.oom^ = true; return false }; (^cstring)(dest)^ = cs; e.wrote = true }
		case .Uuid:
			id: uuid.Identifier; id, ck = decode_uuid(text); if ck == .None && (e.first.kind == .None || e.has_val) { (^uuid.Identifier)(dest)^ = id }
		case .Hex:
			if e.first.kind == .None || e.has_val { hx: Hex; hx, ck = decode_hex(text, e.allocator); if ck == .None { (^Hex)(dest)^ = hx; if len(hx) > 0 { e.wrote = true } } }
		case .Base64:
			if e.first.kind == .None || e.has_val { b64: Base64; b64, ck = decode_base64(text, e.allocator); if ck == .None { (^Base64)(dest)^ = b64; if len(b64) > 0 { e.wrote = true } } }
		}
		if ck == .No_Memory { e.oom^ = true; return false }
		if ck != .None { _ = scalar_fail(e, ck, at); return false }
		return true
	case .Bytes:
		if rule_idx > 0 {
			leaf := &e.plan.leaves[rule_idx - 1]
			if leaf.pattern != nil || leaf.formats != {} {
				rs: ^regex.Scratch
				if leaf.pattern != nil { if e.stream != nil && !stream_ensure_re(e.stream) { return false }; rs = e.re_scratch }
				fails, _ := rules.judge_string(leaf, text, rs, 0, e.scratch)
				if fails -= {.Too_Short, .Too_Long}; fails != {} && !scalar_emit_fails(e, leaf, fails, at) { return false }
			}
		}
		b64, bck := decode_base64(text, e.allocator)
		if bck == .No_Memory { e.oom^ = true; return false }
		if bck != .None { _ = scalar_fail(e, bck, at); return false }
		if rule_idx > 0 {
			leaf := &e.plan.leaves[rule_idx - 1]
			if bf := rules.judge_bytes(leaf, ([]u8)(b64)); bf != {} {
				delete(b64, e.allocator)
				return scalar_emit_fails(e, leaf, bf, at)
			}
		}
		if e.first.kind == .None || e.has_val {
			(^[]u8)(dest)^ = ([]u8)(b64)
			if len(b64) > 0 { e.wrote = true }
		} else {
			delete(b64, e.allocator)
		}
		return true
	case .I8 ..= .U64:
		small, k := parse_int_decimal(tn, text, dest)
		if k != .None { _ = scalar_fail(e, k, at, {tn.type, type_name_short(tn.ti)} if k == .Wrong_Kind else {}); return false }
		return scalar_check_number(e, rule_idx, text, small, at)
	case .F32, .F64:
		bad := false
		if tn.kind == .F32 { v, fok := strconv.parse_f32(text); bad = !fok || math.is_nan(v) || math.is_inf(v, 0); if !bad { (^f32)(dest)^ = v } } else { v, fok := strconv.parse_f64(text); bad = !fok || math.is_nan(v) || math.is_inf(v, 0); if !bad { (^f64)(dest)^ = v } }
		if bad { _ = scalar_fail(e, .Below_Minimum if strings.has_prefix(text, "-") else .Above_Maximum, at); return false }
		return scalar_check_number(e, rule_idx, text, nil, at)
	case .Number_Text, .Decimal:
		if tn.kind == .Decimal && vk == .String {
			if !spell.valid_decimal_text(text) { _ = scalar_fail(e, .No_Match, at); return false }
			if !scalar_check_string(e, rule_idx, text, at) { return false }
		}
		if !scalar_check_number(e, rule_idx, text, nil, at) { return false }
		if e.first.kind == .None || e.has_val {
			cl, cerr := strings.clone(text, e.allocator); if cerr != nil { e.oom^ = true; return false }
			(^Number_Text)(dest)^ = {text = cl, value = parse_f64_approx(cl)}; e.wrote = true
		}
		return true
	case .Time:
		tm, tk := time.Time{}, Error_Kind.No_Match
		if vk != .Number {
			tm, tk = decode_time(text, e.opt_sec)
		} else if n, nok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); nok {
			tm, tk = decode_epoch_time(n)
		}
		if tk != .None { _ = scalar_fail(e, tk, at); return false }
		return decode_time_stored(e, tm, dest, rule_idx, at)
	case .Enum:
		if k := parse_enum_text(&e.plan.enums[tn.enum_idx], tn.size, text, dest, true); k != .None {
			_ = scalar_fail(e, k, at, {tn.type, "integer"} if k == .Wrong_Kind else {}); return false
		}
		return true
	}
	_ = scalar_fail(e, .Unsupported, at)
	return false
}

@(private)
decode_scalar :: proc(l: ^Loader, tn: ^Type_Node, v: rules.Value, dest: rawptr, rule_idx: i32, not_null: bool, at: u64, cell: bool, $PARTIAL: bool) {
	vk := rules.value_kind(v)
	env := Scalar_Env{plan = l.plan, re_scratch = &l.re_scratch, steps = l.steps[:], sink = l.sink, first = &l.first, oom = &l.oom, fail_count = &l.fail_count, allocator = l.allocator, err_alloc = l.out, scratch = l.scratch, silent = l.silent, secret = l.secret_depth > 0, has_val = l.sink != nil && !l.silent}
	buf: [256]u8 = ---
	#partial switch tn.kind {
	case .Bytes:
		if vk == .Bytes {
			raw, owned, ok := rules.value_bytes(v, buf[:], l.scratch); defer if owned { delete(raw, l.scratch) }
			if !ok { l.oom = true; return }
			if rule_idx > 0 {
				leaf := &l.plan.leaves[rule_idx - 1]
				if fails := rules.judge_bytes(leaf, raw); fails != {} {
					_ = scalar_emit_fails(&env, leaf, fails, at)
					return
				}
			}
			if len(raw) > 0 { cp, cerr := make([]u8, len(raw), l.allocator); if cerr != nil { l.oom = true; return }; copy(cp, raw); (^[]u8)(dest)^ = cp }
			return
		}
	case .Time:
		if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil { env.opt_sec = tape.date_kind(ref.doc, ref.node) != .None }
	case .Bit_Set: decode_bit_set(l, tn, v, dest, rule_idx, at, PARTIAL); return
	case .Raw:
		when PARTIAL {
			if val_is_open(l, v) { return }
		}
		if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil && int(ref.node) < len(ref.doc.nodes) {
			n := ref.doc.nodes[ref.node]; sb, eb := n.lo, n.lo + u64(n.n)
			if n.kind >= .Array && ref.doc.format != nil && ref.doc.format.close_end != nil { if ce, cok := ref.doc.format.close_end(ref.doc, ref.node); cok { eb = ce } } else if n.kind < .Array && ref.doc.format != nil && ref.doc.format.bounds != nil { head, tail := ref.doc.format.bounds(ref.doc.src, n); sb, eb = n.lo - u64(head), n.lo + u64(n.n) + u64(tail) }
			if sb <= eb && eb <= u64(len(ref.doc.src)) { raw_s, cerr := strings.clone(string(ref.doc.src[sb:eb]), l.allocator); if cerr != nil { l.oom = true; return }; (^typed.Raw)(dest)^ = typed.Raw(raw_s) }
		}
		return
	case .Value: cv, cerr := rules.clone_value(v, l.allocator, l.scratch); if cerr != nil { l.oom = true; return }; (^rules.Value)(dest)^ = cv; return
	}

	sk, text, owned := Scalar_Kind.Wrong, "", false
	if (tn.kind == .Cstring || tn.kind == .Number_Text) && (vk == .Null || is_empty_cell(v)) {
		sk = .Null
	} else if tn.kind == .Bool || tn.kind == .Bool_Wide {
		if vk == .True || vk == .False { sk = .True if vk == .True else .False } else if (cell || is_cell(v)) && vk == .String {
			if bs, bown, bok := rules.value_string(v, buf[:], l.scratch); bok {
				if bs == "true" || bs == "false" { sk = .True if bs == "true" else .False }
				if bown { delete(bs, l.scratch) }
			} else {
				l.oom = true; return
			}
		}
	} else if (tn.kind >= .I8 && tn.kind <= .F64) || tn.kind == .Number_Text || (tn.kind == .Enum && !l.plan.enums[tn.enum_idx].by_name) || ((tn.kind == .Decimal || tn.kind == .Time) && vk == .Number) {
		nf, nok: bool; text, owned, nok, nf = extract_number_text(l, v, buf[:], cell)
		if l.oom { if owned { delete(text, l.scratch) }; return }
		sk = .Non_Finite if nf else (.Number if nok else .Wrong)
	} else {
		sok: bool; text, owned, sok = extract_string(l, v, buf[:], cell)
		if l.oom { if owned { delete(text, l.scratch) }; return }
		if sok { sk = .String }
	}
	defer if owned { delete(text, l.scratch) }
	_ = decode_scalar_common(&env, tn, dest, rule_idx, not_null, at, sk, text)
}

@(private = "file")
is_canonical_int_key :: proc "contextless" (text: string) -> bool {
	if len(text) == 0 { return false }
	body := text[1:] if text[0] == '-' else text
	if len(body) == 0 || body[0] < '0' || body[0] > '9' { return false }
	if body[0] == '0' { return len(body) == 1 && len(body) == len(text) }
	for c in transmute([]u8)body[1:] { if c < '0' || c > '9' { return false } }
	return true
}

@(private = "file")
parse_int_decimal :: proc(tn: ^Type_Node, text: string, dest: rawptr) -> (small: Maybe(i64), kind: Error_Kind) {
	d, dok := spell.decimal_parse(text)
	if !dok || !spell.decimal_integral(d) { return nil, .Wrong_Kind }
	if tn.kind <= .I64 {
		iv, iok := spell.decimal_i64(d)
		if !iok { return nil, .Below_Minimum if d.neg else .Above_Maximum }
		if iv < INT_MIN_TABLE[tn.kind] { return nil, .Below_Minimum }
		if iv > INT_MAX_TABLE[tn.kind] { return nil, .Above_Maximum }
		typed.write_size(uintptr(dest), u64(iv), tn.size)
		return iv, .None
	}
	uv, uok := spell.decimal_u64(d)
	if !uok { return nil, .Below_Minimum if d.neg else .Above_Maximum }
	if tn.kind != .U64 && uv > u64(INT_MAX_TABLE[tn.kind]) { return nil, .Above_Maximum }
	typed.write_size(uintptr(dest), uv, tn.size)
	return i64(uv) if uv <= u64(max(i64)) else nil, .None
}

@(private = "file")
enum_lookup_text :: proc(ei: ^Enum_Info, text: string, allow_decimal: bool) -> (val: u64, kind: Error_Kind) {
	if ei.by_name {
		if v, ok := typed.enum_lookup_by_name(ei.names, ei.values, text); ok { return v, .None }
		return 0, .Not_A_Member
	}
	num: spell.Number
	if allow_decimal {
		d, dok := spell.decimal_parse(text); if !dok || !spell.decimal_integral(d) { return 0, .Wrong_Kind }
		if ei.is_unsigned {
			uv, fits := spell.decimal_u64(d); if !fits { return 0, .Not_A_Member }
			num = {uv, .Uint}
		} else {
			iv, fits := spell.decimal_i64(d); if !fits { return 0, .Not_A_Member }
			num = {u64(iv), .Int}
		}
	} else {
		if !is_canonical_int_key(text) { return 0, .Wrong_Kind }
		if ei.is_unsigned {
			uv, pok := strconv.parse_u64_of_base(text, 10); if !pok { return 0, .Wrong_Kind }
			num = {uv, .Uint}
		} else {
			iv, pok := strconv.parse_i64_of_base(text, 10); if !pok { return 0, .Wrong_Kind }
			num = {u64(iv), .Int}
		}
	}
	if ev, found := typed.enum_lookup_by_number(ei.values, !ei.is_unsigned, num); found { return ev, .None }
	return 0, .Not_A_Member
}

@(private = "file")
parse_enum_text :: proc(ei: ^Enum_Info, size: int, text: string, dest: rawptr, allow_decimal: bool) -> Error_Kind {
	ev, k := enum_lookup_text(ei, text, allow_decimal)
	if k == .None { typed.write_size(uintptr(dest), ev, size) }
	return k
}

@(private)
parse_map_key_text :: proc(plan: ^Type_Plan, key_tn: ^Type_Node, text: string, dest: rawptr, allocator: runtime.Allocator) -> Error_Kind {
	#partial switch key_tn.kind {
	case .String:      s, err := strings.clone(text, allocator); if err != nil { return .No_Memory }; (^string)(dest)^ = s; return .None
	case .Cstring:     cs, err := strings.clone_to_cstring(text, allocator); if err != nil { return .No_Memory }; (^cstring)(dest)^ = cs; return .None
	case .Enum:        return parse_enum_text(&plan.enums[key_tn.enum_idx], key_tn.size, text, dest, false)
	case .I8 ..= .U64:
		if !is_canonical_int_key(text) { return .Wrong_Kind }
		_, k := parse_int_decimal(key_tn, text, dest); return k
	}
	return .Unsupported
}

@(private)
decode_map_key :: proc(l: ^Loader, key_tn: ^Type_Node, text: string, dest: rawptr, at: u64) -> bool {
	k := parse_map_key_text(l.plan, key_tn, text, dest, l.allocator)
	if k == .None { return true }
	if k == .No_Memory { l.oom = true; return false }
	return loader_fail(l, k, at, "", {key_tn.type, type_name_short(key_tn.ti)} if (k == .Wrong_Kind && key_tn.kind >= .I8 && key_tn.kind <= .U64) else {})
}

@(private = "file")
decode_bit_set :: proc(l: ^Loader, tn: ^Type_Node, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, $PARTIAL: bool) {
	if rules.value_kind(v) != .Array { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "array"}); return }
	elems, ok := extract_array(v, l.scratch); if !ok { l.oom = true; return }
	if !check_count_leaf(l.plan, rule_idx, u64(len(elems)), false, at, l.steps[:], l.sink, &l.first, &l.oom, l.out, l.scratch, l.silent, l.secret_depth > 0, max_only = PARTIAL && val_is_open(l, v)) {
		l.fail_count += 1; if loader_stopped(l) { return }
	}
	bytes := ([^]u8)(dest)[:tn.size]; buf: [128]u8 = ---
	for elem, i in elems {
		if !push_oom(&l.oom, &l.steps, tape.Step(tape.Index(i))) { return }
		bit_val: i64; fail_kind := Error_Kind.None
		if tn.enum_idx >= 0 && l.plan.enums[tn.enum_idx].by_name {
			s, owned, sok := extract_string(l, elem, buf[:], false)
			if !sok { fail_kind = .Wrong_Kind } else {
				ev: u64; ev, fail_kind = enum_lookup_text(&l.plan.enums[tn.enum_idx], s, false)
				if fail_kind == .None { bit_val = i64(ev) }
			}
			if owned { delete(s, l.scratch) }
		} else {
			ns, owned, nok, nf := extract_number_text(l, elem, buf[:], false)
			if nf { fail_kind = .Non_Finite } else if !nok { fail_kind = .Wrong_Kind } else if tn.enum_idx >= 0 {
				ev: u64; ev, fail_kind = enum_lookup_text(&l.plan.enums[tn.enum_idx], ns, true)
				if fail_kind == .None { bit_val = i64(ev) }
			} else {
				d, dok := spell.decimal_parse(ns); iv, fits := spell.decimal_i64(d)
				if !dok || !spell.decimal_integral(d) || !fits || iv < tn.bit_lower || iv >= tn.bit_lower + i64(tn.count) { fail_kind = .Not_A_Member } else { bit_val = iv }
			}
			if owned { delete(ns, l.scratch) }
		}
		if fail_kind != .None { if !l.oom { _ = loader_fail(l, fail_kind, value_offset(elem)) }; pop(&l.steps); if loader_stopped(l) { return }; continue }
		pop(&l.steps)
		bit_idx := u64(bit_val - tn.bit_lower); bytes[bit_idx / 8] |= u8(1) << uint(bit_idx % 8)
	}
}
