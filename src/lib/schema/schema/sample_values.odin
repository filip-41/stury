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
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

@(private = "file")
parse_step_decimal :: proc "contextless" (text: string) -> (u128, int, bool) {
	d := spell.decimal_parse(text)
	if d.head == "" || d.neg || d.wide != "" { return 0, 0, false }
	n := len(d.head) + len(d.tail)
	if n == 0 || n > 36 { return 0, 0, false }
	m := u128(0)
	for s in ([2]string{d.head, d.tail}) {
		for c in transmute([]u8)s {
			if c < '0' || c > '9' { return 0, 0, false }
			m = m * 10 + u128(c - '0')
		}
	}
	if m == 0 { return 0, 0, false }
	raw_e := d.point - i128(n)
	if raw_e < -100_000 || raw_e > 100_000 { return 0, 0, false }
	e := int(raw_e)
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
			if !spell.valid_decimal_text(r.minimum) { return }
			if lo_txt == "" || rules.tighter(r.minimum, lo_txt, r.exclusive_minimum, low_open, true) > 0 {
				lo_txt, low_open = r.minimum, r.exclusive_minimum
			}
		}
		if r.maximum != "" {
			if !spell.valid_decimal_text(r.maximum) { return }
			if hi_txt == "" || rules.tighter(r.maximum, hi_txt, r.exclusive_maximum, high_open, false) > 0 {
				hi_txt, high_open = r.maximum, r.exclusive_maximum
			}
		}
		if r.multiple_of != "" && !finer_than_doubles(r.multiple_of) {
			sm, se := parse_step_decimal(r.multiple_of) or_return
			if !has_step { step_m, step_e, has_step = sm, se, true } else { step_m, step_e = combine_steps(step_m, step_e, sm, se) or_return }
		}
	}
	if lo_txt != "" && hi_txt != "" {
		cmp := spell.decimal_compare(spell.decimal_parse(lo_txt), spell.decimal_parse(hi_txt))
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
	if math.is_inf(lo, 0) && math.is_inf(hi, 0) {
		lo, hi = -100, 1000
	} else if math.is_inf(lo, 0) {
		span := max(1000.0, abs(hi) * 0.1)
		cand := hi - span
		lo = math.nextafter(hi, math.inf_f64(-1)) if math.is_inf(cand, 0) || cand == hi else cand
	} else if math.is_inf(hi, 0) {
		span := max(1000.0, abs(lo) * 0.1)
		cand := lo + span
		hi = math.nextafter(lo, math.inf_f64(1)) if math.is_inf(cand, 0) || cand == lo else cand
	}
	if lo > hi { return }
	if whole {
		if !has_step { step_m, step_e, has_step = 1, 0, true } else { step_m, step_e = combine_steps(step_m, step_e, 1, 0) or_return }
	}
	if has_step {
		sv, sok, skip_step := draw_stepped(g, step_m, step_e, lo, hi, lo_txt, hi_txt, low_open, high_open)
		if !skip_step { return sv, sok }
	}
	t := 0.1 + 0.8 * f64(below(g, 1000)) / 1000
	span := hi - lo
	x := lo * (1 - t) + hi * t if math.is_inf(span, 0) else lo + span * t
	val := math.round(x * 100) / 100 if span >= 1 && abs(x) < 1e305 else x
	if math.is_nan(val) || math.is_inf(val, 0) { return }
	buf: [64]u8 = ---
	s := strconv.write_float(buf[:], val, 'g', -1, 64, {})
	if !decimal_in_bounds(s, lo_txt, hi_txt, low_open, high_open) {
		mid := lo * 0.5 + hi * 0.5 if math.is_inf(span, 0) else lo + span * 0.5
		s = strconv.write_float(buf[:], mid, 'g', -1, 64, {})
		if !decimal_in_bounds(s, lo_txt, hi_txt, low_open, high_open) { return }
	}
	return rules.Number_Text{text = strings.clone(s, g.scratch)}, true
}

@(private = "file")
decimal_in_bounds :: proc "contextless" (text, lo_txt, hi_txt: string, low_open, high_open: bool) -> bool {
	if !spell.valid_decimal_text(text) { return false }
	d := spell.decimal_parse(text)
	if lo_txt != "" {
		if c := spell.decimal_compare(d, spell.decimal_parse(lo_txt)); c < 0 || (c == 0 && low_open) { return false }
	}
	if hi_txt != "" {
		if c := spell.decimal_compare(d, spell.decimal_parse(hi_txt)); c > 0 || (c == 0 && high_open) { return false }
	}
	return true
}

@(private = "file")
finer_than_doubles :: proc "contextless" (step: string) -> bool {
	d := spell.decimal_parse(step)
	return d.head == "1" && d.tail == "" && (d.wide_neg if d.wide != "" else d.point <= -306)
}

@(private = "file")
format_k_buf :: proc(k: i128, mantissa: u128, exp: int, buf: []u8) -> string {
	s := strconv.write_bits_128(buf[:41], u128(k * i128(mantissa)), 10, true, 128, strconv.digits, {})
	if exp == 0 { return s }
	n := len(s)
	// `write_bits_128` may write from the end of `buf[:41]`; copy left if needed before appending `e<exp>`.
	if n > 0 && &buf[0] != raw_data(s) {
		copy(buf[:n], s)
	}
	buf[n] = 'e'
	n += 1
	es := strconv.write_int(buf[n:], i64(exp), 10)
	if len(es) > 0 && &buf[n] != raw_data(es) {
		copy(buf[n:], es)
	}
	return string(buf[:n + len(es)])
}

@(private = "file")
draw_stepped :: proc(g: ^Gen, mantissa: u128, exp: int, lo, hi: f64, lo_txt, hi_txt: string, low_open, high_open: bool) -> (v: rules.Value, ok: bool, skip_step: bool) {
	if mantissa == 0 || mantissa > u128(max(i128)) / 2 { return }
	unit := f64(mantissa) * math.pow(10, f64(exp))
	if unit <= 0 || math.is_nan(unit) || math.is_inf(unit, 0) {
		return nil, false, mantissa == 1 && exp < -300
	}
	first, last := math.ceil(lo / unit), math.floor(hi / unit)
	if math.is_nan(first) || math.is_inf(first, 0) || math.is_nan(last) || math.is_inf(last, 0) {
		return nil, false, mantissa == 1 && exp < -300
	}
	if first > last { return }
	max_k := i128(max(i128)) / i128(mantissa)
	max_k_f := f64(max_k) * (1.0 - 1e-12)
	k_first := -max_k if first <= -max_k_f else (max_k if first >= max_k_f else i128(first))
	k_last := -max_k if last <= -max_k_f else (max_k if last >= max_k_f else i128(last))
	if k_first > k_last { return }
	buf: [64]u8 = ---
	cmp_k :: proc(k: i128, m: u128, e: int, target: spell.Decimal, b: []u8) -> int {
		return spell.decimal_compare(spell.decimal_parse(format_k_buf(k, m, e, b)), target)
	}
	if lo_txt != "" {
		lo_dec := spell.decimal_parse(lo_txt)
		ok_lo := cmp_k(k_first, mantissa, exp, lo_dec, buf[:])
		if !(ok_lo > 0 || (ok_lo == 0 && !low_open)) {
			step := i128(1)
			bad_k := k_first
			found_hi := false
			for _ in 0 ..< 64 {
				probe := k_last if step >= k_last - k_first else k_first + step
				pc := cmp_k(probe, mantissa, exp, lo_dec, buf[:])
				if pc > 0 || (pc == 0 && !low_open) {
					k_first = probe
					found_hi = true
					break
				}
				bad_k = probe
				if probe == k_last { break }
				step = step * 2 if step < (k_last - k_first) / 2 + 1 else k_last - k_first
			}
			if !found_hi { return }
			for _ in 0 ..< 64 {
				if k_first - bad_k <= 1 { break }
				mid := bad_k + (k_first - bad_k) / 2
				mc := cmp_k(mid, mantissa, exp, lo_dec, buf[:])
				if mc > 0 || (mc == 0 && !low_open) { k_first = mid } else { bad_k = mid }
			}
		}
	}
	if hi_txt != "" && k_first <= k_last {
		hi_dec := spell.decimal_parse(hi_txt)
		ok_hi := cmp_k(k_last, mantissa, exp, hi_dec, buf[:])
		if !(ok_hi < 0 || (ok_hi == 0 && !high_open)) {
			step := i128(1)
			bad_k := k_last
			found_lo := false
			for _ in 0 ..< 64 {
				probe := k_first if step >= k_last - k_first else k_last - step
				pc := cmp_k(probe, mantissa, exp, hi_dec, buf[:])
				if pc < 0 || (pc == 0 && !high_open) {
					k_last = probe
					found_lo = true
					break
				}
				bad_k = probe
				if probe == k_first { break }
				step = step * 2 if step < (k_last - k_first) / 2 + 1 else k_last - k_first
			}
			if !found_lo { return }
			for _ in 0 ..< 64 {
				if bad_k - k_last <= 1 { break }
				mid := k_last + (bad_k - k_last) / 2
				mc := cmp_k(mid, mantissa, exp, hi_dec, buf[:])
				if mc < 0 || (mc == 0 && !high_open) { k_last = mid } else { bad_k = mid }
			}
		}
	}
	if k_first > k_last { return }
	span_k := min(k_last - k_first, i128(1_000_000))
	cand_s := format_k_buf(k_first + i128(below(g, int(span_k) + 1)), mantissa, exp, buf[:])
	if !decimal_in_bounds(cand_s, lo_txt, hi_txt, low_open, high_open) { return }
	return rules.Number_Text{text = strings.clone(cand_s, g.scratch)}, true, false
}

@(private)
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
	format_asserted, multi_pattern := false, false
	for r in list {
		lo, hi = max(lo, r.min_length), min(hi, r.max_length.? or_else max(u64))
		if r.pattern != "" {
			if pattern == "" { pattern = r.pattern } else if r.pattern != pattern { multi_pattern = true }
		}
		if r.format != "" {
			if format == "" { format = r.format }
			if r.assert_format && !r.format_foreign { format_asserted = true }
		}
	}
	if lo > hi || lo > u64(max(g.room, 0)) { return }
	re := sample_pattern_regex(g, pattern) if pattern != "" else nil
	max_tries := 16 if pattern != "" else 1
	for tries in 0 ..< max_tries {
		s := ""
		n := u64(0)
		have_n := false
		if pattern != "" {
			sampled, rerr := regex.sample(pattern, &g.state, g.extra + tries, int(lo), g.scratch, g.backing)
			if rerr.kind != .None { return }
			s = sampled
			if re != nil {
				if hit, serr := regex.search(re, s, 0, nil, &g.re_scratch, regex.STEP_LIMIT); serr.kind != .None || !hit { continue }
			}
			if multi_pattern {
				all_match := true
				for r in list {
					if r.pattern == "" || r.pattern == pattern { continue }
					if re2 := sample_pattern_regex(g, r.pattern); re2 != nil {
						if hit, serr := regex.search(re2, s, 0, nil, &g.re_scratch, regex.STEP_LIMIT); serr.kind != .None || !hit {
							all_match = false
							break
						}
					}
				}
				if !all_match { continue }
			}
		} else {
			if format != "" {
				s = format_text(&g.state, g.scratch, format)
				if s != "" && !format_asserted {
					n = u64(kernel.count_chars(transmute([]u8)s))
					have_n = true
					if n < lo || n > hi { s = ""; have_n = false }
				}
			}
			if s == "" { s = rand_letters(&g.state, g.scratch, max(int(lo), 1 if hi > 0 else 0) + below(g, 1 + int(min(hi - lo, u64(4 + g.extra))))) }
		}
		if !have_n { n = u64(kernel.count_chars(transmute([]u8)s)) }
		if n >= lo && n <= hi && spend(g, int(n)) { return s, true }
		if pattern == "" { return }
	}
	return
}

@(private = "file")
rand_letters :: proc(state: ^u64, scratch: runtime.Allocator, n: int) -> string {
	b := make([]u8, n, scratch)
	for &c in b { c = u8('a' + spell.splitmix_below(state, 26)) }
	return string(b)
}

@(private)
format_text :: proc(state: ^u64, scratch: runtime.Allocator, name: string) -> string {
	b :: spell.splitmix_below
	switch name {
	case "date-time":             return fmt.aprintf("20%02d-%02d-%02dT%02d:%02d:%02dZ", b(state, 100), 1 + b(state, 12), 1 + b(state, 28), b(state, 24), b(state, 60), b(state, 60), allocator = scratch)
	case "date":                  return fmt.aprintf("20%02d-%02d-%02d", b(state, 100), 1 + b(state, 12), 1 + b(state, 28), allocator = scratch)
	case "time":                  return fmt.aprintf("%02d:%02d:%02dZ", b(state, 24), b(state, 60), b(state, 60), allocator = scratch)
	case "email", "idn-email":    return fmt.aprintf("%s@%s.com", rand_letters(state, scratch, 5), rand_letters(state, scratch, 5), allocator = scratch)
	case "hostname", "idn-hostname": return fmt.aprintf("%s.example.com", rand_letters(state, scratch, 5), allocator = scratch)
	case "ipv4":                  return fmt.aprintf("%d.%d.%d.%d", b(state, 256), b(state, 256), b(state, 256), b(state, 256), allocator = scratch)
	case "ipv6":                  return fmt.aprintf("2001:db8::%x:%x", b(state, 65536), b(state, 65536), allocator = scratch)
	case "uri", "iri":            return fmt.aprintf("https://%s.example.com/%s", rand_letters(state, scratch, 5), rand_letters(state, scratch, 4), allocator = scratch)
	case "uuid":                  return fmt.aprintf("%08x-%04x-4%03x-8%03x-%012x", spell.splitmix_next(state) & 0xffffffff, spell.splitmix_next(state) & 0xffff, spell.splitmix_next(state) & 0xfff, spell.splitmix_next(state) & 0xfff, spell.splitmix_next(state) & 0xffffffffffff, allocator = scratch)
	case "json-pointer":          return fmt.aprintf("/%s/%d", rand_letters(state, scratch, 4), b(state, 10), allocator = scratch)
	case "relative-json-pointer": return fmt.aprintf("%d/%s", b(state, 10), rand_letters(state, scratch, 4), allocator = scratch)
	case "duration":              return fmt.aprintf("P%dDT%dH", b(state, 30), b(state, 24), allocator = scratch)
	case "uri-reference", "iri-reference": return fmt.aprintf("/%s/%s", rand_letters(state, scratch, 4), rand_letters(state, scratch, 4), allocator = scratch)
	case "uri-template":          return strings.concatenate({"https://example.com/", rand_letters(state, scratch, 4), "/{", rand_letters(state, scratch, 3), "}"}, scratch)
	case "regex":                 return fmt.aprintf("^%s[0-9]+$", rand_letters(state, scratch, 3), allocator = scratch)
	}
	return ""
}

@(private)
break_value :: proc(g: ^Gen, plan: ^check.Plan, root: rules.Value) -> bool {
	v, cerr := rules.clone_value(root, g.scratch, g.scratch)
	if cerr != nil { return false }

	shuffle_indices :: proc(g: ^Gen, order: []int) {
		for _, i in order { order[i] = i }
		for i := len(order) - 1; i > 0; i -= 1 {
			j := below(g, i + 1)
			order[i], order[j] = order[j], order[i]
		}
	}

	try_mutate_target :: proc(g: ^Gen, plan: ^check.Plan, root_v: ^rules.Value, at: ^rules.Value, defer_null: bool) -> bool {
		// Prefer domain-specific structural mutations before generic type replacements, and try `null` last.
		// Build each candidate lazily right before `eval_sample` to avoid O(N^2) upfront slice allocations.
		old := at^
		s_count := 0
		#partial switch x in old {
		case []rules.Value:        s_count = 1 + (1 if len(x) > (1 if g.is_xml else 0) else 0) + (1 if len(x) > 0 else 0)
		case []rules.Member_Value: s_count = len(x) + 1
		case string:               s_count = 1
		}
		if s_count > 0 {
			order := make([]int, s_count, g.scratch)
			shuffle_indices(g, order)
			for slot in order {
				cand: rules.Value = nil
				ok := false
				#partial switch x in old {
				case []rules.Value:
					if slot == 0 {
						if ext, err := make([]rules.Value, len(x) + 1, g.scratch); err == nil {
							copy(ext, x); ext[len(x)] = rules.Null{}
							cand, ok = ext, true
						}
					} else if slot == 1 && len(x) > (1 if g.is_xml else 0) {
						cand, ok = x[:len(x) - 1], true
					} else if len(x) > 0 {
						if dup, err := make([]rules.Value, len(x) + 1, g.scratch); err == nil {
							copy(dup, x); dup[len(x)] = x[0]
							cand, ok = dup, true
						}
					}
				case []rules.Member_Value:
					if slot < len(x) {
						if wo, err := make([]rules.Member_Value, len(x) - 1, g.scratch); err == nil {
							copy(wo[:slot], x[:slot]); copy(wo[slot:], x[slot + 1:])
							cand, ok = wo, true
						}
					} else if ext, err := make([]rules.Member_Value, len(x) + 1, g.scratch); err == nil {
						copy(ext, x); ext[len(x)] = {key = "stray", value = rules.Null{}}
						cand, ok = ext, true
					}
				case string:
					cand, ok = strings.concatenate({x, x, "x"}, g.scratch), true
				}
				if !ok { continue }
				at^ = cand
				if eval_sample(g, plan, root_v^, true) { return true }
				at^ = old
			}
		}

		// Generic fallback slots: 0..6 fixed, 7 empty array (skipped for XML), 8 null (when !defer_null).
		g_slots: [9]u8 = ---
		gn := 0
		for s in u8(0) ..< 7 { g_slots[gn] = s; gn += 1 }
		if !g.is_xml { g_slots[gn] = 7; gn += 1 }
		if !defer_null { g_slots[gn] = 8; gn += 1 }
		g_order := make([]int, gn, g.scratch)
		shuffle_indices(g, g_order)
		for oi in g_order {
			switch g_slots[oi] {
			case 0: at^ = bool(true)
			case 1: at^ = rules.Number_Text{"-1e30"}
			case 2: at^ = rules.Number_Text{"0.5"}
			case 3: at^ = rules.Number_Text{"1e30"}
			case 4: at^ = string("")
			case 5: at^ = strings.repeat("x", 300, g.scratch)
			case 6: at^ = rules.Value(([]rules.Member_Value)(nil))
			case 7: at^ = rules.Value(([]rules.Value)(nil))
			case 8: at^ = rules.Null{}
			}
			if eval_sample(g, plan, root_v^, true) { return true }
			at^ = old
		}
		if defer_null {
			at^ = rules.Null{}
			if eval_sample(g, plan, root_v^, true) { return true }
			at^ = old
		}
		return false
	}

	// On an empty root array with an `items` subschema (e.g. a rows schema), synthesize one element
	// so `--invalid` mutates a realistic row instead of appending `null` to `[]` to yield `[null]`.
	if arr, is_arr := v.([]rules.Value); is_arr && len(arr) == 0 && !g.is_xml {
		rn := &g.d.nodes[g.d.root]
		if rn.array >= 0 {
			if item_node := g.d.arrays[rn.array].items; item_node != rules.NONE {
				if item, drawn := draw_value(g, {item_node}, 3); drawn {
					if one, oerr := make([]rules.Value, 1, g.scratch); oerr == nil {
						one[0] = item
						v = one
					}
				}
			}
		}
	}

	// First try mutating a descendant leaf/child (then its enclosing parent) when the root is a non-empty container,
	// so `--invalid` preserves the outer shape and breaks a concrete field or element instead of replacing the whole doc.
	at := &v
	parent: ^rules.Value = nil
	descended := false
	for {
		#partial switch &x in at^ {
		case []rules.Value:
			if len(x) > 0 && (!descended || below(g, 3) != 0) {
				parent = at
				at = &x[below(g, len(x))]
				descended = true
				continue
			}
		case []rules.Member_Value:
			if len(x) > 0 && (!descended || below(g, 3) != 0) {
				parent = at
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
	if parent != nil && parent != &v && try_mutate_target(g, plan, &v, parent, defer_null = false) {
		return true
	}
	return try_mutate_target(g, plan, &v, &v, defer_null = true)
}

@(private = "file")
walk_ref_allof :: proc(d: ^rules.Description, start: rules.Node_Index, scratch: runtime.Allocator, user: rawptr, visit: proc(d: ^rules.Description, at: rules.Node_Index, user: rawptr) -> bool) {
	if start == rules.NONE || int(start) >= len(d.nodes) { return }
	inline_seen: [256]bool
	seen := inline_seen[:len(d.nodes)] if len(d.nodes) <= len(inline_seen) else make([]bool, len(d.nodes), scratch)
	if len(seen) < len(d.nodes) { return }
	step :: proc(d: ^rules.Description, at: rules.Node_Index, seen: []bool, hops: int, user: rawptr, visit: proc(d: ^rules.Description, at: rules.Node_Index, user: rawptr) -> bool) -> bool {
		if at == rules.NONE || int(at) >= len(d.nodes) || hops > 16 || seen[at] { return false }
		seen[at] = true
		if visit(d, at, user) { return true }
		n := &d.nodes[at]
		if r, ok := n.ref.?; ok && step(d, r, seen, hops + 1, user, visit) { return true }
		for a in n.all_of {
			if step(d, a, seen, hops + 1, user, visit) { return true }
		}
		return false
	}
	step(d, start, seen, 0, user, visit)
}

@(private = "file")
node_description :: proc(d: ^rules.Description, at: rules.Node_Index, scratch: runtime.Allocator) -> string {
	desc := ""
	walk_ref_allof(d, at, scratch, &desc, proc(d: ^rules.Description, id: rules.Node_Index, user: rawptr) -> bool {
		if s := d.nodes[id].description; s != "" { (^string)(user)^ = s; return true }
		return false
	})
	return desc
}

// Finds the child schema node for an object member (`idx < 0`, matching `key`) or array element (`idx >= 0`),
// following `$ref` and `allOf` up to 16 hops with visited-node memoization.
@(private = "file")
child_schema :: proc(g: ^Gen, at: rules.Node_Index, key: string, idx: int) -> rules.Node_Index {
	Ctx :: struct { g: ^Gen, key: string, idx: int, found: rules.Node_Index }
	ctx := Ctx{g = g, key = key, idx = idx, found = rules.NONE}
	walk_ref_allof(g.d, at, g.scratch, &ctx, proc(d: ^rules.Description, id: rules.Node_Index, user: rawptr) -> bool {
		c := (^Ctx)(user)
		n := &d.nodes[id]
		if c.idx < 0 {
			if n.object >= 0 {
				o := &d.objects[n.object]
				for m in o.members {
					if m.name == c.key && !m.only_required && m.node != rules.NONE { c.found = m.node; return true }
				}
				for p in o.patterns {
					if p.node == rules.NONE { continue }
					if re := sample_pattern_regex(c.g, p.expression); re != nil {
						if hit, serr := regex.search(re, c.key, 0, nil, &c.g.re_scratch, regex.STEP_LIMIT); serr.kind == .None && hit {
							c.found = p.node
							return true
						}
					}
				}
				if o.additional != rules.NONE { c.found = o.additional; return true }
			}
		} else if n.array >= 0 {
			a := &d.arrays[n.array]
			if c.idx < len(a.prefix) && a.prefix[c.idx] != rules.NONE { c.found = a.prefix[c.idx]; return true }
			if a.items != rules.NONE { c.found = a.items; return true }
		}
		return false
	})
	return ctx.found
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
	if len(name) > int(tape.ATTRIBUTE_NAME_MAX) { return false }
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
scalar_text :: proc(v: rules.Value, buf: []u8, num_b: ^strings.Builder) -> (text: string, kind: write.Token_Kind, ok: bool) {
	#partial switch x in v {
	case nil, rules.Null: return "", .Null, true
	case bool:            return "true" if x else "false", .True if x else .False, true
	case string:          return x, .String, true
	case i64:             return strconv.write_int(buf, x, 10), .Number, true
	case u64:             return strconv.write_uint(buf, x, 10), .Number, true
	case f64:
		if math.is_nan(x) || math.is_inf(x, 0) { return "", .Null, false }
		return strconv.write_float(buf, x, 'g', -1, 64, {}), .Number, true
	case rules.Number_Text:
		s, sok := canonical_number(x.text, num_b)
		return s, .Number, sok
	}
	return "", .Null, false
}

@(private = "file")
collect_node_attributes :: proc(d: ^rules.Description, at: rules.Node_Index, out: ^[dynamic]i32, scratch: runtime.Allocator) {
	walk_ref_allof(d, at, scratch, out, proc(d: ^rules.Description, id: rules.Node_Index, user: rawptr) -> bool {
		dst := (^[dynamic]i32)(user)
		if aidx, ok := rules.node_attributes(&d.nodes[id]); ok {
			for prev in dst^ { if prev == aidx { return false } }
			append(dst, aidx)
		}
		return false
	})
}

@(private = "file")
is_root_wrapped :: proc(d: ^rules.Description, scratch: runtime.Allocator) -> bool {
	Ctx :: struct { has_attr: bool, single_obj: bool }
	ctx: Ctx
	walk_ref_allof(d, d.root, scratch, &ctx, proc(d: ^rules.Description, id: rules.Node_Index, user: rawptr) -> bool {
		c := (^Ctx)(user)
		n := &d.nodes[id]
		if n.attributes > 0 { c.has_attr = true }
		if n.object >= 0 && len(d.objects[n.object].members) == 1 { c.single_obj = true }
		return false
	})
	return !ctx.has_attr && ctx.single_obj
}

@(private = "file")
emit_node_xml_attrs :: proc(g: ^Gen, snode: rules.Node_Index, tt: ^write.Token_Tape, target_ns: string, emit_xmlns: bool) -> bool {
	if emit_xmlns && target_ns != "" {
		if !push_xml_attr(tt, "xmlns", target_ns) { return false }
	}
	attrs := make([dynamic]i32, g.scratch)
	collect_node_attributes(g.d, snode, &attrs, g.scratch)
	if len(attrs) == 0 { return true }
	emitted := make(map[string]struct{}, 8, g.scratch)
	buf: [64]u8 = ---
	num_b := strings.builder_make(g.scratch)
	for aidx in attrs {
		ao := &g.d.objects[aidx]
		for m in ao.members {
			if !m.required || m.name in emitted { continue }
			emitted[m.name] = {}
			txt: string
			if g.d.nodes[m.node].xml_id_role == .Id {
				g.xml_id_seq += 1
				txt = fmt.aprintf("id%d", g.xml_id_seq, allocator = g.scratch)
			} else if cached, has := g.xml_attrs[m.node]; has {
				txt = cached
			} else {
				saved_room := g.room
				g.room = 64
				av, aok := draw_value(g, {m.node}, 1)
				g.room = saved_room
				if !aok { return false }
				raw, _, tok := scalar_text(av, buf[:], &num_b)
				if !tok { return false }
				cp, cerr := strings.clone(raw, g.scratch)
				if cerr != nil { return false }
				if g.xml_attrs.allocator.procedure == nil {
					g.xml_attrs = make(map[rules.Node_Index]string, 8, g.scratch)
				}
				g.xml_attrs[m.node] = cp
				txt = cp
			}
			if !push_xml_attr(tt, m.name, txt) { return false }
		}
	}
	return true
}

@(private = "file")
emit_xml_value :: proc(g: ^Gen, v: rules.Value, snode: rules.Node_Index, tt: ^write.Token_Tape, target_ns: string, root_wrapped: bool, depth: int) -> bool {
	if depth == 0 && !root_wrapped {
		if !emit_node_xml_attrs(g, snode, tt, target_ns, target_ns != "") { return false }
	}
	buf: [64]u8 = ---
	num_b := strings.builder_make(g.scratch)
	if text, kind, ok := scalar_text(v, buf[:], &num_b); ok {
		return write.token_tape_take(tt, kind, text) == nil
	}
	#partial switch x in v {
	case []rules.Value:
		if len(x) == 0 { return false }
		if write.token_tape_take(tt, .Array, "") != nil { return false }
		for el, idx in x {
			es := child_schema(g, snode, "", idx)
			if !emit_xml_value(g, el, es, tt, "", false, depth + 1) { return false }
		}
		return write.token_tape_take(tt, .Close, "") == nil
	case []rules.Member_Value:
		if write.token_tape_take(tt, .Object, "") != nil { return false }
		for mv in x {
			ms := child_schema(g, snode, mv.key, -1)
			if write.token_tape_take(tt, .Key, mv.key) != nil { return false }
			if arr, is_arr := mv.value.([]rules.Value); is_arr {
				if len(arr) == 0 { return false }
				if write.token_tape_take(tt, .Array, "") != nil { return false }
				for el, idx in arr {
					es := child_schema(g, ms, "", idx)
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
	root_wrapped := is_root_wrapped(g.d, g.scratch)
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
emit_commented_node :: proc(g: ^Gen, doc: ^tape.Document, at: tape.Node_Index, snode: rules.Node_Index, tt: ^write.Token_Tape, is_member_val: bool) -> bool {
	if !is_member_val {
		if desc := node_description(g.d, snode, g.scratch); desc != "" {
			if !emit_comment_lines(tt, desc, g.scratch) { return false }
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
			ms := child_schema(g, snode, kstr, -1)
			fact_lo := len(tt.facts)
			if desc := node_description(g.d, ms, g.scratch); desc != "" {
				if !emit_comment_lines(tt, desc, g.scratch) { return false }
			}
			if write.token_tape_take(tt, .Key, kstr) != nil { return false }
			val_node := tape.Node_Index(len(tt.nodes))
			for fi in fact_lo ..< len(tt.facts) {
				tt.facts[fi].node = val_node
			}
			if !emit_commented_node(g, doc, v, ms, tt, true) { return false }
			vt := doc.nodes[v]
			k = v + (tape.Node_Index(vt.n) if vt.kind >= .Array else 1)
		}
		return write.token_tape_take(tt, .Close, "") == nil
	case .Array:
		if write.token_tape_take(tt, .Array, "") != nil { return false }
		end := at + tape.Node_Index(t.n)
		idx := 0
		for e := at + 1; e < end; {
			if !emit_commented_node(g, doc, e, child_schema(g, snode, "", idx), tt, false) { return false }
			et := doc.nodes[e]
			e += tape.Node_Index(et.n) if et.kind >= .Array else 1
			idx += 1
		}
		return write.token_tape_take(tt, .Close, "") == nil
	case:
		return write.tokens_of(doc, at, tt, write.token_tape_take, g.scratch) == nil
	}
}

// Re-emits `g.doc` onto `g.eval_a` with schema description comments attached. `g.doc` borrows `tt`'s buffers, which
// live in `g.eval` and are released on the next arena reset.
@(private)
attach_comments :: proc(g: ^Gen) -> bool {
	has_desc := false
	for n in g.d.nodes {
		if n.description != "" { has_desc = true; break }
	}
	if !has_desc { return true }
	tt: write.Token_Tape = ---
	if write.token_tape_start(&tt, false, 0, g.eval_a) != nil { return false }
	if !emit_commented_node(g, &g.doc, tape.ROOT, g.d.root, &tt, false) {
		write.token_tape_drop(&tt)
		return false
	}
	orig_fmt := g.doc.format
	doc, err := write.token_tape_document(&tt)
	if err != nil {
		write.token_tape_drop(&tt)
		return false
	}
	if orig_fmt == &XML_SAMPLE_FORMAT { doc.format = orig_fmt }
	g.doc = doc
	return true
}
