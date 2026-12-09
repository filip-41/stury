package tape_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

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

	// node_text / text_room handle synthetic documents with `format == nil` without nil-deref.
	nil_src := []u8{'4', '2'}
	nil_nodes := [2]tape.Node{
		{lo = 0, n = 2, kind = .Number, role = .Value},
		{lo = 0, n = 2, kind = .Number, role = .Key},
	}
	nil_doc := tape.Document{src = nil_src, nodes = nil_nodes[:]}
	s_nil, ok_nil := tape.node_text(&nil_doc, tape.Node_Index(0), nil)
	testing.expect(t, ok_nil && s_nil == "42")
	testing.expect_value(t, tape.text_room(&nil_doc, nil_nodes[0]), 0)
	_, ok_nkey := tape.node_text(&nil_doc, tape.Node_Index(1), nil)
	testing.expect(t, !ok_nkey)
	testing.expect_value(t, tape.text_room(&nil_doc, nil_nodes[1]), -1)
	nil_esc := tape.Node{lo = 0, n = 2, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE}
	_, ok_esc := tape.node_text(&nil_doc, nil_esc, nil)
	testing.expect(t, !ok_esc)
	testing.expect_value(t, tape.text_room(&nil_doc, nil_esc), -1)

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

	// Invalid `nodes_reserve` sizes fail cleanly without panicking or allocating.
	for bad_n in ([]int{0, -1, min(int), max(int), max(int) / size_of(tape.Node)}) {
		nbuf, nres, nok := tape.nodes_reserve(bad_n)
		testing.expect(t, !nok && nbuf == nil && nres == 0)
	}
	tape.nodes_unmap(nil)

	buf, reserved, ok := tape.nodes_reserve(262_144)
	when size_of(uintptr) == 8 && (ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD || ODIN_OS == .Windows) {
		testing.expect(t, ok && len(buf) == 262_144 && reserved >= 262_144 * size_of(tape.Node))
	} else {
		testing.expect(t, !ok && buf == nil && reserved == 0)
		testing.expect_value(t, tape.nodes_mapped_bytes(1024), 0)
		dummy := [4]tape.Node{}
		testing.expect(t, tape.nodes_commit(dummy[:], nil, 0))
		testing.expect(t, !tape.nodes_commit(dummy[:], nil, 1))
		testing.expect(t, tape.nodes_trim_tail(dummy[:], 2, 0) == nil)
		testing.expect(t, tape.nodes_trim_tail(dummy[:0], 2, 4096) == nil)
	}
	if ok {
		committed := 0
		testing.expect(t, tape.nodes_commit(buf, nil, 0))
		testing.expect(t, !tape.nodes_commit(buf, nil, 64))
		when ODIN_OS == .Windows {
			neg_committed := -4096
			testing.expect(t, !tape.nodes_commit(buf, &neg_committed, 64))
		}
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

		// Chained trim with default `committed_bytes = 0` (`dups.odin` path).
		trimmed_bytes := tape.nodes_mapped_bytes(len(trimmed))
		trimmed2 := tape.nodes_trim_tail(trimmed, 256, trimmed_bytes)
		testing.expect_value(t, len(trimmed2), 256)
		testing.expect_value(t, trimmed2[255].lo, u64(255))

		mapped_doc := tape.Document {
			nodes     = trimmed2,
			flags     = {.Mapped_Nodes},
			allocator = context.allocator,
		}
		cloned, cerr := tape.clone_document(&mapped_doc, context.allocator)
		testing.expect_value(t, cerr, nil)
		testing.expect(t, .Mapped_Nodes not_in cloned.flags)
		testing.expect_value(t, len(cloned.nodes), 256)
		testing.expect_value(t, cloned.nodes[255].lo, u64(255))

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

	// `len(buf) == 0 && used_nodes > 0` must unmap/release and return nil instead of leaking.
	ebuf, eres, eok := tape.nodes_reserve(65_536)
	if eok {
		etrimmed := tape.nodes_trim_tail(ebuf[:0], 5, eres)
		testing.expect(t, etrimmed == nil && raw_data(etrimmed) == nil)
	}
}

@(test)
spelling_budget_attribute_and_partial_root_namespace :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Bits 5..10 are reclaimed from `SPELLING_SHARED` (0x001F), keeping them free for formats (e.g. YAML block indent).
	testing.expect_value(t, tape.SPELLING_SHARED, u16(0x001F))
	testing.expect_value(t, u16(0x3F << 5) & tape.SPELLING_SHARED, u16(0))
	testing.expect_value(t, size_of(tape.Token), 16)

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

@(test)
wave2_bug_fixes_and_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. pointer_of under mem.nil_allocator() (returns (nil, nil)) must return .Out_Of_Memory cleanly.
	steps := [?]tape.Step{tape.Name("a"), tape.Index(0)}
	ptr, perr := tape.pointer_of(steps[:], mem.nil_allocator())
	testing.expect_value(t, perr, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, ptr, "")

	// 2. make_tabular_ext (>= 8 columns) under mem.nil_allocator() must return .Out_Of_Memory cleanly.
	tab_src := transmute([]u8)string("a,b,c,d,e,f,g,h")
	tab_keys: [8]tape.Node
	for i in 0 ..< 8 {
		tab_keys[i] = {lo = u64(i * 2), n = 1, kind = .Plain, role = .Key}
	}
	_, terr := tape.make_tabular_ext(tab_src, tab_keys[:], .Last, 1, mem.nil_allocator())
	testing.expect_value(t, terr, runtime.Allocator_Error.Out_Of_Memory)

	// 3. decode_text / decode_text_into under mem.nil_allocator().
	dec_fmt := tape.Format {
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return 32 },
		decode = proc "contextless" (_: []u8, _: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
			if len(buf) < 32 {
				return "", false
			}
			buf[0] = 'x'
			return string(buf[:1]), true
		},
	}
	dec_tok := tape.Node{lo = 0, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_DECODE}
	dec_nodes := [1]tape.Node{dec_tok}
	dec_doc := tape.Document{src = []u8{'x'}, nodes = dec_nodes[:], format = &dec_fmt}
	_, owned, dstatus := tape.decode_text(&dec_doc, dec_tok, nil, mem.nil_allocator())
	testing.expect_value(t, dstatus, tape.Text_Decode_Status.Out_Of_Memory)
	testing.expect(t, owned == nil)

	nil_scratch: [dynamic]u8
	nil_scratch.allocator = mem.nil_allocator()
	_, istatus := tape.decode_text_into(&dec_doc, dec_tok, &nil_scratch)
	testing.expect_value(t, istatus, tape.Text_Decode_Status.Out_Of_Memory)

	// 4. namespace(nil, non-root) and place_at(nil, ...) return cleanly without nil deref.
	ns_u, ns_p := tape.namespace(nil, tape.Node_Index(1))
	testing.expect(t, ns_u == "" && ns_p == .Missing)
	testing.expect(t, !tape.place_at(nil, nil, 0).ok)

	// 5. fact guards: attribute_fact range, tag_number_fact u64 wrap, style out-of-range value_at.
	_, aok1 := tape.attribute_fact(tape.ROOT, 10, 1, 5)
	testing.expect(t, !aok1)
	_, aok2 := tape.attribute_fact(tape.ROOT, 0, 1, u64(max(u32)) + 1)
	testing.expect(t, !aok2)
	wrapped_f := tape.tag_number_fact([]u8{1, 2}, &dec_fmt, tape.Fact{lo = max(u64), n = 1, kind = .Tag_Number})
	testing.expect_value(t, wrapped_f.value_at, u32(0))
	bad_style_facts := [1]tape.Fact{{node = tape.ROOT, kind = .Style, value_at = 999}}
	bad_style_doc := tape.Document{nodes = dec_nodes[:], facts = bad_style_facts[:], present = {.Style}}
	testing.expect_value(t, tape.style(&bad_style_doc, tape.ROOT), tape.Style.None)

	// 6. length / children / named on empty document or out-of-range node index return .Missing safely.
	empty_doc := tape.Document{}
	empty_r := tape.Reader{doc = &empty_doc}
	ln, lp, lerr := tape.length(empty_r, tape.ROOT, context.allocator)
	testing.expect(t, lerr == nil && ln == 0 && lp == .Missing)
	ch, cp, cerr := tape.children(empty_r, tape.Node_Index(5), context.allocator)
	testing.expect(t, cerr == nil && cp == .Missing)
	tape.destroy_children(&ch)
	nc, np := tape.named(empty_r, tape.ROOT, "x")
	testing.expect_value(t, np, tape.Presence.Missing)
	tape.destroy_children(&nc)

	// 7. index_in handles min(i64) without signed overflow.
	_, in_ok := tape.index_in(min(i64), 10)
	testing.expect(t, !in_ok)

	// 8. Doc_Index lazy table: 1st indexed container uses MRU cache without table; 2nd allocates table & preserves both.
	wide_src: [dynamic]u8
	defer delete(wide_src)
	wide_nodes: [dynamic]tape.Node
	defer delete(wide_nodes)
	append(&wide_nodes, tape.Node{kind = .Array, spelling = 2})
	obj_idxs: [2]tape.Node_Index
	for oi in 0 ..< 2 {
		obj_idxs[oi] = tape.Node_Index(len(wide_nodes))
		append(&wide_nodes, tape.Node{kind = .Object, n = 1 + 2 * 10, spelling = 10})
		for ki in 0 ..< 10 {
			klo := u64(len(wide_src))
			append(&wide_src, 'k', u8('0' + oi), '_', u8('0' + ki))
			vlo := u64(len(wide_src))
			append(&wide_src, u8('a' + ki))
			append(&wide_nodes, tape.Node{lo = klo, n = 4, kind = .String, role = .Key})
			append(&wide_nodes, tape.Node{lo = vlo, n = 1, kind = .String, role = .Value})
		}
	}
	wide_nodes[0].n = u32(len(wide_nodes))
	wfmt := tape.Format {
		dups = .Last,
		same_text = proc "contextless" (a: []u8, ta: tape.Token, b: []u8, tb: tape.Token) -> bool {
			return ta.n == tb.n && string(a[ta.lo:][:ta.n]) == string(b[tb.lo:][:tb.n])
		},
		key_hash = proc "contextless" (a: []u8, ta: tape.Token) -> u32 {
			return tape.text_hash(a[ta.lo:][:ta.n])
		},
	}
	wdoc := tape.Document{src = wide_src[:], nodes = wide_nodes[:], format = &wfmt}
	widx := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&widx)
	wr := tape.Reader{doc = &wdoc, index = &widx}
	// First object indexed: `table` stays nil while MRU serves both hits and misses.
	v0, p0 := tape.member(wr, obj_idxs[0], "k0_7")
	testing.expect(t, p0 == .Found && v0 == obj_idxs[0] + 1 + 2 * 7 + 1)
	testing.expect_value(t, len(widx.table), 0)
	_, pm := tape.member(wr, obj_idxs[0], "missing")
	testing.expect_value(t, pm, tape.Presence.Missing)
	// Second object indexed: `table` materializes and both objects remain reachable.
	v1, p1 := tape.member(wr, obj_idxs[1], "k1_3")
	testing.expect(t, p1 == .Found && v1 == obj_idxs[1] + 1 + 2 * 3 + 1)
	testing.expect(t, len(widx.table) >= 16)
	v0b, p0b := tape.member(wr, obj_idxs[0], "k0_9")
	testing.expect(t, p0b == .Found && v0b == obj_idxs[0] + 1 + 2 * 9 + 1)
}

@(test)
document_clone_oom_borrowed_and_ext_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// clone_document(nil) is a safe no-op; double-destroy is idempotent.
	nil_clone, nil_err := tape.clone_document(nil, context.allocator)
	testing.expect(t, nil_err == nil && nil_clone.nodes == nil && nil_clone.partial == nil)
	tape.destroy_document(&nil_clone)
	tape.destroy_document(&nil_clone)

	// Mid-clone OOM rollback must leave zero leaked allocations.
	Fail_After :: struct {
		backing: runtime.Allocator,
		allow:   int,
	}
	fail_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		f := (^Fail_After)(data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed {
			if f.allow <= 0 {
				return nil, .Out_Of_Memory
			}
			f.allow -= 1
		}
		return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}

	src_bytes := make([]u8, 4, context.allocator)
	copy(src_bytes, "true")
	nodes := make([]tape.Node, 1, context.allocator)
	nodes[0] = {lo = 0, n = 4, kind = .True, role = .Value}
	facts := make([]tape.Fact, 1, context.allocator)
	facts[0] = {node = tape.ROOT, kind = .Comment, lo = 0, n = 1}
	counts := make([]tape.Child_Count, 1, context.allocator)
	counts[0] = {node = tape.ROOT, count = 1}
	ext, ext_err := tape.ext_make({
		format = tape.Markup_Ext {
			scopes   = []tape.Markup_Scope{{node = tape.ROOT, end = 1, parent = tape.NO_SCOPE}},
			uris     = []tape.Markup_Uri{{fact = 0, lo = 0, n = 1}},
			uri_text = []u8{'u'},
			dtd      = {bytes = []u8{'d'}},
		},
	}, context.allocator)
	testing.expect(t, ext_err == nil && ext != nil)
	part, part_err := tape.partial_block(1, 1, 1, 1, 2, .Last, context.allocator)
	testing.expect(t, part_err == nil && part != nil)
	part.starts[0], part.starts[1] = 0, 1

	orig := tape.Document {
		src       = src_bytes,
		nodes     = nodes,
		facts     = facts,
		counts    = counts,
		ext       = ext,
		partial   = part,
		flags     = {.Owns_Src},
		allocator = context.allocator,
	}
	defer tape.destroy_document(&orig)

	for limit in 0 ..< 6 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fa := Fail_After{backing = mem.tracking_allocator(&track), allow = limit}
		cloned, cerr := tape.clone_document(&orig, {fail_proc, &fa})
		testing.expect_value(t, cerr, runtime.Allocator_Error.Out_Of_Memory)
		testing.expect(t, cloned.nodes == nil && cloned.partial == nil && cloned.ext == nil)
		testing.expect_value(t, len(track.allocation_map), 0)
		mem.tracking_allocator_destroy(&track)
	}

	// Full `.Owns_Src` clone copies `src` and destroys cleanly.
	full_clone, ferr := tape.clone_document(&orig, context.allocator)
	testing.expect(t, ferr == nil && raw_data(full_clone.src) != raw_data(orig.src) && string(full_clone.src) == "true")
	tape.destroy_document(&full_clone)
	tape.destroy_document(&full_clone)

	// `.Borrowed` + non-nil `partial` clone preserves `.Borrowed`, borrows backing slices, and clones only `partial`.
	bpart, bperr := tape.partial_block(1, 1, 0, 0, 0, .Last, context.allocator)
	testing.expect(t, bperr == nil && bpart != nil)
	bpart.starts[0], bpart.starts[1] = 0, 1
	bpart.kept, bpart.missing, bpart.names = orig.partial.kept, orig.partial.missing, orig.partial.names
	borrowed := tape.Document {
		src       = orig.src,
		nodes     = orig.nodes,
		facts     = orig.facts,
		counts    = orig.counts,
		ext       = orig.ext,
		partial   = bpart,
		flags     = {.Borrowed},
		allocator = context.allocator,
	}
	defer tape.destroy_document(&borrowed)
	bclone, bcerr := tape.clone_document(&borrowed, context.allocator)
	testing.expect(t, bcerr == nil && .Borrowed in bclone.flags)
	testing.expect(t, raw_data(bclone.nodes) == raw_data(orig.nodes) && bclone.ext == orig.ext)
	testing.expect(t, bclone.partial != nil && bclone.partial != borrowed.partial)
	testing.expect(t, raw_data(bclone.partial.kept) == raw_data(orig.partial.kept))
	tape.destroy_document(&bclone)
	tape.destroy_document(&bclone)

	// `ext_make` across `Html_Ext` and `Tabular_Ext`, plus `nil_allocator` failure.
	hext, herr := tape.ext_make({
		format = tape.Html_Ext{ends = []tape.Html_End{{node = tape.ROOT, end = 4}}, infer = true},
	}, context.allocator)
	testing.expect(t, herr == nil && hext != nil)
	free(hext, context.allocator)
	_, nil_ext_err := tape.ext_make({
		format = tape.Tabular_Ext{tables = []tape.Table{{node = tape.ROOT, width = 1}}},
	}, mem.nil_allocator())
	testing.expect_value(t, nil_ext_err, runtime.Allocator_Error.Out_Of_Memory)
}
