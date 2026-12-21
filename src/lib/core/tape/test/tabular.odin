package tape_test

import "base:runtime"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(private = "file")
Tab10 :: struct { src: []u8, keys, nodes: []tape.Node, slots: []u32 }

@(private = "file")
make_tab10 :: proc() -> (r: Tab10) {
	r.src = transmute([]u8)string("c0,c1,c2,c3,c4,c5,c6,c7,c8,c9\n0,1,2,3,4,5,6,7,8,9\n0,1,2,3\n")
	r.keys = make([]tape.Node, 10)
	for i in 0 ..< 10 { r.keys[i] = scalar(i * 3, 2, .Plain, .Key) }
	r.nodes = make([]tape.Node, 1 + 11 + 5)
	r.nodes[0] = container(0, len(r.nodes), 2, .Array)
	r.nodes[1] = container(30, 11, 10, .Object)
	for i in 0 ..< 10 { r.nodes[2 + i] = scalar(30 + i * 2, 1, .Plain) }
	r.nodes[12] = container(50, 5, 4, .Object)
	for i in 0 ..< 4 { r.nodes[13 + i] = scalar(50 + i * 2, 1, .Plain) }
	r.slots = make([]u32, 32)
	_ = tape.fill_tabular_slots(r.src, &TWICE, r.keys, r.slots)
	return
}

@(test)
tabular_row_table_keys_and_dups_last :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Non-tabular document (nil `ext`) and non-tabular `Format_Ext` (`Html_Ext`).
	plain_src := transmute([]u8)string("x")
	plain_nodes := []tape.Node{container(0, 2, 1, .Array), scalar(0, 1, .Plain)}
	plain_doc := tape.Document{src = plain_src, nodes = plain_nodes, format = &TWICE}

	keys, ok := tape.row_table_keys(&plain_doc, 0)
	testing.expect(t, !ok && keys == nil)
	keys, ok = tape.row_table_keys(&plain_doc, 1)
	testing.expect(t, !ok && keys == nil)

	testing.expect(t, !tape.tabular_dups_last(&plain_doc, 1, 2))
	testing.expect(t, !tape.tabular_dups_last(&plain_doc, 2, 2))

	html_ext := tape.Doc_Ext{format = tape.Html_Ext{}}
	html_doc := tape.Document{src = plain_src, nodes = plain_nodes, format = &TWICE, ext = &html_ext}
	keys, ok = tape.row_table_keys(&html_doc, 0)
	testing.expect(t, !ok && keys == nil)
	testing.expect(t, !tape.tabular_dups_last(&html_doc, 1, 2))

	// Tabular document wrapped inside an outer array so we also test a node outside the table.
	// Layout:
	//   0: outer Array (n = 7)
	//   1: table Array (n = 5)   <- t.node = 1
	//   2: row 0 Object (n = 3)
	//   3: cell "v1"
	//   4: cell "v2"
	//   5: row 1 Object (n = 1, empty)
	//   6: trailing sibling Object outside table (n = 1)
	src := transmute([]u8)string("k1,k2\nv1,v2\n")
	nodes := []tape.Node{
		container(0, 7, 2, .Array),
		container(0, 5, 2, .Array),
		container(6, 3, 2, .Object),
		scalar(6, 2, .Plain),
		scalar(9, 2, .Plain),
		container(12, 1, 0, .Object),
		container(12, 1, 0, .Object),
	}
	hdr := []tape.Node{scalar(0, 2, .Plain, .Key), scalar(3, 2, .Plain, .Key)}
	ext := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 1, keys_lo = 0, keys_n = 2, first_row = 2, unique_keys = true}},
			keys   = hdr,
			dups   = .Last,
		},
	}
	doc := tape.Document{src = src, nodes = nodes, format = &TWICE, ext = &ext}

	// Node before table, table root itself, scalar cell, and node past table all return false.
	keys, ok = tape.row_table_keys(&doc, 0)
	testing.expect(t, !ok && keys == nil)
	keys, ok = tape.row_table_keys(&doc, 1)
	testing.expect(t, !ok && keys == nil)
	keys, ok = tape.row_table_keys(&doc, 3)
	testing.expect(t, !ok && keys == nil)
	keys, ok = tape.row_table_keys(&doc, 6)
	testing.expect(t, !ok && keys == nil)

	// Row objects return header keys + true; `table_keys` matches table root only.
	keys, ok = tape.row_table_keys(&doc, 2)
	testing.expect(t, ok && len(keys) == 2 && keys[0] == hdr[0] && keys[1] == hdr[1])
	keys, ok = tape.row_table_keys(&doc, 5)
	testing.expect(t, ok && len(keys) == 2)
	tk_root, is_tbl := tape.table_keys(&doc, 1)
	testing.expect(t, is_tbl && len(tk_root) == 2 && tk_root[1] == hdr[1])
	_, is_tbl = tape.table_keys(&doc, 2)
	testing.expect(t, !is_tbl)

	// `tabular_dups_last` across `.Default`, `.First`, `.All`, `.Last`, and `kept >= total` vs `kept < total`.
	for pol in ([]tape.Duplicates{.Default, .First, .All, .Last}) {
		(&ext.format.(tape.Tabular_Ext)).dups = pol
		testing.expect_value(t, tape.tabular_dups_last(&doc, 2, 2), false)
		testing.expect_value(t, tape.tabular_dups_last(&doc, 3, 2), false)
		testing.expect_value(t, tape.tabular_dups_last(&doc, 1, 2), pol == .Last)
	}
}

@(test)
tabular_column_dropped_bounds_and_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Headers: "a", "b", "a", "c" (indices 0, 1, 2, 3).
	src := transmute([]u8)string("a,b,a,c")
	keys := []tape.Node{
		scalar(0, 1, .Plain, .Key),
		scalar(2, 1, .Plain, .Key),
		scalar(4, 1, .Plain, .Key),
		scalar(6, 1, .Plain, .Key),
	}
	nodes := []tape.Node{container(0, 1, 0, .Array)}

	// 1. Nil `ext` and non-tabular `Format_Ext` always return false.
	nil_doc := tape.Document{src = src, nodes = nodes, format = &TWICE}
	testing.expect(t, !tape.column_dropped(&nil_doc, keys, 0, len(keys)))

	html_ext := tape.Doc_Ext{format = tape.Html_Ext{}}
	html_doc := tape.Document{src = src, nodes = nodes, format = &TWICE, ext = &html_ext}
	testing.expect(t, !tape.column_dropped(&html_doc, keys, 0, len(keys)))

	// 2. Unique headers (`unique_keys = true`) fast-path returns false regardless of policy.
	uniq_ext := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 4, unique_keys = true}},
			keys   = keys,
			dups   = .Last,
		},
	}
	uniq_doc := tape.Document{src = src, nodes = nodes, format = &TWICE, ext = &uniq_ext}
	for j in 0 ..< len(keys) {
		testing.expect(t, !tape.column_dropped(&uniq_doc, keys, j, len(keys)))
	}

	// 3. Duplicate headers (`unique_keys = false`): `.Default`/`.All`, `.First`, `.Last`, out-of-bounds, and `cells > len(keys)`.
	dup_ext := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 4, unique_keys = false}},
			keys   = keys,
			dups   = .Default,
		},
	}
	dup_doc := tape.Document{src = src, nodes = nodes, format = &TWICE, ext = &dup_ext}

	// `.Default` and `.All` never drop columns.
	for pol in ([]tape.Duplicates{.Default, .All}) {
		(&dup_ext.format.(tape.Tabular_Ext)).dups = pol
		for j in 0 ..< len(keys) {
			testing.expect(t, !tape.column_dropped(&dup_doc, keys, j, len(keys)))
		}
	}

	// `.First`: col 0 ("a") kept, col 1 ("b") kept, col 2 ("a") dropped, col 3 ("c") kept.
	(&dup_ext.format.(tape.Tabular_Ext)).dups = .First
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 0, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 1, 4))
	testing.expect(t, tape.column_dropped(&dup_doc, keys, 2, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 3, 4))
	// Out-of-bounds `j < 0`, `j >= len(keys)`, `j >= cells`, and `cells > len(keys)` clamping.
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, -1, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 4, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 2, 2))
	testing.expect(t, tape.column_dropped(&dup_doc, keys, 2, 99))

	// `.Last`: col 0 ("a") dropped when `cells >= 3`, kept when ragged `cells == 2` (col 2 absent).
	(&dup_ext.format.(tape.Tabular_Ext)).dups = .Last
	testing.expect(t, tape.column_dropped(&dup_doc, keys, 0, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 1, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 2, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 3, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 0, 2))  // ragged row stops before col 2
	testing.expect(t, tape.column_dropped(&dup_doc, keys, 0, 99))  // `cells > len(keys)` clamps to `len(keys)`
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, -1, 4))
	testing.expect(t, !tape.column_dropped(&dup_doc, keys, 4, 4))
}

@(test)
tabular_children_next_cell_unique_and_duplicate_headers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Unique headers (`c.once == true` fast path) including ragged row.
	// Headers: "a", "b", "c"; row0: "1", "2", "3"; row1 (ragged): "4", "5".
	src_u := transmute([]u8)string("a,b,c\n1,2,3\n4,5\n")
	nodes_u := []tape.Node{
		container(0, 8, 2, .Array),
		container(6, 4, 3, .Object),
		scalar(6, 1, .Plain), scalar(8, 1, .Plain), scalar(10, 1, .Plain),
		container(12, 3, 2, .Object),
		scalar(12, 1, .Plain), scalar(14, 1, .Plain),
	}
	keys_u := []tape.Node{
		scalar(0, 1, .Plain, .Key),
		scalar(2, 1, .Plain, .Key),
		scalar(4, 1, .Plain, .Key),
	}
	ext_u := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 3, first_row = 1, unique_keys = true}},
			keys   = keys_u,
		},
	}
	doc_u := tape.Document{src = src_u, nodes = nodes_u, format = &TWICE, ext = &ext_u}
	ru := tape.Reader{&doc_u, nil}

	cu, pu, erru := tape.children(ru, 1, context.allocator)
	testing.expect(t, erru == nil && pu == .Found)
	defer tape.destroy_children(&cu)
	got_u: [3]tape.Node_Index
	got_ku: [3]tape.Token
	for i in 0 ..< 3 {
		k, v, p := tape.next_child(ru, &cu)
		testing.expect(t, k == tape.NO_NODE && p == .Found)
		got_u[i] = v
		got_ku[i] = tape.cell_key(ru, cu)
	}
	_, _, done_u := tape.next_child(ru, &cu)
	testing.expect_value(t, done_u, tape.Presence.Missing)
	testing.expect(t, got_u[0] == 2 && got_u[1] == 3 && got_u[2] == 4)
	testing.expect(t, got_ku[0] == keys_u[0] && got_ku[1] == keys_u[1] && got_ku[2] == keys_u[2])

	// Table-root row indexing (`element` positive, negative, OOB, fixed-width) and row iteration (`children`).
	row1, rp1 := tape.element(ru, tape.ROOT, 1)
	testing.expect(t, rp1 == .Found && row1 == 5)
	row0, rp0 := tape.element(ru, tape.ROOT, -2)
	testing.expect(t, rp0 == .Found && row0 == 1)
	_, rp_oob := tape.element(ru, tape.ROOT, 2)
	testing.expect_value(t, rp_oob, tape.Presence.Missing)
	rows_it, _, _ := tape.children(ru, tape.ROOT, context.temp_allocator)
	_, rfirst, _ := tape.next_child(ru, &rows_it)
	_, rsecond, _ := tape.next_child(ru, &rows_it)
	_, _, rend := tape.next_child(ru, &rows_it)
	testing.expect(t, rfirst == 1 && rsecond == 5 && rend == .Missing)

	// Fixed-width table `element` fast path (`width = 3`) and over-wide row `length` clamped to `keys_n`.
	(&ext_u.format.(tape.Tabular_Ext)).tables[0].width = 3
	row_fw, rp_fw := tape.element(ru, tape.ROOT, 0)
	testing.expect(t, rp_fw == .Found && row_fw == 1)
	(&ext_u.format.(tape.Tabular_Ext)).tables[0].width = 0
	nodes_over := []tape.Node{container(0, 5, 1, .Array), container(6, 4, 3, .Object), scalar(6, 1, .Plain), scalar(8, 1, .Plain), scalar(10, 1, .Plain)}
	ext_over := tape.Doc_Ext{format = tape.Tabular_Ext{tables = {{node = 0, keys_n = 2, first_row = 1, unique_keys = true}}, keys = keys_u[:2]}}
	doc_over := tape.Document{src = src_u, nodes = nodes_over, format = &TWICE, ext = &ext_over}
	n_over, _, _ := tape.length(tape.Reader{&doc_over, nil}, 1, context.temp_allocator)
	testing.expect_value(t, n_over, 2)

	// Ragged row 1 yields only 2 cells.
	cr, pr, errr := tape.children(ru, 5, context.allocator)
	testing.expect(t, errr == nil && pr == .Found)
	defer tape.destroy_children(&cr)
	_, v0, p0 := tape.next_child(ru, &cr)
	_, v1, p1 := tape.next_child(ru, &cr)
	_, _, p2 := tape.next_child(ru, &cr)
	testing.expect(t, p0 == .Found && v0 == 6 && p1 == .Found && v1 == 7 && p2 == .Missing)

	// 2. Duplicate headers: "a", "b", "a" with cells "1", "2", "3".
	src_d := transmute([]u8)string("a,b,a\n1,2,3\n")
	nodes_d := []tape.Node{
		container(0, 5, 1, .Array),
		container(6, 4, 3, .Object),
		scalar(6, 1, .Plain), scalar(8, 1, .Plain), scalar(10, 1, .Plain),
	}
	keys_d := []tape.Node{
		scalar(0, 1, .Plain, .Key),
		scalar(2, 1, .Plain, .Key),
		scalar(4, 1, .Plain, .Key),
	}
	ext_d := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 3, first_row = 1, unique_keys = false}},
			keys   = keys_d,
			dups   = .All,
		},
	}
	doc_d := tape.Document{src = src_d, nodes = nodes_d, format = &TWICE, ext = &ext_d}
	rd := tape.Reader{&doc_d, nil}

	// Build-time `.All`: caller `.First` -> [2, 3], caller `.Last` -> [4, 3], caller `.Group` -> [2, 3, 4].
	collect_row :: proc(r: tape.Reader, row: tape.Node_Index, dups: tape.Duplicates) -> ([dynamic]tape.Node_Index, [dynamic]tape.Token) {
		vals := make([dynamic]tape.Node_Index)
		ks := make([dynamic]tape.Token)
		c, p, err := tape.children(r, row, context.allocator, dups)
		assert(err == nil && p == .Found)
		defer tape.destroy_children(&c)
		for {
			_, v, np := tape.next_child(r, &c, dups)
			if np != .Found {
				break
			}
			append(&vals, v)
			append(&ks, tape.cell_key(r, c))
		}
		return vals, ks
	}

	v_first, k_first := collect_row(rd, 1, .First)
	defer delete(v_first)
	defer delete(k_first)
	testing.expect(t, len(v_first) == 2 && v_first[0] == 2 && v_first[1] == 3)
	testing.expect(t, k_first[0] == keys_d[0] && k_first[1] == keys_d[1])

	v_last, k_last := collect_row(rd, 1, .Last)
	defer delete(v_last)
	defer delete(k_last)
	testing.expect(t, len(v_last) == 2 && v_last[0] == 4 && v_last[1] == 3)
	testing.expect(t, k_last[0] == keys_d[0] && k_last[1] == keys_d[1])

	v_grp, k_grp := collect_row(rd, 1, .Group)
	defer delete(v_grp)
	defer delete(k_grp)
	testing.expect(t, len(v_grp) == 3 && v_grp[0] == 2 && v_grp[1] == 3 && v_grp[2] == 4)
	testing.expect(t, k_grp[2] == keys_d[2])

	// Build-time `.Last` with `.Group` skips dropped col 0 and yields [3 ("b"), 4 ("a")].
	(&ext_d.format.(tape.Tabular_Ext)).dups = .Last
	v_bl, k_bl := collect_row(rd, 1, .Group)
	defer delete(v_bl)
	defer delete(k_bl)
	testing.expect(t, len(v_bl) == 2 && v_bl[0] == 3 && v_bl[1] == 4)
	testing.expect(t, k_bl[0] == keys_d[1] && k_bl[1] == keys_d[2])

	// `tape.named` under build-time `.Last` yields only col 2 (node 4); under `.First` yields only col 0 (node 2); under `.All` yields both.
	nc, np := tape.named(rd, 1, "a")
	testing.expect_value(t, np, tape.Presence.Found)
	_, nv1, np1 := tape.next_child(rd, &nc)
	_, _, np2 := tape.next_child(rd, &nc)
	testing.expect(t, np1 == .Found && nv1 == 4 && np2 == .Missing)

	(&ext_d.format.(tape.Tabular_Ext)).dups = .First
	nc2, np_f := tape.named(rd, 1, "a")
	testing.expect_value(t, np_f, tape.Presence.Found)
	_, nv_f1, np_f1 := tape.next_child(rd, &nc2)
	_, _, np_f2 := tape.next_child(rd, &nc2)
	testing.expect(t, np_f1 == .Found && nv_f1 == 2 && np_f2 == .Missing)
}

@(test)
tabular_member_unslotted_4col_and_slotted_10col :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Unslotted 4-column table (`slots_len == 0` -> exercises `row_member_linear` + `row_member_slow`).
	// Columns: "k0", "k1", "long_header_key_17", "k3"
	// Row 0 (full 4 cells): "v0", "v1", "v2", "v3"
	// Row 1 (ragged 2 cells): "r0", "r1"
	src4 := transmute([]u8)string("k0,k1,long_header_key_17,k3\nv0,v1,v2,v3\nr0,r1\n")
	keys4 := []tape.Node{
		scalar(0, 2, .Plain, .Key),
		scalar(3, 2, .Plain, .Key),
		scalar(6, 18, .Plain, .Key),
		scalar(25, 2, .Plain, .Key),
	}
	nodes4 := []tape.Node{
		container(0, 9, 2, .Array),
		container(28, 5, 4, .Object),
		scalar(28, 2, .Plain), scalar(31, 2, .Plain), scalar(34, 2, .Plain), scalar(37, 2, .Plain),
		container(40, 3, 2, .Object),
		scalar(40, 2, .Plain), scalar(43, 2, .Plain),
	}
	ext4 := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 4, first_row = 1, slots_len = 0, unique_keys = true}},
			keys   = keys4,
		},
	}
	doc4 := tape.Document{src = src4, nodes = nodes4, format = &TWICE, ext = &ext4}
	r4 := tape.Reader{&doc4, nil}

	v, p := tape.member(r4, 1, "k0")
	testing.expect(t, p == .Found && v == 2)
	v, p = tape.member(r4, 1, "k1")
	testing.expect(t, p == .Found && v == 3)
	// >16-byte key takes `row_member_slow`.
	v, p = tape.member(r4, 1, "long_header_key_17")
	testing.expect(t, p == .Found && v == 4)
	v, p = tape.member(r4, 1, "k3")
	testing.expect(t, p == .Found && v == 5)
	_, p = tape.member(r4, 1, "absent")
	testing.expect_value(t, p, tape.Presence.Missing)

	// Ragged row 1: col 0 & 1 found, col 3 present in header but past `cells` -> `.Missing`.
	v, p = tape.member(r4, 6, "k1")
	testing.expect(t, p == .Found && v == 8)
	_, p = tape.member(r4, 6, "k3")
	testing.expect_value(t, p, tape.Presence.Missing)

	// Unslotted 4-col with duplicate key "k0" at col 0 and col 3: `.First` hits `row_member_linear`, `.Last` hits `row_member_slow`.
	keys4_dup := []tape.Node{
		scalar(0, 2, .Plain, .Key),
		scalar(3, 2, .Plain, .Key),
		scalar(6, 18, .Plain, .Key),
		scalar(0, 2, .Plain, .Key), // duplicate "k0"
	}
	ext4_dup := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 4, first_row = 1, slots_len = 0, unique_keys = false}},
			keys   = keys4_dup,
		},
	}
	doc4_dup := tape.Document{src = src4, nodes = nodes4, format = &TWICE, ext = &ext4_dup}
	r4d := tape.Reader{&doc4_dup, nil}
	v, p = tape.member(r4d, 1, "k0", .First)
	testing.expect(t, p == .Found && v == 2)
	v, p = tape.member(r4d, 1, "k0", .Last)
	testing.expect(t, p == .Found && v == 5)

	// 2. Slotted 10-column table (`slots_len == 32` -> exercises `row_member_ext` open-addressing hash loop).
	// Headers: c0..c9 (each 2 bytes), row 0 has 10 cells (nodes 2..11), row 1 ragged with 4 cells (nodes 13..16).
	t10 := make_tab10()
	defer { delete(t10.keys); delete(t10.nodes); delete(t10.slots) }
	src10, keys10, nodes10, slots10 := t10.src, t10.keys, t10.nodes, t10.slots

	ext10 := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 10, first_row = 1, slots_lo = 0, slots_len = 32, unique_keys = true}},
			keys   = keys10,
			slots  = slots10,
		},
	}
	doc10 := tape.Document{src = src10, nodes = nodes10, format = &TWICE, ext = &ext10}
	r10 := tape.Reader{&doc10, nil}

	// Verify every single column in full row 0 and missing key.
	col_names := [10]string{"c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8", "c9"}
	for name, i in col_names {
		v, p = tape.member(r10, 1, name)
		testing.expectf(t, p == .Found && v == tape.Node_Index(2 + i), "col %s: got (%v, %v)", name, v, p)
	}
	_, p = tape.member(r10, 1, "c10")
	testing.expect_value(t, p, tape.Presence.Missing)

	// Ragged row 1: c0..c3 found, c4..c9 missing.
	for name, i in col_names {
		v, p = tape.member(r10, 12, name)
		if i < 4 {
			testing.expect(t, p == .Found && v == tape.Node_Index(13 + i))
		} else {
			testing.expect_value(t, p, tape.Presence.Missing)
		}
	}

	// Slotted 10-col with duplicate key (col 9 repeats "c1") + escaped key (`SPELLING_DECODE` -> `TWICE` doubles "c5" -> "cc55").
	keys10_dup := make([]tape.Node, 10)
	defer delete(keys10_dup)
	copy(keys10_dup, keys10)
	keys10_dup[9] = keys10[1] // duplicate "c1" at col 9
	keys10_dup[5].spelling = tape.SPELLING_DECODE
	slots10_dup := make([]u32, 32)
	_ = tape.fill_tabular_slots(src10, &TWICE, keys10_dup, slots10_dup)
	defer delete(slots10_dup)

	ext10_dup := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 10, first_row = 1, slots_lo = 0, slots_len = 32, unique_keys = false}},
			keys   = keys10_dup,
			slots  = slots10_dup,
		},
	}
	doc10_dup := tape.Document{src = src10, nodes = nodes10, format = &TWICE, ext = &ext10_dup}
	r10d := tape.Reader{&doc10_dup, nil}

	// `.First` hits slotted hash loop (`col 1` -> node 3); `.Last` hits `row_member_slow` (`col 9` -> node 11).
	v, p = tape.member(r10d, 1, "c1", .First)
	testing.expect(t, p == .Found && v == 3)
	v, p = tape.member(r10d, 1, "c1", .Last)
	testing.expect(t, p == .Found && v == 11)
	// Decoded key at col 5 (`TWICE` decodes "c5" -> "cc55") falls back cleanly to `row_member_slow`.
	v, p = tape.member(r10d, 1, "cc55", .Last)
	testing.expect(t, p == .Found && v == 7)
}

@(test)
tabular_named_unique_and_duplicate_rows :: proc(t: ^testing.T) {
	testkit.deadline(t)
	t10 := make_tab10()
	defer { delete(t10.keys); delete(t10.nodes); delete(t10.slots) }
	src, keys, nodes, slots := t10.src, t10.keys, t10.nodes, t10.slots

	// 1. Unique-header tabular row (`unique_keys = true`): O(1) hit yields once with accurate `cell_key`.
	ext_u := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {{node = 0, keys_n = 10, first_row = 1, slots_lo = 0, slots_len = 32, unique_keys = true}},
			keys   = keys,
			slots  = slots,
		},
	}
	doc_u := tape.Document{src = src, nodes = nodes, format = &TWICE, ext = &ext_u}
	ru := tape.Reader{&doc_u, nil}

	c, p := tape.named(ru, 1, "c7")
	testing.expect(t, p == .Found && c.once)
	k, v, np := tape.next_child(ru, &c)
	testing.expect(t, np == .Found && k == tape.NO_NODE && v == 9)
	ck := tape.cell_key(ru, c)
	testing.expect_value(t, string(src[ck.lo:][:ck.n]), "c7")
	_, _, np2 := tape.next_child(ru, &c)
	testing.expect_value(t, np2, tape.Presence.Missing)

	// Missing column and ragged-out column return `.Missing`.
	_, pm := tape.named(ru, 1, "nope")
	testing.expect_value(t, pm, tape.Presence.Missing)
	_, pr := tape.named(ru, 12, "c7")
	testing.expect_value(t, pr, tape.Presence.Missing)

	// Ragged row present column yields once cleanly.
	cr, pr2 := tape.named(ru, 12, "c2")
	testing.expect(t, pr2 == .Found && cr.once)
	_, vr, npr := tape.next_child(ru, &cr)
	testing.expect(t, npr == .Found && vr == 15)
	ckr := tape.cell_key(ru, cr)
	testing.expect_value(t, string(src[ckr.lo:][:ckr.n]), "c2")
	_, _, npr2 := tape.next_child(ru, &cr)
	testing.expect_value(t, npr2, tape.Presence.Missing)

	// 2. Duplicate-header tabular rows (`unique_keys = false`) under `.All`, `.First`, and `.Last`.
	keys_dup := make([]tape.Node, 10)
	defer delete(keys_dup)
	copy(keys_dup, keys)
	keys_dup[9] = keys[1] // duplicate "c1" at col 9
	slots_dup := make([]u32, 32)
	_ = tape.fill_tabular_slots(src, &TWICE, keys_dup, slots_dup)
	defer delete(slots_dup)

	for tc in ([]struct{ dups: tape.Duplicates, want: []tape.Node_Index }{
		{.All, {3, 11}},
		{.First, {3}},
		{.Last, {11}},
	}) {
		ext_d := tape.Doc_Ext{
			format = tape.Tabular_Ext{
				dups   = tc.dups,
				tables = {{node = 0, keys_n = 10, first_row = 1, slots_lo = 0, slots_len = 32, unique_keys = false}},
				keys   = keys_dup,
				slots  = slots_dup,
			},
		}
		doc_d := tape.Document{src = src, nodes = nodes, format = &TWICE, ext = &ext_d}
		rd := tape.Reader{&doc_d, nil}
		cd, pd := tape.named(rd, 1, "c1")
		testing.expect(t, pd == .Found && !cd.once)
		for expected in tc.want {
			kd, vd, npd := tape.next_child(rd, &cd)
			testing.expect(t, npd == .Found && kd == tape.NO_NODE && vd == expected)
			ckd := tape.cell_key(rd, cd)
			testing.expect_value(t, string(src[ckd.lo:][:ckd.n]), "c1")
		}
		_, _, end_p := tape.next_child(rd, &cd)
		testing.expect_value(t, end_p, tape.Presence.Missing)
	}
}

@(test)
tabular_make_ext_row_length_multitable_and_empty_key :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `make_tabular_ext`: 0 cols, 0 rows, OOM, unslotted (<8) vs slotted (>=8), duplicates, and `SPELLING_LAX`.
	ext0, err0 := tape.make_tabular_ext(nil, nil, .Last, 0, context.allocator)
	testing.expect(t, err0 == nil && ext0 != nil)
	te0 := &ext0.format.(tape.Tabular_Ext)
	testing.expect(t, len(te0.tables) == 1 && te0.tables[0].keys_n == 0 && te0.tables[0].width == 0 && !bool(te0.tables[0].unique_keys) && len(te0.slots) == 0)
	free(ext0, context.allocator)

	// OOM on `nil_allocator()`.
	_, oom_err := tape.make_tabular_ext(nil, nil, .Last, 1, runtime.nil_allocator())
	testing.expect_value(t, oom_err, runtime.Allocator_Error.Out_Of_Memory)

	// Unslotted 4-col with empty `""` key and duplicate `""` key: `["", "a", "", "b"]`.
	src_e := transmute([]u8)string("ab")
	keys_e := []tape.Node{
		scalar(0, 0, .String, .Key),
		scalar(0, 1, .String, .Key),
		scalar(1, 0, .String, .Key),
		scalar(1, 1, .String, .Key),
	}
	ext_e, err_e := tape.make_tabular_ext(src_e, keys_e, .All, 2, context.allocator)
	testing.expect(t, err_e == nil && ext_e != nil)
	defer free(ext_e, context.allocator)
	te_e := &ext_e.format.(tape.Tabular_Ext)
	testing.expect(t, len(te_e.slots) == 0 && !bool(te_e.tables[0].unique_keys) && te_e.tables[0].width == 4)

	nodes_e := []tape.Node{
		container(0, 9, 2, .Array),
		container(0, 5, 4, .Object),
		scalar(0, 1, .Plain), scalar(0, 1, .Plain), scalar(1, 1, .Plain), scalar(1, 1, .Plain),
		container(0, 3, 2, .Object), // ragged row: only cols 0 ("") and 1 ("a")
		scalar(0, 1, .Plain), scalar(0, 1, .Plain),
	}
	lax_fmt := tape.Format{dups = .Last, same_text = tape.lax_same_text, key_hash = tape.lax_key_hash}
	doc_e := tape.Document{src = src_e, nodes = nodes_e, format = &lax_fmt, ext = ext_e}
	re := tape.Reader{&doc_e, nil}
	// Empty `""` key lookup under `.First` (col 0 -> node 2) and `.Last` (col 2 -> node 4), and ragged row (col 0 -> node 7).
	v, p := tape.member(re, 1, "", .First)
	testing.expect(t, p == .Found && v == 2)
	v, p = tape.member(re, 1, "", .Last)
	testing.expect(t, p == .Found && v == 4)
	v, p = tape.member(re, 6, "", .Last)
	testing.expect(t, p == .Found && v == 7)
	// `tape.length` (`row_length`) on unslotted duplicate row (3 distinct keys) and ragged row (2 distinct keys).
	n_full, lp1, lerr1 := tape.length(re, 1, context.allocator)
	testing.expect(t, lerr1 == nil && lp1 == .Found && n_full == 3)
	n_rag, lp2, lerr2 := tape.length(re, 6, context.allocator)
	testing.expect(t, lerr2 == nil && lp2 == .Found && n_rag == 2)
	// Under `.Group` format policy with `ext.dups == .All`, `row_length` returns all cells (4).
	grp_fmt := tape.Format{dups = .Group, same_text = tape.lax_same_text, key_hash = tape.lax_key_hash}
	doc_e.format = &grp_fmt
	n_grp, lp3, lerr3 := tape.length(re, 1, context.allocator)
	testing.expect(t, lerr3 == nil && lp3 == .Found && n_grp == 4)
	doc_e.format = &lax_fmt

	// 2. Slotted 9-col with `SPELLING_DECODE | SPELLING_LAX` invalid UTF-8 keys and duplicate col 8 == col 0 ("a\xFF" -> "a\uFFFD").
	lax_src := []u8{'a', 0xFF, 'k', '1', 'k', '2', 'k', '3', 'k', '4', 'k', '5', 'k', '6', 'k', '7', 'a', 0xFE}
	keys_l := []tape.Node{
		scalar(0, 2, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_LAX),
		scalar(2, 2, .String, .Key),
		scalar(4, 2, .String, .Key),
		scalar(6, 2, .String, .Key),
		scalar(8, 2, .String, .Key),
		scalar(10, 2, .String, .Key),
		scalar(12, 2, .String, .Key),
		scalar(14, 2, .String, .Key),
		scalar(16, 2, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_LAX), // decodes to same "a\uFFFD"
	}
	ext_l, err_l := tape.make_tabular_ext(lax_src, keys_l, .All, 2, context.allocator)
	testing.expect(t, err_l == nil && ext_l != nil)
	defer free(ext_l, context.allocator)
	te_l := &ext_l.format.(tape.Tabular_Ext)
	testing.expect(t, len(te_l.slots) >= 16 && !bool(te_l.tables[0].unique_keys))

	nodes_l := make([]tape.Node, 1 + 10 + 5)
	defer delete(nodes_l)
	nodes_l[0] = container(0, len(nodes_l), 2, .Array)
	nodes_l[1] = container(0, 10, 9, .Object)
	for i in 0 ..< 9 {
		nodes_l[2 + i] = scalar(0, 1, .Plain)
	}
	nodes_l[11] = container(0, 5, 4, .Object) // ragged 4-cell row
	for i in 0 ..< 4 {
		nodes_l[12 + i] = scalar(0, 1, .Plain)
	}
	doc_l := tape.Document{src = lax_src, nodes = nodes_l, format = &lax_fmt, ext = ext_l}
	rl := tape.Reader{&doc_l, nil}

	// Slotted `.First` -> col 0 (node 2), slotted `.Last` -> col 8 (node 10), absent -> `.Missing`, ragged `.Last` -> col 0 (node 12).
	v, p = tape.member(rl, 1, "a\uFFFD", .First)
	testing.expect(t, p == .Found && v == 2)
	v, p = tape.member(rl, 1, "a\uFFFD", .Last)
	testing.expect(t, p == .Found && v == 10)
	v, p = tape.member(rl, 1, "k4", .Last)
	testing.expect(t, p == .Found && v == 6)
	_, p = tape.member(rl, 1, "absent", .Last)
	testing.expect_value(t, p, tape.Presence.Missing)
	v, p = tape.member(rl, 11, "a\uFFFD", .Last)
	testing.expect(t, p == .Found && v == 12)
	_, p = tape.member(rl, 11, "k5", .Last)
	testing.expect_value(t, p, tape.Presence.Missing)

	// Slotted `row_length`: 8 distinct keys in full row, 4 in ragged row.
	nl1, pl1, el1 := tape.length(rl, 1, context.allocator)
	testing.expect(t, el1 == nil && pl1 == .Found && nl1 == 8)
	nl2, pl2, el2 := tape.length(rl, 11, context.allocator)
	testing.expect(t, el2 == nil && pl2 == .Found && nl2 == 4)

	// 3. Multi-table `Tabular_Ext` (`table_around` binary search across 3 sibling tables + gap node).
	msrc := transmute([]u8)string("x y z ")
	mnodes := []tape.Node{
		container(0, 12, 4, .Array), // 0: outer
		container(0, 3, 1, .Array),  // 1: table 0 [1..4)
		container(0, 2, 1, .Object), // 2: row of table 0
		scalar(0, 1, .Plain),            // 3: cell
		container(2, 3, 1, .Array),  // 4: table 1 [4..7)
		container(2, 2, 1, .Object), // 5: row of table 1
		scalar(2, 1, .Plain),            // 6: cell
		container(4, 1, 0, .Object), // 7: gap node outside every table
		container(4, 3, 1, .Array),  // 8: table 2 [8..11)
		container(4, 2, 1, .Object), // 9: row of table 2
		scalar(4, 1, .Plain),            // 10: cell
		scalar(5, 1, .Plain),            // 11: trailing scalar outside every table
	}
	mkeys := []tape.Node{
		scalar(0, 1, .Plain, .Key),
		scalar(2, 1, .Plain, .Key),
		scalar(4, 1, .Plain, .Key),
	}
	mext := tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {
				{node = 1, keys_lo = 0, keys_n = 1, first_row = 2, unique_keys = true},
				{node = 4, keys_lo = 1, keys_n = 1, first_row = 5, unique_keys = true},
				{node = 8, keys_lo = 2, keys_n = 1, first_row = 9, unique_keys = true},
			},
			keys = mkeys,
		},
	}
	mdoc := tape.Document{src = msrc, nodes = mnodes, format = &lax_fmt, ext = &mext}
	mr := tape.Reader{&mdoc, nil}

	tk0, ok0 := tape.row_table_keys(&mdoc, 2)
	testing.expect(t, ok0 && len(tk0) == 1 && tk0[0] == mkeys[0])
	tk1, ok1 := tape.row_table_keys(&mdoc, 5)
	testing.expect(t, ok1 && len(tk1) == 1 && tk1[0] == mkeys[1])
	tk2, ok2 := tape.row_table_keys(&mdoc, 9)
	testing.expect(t, ok2 && len(tk2) == 1 && tk2[0] == mkeys[2])
	_, ok_gap := tape.row_table_keys(&mdoc, 7)
	testing.expect(t, !ok_gap)
	_, ok_tail := tape.row_table_keys(&mdoc, 11)
	testing.expect(t, !ok_tail)

	mv, mp := tape.member(mr, 5, "y")
	testing.expect(t, mp == .Found && mv == 6)
	mv, mp = tape.member(mr, 9, "z")
	testing.expect(t, mp == .Found && mv == 10)
	_, mp = tape.member(mr, 9, "x")
	testing.expect_value(t, mp, tape.Presence.Missing)

	// make_tabular_ext (>= 8 columns) under runtime.nil_allocator() returns Out_Of_Memory cleanly.
	oom_src := transmute([]u8)string("a,b,c,d,e,f,g,h")
	oom_keys: [8]tape.Node
	for i in 0 ..< 8 {
		oom_keys[i] = {lo = u64(i * 2), n = 1, kind = .Plain, role = .Key}
	}
	_, nil_err := tape.make_tabular_ext(oom_src, oom_keys[:], .Last, 1, runtime.nil_allocator())
	testing.expect_value(t, nil_err, runtime.Allocator_Error.Out_Of_Memory)

	// alloc_flat_counts negative, wasm32 i32-wrap, u32 Node_Index overflow, and saturated stride checks.
	for bad in ([4][2]int{{-1, 1}, {1, -1}, {268_435_455, 16_383}, {1000, 5_000_000}}) {
		_, berr := tape.alloc_flat_counts(bad[0], bad[1], context.allocator)
		testing.expect_value(t, berr, runtime.Allocator_Error.Out_Of_Memory)
	}
	zcs, zerr := tape.alloc_flat_counts(0, 16_383, context.allocator)
	testing.expect(t, zerr == nil && zcs == nil)
	cs, cerr := tape.alloc_flat_counts(2, int(tape.MAX_CHILDREN), context.allocator)
	testing.expect(t, cerr == nil && len(cs) == 2 && cs[0] == {node = 1, count = u32(tape.MAX_CHILDREN)} && cs[1] == {node = 2 + tape.Node_Index(tape.MAX_CHILDREN), count = u32(tape.MAX_CHILDREN)})
	delete(cs)

	// col_cell_matches_pred unified OOB guard and .Wide .Ne.
	slab := []u8{'a', 'b'}
	oob_lax := tape.Node{lo = 9, n = 1, kind = .String, spelling = tape.SPELLING_LAX}
	oob_raw := tape.Node{lo = 9, n = 1, kind = .String}
	testing.expect(t, !tape.col_cell_matches_pred(slab, oob_lax, {op = .Eq, value = ""}, tape.number_strict))
	testing.expect(t, !tape.col_cell_matches_pred(slab, oob_lax, {op = .Ne, value = "a"}, tape.number_strict))
	testing.expect(t, !tape.col_cell_matches_pred(slab, oob_raw, {op = .Eq, value = ""}, tape.number_strict))
	wide_num :: proc "contextless" (_: []u8, _: tape.Token) -> spell.Number { return {kind = .Wide} }
	wcell := tape.Node{kind = .Number}
	testing.expect(t, tape.col_cell_matches_pred(slab, wcell, {op = .Ne, value = i64(1)}, wide_num))
	testing.expect(t, !tape.col_cell_matches_pred(slab, wcell, {op = .Eq, value = i64(1)}, wide_num))
	testing.expect(t, !tape.col_cell_matches_pred(slab, wcell, {op = .Ne, value = "x"}, wide_num))
}
