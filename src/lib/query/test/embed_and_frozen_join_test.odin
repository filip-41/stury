package query_test

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "stury:formats/json"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"
import "stury:testkit/util"

@(test)
embed_registry_tags_brief_and_depth_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Valid language tags (case-sensitive for jq, case-insensitive for sql).
	{
		l, fmt_flag, ok := query.embed_lang_from_tag("sql", false)
		testing.expect(t, ok && !fmt_flag && l == .Sql)
		l, fmt_flag, ok = query.embed_lang_from_tag("SQL", false)
		testing.expect(t, !ok && !fmt_flag)
		l, fmt_flag, ok = query.embed_lang_from_tag("SQL", true)
		testing.expect(t, ok && !fmt_flag && l == .Sql)
		l, fmt_flag, ok = query.embed_lang_from_tag("jq", false)
		testing.expect(t, ok && !fmt_flag && l == .Jq)
		l, fmt_flag, ok = query.embed_lang_from_tag("jsonpath", false)
		testing.expect(t, ok && !fmt_flag && l == .Jsonpath)
		l, fmt_flag, ok = query.embed_lang_from_tag("css", false)
		testing.expect(t, ok && !fmt_flag && l == .Css)
	}

	// Data format guardrails MUST be refused with `is_format == true`.
	formats := [?]string{"json", "JSON", "yaml", "toml", "xml", "html", "csv", "tsv", "cbor", "msgpack", "parquet", "arrow", "ndjson"}
	for f in formats {
		_, is_fmt, ok := query.embed_lang_from_tag(f, true)
		testing.expectf(t, !ok && is_fmt, "expected %q to be flagged as a data format", f)
	}

	// Unknown tag.
	{
		_, is_fmt, ok := query.embed_lang_from_tag("graphql", true)
		testing.expect(t, !ok && !is_fmt)
	}

	// Brief truncation collapses whitespace and caps at <= 60 bytes.
	{
		b1, e1 := query.embed_brief("  SELECT\n\ta, b\nFROM _  ", context.allocator)
		testing.expect(t, e1 == nil)
		defer delete(b1)
		testing.expect_value(t, b1, "SELECT a, b FROM _")

		long_q := "SELECT a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r FROM very_long_table_name WHERE x > 10"
		b2, e2 := query.embed_brief(long_q, context.allocator)
		testing.expect(t, e2 == nil)
		defer delete(b2)
		testing.expect(t, len(b2) <= 60)
		testing.expect(t, b2[len(b2) - 3:] == "...")
	}

	// Depth cap refuses embed_depth >= max_embed_depth cleanly.
	{
		reg: query.Embed_Registry
		_, cerr := query.compile_embed(&reg, .Sql, {
			src             = "SELECT 1",
			embed_depth     = 8,
			max_embed_depth = 8,
			allocator       = context.allocator,
		})
		testing.expect_value(t, cerr.kind, query.Embed_Error_Kind.Depth)
	}

	// `is_null_or_absent` detects both inline `NULL`/`ABSENT` and tape-backed `.Node` null.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		testing.expect(t, query.is_null_or_absent(query.NULL))
		testing.expect(t, query.is_null_or_absent(query.ABSENT))
		testing.expect(t, !query.is_null_or_absent(query.int_value(0)))

		doc, derr := json.build(transmute([]u8)string(`{"x":null,"y":1}`), .Json)
		testing.expect(t, derr == nil)
		root, st := query.document_value(&h, doc, true)
		testing.expect_value(t, st, query.Status.Ok)
		defer query.release(&h, root)

		xv, _ := query.member(&h, root, "x")
		defer query.release(&h, xv)
		yv, _ := query.member(&h, root, "y")
		defer query.release(&h, yv)
		testing.expect(t, query.is_null_or_absent(xv))
		testing.expect(t, !query.is_null_or_absent(yv))
	}
}

@(test)
frozen_hash_index_concurrent_probing_and_anti_join :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a tape-backed collection containing int, string, composite array, and object keys.
	src := `[
		{"id":10,"tag":"alpha","meta":{"k":"v1"}},
		{"id":20,"tag":"beta","meta":{"k":"v2"}},
		{"id":10,"tag":"alpha","meta":{"k":"v1"}},
		{"id":30,"tag":"gamma","meta":{"k":"v3"}}
	]`

	bh: query.Heap
	query.heap_init(&bh, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&bh), u64(0))
		query.heap_destroy(&bh)
	}

	doc, derr := json.build(transmute([]u8)src, .Json)
	testing.expect(t, derr == nil)
	root, rst := query.document_value(&bh, doc, true)
	testing.expect_value(t, rst, query.Status.Ok)
	defer query.release(&bh, root)

	// Key extractor producing composite `[id, meta]` keys (exercises nested .Node + .Array + .Object freezing).
	comp_extract :: proc(_: rawptr, h: ^query.Heap, row: query.Value) -> (query.Value, bool, query.Status) {
		id_v, st1 := query.member(h, row, "id")
		if st1 != .Ok { return query.ABSENT, false, st1 }
		meta_v, st2 := query.member(h, row, "meta")
		if st2 != .Ok { query.release(h, id_v); return query.ABSENT, false, st2 }
		arr, st3 := query.make_array(h, 2)
		if st3 != .Ok { query.release(h, id_v); query.release(h, meta_v); return query.ABSENT, false, st3 }
		if st4 := query.append_owned(h, &arr, id_v); st4 != .Ok {
			query.release(h, meta_v); query.release(h, arr); return query.ABSENT, false, st4
		}
		if st5 := query.append_owned(h, &arr, meta_v); st5 != .Ok {
			query.release(h, arr); return query.ABSENT, false, st5
		}
		return arr, true, .Ok
	}

	idx: query.Hash_Index
	query.hash_index_init(&idx, &bh)
	defer query.hash_index_destroy(&idx)
	cur, cst := query.cursor_open(&bh, root)
	testing.expect_value(t, cst, query.Status.Ok)
	ord := u32(0)
	for {
		k, row, more, nst := query.cursor_next(&bh, &cur)
		query.release(&bh, k)
		testing.expect_value(t, nst, query.Status.Ok)
		if !more { break }
		ck, ok_k, est := comp_extract(nil, &bh, row)
		testing.expect_value(t, est, query.Status.Ok)
		if ok_k {
			testing.expect_value(t, query.hash_index_add_ordinal(&idx, ck, row, ord), query.Status.Ok)
		}
		query.release(&bh, ck)
		query.release(&bh, row)
		ord += 1
	}
	query.cursor_close(&cur)

	// Freeze with `drop_packed_rows = true`.
	testing.expect_value(t, query.hash_index_freeze(&idx, drop_packed_rows = true), query.Status.Ok)
	testing.expect(t, idx.frozen)
	testing.expect_value(t, len(idx.packed), 0)

	// Mutations on a frozen index MUST fail cleanly.
	testing.expect_value(t, query.hash_index_add(&idx, query.int_value(99), query.NULL), query.Status.Error)

	// Concurrent lock-free probing from 4 worker threads, each with its own `query.Heap`.
	Worker_Arg :: struct {
		idx:    ^query.Hash_Index,
		failed: ^u32,
	}
	probe_worker :: proc(arg: rawptr) {
		wa := (^Worker_Arg)(arg)
		wh: query.Heap
		query.heap_init(&wh, context.allocator)
		defer {
			if query.heap_live(&wh) != 0 {
				sync.atomic_store(wa.failed, 1)
			}
			query.heap_destroy(&wh)
		}
		for _ in 0 ..< 200 {
			// Probe composite key [10, {"k": "v1"}] -> expects ordinals [0, 2].
			qdoc, qerr := json.build(transmute([]u8)string(`[10,{"k":"v1"}]`), .Json)
			if qerr != nil { sync.atomic_store(wa.failed, 1); return }
			qkey, qst := query.document_value(&wh, qdoc, true)
			if qst != .Ok { sync.atomic_store(wa.failed, 1); return }
			ords, lst := query.hash_index_lookup_indices(wa.idx, &wh, qkey)
			query.release(&wh, qkey)
			if lst != .Ok || len(ords) != 2 || ords[0] != 0 || ords[1] != 2 {
				sync.atomic_store(wa.failed, 1)
				return
			}

			// Probe missing key [99, {"k": "nope"}] -> expects empty.
			mdoc, merr := json.build(transmute([]u8)string(`[99,{"k":"nope"}]`), .Json)
			if merr != nil { sync.atomic_store(wa.failed, 1); return }
			mkey, mst := query.document_value(&wh, mdoc, true)
			if mst != .Ok { sync.atomic_store(wa.failed, 1); return }
			mords, mlst := query.hash_index_lookup_indices(wa.idx, &wh, mkey)
			query.release(&wh, mkey)
			if mlst != .Ok || len(mords) != 0 {
				sync.atomic_store(wa.failed, 1)
				return
			}
		}
	}

	failed: u32 = 0
	wa := Worker_Arg{idx = &idx, failed = &failed}
	threads: [4]^thread.Thread
	for i in 0 ..< len(threads) {
		threads[i] = thread.create_and_start_with_data(&wa, probe_worker)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, sync.atomic_load(&failed), u32(0))

	// Verify Join_Kind.Anti in `hash_join_fields`.
	{
		ldoc, _ := json.build(transmute([]u8)string(`[{"uid":10},{"uid":99},{"uid":20}]`), .Json)
		lval, _ := query.document_value(&bh, ldoc, true)
		defer query.release(&bh, lval)

		anti, ast := query.hash_join_fields(&bh, lval, root, "uid", "id", kind = .Anti)
		testing.expect_value(t, ast, query.Status.Ok)
		defer query.release(&bh, anti)
		testing.expect_value(t, query.length_of(&bh, anti), 1)
		e0, _ := query.element(&bh, anti, 0)
		defer query.release(&bh, e0)
		u0, _ := query.member(&bh, e0, "uid")
		defer query.release(&bh, u0)
		uv, ok := query.as_i64(u0)
		testing.expect(t, ok && uv == 99)
	}
}

@(test)
detach_borrowed_survives_document_and_source_free :: proc(t: ^testing.T) {
	testkit.deadline(t)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0))
		query.heap_destroy(&h)
	}

	// Build a borrowed document over a heap-allocated source buffer, detach it,
	// then destroy BOTH the tape document AND the source bytes before reading.
	raw := slice.clone(transmute([]u8)string(`{"id":42,"msg":"a long borrowed string value past inline","tags":["alpha","beta"],"nested":{"ok":true,"n":3.5}}`))
	doc, berr := json.build(raw, .Json)
	testing.expect_value(t, berr, tape.Error(nil))

	borrowed, dst := query.document_value(&h, doc, owned = false)
	testing.expect_value(t, dst, query.Status.Ok)

	detached, dtst := query.detach_borrowed(&h, borrowed)
	testing.expect_value(t, dtst, query.Status.Ok)
	defer query.release(&h, detached)

	query.release(&h, borrowed)
	tape.destroy_document(&doc)
	for i in 0 ..< len(raw) {
		raw[i] = 0xAA
	}
	delete(raw)

	buf := make([dynamic]u8, 0, 128)
	defer delete(buf)
	testing.expect_value(t, query.write_json(&h, &buf, detached), query.Status.Ok)
	testing.expect_value(t, string(buf[:]), `{"id":42,"msg":"a long borrowed string value past inline","tags":["alpha","beta"],"nested":{"ok":true,"n":3.5}}`)
}

@(test)
detach_borrowed_handles_deep_nesting_iteratively :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 20000

	// Build a temporary unowned document and nest its root 15,000 levels deep in built arrays.
	doc, err := build_text(`"borrowed-leaf"`, allocator = context.allocator)
	testing.expect(t, err == nil)
	leaf, ls := query.document_value(h, doc, owned = false)
	testing.expect_value(t, ls, query.Status.Ok)

	cur := leaf
	DEPTH :: 15000
	for _ in 0 ..< DEPTH {
		arr, as := query.make_array(h, 1)
		testing.expect_value(t, as, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &arr, cur), query.Status.Ok)
		cur = arr
	}

	detached, ds := query.detach_borrowed(h, cur)
	testing.expect_value(t, ds, query.Status.Ok)
	query.release(h, cur)

	// Destroy the backing tape.Document; `detached` must remain completely valid and self-contained.
	tape.destroy_document(&doc)

	walk := query.retain(detached)
	for _ in 0 ..< DEPTH {
		next, es := query.element(h, walk, 0)
		testing.expect_value(t, es, query.Status.Ok)
		query.release(h, walk)
		walk = next
	}
	testing.expect_value(t, query.text_of(walk), "borrowed-leaf")
	query.release(h, walk)
	query.release(h, detached)
}

@(test)
hash_index_freeze_handles_deep_keys_and_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 15000

	// Build a deep nested array key and verify `hash_index_freeze` works iteratively (zero native recursion).
	key, ks := query.text_value(h, "deep-key")
	testing.expect_value(t, ks, query.Status.Ok)
	DEPTH :: 10000
	for _ in 0 ..< DEPTH {
		arr, as := query.make_array(h, 1)
		testing.expect_value(t, as, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &arr, key), query.Status.Ok)
		key = arr
	}
	defer query.release(h, key)

	idx: query.Hash_Index
	query.hash_index_init(&idx, h)
	defer query.hash_index_destroy(&idx)
	testing.expect_value(t, query.hash_index_add_ordinal(&idx, key, query.int_value(7), 42), query.Status.Ok)
	testing.expect_value(t, query.hash_index_freeze(&idx, drop_packed_rows = true), query.Status.Ok)

	probe_h: query.Heap
	query.heap_init(&probe_h, h.allocator, depth = 15000)
	defer {
		testing.expect_value(t, query.heap_live(&probe_h), u64(0))
		query.heap_destroy(&probe_h)
	}
	hits, hs := query.hash_index_lookup_indices(&idx, &probe_h, key)
	testing.expect_value(t, hs, query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0], u32(42))

	// Sweep OOM during `hash_index_freeze` with nested object/array keys; must never leak or double-free.
	run_freeze :: proc(data: rawptr, alloc: runtime.Allocator) {
		leaked := (^int)(data)
		fh: query.Heap
		query.heap_init(&fh, alloc)
		defer query.heap_destroy(&fh)

		doc, err := build_text(`{"a":[1,"two",{"b":"three"}]}`, allocator = alloc)
		if err != nil {
			return
		}
		kobj, kst := query.document_value(&fh, doc, true)
		if kst != .Ok {
			tape.destroy_document(&doc)
			query.clear_error(&fh)
			return
		}
		defer query.release(&fh, kobj)

		fidx: query.Hash_Index
		query.hash_index_init(&fidx, &fh)
		if query.hash_index_add(&fidx, kobj, query.int_value(1)) == .Ok {
			_ = query.hash_index_freeze(&fidx, drop_packed_rows = true)
		}
		query.hash_index_destroy(&fidx)
		query.clear_error(&fh)
		query.release(&fh, kobj)
		kobj = query.ABSENT
		leaked^ += int(query.heap_live(&fh))
	}
	leaked: int
	sweep := util.sweep_failures(run_freeze, &leaked)
	testing.expect(t, sweep.runs > 5)
	testing.expect_value(t, sweep.bad, 0)
	testing.expect_value(t, leaked, 0)
}

@(test)
embed_brief_preserves_valid_utf8_at_truncation_boundary :: proc(t: ^testing.T) {
	util.deadline(t)
	cases := [?]string{
		// 2-byte UTF-8 ('é' = C3 A9) straddling byte 57.
		strings.concatenate({strings.repeat("a", 56, context.temp_allocator), "ééé"}, context.temp_allocator),
		// 3-byte UTF-8 ('中' = E4 B8 AD) straddling byte 57.
		strings.concatenate({strings.repeat("a", 55, context.temp_allocator), "中文测试"}, context.temp_allocator),
		// 4-byte UTF-8 ('😀' = F0 9F 98 80) straddling byte 57.
		strings.concatenate({strings.repeat("a", 54, context.temp_allocator), "😀😀😀"}, context.temp_allocator),
	}
	for s in cases {
		brief, err := query.embed_brief(s, context.allocator)
		testing.expect(t, err == nil)
		defer delete(brief)
		testing.expectf(t, len(brief) <= 60, "brief too long: %d", len(brief))
		testing.expectf(t, strings.has_suffix(brief, "..."), "expected ellipsis: %q", brief)
		testing.expectf(t, kernel.utf8_valid(transmute([]u8)brief), "invalid UTF-8 in brief: %x", transmute([]u8)brief)
	}
}

@(test)
scan_embed_raw_profiles_raw_hashes_nesting_and_errors :: proc(t: ^testing.T) {
	util.deadline(t)

	Case :: struct {
		src:        string,
		tag:        string,
		open_pos:   int,
		ci:         bool,
		want_match: bool,
		want_err:   query.Embed_Scan_Error,
		want_body:  string,
		want_end:   int,
	}

	cases := [?]Case{
		// Adjacency checks: space before `{`, `(...)`, or `# comment` must NOT match.
		{`~sql { SELECT 1 }`, "sql", 4, true, false, .None, "", 0},
		{`~sql('SELECT 1')`, "sql", 4, true, false, .None, "", 0},
		{`~jq# comment`, "jq", 3, false, false, .None, "", 0},

		// Basic balanced braces & object literal at start (`~jq{{a: .x}}` is NOT a raw delimiter).
		{`~sql{ SELECT 'prod' }`, "sql", 4, true, true, .None, ` SELECT 'prod' `, 21},
		{`~jq{{a: .x}}`, "jq", 3, false, true, .None, `{a: .x}`, 12},

		// Raw `#`-delimited forms (arbitrary `#` count, zero inner interpretation).
		{`~sql#{ SELECT 'C:\' }#`, "sql", 4, true, true, .None, ` SELECT 'C:\' `, 22},
		{`~sql##{ SELECT '}#' }##`, "sql", 4, true, true, .None, ` SELECT '}#' `, 23},
		{`~jq#{ "unbalanced } }#`, "jq", 3, false, true, .None, ` "unbalanced } `, 22},

		// SQL profile: doubled-quote escaping (no `\`), `--` line comment, nested `/* /* */ */`.
		{`~sql{ SELECT 'a''}b', 'C:\', "col""}", ` + "`id``}`" + ` -- }'` + "\n" + `/* outer /* } */ inner */ }`, "sql", 4, true, true, .None, ` SELECT 'a''}b', 'C:\', "col""}", ` + "`id``}`" + ` -- }'` + "\n" + `/* outer /* } */ inner */ `, 80},

		// JSONPath profile trims outer padding inside `~jsonpath{ ... }` for RFC 9535 compatibility.
		{`~jsonpath{ $.tags[*] }`, "jsonpath", 9, true, true, .None, `$.tags[*]`, 22},

		// jq profile: `\"` / `\\` escapes, `\( ... )` interpolation with braces & strings, `#` comment w/ `\` continuation & apostrophe.
		{`~jq{ "a\"}" + "b\\" + "\( {k: "x}"} )" # don't close } \` + "\n" + `still comment }` + "\n" + `}`, "jq", 3, false, true, .None, ` "a\"}" + "b\\" + "\( {k: "x}"} )" # don't close } \` + "\n" + `still comment }` + "\n", 74},

		// CSS profile: quotes, `/* } */`, and backslash escapes `\\` / `\}`.
		{`~css{ div.a\}b[title="}"] /* } */ }`, "css", 4, false, true, .None, ` div.a\}b[title="}"] /* } */ `, 35},

		// XPath profile: raw `'...'` / `"..."` (no backslash escape).
		{`~xpath{ //a[@x='C:\' and @y="}"] }`, "xpath", 6, false, true, .None, ` //a[@x='C:\' and @y="}"] `, 34},

		// Recursive nested embeds across language quoting/comment boundaries.
		{`~jq{ . | ~sql#{ '}' }# }`, "jq", 3, false, true, .None, ` . | ~sql#{ '}' }# `, 24},
		{`~jq{ . | ~sql{ SELECT 'a}b' } }`, "jq", 3, false, true, .None, ` . | ~sql{ SELECT 'a}b' } `, 31},
		{`~sql{ SELECT ~jq{ "a\"}" }(x) }`, "sql", 4, true, true, .None, ` SELECT ~jq{ "a\"}" }(x) `, 31},

		// Unterminated errors.
		{`~sql{ SELECT 1`, "sql", 4, true, true, .Unterminated, "", 14},
		{`~sql#{ SELECT 1 }`, "sql", 4, true, true, .Unterminated, "", 17},
		{`~sql{ SELECT 'abc}`, "sql", 4, true, true, .Unterminated, "", 18},
		{`~sql{ /* nested /* } */ }`, "sql", 4, true, true, .Unterminated, "", 25},
		{`~jq{ "unterminated }`, "jq", 3, false, true, .Unterminated, "", 20},
		{`~jq{ "\( .x }" }`, "jq", 3, false, true, .Unterminated, "", 16},
	}

	for c in cases {
		res, matched := query.scan_embed_raw(transmute([]u8)c.src, c.tag, c.open_pos, c.ci)
		testing.expectf(t, matched == c.want_match, "src=%q: matched=%v want=%v", c.src, matched, c.want_match)
		if !c.want_match {
			continue
		}
		testing.expectf(t, res.err == c.want_err, "src=%q: err=%v want=%v", c.src, res.err, c.want_err)
		if c.want_err == .None {
			testing.expectf(t, c.src[res.body_lo:res.body_hi] == c.want_body, "src=%q: body=%q want=%q", c.src, c.src[res.body_lo:res.body_hi], c.want_body)
			testing.expectf(t, res.end_pos == c.want_end, "src=%q: end=%d want=%d", c.src, res.end_pos, c.want_end)
		}
	}

	// Nesting depth cap prevents unbounded recursion.
	deep := `~jq{~jq{~jq{~jq{ . }}}}`
	dres, dmatch := query.scan_embed_raw(transmute([]u8)deep, "jq", 3, false, max_depth = 2)
	testing.expect(t, dmatch)
	testing.expect_value(t, dres.err, query.Embed_Scan_Error.Depth_Exceeded)
}
