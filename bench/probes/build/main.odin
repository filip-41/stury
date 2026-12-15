package build_probe

import "base:runtime"
import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

BUILD_OBJ_COUNT :: 512
FIND_OBJ_COUNT :: 1024
RING_OBJ_COUNT :: 512
SCAN_ITEMS :: 1024
MULTI_ITEMS :: 512
TAB_ROWS :: 2048
TAB_COLS :: 4
QUERY_DEPTS :: 32
REC_COUNT :: 128
REC_BATCH :: 32

@(rodata)
MOCK_RULES := tape.Rules{format = "mock"}

@(rodata)
MOCK_FMT := tape.Format{
	name      = "mock",
	dups      = .Last,
	caps      = {.Rewalk},
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	same_text = mock_same,
	key_hash  = mock_hash,
}

mock_bounds :: proc "contextless" (_: []u8, _: tape.Token) -> (u8, u8) { return 0, 0 }
mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int { return int(t.n) }
mock_bound :: proc "contextless" (src: []u8, _: u64) -> u64 { return u64(len(src)) * 2 + 4 }
no_finish :: proc(_: ^tape.Document, _: tape.Options, _: ^tape.Rules) -> tape.Error { return nil }

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return string(raw), true
	}
	if len(buf) < len(raw) {
		return "", false
	}
	w := 0
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '\\' && i + 1 < len(raw) {
			i += 1
		}
		buf[w] = raw[i]
		w += 1
	}
	return string(buf[:w]), true
}

mock_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return tape.text_hash(src[t.lo:][:t.n], seed)
	}
	buf: [256]u8 = ---
	if s, ok := mock_decode(src, t, buf[:], nil); ok {
		return tape.text_hash(transmute([]u8)s, seed)
	}
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

mock_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if (t.spelling | o.spelling) & tape.SPELLING_DECODE == 0 {
		return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	ba, bb: [256]u8 = ---, ---
	sa, oka := mock_decode(src, t, ba[:], nil)
	sb, okb := mock_decode(other, o, bb[:], nil)
	return oka && okb && sa == sb
}

// Pre-generated flat token stream with O(1) container skip links so walks spend CPU in `build`, not parsing.
Token_Stream :: struct {
	src:    [dynamic]u8,
	tokens: [dynamic]tape.Token,
	skip:   [dynamic]u32,
}

stream_destroy :: proc(st: ^Token_Stream) {
	delete(st.src)
	delete(st.tokens)
	delete(st.skip)
}

stream_open :: proc(st: ^Token_Stream, kind: tape.Kind) -> u32 {
	lo := u64(len(st.src))
	append(&st.src, u8('{') if kind == .Object else u8('['))
	idx := u32(len(st.tokens))
	append(&st.tokens, tape.Token{lo = lo, n = 1, kind = kind, role = .Value})
	append(&st.skip, 0)
	return idx
}

stream_close :: proc(st: ^Token_Stream, open_idx: u32, ch: u8) {
	lo := u64(len(st.src))
	append(&st.src, ch)
	end_idx := u32(len(st.tokens))
	append(&st.tokens, tape.Token{lo = lo, n = 1, kind = .End, role = .Value})
	append(&st.skip, 0)
	st.skip[open_idx] = end_idx
}

stream_scalar :: proc(st: ^Token_Stream, kind: tape.Kind, role: tape.Role, text: string, spelling: u16 = 0) {
	lo := u64(len(st.src))
	append(&st.src, text)
	append(&st.tokens, tape.Token{lo = lo, n = u32(len(text)), kind = kind, role = role, spelling = spelling})
	append(&st.skip, 0)
	append(&st.src, ' ')
}

// Appends a fact token of `role` spanning `text`, with `spelling`.
stream_fact :: proc(st: ^Token_Stream, role: tape.Role, text: string, spelling: u16) {
	lo := u64(len(st.src))
	append(&st.src, text)
	append(&st.tokens, tape.Token{lo = lo, n = u32(len(text)), kind = .String, role = role, spelling = spelling})
	append(&st.skip, 0)
	append(&st.src, ' ')
}

// Appends an attribute token spanning `name="value"`.
stream_attr :: proc(st: ^Token_Stream, name, value: string) {
	buf: [64]u8
	// The A/B runs this probe on trees before and after an attribute token's spelling became its name's length.
	when offset_of(tape.Fact, spelling) == 20 {
		spelling := u16(len(name))
	} else {
		spelling := u16(len(name) + 2) | 1 << 8
	}
	stream_fact(st, .Attribute, fmt.bprintf(buf[:], `%s="%s"`, name, value), spelling)
	// An attribute token's kind holds its value's marks, none for a value read as its bytes.
	st.tokens[len(st.tokens) - 1].kind = .Null
}

stream_kv :: proc(st: ^Token_Stream, key: string, kind: tape.Kind, val: string, key_sp: u16 = 0) {
	stream_scalar(st, .String, .Key, key, key_sp)
	stream_scalar(st, kind, .Value, val)
}

// Pre-generated tabular record stream for `.Columns` replay benchmarking.
Tabular_Stream :: struct {
	src:    [dynamic]u8,
	keys:   [TAB_COLS]tape.Token,
	cells:  [TAB_ROWS][TAB_COLS]tape.Token,
	row_lo: [TAB_ROWS]u64,
	row_hi: [TAB_ROWS]u64,
}

Record_Slice :: struct {
	lo, hi:         u64,
	tok_lo, tok_hi: int,
}

Mixed_Records :: struct {
	records: tape.Records,
	stream:  ^Token_Stream,
	slices:  []Record_Slice,
	cur:     int,
}

// Active stream pointer for `read_build`/`read_find`/`read_scan`'s contextless `$walk` callbacks.
@(private = "file")
g_stream: ^Token_Stream
@(private = "file")
g_tabular: ^Tabular_Stream

// The tokens as two words each, which a format's lexer holds in registers and the builder stores whole, so the walks
// read a token as a lexer produces it and not field by field.
packed_tokens :: #force_inline proc "contextless" (st: ^Token_Stream) -> [][2]u64 {
	return ([^][2]u64)(raw_data(st.tokens))[:len(st.tokens)]
}

walk_builder :: proc "contextless" (src: []u8, _: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) #no_bounds_check {
	words := packed_tokens(g_stream)
	s := regs^
	end := hook.rooms_end(h)
	for w in words {
		t := transmute(tape.Token)w
		if t.kind != .End && uintptr(s.a) >= end {
			if !hook.rooms_grow(h, &s, t.lo) {
				regs^ = s
				return 0, runtime.Allocator_Error.Out_Of_Memory, false
			}
			end = hook.rooms_end(h)
		}
		a: hook.Action
		s, a = build.builder_hook(h, s, t)
		if a == .Stop {
			regs^ = s
			return 0, nil, false
		}
	}
	regs^ = s
	return u64(len(src)), nil, false
}

walk_builder_facts :: proc "contextless" (src: []u8, _: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) #no_bounds_check {
	words := packed_tokens(g_stream)
	s := regs^
	end := hook.rooms_end(h)
	for w in words {
		t := transmute(tape.Token)w
		if t.kind != .End && uintptr(s.a) >= end {
			if !hook.rooms_grow(h, &s, t.lo) {
				regs^ = s
				return 0, runtime.Allocator_Error.Out_Of_Memory, false
			}
			end = hook.rooms_end(h)
		}
		a: hook.Action
		s, a = build.builder_hook_facts(h, s, t)
		if a == .Stop {
			regs^ = s
			return 0, nil, false
		}
	}
	regs^ = s
	return u64(len(src)), nil, false
}

walk_finder :: proc "contextless" (src: []u8, _: tape.Options, h: ^build.Finder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) #no_bounds_check {
	st := g_stream
	toks, skips := st.tokens[:], st.skip[:]
	s := regs^
	for i := 0; i < len(toks); {
		a: hook.Action
		s, a = build.finder_hook(h, s, toks[i])
		switch a {
		case .Next, .Keep, .Keep_Stubs, .Grow:
			i += 1
		case .Skip:
			i = int(skips[i])
		case .Rest:
			regs^ = s
			return u64(len(src)), nil, false
		case .Stop:
			regs^ = s
			return 0, nil, false
		}
	}
	regs^ = s
	return u64(len(src)), nil, false
}

rewalk_finder :: proc "contextless" (h: ^build.Finder, lo: u64) -> hook.Walk_Result #no_bounds_check {
	st := g_stream
	toks, skips := st.tokens[:], st.skip[:]
	l, hi := 0, len(toks)
	for l < hi {
		mid := l + (hi - l) / 2
		if toks[mid].lo < lo {
			l = mid + 1
		} else {
			hi = mid
		}
	}
	if l >= len(toks) {
		return hook.walk_result(lo, 0)
	}
	s: hook.Regs
	first := toks[l]
	if first.kind <= .Plain {
		_, a := build.finder_hook(h, s, first)
		if a == .Stop && h.refused {
			return hook.walk_result(first.lo, hook.WALK_NO_MEMORY)
		}
		return hook.walk_result(first.lo + u64(first.n), 0)
	}
	end_idx := int(skips[l])
	end_tok := toks[end_idx]
	end_at := end_tok.lo + u64(end_tok.n)
	for i := l; i <= end_idx; {
		t := toks[i]
		a: hook.Action
		s, a = build.finder_hook(h, s, t)
		switch a {
		case .Next, .Keep, .Keep_Stubs, .Grow:
			i += 1
		case .Skip:
			i = int(skips[i])
		case .Rest:
			return hook.walk_result(end_at, 0)
		case .Stop:
			return hook.walk_result(t.lo, hook.WALK_NO_MEMORY if h.refused else 0)
		}
	}
	return hook.walk_result(end_at, 0)
}

walk_scanner_range :: #force_inline proc "contextless" (st: ^Token_Stream, tok_lo, tok_hi: int, h: ^build.Scanner, regs: ^hook.Regs) -> (u64, tape.Error, bool) #no_bounds_check {
	toks, skips := st.tokens[:], st.skip[:]
	s := regs^
	inner := (^build.Builder)(hook.keeps_inner(h))
	end_tok := toks[tok_hi - 1]
	root_close := end_tok.lo + u64(end_tok.n)
	for i := tok_lo; i < tok_hi; {
		a: hook.Action
		s, a = build.scanner_hook(h, s, toks[i])
		switch a {
		case .Next, .Grow:
			i += 1
		case .Skip:
			i = int(skips[i])
		case .Keep, .Keep_Stubs:
			end_idx := int(skips[i])
			stubs := a == .Keep_Stubs
			end_room := hook.rooms_end(inner)
			for j := i; j <= end_idx; j += 1 {
				kt := toks[j]
				if kt.kind != .End && uintptr(s.a) >= end_room {
					if !hook.rooms_grow(inner, &s, kt.lo) {
						regs^ = s
						return 0, runtime.Allocator_Error.Out_Of_Memory, false
					}
					end_room = hook.rooms_end(inner)
				}
				ka: hook.Action
				if stubs {
					s, ka = hook.keeps_give(h, s, kt, true)
				} else {
					s, ka = hook.keeps_give(h, s, kt, false)
				}
				if ka == .Stop {
					regs^ = s
					return 0, nil, false
				}
			}
			// Deliver the kept container's matching `.End` back to the outer scanner hook.
			i = end_idx
		case .Rest:
			regs^ = s
			return root_close, nil, false
		case .Stop:
			regs^ = s
			return 0, nil, false
		}
	}
	regs^ = s
	return root_close, nil, false
}

walk_scanner :: proc "contextless" (_: []u8, _: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	st := g_stream
	return walk_scanner_range(st, 0, len(st.tokens), h, regs)
}

walk_columns :: proc "contextless" (src: []u8, _: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) #no_bounds_check {
	tab := g_tabular
	cells_buf: [TAB_COLS]tape.Token = ---
	h.replay.fixed = true
	h.replay.cells = cells_buf[:]
	defer h.replay.cells = nil
	s := regs^
	a: hook.Action
	s, a = build.scanner_columns_hook(h, s, tape.Token{lo = 0, n = 1, kind = .Array, role = .Value})
	if a == .Stop {
		regs^ = s
		return 0, nil, false
	}
	if a == .Rest || a == .Skip {
		regs^ = s
		return u64(len(src)), nil, false
	}
	kept_cols: [TAB_COLS]int = ---
	n_kept := 0
	n_skipped := u64(0)
	learned := false
	for r in 0 ..< TAB_ROWS {
		s, a = build.scanner_columns_hook(h, s, tape.Token{lo = tab.row_lo[r], n = 1, kind = .Object, role = .Value})
		if a == .Stop {
			regs^ = s
			return 0, nil, false
		}
		if a == .Rest {
			regs^ = s
			return u64(len(src)), nil, false
		}
		if a == .Skip {
			s, a = build.scanner_columns_hook(h, s, tape.Token{lo = tab.row_hi[r], n = 1, kind = .End, role = .Value})
			if a == .Stop {
				regs^ = s
				return 0, nil, false
			}
			continue
		}
		if h.replay.replays {
			for k in 0 ..< n_kept {
				cells_buf[k] = tab.cells[r][kept_cols[k]]
			}
			h.replay.given = n_kept
		} else if learned {
			h.dropped += n_skipped
			for k in 0 ..< n_kept {
				col := kept_cols[k]
				s, a = build.scanner_columns_hook(h, s, tab.keys[col])
				if a == .Stop {
					regs^ = s
					return 0, nil, false
				}
				s, a = build.scanner_columns_hook(h, s, tab.cells[r][col])
				if a == .Stop {
					regs^ = s
					return 0, nil, false
				}
			}
		} else {
			n_kept, n_skipped = 0, 0
			for col in 0 ..< TAB_COLS {
				s, a = build.scanner_columns_hook(h, s, tab.keys[col])
				if a == .Skip {
					n_skipped += 1
					continue
				}
				if a == .Stop {
					regs^ = s
					return 0, nil, false
				}
				kept_cols[n_kept] = col
				n_kept += 1
				s, a = build.scanner_columns_hook(h, s, tab.cells[r][col])
				if a == .Stop {
					regs^ = s
					return 0, nil, false
				}
			}
			learned = h.alike
		}
		s, a = build.scanner_columns_hook(h, s, tape.Token{lo = tab.row_hi[r], n = 1, kind = .End, role = .Value})
		if a == .Stop {
			regs^ = s
			return 0, nil, false
		}
	}
	s, _ = build.scanner_columns_hook(h, s, tape.Token{lo = u64(len(src) - 1), n = 1, kind = .End, role = .Value})
	regs^ = s
	return u64(len(src)), nil, false
}

frame_mixed :: proc(r: ^tape.Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	mr := (^Mixed_Records)(r)
	if mr.cur >= len(mr.slices) {
		r.at = .Done
		return 0, 0, false
	}
	sl := mr.slices[mr.cur]
	r.pos = sl.hi
	return sl.lo, sl.hi, true
}

walk_record_scanner :: proc(r: ^tape.Records, _, _: u64, _: bool, h: ^build.Scanner, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> build.Record_Walk {
	mr := (^Mixed_Records)(r)
	sl := mr.slices[mr.cur]
	mr.cur += 1
	root_close, err, _ := walk_scanner_range(mr.stream, sl.tok_lo, sl.tok_hi, h, regs)
	if err != nil {
		return {res = hook.walk_result(sl.lo, hook.WALK_NO_MEMORY), hi = sl.hi, ok = true}
	}
	return {res = hook.walk_result(root_close, 0), hi = sl.hi, ok = true}
}

Probe_Data :: struct {
	dom_stream:         Token_Stream,
	deep_stream:        Token_Stream,
	branchy_stream:     Token_Stream,
	facts_stream:       Token_Stream,
	dups_stream:        Token_Stream,
	dups_doc:           tape.Document,
	dups_small_stream:  Token_Stream,
	dups_small_doc:     tape.Document,
	dups_real_stream:   Token_Stream,
	dups_hit_stream:    Token_Stream,
	find_late_stream:   Token_Stream,
	find_late_path:     [2]tape.Step,
	find_ring_stream:   Token_Stream,
	find_neg_idx_path:  [2]tape.Step,
	find_neg_slc_path:  [1]tape.Step,
	scan_single_stream: Token_Stream,
	scan_single_steps:  [3]tape.Step,
	scan_single_demand: tape.Demand,
	scan_multi_stream:  Token_Stream,
	scan_multi_store:   [12]tape.Step,
	scan_multi_demand:  tape.Demand,
	tabular:            Tabular_Stream,
	tab_store:          [4]tape.Step,
	tab_demand:         tape.Demand,
	query_stream:       Token_Stream,
	query_doc:          tape.Document,
	query_store:        [14]tape.Step,
	query_demand:       tape.Demand,
	rec_stream:         Token_Stream,
	rec_slices:         [REC_COUNT]Record_Slice,
	rec_steps:          [3]tape.Step,
	rec_demand:         tape.Demand,
	rec_holder:         Mixed_Records,
}

build_stream :: proc(st: ^Token_Stream, name: string, opts: tape.Options, $finish: proc(_: ^tape.Document, _: tape.Options, _: ^tape.Rules) -> tape.Error) -> u64 {
	g_stream = st
	doc, err := build.read_build(st.src[:], &MOCK_FMT, &MOCK_RULES, opts, context.allocator, mock_bound, walk_builder, finish)
	if err != nil {
		probe_fail("build probe: %s failed: %v", name, err)
	}
	defer tape.destroy(&doc)
	n := len(doc.nodes)
	return u64(n) * 31 + u64(doc.nodes[0].n) + doc.nodes[n - 1].lo
}

bench_build_dom_objects :: proc(d: ^Probe_Data) -> u64 {
	return build_stream(&d.dom_stream, "build_dom_objects", {}, no_finish)
}

bench_build_dom_dups :: proc(d: ^Probe_Data) -> u64 {
	return build_stream(&d.dom_stream, "build_dom_dups", {dups = .Refuse}, build.builder_finish_dups)
}

bench_build_deep :: proc(d: ^Probe_Data) -> u64 {
	return build_stream(&d.deep_stream, "build_deep", {}, no_finish)
}

bench_build_branchy :: proc(d: ^Probe_Data) -> u64 {
	return build_stream(&d.branchy_stream, "build_branchy", {}, no_finish)
}

bench_build_facts :: proc(d: ^Probe_Data) -> u64 {
	g_stream = &d.facts_stream
	doc, err := build.read_build(d.facts_stream.src[:], &MOCK_FMT, &MOCK_RULES, {}, context.allocator, mock_bound, walk_builder_facts, no_finish)
	if err != nil || len(doc.facts) == 0 {
		probe_fail("build probe: build_facts failed: %v", err)
	}
	defer tape.destroy(&doc)
	sum := u64(len(doc.nodes)) * 31 + u64(len(doc.facts))
	for f in doc.facts {
		sum = sum * 7 + u64(f.node) + u64(f.kind)
	}
	return sum
}

bench_build_dups_refuse :: proc(d: ^Probe_Data) -> u64 {
	err := build.builder_dups(&d.dups_doc, .Refuse, &MOCK_RULES)
	if err != nil {
		probe_fail("build probe: build_dups_refuse failed: %v", err)
	}
	return u64(len(d.dups_doc.nodes)) * 31 + u64(d.dups_doc.nodes[0].n) + 1
}

bench_build_dups_small :: proc(d: ^Probe_Data) -> u64 {
	err := build.builder_dups(&d.dups_small_doc, .Refuse, &MOCK_RULES)
	if err != nil {
		probe_fail("build probe: build_dups_small failed: %v", err)
	}
	return u64(len(d.dups_small_doc.nodes)) * 31 + u64(d.dups_small_doc.nodes[0].n) + 1
}

bench_build_dups_last :: proc(d: ^Probe_Data) -> u64 {
	g_stream = &d.dups_real_stream
	doc, err := build.read_build(d.dups_real_stream.src[:], &MOCK_FMT, &MOCK_RULES, {dups = .Last}, context.allocator, mock_bound, walk_builder, build.builder_finish_dups)
	if err != nil {
		probe_fail("build probe: build_dups_last failed: %v", err)
	}
	defer tape.destroy(&doc)
	n := len(doc.nodes)
	if n != len(d.dups_doc.nodes) {
		probe_fail("build probe: build_dups_last expected %d compacted nodes, got %d", len(d.dups_doc.nodes), n)
	}
	return u64(n) * 31 + u64(doc.nodes[0].n) + doc.nodes[n - 1].lo
}

bench_build_dups_refuse_hit :: proc(d: ^Probe_Data) -> u64 {
	g_stream = &d.dups_hit_stream
	doc, err := build.read_build(d.dups_hit_stream.src[:], &MOCK_FMT, &MOCK_RULES, {dups = .Refuse}, context.allocator, mock_bound, walk_builder, build.builder_finish_dups)
	if err == nil {
		tape.destroy(&doc)
		probe_fail("build probe: build_dups_refuse_hit unexpectedly accepted duplicate key")
	}
	fault, is_fault := err.(tape.Fault)
	if !is_fault || fault.kind != .Duplicate_Key {
		probe_fail("build probe: build_dups_refuse_hit expected Duplicate_Key, got %v", err)
	}
	return fault.at * 31 + u64(fault.kind) + 1
}

// Spells an error for parity: a fault's rules pointer differs between processes, so only its format is named.
error_text :: proc(err: tape.Error) -> string {
	if f, is_fault := err.(tape.Fault); is_fault {
		return fmt.tprintf("Fault(at=%d, kind=%v, detail=%d, rules=%s)", f.at, f.kind, f.detail, f.rules.format if f.rules != nil else "nil")
	}
	return fmt.tprint(err)
}

parity_build_dups_refuse_hit :: proc(d: ^Probe_Data) -> string {
	g_stream = &d.dups_hit_stream
	doc, err := build.read_build(d.dups_hit_stream.src[:], &MOCK_FMT, &MOCK_RULES, {dups = .Refuse}, context.allocator, mock_bound, walk_builder, build.builder_finish_dups)
	if err == nil {
		tape.destroy(&doc)
	}
	return error_text(err)
}

parity_build_facts :: proc(d: ^Probe_Data) -> string {
	g_stream = &d.facts_stream
	doc, err := build.read_build(d.facts_stream.src[:], &MOCK_FMT, &MOCK_RULES, {}, context.allocator, mock_bound, walk_builder_facts, no_finish)
	if err != nil {
		return error_text(err)
	}
	defer tape.destroy(&doc)
	kinds := make([]tape.Fact_Kind, len(doc.facts), context.temp_allocator)
	for f, i in doc.facts {
		kinds[i] = f.kind
	}
	return fmt.tprint(len(doc.nodes), kinds)
}

parity_find_key_late :: proc(d: ^Probe_Data) -> string {
	g_stream = &d.find_late_stream
	ans, err := build.read_find(d.find_late_stream.src[:], d.find_late_path[:], &MOCK_FMT, {}, {}, context.allocator, nil, rewalk_finder, walk_finder)
	return fmt.tprint(ans, error_text(err))
}

parity_find_ring_neg :: proc(d: ^Probe_Data) -> string {
	g_stream = &d.find_ring_stream
	a1, e1 := build.read_find(d.find_ring_stream.src[:], d.find_neg_idx_path[:], &MOCK_FMT, {}, {}, context.allocator, nil, rewalk_finder, walk_finder)
	a2, e2 := build.read_find(d.find_ring_stream.src[:], d.find_neg_slc_path[:], &MOCK_FMT, {}, {}, context.allocator, nil, rewalk_finder, walk_finder)
	return fmt.tprint(a1, error_text(e1), a2, error_text(e2))
}

bench_find_key_late :: proc(d: ^Probe_Data) -> u64 {
	g_stream = &d.find_late_stream
	ans, err := build.read_find(d.find_late_stream.src[:], d.find_late_path[:], &MOCK_FMT, {}, {}, context.allocator, nil, rewalk_finder, walk_finder)
	if err != nil || ans.outcome != .Found {
		probe_fail("build probe: find_key_late failed: err=%v outcome=%v", err, ans.outcome)
	}
	return ans.lo * 31 + ans.hi + u64(ans.kind) + u64(ans.outcome)
}

bench_find_ring_neg :: proc(d: ^Probe_Data) -> u64 {
	g_stream = &d.find_ring_stream
	a1, e1 := build.read_find(d.find_ring_stream.src[:], d.find_neg_idx_path[:], &MOCK_FMT, {}, {}, context.allocator, nil, rewalk_finder, walk_finder)
	a2, e2 := build.read_find(d.find_ring_stream.src[:], d.find_neg_slc_path[:], &MOCK_FMT, {}, {}, context.allocator, nil, rewalk_finder, walk_finder)
	if e1 != nil || e2 != nil || a1.outcome != .Found || a2.outcome != .Found {
		probe_fail("build probe: find_ring_neg failed: e1=%v o1=%v e2=%v o2=%v", e1, a1.outcome, e2, a2.outcome)
	}
	h1 := a1.lo * 31 + a1.hi + u64(a1.kind)
	h2 := a2.lo * 31 + a2.hi + u64(a2.kind)
	return h1 * 131 + h2
}

bench_scan_single_path :: proc(d: ^Probe_Data) -> u64 {
	g_stream = &d.scan_single_stream
	doc, err := build.read_scan(d.scan_single_stream.src[:], &d.scan_single_demand, &MOCK_FMT, {}, {}, context.allocator, nil, mock_bound, walk_scanner)
	if err != nil {
		probe_fail("build probe: scan_single_path failed: %v", err)
	}
	defer tape.destroy(&doc)
	r := tape.Reader{&doc, nil}
	cnt := int(doc.partial.starts[1] - doc.partial.starts[0])
	n0, p0, _ := tape.answer(r, 0, 0)
	nl, pl, _ := tape.answer(r, 0, cnt - 1)
	return u64(len(doc.nodes)) * 31 + u64(cnt) * 17 + u64(n0) + u64(nl) + u64(p0) + u64(pl)
}

bench_scan_multi_path :: proc(d: ^Probe_Data) -> u64 {
	g_stream = &d.scan_multi_stream
	doc, err := build.read_scan(d.scan_multi_stream.src[:], &d.scan_multi_demand, &MOCK_FMT, {}, {}, context.allocator, nil, mock_bound, walk_scanner)
	if err != nil {
		probe_fail("build probe: scan_multi_path failed: %v", err)
	}
	defer tape.destroy(&doc)
	r := tape.Reader{&doc, nil}
	sum := u64(len(doc.nodes)) * 31 + u64(len(doc.partial.missing))
	for p in 0 ..< 4 {
		cnt := int(doc.partial.starts[p + 1] - doc.partial.starts[p])
		sum = sum * 31 + u64(cnt)
		if cnt > 0 {
			nf, pf, _ := tape.answer(r, p, 0)
			nl, pl, _ := tape.answer(r, p, cnt - 1)
			sum = sum * 31 + u64(nf) + u64(pf) + u64(nl) + u64(pl)
		}
	}
	return sum
}

bench_scan_columns_replay :: proc(d: ^Probe_Data) -> u64 {
	g_tabular = &d.tabular
	doc, err := build.read_scan(d.tabular.src[:], &d.tab_demand, &MOCK_FMT, {}, {}, context.allocator, nil, mock_bound, walk_columns)
	if err != nil {
		probe_fail("build probe: scan_columns_replay failed: %v", err)
	}
	defer tape.destroy(&doc)
	r := tape.Reader{&doc, nil}
	sum := u64(len(doc.nodes))
	for p in 0 ..< 2 {
		cnt := int(doc.partial.starts[p + 1] - doc.partial.starts[p])
		nf, pf, _ := tape.answer(r, p, 0)
		nl, pl, _ := tape.answer(r, p, cnt - 1)
		sum = sum * 31 + u64(cnt) + u64(nf) + u64(pf) + u64(nl) + u64(pl)
	}
	return sum
}

bench_query_multi_descend :: proc(d: ^Probe_Data) -> u64 {
	res, err := build.query(tape.Reader{&d.query_doc, nil}, &d.query_demand, {}, context.allocator)
	if err != nil {
		probe_fail("build probe: query_multi_descend failed: %v", err)
	}
	defer tape.destroy(&res)
	r := tape.Reader{&res, nil}
	sum: u64
	for p in 0 ..< 4 {
		cnt := int(res.partial.starts[p + 1] - res.partial.starts[p])
		sum = sum * 31 + u64(cnt)
		if cnt > 0 {
			nf, pf, _ := tape.answer(r, p, 0)
			nl, pl, _ := tape.answer(r, p, cnt - 1)
			sum = sum * 31 + u64(nf) + u64(pf) + u64(nl) + u64(pl)
		}
	}
	return sum
}

bench_records_scan_mixed :: proc(d: ^Probe_Data) -> u64 {
	mr := &d.rec_holder
	mr.records.src, mr.records.framing, mr.records.at = d.rec_stream.src[:], .Lines, .Start
	mr.records.pos, mr.records.index, mr.records.err = 0, 0, nil
	mr.stream, mr.slices, mr.cur = &d.rec_stream, d.rec_slices[:], 0

	out: [REC_BATCH]tape.Record
	docs: [REC_BATCH]tape.Document
	sum: u64
	for {
		n := build.records_scan(&mr.records, &d.rec_demand, out[:], docs[:], &MOCK_FMT, &MOCK_RULES, {}, context.allocator, nil, mock_bound, frame_mixed, walk_record_scanner)
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			cnt := int(docs[i].partial.starts[1] - docs[i].partial.starts[0])
			sum = sum * 31 + u64(len(docs[i].nodes)) + u64(cnt)
			if cnt > 0 {
				nf, pf, _ := tape.answer(tape.Reader{&docs[i], nil}, 0, 0)
				sum = sum * 17 + u64(nf) + u64(pf)
			}
		}
	}
	if mr.records.err != nil {
		probe_fail("build probe: records_scan_mixed failed: %v", mr.records.err)
	}
	return sum + mr.records.index
}

build_dom_stream :: proc(st: ^Token_Stream) {
	roles := [4]string{"admin", "editor", "viewer", "ops"}
	regions := [4]string{"eu-west", "us-east", "ap-south", "us-west"}
	num_buf: [32]u8
	root := stream_open(st, .Array)
	for i in 0 ..< BUILD_OBJ_COUNT {
		obj := stream_open(st, .Object)
		stream_kv(st, "id", .Number, fmt.bprintf(num_buf[:], "%d", 1000 + i))
		stream_kv(st, "name", .String, "service_node_alpha")
		stream_kv(st, "role", .String, roles[i & 3])
		stream_kv(st, "status", .String, "active")
		stream_kv(st, "score", .Number, fmt.bprintf(num_buf[:], "%d.%02d", 50 + (i % 50), (i * 7) % 100))
		stream_kv(st, "region", .String, regions[(i >> 2) & 3])
		stream_kv(st, "active", .True if (i & 1) == 0 else .False, "true" if (i & 1) == 0 else "false")

		stream_scalar(st, .String, .Key, "meta")
		meta := stream_open(st, .Object)
		stream_kv(st, "tier", .Number, "2")
		stream_kv(st, "zone", .String, "az-1")
		stream_kv(st, "owner", .String, "platform")
		stream_kv(st, "rev", .Number, "42")
		stream_close(st, meta, '}')

		stream_scalar(st, .String, .Key, "tags")
		tags := stream_open(st, .Array)
		stream_scalar(st, .String, .Value, "prod")
		stream_scalar(st, .String, .Value, "v2")
		stream_scalar(st, .String, .Value, "core")
		stream_scalar(st, .Number, .Value, "100")
		stream_close(st, tags, ']')

		stream_close(st, obj, '}')
	}
	stream_close(st, root, ']')
}

// Arrays nested 1000 deep, each level holding a scalar before the next, so the open stack is pushed and popped far past
// the depth the other streams reach.
build_deep_stream :: proc(st: ^Token_Stream) {
	DEPTH :: 1000
	opens: [DEPTH]u32 = ---
	for _ in 0 ..< 24 {
		for level in 0 ..< DEPTH {
			opens[level] = stream_open(st, .Array)
			stream_scalar(st, .Number, .Value, "1")
		}
		for level := DEPTH - 1; level >= 0; level -= 1 {
			stream_close(st, opens[level], ']')
		}
	}
}

Branchy_Scalar :: struct {
	kind: tape.Kind,
	text: string,
}

BRANCHY_SCALARS := [?]Branchy_Scalar{{.Number, "7"}, {.String, "branch"}, {.True, "true"}, {.Null, "null"}, {.Number, "12345.678"}, {.String, "a longer string value"}}

xorshift :: proc(seed: ^u64) -> u64 {
	seed^ ~= seed^ << 13
	seed^ ~= seed^ >> 7
	seed^ ~= seed^ << 17
	return seed^
}

// One container of pseudo-random kind and size holding scalars of pseudo-random kind and length and, one in four, a
// container below it.
branchy_container :: proc(st: ^Token_Stream, seed: ^u64, depth: int) {
	kind := tape.Kind.Object if xorshift(seed) & 1 == 0 else .Array
	open := stream_open(st, kind)
	for _ in 0 ..< xorshift(seed) % 7 {
		if kind == .Object {
			stream_scalar(st, .String, .Key, "k")
		}
		r := xorshift(seed)
		if depth < 10 && r & 3 == 0 {
			branchy_container(st, seed, depth + 1)
		} else {
			sc := BRANCHY_SCALARS[(r >> 8) % len(BRANCHY_SCALARS)]
			stream_scalar(st, sc.kind, .Value, sc.text)
		}
	}
	stream_close(st, open, '}' if kind == .Object else ']')
}

// Containers and scalars in an order the builder's container-or-scalar, key-or-value and open-or-close branches cannot
// predict.
build_branchy_stream :: proc(st: ^Token_Stream) {
	seed := u64(0x9E3779B97F4A7C15)
	root := stream_open(st, .Array)
	for _ in 0 ..< 1024 {
		branchy_container(st, &seed, 0)
	}
	stream_close(st, root, ']')
}

// An array of objects, each with four attributes, a comment before it and before each of two members, and a tag on
// one member.
build_facts_stream :: proc(st: ^Token_Stream) {
	num_buf: [32]u8
	root := stream_open(st, .Array)
	for i in 0 ..< BUILD_OBJ_COUNT {
		stream_fact(st, .Comment, "/* a record of the ledger */", tape.fact_spelling(2, 2))
		stream_attr(st, "id", fmt.bprintf(num_buf[:], "r%d", i))
		stream_attr(st, "class", "record")
		stream_attr(st, "lang", "en")
		stream_attr(st, "data-owner", "team-ops")
		obj := stream_open(st, .Object)
		stream_fact(st, .Comment, "/* the item's name */", tape.fact_spelling(2, 2))
		stream_kv(st, "name", .String, "service_node_alpha")
		stream_fact(st, .Comment, "/* how many */", tape.fact_spelling(2, 2))
		stream_scalar(st, .String, .Key, "count")
		stream_fact(st, .Tag, "!int", tape.fact_spelling(1, 0))
		stream_scalar(st, .Number, .Value, fmt.bprintf(num_buf[:], "%d", i * 3))
		stream_close(st, obj, '}')
	}
	stream_close(st, root, ']')
}

build_dups_stream :: proc(st: ^Token_Stream, with_dups := false, late_dup_only := false) {
	kbuf: [32]u8
	root := stream_open(st, .Object)
	// 64 distinct wide keys on root (spills inline_scratch[32] and sorts).
	for i in 0 ..< 64 {
		stream_kv(st, fmt.bprintf(kbuf[:], "wide_key_%02d", i), .Number, "1")
	}
	if with_dups {
		// Real + escaped-equivalent duplicates on the wide root object.
		stream_kv(st, "wide_key_00", .Number, "2")
		stream_kv(st, `wide\_key\_07`, .Number, "3", tape.SPELLING_DECODE)
	}
	// 128 medium 16-key nested objects (stays in `inline_scratch[32]` at the `FEW_KEYS` threshold).
	stream_scalar(st, .String, .Key, "medium")
	med_arr := stream_open(st, .Array)
	for m in 0 ..< 128 {
		obj := stream_open(st, .Object)
		for k in 0 ..< 16 {
			stream_kv(st, fmt.bprintf(kbuf[:], "med_%02d_field", k), .String, "val")
		}
		if with_dups && (m & 3) == 0 {
			stream_kv(st, `med\_03_field`, .String, "val2", tape.SPELLING_DECODE)
		}
		stream_close(st, obj, '}')
	}
	stream_close(st, med_arr, ']')
	// 128 small 6-key nested objects (hits <= FEW_KEYS fast path).
	stream_scalar(st, .String, .Key, "small")
	sm_arr := stream_open(st, .Array)
	for s in 0 ..< 128 {
		obj := stream_open(st, .Object)
		for k in 0 ..< 6 {
			stream_kv(st, fmt.bprintf(kbuf[:], "sm_%02d", k), .Number, "7")
		}
		if with_dups && (s & 3) == 0 {
			stream_kv(st, "sm_02", .Number, "9")
		} else if late_dup_only && s == 127 {
			// Escaped-equivalent duplicate at the very end so `.Refuse` scans the full tree before refusing.
			stream_kv(st, `sm\_05`, .Number, "9", tape.SPELLING_DECODE)
		}
		stream_close(st, obj, '}')
	}
	stream_close(st, sm_arr, ']')
	stream_close(st, root, '}')
}

// 2048 objects of two to five keys, the size most objects of real documents have.
build_dups_small_stream :: proc(st: ^Token_Stream) {
	names := [5]string{"id", "name", "kind", "size", "flag"}
	root := stream_open(st, .Array)
	for i in 0 ..< 2048 {
		obj := stream_open(st, .Object)
		for k in 0 ..< 2 + i % 4 {
			stream_kv(st, names[k], .Number, "1")
		}
		stream_close(st, obj, '}')
	}
	stream_close(st, root, ']')
}

build_find_late_stream :: proc(st: ^Token_Stream) {
	kbuf, vbuf: [32]u8
	root := stream_open(st, .Object)
	for i in 0 ..< FIND_OBJ_COUNT {
		stream_scalar(st, .String, .Key, fmt.bprintf(kbuf[:], "entry_%04d", i))
		obj := stream_open(st, .Object)
		for f in 0 ..< 11 {
			stream_kv(st, fmt.bprintf(kbuf[:], "field_%02d", f), .Number, "10")
		}
		stream_kv(st, "late_price", .Number, fmt.bprintf(vbuf[:], "%d", 5000 + i))
		stream_close(st, obj, '}')
	}
	stream_close(st, root, '}')
}

build_ring_stream :: proc(st: ^Token_Stream) {
	vbuf: [32]u8
	root := stream_open(st, .Array)
	for i in 0 ..< RING_OBJ_COUNT {
		obj := stream_open(st, .Object)
		stream_kv(st, "id", .Number, fmt.bprintf(vbuf[:], "%d", i))
		stream_kv(st, "sku", .String, "SKU-8841")
		stream_kv(st, "cat", .String, "hardware")
		stream_kv(st, "qty", .Number, "3")
		stream_kv(st, "tax", .Number, "0.20")
		stream_kv(st, "price", .Number, fmt.bprintf(vbuf[:], "%d.99", 10 + i))
		stream_close(st, obj, '}')
	}
	stream_close(st, root, ']')
}

build_items_stream :: proc(st: ^Token_Stream, count: int) {
	vbuf: [32]u8
	root := stream_open(st, .Object)
	stream_kv(st, "version", .String, "2.1")
	stream_kv(st, "cursor", .String, "c_90210")
	stream_kv(st, "region", .String, "eu-central")

	stream_scalar(st, .String, .Key, "meta")
	rm := stream_open(st, .Object)
	stream_kv(st, "total", .Number, fmt.bprintf(vbuf[:], "%d", count))
	stream_kv(st, "source", .String, "catalog")
	stream_close(st, rm, '}')

	stream_scalar(st, .String, .Key, "items")
	arr := stream_open(st, .Array)
	for i in 0 ..< count {
		obj := stream_open(st, .Object)
		stream_kv(st, "id", .Number, fmt.bprintf(vbuf[:], "%d", i + 1))
		stream_kv(st, "sku", .String, "ITEM-001")
		stream_kv(st, "name", .String, "widget")
		stream_kv(st, "cat", .String, "tools")
		stream_kv(st, "qty", .Number, "4")
		stream_kv(st, "discount", .Number, "0.05")
		stream_kv(st, "price", .Number, fmt.bprintf(vbuf[:], "%d.%02d", 19 + (i % 100), (i * 13) % 100))
		stream_scalar(st, .String, .Key, "meta")
		im := stream_open(st, .Object)
		stream_kv(st, "tier", .Number, "1")
		stream_kv(st, "tag", .String, "ok")
		stream_close(st, im, '}')
		stream_close(st, obj, '}')
	}
	stream_close(st, arr, ']')
	stream_close(st, root, '}')
}

build_tabular_stream :: proc(tab: ^Tabular_Stream) {
	col_names := [TAB_COLS]string{"ts", "host", "status", "latency"}
	hosts := [4]string{"api-01", "api-02", "web-01", "worker-04"}
	statuses := [4]string{"200", "200", "201", "503"}
	ts_buf, lat_buf: [32]u8
	for name, c in col_names {
		lo := u64(len(tab.src))
		append(&tab.src, name)
		tab.keys[c] = tape.Token{lo = lo, n = u32(len(name)), kind = .Plain, role = .Key}
		append(&tab.src, ',')
	}
	append(&tab.src, '\n')
	for r in 0 ..< TAB_ROWS {
		tab.row_lo[r] = u64(len(tab.src))
		ts_s := fmt.bprintf(ts_buf[:], "173280%04d", r)
		lat_s := fmt.bprintf(lat_buf[:], "%d.%d", 1 + (r % 90), r % 10)
		vals := [TAB_COLS]string{ts_s, hosts[r & 3], statuses[(r >> 2) & 3], lat_s}
		kinds := [TAB_COLS]tape.Kind{.Number, .Plain, .Number, .Number}
		for c in 0 ..< TAB_COLS {
			lo := u64(len(tab.src))
			append(&tab.src, vals[c])
			tab.cells[r][c] = tape.Token{lo = lo, n = u32(len(vals[c])), kind = kinds[c], role = .Value}
			append(&tab.src, ',')
		}
		tab.row_hi[r] = u64(len(tab.src))
		append(&tab.src, '\n')
	}
	append(&tab.src, ']')
}

build_query_stream :: proc(st: ^Token_Stream) {
	nbuf: [32]u8
	root := stream_open(st, .Object)
	stream_kv(st, "org", .String, "acme")
	stream_scalar(st, .String, .Key, "depts")
	depts := stream_open(st, .Array)
	for dp in 0 ..< QUERY_DEPTS {
		d_obj := stream_open(st, .Object)
		stream_kv(st, "name", .String, fmt.bprintf(nbuf[:], "dept_%02d", dp))
		stream_kv(st, "score", .Number, fmt.bprintf(nbuf[:], "%d", 70 + (dp % 30)))
		if (dp & 3) == 0 {
			stream_kv(st, "error", .String, "dept_timeout")
		}
		stream_scalar(st, .String, .Key, "teams")
		teams := stream_open(st, .Array)
		for tm in 0 ..< 4 {
			t_obj := stream_open(st, .Object)
			stream_kv(st, "lead", .String, fmt.bprintf(nbuf[:], "lead_%02d_%d", dp, tm))
			stream_kv(st, "score", .Number, fmt.bprintf(nbuf[:], "%d", 80 + ((dp + tm) % 20)))
			if (dp + tm) % 3 == 0 {
				stream_kv(st, "error", .String, "team_warn")
			}
			stream_scalar(st, .String, .Key, "members")
			mems := stream_open(st, .Array)
			for mb in 0 ..< 4 {
				m_obj := stream_open(st, .Object)
				stream_kv(st, "id", .Number, fmt.bprintf(nbuf[:], "%d", dp * 16 + tm * 4 + mb))
				stream_kv(st, "score", .Number, fmt.bprintf(nbuf[:], "%d", 90 + mb * 2))
				if (dp * 16 + tm * 4 + mb) % 5 == 0 {
					stream_kv(st, "error", .String, "member_err")
				}
				stream_close(st, m_obj, '}')
			}
			stream_close(st, mems, ']')
			stream_close(st, t_obj, '}')
		}
		stream_close(st, teams, ']')
		stream_close(st, d_obj, '}')
	}
	stream_close(st, depts, ']')
	stream_close(st, root, '}')
}

build_mixed_records :: proc(st: ^Token_Stream, slices: []Record_Slice) {
	kbuf, vbuf: [32]u8
	for i in 0 ..< len(slices) {
		lo := u64(len(st.src))
		tok_lo := len(st.tokens)
		obj := stream_open(st, .Object)
		switch i & 3 {
		case 0:
			// Large record: 96 items (> SCAN_NODES=64 nodes) forcing lent room growth + lent_keep.
			stream_scalar(st, .String, .Key, "items")
			arr := stream_open(st, .Array)
			for j in 0 ..< 96 {
				it := stream_open(st, .Object)
				stream_kv(st, "id", .Number, fmt.bprintf(vbuf[:], "%d", j))
				stream_kv(st, "price", .Number, fmt.bprintf(vbuf[:], "%d.50", 10 + j))
				stream_close(st, it, '}')
			}
			stream_close(st, arr, ']')
		case 1, 2:
			// 0-match record: 12 unrelated keys exercising scan_lists fast path with 1 missing key.
			for k in 0 ..< 12 {
				stream_kv(st, fmt.bprintf(kbuf[:], "other_%02d", k), .Number, "1")
			}
		case 3:
			// 1-match record: exercises scan_lists 1-answer fast path.
			stream_scalar(st, .String, .Key, "items")
			arr := stream_open(st, .Array)
			it := stream_open(st, .Object)
			stream_kv(st, "id", .Number, "1")
			stream_kv(st, "price", .Number, fmt.bprintf(vbuf[:], "%d.25", 40 + i))
			stream_close(st, it, '}')
			stream_close(st, arr, ']')
		}
		stream_close(st, obj, '}')
		hi := u64(len(st.src))
		append(&st.src, '\n')
		slices[i] = {lo = lo, hi = hi, tok_lo = tok_lo, tok_hi = len(st.tokens)}
	}
}

put_steps :: proc(store: []tape.Step, at: ^int, steps: ..tape.Step) -> []tape.Step {
	lo := at^
	for step in steps {
		store[at^] = step
		at^ += 1
	}
	return store[lo:at^]
}

// Wide + nested 0-dup document for `builder_dups`, plus real-duplicate streams (`.Last` and `.Refuse` hit).
dups_setup :: proc(d: ^Probe_Data) {
	build_dups_stream(&d.dups_stream)
	build_dups_stream(&d.dups_real_stream, with_dups = true)
	build_dups_stream(&d.dups_hit_stream, late_dup_only = true)
	build_dups_small_stream(&d.dups_small_stream)
	g_stream = &d.dups_small_stream
	small_err: tape.Error
	d.dups_small_doc, small_err = build.read_build(d.dups_small_stream.src[:], &MOCK_FMT, &MOCK_RULES, {}, context.allocator, mock_bound, walk_builder, no_finish)
	if small_err != nil {
		probe_fail("build probe: dups small setup failed: %v", small_err)
	}
	g_stream = &d.dups_stream
	dups_err: tape.Error
	d.dups_doc, dups_err = build.read_build(d.dups_stream.src[:], &MOCK_FMT, &MOCK_RULES, {}, context.allocator, mock_bound, walk_builder, no_finish)
	if dups_err != nil {
		probe_fail("build probe: dups setup failed: %v", dups_err)
	}
}

// ~1K-object late-key stream.
find_late_setup :: proc(d: ^Probe_Data) {
	build_find_late_stream(&d.find_late_stream)
	d.find_late_path = {tape.Name("entry_1023"), tape.Name("late_price")}
}

// 512-object array stream with negative Index and Slice paths.
find_ring_setup :: proc(d: ^Probe_Data) {
	build_ring_stream(&d.find_ring_stream)
	d.find_neg_idx_path = {tape.Index(-3), tape.Name("price")}
	d.find_neg_slc_path = {tape.Slice{lo = -4, hi = i32(-1)}}
}

// Single-path scan stream (`.items[].price`).
scan_single_setup :: proc(d: ^Probe_Data) {
	build_items_stream(&d.scan_single_stream, SCAN_ITEMS)
	d.scan_single_steps = {tape.Name("items"), tape.All{}, tape.Name("price")}
	single_paths := [1][]tape.Step{d.scan_single_steps[:]}
	dem_err: runtime.Allocator_Error
	d.scan_single_demand, dem_err = tape.demand_of(single_paths[:], allocator = context.allocator)
	if dem_err != nil {
		probe_fail("build probe: scan_single_demand setup failed: %v", dem_err)
	}
}

// Multi-path scan stream (4 paths incl. Slice{0, 8} and missing key).
scan_multi_setup :: proc(d: ^Probe_Data) {
	dem_err: runtime.Allocator_Error
	build_items_stream(&d.scan_multi_stream, MULTI_ITEMS)
	ma := 0
	multi_paths := [4][]tape.Step{
		put_steps(d.scan_multi_store[:], &ma, tape.Name("items"), tape.All{}, tape.Name("price")),
		put_steps(d.scan_multi_store[:], &ma, tape.Name("items"), tape.All{}, tape.Name("promo")),
		put_steps(d.scan_multi_store[:], &ma, tape.Name("items"), tape.Slice{lo = 0, hi = i32(8)}, tape.Name("meta")),
		put_steps(d.scan_multi_store[:], &ma, tape.Name("meta"), tape.Name("total")),
	}
	d.scan_multi_demand, dem_err = tape.demand_of(multi_paths[:], allocator = context.allocator)
	if dem_err != nil {
		probe_fail("build probe: scan_multi_demand setup failed: %v", dem_err)
	}
}

// 4-column tabular stream selecting 2 columns via `.Columns` replay.
columns_setup :: proc(d: ^Probe_Data) {
	dem_err: runtime.Allocator_Error
	build_tabular_stream(&d.tabular)
	ta := 0
	tab_paths := [2][]tape.Step{
		put_steps(d.tab_store[:], &ta, tape.All{}, tape.Name("host")),
		put_steps(d.tab_store[:], &ta, tape.All{}, tape.Name("latency")),
	}
	d.tab_demand, dem_err = tape.demand_of(tab_paths[:], allocator = context.allocator)
	if dem_err != nil {
		probe_fail("build probe: tab_demand setup failed: %v", dem_err)
	}
}

// Nested built document for `query` with Descend + multi-path lookup.
query_setup :: proc(d: ^Probe_Data) {
	dem_err: runtime.Allocator_Error
	build_query_stream(&d.query_stream)
	g_stream = &d.query_stream
	q_err: tape.Error
	d.query_doc, q_err = build.read_build(d.query_stream.src[:], &MOCK_FMT, &MOCK_RULES, {}, context.allocator, mock_bound, walk_builder, no_finish)
	if q_err != nil {
		probe_fail("build probe: query_doc setup failed: %v", q_err)
	}
	qa := 0
	query_paths := [4][]tape.Step{
		put_steps(d.query_store[:], &qa, tape.Descend{}, tape.Name("error")),
		put_steps(d.query_store[:], &qa, tape.Descend{}, tape.Name("score")),
		put_steps(d.query_store[:], &qa, tape.Name("depts"), tape.All{}, tape.Name("name")),
		put_steps(d.query_store[:], &qa, tape.Name("depts"), tape.Slice{lo = 0, hi = i32(8)}, tape.Name("teams"), tape.All{}, tape.Name("lead")),
	}
	d.query_demand, dem_err = tape.demand_of(query_paths[:], allocator = context.allocator)
	if dem_err != nil {
		probe_fail("build probe: query_demand setup failed: %v", dem_err)
	}
}

// Mixed 0-match, 1-match, and large records for `records_scan`.
records_setup :: proc(d: ^Probe_Data) {
	dem_err: runtime.Allocator_Error
	build_mixed_records(&d.rec_stream, d.rec_slices[:])
	d.rec_steps = {tape.Name("items"), tape.All{}, tape.Name("price")}
	rec_paths := [1][]tape.Step{d.rec_steps[:]}
	d.rec_demand, dem_err = tape.demand_of(rec_paths[:], allocator = context.allocator)
	if dem_err != nil {
		probe_fail("build probe: rec_demand setup failed: %v", dem_err)
	}
}

main :: proc() {
	d := new(Probe_Data)
	defer {
		tape.destroy(&d.dups_doc)
		tape.destroy(&d.dups_small_doc)
		tape.destroy(&d.query_doc)
		tape.destroy_demand(&d.scan_single_demand)
		tape.destroy_demand(&d.scan_multi_demand)
		tape.destroy_demand(&d.tab_demand)
		tape.destroy_demand(&d.query_demand)
		tape.destroy_demand(&d.rec_demand)
		tape.destroy_records(&d.rec_holder.records)
		stream_destroy(&d.dom_stream)
		stream_destroy(&d.deep_stream)
		stream_destroy(&d.branchy_stream)
		stream_destroy(&d.facts_stream)
		stream_destroy(&d.dups_stream)
		stream_destroy(&d.dups_small_stream)
		stream_destroy(&d.dups_real_stream)
		stream_destroy(&d.dups_hit_stream)
		stream_destroy(&d.find_late_stream)
		stream_destroy(&d.find_ring_stream)
		stream_destroy(&d.scan_single_stream)
		stream_destroy(&d.scan_multi_stream)
		delete(d.tabular.src)
		stream_destroy(&d.query_stream)
		stream_destroy(&d.rec_stream)
		free(d)
	}

	if bench.selected("build_dom_objects", "build_dom_dups") {
		build_dom_stream(&d.dom_stream)
	}
	if bench.selected("build_deep") {
		build_deep_stream(&d.deep_stream)
	}
	if bench.selected("build_branchy") {
		build_branchy_stream(&d.branchy_stream)
	}
	if bench.selected("build_facts") {
		build_facts_stream(&d.facts_stream)
	}
	if bench.selected("build_dups_refuse", "build_dups_small", "build_dups_last", "build_dups_refuse_hit") {
		dups_setup(d)
	}
	if bench.selected("find_key_late") {
		find_late_setup(d)
	}
	if bench.selected("find_ring_neg") {
		find_ring_setup(d)
	}
	if bench.selected("scan_single_path") {
		scan_single_setup(d)
	}
	if bench.selected("scan_multi_path") {
		scan_multi_setup(d)
	}
	if bench.selected("scan_columns_replay") {
		columns_setup(d)
	}
	if bench.selected("query_multi_descend") {
		query_setup(d)
	}
	if bench.selected("records_scan_mixed") {
		records_setup(d)
	}

	bench.run_with("build_dom_objects", len(d.dom_stream.src), d, bench_build_dom_objects)
	bench.run_with("build_dom_dups", len(d.dom_stream.src), d, bench_build_dom_dups)
	bench.run_with("build_deep", len(d.deep_stream.src), d, bench_build_deep)
	bench.run_with("build_branchy", len(d.branchy_stream.src), d, bench_build_branchy)
	bench.run_with("build_facts", len(d.facts_stream.src), d, bench_build_facts, parity_build_facts)
	bench.run_with("build_dups_refuse", len(d.dups_stream.src), d, bench_build_dups_refuse)
	bench.run_with("build_dups_small", len(d.dups_small_stream.src), d, bench_build_dups_small)
	bench.run_with("build_dups_last", len(d.dups_real_stream.src), d, bench_build_dups_last)
	bench.run_with("build_dups_refuse_hit", len(d.dups_hit_stream.src), d, bench_build_dups_refuse_hit, parity_build_dups_refuse_hit)
	bench.run_with("find_key_late", len(d.find_late_stream.src), d, bench_find_key_late, parity_find_key_late)
	bench.run_with("find_ring_neg", len(d.find_ring_stream.src) * 2, d, bench_find_ring_neg, parity_find_ring_neg)
	bench.run_with("scan_single_path", len(d.scan_single_stream.src), d, bench_scan_single_path)
	bench.run_with("scan_multi_path", len(d.scan_multi_stream.src), d, bench_scan_multi_path)
	bench.run_with("scan_columns_replay", len(d.tabular.src), d, bench_scan_columns_replay)
	bench.run_with("query_multi_descend", len(d.query_stream.src), d, bench_query_multi_descend)
	bench.run_with("records_scan_mixed", len(d.rec_stream.src), d, bench_records_scan_mixed)
}
