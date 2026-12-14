package xpath

import "base:runtime"
import "core:math"
import base_sort "stury:lib/base/sort"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// W3C XPath 1.0 §4 core type conversions and complete 27-function standard library.

@(private)
Val_Kind :: enum u8 {
	Node_Set,
	Boolean,
	Number,
	String,
}

@(private)
Val :: struct {
	kind:     Val_Kind,
	nodes:    [dynamic]i32, // sorted ascending by node ID (= doc order), deduplicated; owned when `owned`
	bool_val: bool,
	num_val:  f64,
	str_val:  string, // owned when `owned`
	owned:    bool,
}

@(private)
destroy_val :: proc(v: ^Val, alloc: runtime.Allocator) {
	if !v.owned {
		v^ = {}
		return
	}
	if v.kind == .Node_Set {
		delete(v.nodes)
	} else if v.kind == .String {
		delete(v.str_val, alloc)
	}
	v^ = {}
}

@(private)
val_to_bool :: proc "contextless" (v: Val) -> bool {
	switch v.kind {
	case .Node_Set: return len(v.nodes) > 0
	case .Boolean:  return v.bool_val
	case .Number:   return !math.is_nan(v.num_val) && v.num_val != 0
	case .String:   return len(v.str_val) > 0
	}
	return false
}

// XPath 1.0 §4.2 number -> string formatting (no scientific notation, exact integer/decimal).
@(private)
number_to_string :: proc(n: f64, alloc: runtime.Allocator) -> (s: string, owned: bool, err: runtime.Allocator_Error) {
	if math.is_nan(n) {
		return "NaN", false, nil
	}
	if math.is_inf(n, 1) {
		return "Infinity", false, nil
	}
	if math.is_inf(n, -1) {
		return "-Infinity", false, nil
	}
	if n == 0 {
		return "0", false, nil
	}
	// Exact integer path for whole numbers fitting in i64 within f64 exact range.
	if math.trunc(n) == n && math.abs(n) < 9007199254740992.0 {
		buf: [32]u8
		txt := strconv.write_int(buf[:], i64(n), 10)
		cl, cerr := strings.clone(txt, alloc)
		return cl, true, cerr
	}
	// General decimal formatting without scientific notation (`'f'`), trimming trailing fractional zeros.
	buf: [384]u8
	raw := strconv.write_float(buf[:], n, 'f', -1, 64, {})
	if strings.index_byte(raw, '.') >= 0 {
		hi := len(raw)
		for hi > 0 && raw[hi - 1] == '0' {
			hi -= 1
		}
		if hi > 0 && raw[hi - 1] == '.' {
			hi -= 1
		}
		raw = raw[:hi]
	}
	cl, cerr := strings.clone(raw, alloc)
	return cl, true, cerr
}

// XPath 1.0 §4.2 `string(val)`.
@(private)
val_to_string :: proc(ev: ^Evaluator, v: Val) -> (s: string, owned: bool, err: runtime.Allocator_Error) {
	switch v.kind {
	case .String:
		return v.str_val, false, nil
	case .Boolean:
		return "true" if v.bool_val else "false", false, nil
	case .Number:
		return number_to_string(v.num_val, ev.alloc)
	case .Node_Set:
		if len(v.nodes) == 0 {
			return "", false, nil
		}
		return node_string_value(ev.tree, v.nodes[0], ev.alloc)
	}
	return "", false, nil
}

// XPath 1.0 §4.4 strict string -> number: optional whitespace, optional `-`, digits/dot, optional whitespace.
// Rejects leading `+` and exponent notation (`e`/`E`). Overflows to `±Infinity`.
@(private)
string_to_number :: proc(s: string) -> f64 {
	lo := 0
	for lo < len(s) && (s[lo] == ' ' || s[lo] == '\t' || s[lo] == '\n' || s[lo] == '\r') {
		lo += 1
	}
	hi := len(s)
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\n' || s[hi - 1] == '\r') {
		hi -= 1
	}
	t := s[lo:hi]
	if len(t) == 0 {
		return math.nan_f64()
	}
	p := 0
	if t[p] == '-' {
		p += 1
	}
	if p >= len(t) {
		return math.nan_f64()
	}
	digits := 0
	for p < len(t) && t[p] >= '0' && t[p] <= '9' {
		p += 1
		digits += 1
	}
	if p < len(t) && t[p] == '.' {
		p += 1
		for p < len(t) && t[p] >= '0' && t[p] <= '9' {
			p += 1
			digits += 1
		}
	}
	if p != len(t) || digits == 0 {
		return math.nan_f64()
	}
	parse_t := t[:len(t) - 1] if len(t) > 1 && t[len(t) - 1] == '.' else t
	v, ok := strconv.parse_f64(parse_t)
	if !ok {
		if math.is_inf(v, 0) {
			return v
		}
		return math.nan_f64()
	}
	return v
}

// XPath 1.0 §4.4 `number(val)`.
@(private)
val_to_number :: proc(ev: ^Evaluator, v: Val) -> (n: f64, ok: bool) {
	switch v.kind {
	case .Number:
		return v.num_val, true
	case .Boolean:
		return 1.0 if v.bool_val else 0.0, true
	case .String:
		return string_to_number(v.str_val), true
	case .Node_Set:
		s, owned, err := val_to_string(ev, v)
		if err != nil {
			ev_oom(ev)
			return 0, false
		}
		defer if owned { delete(s, ev.alloc) }
		return string_to_number(s), true
	}
	return math.nan_f64(), true
}

// XPath 1.0 §4.4 `round(n)`: rounds half toward +infinity, preserving -0.0 for [-0.5, -0.0],
// exact on 0.49999999999999994 and all odd integers in [2^52, 2^53).
@(private)
xpath_round :: proc "contextless" (n: f64) -> f64 {
	if math.is_nan(n) || math.is_inf(n, 0) || n == 0 {
		return n
	}
	if math.abs(n) >= 4503599627370496.0 {
		return n
	}
	if n >= -0.5 && n < 0 {
		return math.copy_sign(0.0, -1.0)
	}
	f := math.floor(n)
	return f + 1.0 if n - f >= 0.5 else f
}

@(private = "file")
normalize_space_str :: proc(s: string, alloc: runtime.Allocator) -> (res: string, err: runtime.Allocator_Error) {
	b := strings.builder_make(alloc)
	in_ws := false
	wrote := false
	for i in 0 ..< len(s) {
		c := s[i]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			if wrote {
				in_ws = true
			}
			continue
		}
		if in_ws {
			if _, aerr := append(&b.buf, ' '); aerr != nil {
				strings.builder_destroy(&b)
				return "", aerr
			}
			in_ws = false
		}
		if _, aerr := append(&b.buf, c); aerr != nil {
			strings.builder_destroy(&b)
			return "", aerr
		}
		wrote = true
	}
	return strings.to_string(b), nil
}

@(private = "file")
eval_xpath_substring :: proc(s: string, start_f: f64, has_len: bool, len_f: f64, alloc: runtime.Allocator) -> (res: string, err: runtime.Allocator_Error) {
	if math.is_nan(start_f) || (has_len && math.is_nan(len_f)) {
		return "", nil
	}
	start_r := xpath_round(start_f)
	if math.is_inf(start_r, 1) {
		return "", nil
	}
	end_r := math.inf_f64(1)
	if has_len {
		len_r := xpath_round(len_f)
		// `-Inf + +Inf` is `NaN` -> empty string per XPath 1.0 §4.2.
		end_r = start_r + len_r
		if math.is_nan(end_r) {
			return "", nil
		}
	}

	b := strings.builder_make(alloc)
	pos := f64(1)
	i := 0
	for i < len(s) {
		_, w := utf8.decode_rune_in_string(s[i:])
		if w <= 0 { w = 1 }
		if pos >= start_r && pos < end_r {
			if _, aerr := append(&b.buf, ..transmute([]u8)s[i : i + w]); aerr != nil {
				strings.builder_destroy(&b)
				return "", aerr
			}
		}
		pos += 1
		i += w
	}
	return strings.to_string(b), nil
}

@(private = "file")
is_ascii_str :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

@(private = "file")
eval_xpath_translate :: proc(ev: ^Evaluator, s, from_s, to_s: string) -> (res: string, ok: bool) {
	if len(s) == 0 || len(from_s) == 0 {
		cl, cerr := strings.clone(s, ev.alloc)
		if cerr != nil {
			ev_oom(ev)
			return "", false
		}
		return cl, true
	}

	// Fast path: O(|s| + |from|) lookup table when `from_s` and `to_s` are pure ASCII.
	if is_ascii_str(from_s) && is_ascii_str(to_s) {
		tbl: [128]i16
		for i in 0 ..< 128 {
			tbl[i] = -2 // pass-through
		}
		for i in 0 ..< len(from_s) {
			fc := from_s[i]
			if tbl[fc] == -2 {
				tbl[fc] = i16(to_s[i]) if i < len(to_s) else -1
			}
		}
		b := strings.builder_make(ev.alloc)
		for i in 0 ..< len(s) {
			if i & 63 == 0 && !take_step(ev) {
				strings.builder_destroy(&b)
				return "", false
			}
			c := s[i]
			out_c := c
			if c < 0x80 {
				m := tbl[c]
				if m == -1 { continue }
				if m >= 0 { out_c = u8(m) }
			}
			if _, aerr := append(&b.buf, out_c); aerr != nil {
				strings.builder_destroy(&b)
				ev_oom(ev)
				return "", false
			}
		}
		return strings.to_string(b), true
	}

	from_runes: [dynamic]rune
	to_runes: [dynamic]rune
	from_runes.allocator = ev.alloc
	to_runes.allocator = ev.alloc
	defer delete(from_runes)
	defer delete(to_runes)

	for r in from_s {
		if _, aerr := append(&from_runes, r); aerr != nil { ev_oom(ev); return "", false }
	}
	for r in to_s {
		if _, aerr := append(&to_runes, r); aerr != nil { ev_oom(ev); return "", false }
	}

	b := strings.builder_make(ev.alloc)
	for r in s {
		if !take_step(ev) {
			strings.builder_destroy(&b)
			return "", false
		}
		idx := -1
		for fr, fi in from_runes {
			if fr == r {
				idx = fi
				break
			}
		}
		out_r := r
		emit := true
		if idx >= 0 {
			if idx < len(to_runes) {
				out_r = to_runes[idx]
			} else {
				emit = false
			}
		}
		if emit {
			enc, w := utf8.encode_rune(out_r)
			if _, aerr := append(&b.buf, ..enc[:w]); aerr != nil {
				strings.builder_destroy(&b)
				ev_oom(ev)
				return "", false
			}
		}
	}
	return strings.to_string(b), true
}

@(private = "file")
eval_xpath_lang :: proc(tree: ^Xdm_Tree, node_id: i32, want: string) -> bool {
	if len(want) == 0 {
		return false
	}
	cur := node_id
	for cur >= 0 {
		n := &tree.nodes[cur]
		if n.kind == .Element {
			attrs := tree.attrs[n.attr_lo : n.attr_lo + n.attr_n]
			for aid in attrs {
				an := &tree.nodes[aid]
				is_xml_lang := (an.ns_uri == XML_NAMESPACE_URI && an.local == "lang") ||
					(tree.fold && ascii_eq_ci(an.name, "xml:lang"))
				if is_xml_lang {
					val := an.value
					if len(val) >= len(want) && ascii_eq_ci(val[:len(want)], want) {
						if len(val) == len(want) || val[len(want)] == '-' {
							return true
						}
					}
					return false
				}
			}
		}
		cur = n.parent
	}
	return false
}

@(private = "file")
collect_ids :: proc(ev: ^Evaluator, s: string, out: ^[dynamic]i32) -> bool {
	i := 0
	for i < len(s) {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') {
			i += 1
		}
		start := i
		for i < len(s) && !(s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') {
			i += 1
		}
		if i > start {
			if !take_step(ev) {
				return false
			}
			tok := s[start:i]
			if nid, hit := ev.tree.id_map[tok]; hit {
				if _, err := append(out, nid); err != nil {
					ev_oom(ev)
					return false
				}
			}
		}
	}
	return true
}

@(private = "file")
eval_func_id :: proc(ev: ^Evaluator, arg: Val) -> (res: Val, ok: bool) {
	found: [dynamic]i32
	found.allocator = ev.alloc
	if arg.kind == .Node_Set {
		for nid in arg.nodes {
			if !take_step(ev) {
				delete(found)
				return {}, false
			}
			ns, owned, err := node_string_value(ev.tree, nid, ev.alloc)
			if err != nil {
				delete(found)
				ev_oom(ev)
				return {}, false
			}
			cok := collect_ids(ev, ns, &found)
			if owned { delete(ns, ev.alloc) }
			if !cok {
				delete(found)
				return {}, false
			}
		}
	} else {
		s, owned, err := val_to_string(ev, arg)
		if err != nil {
			delete(found)
			ev_oom(ev)
			return {}, false
		}
		cok := collect_ids(ev, s, &found)
		if owned { delete(s, ev.alloc) }
		if !cok {
			delete(found)
			return {}, false
		}
	}
	dedup_nodes_in_place(&found)
	return {kind = .Node_Set, nodes = found, owned = true}, true
}

@(private)
eval_func_call :: proc(ev: ^Evaluator, e: Expr, ctx: Eval_Ctx) -> (res: Val, ok: bool) {
	arg_ids := ev.prog.args[e.call.arg_lo : e.call.arg_lo + e.call.arg_n]

	// Use inline stack buffer for 0..4 args (all 26 non-`concat` functions) to avoid per-call heap allocs.
	args_inline: [4]Val
	args_heap: [dynamic]Val
	args_heap.allocator = ev.alloc
	use_heap := len(arg_ids) > len(args_inline)
	arg_count := 0

	defer {
		if use_heap {
			for &a in args_heap {
				destroy_val(&a, ev.alloc)
			}
			delete(args_heap)
		} else {
			for i in 0 ..< arg_count {
				destroy_val(&args_inline[i], ev.alloc)
			}
		}
	}

	for aid in arg_ids {
		av := eval_expr(ev, aid, ctx) or_return
		if use_heap {
			if _, err := append(&args_heap, av); err != nil {
				destroy_val(&av, ev.alloc)
				ev_oom(ev)
				return {}, false
			}
		} else {
			args_inline[arg_count] = av
			arg_count += 1
		}
	}
	args := args_heap[:] if use_heap else args_inline[:arg_count]

	switch e.call.func {
	case .Last:
		return {kind = .Number, num_val = f64(ctx.size)}, true
	case .Position:
		return {kind = .Number, num_val = f64(ctx.pos)}, true
	case .Count:
		if args[0].kind != .Node_Set {
			ev.end = .Failed
			ev.err_msg = "count() argument must be a node-set"
			return {}, false
		}
		return {kind = .Number, num_val = f64(len(args[0].nodes))}, true
	case .Id:
		return eval_func_id(ev, args[0])
	case .Local_Name, .Namespace_Uri, .Name:
		target := ctx.node
		if len(args) == 1 {
			if args[0].kind != .Node_Set {
				ev.end = .Failed
				ev.err_msg = "node-set expected"
				return {}, false
			}
			if len(args[0].nodes) == 0 {
				return {kind = .String, str_val = ""}, true
			}
			target = args[0].nodes[0]
		}
		n := &ev.tree.nodes[target]
		#partial switch e.call.func {
		case .Local_Name:    return {kind = .String, str_val = n.local}, true
		case .Namespace_Uri: return {kind = .String, str_val = n.ns_uri}, true
		case .Name:          return {kind = .String, str_val = n.name}, true
		}
	case .String:
		if len(args) == 0 {
			s, owned, err := node_string_value(ev.tree, ctx.node, ev.alloc)
			if err != nil { ev_oom(ev); return {}, false }
			return {kind = .String, str_val = s, owned = owned}, true
		}
		s, owned, err := val_to_string(ev, args[0])
		if err != nil { ev_oom(ev); return {}, false }
		if !owned && args[0].owned && args[0].kind == .String {
			args[0].owned = false
			owned = true
		}
		return {kind = .String, str_val = s, owned = owned}, true
	case .Concat:
		b := strings.builder_make(ev.alloc)
		for a in args {
			s, owned, err := val_to_string(ev, a)
			if err != nil {
				strings.builder_destroy(&b)
				ev_oom(ev)
				return {}, false
			}
			_, werr := append(&b.buf, ..transmute([]u8)s)
			if owned { delete(s, ev.alloc) }
			if werr != nil {
				strings.builder_destroy(&b)
				ev_oom(ev)
				return {}, false
			}
		}
		return {kind = .String, str_val = strings.to_string(b), owned = true}, true
	case .Starts_With:
		s1, o1, e1 := val_to_string(ev, args[0])
		if e1 != nil { ev_oom(ev); return {}, false }
		defer if o1 { delete(s1, ev.alloc) }
		s2, o2, e2 := val_to_string(ev, args[1])
		if e2 != nil { ev_oom(ev); return {}, false }
		defer if o2 { delete(s2, ev.alloc) }
		return {kind = .Boolean, bool_val = strings.has_prefix(s1, s2)}, true
	case .Contains:
		s1, o1, e1 := val_to_string(ev, args[0])
		if e1 != nil { ev_oom(ev); return {}, false }
		defer if o1 { delete(s1, ev.alloc) }
		s2, o2, e2 := val_to_string(ev, args[1])
		if e2 != nil { ev_oom(ev); return {}, false }
		defer if o2 { delete(s2, ev.alloc) }
		return {kind = .Boolean, bool_val = strings.contains(s1, s2)}, true
	case .Substring_Before:
		s1, o1, e1 := val_to_string(ev, args[0])
		if e1 != nil { ev_oom(ev); return {}, false }
		defer if o1 { delete(s1, ev.alloc) }
		s2, o2, e2 := val_to_string(ev, args[1])
		if e2 != nil { ev_oom(ev); return {}, false }
		defer if o2 { delete(s2, ev.alloc) }
		idx := strings.index(s1, s2)
		if idx <= 0 {
			return {kind = .String, str_val = ""}, true
		}
		cl, cerr := strings.clone(s1[:idx], ev.alloc)
		if cerr != nil { ev_oom(ev); return {}, false }
		return {kind = .String, str_val = cl, owned = true}, true
	case .Substring_After:
		s1, o1, e1 := val_to_string(ev, args[0])
		if e1 != nil { ev_oom(ev); return {}, false }
		defer if o1 { delete(s1, ev.alloc) }
		s2, o2, e2 := val_to_string(ev, args[1])
		if e2 != nil { ev_oom(ev); return {}, false }
		defer if o2 { delete(s2, ev.alloc) }
		idx := strings.index(s1, s2)
		if idx < 0 {
			return {kind = .String, str_val = ""}, true
		}
		tail := s1[idx + len(s2):]
		if len(tail) == 0 {
			return {kind = .String, str_val = ""}, true
		}
		cl, cerr := strings.clone(tail, ev.alloc)
		if cerr != nil { ev_oom(ev); return {}, false }
		return {kind = .String, str_val = cl, owned = true}, true
	case .Substring:
		s1, o1, e1 := val_to_string(ev, args[0])
		if e1 != nil { ev_oom(ev); return {}, false }
		defer if o1 { delete(s1, ev.alloc) }
		start_f := val_to_number(ev, args[1]) or_return
		has_len := len(args) == 3
		len_f := 0.0
		if has_len {
			len_f = val_to_number(ev, args[2]) or_return
		}
		sub, serr := eval_xpath_substring(s1, start_f, has_len, len_f, ev.alloc)
		if serr != nil { ev_oom(ev); return {}, false }
		return {kind = .String, str_val = sub, owned = len(sub) > 0}, true
	case .String_Length:
		s: string
		owned: bool
		err: runtime.Allocator_Error
		if len(args) == 0 {
			s, owned, err = node_string_value(ev.tree, ctx.node, ev.alloc)
		} else {
			s, owned, err = val_to_string(ev, args[0])
		}
		if err != nil { ev_oom(ev); return {}, false }
		defer if owned { delete(s, ev.alloc) }
		return {kind = .Number, num_val = f64(utf8.rune_count_in_string(s))}, true
	case .Normalize_Space:
		s: string
		owned: bool
		err: runtime.Allocator_Error
		if len(args) == 0 {
			s, owned, err = node_string_value(ev.tree, ctx.node, ev.alloc)
		} else {
			s, owned, err = val_to_string(ev, args[0])
		}
		if err != nil { ev_oom(ev); return {}, false }
		defer if owned { delete(s, ev.alloc) }
		ns, nerr := normalize_space_str(s, ev.alloc)
		if nerr != nil { ev_oom(ev); return {}, false }
		return {kind = .String, str_val = ns, owned = true}, true
	case .Translate:
		s1, o1, e1 := val_to_string(ev, args[0])
		if e1 != nil { ev_oom(ev); return {}, false }
		defer if o1 { delete(s1, ev.alloc) }
		s2, o2, e2 := val_to_string(ev, args[1])
		if e2 != nil { ev_oom(ev); return {}, false }
		defer if o2 { delete(s2, ev.alloc) }
		s3, o3, e3 := val_to_string(ev, args[2])
		if e3 != nil { ev_oom(ev); return {}, false }
		defer if o3 { delete(s3, ev.alloc) }
		tr := eval_xpath_translate(ev, s1, s2, s3) or_return
		return {kind = .String, str_val = tr, owned = true}, true
	case .Boolean:
		return {kind = .Boolean, bool_val = val_to_bool(args[0])}, true
	case .Not:
		return {kind = .Boolean, bool_val = !val_to_bool(args[0])}, true
	case .True:
		return {kind = .Boolean, bool_val = true}, true
	case .False:
		return {kind = .Boolean, bool_val = false}, true
	case .Lang:
		s, owned, err := val_to_string(ev, args[0])
		if err != nil { ev_oom(ev); return {}, false }
		defer if owned { delete(s, ev.alloc) }
		return {kind = .Boolean, bool_val = eval_xpath_lang(ev.tree, ctx.node, s)}, true
	case .Number:
		if len(args) == 0 {
			s, owned, err := node_string_value(ev.tree, ctx.node, ev.alloc)
			if err != nil { ev_oom(ev); return {}, false }
			defer if owned { delete(s, ev.alloc) }
			return {kind = .Number, num_val = string_to_number(s)}, true
		}
		n := val_to_number(ev, args[0]) or_return
		return {kind = .Number, num_val = n}, true
	case .Sum:
		if args[0].kind != .Node_Set {
			ev.end = .Failed
			ev.err_msg = "sum() argument must be a node-set"
			return {}, false
		}
		total := 0.0
		for nid in args[0].nodes {
			if !take_step(ev) { return {}, false }
			s, owned, err := node_string_value(ev.tree, nid, ev.alloc)
			if err != nil { ev_oom(ev); return {}, false }
			n := string_to_number(s)
			if owned { delete(s, ev.alloc) }
			total += n
		}
		return {kind = .Number, num_val = total}, true
	case .Floor:
		n := val_to_number(ev, args[0]) or_return
		return {kind = .Number, num_val = math.floor(n)}, true
	case .Ceiling:
		n := val_to_number(ev, args[0]) or_return
		return {kind = .Number, num_val = math.ceil(n)}, true
	case .Round:
		n := val_to_number(ev, args[0]) or_return
		return {kind = .Number, num_val = xpath_round(n)}, true
	}
	ev.end = .Failed
	ev.err_msg = "unimplemented XPath function"
	return {}, false
}

@(private)
dedup_nodes_in_place :: proc(list: ^[dynamic]i32) {
	if len(list^) <= 1 {
		return
	}
	// Node IDs are assigned monotonically in document order in `add_node`.
	sorted := true
	for i in 1 ..< len(list^) {
		if list[i - 1] >= list[i] {
			sorted = false
			break
		}
	}
	if sorted {
		return
	}
	base_sort.ordered(list[:])
	w := 1
	for i in 1 ..< len(list^) {
		if list[i] != list[w - 1] {
			list[w] = list[i]
			w += 1
		}
	}
	(^runtime.Raw_Dynamic_Array)(list).len = w
}
