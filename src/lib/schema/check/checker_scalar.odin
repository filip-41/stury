// Scalar leaf evaluation, token decoding, number normalization, and leaf error emission.
package check

import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
doc_token_text :: proc(doc: ^tape.Document, t: tape.Token, allocator: runtime.Allocator) -> (text: string, owned: bool, ok: bool) {
	if (t.kind == .Null || t.kind == .True || t.kind == .False) && t.role != .Key { return "", false, true }
	room := tape.text_room(doc, t)
	if room == 0 {
		if s, tok := tape.node_text(doc, t, nil); tok { return s, false, true }
		if t.kind == .Number && doc.format != nil && .Binary in doc.format.caps { return "", false, false }
		return string(doc.src[t.lo:][:t.n]), false, true
	}
	buf, err := make([]u8, max(room, int(t.n)), allocator)
	if err != nil { return "", false, false }
	s, tok := tape.node_text(doc, t, buf)
	if !tok {
		delete(buf, allocator)
		return "", false, false
	}
	if raw_data(s) == raw_data(buf) && len(s) == len(buf) { return s, true, true }
	cloned, cerr := strings.clone(s, allocator)
	delete(buf, allocator)
	if cerr != nil { return "", false, false }
	return cloned, true, true
}

@(private)
token_decoded_scalar_src :: proc(src: []u8, format: ^tape.Format, xml_ext: ^tape.Doc_Ext, bin_mode: Bin_Mode, scratch: runtime.Allocator, t: tape.Token, buf: []u8) -> (text: string, owned: bool, ok: bool) {
	if (t.kind == .Null || t.kind == .True || t.kind == .False) && t.role != .Key { return "", false, true }
	if !(tape.text_decodes(t) || (t.kind == .Number && bin_mode != .Text)) {
		return string(src[t.lo:][:t.n]), false, true
	}
	doc := tape.Document{src = src, format = format, ext = xml_ext}
	if len(buf) > 0 {
		room := tape.text_room(&doc, t)
		if room == 0 {
			if s, tok := tape.node_text(&doc, t, nil); tok { return s, false, true }
			if t.kind == .Number && bin_mode != .Text { return "", false, false }
			return string(src[t.lo:][:t.n]), false, true
		}
		if room <= len(buf) {
			if s, tok := tape.node_text(&doc, t, buf); tok { return s, false, true }
			return "", false, false
		}
	}
	return doc_token_text(&doc, t, scratch)
}

@(private)
token_key_text :: proc(h: ^Checker, t: tape.Token) -> (text: string, owned: bool, ok: bool) {
	if !tape.text_decodes(t) && !(t.kind == .Number && h.bin_mode != .Text) {
		return string(h.src[t.lo:][:t.n]), false, true
	}
	doc := tape.Document{src = h.src, format = h.format, ext = h.xml_ext}
	return doc_token_text(&doc, t, h.scratch)
}

@(private)
token_decoded_scalar :: proc(h: ^Checker, t: tape.Token, buf: []u8) -> (text: string, owned: bool, ok: bool) {
	if t.kind == .Null || t.kind == .True || t.kind == .False { return "", false, true }
	if !tape.text_decodes(t) && !(t.kind == .Number && h.bin_mode != .Text) {
		return string(h.src[t.lo:][:t.n]), false, true
	}
	doc := tape.Document{src = h.src, format = h.format, ext = h.xml_ext}
	if tape.text_room(&doc, t) <= len(buf) {
		if s, tok := tape.node_text(&doc, t, buf); tok { return s, false, true }
	}
	return doc_token_text(&doc, t, h.scratch)
}

@(private = "file")
resolve_plain_token :: proc(l: ^rules.Leaf, text: string) -> (kind: tape.Kind, num_val: spell.Number, has_num: bool) {
	if .Null in l.plain && (len(text) == 0 || text == "null") {
		return .Null, {}, false
	}
	if .Bool in l.plain {
		if text == "true" { return .True, {}, false }
		if text == "false" { return .False, {}, false }
	}
	if (.Number in l.plain || .Integer in l.plain) && len(text) > 0 {
		if num, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); ok {
			return .Number, num, true
		}
	}
	if .String in l.plain {
		return .String, {}, false
	}
	pk, _ := infer_plain_scalar_kind(text)
	if pk == .Number {
		if num, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); ok {
			return .Number, num, true
		}
	}
	return pk, {}, false
}

@(private)
eval_scalar_leaf :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token) -> rules.Failures {
	buf: [128]u8 = ---
	text, owned, ok := token_decoded_scalar(h, t, buf[:])
	if !ok {
		if h.bin_mode == .Text || t.kind != .Number {
			h.fatal = .No_Memory
			return {}
		}
		text = ""
	}
	defer if owned {
		delete(text, h.scratch)
	}
	kind := t.kind
	plain_num: spell.Number
	has_plain_num := false
	if kind == .Plain { kind, plain_num, has_plain_num = resolve_plain_token(l, text) }
	return judge_scalar_core(h, l, kind, text, t, plain_num, has_plain_num)
}

@(private = "file")
eval_scalar_leaf_xml :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token) -> rules.Failures {
	fails := eval_scalar_leaf(h, l, t)
	if h.fatal != .None || fails == {} { return fails }
	if .Wrong_Kind in fails && h.is_xml && t.kind == .String {
		fails = eval_xml_scalar_leaf(h, l, t, fails)
	}
	return fails
}

@(private)
judge_scalar_token :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token, owner: ^Record, alt_site: []tape.Step = nil) -> bool {
	fails := eval_scalar_leaf_xml(h, l, t)
	if h.fatal != .None { return false }
	if fails == {} { return true }
	emit_leaf_failures(h, l, fails, t.lo, owner, false, alt_site)
	return false
}

@(private)
scalar_passes_leaf :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token) -> bool {
	fails := eval_scalar_leaf_xml(h, l, t)
	return h.fatal == .None && fails == {}
}

@(private)
normalize_token_number :: proc(h: ^Checker, src: []u8, format: ^tape.Format, bin_mode: Bin_Mode, t: tape.Token, raw_text: string, buf: []u8) -> (text: string, owned: bool, ok: bool) {
	if (t.spelling != 0 || bin_mode != .Text) && format != nil && format.number != nil {
		num := format.number(src, tape.Node(t))
		switch num.kind {
		case .Int:  return strconv.write_int(buf, i64(num.bits), 10), false, true
		case .Uint: return strconv.write_uint(buf, num.bits, 10), false, true
		case .Float:
			f := transmute(f64)num.bits
			if math.is_nan(f) || math.is_inf(f, 0) { return "", false, false }
			if bin_mode != .Text {
				return strconv.write_float(buf, f, 'g', -1, 64, {}), false, true
			}
		case .Wide:
			if len(raw_text) == 0 { return "", false, false }
		}
	}
	ns, nown, nst := spell.normalize_decimal_text(raw_text, buf, h.scratch)
	if nst == .Out_Of_Memory { h.fatal = .No_Memory }
	return ns, nown, nst == .Ok
}

@(private)
judge_non_finite :: proc "contextless" (l: ^rules.Leaf, is_pos_inf, is_neg_inf, want_num: bool) -> (fails: rules.Failures) {
	if !want_num { fails += {.Wrong_Kind} }
	if l.minimum.set && !is_pos_inf { fails += {.Below_Minimum} }
	if l.maximum.set && !is_neg_inf { fails += {.Above_Maximum} }
	if l.multiple_of.set { fails += {.Not_Multiple} }
	if .Has_Enum in l.flags { fails += {.Not_A_Member} }
	return fails
}

@(private)
judge_number_enum :: #force_inline proc(h: ^Checker, l: ^rules.Leaf, text: string) -> rules.Failures {
	if .Has_Enum not_in l.flags { return {} }
	oom := false
	if !rules.enum_has(l, .Number, text, h.scratch, &oom) {
		if oom { h.fatal = .No_Memory; return {} }
		return {.Not_A_Member}
	}
	return {}
}

@(private)
classify_decimal_text :: #force_inline proc(l: ^rules.Leaf, txt: string) -> (small: Maybe(i64), is_int: bool) {
	if len(txt) > 0 && !strings.contains_any(txt, ".eE") {
		is_int = true
		if num, ok := spell.number_strict(transmute([]u8)txt, 0, u64(len(txt))); ok {
			if num.kind == .Int {
				small = i64(num.bits)
			} else if num.kind == .Uint && num.bits <= u64(max(i64)) {
				small = i64(num.bits)
			}
		}
	} else {
		is_int = .Integer_Spelled not_in l.flags && spell.decimal_integral(spell.decimal_parse(txt))
	}
	return small, is_int
}

@(private)
judge_number_text :: #force_inline proc(h: ^Checker, l: ^rules.Leaf, text: string, small: Maybe(i64), is_int, want_num: bool) -> (fails: rules.Failures) {
	if !want_num && !is_int { fails += {.Wrong_Kind} }
	fails += rules.judge_number(l, text, small)
	fails += judge_number_enum(h, l, text)
	return fails
}

@(private)
scalar_passes_record :: proc(h: ^Checker, rec_idx: i32, t: tape.Token) -> bool {
	r := &h.plan.records[rec_idx]
	if .Held in r.flags {
		saved_q := h.quiet
		h.quiet = true
		ok := eval_held_scalar(h, r, t)
		h.quiet = saved_q
		return ok
	}
	if .Has_Attrs in r.fast_flags && h.xml_active {
		if !scalar_passes_record_attrs(h, r, t) { return false }
	}
	return true if r.rule_set == 0 else scalar_passes_leaf(h, &h.plan.leaves[r.rule_set - 1], t)
}

@(private = "file", cold)
judge_scalar_bytes :: #force_no_inline proc "contextless" (l: ^rules.Leaf, text: string) -> rules.Failures {
	if .Bytes not_in l.kinds { return {.Wrong_Kind} }
	return rules.judge_bytes(l, transmute([]u8)text)
}

@(private = "file")
judge_scalar_core :: proc(h: ^Checker, l: ^rules.Leaf, token_kind: tape.Kind, text: string, t: tape.Token, plain_num: spell.Number, has_plain_num: bool) -> (fails: rules.Failures) {
	if l.kinds == {} { return {.Not_Allowed} }
	kind := token_kind
	#partial switch kind {
	case .Null:
		if .Null not_in l.kinds {
			fails += {.Wrong_Kind}
		}
	case .True, .False:
		if .Bool not_in l.kinds {
			fails += {.Wrong_Kind}
		}
	case .Number:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		num_buf: [64]u8 = ---
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
			if .Has_Enum in l.flags {
				nt, nown, nok := normalize_token_number(h, h.src, h.format, h.bin_mode, t, text, num_buf[:])
				defer if nown { delete(nt, h.scratch) }
				if !nok {
					if h.fatal != .None { return fails }
					fails += {.Not_A_Member}
				} else {
					fails += judge_number_enum(h, l, nt)
				}
			}
			return fails
		}
		num_text, num_owned := text, false
		defer if num_owned {
			delete(num_text, h.scratch)
		}
		small: Maybe(i64)
		is_int, non_finite, unspellable := false, false, false
		nf_num: spell.Number
		if has_plain_num {
			switch plain_num.kind {
			case .Int:  small, is_int = i64(plain_num.bits), true
			case .Uint:
				if plain_num.bits <= u64(max(i64)) { small = i64(plain_num.bits) }
				is_int = true
			case .Float, .Wide:
				if !spell.valid_decimal_text(num_text) {
					non_finite = true
				} else {
					is_int = .Integer_Spelled not_in l.flags && spell.decimal_integral(spell.decimal_parse(num_text))
				}
			}
		} else if h.bin_mode == .Text && t.spelling != 0 && (t.spelling & ~u16(0x1F0)) == 0 {
			is_int = true
			if !(l.minimum.set || l.maximum.set || l.multiple_of.set || .Has_Enum in l.flags) { return fails }
			if ((t.spelling >> 4) & 31) <= 18 && len(num_text) > 0 {
				p := raw_data(num_text)
				neg := p[0] == '-'
				v := i64(0)
				for i := 1 if neg else 0; i < len(num_text); i += 1 {
					v = v * 10 + i64(p[i] - '0')
				}
				if neg { v = -v }
				if .Fast in l.flags {
					if l.minimum.set && (v < l.minimum.int || (v == l.minimum.int && l.minimum.exclusive)) {
						fails += {.Below_Minimum}
					}
					if l.maximum.set && (v > l.maximum.int || (v == l.maximum.int && l.maximum.exclusive)) {
						fails += {.Above_Maximum}
					}
					return fails
				}
				small = v
			}
		} else if (t.spelling != 0 || h.bin_mode != .Text) && h.format != nil && h.format.number != nil {
			num := h.format.number(h.src, tape.Node(t))
			nf_num = num
			need_text := l.minimum.set || l.maximum.set || l.multiple_of.set || .Has_Enum in l.flags
			switch num.kind {
			case .Int:
				small, is_int = i64(num.bits), true
				if need_text && .Fast not_in l.flags { num_text = strconv.write_int(num_buf[:], i64(num.bits), 10) }
			case .Uint:
				if num.bits <= u64(max(i64)) { small = i64(num.bits) }
				is_int = true
				if need_text && !(.Fast in l.flags && small != nil) {
					num_text = strconv.write_uint(num_buf[:], num.bits, 10)
				}
			case .Float, .Wide:
				if num.kind == .Float {
					f := transmute(f64)num.bits
					if math.is_nan(f) || math.is_inf(f, 0) {
						non_finite = true
						break
					}
					if h.bin_mode != .Text {
						if !want_num || need_text {
							num_text = strconv.write_float(num_buf[:], f, 'g', -1, 64, {})
							is_int = .Integer_Spelled not_in l.flags && spell.decimal_integral(spell.decimal_parse(num_text))
						}
						break
					}
				} else if len(num_text) == 0 {
					unspellable = true
					break
				}
				if nt, nown, nst := spell.normalize_decimal_text(num_text, num_buf[:], h.scratch); nst != .Ok {
					if nst == .Out_Of_Memory { h.fatal = .No_Memory; return {} }
					if num.kind == .Wide { unspellable = true } else { non_finite = true }
				} else {
					num_text, num_owned = nt, nown
					is_int = .Integer_Spelled not_in l.flags && spell.decimal_integral(spell.decimal_parse(num_text))
				}
			}
		} else {
			if spell.valid_decimal_text(num_text) {
				small, is_int = classify_decimal_text(l, num_text)
			} else {
				non_finite = true
			}
		}
		if non_finite {
			if nf_num.kind != .Float {
				if parsed, ok := spell.number_nonfinite(num_text); ok {
					nf_num = parsed
				}
			}
			fv := transmute(f64)nf_num.bits
			is_pos_inf := nf_num.kind == .Float && math.is_inf(fv, 1)
			is_neg_inf := nf_num.kind == .Float && math.is_inf(fv, -1)
			return judge_non_finite(l, is_pos_inf, is_neg_inf, want_num)
		}
		if unspellable {
			if !want_num { fails += {.Wrong_Kind} }
			if l.minimum.set || l.maximum.set || l.multiple_of.set || .Has_Enum in l.flags {
				h.fatal = .Unsupported
			}
			return fails
		}
		return judge_number_text(h, l, num_text, small, is_int, want_num)
	case .String:
		if .String not_in l.kinds {
			fails += {.Wrong_Kind}
		} else {
			sf, sok := run_judge_string(h, l, text)
			if !sok { return }
			fails += sf
		}
	case .Bytes:
		fails += judge_scalar_bytes(l, text)
	}
	if .Has_Enum in l.flags && !rules.enum_has(l, kind, text, h.scratch) {
		fails += {.Not_A_Member}
	}
	return fails
}

@(private)
key_fails_leaf :: proc(h: ^Checker, l: ^rules.Leaf, text: string) -> rules.Failures {
	if l.kinds == {} { return {.Not_Allowed} }
	fails: rules.Failures
	if .String not_in l.kinds {
		fails += {.Wrong_Kind}
	} else {
		sf, sok := run_judge_string(h, l, text)
		if !sok {
			return {}
		}
		fails += sf
	}
	if .Has_Enum in l.flags && !rules.enum_has(l, .String, text, h.scratch) {
		fails += {.Not_A_Member}
	}
	return fails
}

@(private)
string_passes_leaf :: proc(h: ^Checker, l: ^rules.Leaf, text: string, at: u64, owner: ^Record, keys_site: []tape.Step = nil) -> bool {
	fails := key_fails_leaf(h, l, text)
	if h.fatal != .None { return false }
	if fails == {} { return true }
	has_ks := len(keys_site) > 0
	emit_leaf_failures(h, l, fails, at, owner, false, keys_site, "" if has_ks else "propertyNames", has_ks)
	return false
}

@(private)
emit_leaf_failures :: proc(h: ^Checker, l: ^rules.Leaf, fails: rules.Failures, at: u64, owner: ^Record, members: bool, alt_site: []tape.Step = nil, extra_kw := "", replace_top := false) {
	for k in fails {
		kw := keyword_of_kind(k, l, members)
		exp := rules.operand_text(l, k, members, h.scratch)
		emit_or_first(h, k, at, kw, exp, owner, extra_kw, alt_site, replace_top)
		if len(exp) > 0 { delete(exp, h.scratch) }
		if h.sink == nil || h.quiet { return }
	}
}

@(private)
eval_held_scalar :: proc(h: ^Checker, owner: ^Record, t: tape.Token) -> bool {
	if h.xml_active { return eval_held_scalar_xml(h, owner, t) }
	nodes := [1]tape.Node{tape.Node(t)}
	doc := tape.Document{src = h.src, nodes = nodes[:], format = h.format, ext = h.xml_ext}
	return eval_held_node(h, &doc, 0, owner, t.lo)
}
