package write_probe

import "core:fmt"
import bench "bench:harness"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

OUT_INDENT_LINES :: 2048
SPACE_FILL :: u64(0x2020_2020_2020_2020)

LONG_BUF_BYTES :: 256 * 1024
LONG_BUF_WRITES :: 4

TAPE_OBJ_COUNT :: 256
SMALL_DOC_REPS :: 256

TREE_OBJ_COUNT :: 256
TREE_WIDE_COUNT :: 4
TREE_WIDE_KEYS :: 72

B64_NODE_COUNT :: 32
NUM_NODE_COUNT :: 128
FACT_OBJ_COUNT :: 512

@(rodata)
MOCK_FMT := tape.Format{
	name      = "mock",
	caps      = {.Json_Numbers},
	dups      = .Last,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same,
	key_hash  = mock_hash,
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

Token_Item :: struct {
	kind: write.Token_Kind,
	text: string,
}

Token_Ref :: struct {
	kind: write.Token_Kind,
	lo:   u32,
	n:    u32,
}

Token_Script :: struct {
	src:        [dynamic]u8,
	refs:       [dynamic]Token_Ref,
	items:      []Token_Item,
	text_bytes: int,
}

script_destroy :: proc(sc: ^Token_Script) {
	delete(sc.items)
	delete(sc.refs)
	delete(sc.src)
}

script_push :: proc(sc: ^Token_Script, kind: write.Token_Kind, text := "") {
	lo := u32(len(sc.src))
	if len(text) > 0 {
		append(&sc.src, text)
		sc.text_bytes += len(text)
	}
	append(&sc.refs, Token_Ref{kind = kind, lo = lo, n = u32(len(text))})
}

script_kv :: proc(sc: ^Token_Script, key: string, kind: write.Token_Kind, val := "") {
	script_push(sc, .Key, key)
	script_push(sc, kind, val)
}

script_finalize :: proc(sc: ^Token_Script) {
	sc.items = make([]Token_Item, len(sc.refs))
	for ref, i in sc.refs {
		s := string(sc.src[ref.lo:][:ref.n]) if ref.n > 0 else ""
		sc.items[i] = Token_Item{kind = ref.kind, text = s}
	}
}

Doc_Store :: struct {
	src:   [dynamic]u8,
	nodes: [dynamic]tape.Node,
	facts: [dynamic]tape.Fact,
	doc:   tape.Document,
}

doc_store_destroy :: proc(ds: ^Doc_Store) {
	delete(ds.nodes)
	delete(ds.src)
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
}

doc_open :: proc(ds: ^Doc_Store, kind: tape.Kind) -> tape.Node_Index {
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = u64(len(ds.src)), kind = kind, role = .Value})
	return idx
}

doc_close :: proc(ds: ^Doc_Store, open_idx: tape.Node_Index, children: int) {
	ds.nodes[open_idx].n = u32(len(ds.nodes)) - u32(open_idx)
	ds.nodes[open_idx].spelling = u16(min(children, int(tape.MAX_CHILDREN)))
}

doc_scalar :: proc(ds: ^Doc_Store, kind: tape.Kind, role: tape.Role, text: string, spelling: u16 = 0) -> tape.Node_Index {
	lo := u64(len(ds.src))
	if len(text) > 0 {
		append(&ds.src, text)
	}
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = kind, role = role, spelling = spelling})
	append(&ds.src, ' ')
	return idx
}

doc_kv :: proc(ds: ^Doc_Store, key: string, kind: tape.Kind, val: string, key_spelling: u16 = 0) {
	doc_scalar(ds, .String, .Key, key, key_spelling)
	doc_scalar(ds, kind, .Value, val)
}

doc_finalize :: proc(ds: ^Doc_Store) {
	present: tape.Facts
	for f in ds.facts {
		present += {f.kind}
	}
	ds.doc = tape.Document{src = ds.src[:], nodes = ds.nodes[:], facts = ds.facts[:], present = present, format = &MOCK_FMT}
}

Probe_Data :: struct {
	out_indent_bytes: int,
	long_buf:         []u8,

	ascii_script:     Token_Script,
	utf8_script:      Token_Script,
	small_script:     Token_Script,

	tree_store:       Doc_Store,
	facts_store:      Doc_Store,

	num_store:        Doc_Store,
	num_nodes:        [NUM_NODE_COUNT]tape.Node_Index,
	b64_store:        Doc_Store,
	b64_nodes:        [B64_NODE_COUNT]tape.Node_Index,
	text_b64_bytes:   int,
}

bench_out_put_byte_and_indent :: proc(d: ^Probe_Data) -> u64 {
	_ = d
	out: write.Out
	if err := write.out_start(&out, context.allocator, {}, 64 * 1024); err != nil {
		return 0
	}
	for i in 0 ..< OUT_INDENT_LINES {
		level := (i & 7) + ((i >> 3) & 3)
		write.line_indent(&out, 2, SPACE_FILL, level)
		write.put_byte(&out, '"')
		write.put_byte(&out, 'k')
		write.put_byte(&out, u8('0' + (i & 7)))
		write.put_byte(&out, '"')
		write.put_byte(&out, ':')
		write.put_byte(&out, ' ')
		write.put_byte(&out, u8('0' + ((i >> 3) & 7)))
		write.put_byte(&out, ',')
	}
	text, err := write.out_finish(&out)
	if err != nil || len(text) == 0 {
		delete(text)
		return 0
	}
	defer delete(text)
	return u64(len(text)) * 31 + u64(text[0]) * 17 + u64(text[len(text) / 2]) * 7 + u64(text[len(text) - 1])
}

bench_out_put_long_buf :: proc(d: ^Probe_Data) -> u64 {
	out: write.Out
	if err := write.out_start(&out, context.allocator, {}, 0); err != nil {
		return 0
	}
	for _ in 0 ..< LONG_BUF_WRITES {
		write.put(&out, d.long_buf)
	}
	text, err := write.out_finish(&out)
	if err != nil || len(text) != LONG_BUF_BYTES * LONG_BUF_WRITES {
		delete(text)
		return 0
	}
	defer delete(text)
	return u64(len(text)) * 31 + u64(text[0]) * 17 + u64(text[len(text) / 2]) * 7 + u64(text[len(text) - 1])
}

run_token_tape_script :: proc(items: []Token_Item) -> u64 {
	t: write.Token_Tape
	if err := write.token_tape_start(&t, false, 0, context.allocator); err != nil {
		return 0
	}
	defer write.token_tape_drop(&t)
	for item in items {
		if err := write.token_tape_take(&t, item.kind, item.text); err != nil {
			return 0
		}
	}
	if !write.token_tape_done(&t) {
		return 0
	}
	doc, err := write.token_tape_document(&t)
	if err != nil || len(doc.nodes) == 0 {
		return 0
	}
	last := doc.nodes[len(doc.nodes) - 1]
	return u64(len(doc.nodes)) * 31 + u64(len(doc.src)) * 17 + u64(doc.nodes[0].n) + last.lo + u64(last.n)
}

bench_token_tape_ascii :: proc(d: ^Probe_Data) -> u64 {
	return run_token_tape_script(d.ascii_script.items)
}

bench_token_tape_utf8 :: proc(d: ^Probe_Data) -> u64 {
	return run_token_tape_script(d.utf8_script.items)
}

bench_token_tape_small_docs :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	items := d.small_script.items
	for _ in 0 ..< SMALL_DOC_REPS {
		t: write.Token_Tape
		if err := write.token_tape_start(&t, false, 0, context.allocator); err != nil {
			return 0
		}
		ok := true
		for item in items {
			if err := write.token_tape_take(&t, item.kind, item.text); err != nil {
				ok = false
				break
			}
		}
		if ok && write.token_tape_done(&t) {
			if doc, err := write.token_tape_document(&t); err == nil && len(doc.nodes) > 0 {
				sum = sum * 31 + u64(len(doc.nodes)) + u64(len(doc.src))
			}
		}
		write.token_tape_drop(&t)
	}
	return sum
}

run_tree_walk :: proc(doc: ^tape.Document, sort_keys: bool) -> u64 {
	w: write.Tree
	frames: write.Tree_Frames = ---
	if err := write.tree_start(&w, doc, {sort_keys = sort_keys}, {}, context.allocator, frames[:]); err != nil {
		return 0
	}
	defer _ = write.tree_end(&w)
	sum: u64
	for {
		s := write.tree_next(&w, false, false)
		if s.kind == .Done {
			break
		}
		sum = sum * 31 + u64(s.node) * 7 + u64(s.key) + u64(s.depth) * 3 + u64(s.kind) + u64(int(s.first))
	}
	if w.err != nil {
		return 0
	}
	return sum
}

bench_tree_walk_unsorted :: proc(d: ^Probe_Data) -> u64 {
	return run_tree_walk(&d.tree_store.doc, false)
}

bench_tree_walk_sorted :: proc(d: ^Probe_Data) -> u64 {
	return run_tree_walk(&d.tree_store.doc, true)
}

// Walks a document of many attributes and comments for a target that holds comments and not attributes.
bench_tree_walk_facts :: proc(d: ^Probe_Data) -> u64 {
	w: write.Tree
	frames: write.Tree_Frames = ---
	if err := write.tree_start(&w, &d.facts_store.doc, {}, tape.COMMENTS, context.allocator, frames[:]); err != nil {
		return 0
	}
	sum: u64
	for {
		s := write.tree_next(&w, true, false)
		if s.kind == .Done {
			break
		}
		sum = sum * 31 + u64(s.node) + u64(len(s.facts)) * 7
		for f in s.facts {
			sum = sum * 3 + u64(f.kind)
		}
	}
	dropped := write.tree_end(&w)
	if w.err != nil {
		return 0
	}
	return sum + u64(transmute(u32)dropped)
}

bench_text_number_and_b64 :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	nw: write.Tree
	if err := write.tree_start(&nw, &d.num_store.doc, {}, {}, context.allocator); err != nil {
		return 0
	}
	defer _ = write.tree_end(&nw)
	nbuf: [write.NUMBER_ROOM]u8 = ---
	for idx in d.num_nodes {
		s, ok := write.number_text(&nw, idx, &nbuf)
		if !ok {
			return 0
		}
		sum = sum * 31 + u64(len(s))
		if len(s) > 0 {
			sum = sum * 17 + u64(s[0]) + u64(s[len(s) - 1])
		}
	}

	w: write.Tree
	if err := write.tree_start(&w, &d.b64_store.doc, {}, {}, context.allocator); err != nil {
		return 0
	}
	defer _ = write.tree_end(&w)
	for idx in d.b64_nodes {
		enc, ok := write.bytes_base64(&w, idx)
		if !ok {
			return 0
		}
		sum = sum * 31 + u64(len(enc))
		if len(enc) > 0 {
			sum = sum * 17 + u64(enc[0]) + u64(enc[len(enc) - 1])
		}
	}
	return sum
}

build_ascii_script :: proc(sc: ^Token_Script) {
	services := [4]string{
		"edge-router-eu-west-01",
		"telemetry-collector-prod-v2",
		"billing-ledger-service",
		"search-shard-coordinator",
	}
	statuses := [4]string{"active", "ready", "drain", "idle"}
	regions := [4]string{"eu-central", "us-east-01", "ap-south-2", "us-west-02"}
	nbuf: [32]u8
	script_push(sc, .Array)
	for i in 0 ..< TAPE_OBJ_COUNT {
		script_push(sc, .Object)
		script_kv(sc, "id", .Number, fmt.bprintf(nbuf[:], "%d", 1000 + i))
		script_kv(sc, "service_name", .String, services[i & 3])
		script_kv(sc, "status", .String, statuses[(i >> 2) & 3])
		script_kv(sc, "region", .String, regions[(i >> 4) & 3])
		script_kv(sc, "score", .Number, fmt.bprintf(nbuf[:], "%d.%02d", 50 + (i % 50), (i * 13) % 100))
		script_kv(sc, "active", .True if (i & 1) == 0 else .False)
		script_kv(sc, "error", .Null)
		script_push(sc, .Key, "tags")
		script_push(sc, .Array)
		script_push(sc, .String, "prod")
		script_push(sc, .String, "telemetry_v2")
		script_push(sc, .String, "high-throughput-pipeline")
		script_push(sc, .Close)
		script_push(sc, .Close)
	}
	script_push(sc, .Close)
	script_finalize(sc)
}

build_utf8_script :: proc(sc: ^Token_Script) {
	names := [4]string{
		"café-naïve-résumé-service",
		"東京-渋谷区-データセンター-01",
		"żółć-łódź-gęślą-jaźń",
		"service_telemetry_cluster_node_straße_🚀",
	}
	notes := [4]string{
		"status-ok-📊-latency-low",
		"сеть-москва-резерв-02",
		"münchen-süd-überprüfung",
		"αβγδε-πρστυ-φχψω",
	}
	nbuf: [32]u8
	script_push(sc, .Array)
	for i in 0 ..< TAPE_OBJ_COUNT {
		script_push(sc, .Object)
		script_kv(sc, "id", .Number, fmt.bprintf(nbuf[:], "%d", 2000 + i))
		script_kv(sc, "название", .String, names[i & 3])
		script_kv(sc, "地域", .String, "東京-01" if (i & 1) == 0 else "大阪-02")
		script_kv(sc, "note", .String, notes[(i >> 2) & 3])
		script_kv(sc, "score", .Number, fmt.bprintf(nbuf[:], "%d.%02d", 60 + (i % 40), (i * 7) % 100))
		script_kv(sc, "ok", .True if (i & 3) != 0 else .False)
		script_kv(sc, "err", .Null)
		script_push(sc, .Key, "ラベル")
		script_push(sc, .Array)
		script_push(sc, .String, "café")
		script_push(sc, .String, "データ")
		script_push(sc, .String, "telemetry_v2_🚀")
		script_push(sc, .Close)
		script_push(sc, .Close)
	}
	script_push(sc, .Close)
	script_finalize(sc)
}

build_small_script :: proc(sc: ^Token_Script) {
	script_push(sc, .Object)
	script_kv(sc, "id", .Number, "42")
	script_kv(sc, "name", .String, "alpha-worker")
	script_kv(sc, "ok", .True)
	script_push(sc, .Key, "meta")
	script_push(sc, .Object)
	script_kv(sc, "env", .String, "prod")
	script_kv(sc, "rev", .Number, "7")
	script_push(sc, .Key, "tags")
	script_push(sc, .Array)
	script_push(sc, .String, "core")
	script_push(sc, .String, "fast")
	script_push(sc, .Close)
	script_push(sc, .Close)
	script_push(sc, .Close)
	script_finalize(sc)
}

build_tree_doc :: proc(ds: ^Doc_Store) {
	// Intentionally unsorted member key order so `sort_members` performs real reordering.
	unsorted_keys := [10]string{
		"zeta_score", "alpha_id", "mu_status", "delta_host", "omega_ts",
		"beta_role", "sigma_region", "gamma_tier", "kappa_owner", "epsilon_ok",
	}
	nbuf, kbuf: [32]u8
	root := doc_open(ds, .Array)
	total_items := TREE_OBJ_COUNT + TREE_WIDE_COUNT
	for i in 0 ..< TREE_OBJ_COUNT {
		obj := doc_open(ds, .Object)
		for k, j in unsorted_keys {
			key_sp := tape.SPELLING_DECODE if ((i + j) & 7) == 0 else 0
			switch j {
			case 0:
				doc_kv(ds, k, .Number, fmt.bprintf(nbuf[:], "%d.%02d", 10 + (i % 90), (i * 11) % 100), key_sp)
			case 1:
				doc_kv(ds, k, .Number, fmt.bprintf(nbuf[:], "%d", 1000 + i), key_sp)
			case 9:
				doc_kv(ds, k, .True if (i & 1) == 0 else .False, "true" if (i & 1) == 0 else "false", key_sp)
			case:
				doc_kv(ds, k, .String, "payload_value", key_sp)
			}
		}
		// Nested sub-object with 4 unsorted keys.
		doc_scalar(ds, .String, .Key, "nested_meta")
		sub := doc_open(ds, .Object)
		doc_kv(ds, "zone", .String, "az-2")
		doc_kv(ds, "build", .Number, "42")
		doc_kv(ds, "rack", .String, "r14", tape.SPELLING_DECODE)
		doc_kv(ds, "app", .String, "stury")
		doc_close(ds, sub, 4)

		// Nested array of 4 scalars.
		doc_scalar(ds, .String, .Key, "items")
		arr := doc_open(ds, .Array)
		doc_scalar(ds, .Number, .Value, "1")
		doc_scalar(ds, .String, .Value, "two")
		doc_scalar(ds, .True, .Value, "true")
		doc_scalar(ds, .Null, .Value, "null")
		doc_close(ds, arr, 4)

		doc_close(ds, obj, 12)
	}
	// Wide objects (> 64 keys) to exercise the heap-allocated `Sort_Entry` path in `sort_members`.
	for w in 0 ..< TREE_WIDE_COUNT {
		obj := doc_open(ds, .Object)
		for k in 0 ..< TREE_WIDE_KEYS {
			// Reverse-permuted key order.
			idx := (TREE_WIDE_KEYS - 1 - k + w * 13) % TREE_WIDE_KEYS
			key_s := fmt.bprintf(kbuf[:], "wide_key_%03d", idx)
			key_sp := tape.SPELLING_DECODE if (k & 7) == 0 else 0
			doc_kv(ds, key_s, .Number, fmt.bprintf(nbuf[:], "%d", k), key_sp)
		}
		doc_close(ds, obj, TREE_WIDE_KEYS)
	}
	doc_close(ds, root, total_items)
	doc_finalize(ds)
}

// An array of records, each with four attributes and comments on the record and two members.
build_facts_doc :: proc(ds: ^Doc_Store) {
	nbuf: [32]u8
	root := doc_open(ds, .Array)
	for i in 0 ..< FACT_OBJ_COUNT {
		obj := doc_open(ds, .Object)
		doc_attr(ds, obj, "id", fmt.bprintf(nbuf[:], "r%d", i))
		doc_attr(ds, obj, "class", "record")
		doc_attr(ds, obj, "lang", "en")
		doc_attr(ds, obj, "data-owner", "team-ops")
		doc_comment(ds, obj, "a record of the ledger")
		doc_scalar(ds, .String, .Key, "name")
		v := doc_scalar(ds, .String, .Value, "item")
		doc_comment(ds, v, "the item's name")
		doc_scalar(ds, .String, .Key, "count")
		v = doc_scalar(ds, .Number, .Value, fmt.bprintf(nbuf[:], "%d", i * 3))
		doc_comment(ds, v, "how many")
		doc_close(ds, obj, 2)
	}
	doc_close(ds, root, FACT_OBJ_COUNT)
	doc_finalize(ds)
}

build_text_and_b64 :: proc(d: ^Probe_Data) {
	num_patterns := [8]string{
		"0",
		"42",
		"-9876543210",
		"3.141592653589793",
		"-0.000125",
		"1.2345e+18",
		"18446744073709551615",
		"-2.718281828459045e-4",
	}
	nroot := doc_open(&d.num_store, .Array)
	for i in 0 ..< NUM_NODE_COUNT {
		s := num_patterns[i & 7]
		d.num_nodes[i] = doc_scalar(&d.num_store, .Number, .Value, s)
		d.text_b64_bytes += len(s)
	}
	doc_close(&d.num_store, nroot, NUM_NODE_COUNT)
	doc_finalize(&d.num_store)

	sizes := [8]int{0, 15, 32, 64, 128, 256, 512, 1024}
	payload_buf: [1024]u8
	for i in 0 ..< len(payload_buf) {
		payload_buf[i] = u8((i * 37 + 19) & 0xFF)
	}
	root := doc_open(&d.b64_store, .Array)
	for i in 0 ..< B64_NODE_COUNT {
		sz := sizes[i & 7]
		// Alternate direct-slice (`room == 0`) and scratch-decoded (`SPELLING_DECODE`) paths.
		sp := tape.SPELLING_DECODE if (i & 1) != 0 else 0
		d.b64_nodes[i] = doc_scalar(&d.b64_store, .Bytes, .Value, string(payload_buf[:sz]), sp)
		d.text_b64_bytes += sz
	}
	doc_close(&d.b64_store, root, B64_NODE_COUNT)
	doc_finalize(&d.b64_store)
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

main :: proc() {
	d := new(Probe_Data)
	defer {
		delete(d.long_buf)
		script_destroy(&d.ascii_script)
		script_destroy(&d.utf8_script)
		script_destroy(&d.small_script)
		doc_store_destroy(&d.tree_store)
		doc_store_destroy(&d.facts_store)
		doc_store_destroy(&d.num_store)
		doc_store_destroy(&d.b64_store)
		free(d)
	}

	// 1. Exact byte count for `out_put_byte_and_indent`.
	for i in 0 ..< OUT_INDENT_LINES {
		level := (i & 7) + ((i >> 3) & 3)
		d.out_indent_bytes += 1 + level * 2 + 8
	}

	// 2. Deterministic 256 KiB payload for `out_put_long_buf`.
	d.long_buf = make([]u8, LONG_BUF_BYTES)
	for i in 0 ..< len(d.long_buf) {
		d.long_buf[i] = u8('a' + (i % 26))
	}

	// 3-5. Token_Tape scripts (ASCII, UTF-8, small nested doc).
	build_ascii_script(&d.ascii_script)
	build_utf8_script(&d.utf8_script)
	build_small_script(&d.small_script)

	// 6-7. Multi-thousand-node unsorted document for `tree_walk_unsorted` and `tree_walk_sorted`.
	build_tree_doc(&d.tree_store)

	// 8. Number spelling and base64 document.
	build_text_and_b64(d)
	build_facts_doc(&d.facts_store)

	bench.run_with("out_put_byte_and_indent", d.out_indent_bytes, d, bench_out_put_byte_and_indent)
	bench.run_with("out_put_long_buf", LONG_BUF_BYTES * LONG_BUF_WRITES, d, bench_out_put_long_buf)
	bench.run_with("token_tape_ascii", d.ascii_script.text_bytes, d, bench_token_tape_ascii)
	bench.run_with("token_tape_utf8", d.utf8_script.text_bytes, d, bench_token_tape_utf8)
	bench.run_with("token_tape_small_docs", d.small_script.text_bytes * SMALL_DOC_REPS, d, bench_token_tape_small_docs)
	bench.run_with("tree_walk_unsorted", len(d.tree_store.src), d, bench_tree_walk_unsorted)
	bench.run_with("tree_walk_sorted", len(d.tree_store.src), d, bench_tree_walk_sorted)
	bench.run_with("tree_walk_facts", len(d.facts_store.src), d, bench_tree_walk_facts)
	bench.run_with("text_number_and_b64", d.text_b64_bytes, d, bench_text_number_and_b64)
}
