package tape_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(test)
document_nil_and_allocator_safety :: proc(t: ^testing.T) {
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
document_clone_oom_borrowed_and_ext_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// clone_document(nil) is a safe no-op; double-destroy is idempotent.
	nil_clone, nil_err := tape.clone_document(nil, context.allocator)
	testing.expect(t, nil_err == nil && nil_clone.nodes == nil && nil_clone.partial == nil)
	tape.destroy_document(&nil_clone)
	tape.destroy_document(&nil_clone)

	// Mid-clone OOM rollback must leave zero leaked allocations.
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
		fa := testkit.Failing{backing = mem.tracking_allocator(&track), fail_at = limit, sticky = true}
		cloned, cerr := tape.clone_document(&orig, testkit.failing_allocator(&fa))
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

@(test)
test_build_parents_node_end_raw_span_and_date_tagged :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `build_parents` on nil/empty, nested tree, and deep (>64) nesting spilling to heap stack.
	{
		p_nil, e_nil := tape.build_parents(nil, context.allocator)
		testing.expect(t, e_nil == nil && p_nil == nil)

		empty_doc: tape.Document
		p_emp, e_emp := tape.build_parents(&empty_doc, context.allocator)
		testing.expect(t, e_emp == nil && p_emp == nil)

		// Root object: {"a": [1, 2], "b": "hi"}
		src := transmute([]u8)string(`{"a":[1,2],"b":"hi"}`)
		nodes := [?]tape.Node {
			{lo = 0, n = 8, kind = .Object, role = .Value, spelling = 2},
			{lo = 2, n = 1, kind = .String, role = .Key},
			{lo = 5, n = 3, kind = .Array, role = .Value, spelling = 2},
			{lo = 6, n = 1, kind = .Number, role = .Value},
			{lo = 8, n = 1, kind = .Number, role = .Value},
			{lo = 12, n = 1, kind = .String, role = .Key},
			{lo = 16, n = 2, kind = .String, role = .Value},
			{lo = 19, n = 0, kind = .Null, role = .Value},
		}
		// Fix root subtree size to 7 nodes (indices 0..6).
		nodes_small := nodes[:7]
		nodes_small[0].n = 7
		bounds_fn :: proc "contextless" (_: []u8, tok: tape.Token) -> (u8, u8) {
			if tok.kind == .String { return 1, 1 }
			return 0, 0
		}
		close_fn :: proc "contextless" (d: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
			if at == 2 { return 10, true }
			return 0, false
		}
		f := tape.Format{name = "mock", bounds = bounds_fn, close_end = close_fn}
		doc := tape.Document{src = src, nodes = nodes_small, format = &f, root_close = u64(len(src))}

		parents, perr := tape.build_parents(&doc, context.allocator)
		testing.expect_value(t, perr, nil)
		defer delete(parents)
		testing.expect_value(t, len(parents), 7)
		testing.expect_value(t, parents[0], tape.NO_NODE)
		testing.expect_value(t, parents[1], tape.Node_Index(0))
		testing.expect_value(t, parents[2], tape.Node_Index(0))
		testing.expect_value(t, parents[3], tape.Node_Index(2))
		testing.expect_value(t, parents[4], tape.Node_Index(2))
		testing.expect_value(t, parents[5], tape.Node_Index(0))
		testing.expect_value(t, parents[6], tape.Node_Index(0))

		// OOM returns error without leak.
		_, oom_err := tape.build_parents(&doc, mem.nil_allocator())
		testing.expect_value(t, oom_err, runtime.Allocator_Error.Out_Of_Memory)

		// `node_end` and `node_raw_span`.
		testing.expect_value(t, tape.node_end(&doc, 0), u64(len(src)))
		testing.expect_value(t, tape.node_end(&doc, 2), u64(10))
		testing.expect_value(t, tape.node_end(&doc, 3), u64(7))
		testing.expect_value(t, tape.node_end(&doc, 99), u64(0))

		lo0, hi0, ok0 := tape.node_raw_span(&doc, 0)
		testing.expect(t, ok0 && string(doc.src[lo0:hi0]) == `{"a":[1,2],"b":"hi"}`)
		lo2, hi2, ok2 := tape.node_raw_span(&doc, 2)
		testing.expect(t, ok2 && string(doc.src[lo2:hi2]) == `[1,2]`)
		lo6, hi6, ok6 := tape.node_raw_span(&doc, 6)
		testing.expect(t, ok6 && string(doc.src[lo6:hi6]) == `"hi"`)
		_, _, ok_bad := tape.node_raw_span(&doc, 99)
		testing.expect(t, !ok_bad)
	}

	// Deep (>64) nested arrays spill `build_parents` stack cleanly.
	{
		DEPTH :: 80
		deep_nodes := make([]tape.Node, DEPTH + 1)
		defer delete(deep_nodes)
		for i in 0 ..< DEPTH {
			deep_nodes[i] = {kind = .Array, role = .Value, n = u32(DEPTH + 1 - i), spelling = 1}
		}
		deep_nodes[DEPTH] = {kind = .Null, role = .Value, n = 0}
		ddoc := tape.Document{nodes = deep_nodes}
		dp, derr := tape.build_parents(&ddoc, context.allocator)
		testing.expect_value(t, derr, nil)
		defer delete(dp)
		testing.expect_value(t, dp[0], tape.NO_NODE)
		for i in 1 ..= DEPTH {
			testing.expect_value(t, dp[i], tape.Node_Index(i - 1))
		}
	}

	// 2. `is_date_tagged`: native `.Dates` flag, YAML `!!timestamp` / date `.Tag`, CBOR tag 0/1004, and MsgPack `.Ext_Tags` exclusion.
	{
		src := transmute([]u8)string("2026-01-01!!timestampdate-local!custom")
		nodes := [?]tape.Node {
			{lo = 0, n = 7, kind = .Array, role = .Value, spelling = 6},
			{lo = 0, n = 10, kind = .String, role = .Value, spelling = tape.date_bits(.Local_Date)}, // native .Dates
			{lo = 0, n = 10, kind = .String, role = .Value},                                         // YAML !!timestamp
			{lo = 0, n = 10, kind = .String, role = .Value},                                         // date-local tag
			{lo = 0, n = 10, kind = .String, role = .Value},                                         // CBOR tag 0
			{lo = 0, n = 10, kind = .String, role = .Value},                                         // CBOR tag 1004
			{lo = 0, n = 10, kind = .String, role = .Value},                                         // custom non-date tag
		}
		facts := [?]tape.Fact {
			{lo = 10, n = 11, node = 2, kind = .Tag},
			{lo = 21, n = 10, node = 3, kind = .Tag},
			{node = 4, value_at = 0, kind = .Tag_Number},
			{node = 5, value_at = 1004, kind = .Tag_Number},
			{lo = 31, n = 7, node = 6, kind = .Tag},
		}
		doc := tape.Document {
			src     = src,
			nodes   = nodes[:],
			facts   = facts[:],
			present = {.Tag, .Tag_Number},
			flags   = {.Dates},
		}
		testing.expect(t, !tape.is_date_tagged(&doc, 0))
		testing.expect(t, tape.is_date_tagged(&doc, 1))
		testing.expect(t, tape.is_date_tagged(&doc, 2))
		testing.expect(t, tape.is_date_tagged(&doc, 3))
		testing.expect(t, tape.is_date_tagged(&doc, 4))
		testing.expect(t, tape.is_date_tagged(&doc, 5))
		testing.expect(t, !tape.is_date_tagged(&doc, 6))
		testing.expect(t, !tape.is_date_tagged(&doc, 99))

		// MessagePack `.Ext_Tags` ignores `.Tag_Number` 0 (user extension type, not CBOR timestamp).
		mp_fmt := tape.Format{name = "msgpack", caps = {.Ext_Tags}}
		doc.format = &mp_fmt
		testing.expect(t, !tape.is_date_tagged(&doc, 4))
		testing.expect(t, !tape.is_date_tagged(&doc, 5))
	}
}
