package tape_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import testkit "stury:test/util"

@(test)
error_message_and_budget_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [128]u8

	// Fault with NO_BYTE omits line:col prefix.
	msg := tape.error_message(buf[:], tape.Fault{at = tape.NO_BYTE, kind = .Bad_Char}, transmute([]u8)string("abc"))
	testing.expect_value(t, msg, "Unexpected character")

	// Multi-byte control_char uses "byte 0x.." instead of "U+00.."; ASCII keeps "U+00..".
	rules := tape.Rules {
		format = "yaml",
		details = {
			1 = {code = "control_char", message = "Character not allowed"},
		},
	}
	ascii_src := []u8{0x01}
	testing.expect_value(t, tape.error_message(buf[:], tape.Fault{at = 0, rules = &rules, kind = .Bad_Char, detail = 1}, ascii_src), "1:1: Character not allowed U+0001")
	mb_src := []u8{0xC2, 0x80}
	testing.expect_value(t, tape.error_message(buf[:], tape.Fault{at = 0, rules = &rules, kind = .Bad_Char, detail = 1}, mb_src), "1:1: Character not allowed byte 0xC2")

	// Out-of-range enum kinds & Budget_Kind.None do not panic or return empty string.
	testing.expect_value(t, tape.error_message(buf[:], tape.Exceeded{at = tape.NO_BYTE, kind = .None}, nil), "Exceeds limit")
	testing.expect_value(t, tape.error_message(buf[:], tape.Exceeded{at = tape.NO_BYTE, kind = tape.Budget_Kind(99)}, nil), "Exceeds limit")
	testing.expect_value(t, tape.fault_rule(tape.Fault{kind = tape.Fault_Kind(99)}).code, "none")

	// default_expansion overflow safety.
	testing.expect_value(t, tape.default_expansion(0), u64(8 << 20))
	testing.expect_value(t, tape.default_expansion(max(u64)), max(u64))
}

@(test)
runner_fan_and_fan_each_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Counter :: struct {
		calls:  int,
		sum:    int,
		starts: int,
		max_n:  int,
	}
	c := Counter{}
	one :: proc(arg: rawptr) {
		(^Counter)(arg).calls += 1
	}
	each :: proc(arg: rawptr, k: int) {
		p := (^Counter)(arg)
		p.calls += 1
		p.sum += k + 1
	}

	// nil runner and zero Runner{} run safely on the caller thread.
	tape.fan(nil, one, &c)
	zero := tape.Runner{}
	tape.fan(&zero, one, &c)
	testing.expect_value(t, c.calls, 2)

	// Mock runner verifies start is skipped for count <= 1 and capped to min(threads, count - 1).
	mock := tape.Runner {
		data = &c,
		threads = 8,
		start = proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
			p := (^Counter)(data)
			p.starts += 1
			p.max_n = max(p.max_n, n)
			_ = task
			_ = arg
		},
		finish = proc(data: rawptr) {
			_ = data
		},
	}
	c.calls, c.sum = 0, 0
	tape.fan_each(&mock, 0, each, &c)
	tape.fan_each(&mock, -5, each, &c)
	tape.fan_each(&mock, 1, each, &c)
	testing.expect_value(t, c.starts, 0)
	testing.expect_value(t, c.calls, 1)
	testing.expect_value(t, c.sum, 1)

	tape.fan_each(&mock, 3, each, &c)
	testing.expect_value(t, c.starts, 1)
	testing.expect_value(t, c.max_n, 2)
	testing.expect_value(t, c.calls, 4)
	testing.expect_value(t, c.sum, 7)
}

@(test)
nil_and_allocator_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Nil destroy guards are safe no-ops.
	tape.destroy_document(nil)
	tape.destroy_demand(nil)
	tape.destroy_index(nil)
	tape.destroy_children(nil)
	tape.destroy((^tape.Pieces)(nil))

	// Pieces with state != nil and release == nil do not crash on destroy.
	p_norel := tape.Pieces{state = rawptr(uintptr(1))}
	tape.destroy(&p_norel)

	// clone_document under nil_allocator / zero allocator returns Out_Of_Memory cleanly.
	src := transmute([]u8)string("ab")
	nodes := [3]tape.Node{container(0, 3, 1, .Object), scalar(0, 1, .String, .Key), scalar(1, 1, .String)}
	doc := tape.Document{src = src, nodes = nodes[:], format = &TWICE}
	_, cerr1 := tape.clone_document(&doc, mem.nil_allocator())
	testing.expect_value(t, cerr1, runtime.Allocator_Error.Out_Of_Memory)
	_, cerr2 := tape.clone_document(&doc, runtime.Allocator{})
	testing.expect_value(t, cerr2, runtime.Allocator_Error.Out_Of_Memory)

	// partial_block rejects negative counts and overflow cleanly.
	_, perr1 := tape.partial_block(-1, 0, 0, 0, 0, .Last, context.allocator)
	testing.expect_value(t, perr1, runtime.Allocator_Error.Invalid_Argument)
	_, perr2 := tape.partial_block(0, max(int) / 2, 0, 0, 0, .Last, context.allocator)
	testing.expect_value(t, perr2, runtime.Allocator_Error.Out_Of_Memory)

	// demand_of under nil_allocator returns Out_Of_Memory cleanly.
	path := [1]tape.Step{tape.Name("a")}
	paths := [1][]tape.Step{path[:]}
	_, derr := tape.demand_of(paths[:], nil, nil, false, mem.nil_allocator())
	testing.expect_value(t, derr, runtime.Allocator_Error.Out_Of_Memory)

	// demand_of sized free: verify exact bytes freed equals bytes allocated, including >64-step heap scratch fallback.
	Sized_Tracker :: struct {
		backing: runtime.Allocator,
		held:    int,
	}
	tracker := Sized_Tracker{backing = context.allocator}
	track_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		tr := (^Sized_Tracker)(data)
		res, err := tr.backing.procedure(tr.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil {
			#partial switch mode {
			case .Alloc, .Alloc_Non_Zeroed:
				tr.held += len(res)
			case .Free:
				tr.held -= old_size
			}
		}
		return res, err
	}
	talloc := runtime.Allocator{track_proc, &tracker}

	// Small trie (stack scratch fast path)
	d_small, err_s := tape.demand_of(paths[:], nil, nil, false, talloc)
	testing.expect_value(t, err_s, nil)
	testing.expect(t, tracker.held > 0)
	tape.destroy_demand(&d_small)
	testing.expect_value(t, tracker.held, 0)

	// Deep trie (>100 steps, forces heap scratch fallback)
	long_steps: [120]tape.Step
	for i in 0 ..< len(long_steps) {
		long_steps[i] = tape.Name("k")
	}
	long_paths := [1][]tape.Step{long_steps[:]}
	d_big, err_b := tape.demand_of(long_paths[:], nil, nil, false, talloc)
	testing.expect_value(t, err_b, nil)
	testing.expect_value(t, len(d_big.nodes), 121)
	tape.destroy_demand(&d_big)
	testing.expect_value(t, tracker.held, 0)
}

@(test)
read_stream_and_token_edge_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// number_respell guards invalid/empty spans.
	testing.expect_value(t, tape.number_respell(nil, 0, 0), u16(0))
	testing.expect_value(t, tape.number_respell(transmute([]u8)string("12"), 1, 5), u16(0))

	// piece_window overflow guard & records nil guards.
	p := tape.Pieces{from = u64(max(int)), keep = u64(max(int))}
	_, werr := tape.piece_window(&p, []u8{1, 2, 3, 4})
	testing.expect_value(t, werr, tape.Error(tape.Exceeded{at = u64(max(int)), kind = .Memory}))
	out: [2]tape.Record
	testing.expect_value(t, tape.records_validate(nil, out[:]), 0)
	testing.expect_value(t, tape.records_window(nil, nil), tape.Error(tape.Bad_Option{"pieces"}))

	// node_text_read rejects negative room without slice panic.
	neg_fmt := tape.Format {
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return -1 },
	}
	neg_tok := tape.Node{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE}
	_, neg_ok := tape.node_text_read(&neg_fmt, []u8{'x'}, neg_tok, context.allocator)
	testing.expect(t, !neg_ok)

	// base64_encode_group masks unused tail bytes for k == 1 and k == 2.
	b64_dst: [4]u8
	got1 := string(tape.base64_encode_group({0x41, 0xFF, 0xFF}, 1, b64_dst[:]))
	testing.expect_value(t, got1, "QQ==")
	got2 := string(tape.base64_encode_group({0x41, 0x42, 0xFF}, 2, b64_dst[:]))
	testing.expect_value(t, got2, "QUI=")

	// stream_same_text ignores empty chunks (leading, middle, and trailing).
	Chunk_Reader :: struct {
		chunks: [][]u8,
		idx:    int,
	}
	c_init :: proc "contextless" (src: []u8, tok: tape.Token) -> Chunk_Reader {
		_ = src
		if tok.lo == 0 {
			@(static) a := [4][]u8{{}, {'h', 'i'}, {}, {}}
			return {chunks = a[:]}
		}
		@(static) b := [2][]u8{{'h'}, {'i'}}
		return {chunks = b[:]}
	}
	c_next :: proc "contextless" (r: ^Chunk_Reader) -> ([]u8, bool) {
		if r.idx >= len(r.chunks) {
			return nil, false
		}
		c := r.chunks[r.idx]
		r.idx += 1
		return c, true
	}
	t_a := tape.Token{lo = 0, n = 2, kind = .String, spelling = tape.SPELLING_DECODE}
	t_b := tape.Token{lo = 1, n = 2, kind = .String, spelling = tape.SPELLING_DECODE}
	testing.expect(t, tape.stream_same_text(nil, t_a, nil, t_b, c_init, c_next))

	// small_repeats detects a numeric key colliding in text with a string key (e.g. YAML/CBOR `1` and `"1"`).
	num_str_fmt := tape.Format {
		dups = .Last,
		same_text = proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
			return a.n == b.n && string(src[a.lo:][:a.n]) == string(other[b.lo:][:b.n])
		},
	}
	ns_src := transmute([]u8)string("1a1b")
	ns_nodes := [5]tape.Node {
		container(0, 5, 2, .Object),
		{lo = 0, n = 1, kind = .Number, role = .Key},
		scalar(1, 1, .String),
		{lo = 2, n = 1, kind = .String, role = .Key},
		scalar(3, 1, .String),
	}
	ns_doc := tape.Document{src = ns_src, nodes = ns_nodes[:], format = &num_str_fmt}
	ns_idx := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&ns_idx)
	ns_r := tape.Reader{doc = &ns_doc, index = &ns_idx}
	// With `.Last`, member("1") must resolve to the second value (`b` at node 4), not short-circuit on node 2!
	got_v, got_p := tape.member(ns_r, tape.ROOT, "1", .Last)
	testing.expect_value(t, got_p, tape.Presence.Found)
	testing.expect_value(t, got_v, tape.Node_Index(4))
	// And iterating children must also keep both distinct keys (Number `1` and String `"1"`).
	ch, ch_p, ch_err := tape.children(ns_r, tape.ROOT, context.allocator)
	testing.expect(t, ch_err == nil && ch_p == .Found)
	defer tape.destroy_children(&ch)
	k1, v1, p1 := tape.next_child(ns_r, &ch)
	k2, v2, p2 := tape.next_child(ns_r, &ch)
	_, _, p3 := tape.next_child(ns_r, &ch)
	testing.expect(t, p1 == .Found && k1 == 1 && v1 == 2)
	testing.expect(t, p2 == .Found && k2 == 3 && v2 == 4)
	testing.expect_value(t, p3, tape.Presence.Missing)
}

@(test)
markup_content_pure_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	empty_doc := tape.Document{}
	s0, ok0 := tape.markup_content(&empty_doc, tape.ROOT, context.allocator)
	testing.expect(t, ok0 && s0 == "")
	s1, ok1 := tape.markup_content(&empty_doc, tape.NO_NODE, context.allocator)
	testing.expect(t, ok1 && s1 == "")
	s2, ok2 := tape.markup_content(&empty_doc, tape.Node_Index(99), context.allocator)
	testing.expect(t, ok2 && s2 == "")

	ovf_fmt := tape.Format {
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return max(int) },
	}
	ovf_nodes := [3]tape.Token {
		{kind = .Object, role = .Value, n = 3},
		{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE},
		{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE},
	}
	ovf_src := []u8{'x'}
	ovf_doc := tape.Document{src = ovf_src, nodes = ovf_nodes[:], format = &ovf_fmt}
	s_ovf, ok_ovf := tape.markup_content(&ovf_doc, tape.ROOT, context.allocator)
	testing.expect(t, !ok_ovf && s_ovf == "")

	fail_fmt := tape.Format {
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return 4 },
		decode = proc "contextless" (_: []u8, _: tape.Node, _: []u8, _: ^tape.Format_Ext) -> (string, bool) { return "", false },
	}
	fail_nodes := [1]tape.Token {
		{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE},
	}
	fail_doc := tape.Document{src = ovf_src, nodes = fail_nodes[:], format = &fail_fmt}
	s_fail, ok_fail := tape.markup_content(&fail_doc, tape.ROOT, context.allocator)
	testing.expect(t, !ok_fail && s_fail == "")
}

@(test)
document_entries_hold_no_address :: proc(t: ^testing.T) {
	testkit.deadline(t)
	checked := 0
	for holder in ([]^runtime.Type_Info{type_info_of(tape.Document), type_info_of(tape.Partial), type_info_of(tape.Doc_Ext)}) {
		check_holder_lists(t, holder, holder != type_info_of(tape.Document), &checked)
	}
	testing.expect(t, checked >= 23)
}

@(private = "file")
check_holder_lists :: proc(t: ^testing.T, info: ^runtime.Type_Info, check_scalars: bool, checked: ^int) {
	#partial switch v in runtime.type_info_base(info).variant {
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< v.field_count {
			ft := v.types[i]
			#partial switch fv in runtime.type_info_base(ft).variant {
			case ^runtime.Type_Info_Slice:
				checked^ += 1
				testing.expectf(t, holds_no_address(fv.elem), "%v.%s holds an address", info, v.names[i])
			case ^runtime.Type_Info_Struct, ^runtime.Type_Info_Union:
				check_holder_lists(t, ft, check_scalars, checked)
			case:
				if check_scalars {
					testing.expectf(t, holds_no_address(ft), "%v.%s holds an address", info, v.names[i])
				}
			}
		}
	case ^runtime.Type_Info_Union:
		for arm in v.variants {
			check_holder_lists(t, arm, check_scalars, checked)
		}
	}
}

@(private = "file")
holds_no_address :: proc(info: ^runtime.Type_Info) -> bool {
	#partial switch v in runtime.type_info_base(info).variant {
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< v.field_count {
			if !holds_no_address(v.types[i]) {
				return false
			}
		}
		return true
	case ^runtime.Type_Info_Union:
		for arm in v.variants {
			if !holds_no_address(arm) {
				return false
			}
		}
		return true
	case ^runtime.Type_Info_Array:
		return holds_no_address(v.elem)
	case ^runtime.Type_Info_Enumerated_Array:
		return holds_no_address(v.elem)
	case ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_Boolean, ^runtime.Type_Info_Rune, ^runtime.Type_Info_Enum, ^runtime.Type_Info_Bit_Set, ^runtime.Type_Info_Bit_Field:
		return true
	}
	return false
}

@(test)
text_is_ascii_fast_path_and_options_seams :: proc(t: ^testing.T) {
	testkit.deadline(t)
	non_ascii := []u8{0xC3, 0xA9, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'}
	nodes := [?]tape.Token {
		{lo = 0, n = u32(len(non_ascii)), kind = .String, role = .Value, spelling = tape.SPELLING_ASCII},
		{lo = 0, n = u32(len(non_ascii)), kind = .Plain, role = .Value, spelling = tape.SPELLING_ASCII},
		{lo = 0, n = u32(len(non_ascii)), kind = .String, role = .Value, spelling = 0},
		{lo = 2, n = 8, kind = .String, role = .Value, spelling = 0},
		{lo = 0, n = 2, kind = .Number, role = .Value, spelling = tape.number_spelling(0, 1, 0)},
		{lo = 0, n = 4, kind = .Null, role = .Value, spelling = tape.SPELLING_ASCII},
	}
	fmt := tape.Format{}
	doc := tape.Document{src = non_ascii, nodes = nodes[:], format = &fmt}

	ascii, ok := tape.text_is_ascii(&doc, 0, nil)
	testing.expect(t, ok && ascii)
	ascii, ok = tape.text_is_ascii(&doc, 1, nil)
	testing.expect(t, ok && ascii)
	ascii, ok = tape.text_is_ascii(&doc, 2, nil)
	testing.expect(t, ok && !ascii)
	ascii, ok = tape.text_is_ascii(&doc, 3, nil)
	testing.expect(t, ok && ascii)
	ascii, ok = tape.text_is_ascii(&doc, 4, nil)
	testing.expect(t, ok && !ascii)
	ascii, ok = tape.text_is_ascii(&doc, 5, nil)
	testing.expect(t, !ok && !ascii)
	ascii, ok = tape.text_is_ascii(&doc, tape.NO_NODE, nil)
	testing.expect(t, !ok && !ascii)

	def_opts := tape.Options{}
	testing.expect(t, def_opts.cancel == nil)
}

@(test)
layout_sizes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, size_of(tape.Budget), 32)
	testing.expect_value(t, size_of(tape.Caps), 4)
	testing.expect_value(t, size_of(tape.Token), 16)
	testing.expect_value(t, size_of(tape.Fact), 24)
	testing.expect_value(t, size_of(tape.Table), 32)
	when size_of(uintptr) == 8 {
		testing.expect_value(t, size_of(tape.Document), 120)
	}
}

@(test)
mapped_nodes_reserve_trim_clone_destroy :: proc(t: ^testing.T) {
	testkit.deadline(t)

	buf, reserved, ok := tape.nodes_reserve(262_144)
	when size_of(uintptr) == 8 && (ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD || ODIN_OS == .Windows) {
		testing.expect(t, ok && len(buf) == 262_144 && reserved >= 262_144 * size_of(tape.Node))
	}
	if ok {
		committed := 0
		testing.expect(t, tape.nodes_commit(buf, &committed, 1024))
		testing.expect(t, committed >= 1024 * size_of(tape.Node))
		testing.expect(t, !tape.nodes_commit(buf, &committed, len(buf) + 1))

		used := 512
		buf[0] = {kind = .Array, role = .Value, n = u32(used), spelling = u16(used - 1)}
		for i in 1 ..< used {
			buf[i] = {lo = u64(i), n = 1, kind = .Number, role = .Value}
		}
		trimmed := tape.nodes_trim_tail(buf, used, reserved, committed)
		testing.expect_value(t, len(trimmed), used)
		testing.expect_value(t, trimmed[0].n, u32(used))
		testing.expect_value(t, trimmed[used - 1].lo, u64(used - 1))

		mapped_doc := tape.Document {
			nodes     = trimmed,
			flags     = {.Mapped_Nodes},
			allocator = context.allocator,
		}
		cloned, cerr := tape.clone_document(&mapped_doc, context.allocator)
		testing.expect_value(t, cerr, nil)
		testing.expect(t, .Mapped_Nodes not_in cloned.flags)
		testing.expect_value(t, len(cloned.nodes), used)
		testing.expect_value(t, cloned.nodes[used - 1].lo, u64(used - 1))

		tape.destroy_document(&mapped_doc)
		testing.expect(t, raw_data(mapped_doc.nodes) == nil && mapped_doc.flags == {})
		tape.destroy_document(&cloned)
		testing.expect(t, raw_data(cloned.nodes) == nil)
	}

	zbuf, zres, zok := tape.nodes_reserve(65_536)
	if zok {
		zcom := 0
		testing.expect(t, tape.nodes_commit(zbuf, &zcom, 64))
		ztrimmed := tape.nodes_trim_tail(zbuf, 0, zres, zcom)
		testing.expect(t, ztrimmed == nil && raw_data(ztrimmed) == nil)
	}
}

@(test)
credit_attribute_and_partial_root_namespace :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// without_credit preserves non-credit spelling bits (e.g. YAML explicit block-scalar indent bits).
	raw_indent := tape.SPELLING_DECODE | u16(3 << 6)
	testing.expect_value(t, tape.without_credit(raw_indent), raw_indent)
	with_cred := tape.credit_spelling(5)
	testing.expect_value(t, tape.without_credit(with_cred), tape.SPELLING_DECODE)

	// attribute propagates format bits to name when Name_Decodes is set, guards EOF unclosed quote, and handles DTD defaults.
	src := transmute([]u8)string(`VIEWBOX="0 0" a="xy x CDATA "def"`)
	doc := tape.Document{src = src}
	f_foreign := tape.Fact{lo = 0, n = 13, spelling = 7, kind = .Attribute, marks = transmute(tape.Fact_Marks)(transmute(u8)tape.Fact_Marks{.Name_Decodes} | u8(1 << 4))}
	n1, v1 := tape.attribute(&doc, f_foreign)
	testing.expect_value(t, n1.spelling, tape.SPELLING_DECODE | (u16(1 << 4) << 8))
	testing.expect_value(t, string(src[v1.lo:][:v1.n]), "0 0")

	f_eof := tape.Fact{lo = 14, n = 5, spelling = 1, kind = .Attribute}
	_, v2 := tape.attribute(&doc, f_eof)
	testing.expect_value(t, string(src[v2.lo:][:v2.n]), "xy")

	f_dtd := tape.Fact{lo = 20, n = 13, spelling = 1, kind = .Attribute}
	n3, v3 := tape.attribute(&doc, f_dtd)
	testing.expect_value(t, string(src[n3.lo:][:n3.n]), "x")
	testing.expect_value(t, string(src[v3.lo:][:v3.n]), "def")

	// namespace on ROOT returns .Not_Loaded for partial docs without whole Markup_Ext, .Missing otherwise.
	partial := tape.Partial{}
	pdoc := tape.Document{partial = &partial}
	_, p := tape.namespace(&pdoc, tape.ROOT)
	testing.expect_value(t, p, tape.Presence.Not_Loaded)
	ext := tape.Doc_Ext{format = tape.Markup_Ext{whole = true}}
	pdoc.ext = &ext
	_, p = tape.namespace(&pdoc, tape.ROOT)
	testing.expect_value(t, p, tape.Presence.Missing)
}
