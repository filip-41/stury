package sq

import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/query"

// Universal pattern search (`search`, `raw`, `text`) built on the native regex engine and the
// structural pattern matcher, usable over plain strings and arbitrary document trees.

@(private)
Search_Scope :: enum u8 { Text, Source, Tree }

@(private)
Search_Options :: struct {
	scope:       Search_Scope,
	has_scope:   bool,
	has_max:     bool,
	max_matches: int,
	overlap:     bool,
	comments:    bool,
	ignore_case: bool,
}

@(private)
Search_Pattern_Kind :: enum u8 { Regex, Glob, Structural, Literal }

@(private)
Search_Pattern :: struct {
	kind:          Search_Pattern_Kind,
	re:            ^regex.Regex,
	capture_types: []Capture_Type,
	structural:    ^Pattern,
	literal:       string,
	cached:        bool,
}

@(private)
SQ_RAW_SOURCE_MARK :: u16(0x5152)

@(private)
Search_State :: struct {
	using opts:   Search_Options,
	count:        int,
	done:         bool,
	sink_stopped: bool,
}

@(private)
Search_Path :: struct {
	items: [dynamic]query.Value,
}

@(private)
search_path_push_key :: proc(p: ^Search_Path, k: query.Value, index: int) -> bool {
	is_str := k.kind != .Absent && query.type_of(k) == .String
	v := k if is_str else query.int_value(i64(index))
	if _, err := append(&p.items, v); err != nil { return false }
	if is_str { p.items[len(p.items) - 1] = query.retain(k) }
	return true
}

@(private)
search_path_array :: proc(h: ^query.Heap, p: ^Search_Path) -> (res: query.Value, status: query.Status) {
	n := len(p.items) if p != nil else 0
	arr := query.make_array(h, n) or_return
	defer if status != .Ok { query.release(h, arr) }
	if p != nil {
		for it in p.items {
			query.append_owned(h, &arr, query.retain(it)) or_return
		}
	}
	return arr, .Ok
}

@(private = "file")
put_key :: #force_inline proc(h: ^query.Heap, o: ^query.Value, k: string, v: query.Value) -> query.Status {
	return query.object_put_fresh(h, o, query.text_borrowed(k), v)
}

@(private)
loc_object :: proc(ctx: ^Eval_Ctx, offset, line, col: int, format_name, file: string, has_length := false, length := 0) -> (res: query.Value, status: query.Status) {
	h := ctx.h
	obj := query.make_object(h, 6 if has_length else 5) or_return
	defer if status != .Ok { query.release(h, obj) }
	put_key(h, &obj, "offset", query.int_value(i64(offset))) or_return
	if line > 0 {
		put_key(h, &obj, "line", query.int_value(i64(line))) or_return
		put_key(h, &obj, "column", query.int_value(i64(col))) or_return
	}
	if len(format_name) > 0 {
		put_key(h, &obj, "format", query.text_value(h, format_name) or_return) or_return
	}
	if len(file) > 0 {
		put_key(h, &obj, "file", query.text_value(h, file) or_return) or_return
	}
	if has_length {
		put_key(h, &obj, "length", query.int_value(i64(length))) or_return
	}
	return obj, .Ok
}

@(private)
utf8_next_pos :: proc(s: string, pos: int) -> int {
	if pos < 0 { return 0 }
	if pos >= len(s) { return pos + 1 }
	_, size := utf8.decode_rune_in_string(s[pos:])
	return pos + (size if size > 0 else 1)
}

@(private)
parse_search_options :: proc(ctx: ^Eval_Ctx, opt_val: query.Value) -> (opts: Search_Options, status: query.Status) {
	h := ctx.h
	if opt_val.kind == .Absent || query.type_of(opt_val) == .Null { return opts, .Ok }
	if query.type_of(opt_val) != .Object { return opts, ctx_raise(ctx, "search options must be an object") }
	c := query.cursor_open(h, opt_val) or_return
	defer query.cursor_close(&c)
	for {
		ctx_step(ctx) or_return
		k, v, more, nst := query.cursor_next(h, &c)
		defer { query.release(h, k); query.release(h, v) }
		if nst != .Ok { return opts, nst }
		if !more { break }
		key := query.text_of(k) if query.type_of(k) == .String else ""
		bad := false
		switch key {
		case "scope":
			if query.type_of(v) != .String {
				bad = true
			} else {
				switch query.text_of(v) {
				case "text":   opts.scope, opts.has_scope = .Text, true
				case "source": opts.scope, opts.has_scope = .Source, true
				case "tree":   opts.scope, opts.has_scope = .Tree, true
				case:          return opts, ctx_raise(ctx, "search option 'scope' must be 'text', 'source', or 'tree'")
				}
			}
		case "max_matches":
			if v.kind == .Absent || !query.is_number(v) || query.is_nan_value(v) || !query.is_integer(v) {
				bad = true
			} else if iv, ok := query.as_i64(v); !ok || iv < 0 {
				bad = true
			} else {
				opts.has_max = true
				opts.max_matches = int(clamp(iv, 0, i64(max(int))))
			}
		case "overlap", "comments", "ignore_case":
			t := query.type_of(v)
			if t != .True && t != .False {
				bad = true
			} else {
				flag := t == .True
				switch key {
				case "overlap":     opts.overlap = flag
				case "comments":    opts.comments = flag
				case "ignore_case": opts.ignore_case = flag
				}
			}
		case:
			return opts, ctx_raise(ctx, "unknown search option '", key, "'")
		}
		if bad { return opts, ctx_raise(ctx, "invalid value for search option '", key, "'") }
	}
	return opts, .Ok
}

@(private)
resolve_search_pattern :: proc(ctx: ^Eval_Ctx, pat_val: query.Value, ignore_case: bool) -> (pat: Search_Pattern, status: query.Status) {
	if code, ok := is_pattern_marker(pat_val); ok {
		if code < 0 {
			idx := -code - 1
			if idx < 0 || idx >= len(ctx.prog.struct_patterns) { return pat, ctx_raise(ctx, "invalid structural pattern") }
			return {kind = .Structural, structural = ctx.prog.struct_patterns[idx]}, .Ok
		}
		if code >= len(ctx.prog.patterns) { return pat, ctx_raise(ctx, "invalid compiled pattern") }
		cp := &ctx.prog.patterns[code]
		if !valid_regex_flags(cp.flags_text) { return pat, ctx_raise(ctx, "invalid regex flag") }
		if cp.regex == nil { return pat, ctx_raise(ctx, "invalid compiled pattern") }
		pat.kind = .Regex if cp.kind == .Regex else .Glob
		pat.capture_types = cp.capture_types
		if ignore_case && !cp.flags.fold {
			flags := cp.flags
			flags.fold = true
			src_text := cp.pattern
			cache := ctx_regex_cache(ctx)
			if ctx.regex_cache_pinned == 0 { query.regex_cache_trim(cache) }
			pat.re = query.regex_compile(ctx.h, cache, query.text_borrowed(src_text), .Oniguruma, flags) or_return
			pat.cached = true
			return pat, .Ok
		}
		pat.re = cp.regex
		return pat, .Ok
	}
	if query.type_of(pat_val) == .String {
		return {kind = .Literal, literal = query.text_of(pat_val)}, .Ok
	}
	return pat, ctx_raise(ctx, "search pattern must be a pattern literal or string")
}

@(private)
Search_Hit_Proc :: #type proc(user: rawptr, s: string, lo, hi: int, re: ^regex.Regex, found: []int) -> (keep: bool, status: query.Status)

@(private)
run_text_matcher :: proc(ctx: ^Eval_Ctx, s: string, pat: Search_Pattern, overlap, ignore_case: bool, cb: Search_Hit_Proc, user: rawptr) -> (bool, query.Status) {
	h := ctx.h
	switch pat.kind {
	case .Structural:
		return true, .Ok
	case .Literal:
		needle := pat.literal
		if len(needle) == 0 { return true, .Ok }
		if !ignore_case {
			for pos := 0; pos + len(needle) <= len(s); {
				if st := ctx_step(ctx); st != .Ok { return false, st }
				rel := strings.index(s[pos:], needle)
				if rel < 0 { break }
				lo, hi := pos + rel, pos + rel + len(needle)
				keep, kst := cb(user, s, lo, hi, nil, nil)
				if kst != .Ok || !keep { return false, kst }
				pos = utf8_next_pos(s, lo) if overlap else hi
			}
		} else {
			for i := 0; i + len(needle) <= len(s); {
				if st := ctx_step(ctx); st != .Ok { return false, st }
				if strings.equal_fold(s[i:i + len(needle)], needle) {
					keep, kst := cb(user, s, i, i + len(needle), nil, nil)
					if kst != .Ok || !keep { return false, kst }
					i = utf8_next_pos(s, i) if overlap else i + len(needle)
				} else {
					i = utf8_next_pos(s, i)
				}
			}
		}
		return true, .Ok
	case .Regex, .Glob:
		re := pat.re
		if re == nil { return false, ctx_raise(ctx, "invalid compiled pattern") }
		width := 2 * max(1, len(regex.group_names(re)))
		stack_found: [128]int
		found, heap_found, ast := alloc_regex_found(h, width, stack_found[:])
		if ast != .Ok { return false, ast }
		defer if heap_found != nil { delete(heap_found, query.heap_allocator(h)) }
		for at := 0; at <= len(s); {
			if st := ctx_step(ctx); st != .Ok { return false, st }
			hit, hst := regex_search_typed(ctx, re, s, at, found, pat.capture_types, overlap)
			if hst != .Ok { return false, hst }
			if !hit { break }
			lo, hi := found[0], found[1]
			keep, kst := cb(user, s, lo, hi, re, found)
			if kst != .Ok || !keep { return false, kst }
			if pat.kind == .Glob { break }
			at = utf8_next_pos(s, lo) if overlap else (utf8_next_pos(s, hi) if hi == lo else hi)
		}
		return true, .Ok
	}
	return true, .Ok
}

// ---- Unified hit record builder and text/tree matchers

@(private)
Text_Scan_Mode :: enum u8 { Plain, Source, Leaf }

@(private)
Text_Hit_Scan :: struct {
	mode:           Text_Scan_Mode,
	ctx:            ^Eval_Ctx,
	st:             ^Search_State,
	sink:           Emit_Proc,
	user:           rawptr,
	path:           ^Search_Path,
	leaf:           query.Value,
	capture_types:  []Capture_Type,
	format_name:    string,
	file:           string,
	loc_ready:      bool,
	has_loc:        bool,
	loc_offset:     int,
	line_index:     tape.Line_Index,
	base_line:      int,
	base_col:       int,
	cp_walk:        query.Code_Walk,
	// Document-backed string source-offset mapping (for accurate raw byte/line/col inside escaped strings).
	doc_str_mapped: bool,
	doc_raw:        []u8,
	doc_src_slice:  string,
	doc_head:       int,
	doc_decodes:    bool,
	doc_style:      tape.Style,
	doc_fmt_name:   string,
	map_raw_pos:    int,
	map_dec_pos:    int,
}

@(private)
Tree_Walk_Ctx :: struct {
	ctx:         ^Eval_Ctx,
	st:          ^Search_State,
	pat:         Search_Pattern,
	pat_val:     query.Value,
	sink:        Emit_Proc,
	user:        rawptr,
	path:        ^Search_Path,
	depth:       int,
	text_mode:   bool,
	tree_mode:   bool,
	format_name: string,
	file:        string,
}

@(private)
emit_search_hit :: proc(
	ctx: ^Eval_Ctx, st: ^Search_State, sink: Emit_Proc, user: rawptr,
	kind: string, val, caps, node, loc: query.Value,
	path: ^Search_Path, include_path, has_span: bool, off, span_len: int,
) -> (keep_result: bool, status: query.Status) {
	h := ctx.h
	vo, co, lo := val, caps, loc
	defer {
		if vo.kind != .Absent { query.release(h, vo) }
		if co.kind != .Absent { query.release(h, co) }
		if lo.kind != .Absent { query.release(h, lo) }
	}
	rec, rst := query.make_object(h, 9)
	if rst != .Ok { return false, rst }
	handed_off := false
	defer if status != .Ok && !handed_off { query.release(h, rec) }
	if ps := put_key(h, &rec, "kind", query.text_borrowed(kind)); ps != .Ok { return false, ps }
	vt := vo; vo = query.ABSENT
	if ps := put_key(h, &rec, "value", vt); ps != .Ok { return false, ps }
	if node.kind != .Absent {
		if ps := put_key(h, &rec, "node", query.retain(node)); ps != .Ok { return false, ps }
	}
	if include_path {
		pv, pst := search_path_array(h, path)
		if pst != .Ok { return false, pst }
		if ps := put_key(h, &rec, "path", pv); ps != .Ok { return false, ps }
	}
	if has_span {
		if ps := put_key(h, &rec, "offset", query.int_value(i64(off))); ps != .Ok { return false, ps }
		if ps := put_key(h, &rec, "length", query.int_value(i64(span_len))); ps != .Ok { return false, ps }
	}
	ct := co; co = query.ABSENT
	if ps := put_key(h, &rec, "captures", ct); ps != .Ok { return false, ps }
	if lo.kind != .Absent {
		lt := lo; lo = query.ABSENT
		if ps := put_key(h, &rec, "loc", lt); ps != .Ok { return false, ps }
	}
	handed_off = true
	st.count += 1
	keep, kst := sink(user, rec)
	query.release(h, rec)
	if kst != .Ok { return false, kst }
	if !keep {
		st.sink_stopped = true
		return false, .Ok
	}
	if st.has_max && st.count >= st.max_matches {
		st.done = true
		return false, .Ok
	}
	return true, .Ok
}

@(private = "file")
fallback_loc :: proc(ctx: ^Eval_Ctx, format_name, file: string) -> (query.Value, query.Status) {
	if len(format_name) > 0 || len(file) > 0 {
		return loc_object(ctx, 0, 0, 0, format_name, file)
	}
	return query.NULL, .Ok
}

@(private = "file")
parse_hex_run :: proc "contextless" (raw: []u8, pos, count: int) -> (u32, bool) {
	if pos < 0 || pos + count > len(raw) { return 0, false }
	val: u32 = 0
	for i in 0 ..< count {
		b := raw[pos + i]
		d: u32
		switch {
		case b >= '0' && b <= '9': d = u32(b - '0')
		case b >= 'a' && b <= 'f': d = u32(b - 'a' + 10)
		case b >= 'A' && b <= 'F': d = u32(b - 'A' + 10)
		case: return 0, false
		}
		val = (val << 4) | d
	}
	return val, true
}

@(private = "file")
codepoint_utf8_len :: proc "contextless" (cp: u32) -> int {
	switch {
	case cp <= 0x7F:     return 1
	case cp <= 0x7FF:    return 2
	case cp <= 0xFFFF:   return 3
	case cp <= 0x10FFFF: return 4
	}
	return 3
}

@(private = "file")
skip_zero_len_continuation :: proc "contextless" (raw: []u8, ri: int, is_json5, is_toml: bool) -> int {
	p := ri
	for p + 1 < len(raw) && raw[p] == '\\' {
		esc := raw[p + 1]
		if esc == '\n' {
			if is_json5 { p += 2; continue }
			if is_toml {
				p += 2
				for p < len(raw) && (raw[p] == ' ' || raw[p] == '\t' || raw[p] == '\r' || raw[p] == '\n') { p += 1 }
				continue
			}
		} else if esc == '\r' {
			if is_json5 {
				p += 3 if p + 2 < len(raw) && raw[p + 2] == '\n' else 2
				continue
			}
			if is_toml {
				p += 3 if p + 2 < len(raw) && raw[p + 2] == '\n' else 2
				for p < len(raw) && (raw[p] == ' ' || raw[p] == '\t' || raw[p] == '\r' || raw[p] == '\n') { p += 1 }
				continue
			}
		} else if is_toml && (esc == ' ' || esc == '\t') {
			j := p + 1
			for j < len(raw) && (raw[j] == ' ' || raw[j] == '\t') { j += 1 }
			if j < len(raw) && (raw[j] == '\n' || raw[j] == '\r') {
				for j < len(raw) && (raw[j] == ' ' || raw[j] == '\t' || raw[j] == '\r' || raw[j] == '\n') { j += 1 }
				p = j
				continue
			}
		} else if is_json5 && esc == 0xE2 && p + 3 < len(raw) && raw[p + 2] == 0x80 && (raw[p + 3] == 0xA8 || raw[p + 3] == 0xA9) {
			p += 4
			continue
		}
		break
	}
	return p
}

// Maps an unescaped string byte offset `target_dec` back to the raw byte offset inside `sc.doc_raw`.
@(private = "file")
map_doc_string_offset :: proc(sc: ^Text_Hit_Scan, target_dec: int) -> (raw_off: int, ok: bool) {
	raw := sc.doc_raw
	if target_dec <= 0 {
		if !sc.doc_decodes { return 0, true }
		is_json5 := sc.doc_fmt_name == "json5"
		is_toml := sc.doc_fmt_name == "toml" || sc.doc_fmt_name == "toml-1.1"
		return skip_zero_len_continuation(raw, 0, is_json5, is_toml), true
	}
	if !sc.doc_decodes {
		return clamp(target_dec, 0, len(raw)), true
	}
	is_json := sc.doc_fmt_name == "json" || sc.doc_fmt_name == "jsonc" || sc.doc_fmt_name == "json5"
	is_json5 := sc.doc_fmt_name == "json5"
	is_toml := sc.doc_fmt_name == "toml" || sc.doc_fmt_name == "toml-1.1"
	is_yaml := sc.doc_fmt_name == "yaml" || sc.doc_fmt_name == "yaml-1.1"

	if is_yaml {
		// Multiline YAML quoted/block scalars fold indentation and line breaks; only map single-line quoted strings 1:1.
		if sc.doc_style != .Double && sc.doc_style != .Single { return 0, false }
		for b in raw {
			if b == '\n' || b == '\r' { return 0, false }
		}
		if sc.doc_style == .Single {
			ri, di := sc.map_raw_pos, sc.map_dec_pos
			if target_dec < di { ri, di = 0, 0 }
			for di < target_dec && ri < len(raw) {
				if raw[ri] == '\'' && ri + 1 < len(raw) && raw[ri + 1] == '\'' {
					ri += 2
				} else {
					ri += 1
				}
				di += 1
			}
			sc.map_raw_pos, sc.map_dec_pos = ri, di
			return ri, di == target_dec
		}
	} else if is_toml {
		if sc.doc_style == .Single || sc.doc_style == .Multiline_Single {
			ri, di := sc.map_raw_pos, sc.map_dec_pos
			if target_dec < di { ri, di = 0, 0 }
			for di < target_dec && ri < len(raw) {
				if raw[ri] == '\r' && ri + 1 < len(raw) && raw[ri + 1] == '\n' {
					ri += 2
				} else {
					ri += 1
				}
				di += 1
			}
			sc.map_raw_pos, sc.map_dec_pos = ri, di
			return ri, di == target_dec
		}
		if sc.doc_style != .Double && sc.doc_style != .Multiline_Double { return 0, false }
	} else if !is_json {
		return 0, false
	}

	ri, di := sc.map_raw_pos, sc.map_dec_pos
	if target_dec < di { ri, di = 0, 0 }
	for di < target_dec && ri < len(raw) {
		b := raw[ri]
		if b != '\\' {
			if is_toml && b == '\r' && ri + 1 < len(raw) && raw[ri + 1] == '\n' {
				ri += 2
				di += 1
				continue
			}
			ri += 1
			di += 1
			continue
		}
		if ri + 1 >= len(raw) { return 0, false }
		esc_start := ri
		esc := raw[ri + 1]
		switch esc {
		case '"', '\'', '\\', '/', 'b', 'f', 'n', 'r', 't', 'v', '0', 'a', 'e', ' ':
			ri += 2
			di += 1
		case 'N', '_':
			ri += 2
			di += 2 if is_yaml else 1
		case 'L', 'P':
			ri += 2
			di += 3 if is_yaml else 1
		case 'x':
			cp, hok := parse_hex_run(raw, ri + 2, 2)
			if !hok { return 0, false }
			ri += 4
			di += codepoint_utf8_len(cp)
		case 'u':
			cp, hok := parse_hex_run(raw, ri + 2, 4)
			if !hok { return 0, false }
			ri += 6
			if cp >= 0xD800 && cp <= 0xDBFF && ri + 6 <= len(raw) && raw[ri] == '\\' && raw[ri + 1] == 'u' {
				if lo_cp, lok := parse_hex_run(raw, ri + 2, 4); lok && lo_cp >= 0xDC00 && lo_cp <= 0xDFFF {
					cp = 0x10000 + ((cp - 0xD800) << 10) + (lo_cp - 0xDC00)
					ri += 6
				}
			}
			di += codepoint_utf8_len(cp)
		case 'U':
			cp, hok := parse_hex_run(raw, ri + 2, 8)
			if !hok { return 0, false }
			ri += 10
			di += codepoint_utf8_len(cp)
		case '\n', '\r', '\t':
			next_ri := skip_zero_len_continuation(raw, ri, is_json5, is_toml)
			if next_ri == ri { return 0, false }
			ri = next_ri
		case:
			if is_json5 {
				next_ri := skip_zero_len_continuation(raw, ri, is_json5, is_toml)
				if next_ri != ri {
					ri = next_ri
				} else {
					ri += 2
					di += 1
				}
			} else {
				return 0, false
			}
		}
		if di > target_dec {
			// Match landed inside a multi-byte escape; anchor at the escape's start.
			sc.map_raw_pos, sc.map_dec_pos = 0, 0
			return esc_start, true
		}
	}
	if di != target_dec { return 0, false }
	ri = skip_zero_len_continuation(raw, ri, is_json5, is_toml)
	sc.map_raw_pos, sc.map_dec_pos = ri, di
	return ri, true
}

@(private)
value_doc_and_index :: #force_inline proc "contextless" (v: query.Value) -> (doc: ^tape.Document, idx: ^tape.Doc_Index, at: tape.Node_Index, ok: bool) {
	doc, at, ok = query.value_origin_doc(v)
	if !ok || doc == nil { return nil, nil, tape.NO_NODE, false }
	d := container_of(doc, query.Doc_Block, "doc")
	return doc, &d.index, at, true
}

@(private = "file")
init_text_hit_loc :: proc(h: ^query.Heap, sc: ^Text_Hit_Scan) {
	sc.loc_ready = true
	place, pok := query.value_place(h, sc.leaf)
	if !pok || !place.ok { return }
	sc.has_loc = true
	sc.loc_offset = int(place.byte)
	sc.base_line = int(place.line) if place.line > 0 else 1
	sc.base_col = int(place.col) if place.col > 0 else 1
	if sc.mode == .Source { return }
	doc, idx, at, dok := value_doc_and_index(sc.leaf)
	if !dok || uint(at) >= uint(len(doc.nodes)) || len(doc.src) == 0 || .Held in doc.flags {
		return
	}
	if doc.format != nil && .Binary in doc.format.caps { return }
	t := doc.nodes[at]
	if (t.kind != .String && t.kind != .Plain) || t.spelling & tape.SPELLING_PLACED != 0 {
		return
	}
	if t.lo > u64(len(doc.src)) || u64(t.n) > u64(len(doc.src)) - t.lo {
		return
	}
	head: u8 = 0
	if doc.format != nil && doc.format.bounds != nil {
		head, _ = doc.format.bounds(doc.src, t)
	}
	node_off := t.lo - u64(head) if u64(head) <= t.lo else 0
	origin_byte := doc.ext.origin.byte if doc.ext != nil else 0
	if place.byte != origin_byte + node_off {
		tp := tape.place_at(doc, idx, t.lo)
		if !tp.ok { return }
		node_off = t.lo
		sc.loc_offset = int(tp.byte)
		sc.base_line = int(tp.line) if tp.line > 0 else 1
		sc.base_col = int(tp.col) if tp.col > 0 else 1
	}
	sc.doc_str_mapped = true
	sc.doc_raw = doc.src[t.lo : t.lo + u64(t.n)]
	sc.doc_src_slice = string(doc.src[node_off : t.lo + u64(t.n)])
	sc.doc_head = int(t.lo - node_off)
	sc.doc_decodes = tape.text_decodes(t)
	sc.doc_style = tape.style(doc, at)
	sc.doc_fmt_name = doc.format.name if doc.format != nil else ""
}

@(private)
emit_text_hit :: proc(raw: rawptr, s: string, lo, hi: int, re: ^regex.Regex, found: []int) -> (keep_result: bool, status: query.Status) {
	sc := (^Text_Hit_Scan)(raw)
	ctx := sc.ctx
	h := ctx.h
	if sc.st.has_max && sc.st.count >= sc.st.max_matches {
		sc.st.done = true
		return false, .Ok
	}
	val, vst := query.text_value(h, s[lo:hi])
	if vst != .Ok { return false, vst }
	caps: query.Value
	cst: query.Status
	if re != nil {
		caps, cst = captures_object(ctx, re, s, found, sc.capture_types)
	} else {
		caps, cst = query.make_object(h, 0)
	}
	if cst != .Ok { query.release(h, val); return false, cst }
	off, span_len := lo, hi - lo
	if sc.mode != .Source {
		off = query.code_points_before(&sc.cp_walk, s, lo)
		span_len = query.code_points_before(&sc.cp_walk, s, hi) - off
	}
	if !sc.loc_ready {
		init_text_hit_loc(h, sc)
	}
	loc: query.Value = query.ABSENT
	if sc.has_loc {
		base_line := u64(sc.base_line) if sc.base_line > 0 else u64(1)
		base_col := sc.base_col if sc.base_col > 0 else 1
		src_str: string
		rel, byte_off: int
		if sc.doc_str_mapped {
			if raw_off, mok := map_doc_string_offset(sc, lo); mok {
				rel = sc.doc_head + raw_off
			} else {
				safe_off := min(lo, len(sc.doc_raw))
				for safe_off > 0 && (sc.doc_raw[safe_off] & 0xC0) == 0x80 { safe_off -= 1 }
				rel = sc.doc_head + safe_off
			}
			src_str = sc.doc_src_slice
			byte_off = sc.loc_offset + rel
		} else {
			src_str = s
			rel = lo
			byte_off = sc.loc_offset if sc.mode == .Leaf else sc.loc_offset + lo
		}
		pl := tape.offset_place(transmute([]u8)src_str, &sc.line_index, u64(clamp(rel, 0, len(src_str))), u64(sc.loc_offset), base_line, query.heap_allocator(h))
		line := int(pl.line)
		col := int(pl.col) + (base_col - 1 if pl.line == base_line else 0)
		lv, lst := loc_object(ctx, byte_off, line, col, sc.format_name, sc.file)
		if lst != .Ok { query.release(h, val); query.release(h, caps); return false, lst }
		loc = lv
	} else if sc.mode == .Leaf {
		lv, lst := fallback_loc(ctx, sc.format_name, sc.file)
		if lst != .Ok { query.release(h, val); query.release(h, caps); return false, lst }
		loc = lv
	}
	node := sc.leaf if sc.mode == .Leaf else query.ABSENT
	return emit_search_hit(ctx, sc.st, sc.sink, sc.user, "text", val, caps, node, loc, sc.path, sc.mode != .Source, true, off, span_len)
}

@(private)
caps_object_from_caps :: proc(ctx: ^Eval_Ctx, caps: ^Pattern_Caps) -> (res: query.Value, status: query.Status) {
	h := ctx.h
	obj := query.make_object(h, len(caps.items)) or_return
	defer if status != .Ok { query.release(h, obj) }
	for it in caps.items {
		kv := query.text_value(h, it.name) or_return
		val := query.retain(it.value)
		if val.kind == .Absent { val = query.NULL }
		query.object_put(h, &obj, kv, val) or_return
	}
	return obj, .Ok
}

@(private)
emit_node_match_record :: proc(wc: ^Tree_Walk_Ctx, v: query.Value, caps: ^Pattern_Caps) -> (keep_result: bool, status: query.Status) {
	ctx := wc.ctx
	h := ctx.h
	if wc.st.has_max && wc.st.count >= wc.st.max_matches {
		wc.st.done = true
		return false, .Ok
	}
	caps_obj, cst := caps_object_from_caps(ctx, caps)
	if cst != .Ok { return false, cst }
	loc: query.Value
	lst: query.Status
	if place, pok := query.value_place(h, v); pok && place.ok {
		loc, lst = loc_object(ctx, int(place.byte), int(place.line), int(place.col), wc.format_name, wc.file)
	} else {
		loc, lst = fallback_loc(ctx, wc.format_name, wc.file)
	}
	if lst != .Ok { query.release(h, caps_obj); return false, lst }
	return emit_search_hit(ctx, wc.st, wc.sink, wc.user, "node", query.retain(v), caps_obj, query.ABSENT, loc, wc.path, true, false, 0, 0)
}

@(private)
make_leaf_scan :: proc(wc: ^Tree_Walk_Ctx, leaf: query.Value) -> Text_Hit_Scan {
	return {mode = .Leaf, ctx = wc.ctx, st = wc.st, sink = wc.sink, user = wc.user, path = wc.path, leaf = leaf, capture_types = wc.pat.capture_types, format_name = wc.format_name, file = wc.file}
}

// Byte offset immediately past the closing token (or last leaf) of `at` in `doc`.
@(private)
tape_node_end :: proc(doc: ^tape.Document, at: tape.Node_Index) -> u64 {
	return tape.node_end(doc, at)
}

@(private)
tree_matches_comments :: proc(wc: ^Tree_Walk_Ctx, v: query.Value, after_children: bool) -> (bool, query.Status) {
	if !wc.st.comments { return true, .Ok }
	ctx := wc.ctx
	h := ctx.h
	// Prefer direct document facts so trailing comments can be ordered after the node's subtree.
	if doc, idx, at, dok := value_doc_and_index(v); dok && uint(at) < uint(len(doc.nodes)) {
		node_start := doc.nodes[at].lo
		subtree_end := tape.node_end(doc, at)
		for f in tape.facts_of(doc, at) {
			if f.kind != .Comment && f.kind != .Comment_Inline && f.kind != .Comment_Foot { continue }
			if wc.st.done { return true, .Ok }
			if st := ctx_step(ctx); st != .Ok { return false, st }
			post := f.kind == .Comment_Foot || (f.lo >= subtree_end && f.lo >= node_start)
			if post != after_children { continue }
			body := string(tape.fact_body(doc, f))
			if tape.fact_lead(f.spelling) > 0 && len(body) > 0 && body[0] == ' ' { body = body[1:] }
			if tape.fact_tail(f.spelling) > 0 && len(body) > 0 && body[len(body) - 1] == ' ' { body = body[:len(body) - 1] }
			leaf, vst := query.text_value(h, body)
			if vst != .Ok { return false, vst }
			defer query.release(h, leaf)
			place := tape.place_at(doc, idx, f.lo)
			ls := make_leaf_scan(wc, leaf)
			defer tape.destroy_line_index(&ls.line_index)
			ls.loc_ready, ls.has_loc, ls.loc_offset = true, place.ok, int(place.byte)
			ls.base_line = int(place.line) if place.line > 0 else 1
			ls.base_col = int(place.col) if place.col > 0 else 1
			keep, kst := run_text_matcher(ctx, query.text_of(leaf), wc.pat, wc.st.overlap, wc.st.ignore_case, emit_text_hit, &ls)
			if kst != .Ok || !keep { return false, kst }
		}
		return true, .Ok
	}
	for nm in ([3]string{"comment", "comment_inline", "comment_foot"}) {
		if (nm == "comment_foot") != after_children { continue }
		cv, cst := sq_fact_read(ctx, v, nm, false)
		if cst != .Ok { return false, cst }
		defer query.release(h, cv)
		if query.type_of(cv) != .Array { continue }
		for i in 0 ..< query.length_of(h, cv) {
			if wc.st.done { return true, .Ok }
			if st := ctx_step(ctx); st != .Ok { return false, st }
			elem, est := query.element(h, cv, i)
			if est != .Ok { return false, est }
			defer query.release(h, elem)
			if query.type_of(elem) != .String { continue }
			ls := make_leaf_scan(wc, elem)
			defer tape.destroy_line_index(&ls.line_index)
			keep, kst := run_text_matcher(ctx, query.text_of(elem), wc.pat, wc.st.overlap, wc.st.ignore_case, emit_text_hit, &ls)
			if kst != .Ok || !keep { return false, kst }
		}
	}
	return true, .Ok
}

@(private)
tree_walk_value :: proc(wc: ^Tree_Walk_Ctx, v: query.Value) -> (bool, query.Status) {
	ctx := wc.ctx
	h := ctx.h
	if wc.st.done { return true, .Ok }
	if st := ctx_step(ctx); st != .Ok { return false, st }
	if wc.depth > ctx.max_depth { return false, query.fail(h, .Depth, .None) }
	if wc.text_mode && wc.st.comments {
		keep, cst := tree_matches_comments(wc, v, false)
		if cst != .Ok || !keep { return false, cst }
		if wc.st.done { return true, .Ok }
	}
	vt := query.type_of(v)
	if wc.text_mode {
		if vt == .String && wc.pat.kind != .Structural {
			ls := make_leaf_scan(wc, v)
			defer tape.destroy_line_index(&ls.line_index)
			keep, kst := run_text_matcher(ctx, query.text_of(v), wc.pat, wc.st.overlap, wc.st.ignore_case, emit_text_hit, &ls)
			if kst != .Ok || !keep { return false, kst }
			if wc.st.done { return true, .Ok }
		}
	} else if wc.tree_mode && (wc.pat.kind == .Structural || vt == .String) {
		caps: Pattern_Caps
		pattern_caps_init(&caps, h)
		defer pattern_caps_destroy(h, &caps)
		hit: bool
		hst: query.Status
		if wc.pat.kind == .Structural {
			hit, hst = match_pattern(ctx, wc.pat.structural, v, 0, false, &caps)
		} else if wc.pat.kind == .Regex || wc.pat.kind == .Glob {
			re := wc.pat.re
			if re == nil { return false, ctx_raise(ctx, "invalid compiled pattern") }
			s := query.text_of(v)
			names := regex.group_names(re)
			found_stack: [64]int
			found, found_heap, ast := alloc_regex_found(h, max(2, 2 * len(names)), found_stack[:])
			if ast != .Ok { return false, ast }
			defer if found_heap != nil { delete(found_heap, query.heap_allocator(h)) }
			hit, hst = regex_search_typed(ctx, re, s, 0, found, wc.pat.capture_types)
			if hst == .Ok && hit {
				hst = collect_regex_captures(ctx, names, s, found, wc.pat.capture_types, &caps)
			}
		} else if wc.pat.kind == .Literal {
			s := query.text_of(v)
			needle := wc.pat.literal
			if !wc.st.ignore_case {
				hit = strings.contains(s, needle)
			} else if len(needle) == 0 {
				hit = true
			} else {
				for i := 0; i + len(needle) <= len(s); i = utf8_next_pos(s, i) {
					if sst := ctx_step(ctx); sst != .Ok { return false, sst }
					if strings.equal_fold(s[i:i + len(needle)], needle) {
						hit = true
						break
					}
				}
			}
		} else {
			hit, hst = match_pattern_value(ctx, wc.pat_val, v, &caps)
		}
		if hst != .Ok { return false, hst }
		if hit {
			keep, kst := emit_node_match_record(wc, v, &caps)
			if kst != .Ok || !keep { return false, kst }
			if wc.st.done { return true, .Ok }
		}
	}

	if vt == .Array || vt == .Object {
		c, cst := query.cursor_open(h, v)
		if cst != .Ok { return false, cst }
		defer query.cursor_close(&c)
		for idx := 0; ; idx += 1 {
			if wc.st.done { return true, .Ok }
			if st := ctx_step(ctx); st != .Ok { return false, st }
			k, x, more, nst := query.cursor_next(h, &c)
			if nst != .Ok { query.release(h, k); query.release(h, x); return false, nst }
			if !more { query.release(h, k); query.release(h, x); break }
			pushed := search_path_push_key(wc.path, k, idx)
			query.release(h, k)
			if !pushed { query.release(h, x); return false, query.fail_memory(h) }
			wc.depth += 1
			keep, wst := tree_walk_value(wc, x)
			wc.depth -= 1
			query.release(h, x)
			query.release(h, pop(&wc.path.items))
			if wst != .Ok || !keep { return false, wst }
		}
	}
	if wc.text_mode && wc.st.comments && !wc.st.done {
		keep, cst := tree_matches_comments(wc, v, true)
		if cst != .Ok || !keep { return false, cst }
	}
	return true, .Ok
}

@(private)
run_tree_search :: proc(
	ctx: ^Eval_Ctx, st: ^Search_State, pat: Search_Pattern, pat_val: query.Value,
	sink: Emit_Proc, user: rawptr, format_name: string, subject: query.Value, tree_mode: bool,
) -> (bool, query.Status) {
	path: Search_Path
	path.items.allocator = query.heap_allocator(ctx.h)
	defer {
		for it in path.items { query.release(ctx.h, it) }
		delete(path.items)
	}
	subj_doc, _, subj_dok := query.value_origin_doc(subject)
	wc := Tree_Walk_Ctx{
		ctx = ctx, st = st, pat = pat, pat_val = pat_val,
		sink = sink, user = user, path = &path,
		text_mode = !tree_mode, tree_mode = tree_mode,
		format_name = format_name, file = resolve_doc_file(ctx, subj_doc if subj_dok else nil),
	}
	return tree_walk_value(&wc, subject)
}

@(private)
scan_source_string :: proc(ctx: ^Eval_Ctx, s: string, doc: ^tape.Document, st: ^Search_State, pat: Search_Pattern, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	ss := Text_Hit_Scan{
		mode = .Source, ctx = ctx, st = st, sink = sink, user = user,
		capture_types = pat.capture_types,
		format_name = doc.format.name if doc != nil && doc.format != nil else "",
		file = resolve_doc_file(ctx, doc), loc_ready = true, has_loc = true, base_line = 1, base_col = 1,
	}
	defer tape.destroy_line_index(&ss.line_index)
	return run_text_matcher(ctx, s, pat, st.overlap, st.ignore_case, emit_text_hit, &ss)
}

@(private = "file")
pointer_len_eq :: proc(s, other: string) -> bool {
	return len(s) == len(other) && (len(s) == 0 || raw_data(s) == raw_data(other))
}

@(private = "file")
non_binary_doc :: proc(v: query.Value) -> (^tape.Document, bool) {
	d, _, ok := query.value_origin_doc(v)
	if !ok || d == nil || (d.format != nil && .Binary in d.format.caps) { return nil, false }
	return d, true
}

@(private = "file")
raw_doc_slice :: proc(v: query.Value) -> (slice_s: string, doc: ^tape.Document, ok: bool) {
	d, at, dok := query.value_origin_doc(v)
	if !dok || d == nil || (d.format != nil && .Binary in d.format.caps) { return "", nil, false }
	slice_s = string(d.src)
	if lo, hi, sok := tape.node_raw_span(d, at); sok && lo <= hi && hi <= u64(len(d.src)) {
		slice_s = string(d.src[lo:hi])
	}
	return slice_s, d if slice_s == string(d.src) else nil, true
}

// Returns the raw source text and owning document (when known) if `v` is a document-backed value.
@(private)
raw_source_of :: proc(ctx: ^Eval_Ctx, v: query.Value) -> (src: string, doc: ^tape.Document, ok: bool) {
	if v.kind == .Absent { return "", nil, false }
	if query.type_of(v) != .String {
		d, dok := non_binary_doc(v)
		if !dok { return "", nil, false }
		return string(d.src), d, true
	}
	s := query.text_of(v)
	if v.mark == SQ_RAW_SOURCE_MARK {
		if d, dok := non_binary_doc(ctx.opts.input); dok && s == string(d.src) { return s, d, true }
		if len(ctx.opts.raw_source) > 0 && s == ctx.opts.raw_source {
			d, _, dok := query.value_origin_doc(ctx.opts.input)
			return s, d if dok else nil, true
		}
		return s, nil, true
	}
	if len(ctx.opts.raw_source) > 0 && pointer_len_eq(s, ctx.opts.raw_source) {
		d, _, dok := query.value_origin_doc(ctx.opts.input)
		return s, d if dok else nil, true
	}
	if d, _, dok := query.value_origin_doc(v); dok && d != nil {
		if d.format != nil && .Binary in d.format.caps { return "", nil, false }
		if pointer_len_eq(s, string(d.src)) { return string(d.src), d, true }
		return "", nil, false
	}
	if d, dok := non_binary_doc(ctx.opts.input); dok && pointer_len_eq(s, string(d.src)) {
		return string(d.src), d, true
	}
	return "", nil, false
}

@(private = "file")
is_raw_input_expr :: #force_inline proc "contextless" (e: ^Expr) -> bool {
	return e != nil && e.kind == .Call && e.call_is_builtin && e.call_builtin == .Raw && len(e.args) == 1 && sq_is_input_ident(e.args[0])
}

@(private = "file")
raw_input_borrowed :: proc(ctx: ^Eval_Ctx) -> (raw_s: string, raw_doc: ^tape.Document, ok: bool) {
	if len(ctx.opts.raw_source) > 0 {
		d, _, dok := query.value_origin_doc(ctx.opts.input)
		if dok && d != nil && d.format != nil && .Binary in d.format.caps { return "", nil, false }
		return ctx.opts.raw_source, d if dok else nil, true
	}
	if ctx.opts.input.kind == .String {
		return query.text_of(ctx.opts.input), nil, true
	}
	return raw_doc_slice(ctx.opts.input)
}

@(private)
eval_search_sequence :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if len(e.args) < 2 { return false, ctx_raise(ctx, "search requires subject and pattern") }
	if is_raw_input_expr(e.args[0]) {
		if raw_s, raw_doc, ok := raw_input_borrowed(ctx); ok {
			return eval_search_with_subject(ctx, query.ABSENT, e, sink, user, has_borrowed_raw = true, borrowed_raw_s = raw_s, borrowed_raw_doc = raw_doc)
		}
	}
	subject, sst := eval_arg_collected(ctx, e.args[0])
	if sst != .Ok { return false, sst }
	defer query.release(ctx.h, subject)
	return eval_search_with_subject(ctx, subject, e, sink, user)
}

@(private)
eval_search_with_subject :: proc(
	ctx: ^Eval_Ctx,
	subject: query.Value,
	e: ^Expr,
	sink: Emit_Proc,
	user: rawptr,
	has_borrowed_raw := false,
	borrowed_raw_s := "",
	borrowed_raw_doc: ^tape.Document = nil,
) -> (bool, query.Status) {
	h := ctx.h
	if len(e.args) < 2 { return false, ctx_raise(ctx, "search requires subject and pattern") }
	if !has_borrowed_raw && subject.kind == .Absent { return false, ctx_raise(ctx, "search subject cannot be absent") }
	opts: Search_Options
	if len(e.args) >= 3 && e.args[2] != nil {
		opt_val, ost := eval_value_expr(ctx, e.args[2])
		if ost != .Ok { return false, ost }
		defer query.release(h, opt_val)
		po, pst := parse_search_options(ctx, opt_val)
		if pst != .Ok { return false, pst }
		opts = po
	}
	pat_val, pst := eval_value_expr(ctx, e.args[1])
	if pst != .Ok { return false, pst }
	defer query.release(h, pat_val)
	if pat_val.kind == .Absent { return false, ctx_raise(ctx, "search pattern cannot be absent") }
	pat, rpst := resolve_search_pattern(ctx, pat_val, opts.ignore_case)
	if rpst != .Ok { return false, rpst }
	if pat.cached { ctx.regex_cache_pinned += 1 }
	defer if pat.cached { ctx.regex_cache_pinned -= 1 }

	st := Search_State{opts = opts}
	scope := opts.scope if opts.has_scope else (.Tree if pat.kind == .Structural else .Text)

	format_name := ""
	if has_borrowed_raw {
		if borrowed_raw_doc != nil && borrowed_raw_doc.format != nil {
			format_name = borrowed_raw_doc.format.name
		} else if d2, _, dok2 := query.value_origin_doc(ctx.opts.input); dok2 && d2 != nil && d2.format != nil {
			format_name = d2.format.name
		}
	} else if d, _, dok := query.value_origin_doc(subject); dok && d != nil && d.format != nil {
		format_name = d.format.name
	} else if d2, _, dok2 := query.value_origin_doc(ctx.opts.input); dok2 && d2 != nil && d2.format != nil {
		format_name = d2.format.name
	}

	keep: bool
	rstatus: query.Status
	if has_borrowed_raw {
		if scope == .Source || pat.kind != .Structural {
			keep, rstatus = scan_source_string(ctx, borrowed_raw_s, borrowed_raw_doc, &st, pat, sink, user)
		} else {
			subj, svst := query.text_value(h, borrowed_raw_s)
			if svst != .Ok { return false, svst }
			subj.mark = SQ_RAW_SOURCE_MARK
			defer query.release(h, subj)
			keep, rstatus = run_tree_search(ctx, &st, pat, pat_val, sink, user, format_name, subj, tree_mode = true)
		}
	} else if query.type_of(subject) == .String {
		s := query.text_of(subject)
		handled := false
		if scope == .Source || pat.kind != .Structural {
			if raw_s, raw_doc, is_raw := raw_source_of(ctx, subject); is_raw {
				keep, rstatus = scan_source_string(ctx, raw_s, raw_doc, &st, pat, sink, user)
				handled = true
			} else if scope == .Source {
				if d, _, dok := query.value_origin_doc(subject); dok && d != nil && d.format != nil && .Binary in d.format.caps {
					return false, ctx_raise(ctx, "search scope 'source' requires a document-backed value")
				}
				keep, rstatus = scan_source_string(ctx, s, nil, &st, pat, sink, user)
				handled = true
			}
		}
		if !handled {
			if pat.kind == .Structural {
				keep, rstatus = run_tree_search(ctx, &st, pat, pat_val, sink, user, format_name, subject, tree_mode = true)
			} else {
				subj_doc, _, subj_dok := query.value_origin_doc(subject)
				ps := Text_Hit_Scan{
					mode = .Plain, ctx = ctx, st = &st, sink = sink, user = user,
					leaf = subject,
					capture_types = pat.capture_types,
					format_name = format_name, file = resolve_doc_file(ctx, subj_doc if subj_dok else nil),
					base_line = 1, base_col = 1,
				}
				defer tape.destroy_line_index(&ps.line_index)
				keep, rstatus = run_text_matcher(ctx, s, pat, st.overlap, st.ignore_case, emit_text_hit, &ps)
			}
		}
	} else if scope == .Source {
		src, doc, ok := raw_source_of(ctx, subject)
		if !ok { return false, ctx_raise(ctx, "search scope 'source' requires a document-backed value") }
		keep, rstatus = scan_source_string(ctx, src, doc, &st, pat, sink, user)
	} else {
		keep, rstatus = run_tree_search(ctx, &st, pat, pat_val, sink, user, format_name, subject, tree_mode = scope == .Tree || pat.kind == .Structural)
	}
	if rstatus != .Ok { return false, rstatus }
	if st.sink_stopped { return false, .Ok }
	if st.done { return true, .Ok }
	return keep, .Ok
}

// ---- raw(v) and text(v)

@(private = "file")
make_raw_text :: proc(h: ^query.Heap, s: string) -> (query.Value, query.Status) {
	v, st := query.text_value(h, s)
	if st != .Ok { return query.ABSENT, st }
	v.mark = SQ_RAW_SOURCE_MARK
	return v, .Ok
}

@(private)
raw_input_builtin :: proc(ctx: ^Eval_Ctx) -> (query.Value, query.Status) {
	if s, _, ok := raw_input_borrowed(ctx); ok { return make_raw_text(ctx.h, s) }
	return query.ABSENT, .Ok
}

@(private)
raw_builtin :: proc(ctx: ^Eval_Ctx, x: query.Value) -> (query.Value, query.Status) {
	if x.kind == .Absent { return query.ABSENT, .Ok }
	if s, _, ok := raw_doc_slice(x); ok { return make_raw_text(ctx.h, s) }
	inp := ctx.opts.input
	inp_is_heap_ref := inp.kind == .Node || inp.kind == .Overlay || inp.kind == .Array || inp.kind == .Object || ((inp.kind == .String || inp.kind == .Bytes) && inp.held)
	if (inp_is_heap_ref || inp.kind == .String) && x.kind == inp.kind && x.n == inp.n && x.p == inp.p && x.held == inp.held && x.mark == inp.mark {
		return raw_input_builtin(ctx)
	}
	return query.ABSENT, .Ok
}

@(private)
collect_plain_text :: proc(ctx: ^Eval_Ctx, v: query.Value, out: ^[dynamic]u8, have: ^bool, depth: int) -> query.Status {
	h := ctx.h
	if depth > ctx.max_depth { return query.fail(h, .Depth, .None) }
	if v.kind == .Absent { return .Ok }
	if d, _, dok := query.value_origin_doc(v); dok && d != nil && d.format != nil && .Attribute in d.format.facts {
		cv := query.fact_read(h, v, .Content) or_return
		defer query.release(h, cv)
		if query.is_text(cv) {
			if have^ && !append_text_raw(out, "\n") { return query.fail_memory(h) }
			have^ = true
			return .Ok if append_text_raw(out, query.text_of(cv)) else query.fail_memory(h)
		}
	}
	t := query.type_of(v)
	if t == .Array || t == .Object {
		c := query.cursor_open(h, v) or_return
		defer query.cursor_close(&c)
		for {
			ctx_step(ctx) or_return
			k, x, more, nst := query.cursor_next(h, &c)
			query.release(h, k)
			if nst != .Ok || !more { query.release(h, x); return nst }
			est := collect_plain_text(ctx, x, out, have, depth + 1)
			query.release(h, x)
			if est != .Ok { return est }
		}
	}
	if have^ && !append_text_raw(out, "\n") { return query.fail_memory(h) }
	have^ = true
	if t == .String {
		return .Ok if append_text_raw(out, query.text_of(v)) else query.fail_memory(h)
	}
	if t == .Bytes {
		lossy := query.text_lossy(h, query.bytes_of(v)) or_return
		defer query.release(h, lossy)
		return .Ok if append_text_raw(out, query.text_of(lossy)) else query.fail_memory(h)
	}
	ok, ts := scalar_text_to_buffer(ctx, out, v)
	if ts != .Ok { return ts }
	return .Ok if ok else ctx_raise(ctx, "value has no text projection")
}

@(private)
text_builtin :: proc(ctx: ^Eval_Ctx, x: query.Value) -> (query.Value, query.Status) {
	h := ctx.h
	if x.kind == .Absent { return query.ABSENT, .Ok }
	out, oerr := make([dynamic]u8, 0, 32, query.heap_allocator(h))
	if oerr != nil { return query.NULL, query.fail_memory(h) }
	defer delete(out)
	have := false
	if st := collect_plain_text(ctx, x, &out, &have, 0); st != .Ok { return query.NULL, st }
	return query.text_value(h, string(out[:]))
}
