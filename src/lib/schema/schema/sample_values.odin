// Scalar sample generation (numbers, strings, formats), invalid sample mutation, and description comments.
package schema

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

@(private = "file")
parse_step_decimal :: proc(text: string, scratch: runtime.Allocator) -> (u128, int, bool) {
	d := rules.decimal_of(text)
	if d.head == "" || d.neg || d.wide != "" { return 0, 0, false }
	digits := strings.concatenate({d.head, d.tail}, scratch)
	if len(digits) == 0 || len(digits) > 36 { return 0, 0, false }
	m := u128(0)
	for c in transmute([]u8)digits {
		if c < '0' || c > '9' { return 0, 0, false }
		m = m * 10 + u128(c - '0')
	}
	if m == 0 { return 0, 0, false }
	e := int(clamp(d.point - i128(len(digits)), -100_000, 100_000))
	for m % 10 == 0 { m /= 10; e += 1 }
	return m, e, true
}

@(private = "file")
combine_steps :: proc "contextless" (m1: u128, e1: int, m2: u128, e2: int) -> (u128, int, bool) {
	e := min(e1, e2)
	a, b, d1, d2 := m1, m2, e1 - e, e2 - e
	if d1 > 36 || d2 > 36 { return 0, 0, false }
	for _ in 0 ..< d1 { if a > max(u128) / 10 { return 0, 0, false }; a *= 10 }
	for _ in 0 ..< d2 { if b > max(u128) / 10 { return 0, 0, false }; b *= 10 }
	gx, gy := a, b
	for gy != 0 { gx, gy = gy, gx % gy }
	q := a / gx
	if b > max(u128) / q { return 0, 0, false }
	m := q * b
	for m % 10 == 0 { m /= 10; e += 1 }
	return m, e, true
}

@(private)
draw_number :: proc(g: ^Gen, list: []^rules.Rules, whole: bool) -> (v: rules.Value, ok: bool) {
	lo_txt, hi_txt := "", ""
	low_open, high_open, has_step := false, false, false
	step_m, step_e := u128(1), 0
	for r in list {
		if r.minimum != "" {
			if !rules.valid_decimal_text(r.minimum) { return }
			if lo_txt == "" {
				lo_txt, low_open = r.minimum, r.exclusive_minimum
			} else if cmp := rules.decimal_compare(rules.decimal_of(r.minimum), rules.decimal_of(lo_txt)); cmp > 0 || (cmp == 0 && r.exclusive_minimum) {
				lo_txt, low_open = r.minimum, r.exclusive_minimum
			}
		}
		if r.maximum != "" {
			if !rules.valid_decimal_text(r.maximum) { return }
			if hi_txt == "" {
				hi_txt, high_open = r.maximum, r.exclusive_maximum
			} else if cmp := rules.decimal_compare(rules.decimal_of(r.maximum), rules.decimal_of(hi_txt)); cmp < 0 || (cmp == 0 && r.exclusive_maximum) {
				hi_txt, high_open = r.maximum, r.exclusive_maximum
			}
		}
		if r.multiple_of != "" && !finer_than_doubles(r.multiple_of) {
			sm, se := parse_step_decimal(r.multiple_of, g.scratch) or_return
			if !has_step { step_m, step_e, has_step = sm, se, true } else { step_m, step_e = combine_steps(step_m, step_e, sm, se) or_return }
		}
	}
	if lo_txt != "" && hi_txt != "" {
		cmp := rules.decimal_compare(rules.decimal_of(lo_txt), rules.decimal_of(hi_txt))
		if cmp > 0 || (cmp == 0 && (low_open || high_open)) { return }
	}
	lo, hi := math.inf_f64(-1), math.inf_f64(1)
	if lo_txt != "" {
		parsed_lo, pok := strconv.parse_f64(lo_txt)
		if !pok || math.is_nan(parsed_lo) || math.is_inf(parsed_lo, 0) { return }
		lo = parsed_lo
	}
	if hi_txt != "" {
		parsed_hi, pok := strconv.parse_f64(hi_txt)
		if !pok || math.is_nan(parsed_hi) || math.is_inf(parsed_hi, 0) { return }
		hi = parsed_hi
	}
	if math.is_inf(lo, 0) && math.is_inf(hi, 0) { lo, hi = -100, 1000 } else if math.is_inf(lo, 0) { lo = hi - 1000 } else if math.is_inf(hi, 0) { hi = lo + 1000 }
	if lo > hi { return }
	if whole {
		if !has_step { step_m, step_e, has_step = 1, 0, true } else { step_m, step_e = combine_steps(step_m, step_e, 1, 0) or_return }
	}
	if has_step { return draw_stepped(g, step_m, step_e, lo, hi, lo_txt, hi_txt, low_open, high_open) }
	x := lo + (hi - lo) * (0.1 + 0.8 * f64(below(g, 1000)) / 1000)
	val := math.round(x * 100) / 100 if hi - lo >= 1 else x
	if math.is_nan(val) || math.is_inf(val, 0) { return }
	buf: [64]u8 = ---
	s := strconv.write_float(buf[:], val, 'g', -1, 64, {})
	if !decimal_in_bounds(s, lo_txt, hi_txt, low_open, high_open) {
		s = strconv.write_float(buf[:], lo + (hi - lo) * 0.5, 'g', -1, 64, {})
		if !decimal_in_bounds(s, lo_txt, hi_txt, low_open, high_open) { return }
	}
	return rules.Number_Text{text = strings.clone(s, g.scratch)}, true
}

@(private = "file")
decimal_in_bounds :: proc "contextless" (text, lo_txt, hi_txt: string, low_open, high_open: bool) -> bool {
	if !rules.valid_decimal_text(text) { return false }
	d := rules.decimal_of(text)
	if lo_txt != "" {
		if c := rules.decimal_compare(d, rules.decimal_of(lo_txt)); c < 0 || (c == 0 && low_open) { return false }
	}
	if hi_txt != "" {
		if c := rules.decimal_compare(d, rules.decimal_of(hi_txt)); c > 0 || (c == 0 && high_open) { return false }
	}
	return true
}

@(private = "file")
finer_than_doubles :: proc "contextless" (step: string) -> bool {
	d := rules.decimal_of(step)
	return d.head == "1" && d.tail == "" && (d.wide_neg if d.wide != "" else d.point <= -339)
}

@(private = "file")
draw_stepped :: proc(g: ^Gen, mantissa: u128, exp: int, lo, hi: f64, lo_txt, hi_txt: string, low_open, high_open: bool) -> (v: rules.Value, ok: bool) {
	if mantissa == 0 || mantissa > u128(max(i128)) / 2 { return }
	unit := f64(mantissa) * math.pow(10, f64(exp))
	if unit <= 0 || math.is_nan(unit) || math.is_inf(unit, 0) { return }
	first, last := math.ceil(lo / unit), math.floor(hi / unit)
	if math.is_nan(first) || math.is_inf(first, 0) || math.is_nan(last) || math.is_inf(last, 0) { return }
	LIMIT :: 1e18
	first, last = max(first, -LIMIT), min(last, LIMIT)
	if first > last { return }
	max_k := i128(max(i128)) / i128(mantissa)
	k_first, k_last := max(i128(first), -max_k), min(i128(last), max_k)
	if k_first > k_last { return }
	format_k :: proc(k: i128, mantissa: u128, exp: int, scratch: runtime.Allocator) -> string {
		b := strings.builder_make(scratch)
		rules.write_decimal(&b, rules.decimal_of(fmt.aprintf("%de%d", k * i128(mantissa), exp, allocator = scratch)))
		return strings.to_string(b)
	}
	if lo_txt != "" {
		lo_dec := rules.decimal_of(lo_txt)
		for _ in 0 ..< 4 {
			if k_first > k_last { return }
			if c := rules.decimal_compare(rules.decimal_of(format_k(k_first, mantissa, exp, g.scratch)), lo_dec); c > 0 || (c == 0 && !low_open) { break }
			k_first += 1
		}
	}
	if hi_txt != "" {
		hi_dec := rules.decimal_of(hi_txt)
		for _ in 0 ..< 4 {
			if k_first > k_last { return }
			if c := rules.decimal_compare(rules.decimal_of(format_k(k_last, mantissa, exp, g.scratch)), hi_dec); c < 0 || (c == 0 && !high_open) { break }
			k_last -= 1
		}
	}
	if k_first > k_last { return }
	cand := format_k(k_first + i128(below(g, int(min(k_last - k_first, 1_000_000)) + 1)), mantissa, exp, g.scratch)
	if !decimal_in_bounds(cand, lo_txt, hi_txt, low_open, high_open) { return }
	return rules.Number_Text{text = cand}, true
}

@(private = "file")
sample_pattern_regex :: proc(g: ^Gen, pattern: string) -> ^regex.Regex {
	if !g.re_init {
		mem.dynamic_arena_init(&g.re_arena, g.backing, g.backing)
		re_a := mem.dynamic_arena_allocator(&g.re_arena)
		g.patterns = make(rules.Programs, 8, re_a)
		sc, serr := regex.scratch_make(g.backing)
		if serr.kind != .None {
			mem.dynamic_arena_destroy(&g.re_arena)
			return nil
		}
		g.re_scratch = sc
		g.re_init = true
	}
	re, rerr := rules.program_of(&g.patterns, pattern, mem.dynamic_arena_allocator(&g.re_arena), g.backing, automaton = false)
	if rerr.kind != .None { return nil }
	return re
}

@(private)
draw_string :: proc(g: ^Gen, list: []^rules.Rules) -> (v: rules.Value, ok: bool) {
	lo, hi, pattern, format := u64(0), max(u64), "", ""
	for r in list {
		lo, hi = max(lo, r.min_length), min(hi, r.max_length.? or_else max(u64))
		if pattern == "" { pattern = r.pattern }
		if format == "" { format = r.format }
	}
	if lo > hi || lo > u64(max(g.room, 0)) { return }
	re := sample_pattern_regex(g, pattern) if pattern != "" else nil
	max_tries := 16 if pattern != "" else 1
	for tries in 0 ..< max_tries {
		s := ""
		if pattern != "" {
			sampled, rerr := regex.sample(pattern, &g.state, g.extra + tries, int(lo), g.scratch, g.backing)
			if rerr.kind != .None { return }
			s = sampled
			if re != nil {
				hit, serr := regex.search(re, s, 0, nil, &g.re_scratch, rules.REGEX_STEP_LIMIT)
				if serr.kind != .None || !hit { continue }
			}
		} else {
			if format != "" { s = format_text(g, format) }
			if s == "" { s = rand_letters(g, max(int(lo), 1 if hi > 0 else 0) + below(g, 1 + int(min(hi - lo, u64(4 + g.extra))))) }
		}
		if n := u64(kernel.count_chars(transmute([]u8)s)); n >= lo && n <= hi && spend(g, int(n)) { return s, true }
		if pattern == "" { return }
	}
	return
}

@(private = "file")
rand_letters :: proc(g: ^Gen, n: int) -> string {
	b := make([]u8, n, g.scratch)
	for &c in b { c = u8('a' + below(g, 26)) }
	return string(b)
}

@(private)
format_text :: proc(g: ^Gen, name: string) -> string {
	switch name {
	case "date-time":             return fmt.aprintf("20%02d-%02d-%02dT%02d:%02d:%02dZ", below(g, 100), 1 + below(g, 12), 1 + below(g, 28), below(g, 24), below(g, 60), below(g, 60), allocator = g.scratch)
	case "date":                  return fmt.aprintf("20%02d-%02d-%02d", below(g, 100), 1 + below(g, 12), 1 + below(g, 28), allocator = g.scratch)
	case "time":                  return fmt.aprintf("%02d:%02d:%02dZ", below(g, 24), below(g, 60), below(g, 60), allocator = g.scratch)
	case "email", "idn-email":    return fmt.aprintf("%s@%s.com", rand_letters(g, 5), rand_letters(g, 5), allocator = g.scratch)
	case "hostname", "idn-hostname": return fmt.aprintf("%s.example.com", rand_letters(g, 5), allocator = g.scratch)
	case "ipv4":                  return fmt.aprintf("%d.%d.%d.%d", below(g, 256), below(g, 256), below(g, 256), below(g, 256), allocator = g.scratch)
	case "ipv6":                  return fmt.aprintf("2001:db8::%x:%x", below(g, 65536), below(g, 65536), allocator = g.scratch)
	case "uri", "iri":            return fmt.aprintf("https://%s.example.com/%s", rand_letters(g, 5), rand_letters(g, 4), allocator = g.scratch)
	case "uuid":                  return fmt.aprintf("%08x-%04x-4%03x-8%03x-%012x", rng_next(&g.state) & 0xffffffff, rng_next(&g.state) & 0xffff, rng_next(&g.state) & 0xfff, rng_next(&g.state) & 0xfff, rng_next(&g.state) & 0xffffffffffff, allocator = g.scratch)
	case "json-pointer":          return fmt.aprintf("/%s/%d", rand_letters(g, 4), below(g, 10), allocator = g.scratch)
	case "relative-json-pointer": return fmt.aprintf("%d/%s", below(g, 10), rand_letters(g, 4), allocator = g.scratch)
	case "duration":              return fmt.aprintf("P%dDT%dH", below(g, 30), below(g, 24), allocator = g.scratch)
	case "uri-reference", "iri-reference": return fmt.aprintf("/%s/%s", rand_letters(g, 4), rand_letters(g, 4), allocator = g.scratch)
	case "uri-template":          return strings.concatenate({"https://example.com/", rand_letters(g, 4), "/{", rand_letters(g, 3), "}"}, g.scratch)
	case "regex":                 return fmt.aprintf("^%s[0-9]+$", rand_letters(g, 3), allocator = g.scratch)
	}
	return ""
}

@(private)
break_value :: proc(g: ^Gen, plan: ^check.Plan, root: rules.Value) -> bool {
	v, cerr := rules.clone_value(root, g.scratch, g.scratch, copy_strings = false)
	if cerr != nil { return false }

	try_mutate_target :: proc(g: ^Gen, plan: ^check.Plan, root_v: ^rules.Value, at: ^rules.Value, defer_null: bool) -> bool {
		// Prefer domain-specific structural mutations before generic type replacements, and try `null` last
		// so `--invalid` produces realistic violations rather than trivially emitting bare `null`.
		structural := make([dynamic]rules.Value, g.scratch)
		#partial switch x in at^ {
		case []rules.Value:
			if len(x) > 0 {
				append(&structural, x[:len(x) - 1])
				if dup, err := make([]rules.Value, len(x) + 1, g.scratch); err == nil {
					copy(dup, x); dup[len(x)] = x[0]
					append(&structural, dup)
				}
			}
			if ext, err := make([]rules.Value, len(x) + 1, g.scratch); err == nil {
				copy(ext, x); ext[len(x)] = rules.Null{}
				append(&structural, ext)
			}
		case []rules.Member_Value:
			for _, i in x {
				if wo, err := make([]rules.Member_Value, len(x) - 1, g.scratch); err == nil {
					copy(wo[:i], x[:i]); copy(wo[i:], x[i + 1:])
					append(&structural, wo)
				}
			}
			if ext, err := make([]rules.Member_Value, len(x) + 1, g.scratch); err == nil {
				copy(ext, x); ext[len(x)] = {key = "stray", value = rules.Null{}}
				append(&structural, ext)
			}
		case string:
			append(&structural, strings.concatenate({x, x, "x"}, g.scratch))
		}
		for len(structural) > 0 {
			idx := below(g, len(structural))
			old := at^
			at^ = structural[idx]
			unordered_remove(&structural, idx)
			if eval_sample(g, plan, root_v^, true) { return true }
			at^ = old
		}

		generic := make([dynamic]rules.Value, g.scratch)
		append(&generic, bool(true), rules.Number_Text{"-1e30"}, rules.Number_Text{"0.5"}, rules.Number_Text{"1e30"},
			string(""), strings.repeat("x", 300, g.scratch), rules.Value(([]rules.Value)(nil)), rules.Value(([]rules.Member_Value)(nil)))
		if !defer_null {
			append(&generic, rules.Null{})
		}
		for len(generic) > 0 {
			idx := below(g, len(generic))
			old := at^
			at^ = generic[idx]
			unordered_remove(&generic, idx)
			if eval_sample(g, plan, root_v^, true) { return true }
			at^ = old
		}
		if defer_null {
			old := at^
			at^ = rules.Null{}
			if eval_sample(g, plan, root_v^, true) { return true }
			at^ = old
		}
		return false
	}

	// First try mutating a descendant leaf/child when the root is a non-empty container, so `--invalid`
	// preserves the outer shape and breaks a concrete field or element instead of replacing the whole doc.
	at := &v
	descended := false
	for {
		#partial switch &x in at^ {
		case []rules.Value:
			if len(x) > 0 && (!descended || below(g, 3) != 0) {
				at = &x[below(g, len(x))]
				descended = true
				continue
			}
		case []rules.Member_Value:
			if len(x) > 0 && (!descended || below(g, 3) != 0) {
				at = &x[below(g, len(x))].value
				descended = true
				continue
			}
		}
		break
	}
	if descended && try_mutate_target(g, plan, &v, at, defer_null = false) {
		return true
	}
	return try_mutate_target(g, plan, &v, &v, defer_null = true)
}

@(private = "file")
node_description :: proc(d: ^rules.Description, at: rules.Node_Index, hops := 0) -> string {
	if at == rules.NONE || int(at) >= len(d.nodes) || hops > 16 { return "" }
	n := &d.nodes[at]
	if n.description != "" { return n.description }
	if r, ok := n.ref.?; ok {
		if s := node_description(d, r, hops + 1); s != "" { return s }
	}
	for a in n.all_of {
		if s := node_description(d, a, hops + 1); s != "" { return s }
	}
	return ""
}

// Finds the child schema node for an object member (`idx < 0`, matching `key`) or array element (`idx >= 0`),
// following `$ref` and `allOf` up to 16 hops.
@(private = "file")
child_schema :: proc(d: ^rules.Description, at: rules.Node_Index, key: string, idx: int, hops := 0) -> rules.Node_Index {
	if at == rules.NONE || int(at) >= len(d.nodes) || hops > 16 { return rules.NONE }
	n := &d.nodes[at]
	if idx < 0 {
		if n.object >= 0 {
			o := &d.objects[n.object]
			for m in o.members {
				if m.name == key && !m.only_required && m.node != rules.NONE { return m.node }
			}
			if o.additional != rules.NONE { return o.additional }
		}
	} else if n.array >= 0 {
		a := &d.arrays[n.array]
		if idx < len(a.prefix) && a.prefix[idx] != rules.NONE { return a.prefix[idx] }
		if a.items != rules.NONE { return a.items }
	}
	if r, ok := n.ref.?; ok {
		if m := child_schema(d, r, key, idx, hops + 1); m != rules.NONE { return m }
	}
	for a in n.all_of {
		if m := child_schema(d, a, key, idx, hops + 1); m != rules.NONE { return m }
	}
	return rules.NONE
}

@(private = "file")
emit_comment_lines :: proc(tt: ^write.Token_Tape, desc: string, scratch: runtime.Allocator) -> bool {
	rest := desc
	for line in strings.split_lines_iterator(&rest) {
		text := strings.concatenate({" ", line}, scratch) if len(line) > 0 else ""
		if write.token_tape_fact(tt, .Comment, text) != nil { return false }
	}
	return true
}

@(private = "file")
push_xml_attr :: proc(tt: ^write.Token_Tape, name, value: string) -> bool {
	lo := u64(len(tt.texts))
	for part in ([4]string{name, `="`, value, `"`}) {
		if _, err := append(&tt.texts, part); err != nil { return false }
	}
	f, ok := tape.attribute_fact(tape.Node_Index(len(tt.nodes)), lo, u32(len(name)), u64(len(tt.texts)))
	if !ok { return false }
	if _, err := append(&tt.facts, f); err != nil { return false }
	tt.present += {.Attribute}
	return true
}

@(private = "file")
value_to_attr_text :: proc(v: rules.Value, scratch: runtime.Allocator) -> (string, bool) {
	buf: [64]u8 = ---
	#partial switch x in v {
	case nil, rules.Null: return "", true
	case bool:            return "true" if x else "false", true
	case string:          return x, true
	case i64:
		cp, err := strings.clone(strconv.write_int(buf[:], x, 10), scratch)
		return cp, err == nil
	case u64:
		cp, err := strings.clone(strconv.write_uint(buf[:], x, 10), scratch)
		return cp, err == nil
	case f64:
		if math.is_nan(x) || math.is_inf(x, 0) { return "", false }
		cp, err := strings.clone(strconv.write_float(buf[:], x, 'g', -1, 64, {}), scratch)
		return cp, err == nil
	case rules.Number_Text:
		return x.text[1:] if len(x.text) > 0 && x.text[0] == '+' else x.text, true
	}
	return "", false
}

@(private = "file")
find_node_attributes :: proc(d: ^rules.Description, at: rules.Node_Index, hops := 0) -> (i32, bool) {
	if at == rules.NONE || int(at) >= len(d.nodes) || hops > 16 { return -1, false }
	n := &d.nodes[at]
	if aidx, ok := rules.node_attributes(n); ok { return aidx, true }
	if r, ok := n.ref.?; ok {
		if aidx, found := find_node_attributes(d, r, hops + 1); found { return aidx, true }
	}
	for a in n.all_of {
		if aidx, found := find_node_attributes(d, a, hops + 1); found { return aidx, true }
	}
	return -1, false
}

@(private = "file")
emit_node_xml_attrs :: proc(g: ^Gen, snode: rules.Node_Index, tt: ^write.Token_Tape, target_ns: string, emit_xmlns: bool) -> bool {
	if emit_xmlns && target_ns != "" {
		if !push_xml_attr(tt, "xmlns", target_ns) { return false }
	}
	aidx, has := find_node_attributes(g.d, snode)
	if !has { return true }
	ao := &g.d.objects[aidx]
	for m in ao.members {
		if !m.required { continue }
		av, aok := draw_value(g, {{node = m.node}}, 1)
		if !aok { return false }
		txt, tok := value_to_attr_text(av, g.scratch)
		if !tok { return false }
		if !push_xml_attr(tt, m.name, txt) { return false }
	}
	return true
}

@(private = "file")
emit_xml_value :: proc(g: ^Gen, v: rules.Value, snode: rules.Node_Index, tt: ^write.Token_Tape, target_ns: string, root_wrapped: bool, depth: int) -> bool {
	if depth == 0 && !root_wrapped {
		if !emit_node_xml_attrs(g, snode, tt, target_ns, target_ns != "") { return false }
	}
	buf: [64]u8 = ---
	#partial switch x in v {
	case nil, rules.Null:
		return write.token_tape_take(tt, .Null, "") == nil
	case bool:
		return write.token_tape_take(tt, .True if x else .False, "") == nil
	case string:
		return write.token_tape_take(tt, .String, x) == nil
	case i64:
		return write.token_tape_take(tt, .Number, strconv.write_int(buf[:], x, 10)) == nil
	case u64:
		return write.token_tape_take(tt, .Number, strconv.write_uint(buf[:], x, 10)) == nil
	case f64:
		if math.is_nan(x) || math.is_inf(x, 0) { return false }
		return write.token_tape_take(tt, .Number, strconv.write_float(buf[:], x, 'g', -1, 64, {})) == nil
	case rules.Number_Text:
		s := x.text[1:] if len(x.text) > 0 && x.text[0] == '+' else x.text
		return tape.is_json_number(transmute([]u8)s) && write.token_tape_take(tt, .Number, s) == nil
	case []rules.Value:
		if write.token_tape_take(tt, .Array, "") != nil { return false }
		for el, idx in x {
			es := child_schema(g.d, snode, "", idx)
			if !emit_xml_value(g, el, es, tt, "", false, depth + 1) { return false }
		}
		return write.token_tape_take(tt, .Close, "") == nil
	case []rules.Member_Value:
		if write.token_tape_take(tt, .Object, "") != nil { return false }
		for mv in x {
			ms := child_schema(g.d, snode, mv.key, -1)
			if write.token_tape_take(tt, .Key, mv.key) != nil { return false }
			if arr, is_arr := mv.value.([]rules.Value); is_arr {
				if write.token_tape_take(tt, .Array, "") != nil { return false }
				for el, idx in arr {
					es := child_schema(g.d, ms, "", idx)
					if !emit_node_xml_attrs(g, es, tt, target_ns, root_wrapped && depth == 0) { return false }
					if !emit_xml_value(g, el, es, tt, "", false, depth + 2) { return false }
				}
				if write.token_tape_take(tt, .Close, "") != nil { return false }
			} else {
				if !emit_node_xml_attrs(g, ms, tt, target_ns, root_wrapped && depth == 0) { return false }
				if !emit_xml_value(g, mv.value, ms, tt, "", false, depth + 1) { return false }
			}
		}
		return write.token_tape_take(tt, .Close, "") == nil
	}
	return false
}

// Emits `v` onto `tt` with schema-guided XML `xmlns` and required `.Attribute` facts attached.
@(private)
value_to_xml_tape :: proc(g: ^Gen, v: rules.Value, tt: ^write.Token_Tape, a: runtime.Allocator) -> (tape.Document, bool) {
	if write.token_tape_start(tt, false, 0, a) != nil { return {}, false }
	target_ns := ""
	if xext, is_xml := g.d.ext.(rules.Xml_Schema_Ext); is_xml {
		target_ns = xext.target_namespace
	}
	root_n := &g.d.nodes[g.d.root]
	root_wrapped := root_n.attributes == 0 && root_n.object >= 0 && len(g.d.objects[root_n.object].members) == 1
	if !emit_xml_value(g, v, g.d.root, tt, target_ns, root_wrapped, 0) {
		write.token_tape_drop(tt)
		return {}, false
	}
	doc, err := write.token_tape_document(tt)
	if err != nil {
		write.token_tape_drop(tt)
		return {}, false
	}
	doc.format = &XML_SAMPLE_FORMAT
	return doc, true
}

@(private = "file")
copy_node_attr_facts :: proc(doc: ^tape.Document, at: tape.Node_Index, tt: ^write.Token_Tape) -> bool {
	if .Attribute not_in doc.present { return true }
	for f in tape.facts_of(doc, at) {
		if f.kind != .Attribute { continue }
		kt, vt := tape.attribute(doc, f)
		kn := string(tape.span_bytes(doc, kt.lo, kt.n))
		vn := string(tape.span_bytes(doc, vt.lo, vt.n))
		if !push_xml_attr(tt, kn, vn) { return false }
	}
	return true
}

@(private = "file")
emit_commented_node :: proc(d: ^rules.Description, doc: ^tape.Document, at: tape.Node_Index, snode: rules.Node_Index, tt: ^write.Token_Tape, is_member_val: bool, scratch: runtime.Allocator) -> bool {
	if !is_member_val {
		if desc := node_description(d, snode); desc != "" {
			if !emit_comment_lines(tt, desc, scratch) { return false }
		}
	}
	if !copy_node_attr_facts(doc, at, tt) { return false }
	t := doc.nodes[at]
	#partial switch t.kind {
	case .Object:
		if write.token_tape_take(tt, .Object, "") != nil { return false }
		end := at + tape.Node_Index(t.n)
		for k := at + 1; k < end; {
			kt := doc.nodes[k]
			kstr := string(doc.src[kt.lo:][:kt.n])
			v := k + 1
			ms := child_schema(d, snode, kstr, -1)
			fact_lo := len(tt.facts)
			if desc := node_description(d, ms); desc != "" {
				if !emit_comment_lines(tt, desc, scratch) { return false }
			}
			if write.token_tape_take(tt, .Key, kstr) != nil { return false }
			val_node := tape.Node_Index(len(tt.nodes))
			for fi in fact_lo ..< len(tt.facts) {
				tt.facts[fi].node = val_node
			}
			if !emit_commented_node(d, doc, v, ms, tt, true, scratch) { return false }
			vt := doc.nodes[v]
			k = v + (tape.Node_Index(vt.n) if vt.kind >= .Array else 1)
		}
		return write.token_tape_take(tt, .Close, "") == nil
	case .Array:
		if write.token_tape_take(tt, .Array, "") != nil { return false }
		end := at + tape.Node_Index(t.n)
		idx := 0
		for e := at + 1; e < end; {
			if !emit_commented_node(d, doc, e, child_schema(d, snode, "", idx), tt, false, scratch) { return false }
			et := doc.nodes[e]
			e += tape.Node_Index(et.n) if et.kind >= .Array else 1
			idx += 1
		}
		return write.token_tape_take(tt, .Close, "") == nil
	case:
		return write.tokens_of(doc, at, tt, write.token_tape_take, scratch) == nil
	}
}

// Re-emits `g.doc` onto `g.eval_a` with schema description comments attached. `g.doc` borrows `tt`'s buffers, which
// live in `g.eval` and are released on the next arena reset.
@(private)
attach_comments :: proc(g: ^Gen) {
	has_desc := false
	for n in g.d.nodes {
		if n.description != "" { has_desc = true; break }
	}
	if !has_desc { return }
	tt: write.Token_Tape = ---
	if write.token_tape_start(&tt, false, 0, g.eval_a) != nil { return }
	if !emit_commented_node(g.d, &g.doc, tape.ROOT, g.d.root, &tt, false, g.scratch) {
		write.token_tape_drop(&tt)
		return
	}
	orig_fmt := g.doc.format
	if doc, err := write.token_tape_document(&tt); err == nil {
		if orig_fmt == &XML_SAMPLE_FORMAT { doc.format = orig_fmt }
		g.doc = doc
	} else {
		write.token_tape_drop(&tt)
	}
}
