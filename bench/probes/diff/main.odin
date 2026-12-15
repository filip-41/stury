package diff_probe

import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

TREE_OBJS      :: 256
FACT_OBJS      :: 512
SPARSE_OBJS    :: 512
ARRAY_POS_LEN  :: 4096
ARRAY_SEQ_LEN  :: 4096
KEYED_RECS     :: 512
PATCH_OBJS     :: 256

MOCK_FMT := tape.Format {
	name      = "mock",
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same,
	key_hash  = mock_hash,
	facts     = tape.COMMENTS + {.Attribute},
}


mock_bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (u8, u8) {
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE != 0 {
		if len(buf) < len(raw) {
			return "", false
		}
		copy(buf, raw)
		return string(buf[:len(raw)]), true
	}
	return string(raw), true
}

mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	n, ok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return n if ok else {}
}

mock_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

mock_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

// ---------------------------------------------------------------------------
// Synthetic document builder (zero format imports)
// ---------------------------------------------------------------------------

Doc_Store :: struct {
	src:    [dynamic]u8,
	nodes:  [dynamic]tape.Node,
	counts: [dynamic]tape.Child_Count,
	facts:  [dynamic]tape.Fact,
	doc:    tape.Document,
}

doc_store_destroy :: proc(ds: ^Doc_Store) {
	delete(ds.src)
	delete(ds.nodes)
	delete(ds.counts)
	delete(ds.facts)
}

// Appends a `/* text */` comment on node `at`.
doc_comment :: proc(ds: ^Doc_Store, at: tape.Node_Index, text: string) {
	lo := u64(len(ds.src))
	for part in ([3]string{"/* ", text, " */"}) {
		append(&ds.src, part)
	}
	append(&ds.facts, tape.Fact{lo = lo, node = at, n = u32(len(text) + 6), kind = .Comment, spelling = tape.fact_spelling(2, 2)})
}

// Appends attribute `name="value"` on node `at`.
doc_attr :: proc(ds: ^Doc_Store, at: tape.Node_Index, name, value: string) {
	lo := u64(len(ds.src))
	for part in ([4]string{name, `="`, value, `"`}) {
		append(&ds.src, part)
	}
	append(&ds.facts, probe_attr_fact(at, lo, u32(len(name)), lo + u64(len(name)) + 2, u64(len(ds.src))))
	ds.doc.present += {.Attribute}
}

doc_open :: proc(ds: ^Doc_Store, kind: tape.Kind) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, u8('{') if kind == .Object else u8('['))
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = 1, kind = kind, role = .Value})
	return idx
}

doc_close :: proc(ds: ^Doc_Store, open_idx: tape.Node_Index, children: int, kind: tape.Kind) {
	append(&ds.src, u8('}') if kind == .Object else u8(']'))
	ds.nodes[open_idx].n = u32(len(ds.nodes)) - u32(open_idx)
	ds.nodes[open_idx].spelling = u16(min(children, int(tape.MAX_CHILDREN)))
	if children >= int(tape.MAX_CHILDREN) {
		append(&ds.counts, tape.Child_Count{node = open_idx, count = u32(children)})
	}
}

doc_quoted :: proc(ds: ^Doc_Store, role: tape.Role, text: string) -> tape.Node_Index {
	append(&ds.src, '"')
	lo := u64(len(ds.src))
	append(&ds.src, text)
	append(&ds.src, '"')
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = .String, role = role, spelling = tape.SPELLING_QUOTED})
	return idx
}

doc_number :: proc(ds: ^Doc_Store, text: string, has_point := false) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, text)
	idx := tape.Node_Index(len(ds.nodes))
	sp := tape.NUMBER_POINT if has_point else u16(0)
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = .Number, role = .Value, spelling = sp})
	return idx
}

doc_bool :: proc(ds: ^Doc_Store, v: bool) -> tape.Node_Index {
	s := "true" if v else "false"
	lo := u64(len(ds.src))
	append(&ds.src, s)
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(s)), kind = .True if v else .False, role = .Value})
	return idx
}

doc_kv_num :: proc(ds: ^Doc_Store, key, val: string, comma: bool, has_point := false) {
	doc_quoted(ds, .Key, key)
	append(&ds.src, ':')
	doc_number(ds, val, has_point)
	if comma {
		append(&ds.src, ',')
	}
}

doc_kv_str :: proc(ds: ^Doc_Store, key, val: string, comma: bool) {
	doc_quoted(ds, .Key, key)
	append(&ds.src, ':')
	doc_quoted(ds, .Value, val)
	if comma {
		append(&ds.src, ',')
	}
}

doc_finalize :: proc(ds: ^Doc_Store) {
	present := ds.doc.present
	if len(ds.facts) > 0 {
		present += {.Comment}
	}
	ds.doc = tape.Document {
		src        = ds.src[:],
		nodes      = ds.nodes[:],
		counts     = ds.counts[:],
		facts      = ds.facts[:],
		present    = present,
		format     = &MOCK_FMT,
		root_close = u64(len(ds.src)),
	}
}

// ---------------------------------------------------------------------------
// Fixture builders
// ---------------------------------------------------------------------------

build_record :: proc(ds: ^Doc_Store, id: int, mutate: bool) {
	services := [4]string{"edge-router-eu", "telemetry-v2", "billing-ledger", "search-coord"}
	regions := [4]string{"eu-west-1", "us-east-1", "ap-south-1", "us-west-2"}
	nbuf: [32]u8 = ---
	obj := doc_open(ds, .Object)
	doc_kv_num(ds, "id", fmt.bprintf(nbuf[:], "%d", 10000 + id), true)
	doc_kv_str(ds, "service", "canary-edge" if mutate else services[id & 3], true)
	doc_kv_str(ds, "region", regions[(id >> 2) & 3], true)
	doc_kv_num(ds, "status", "502" if mutate else ("200" if (id & 7) != 0 else "503"), true)
	doc_kv_num(ds, "latency", fmt.bprintf(nbuf[:], "%d.%02d", 1 + (id % 80), (id * 13) % 100), true, has_point = true)
	doc_quoted(ds, .Key, "ok")
	append(&ds.src, ':')
	doc_bool(ds, (id & 1) == 0)
	append(&ds.src, ',')
	doc_quoted(ds, .Key, "tags")
	append(&ds.src, ':')
	arr := doc_open(ds, .Array)
	doc_quoted(ds, .Value, "prod")
	append(&ds.src, ',')
	doc_quoted(ds, .Value, "v2")
	doc_close(ds, arr, 2, .Array)
	doc_close(ds, obj, 7, .Object)
}

build_tree_doc :: proc(ds: ^Doc_Store, count: int) {
	root := doc_open(ds, .Array)
	for i in 0 ..< count {
		build_record(ds, i, false)
		if i + 1 < count {
			append(&ds.src, ',')
		}
	}
	doc_close(ds, root, count, .Array)
	doc_finalize(ds)
}

build_sparse_obj_doc :: proc(ds: ^Doc_Store, count: int, variant: bool) {
	kbuf, vbuf: [32]u8 = ---, ---
	root := doc_open(ds, .Object)
	members := 0
	for i in 0 ..< count {
		if variant && i % 37 == 0 {
			continue // removed in B
		}
		doc_quoted(ds, .Key, fmt.bprintf(kbuf[:], "svc_%04d", i))
		append(&ds.src, ':')
		build_record(ds, i, variant && (i % 19 == 0))
		members += 1
		if i + 1 < count || variant {
			append(&ds.src, ',')
		}
	}
	if variant {
		for k in 0 ..< 8 {
			doc_kv_num(ds, fmt.bprintf(kbuf[:], "added_%02d", k), fmt.bprintf(vbuf[:], "%d", 9000 + k), k + 1 < 8)
			members += 1
		}
	}
	doc_close(ds, root, members, .Object)
	doc_finalize(ds)
}

build_int_array_doc :: proc(ds: ^Doc_Store, n: int, mutate_stride: int, insert_stride: int) {
	nbuf: [24]u8 = ---
	root := doc_open(ds, .Array)
	count := 0
	for i in 0 ..< n {
		if insert_stride > 0 && i > 0 && i % insert_stride == 0 {
			continue // delete element in B
		}
		v := -1 - i if (mutate_stride > 0 && i % mutate_stride == 7) else i
		doc_number(ds, fmt.bprintf(nbuf[:], "%d", v))
		count += 1
		if i + 1 < n {
			append(&ds.src, ',')
		}
		if insert_stride > 0 && i % insert_stride == 3 {
			doc_number(ds, fmt.bprintf(nbuf[:], "%d", 1_000_000 + i))
			count += 1
			append(&ds.src, ',')
		}
	}
	doc_close(ds, root, count, .Array)
	doc_finalize(ds)
}

build_keyed_doc :: proc(ds: ^Doc_Store, count: int, variant: bool) {
	root := doc_open(ds, .Array)
	n := 0
	for i in 0 ..< count {
		// Rotate order and mutate/drop/add a few records in variant B.
		idx := (i + count / 3) % count if variant else i
		if variant && idx % 64 == 0 {
			continue
		}
		build_record(ds, idx, variant && (idx % 23 == 0))
		n += 1
		if i + 1 < count || variant {
			append(&ds.src, ',')
		}
	}
	if variant {
		for k in 0 ..< 8 {
			build_record(ds, count + k, false)
			n += 1
			if k + 1 < 8 {
				append(&ds.src, ',')
			}
		}
	}
	doc_close(ds, root, n, .Array)
	doc_finalize(ds)
}

// An array of `count` records, each with four attributes and a comment on the record and one on each of two members.
// Variant B changes one attribute in seven and one comment in eleven.
build_facts_doc :: proc(ds: ^Doc_Store, count: int, variant: bool) {
	kbuf, vbuf: [32]u8 = ---, ---
	root := doc_open(ds, .Array)
	for i in 0 ..< count {
		obj := doc_open(ds, .Object)
		doc_attr(ds, obj, "id", fmt.bprintf(vbuf[:], "r%d", i))
		doc_attr(ds, obj, "class", "record wide" if variant && i % 7 == 0 else "record")
		doc_attr(ds, obj, "lang", "en")
		doc_attr(ds, obj, "data-owner", "team-ops")
		doc_comment(ds, obj, "a record of the ledger")
		doc_quoted(ds, .Key, "name")
		append(&ds.src, ':')
		v := doc_quoted(ds, .Value, fmt.bprintf(kbuf[:], "item-%d", i))
		doc_comment(ds, v, "changed name" if variant && i % 11 == 0 else "the item's name")
		append(&ds.src, ',')
		doc_quoted(ds, .Key, "count")
		append(&ds.src, ':')
		v = doc_number(ds, fmt.bprintf(vbuf[:], "%d", i * 3))
		doc_comment(ds, v, "how many")
		doc_close(ds, obj, 2, .Object)
		if i + 1 < count {
			append(&ds.src, ',')
		}
	}
	doc_close(ds, root, count, .Array)
	doc_finalize(ds)
}

// ---------------------------------------------------------------------------
// Probe data & 6 benchmark cases
// ---------------------------------------------------------------------------

Probe_Data :: struct {
	tree_a, tree_b:     Doc_Store,
	sparse_a, sparse_b: Doc_Store,
	pos_a, pos_b:       Doc_Store,
	seq_a, seq_b:       Doc_Store,
	keyed_a, keyed_b:   Doc_Store,
	patch_a, patch_b:   Doc_Store,
	facts_a, facts_b:   Doc_Store,
	key_rules:          [1]diff.Key_Rule,
}

bench_diff_equal_tree :: proc(d: ^Probe_Data) -> u64 {
	r, err := diff.diff_documents(&d.tree_a.doc, &d.tree_b.doc, {}, context.allocator)
	if err != nil || r.partial || r.too_deep {
		probe_fail("diff probe: diff_equal_tree failed: err=%v partial=%v too_deep=%v", err, r.partial, r.too_deep)
	}
	defer diff.destroy_result(&r)
	return u64(len(r.changes)) + 1
}

bench_diff_objects_sparse :: proc(d: ^Probe_Data) -> u64 {
	r, err := diff.diff_documents(&d.sparse_a.doc, &d.sparse_b.doc, {}, context.allocator)
	if err != nil || r.partial || r.too_deep {
		probe_fail("diff probe: diff_objects_sparse failed: err=%v partial=%v too_deep=%v", err, r.partial, r.too_deep)
	}
	defer diff.destroy_result(&r)
	sum := u64(len(r.changes))
	for c in r.changes {
		sum = sum * 31 + u64(c.op) + u64(len(c.path))
	}
	return sum
}

bench_diff_arrays_position :: proc(d: ^Probe_Data) -> u64 {
	r, err := diff.diff_documents(&d.pos_a.doc, &d.pos_b.doc, {arrays = .Position}, context.allocator)
	if err != nil || r.partial || r.too_deep {
		probe_fail("diff probe: diff_arrays_position failed: err=%v partial=%v too_deep=%v", err, r.partial, r.too_deep)
	}
	defer diff.destroy_result(&r)
	return u64(len(r.changes)) * 17 + (u64(r.changes[0].new_node) if len(r.changes) > 0 else 0)
}

bench_diff_arrays_sequence :: proc(d: ^Probe_Data) -> u64 {
	r, err := diff.diff_documents(&d.seq_a.doc, &d.seq_b.doc, {arrays = .Sequence}, context.allocator)
	if err != nil || r.partial || r.too_deep {
		probe_fail("diff probe: diff_arrays_sequence failed: err=%v partial=%v too_deep=%v", err, r.partial, r.too_deep)
	}
	defer diff.destroy_result(&r)
	sum := u64(len(r.changes))
	for c in r.changes {
		sum = sum * 31 + u64(c.op) + u64(c.new_node)
	}
	return sum
}

bench_diff_arrays_keyed :: proc(d: ^Probe_Data) -> u64 {
	r, err := diff.diff_documents(&d.keyed_a.doc, &d.keyed_b.doc, {keys = d.key_rules[:]}, context.allocator)
	if err != nil || r.partial || r.too_deep {
		probe_fail("diff probe: diff_arrays_keyed failed: err=%v partial=%v too_deep=%v", err, r.partial, r.too_deep)
	}
	defer diff.destroy_result(&r)
	sum := u64(len(r.changes))
	for c in r.changes {
		sum = sum * 31 + u64(c.op) + u64(len(c.path)) + u64(len(c.old_path))
	}
	return sum
}

bench_diff_to_patch :: proc(d: ^Probe_Data) -> u64 {
	p, err := diff.diff_to_patch(&d.patch_a.doc, &d.patch_b.doc, {}, context.allocator)
	if err != nil || p.partial || p.too_deep {
		probe_fail("diff probe: diff_to_patch failed: err=%v partial=%v too_deep=%v", err, p.partial, p.too_deep)
	}
	defer diff.destroy_patch(&p)
	sum := u64(len(p.ops))
	for op in p.ops {
		sum = sum * 31 + u64(op.op) + u64(len(op.path))
	}
	return sum
}

bench_diff_facts :: proc(d: ^Probe_Data) -> u64 {
	r, err := diff.diff_documents(&d.facts_a.doc, &d.facts_b.doc, {facts = true}, context.allocator)
	if err != nil || r.partial || r.too_deep || len(r.changes) == 0 {
		probe_fail("diff probe: diff_facts failed: err=%v partial=%v too_deep=%v changes=%d", err, r.partial, r.too_deep, len(r.changes))
	}
	defer diff.destroy_result(&r)
	sum := u64(len(r.changes))
	for c in r.changes {
		sum = sum * 31 + u64(c.fact_kind) + u64(len(c.old_text)) + u64(len(c.new_text))
	}
	return sum
}

// The A/B runs this probe on trees before and after `tape.Fact` gained `value_at`, so it builds attribute facts, and
// sets the earlier tree's attribute reader, by layout and with names both trees declare.
FACT_VALUE_AT :: offset_of(tape.Fact, spelling) == 20

probe_attr_fact :: proc(at: tape.Node_Index, lo: u64, name_n: u32, value_lo, hi: u64) -> tape.Fact {
	f := tape.Fact{lo = lo, node = at, n = u32(hi - lo), kind = .Attribute}
	when FACT_VALUE_AT {
		f.spelling = u16(name_n)
	} else {
		f.spelling = u16(value_lo - lo) | 1 << 8
	}
	return f
}

// Gives `format` the attribute reader the earlier tree's `tape.Format` holds second from its end.
probe_attr_reader :: proc(format: ^tape.Format) {
	when !FACT_VALUE_AT {
		(^rawptr)(uintptr(format) + size_of(tape.Format) - 2 * size_of(rawptr))^ = rawptr(mock_attribute)
	}
}

// The earlier tree's reader of an attribute fact spanning `name="value"`.
mock_attribute :: proc "contextless" (doc: ^tape.Document, f: tape.Fact) -> (name, value: tape.Token) {
	lead := tape.fact_lead(f.spelling)
	name = {lo = f.lo, n = u32(lead) - 2, kind = .String, role = .Key}
	value = {lo = f.lo + lead, n = f.n - u32(lead) - 1, kind = .String}
	return
}

main :: proc() {
	probe_attr_reader(&MOCK_FMT)
	d := new(Probe_Data)
	defer {
		doc_store_destroy(&d.tree_a)
		doc_store_destroy(&d.tree_b)
		doc_store_destroy(&d.sparse_a)
		doc_store_destroy(&d.sparse_b)
		doc_store_destroy(&d.pos_a)
		doc_store_destroy(&d.pos_b)
		doc_store_destroy(&d.seq_a)
		doc_store_destroy(&d.seq_b)
		doc_store_destroy(&d.keyed_a)
		doc_store_destroy(&d.keyed_b)
		doc_store_destroy(&d.patch_a)
		doc_store_destroy(&d.patch_b)
		doc_store_destroy(&d.facts_a)
		doc_store_destroy(&d.facts_b)
		free(d)
	}

	build_tree_doc(&d.tree_a, TREE_OBJS)
	build_tree_doc(&d.tree_b, TREE_OBJS)
	build_sparse_obj_doc(&d.sparse_a, SPARSE_OBJS, false)
	build_sparse_obj_doc(&d.sparse_b, SPARSE_OBJS, true)
	build_int_array_doc(&d.pos_a, ARRAY_POS_LEN, 0, 0)
	build_int_array_doc(&d.pos_b, ARRAY_POS_LEN, 97, 0)
	build_int_array_doc(&d.seq_a, ARRAY_SEQ_LEN, 0, 0)
	build_int_array_doc(&d.seq_b, ARRAY_SEQ_LEN, 131, 509)
	build_keyed_doc(&d.keyed_a, KEYED_RECS, false)
	build_keyed_doc(&d.keyed_b, KEYED_RECS, true)
	build_sparse_obj_doc(&d.patch_a, PATCH_OBJS, false)
	build_sparse_obj_doc(&d.patch_b, PATCH_OBJS, true)
	build_facts_doc(&d.facts_a, FACT_OBJS, false)
	build_facts_doc(&d.facts_b, FACT_OBJS, true)
	d.key_rules = {{member = "id"}}

	bench.run_with("diff_equal_tree", len(d.tree_a.src) + len(d.tree_b.src), d, bench_diff_equal_tree)
	bench.run_with("diff_objects_sparse", len(d.sparse_a.src) + len(d.sparse_b.src), d, bench_diff_objects_sparse)
	bench.run_with("diff_arrays_position", len(d.pos_a.src) + len(d.pos_b.src), d, bench_diff_arrays_position)
	bench.run_with("diff_arrays_sequence", len(d.seq_a.src) + len(d.seq_b.src), d, bench_diff_arrays_sequence)
	bench.run_with("diff_arrays_keyed", len(d.keyed_a.src) + len(d.keyed_b.src), d, bench_diff_arrays_keyed)
	bench.run_with("diff_to_patch", len(d.patch_a.src) + len(d.patch_b.src), d, bench_diff_to_patch)
	bench.run_with("diff_facts", len(d.facts_a.src) + len(d.facts_b.src), d, bench_diff_facts)
}
