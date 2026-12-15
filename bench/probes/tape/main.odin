package tape_probe

import "core:fmt"
import "core:strings"
import bench "bench:harness"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

SMALL_OBJ_COUNT :: 256
SMALL_KEYS :: 8
WIDE_KEYS :: 64
ARRAY_LEN :: 512
FLAT_LEN :: 2048
TABULAR_ROWS :: 256
TABULAR_COLS :: 16
PLACE_OFFS :: 512

@(rodata)
MOCK_FMT := tape.Format{
	name      = "mock",
	dups      = .Last,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same,
	key_hash  = mock_hash,
}

mock_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	_ = buf
	return string(src[t.lo:][:t.n]), true
}

mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	n, ok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return n if ok else {}
}

mock_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if t.n != o.n {
		return false
	}
	return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

mock_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

Probe_Data :: struct {
	// Array of 256 small 8-key objects (unindexed and with warm Doc_Index).
	small_src:    [dynamic]u8,
	small_nodes:  [dynamic]tape.Node,
	small_doc:    tape.Document,
	small_idx:    tape.Doc_Index,
	small_objs:   [SMALL_OBJ_COUNT]tape.Node_Index,
	small_keys:   [SMALL_KEYS]string,

	// Single 64-key wide object with a pre-built Doc_Index.
	wide_src:     [dynamic]u8,
	wide_nodes:   [dynamic]tape.Node,
	wide_doc:     tape.Document,
	wide_idx:     tape.Doc_Index,
	wide_keys:    [WIDE_KEYS]string,

	// 512-element array of small objects (unindexed and indexed).
	arr_src:      [dynamic]u8,
	arr_nodes:    [dynamic]tape.Node,
	arr_doc:      tape.Document,
	arr_idx:      tape.Doc_Index,

	// Root array of 2048 scalar numbers, unindexed.
	flat_src:     [dynamic]u8,
	flat_nodes:   [dynamic]tape.Node,
	flat_doc:     tape.Document,

	// Tabular (CSV-style) document: 256 rows x 16 columns with slotted header index.
	tab_src:      [dynamic]u8,
	tab_nodes:    [dynamic]tape.Node,
	tab_keys:     [TABULAR_COLS]tape.Node,
	tab_key_strs: [TABULAR_COLS]string,
	tab_slots:    [64]u32,
	tab_ext:      tape.Doc_Ext,
	tab_doc:      tape.Document,
	tab_rows:     [TABULAR_ROWS]tape.Node_Index,

	// 64 KiB UTF-8 multi-line text for `offset_place` sequential and random benchmarks.
	place_src:    []u8,
	place_seq:    [PLACE_OFFS]u64,
	place_rand:   [PLACE_OFFS]u64,
	place_lines:  tape.Line_Index,

	// 256-key wide object for cold Doc_Index build benchmark.
	build_src:    [dynamic]u8,
	build_nodes:  [dynamic]tape.Node,
	build_doc:    tape.Document,

	// Mixed-length keys (1..48 bytes) for direct `text_hash` benchmark.
	hash_keys:    [64]string,
	hash_bytes:   int,

	// Reusable Records holder for `record_block_batch` / `bump_allocator` benchmark.
	rec_holder:   tape.Records,

	// Multi-path demand trie inputs.
	demand_paths: [12][]tape.Step,
	demand_store: [48]tape.Step,
}

append_bytes :: proc(buf: ^[dynamic]u8, s: string) -> (lo: u64, n: u32) {
	lo = u64(len(buf))
	append(buf, s)
	return lo, u32(len(s))
}

bench_member_small_scan :: proc(d: ^Probe_Data) -> u64 {
	r := tape.Reader{&d.small_doc, nil}
	sum: u64
	queries := [4]string{"id", "status", "timestamp", "absent_key"}
	for obj, i in d.small_objs {
		q := queries[i & 3]
		node, p := tape.member(r, obj, q)
		sum = sum * 31 + u64(node) + u64(p)
	}
	return sum
}

bench_member_wide_indexed :: proc(d: ^Probe_Data) -> u64 {
	r := tape.Reader{&d.wide_doc, &d.wide_idx}
	sum: u64
	for rep in 0 ..< 8 {
		for k, i in d.wide_keys {
			name := k if ((i + rep) & 7) != 0 else "missing_field"
			node, p := tape.member(r, tape.ROOT, name)
			sum = sum * 31 + u64(node) + u64(p)
		}
	}
	return sum
}

bench_member_tabular_row :: proc(d: ^Probe_Data) -> u64 {
	r := tape.Reader{&d.tab_doc, nil}
	sum: u64
	for row, i in d.tab_rows {
		col_a := d.tab_key_strs[i & (TABULAR_COLS - 1)]
		col_b := "missing_col" if (i & 7) == 0 else d.tab_key_strs[(i + 7) & (TABULAR_COLS - 1)]
		va, pa := tape.member(r, row, col_a)
		vb, pb := tape.member(r, row, col_b)
		sum = sum * 31 + u64(va) + u64(pa) + u64(vb) + u64(pb)
	}
	return sum
}

bench_element_array_indexed :: proc(d: ^Probe_Data) -> u64 {
	r := tape.Reader{&d.arr_doc, &d.arr_idx}
	sum: u64
	for i in 0 ..< ARRAY_LEN {
		idx := (i * 37) % ARRAY_LEN
		node, p := tape.element(r, tape.ROOT, idx)
		sum = sum * 31 + u64(node) + u64(p)
	}
	return sum
}

bench_element_flat_array :: proc(d: ^Probe_Data) -> u64 {
	r := tape.Reader{&d.flat_doc, nil}
	sum: u64
	for i in 0 ..< 256 {
		node, p := tape.element(r, tape.ROOT, (i * 977) & (FLAT_LEN - 1))
		sum = sum * 31 + u64(node) + u64(p)
	}
	return sum
}

bench_children_array_iter :: proc(d: ^Probe_Data) -> u64 {
	r := tape.Reader{&d.arr_doc, nil}
	c, p, err := tape.children(r, tape.ROOT, context.allocator)
	if err != nil || p != .Found {
		return 0
	}
	defer tape.destroy_children(&c)
	sum: u64
	for {
		_, v, np := tape.next_child(r, &c)
		if np != .Found {
			break
		}
		sum = sum * 31 + u64(v)
	}
	return sum
}

bench_children_object_iter :: proc(d: ^Probe_Data) -> u64 {
	r := tape.Reader{&d.small_doc, nil}
	sum: u64
	for obj in d.small_objs {
		c, p, err := tape.children(r, obj, context.allocator)
		if err != nil || p != .Found {
			continue
		}
		for {
			k, v, np := tape.next_child(r, &c)
			if np != .Found {
				break
			}
			sum = sum * 31 + u64(k) + u64(v)
		}
		tape.destroy_children(&c)
	}
	return sum
}

bench_children_object_idx :: proc(d: ^Probe_Data) -> u64 {
	r := tape.Reader{&d.small_doc, &d.small_idx}
	sum: u64
	for obj in d.small_objs {
		c, p, err := tape.children(r, obj, context.allocator)
		if err != nil || p != .Found {
			continue
		}
		for {
			k, v, np := tape.next_child(r, &c)
			if np != .Found {
				break
			}
			sum = sum * 31 + u64(k) + u64(v)
		}
		tape.destroy_children(&c)
	}
	return sum
}

bench_node_text_unescaped :: proc(d: ^Probe_Data) -> u64 {
	doc := &d.small_doc
	buf: [64]u8
	sum: u64
	for n, idx in doc.nodes {
		if n.kind == .String {
			s, ok := tape.node_text(doc, tape.Node_Index(idx), buf[:])
			if ok {
				sum = sum * 31 + u64(len(s)) + u64(s[0])
			}
		}
	}
	return sum
}

bench_node_number_strict :: proc(d: ^Probe_Data) -> u64 {
	doc := &d.small_doc
	sum: u64
	for n, idx in doc.nodes {
		if n.kind == .Number {
			num, ok := tape.node_number(doc, tape.Node_Index(idx))
			if ok {
				sum = sum * 31 + num.bits + u64(num.kind)
			}
		}
	}
	return sum
}

bench_text_hash_keys :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 16 {
		for k in d.hash_keys {
			sum = sum * 31 + u64(tape.text_hash(transmute([]u8)k))
		}
	}
	return sum
}

bench_doc_index_build_wide :: proc(d: ^Probe_Data) -> u64 {
	idx := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy_index(&idx)
	r := tape.Reader{&d.build_doc, &idx}
	node, p := tape.member(r, tape.ROOT, "key_0128_payload")
	return u64(node) + u64(p)
}

bench_bump_allocator_batch :: proc(d: ^Probe_Data) -> u64 {
	alloc := tape.record_block_batch(&d.rec_holder.block, context.allocator)
	sum: u64
	for i in 0 ..< 256 {
		sz := 32 + (i & 7) * 24
		buf, err := make([]u8, sz, alloc)
		if err == nil {
			buf[0] = u8(i)
			sum = sum * 31 + u64(len(buf)) + u64(buf[0])
		}
	}
	return sum
}

bench_offset_place_seq :: proc(d: ^Probe_Data) -> u64 {
	lines: tape.Line_Index
	defer tape.destroy_line_index(&lines)
	sum: u64
	for off in d.place_seq {
		p := tape.offset_place(d.place_src, &lines, off)
		sum = sum * 31 + p.line + p.col
	}
	return sum
}

bench_offset_place_rand :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	for off in d.place_rand {
		p := tape.offset_place(d.place_src, &d.place_lines, off)
		sum = sum * 31 + p.line + p.col
	}
	return sum
}

bench_demand_build :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 16 {
		dem, err := tape.demand_of(d.demand_paths[:], allocator = context.allocator)
		if err == nil {
			sum = sum * 31 + u64(len(dem.nodes)) + u64(len(dem.edges)) + dem.reach
			tape.destroy_demand(&dem)
		}
	}
	return sum
}

main :: proc() {
	d := new(Probe_Data)
	defer {
		tape.destroy_index(&d.small_idx)
		tape.destroy_index(&d.wide_idx)
		tape.destroy_index(&d.arr_idx)
		tape.destroy_line_index(&d.place_lines)
		delete(d.small_src)
		delete(d.small_nodes)
		delete(d.wide_src)
		delete(d.wide_nodes)
		delete(d.arr_src)
		delete(d.arr_nodes)
		delete(d.flat_src)
		delete(d.flat_nodes)
		delete(d.tab_src)
		delete(d.tab_nodes)
		delete(d.build_src)
		delete(d.build_nodes)
		tape.destroy_records(&d.rec_holder)
		for s in d.wide_keys {
			delete(s)
		}
		for s in d.tab_key_strs {
			delete(s)
		}
		for s in d.hash_keys {
			delete(s)
		}
		free(d)
		free_all(context.temp_allocator)
	}

	append(&d.flat_nodes, tape.Node{kind = .Array, spelling = u16(FLAT_LEN)})
	for _ in 0 ..< FLAT_LEN {
		lo, n := append_bytes(&d.flat_src, "12345")
		append(&d.flat_nodes, tape.Node{lo = lo, n = n, kind = .Number, role = .Value})
	}
	d.flat_nodes[0].n = u32(len(d.flat_nodes))
	d.flat_doc = tape.Document{src = d.flat_src[:], nodes = d.flat_nodes[:], format = &MOCK_FMT}

	// 1. Small objects document: root array of 256 objects, each with 8 keys (mix of string and number values).
	d.small_keys = {"id", "name", "role", "status", "count", "score", "region", "timestamp"}
	val_strs := [SMALL_KEYS]string{"42", "alice", "admin", "active", "12345", "98.75", "eu-west", "2026-11-28T21:00:00Z"}
	val_kinds := [SMALL_KEYS]tape.Kind{.Number, .String, .String, .String, .Number, .Number, .String, .String}

	append(&d.small_nodes, tape.Node{kind = .Array, spelling = u16(SMALL_OBJ_COUNT)})
	for i in 0 ..< SMALL_OBJ_COUNT {
		obj_idx := tape.Node_Index(len(d.small_nodes))
		d.small_objs[i] = obj_idx
		append(&d.small_nodes, tape.Node{lo = u64(len(d.small_src)), n = u32(1 + 2 * SMALL_KEYS), kind = .Object, spelling = u16(SMALL_KEYS)})
		for k in 0 ..< SMALL_KEYS {
			klo, kn := append_bytes(&d.small_src, d.small_keys[k])
			append(&d.small_src, ':')
			vlo, vn := append_bytes(&d.small_src, val_strs[k])
			append(&d.small_src, ',')
			append(&d.small_nodes, tape.Node{lo = klo, n = kn, kind = .String, role = .Key})
			append(&d.small_nodes, tape.Node{lo = vlo, n = vn, kind = val_kinds[k], role = .Value})
		}
	}
	d.small_nodes[0].n = u32(len(d.small_nodes))
	d.small_doc = tape.Document{src = d.small_src[:], nodes = d.small_nodes[:], format = &MOCK_FMT}
	d.small_idx = tape.Doc_Index{allocator = context.allocator}
	for obj in d.small_objs {
		c, _, _ := tape.children(tape.Reader{&d.small_doc, &d.small_idx}, obj, context.allocator)
		tape.destroy_children(&c)
	}

	// 2. Wide object document: single 64-key object with warm Doc_Index.
	append(&d.wide_nodes, tape.Node{n = u32(1 + 2 * WIDE_KEYS), kind = .Object, spelling = u16(WIDE_KEYS)})
	for i in 0 ..< WIDE_KEYS {
		d.wide_keys[i] = fmt.aprintf("field_%02d_value", i)
		klo, kn := append_bytes(&d.wide_src, d.wide_keys[i])
		append(&d.wide_src, ':')
		vlo, vn := append_bytes(&d.wide_src, "12345")
		append(&d.wide_src, ',')
		append(&d.wide_nodes, tape.Node{lo = klo, n = kn, kind = .String, role = .Key})
		append(&d.wide_nodes, tape.Node{lo = vlo, n = vn, kind = .Number, role = .Value})
	}
	d.wide_doc = tape.Document{src = d.wide_src[:], nodes = d.wide_nodes[:], format = &MOCK_FMT}
	d.wide_idx = tape.Doc_Index{allocator = context.allocator}
	// Warm the lazy object index outside timing so `member_wide_indexed` measures steady-state lookups.
	_, _ = tape.member(tape.Reader{&d.wide_doc, &d.wide_idx}, tape.ROOT, d.wide_keys[0])

	// 3. 512-element array of 2-key objects (for `element` and `children` iteration).
	append(&d.arr_nodes, tape.Node{kind = .Array, spelling = u16(ARRAY_LEN)})
	for _ in 0 ..< ARRAY_LEN {
		append(&d.arr_nodes, tape.Node{lo = u64(len(d.arr_src)), n = 5, kind = .Object, spelling = 2})
		k1, n1 := append_bytes(&d.arr_src, "k")
		v1, vn1 := append_bytes(&d.arr_src, "1")
		k2, n2 := append_bytes(&d.arr_src, "v")
		v2, vn2 := append_bytes(&d.arr_src, "ok")
		append(&d.arr_nodes, tape.Node{lo = k1, n = n1, kind = .String, role = .Key})
		append(&d.arr_nodes, tape.Node{lo = v1, n = vn1, kind = .Number, role = .Value})
		append(&d.arr_nodes, tape.Node{lo = k2, n = n2, kind = .String, role = .Key})
		append(&d.arr_nodes, tape.Node{lo = v2, n = vn2, kind = .String, role = .Value})
	}
	d.arr_nodes[0].n = u32(len(d.arr_nodes))
	d.arr_doc = tape.Document{src = d.arr_src[:], nodes = d.arr_nodes[:], format = &MOCK_FMT}
	d.arr_idx = tape.Doc_Index{allocator = context.allocator}
	_, _ = tape.element(tape.Reader{&d.arr_doc, &d.arr_idx}, tape.ROOT, ARRAY_LEN - 1)

	// 4. Tabular document: 256 rows x 16 header-named columns with slotted lookup table.
	for c in 0 ..< TABULAR_COLS {
		d.tab_key_strs[c] = fmt.aprintf("col_%02d", c)
		klo, kn := append_bytes(&d.tab_src, d.tab_key_strs[c])
		append(&d.tab_src, ',')
		d.tab_keys[c] = tape.Node{lo = klo, n = kn, kind = .Plain, role = .Key}
		mask := u32(len(d.tab_slots) - 1)
		slot := mock_hash(d.tab_src[:], d.tab_keys[c]) & mask
		for d.tab_slots[slot] != 0 {
			slot = (slot + 1) & mask
		}
		d.tab_slots[slot] = u32(c + 1)
	}
	append(&d.tab_nodes, tape.Node{kind = .Array, spelling = u16(TABULAR_ROWS)})
	for r in 0 ..< TABULAR_ROWS {
		d.tab_rows[r] = tape.Node_Index(len(d.tab_nodes))
		append(&d.tab_nodes, tape.Node{lo = u64(len(d.tab_src)), n = u32(1 + TABULAR_COLS), kind = .Object, spelling = u16(TABULAR_COLS)})
		for _ in 0 ..< TABULAR_COLS {
			vlo, vn := append_bytes(&d.tab_src, "cell")
			append(&d.tab_src, ',')
			append(&d.tab_nodes, tape.Node{lo = vlo, n = vn, kind = .Plain, role = .Value})
		}
	}
	d.tab_nodes[0].n = u32(len(d.tab_nodes))
	d.tab_ext = tape.Doc_Ext{
		format = tape.Tabular_Ext{
			tables = {
				{
					node        = tape.ROOT,
					keys_lo     = 0,
					keys_n      = TABULAR_COLS,
					first_row   = 1,
					width       = TABULAR_COLS,
					slots_lo    = 0,
					slots_len   = u32(len(d.tab_slots)),
					unique_keys = true,
				},
			},
			keys  = d.tab_keys[:],
			slots = d.tab_slots[:],
		},
	}
	d.tab_doc = tape.Document{src = d.tab_src[:], nodes = d.tab_nodes[:], format = &MOCK_FMT, ext = &d.tab_ext}

	// 5. 64 KiB UTF-8 multi-line text for `offset_place` benchmarks.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for len(sb.buf) < 64 * 1024 {
		strings.write_string(&sb, "INFO 2026-11-28 café żółć 東京 request_id=abc123 status=200\n")
	}
	d.place_src = sb.buf[:]
	stride := u64(len(d.place_src)) / PLACE_OFFS
	for i in 0 ..< PLACE_OFFS {
		off := u64(i) * stride
		for off < u64(len(d.place_src)) && d.place_src[off] & 0xC0 == 0x80 {
			off += 1
		}
		d.place_seq[i] = off
	}
	state := u64(0x9E37_79B9_7F4A_7C15)
	for i in 0 ..< PLACE_OFFS {
		state = state * 6364136223846793005 + 1442695040888963407
		off := (state >> 16) % u64(len(d.place_src))
		for off < u64(len(d.place_src)) && d.place_src[off] & 0xC0 == 0x80 {
			off += 1
		}
		d.place_rand[i] = off
	}
	d.place_lines = tape.Line_Index{allocator = context.allocator}
	// Warm the 4 KiB checkpoint table once outside timing so `offset_place_rand` measures steady-state lookups.
	_ = tape.offset_place(d.place_src, &d.place_lines, u64(len(d.place_src) - 1))
	_ = tape.offset_place(d.place_src, &d.place_lines, 0)

	// 6. 12 overlapping paths for `demand_of`.
	store := d.demand_store[:]
	at := 0
	put := proc(store: []tape.Step, at: ^int, steps: ..tape.Step) -> []tape.Step {
		lo := at^
		for s in steps {
			store[at^] = s
			at^ += 1
		}
		return store[lo:at^]
	}
	d.demand_paths[0] = put(store, &at, tape.Name("users"), tape.All{}, tape.Name("id"))
	d.demand_paths[1] = put(store, &at, tape.Name("users"), tape.All{}, tape.Name("email"))
	d.demand_paths[2] = put(store, &at, tape.Name("users"), tape.All{}, tape.Name("roles"), tape.Index(0))
	d.demand_paths[3] = put(store, &at, tape.Name("users"), tape.Slice{lo = 0, hi = 10}, tape.Name("name"))
	d.demand_paths[4] = put(store, &at, tape.Name("meta"), tape.Name("total"))
	d.demand_paths[5] = put(store, &at, tape.Name("meta"), tape.Name("next_cursor"))
	d.demand_paths[6] = put(store, &at, tape.Name("items"), tape.Index(-1), tape.Name("price"))
	d.demand_paths[7] = put(store, &at, tape.Name("items"), tape.All{limit = 5}, tape.Name("sku"))
	d.demand_paths[8] = put(store, &at, tape.Descend{}, tape.Name("error"))
	d.demand_paths[9] = put(store, &at, tape.Name("config"), tape.Name("limits"), tape.Name("max_bytes"))
	d.demand_paths[10] = put(store, &at, tape.Name("config"), tape.Name("limits"), tape.Name("timeout"))
	d.demand_paths[11] = put(store, &at, tape.Name("tags"), tape.Slice{lo = -5, hi = nil})

	// 7. 256-key object for cold Doc_Index build benchmark.
	BUILD_KEYS :: 256
	append(&d.build_nodes, tape.Node{n = u32(1 + 2 * BUILD_KEYS), kind = .Object, spelling = u16(BUILD_KEYS)})
	kbuf: [32]u8
	for i in 0 ..< BUILD_KEYS {
		kstr := fmt.bprintf(kbuf[:], "key_%04d_payload", i)
		klo, kn := append_bytes(&d.build_src, kstr)
		append(&d.build_src, ':')
		vlo, vn := append_bytes(&d.build_src, "1")
		append(&d.build_src, ',')
		append(&d.build_nodes, tape.Node{lo = klo, n = kn, kind = .String, role = .Key})
		append(&d.build_nodes, tape.Node{lo = vlo, n = vn, kind = .Number, role = .Value})
	}
	d.build_doc = tape.Document{src = d.build_src[:], nodes = d.build_nodes[:], format = &MOCK_FMT}

	// 8. 64 mixed-length keys (1..48 bytes) for `text_hash`.
	alphabet := "abcdefghijklmnopqrstuvwxyz0123456789_ABCDEFGHIJK"
	for i in 0 ..< len(d.hash_keys) {
		klen := 1 + (i * 7) % 48
		buf := make([]u8, klen)
		for j in 0 ..< klen {
			buf[j] = alphabet[(i + j) % len(alphabet)]
		}
		d.hash_keys[i] = string(buf)
		d.hash_bytes += klen
	}

	bench.run_with("member_small_scan", len(d.small_src), d, bench_member_small_scan)
	bench.run_with("member_wide_indexed", len(d.wide_src) * 8, d, bench_member_wide_indexed)
	bench.run_with("member_tabular_row", len(d.tab_src), d, bench_member_tabular_row)
	bench.run_with("element_array_indexed", len(d.arr_src), d, bench_element_array_indexed)
	bench.run_with("element_flat_array", len(d.flat_src), d, bench_element_flat_array)
	bench.run_with("children_array_iter", len(d.arr_src), d, bench_children_array_iter)
	bench.run_with("children_object_iter", len(d.small_src), d, bench_children_object_iter)
	bench.run_with("children_object_idx", len(d.small_src), d, bench_children_object_idx)
	bench.run_with("node_text_unescaped", len(d.small_src), d, bench_node_text_unescaped)
	bench.run_with("node_number_strict", len(d.small_src), d, bench_node_number_strict)
	bench.run_with("text_hash_keys", d.hash_bytes * 16, d, bench_text_hash_keys)
	bench.run_with("doc_index_build_wide", len(d.build_src), d, bench_doc_index_build_wide)
	bench.run_with("bump_allocator_batch", 0, d, bench_bump_allocator_batch)
	bench.run_with("offset_place_seq_64k", len(d.place_src), d, bench_offset_place_seq)
	bench.run_with("offset_place_rand_64k", len(d.place_src), d, bench_offset_place_rand)
	bench.run_with("demand_build_12paths", 0, d, bench_demand_build)
}
