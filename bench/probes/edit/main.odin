package edit_probe

import "base:runtime"
import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

MUTATE_OBJS :: 128
MUTATE_EDITS :: 64
WIDE_KEYS :: 256
WIDE_REPS :: 16
FLAT_SRC_BYTES :: 256 * 1024
FLAT_SPLICES :: 256
MOVE_ITEMS :: 128
MOVE_ITEM_BYTES :: 1024
MAT_OBJS :: 128
FACT_OBJS :: 256
SPLICE_DOC_OBJS :: 512
SPLICE_DOC_EDITS :: 256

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
	close_end = mock_close_end,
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

mock_close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0, false
	}
	t := doc.nodes[at]
	if t.kind < .Array {
		return 0, false
	}
	want: u8 = '}' if t.kind == .Object else ']'
	pos := t.lo
	if t.n > 1 {
		last := doc.nodes[at + tape.Node_Index(t.n) - 1]
		if last.kind >= .Array {
			if sub, ok := mock_close_end(doc, at + tape.Node_Index(t.n) - 1); ok {
				pos = sub
			}
		} else {
			_, tail := mock_bounds(doc.src, last)
			pos = last.lo + u64(last.n) + u64(tail)
		}
	}
	for pos < u64(len(doc.src)) {
		if doc.src[pos] == want {
			return pos + 1, true
		}
		pos += 1
	}
	return 0, false
}

// ---------------------------------------------------------------------------
// Synthetic JSON-like document builder (zero format imports)
// ---------------------------------------------------------------------------

Doc_Store :: struct {
	src:     [dynamic]u8,
	nodes:   [dynamic]tape.Node,
	facts:   [dynamic]tape.Fact,
	counts:  [dynamic]tape.Child_Count,
	present: tape.Facts,
	doc:     tape.Document,
}

doc_store_destroy :: proc(ds: ^Doc_Store) {
	delete(ds.src)
	delete(ds.nodes)
	delete(ds.facts)
	delete(ds.counts)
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

doc_quoted :: proc(ds: ^Doc_Store, role: tape.Role, text: string, extra_sp: u16 = 0) -> tape.Node_Index {
	append(&ds.src, '"')
	lo := u64(len(ds.src))
	append(&ds.src, text)
	append(&ds.src, '"')
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = .String, role = role, spelling = tape.SPELLING_QUOTED | extra_sp})
	return idx
}

doc_number :: proc(ds: ^Doc_Store, text: string) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, text)
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = .Number, role = .Value})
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

doc_kv_num :: proc(ds: ^Doc_Store, key, val: string, comma: bool, key_sp: u16 = 0) -> tape.Node_Index {
	doc_quoted(ds, .Key, key, key_sp)
	append(&ds.src, ':')
	vn := doc_number(ds, val)
	if comma {
		append(&ds.src, ',')
	}
	return vn
}

doc_kv_str :: proc(ds: ^Doc_Store, key, val: string, comma: bool, key_sp: u16 = 0) -> tape.Node_Index {
	doc_quoted(ds, .Key, key, key_sp)
	append(&ds.src, ':')
	vn := doc_quoted(ds, .Value, val)
	if comma {
		append(&ds.src, ',')
	}
	return vn
}

// Appends a `/* text */` comment on node `at`.
doc_comment :: proc(ds: ^Doc_Store, at: tape.Node_Index, text: string) {
	lo := u64(len(ds.src))
	for part in ([3]string{"/* ", text, " */"}) {
		append(&ds.src, part)
	}
	append(&ds.facts, tape.Fact{lo = lo, node = at, n = u32(len(text) + 6), kind = .Comment, spelling = tape.fact_spelling(2, 2)})
	ds.present += {.Comment}
}

// Appends attribute `name="value"` on node `at`.
doc_attr :: proc(ds: ^Doc_Store, at: tape.Node_Index, name, value: string) {
	lo := u64(len(ds.src))
	for part in ([4]string{name, `="`, value, `"`}) {
		append(&ds.src, part)
	}
	append(&ds.facts, probe_attr_fact(at, lo, u32(len(name)), lo + u64(len(name)) + 2, u64(len(ds.src))))
	ds.present += {.Attribute}
}

doc_finalize :: proc(ds: ^Doc_Store) {
	ds.doc = tape.Document{
		src        = ds.src[:],
		nodes      = ds.nodes[:],
		facts      = ds.facts[:],
		counts     = ds.counts[:],
		present    = ds.present,
		format     = &MOCK_FMT,
		root_close = u64(len(ds.src)),
	}
}

// Lightweight scalar/number fragment walker for `splice_document_inc` (zero format imports).
probe_walk_fragment :: proc(_: rawptr, src: []u8, r: edit.Byte_Range, _: edit.Fragment_Context, alloc: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	nodes := make([]tape.Node, 1, alloc) or_return
	if r.hi > r.lo && src[r.lo] == '"' {
		nodes[0] = tape.Node{lo = r.lo + 1, n = u32(r.hi - r.lo - 2), kind = .String, role = .Value, spelling = tape.SPELLING_QUOTED}
	} else {
		nodes[0] = tape.Node{lo = r.lo, n = u32(r.hi - r.lo), kind = .Number, role = .Value}
	}
	return edit.Fragment_Tape{nodes = nodes, root_close = r.hi, allocator = alloc}, nil
}

// ---------------------------------------------------------------------------
// Probe fixture data & 6 benchmark cases
// ---------------------------------------------------------------------------

Probe_Data :: struct {
	mutate_store:   Doc_Store,
	mutate_targets: [MUTATE_EDITS]tape.Node_Index,

	wide_store:     Doc_Store,
	wide_ov:        edit.Overlay,

	flat_src:       []u8,
	flat_template:  []edit.Splice,
	flat_work:      []edit.Splice,
	flat_rep_short: []u8,
	flat_rep_long:  []u8,

	move_src:       []u8,
	move_moves:     []edit.Move,
	move_template:  []edit.Splice,
	move_work:      []edit.Splice,
	move_rep:       []u8,

	mat_store:      Doc_Store,
	mat_ov:         edit.Overlay,

	splice_store:   Doc_Store,
	splice_res:     edit.Commit_Result,

	facts_store:    Doc_Store,
	facts_ov:       edit.Overlay,
}

bench_overlay_mutate_fields :: proc(d: ^Probe_Data) -> u64 {
	ov: edit.Overlay
	if err := edit.init(&ov, &d.mutate_store.doc, context.allocator); err != nil {
		probe_fail("edit probe: overlay_mutate_fields init failed: %v", err)
	}
	defer edit.destroy(&ov)

	sum: u64
	for target, i in d.mutate_targets {
		h, herr := edit.handle_for_base(&ov, target)
		if herr != nil {
			probe_fail("edit probe: overlay_mutate_fields handle_for_base failed: %v", herr)
		}
		err: edit.Error
		switch i & 3 {
		case 0: err = edit.set(&ov, h, edit.val_int(i64(10000 + i)))
		case 1: err = edit.set(&ov, h, edit.val_string("inline_val"))
		case 2: err = edit.set(&ov, h, edit.val_string("heap_allocated_replacement_string_payload"))
		case 3:
			err = edit.set(&ov, h, edit.val_float(f64(i) + 0.5))
			if err == nil {
				err = edit.set_fact(&ov, h, .Comment, {"updated"})
			}
		}
		if err != nil {
			probe_fail("edit probe: overlay_mutate_fields set failed: %v", err)
		}
		sum = sum * 31 + u64(h.idx) + u64(h.gen)
	}
	if err := edit.ensure_linked(&ov); err != nil {
		probe_fail("edit probe: overlay_mutate_fields ensure_linked failed: %v", err)
	}
	return sum + u64(edit.overlay_node_count(&ov))
}

bench_effective_members_wide :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< WIDE_REPS {
		ms, oks, err := edit.effective_members(&d.wide_ov, d.wide_ov.root, context.allocator)
		if err != nil || len(ms) == 0 {
			edit.destroy_effective_members(ms, oks, context.allocator)
			probe_fail("edit probe: effective_members_wide failed: err=%v len=%d", err, len(ms))
		}
		first, last := ms[0], ms[len(ms) - 1]
		sum = sum * 31 + u64(len(ms)) * 17 + u64(len(first.key)) + u64(len(last.key)) + u64(last.base_idx + 2)
		edit.destroy_effective_members(ms, oks, context.allocator)
	}
	return sum
}

bench_apply_flat_splices :: proc(d: ^Probe_Data) -> u64 {
	copy(d.flat_work, d.flat_template)
	out, recs, rew, err := edit.apply_splices(d.flat_src, d.flat_work, context.allocator)
	if err != nil || len(out) == 0 {
		delete(out)
		delete(recs)
		delete(rew)
		probe_fail("edit probe: apply_flat_splices failed: err=%v len=%d", err, len(out))
	}
	defer {
		delete(out)
		delete(recs)
		delete(rew)
	}
	return u64(len(out)) * 31 + u64(len(recs)) * 17 + u64(len(rew)) * 7 + u64(out[0]) + u64(out[len(out) - 1])
}

bench_apply_move_splices :: proc(d: ^Probe_Data) -> u64 {
	copy(d.move_work, d.move_template)
	out, recs, rew, err := edit.apply_splices(d.move_src, d.move_work, context.allocator)
	if err != nil || len(out) == 0 {
		delete(out)
		delete(recs)
		delete(rew)
		probe_fail("edit probe: apply_move_splices failed: err=%v len=%d", err, len(out))
	}
	defer {
		delete(out)
		delete(recs)
		delete(rew)
	}
	return u64(len(out)) * 31 + u64(len(recs)) * 17 + u64(len(rew)) * 7 + u64(out[0]) + u64(out[len(out) / 2]) + u64(out[len(out) - 1])
}

bench_materialize_subtree :: proc(d: ^Probe_Data) -> u64 {
	mat, err := edit.materialize_subtree(&d.mat_ov, d.mat_ov.root, tape.ROOT, {flags = {.Dedup_Keys, .Include_Root_Comments}}, context.allocator)
	if err != nil || len(mat.nodes) == 0 {
		tape.destroy_document(&mat)
		probe_fail("edit probe: materialize_subtree failed: err=%v nodes=%d", err, len(mat.nodes))
	}
	defer tape.destroy_document(&mat)
	last := mat.nodes[len(mat.nodes) - 1]
	return u64(len(mat.nodes)) * 31 + u64(len(mat.src)) * 17 + u64(len(mat.facts)) * 7 + last.lo + u64(last.n)
}

bench_materialize_facts :: proc(d: ^Probe_Data) -> u64 {
	mat, err := edit.materialize_subtree(&d.facts_ov, d.facts_ov.root, tape.ROOT, {flags = {.Attributes, .Include_Root_Comments}}, context.allocator)
	if err != nil || len(mat.facts) == 0 {
		tape.destroy_document(&mat)
		probe_fail("edit probe: materialize_facts failed: err=%v facts=%d", err, len(mat.facts))
	}
	defer tape.destroy_document(&mat)
	sum := u64(len(mat.nodes)) * 31
	for f in mat.facts {
		sum = sum * 7 + u64(f.kind)
	}
	return sum
}

bench_splice_document_inc :: proc(d: ^Probe_Data) -> u64 {
	spliced, err := edit.splice_document(&d.splice_store.doc, &d.splice_res, {}, probe_walk_fragment, nil, nil, nil, context.allocator)
	if err != nil || len(spliced.nodes) == 0 {
		tape.destroy_document(&spliced)
		probe_fail("edit probe: splice_document_inc failed: err=%v nodes=%d", err, len(spliced.nodes))
	}
	defer tape.destroy_document(&spliced)
	last := spliced.nodes[len(spliced.nodes) - 1]
	return u64(len(spliced.nodes)) * 31 + u64(len(spliced.facts)) * 17 + spliced.root_close + last.lo
}

// ---------------------------------------------------------------------------
// Fixture builders
// ---------------------------------------------------------------------------

build_object_array_doc :: proc(ds: ^Doc_Store, count: int, record_targets: []tape.Node_Index) {
	services := [4]string{"edge-router-eu", "telemetry-v2", "billing-ledger", "search-coord"}
	regions := [4]string{"eu-west-1", "us-east-1", "ap-south-1", "us-west-2"}
	nbuf: [32]u8
	root := doc_open(ds, .Array)
	for i in 0 ..< count {
		obj := doc_open(ds, .Object)
		id_n := doc_kv_num(ds, "id", fmt.bprintf(nbuf[:], "%d", 10000 + i), true)
		svc_n := doc_kv_str(ds, "service", services[i & 3], true)
		doc_kv_str(ds, "region", regions[(i >> 2) & 3], true)
		doc_kv_num(ds, "status", "200" if (i & 7) != 0 else "503", true)
		doc_kv_num(ds, "latency", fmt.bprintf(nbuf[:], "%d.%02d", 1 + (i % 80), (i * 13) % 100), true)
		doc_quoted(ds, .Key, "ok")
		append(&ds.src, ':')
		doc_bool(ds, (i & 1) == 0)
		append(&ds.src, ',')
		doc_quoted(ds, .Key, "tags")
		append(&ds.src, ':')
		arr := doc_open(ds, .Array)
		doc_quoted(ds, .Value, "prod")
		append(&ds.src, ',')
		doc_quoted(ds, .Value, "v2")
		doc_close(ds, arr, 2, .Array)
		doc_close(ds, obj, 7, .Object)
		if i + 1 < count {
			append(&ds.src, ',')
		}
		if len(record_targets) > 0 && i < len(record_targets) {
			record_targets[i] = id_n if (i & 1) == 0 else svc_n
		}
	}
	doc_close(ds, root, count, .Array)
	doc_finalize(ds)
}

build_wide_fixture :: proc(d: ^Probe_Data) {
	kbuf, vbuf: [32]u8
	root := doc_open(&d.wide_store, .Object)
	for i in 0 ..< WIDE_KEYS {
		sp := tape.SPELLING_DECODE if (i & 7) == 0 else u16(0)
		doc_kv_num(&d.wide_store, fmt.bprintf(kbuf[:], "field_%04d", i), fmt.bprintf(vbuf[:], "%d", i), i + 1 < WIDE_KEYS, sp)
	}
	doc_close(&d.wide_store, root, WIDE_KEYS, .Object)
	doc_finalize(&d.wide_store)

	assert(edit.init(&d.wide_ov, &d.wide_store.doc, context.allocator) == nil)
	rh, _ := edit.ensure_root(&d.wide_ov)
	for i := 0; i < 16; i += 1 {
		_ = edit.del_member(&d.wide_ov, rh, fmt.bprintf(kbuf[:], "field_%04d", i * 15))
		_ = edit.rename_member(&d.wide_ov, rh, fmt.bprintf(kbuf[:], "field_%04d", i * 15 + 3), fmt.bprintf(vbuf[:], "ren_%04d", i))
		_, _ = edit.insert_member(&d.wide_ov, rh, i * 12, fmt.bprintf(kbuf[:], "pos_%04d", i), edit.val_int(i64(i)))
		_, _ = edit.insert_member(&d.wide_ov, rh, -1, fmt.bprintf(kbuf[:], "tail_%04d", i), edit.val_int(i64(i)))
	}
}

build_flat_splice_fixture :: proc(d: ^Probe_Data) {
	d.flat_src = make([]u8, FLAT_SRC_BYTES)
	for i in 0 ..< len(d.flat_src) {
		d.flat_src[i] = u8('a' + (i % 26))
	}
	d.flat_rep_short = transmute([]u8)string("REPL")
	d.flat_rep_long = transmute([]u8)string("UPDATED_LONG_REPLACEMENT_PAYLOAD_0123456789")
	d.flat_template = make([]edit.Splice, FLAT_SPLICES)
	d.flat_work = make([]edit.Splice, FLAT_SPLICES)
	stride := u64(FLAT_SRC_BYTES / FLAT_SPLICES)
	for i in 0 ..< FLAT_SPLICES {
		// Emit in a fixed permutation of the positions (101 is odd, so it is one) so `apply_splices` sorts unsorted input.
		idx := (i * 101 + 7) % FLAT_SPLICES
		lo := u64(idx) * stride + 16
		switch idx % 3 {
		case 0:
			d.flat_template[i] = {lo = lo, hi = lo + 24, text = d.flat_rep_long, seq = i, base_node = tape.Node_Index(idx + 1), flags = {.Subtree_Only}}
		case 1:
			d.flat_template[i] = {lo = lo, hi = lo, text = d.flat_rep_short, seq = i, base_node = tape.Node_Index(idx + 1)}
		case 2:
			d.flat_template[i] = {lo = lo, hi = lo + 32, text = d.flat_rep_short, seq = i, base_node = tape.Node_Index(idx + 1), flags = {.Rewritten}}
		}
	}
}

build_move_splice_fixture :: proc(d: ^Probe_Data) {
	total := MOVE_ITEMS * MOVE_ITEM_BYTES
	d.move_src = make([]u8, total)
	for i in 0 ..< total {
		d.move_src[i] = u8('A' + ((i / MOVE_ITEM_BYTES) % 26))
	}
	d.move_rep = transmute([]u8)string("INNER_EDIT_VALUE")
	// Reverse-order all MOVE_ITEMS blocks with written comma separators, plus 32 inner edits.
	d.move_moves = make([]edit.Move, MOVE_ITEMS * 2 - 1)
	w := 0
	for i in 0 ..< MOVE_ITEMS {
		if i > 0 {
			d.move_moves[w] = {text = transmute([]u8)string(","), written = true}
			w += 1
		}
		src_blk := MOVE_ITEMS - 1 - i
		lo := u64(src_blk * MOVE_ITEM_BYTES)
		d.move_moves[w] = {lo = lo, hi = lo + MOVE_ITEM_BYTES}
		w += 1
	}
	n_inner := 32
	d.move_template = make([]edit.Splice, 1 + n_inner)
	d.move_work = make([]edit.Splice, 1 + n_inner)
	d.move_template[0] = {lo = 0, hi = u64(total), seq = 0, moves = d.move_moves, flags = {.Rewritten}}
	for i in 0 ..< n_inner {
		blk := i * (MOVE_ITEMS / n_inner)
		lo := u64(blk * MOVE_ITEM_BYTES + 64)
		d.move_template[1 + i] = {lo = lo, hi = lo + 12, text = d.move_rep, seq = 1 + i}
	}
}

build_mat_fixture :: proc(d: ^Probe_Data) {
	targets: [32]tape.Node_Index
	build_object_array_doc(&d.mat_store, MAT_OBJS, targets[:])
	assert(edit.init(&d.mat_ov, &d.mat_store.doc, context.allocator) == nil)
	rh, _ := edit.ensure_root(&d.mat_ov)
	for target, i in targets {
		h, _ := edit.handle_for_base(&d.mat_ov, target)
		_ = edit.set(&d.mat_ov, h, edit.val_int(i64(9000 + i)))
	}
	_, _ = edit.insert_element(&d.mat_ov, rh, 0, edit.val_string("inserted_head"))
	_ = edit.del_element(&d.mat_ov, rh, MAT_OBJS / 2)
	assert(edit.ensure_linked(&d.mat_ov) == nil)
}

// An array of records, each with four attributes and comments on the record and two members, and an overlay that
// sets one attribute in five, adds one in nine and replaces one comment in seven.
build_facts_fixture :: proc(d: ^Probe_Data) {
	ds := &d.facts_store
	kbuf, vbuf: [32]u8 = ---, ---
	root := doc_open(ds, .Array)
	objs: [FACT_OBJS]tape.Node_Index
	for i in 0 ..< FACT_OBJS {
		obj := doc_open(ds, .Object)
		objs[i] = obj
		doc_attr(ds, obj, "id", fmt.bprintf(vbuf[:], "r%d", i))
		doc_attr(ds, obj, "class", "record")
		doc_attr(ds, obj, "lang", "en")
		doc_attr(ds, obj, "data-owner", "team-ops")
		doc_comment(ds, obj, "a record of the ledger")
		doc_quoted(ds, .Key, "name")
		append(&ds.src, ':')
		v := doc_quoted(ds, .Value, fmt.bprintf(kbuf[:], "item-%d", i))
		doc_comment(ds, v, "the item's name")
		append(&ds.src, ',')
		doc_quoted(ds, .Key, "count")
		append(&ds.src, ':')
		v = doc_number(ds, fmt.bprintf(vbuf[:], "%d", i * 3))
		doc_comment(ds, v, "how many")
		doc_close(ds, obj, 2, .Object)
		if i + 1 < FACT_OBJS {
			append(&ds.src, ',')
		}
	}
	doc_close(ds, root, FACT_OBJS, .Array)
	doc_finalize(ds)
	assert(edit.init(&d.facts_ov, &ds.doc, context.allocator) == nil)
	_, _ = edit.ensure_root(&d.facts_ov)
	for obj, i in objs {
		if i % 5 != 0 && i % 9 != 0 && i % 7 != 0 {
			continue
		}
		h, _ := edit.handle_for_base(&d.facts_ov, obj)
		if i % 5 == 0 {
			_ = edit.set_fact(&d.facts_ov, h, .Attribute, {"record wide"}, "class")
		}
		if i % 9 == 0 {
			_ = edit.set_fact(&d.facts_ov, h, .Attribute, {"x<y & z"}, "title")
		}
		if i % 7 == 0 {
			_ = edit.set_fact(&d.facts_ov, h, .Comment, {"an edited record"})
		}
	}
	assert(edit.ensure_linked(&d.facts_ov) == nil)
}

build_splice_doc_fixture :: proc(d: ^Probe_Data) {
	targets: [SPLICE_DOC_EDITS]tape.Node_Index
	build_object_array_doc(&d.splice_store, SPLICE_DOC_OBJS, nil)
	// Pick SPLICE_DOC_EDITS evenly spaced scalar value nodes across the document.
	step := max(1, SPLICE_DOC_OBJS / SPLICE_DOC_EDITS)
	r := tape.Reader{doc = &d.splice_store.doc}
	splices := make([]edit.Splice, SPLICE_DOC_EDITS)
	defer delete(splices)
	for i in 0 ..< SPLICE_DOC_EDITS {
		obj_n, _ := tape.element(r, tape.ROOT, i * step)
		id_n, _ := tape.member(r, obj_n, "id")
		targets[i] = id_n
		lo, hi, _ := edit.node_byte_span(&d.splice_store.doc, id_n)
		splices[i] = {
			lo        = lo,
			hi        = hi,
			text      = transmute([]u8)string("99999999"),
			seq       = i,
			base_node = id_n,
			flags     = {.Subtree_Only},
		}
	}
	out, recs, rew, err := edit.apply_splices(d.splice_store.doc.src, splices, context.allocator)
	assert(err == nil)
	d.splice_res = {bytes = out, splices = recs, rewritten = rew, allocator = context.allocator}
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
		doc_store_destroy(&d.mutate_store)
		edit.destroy(&d.wide_ov)
		doc_store_destroy(&d.wide_store)
		delete(d.flat_src)
		delete(d.flat_template)
		delete(d.flat_work)
		delete(d.move_src)
		delete(d.move_moves)
		delete(d.move_template)
		delete(d.move_work)
		edit.destroy(&d.mat_ov)
		doc_store_destroy(&d.mat_store)
		edit.destroy_commit_result(&d.splice_res)
		doc_store_destroy(&d.splice_store)
		edit.destroy(&d.facts_ov)
		doc_store_destroy(&d.facts_store)
		free(d)
	}

	build_object_array_doc(&d.mutate_store, MUTATE_OBJS, d.mutate_targets[:])
	build_wide_fixture(d)
	build_flat_splice_fixture(d)
	build_move_splice_fixture(d)
	build_mat_fixture(d)
	build_splice_doc_fixture(d)
	build_facts_fixture(d)

	bench.run_with("overlay_mutate_fields", 0, d, bench_overlay_mutate_fields)
	bench.run_with("effective_members_wide", 0, d, bench_effective_members_wide)
	bench.run_with("apply_flat_splices", len(d.flat_src), d, bench_apply_flat_splices)
	bench.run_with("apply_move_splices", len(d.move_src), d, bench_apply_move_splices)
	bench.run_with("materialize_subtree", len(d.mat_store.src), d, bench_materialize_subtree)
	bench.run_with("splice_document_inc", len(d.splice_store.src), d, bench_splice_document_inc)
	bench.run_with("materialize_facts", len(d.facts_store.src), d, bench_materialize_facts)
}
