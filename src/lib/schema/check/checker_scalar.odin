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
token_decoded_scalar :: proc(h: ^Checker, t: tape.Token, buf: []u8) -> (text: string, owned: bool, ok: bool) {
	if t.kind == .Null || t.kind == .True || t.kind == .False { return "", false, true }
	if t.spelling & tape.SPELLING_DECODE == 0 && !(t.kind == .Number && h.is_binary) {
		return string(h.src[t.lo:][:t.n]), false, true
	}
	doc := tape.Document{src = h.src, format = h.format, ext = h.xml_ext}
	if tape.text_room(&doc, t) <= len(buf) {
		if s, tok := tape.node_text(&doc, t, buf); tok { return s, false, true }
	}
	return doc_token_text(&doc, t, h.scratch)
}

@(private)
token_key_text :: proc(h: ^Checker, t: tape.Token) -> (text: string, owned: bool, ok: bool) {
	if t.spelling & tape.SPELLING_DECODE == 0 && !(t.kind == .Number && h.is_binary) {
		return string(h.src[t.lo:][:t.n]), false, true
	}
	doc := tape.Document{src = h.src, format = h.format, ext = h.xml_ext}
	return doc_token_text(&doc, t, h.scratch)
}

@(private = "file")
resolve_plain_token :: proc(h: ^Checker, l: ^rules.Leaf, text: string) -> (kind: tape.Kind, num_val: spell.Number, has_num: bool) {
	for pass in 0 ..< 2 {
		all := pass == 1
		if (all || .Null in l.plain) && (len(text) == 0 || text == "null") {
			return .Null, {}, false
		}
		if all || .Bool in l.plain {
			if text == "true" { return .True, {}, false }
			if text == "false" { return .False, {}, false }
		}
		if (all || .Number in l.plain || .Integer in l.plain) && len(text) > 0 {
			if num, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); ok {
				return .Number, num, true
			}
		}
		if all || .String in l.plain {
			return .String, {}, false
		}
	}
	return .String, {}, false
}

@(private)
eval_scalar_leaf :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token) -> rules.Failures {
	buf: [128]u8 = ---
	text, owned, ok := token_decoded_scalar(h, t, buf[:])
	if !ok {
		if t.kind != .Number {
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
	if kind == .Plain { kind, plain_num, has_plain_num = resolve_plain_token(h, l, text) }
	return judge_scalar_core(h, l, kind, text, t, plain_num, has_plain_num)
}

@(private)
judge_scalar_token :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token, owner: ^Record, alt_site: []tape.Step = nil) -> bool {
	fails := eval_scalar_leaf(h, l, t)
	if h.fatal != .None { return false }
	if fails == {} { return true }
	if .Wrong_Kind in fails && h.is_xml && t.kind == .String {
		fails = eval_xml_scalar_leaf(h, l, t, fails)
		if h.fatal != .None { return false }
		if fails == {} { return true }
	}
	emit_leaf_failures(h, l, fails, t.lo, owner, false, alt_site)
	return false
}

@(private)
scalar_passes_leaf :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token) -> bool {
	fails := eval_scalar_leaf(h, l, t)
	if fails == {} { return h.fatal == .None }
	if .Wrong_Kind in fails && h.is_xml && t.kind == .String {
		fails = eval_xml_scalar_leaf(h, l, t, fails)
		return h.fatal == .None && fails == {}
	}
	return false
}

@(private)
normalize_token_number :: proc(h: ^Checker, t: tape.Token, raw_text: string, buf: []u8) -> (text: string, owned: bool, ok: bool) {
	if (t.spelling != 0 || h.is_binary) && h.format != nil && h.format.number != nil {
		num := h.format.number(h.src, tape.Node(t))
		switch num.kind {
		case .Int:  return strconv.write_int(buf, i64(num.bits), 10), false, true
		case .Uint: return strconv.write_uint(buf, num.bits, 10), false, true
		case .Float:
			f := transmute(f64)num.bits
			if math.is_nan(f) || math.is_inf(f, 0) { return "", false, false }
			if h.is_binary {
				return strconv.write_float(buf, f, 'g', -1, 64, {}), false, true
			}
		case .Wide:
			if len(raw_text) == 0 { return "", false, false }
		}
	}
	ns, nown, nst := rules.normalize_decimal_text(raw_text, buf, h.scratch)
	if nst == .Out_Of_Memory { h.fatal = .No_Memory }
	return ns, nown, nst == .Ok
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
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
		} else {
			num_buf: [64]u8 = ---
			num_text, num_owned := text, false
			defer if num_owned {
				delete(num_text, h.scratch)
			}
			small: Maybe(i64)
			is_int, non_finite, unspellable := false, false, false
			if has_plain_num {
				switch plain_num.kind {
				case .Int:  small, is_int = i64(plain_num.bits), true
				case .Uint:
					if plain_num.bits <= u64(max(i64)) { small = i64(plain_num.bits) }
					is_int = true
				case .Float, .Wide:
					if !rules.valid_decimal_text(num_text) {
						non_finite = true
					} else {
						is_int = .Integer_Spelled not_in l.flags && rules.integral(rules.decimal_of(num_text))
					}
				}
			} else if !h.is_binary && t.spelling != 0 && (t.spelling & ~u16(0x1F0)) == 0 {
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
			} else if (t.spelling != 0 || h.is_binary) && h.format != nil && h.format.number != nil {
				num := h.format.number(h.src, tape.Node(t))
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
				case .Float:
					f := transmute(f64)num.bits
					if math.is_nan(f) || math.is_inf(f, 0) {
						non_finite = true
					} else if h.is_binary {
						if !want_num || need_text {
							num_text = strconv.write_float(num_buf[:], f, 'g', -1, 64, {})
							is_int = .Integer_Spelled not_in l.flags && rules.integral(rules.decimal_of(num_text))
						}
					} else if nt, nown, nst := rules.normalize_decimal_text(num_text, num_buf[:], h.scratch); nst != .Ok {
						if nst == .Out_Of_Memory { h.fatal = .No_Memory; return {} }
						non_finite = true
					} else {
						num_text, num_owned = nt, nown
						is_int = .Integer_Spelled not_in l.flags && rules.integral(rules.decimal_of(num_text))
					}
				case .Wide:
					if len(num_text) == 0 {
						unspellable = true
					} else if nt, nown, nst := rules.normalize_decimal_text(num_text, num_buf[:], h.scratch); nst != .Ok {
						if nst == .Out_Of_Memory { h.fatal = .No_Memory; return {} }
						unspellable = true
					} else {
						num_text, num_owned = nt, nown
						is_int = .Integer_Spelled not_in l.flags && rules.integral(rules.decimal_of(num_text))
					}
				}
			} else {
				if len(num_text) > 0 && !strings.contains_any(num_text, ".eE") && rules.valid_decimal_text(num_text) {
					is_int = true
					if num, ok := spell.number_strict(transmute([]u8)num_text, 0, u64(len(num_text))); ok {
						if num.kind == .Int {
							small = i64(num.bits)
						} else if num.kind == .Uint && num.bits <= u64(max(i64)) {
							small = i64(num.bits)
						}
					}
				} else if rules.valid_decimal_text(num_text) {
					is_int = .Integer_Spelled not_in l.flags && rules.integral(rules.decimal_of(num_text))
				} else {
					non_finite = true
				}
			}
			if non_finite {
				if !want_num { fails += {.Wrong_Kind} }
				num := h.format.number(h.src, tape.Node(t)) if h.format != nil && h.format.number != nil else spell.Number{}
				fv := transmute(f64)num.bits
				if l.minimum.set && !(num.kind == .Float && math.is_inf(fv, 1)) { fails += {.Below_Minimum} }
				if l.maximum.set && !(num.kind == .Float && math.is_inf(fv, -1)) { fails += {.Above_Maximum} }
				if l.multiple_of.set { fails += {.Not_Multiple} }
				if .Has_Enum in l.flags { fails += {.Not_A_Member} }
				return fails
			}
			if unspellable {
				if !want_num { fails += {.Wrong_Kind} }
				if l.minimum.set || l.maximum.set || l.multiple_of.set || .Has_Enum in l.flags {
					h.fatal = .Unsupported
				}
				return fails
			}
			if !want_num && !is_int {
				fails += {.Wrong_Kind}
			}
			fails += rules.judge_number(l, num_text, small)
			if .Has_Enum in l.flags {
				if !rules.enum_has(l, kind, num_text, h.scratch) {
					fails += {.Not_A_Member}
				}
				return fails
			}
		}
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
