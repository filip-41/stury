package query_test

import "base:runtime"
import "core:fmt"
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
		l, fmt_flag, ok = query.embed_lang_from_tag("sq", false)
		testing.expect(t, ok && !fmt_flag && l == .Sq)
		testing.expect_value(t, query.embed_lang_name(.Sq), "sq")
		l, fmt_flag, ok = query.embed_lang_from_tag("SQ", false)
		testing.expect(t, !ok && !fmt_flag)
		l, fmt_flag, ok = query.embed_lang_from_tag("SQ", true)
		testing.expect(t, ok && !fmt_flag && l == .Sq)
		l, fmt_flag, ok = query.embed_lang_from_tag("peg", false)
		testing.expect(t, ok && !fmt_flag && l == .Peg)
		testing.expect_value(t, query.embed_lang_name(.Peg), "peg")
		l, fmt_flag, ok = query.embed_lang_from_tag("PEG", false)
		testing.expect(t, !ok && !fmt_flag)
		l, fmt_flag, ok = query.embed_lang_from_tag("PEG", true)
		testing.expect(t, ok && !fmt_flag && l == .Peg)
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

	// Brief truncation collapses whitespace and caps at <= 60 bytes via `compile_embed`.
	{
		stub_reg: query.Embed_Registry
		stub_reg.providers[.Sql] = {
			compile = proc(_: query.Embed_Compile_Request) -> (query.Embed_Compile_Result, query.Compile_Error) { return {}, {} },
			run     = proc(_: query.Embed_Run_Request, _: query.Emit_Proc, _: rawptr) -> query.Run_End { return .Done },
		}
		ep1, e1 := query.compile_embed(&stub_reg, .Sql, {src = "  SELECT\n\ta, b\nFROM _  ", allocator = context.allocator})
		testing.expect_value(t, e1.kind, query.Compile_Error_Kind.None)
		defer query.destroy_embed_program(&ep1)
		testing.expect_value(t, ep1.src_brief, "SELECT a, b FROM _")

		long_q := "SELECT a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r FROM very_long_table_name WHERE x > 10"
		ep2, e2 := query.compile_embed(&stub_reg, .Sql, {src = long_q, allocator = context.allocator})
		testing.expect_value(t, e2.kind, query.Compile_Error_Kind.None)
		defer query.destroy_embed_program(&ep2)
		testing.expect(t, len(ep2.src_brief) <= 60)
		testing.expect(t, ep2.src_brief[len(ep2.src_brief) - 3:] == "...")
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
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.Depth)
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
	stub_reg: query.Embed_Registry
	stub_reg.providers[.Sql] = {
		compile = proc(_: query.Embed_Compile_Request) -> (query.Embed_Compile_Result, query.Compile_Error) { return {}, {} },
		run     = proc(_: query.Embed_Run_Request, _: query.Emit_Proc, _: rawptr) -> query.Run_End { return .Done },
	}
	for s in cases {
		ep, err := query.compile_embed(&stub_reg, .Sql, {src = s, allocator = context.allocator})
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer query.destroy_embed_program(&ep)
		brief := ep.src_brief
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

@(test)
scan_embed_raw_sq_profile_comments_strings_patterns_and_nesting :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		src, want_body: string,
	}
	cases := [?]Case{
		// `#` line comments hide braces and quotes through the newline.
		{`~sq{ # } not a close` + "\n" + ` 1 }`, " # } not a close\n 1 "},
		// `"..."` with `\"` and `\\` escapes.
		{`~sq{ "a\"}" + "b\\" }`, ` "a\"}" + "b\\" `},
		// `'...'` raw strings with doubled-quote escapes.
		{`~sq{ 'it''s }' }`, ` 'it''s }' `},
		// `f"..."` interpolation with nested braces and nested quoted strings.
		{`~sq{ f"x={ {a: "}"} }" }`, ` f"x={ {a: "}"} }" `},
		// `f'...'` interpolation with doubled quotes and inner strings.
		{`~sq{ f'it''s { "}" }' }`, ` f'it''s { "}" }' `},
		// `~r/.../flags` regex patterns mask braces and `#` inside the pattern.
		{`~sq{ ~r/}/g + ~r/#[}]+/i }`, ` ~r/}/g + ~r/#[}]+/i `},
		// `~g/.../` glob patterns mask braces and `#` inside the pattern.
		{`~sq{ ~g/a}#b/ }`, ` ~g/a}#b/ `},
		// `~p{...}` structural patterns use sq lexical rules (`#` comments, `'...'` raw strings, `~r/}/`), not generic embed scanning.
		{`~sq{ match x { ~p{ a: '#' } => 1 } }`, ` match x { ~p{ a: '#' } => 1 } `},
		{`~sq{ match x { ~p{ a: 'it''s }' # } comment` + "\n" + ` b: ~r/}/ } => 1 } }`, " match x { ~p{ a: 'it''s }' # } comment\n b: ~r/}/ } => 1 } "},
		// Nested embeds: balanced, raw hash-delimited, and inside f-string interpolation.
		{`~sq{ ~jq{ "a\"}" } }`, ` ~jq{ "a\"}" } `},
		{`~sq{ ~sql#{ '}' }# }`, ` ~sql#{ '}' }# `},
		{`~sq{ f"{ ~jq{ "}" } }" }`, ` f"{ ~jq{ "}" } }" `},
		// Raw `#`-delimited embed skips all interpretation.
		{`~sq#{ '"}' }#`, ` '"}' `},
	}
	for c in cases {
		res, matched := query.scan_embed_raw(transmute([]u8)c.src, "sq", 3, false)
		testing.expectf(t, matched, "src=%q not matched", c.src)
		testing.expectf(t, res.err == .None, "src=%q err=%v", c.src, res.err)
		testing.expectf(t, c.src[res.body_lo:res.body_hi] == c.want_body, "src=%q body=%q want=%q", c.src, c.src[res.body_lo:res.body_hi], c.want_body)
		testing.expectf(t, res.end_pos == len(c.src), "src=%q end=%d want=%d", c.src, res.end_pos, len(c.src))
	}

	bad := [?]string{
		`~sq{ "abc}`,
		`~sq{ 'abc}`,
		`~sq{ f"{ "x }`,
		`~sq{ ~r/abc }`,
		`~sq{ ~g/abc }`,
		`~sq{ # comment to eof }`,
	}
	for s in bad {
		res, matched := query.scan_embed_raw(transmute([]u8)s, "sq", 3, false)
		testing.expectf(t, matched, "src=%q not matched", s)
		testing.expectf(t, res.err == .Unterminated, "src=%q err=%v", s, res.err)
	}

	// Interpolation nesting depth is capped.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "~sq{ ")
	for _ in 0 ..< 70 {
		strings.write_string(&sb, `f"{ `)
	}
	strings.write_string(&sb, "1")
	for _ in 0 ..< 70 {
		strings.write_string(&sb, ` }"`)
	}
	strings.write_string(&sb, " }")
	deep_interp := strings.to_string(sb)
	res, matched := query.scan_embed_raw(transmute([]u8)deep_interp, "sq", 3, false)
	testing.expect(t, matched)
	testing.expect_value(t, res.err, query.Embed_Scan_Error.Depth_Exceeded)
}

@(test)
keyed_heap_seed_objects_hashes_and_frozen_index :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ALT_SEED :: u64(0xA5A5_5A5A_1234_5678)
	RAND_SEED := tape.random_seed()
	testing.expect(t, RAND_SEED != 0)

	h0, h_alt, h_rand: query.Heap
	query.heap_init(&h0, context.allocator, seed = 0)
	query.heap_init(&h_alt, context.allocator, seed = ALT_SEED)
	query.heap_init(&h_rand, context.allocator, seed = RAND_SEED)
	defer {
		testing.expect_value(t, query.heap_live(&h0), u64(0))
		testing.expect_value(t, query.heap_live(&h_alt), u64(0))
		testing.expect_value(t, query.heap_live(&h_rand), u64(0))
		query.heap_destroy(&h0)
		query.heap_destroy(&h_alt)
		query.heap_destroy(&h_rand)
	}

	// 1. Scalar hashes vary by seed while preserving cross-numeric equality (`1 == 1.0`).
	sv, sv_st := query.text_value(&h0, "collision_probe")
	testing.expect_value(t, sv_st, query.Status.Ok)
	defer query.release(&h0, sv)
	h0_s, hs0 := query.hash(&h0, sv)
	h_alt_s, hsa := query.hash(&h_alt, sv)
	h_rand_s, hsr := query.hash(&h_rand, sv)
	testing.expect(t, hs0 == .Ok && hsa == .Ok && hsr == .Ok)
	testing.expect(t, h0_s != h_alt_s && h0_s != h_rand_s)

	h1_i, st1i := query.hash(&h_alt, query.int_value(1))
	h1_f, st1f := query.hash(&h_alt, query.double_value(1.0))
	testing.expect(t, st1i == .Ok && st1f == .Ok && h1_i == h1_f)
	h42_i, st42i := query.hash(&h_rand, query.int_value(42))
	h42_f, st42f := query.hash(&h_rand, query.double_value(42.0))
	testing.expect(t, st42i == .Ok && st42f == .Ok && h42_i == h42_f)

	// 2. Adversarial keys colliding mod 32 under seed=0 disperse across >= 10 buckets under ALT_SEED & RAND_SEED.
	colliders: [24][16]u8
	collider_lens: [24]int
	found := 0
	for i := 0; found < len(colliders) && i < 100_000; i += 1 {
		s := fmt.bprintf(colliders[found][:], "q_%d", i)
		tv, tv_st := query.text_value(&h0, s)
		testing.expect_value(t, tv_st, query.Status.Ok)
		hv, h_st := query.hash(&h0, tv)
		query.release(&h0, tv)
		testing.expect_value(t, h_st, query.Status.Ok)
		if (hv & 31) == 0 {
			collider_lens[found] = len(s)
			found += 1
		}
	}
	testing.expect_value(t, found, len(colliders))
	buckets_alt: u32
	buckets_rand: u32
	for i in 0 ..< found {
		tv, tv_st := query.text_value(&h_alt, string(colliders[i][:collider_lens[i]]))
		testing.expect_value(t, tv_st, query.Status.Ok)
		ha, _ := query.hash(&h_alt, tv)
		hr, _ := query.hash(&h_rand, tv)
		query.release(&h_alt, tv)
		buckets_alt |= u32(1) << (u32(ha) & 31)
		buckets_rand |= u32(1) << (u32(hr) & 31)
	}
	pop_alt, pop_rand := 0, 0
	for b in u32(0) ..< 32 {
		if (buckets_alt >> b) & 1 != 0 {
			pop_alt += 1
		}
		if (buckets_rand >> b) & 1 != 0 {
			pop_rand += 1
		}
	}
	testing.expectf(t, pop_alt >= 10 && pop_rand >= 10, "query hash dispersal too low: alt=%d rand=%d", pop_alt, pop_rand)

	// 3. Object_Block (> SMALL_OBJECT) COW and cross-heap reads preserve object slot seeds.
	obj, obj_st := query.make_object(&h_alt, 20)
	testing.expect_value(t, obj_st, query.Status.Ok)
	for i in 0 ..< 20 {
		var_buf: [16]u8
		ks := fmt.bprintf(var_buf[:], "k_%02d", i)
		k_val, k_st := query.text_value(&h_alt, ks)
		testing.expect_value(t, k_st, query.Status.Ok)
		// `object_put` takes ownership of `k_val`.
		put_st := query.object_put(&h_alt, &obj, k_val, query.int_value(i64(i)))
		testing.expect_value(t, put_st, query.Status.Ok)
	}
	// Shared reference triggers `own_object` COW clone while preserving existing slot seed and keys.
	cow := query.retain(obj)
	k_extra, ke_st := query.text_value(&h_alt, "extra")
	testing.expect_value(t, ke_st, query.Status.Ok)
	testing.expect_value(t, query.object_put(&h_alt, &cow, k_extra, query.int_value(777)), query.Status.Ok)

	v_orig, ok_orig := query.member(&h_alt, obj, "k_13")
	n_orig, ok_ni := query.as_i64(v_orig)
	testing.expect(t, ok_orig == .Ok && ok_ni && n_orig == 13)
	query.release(&h_alt, v_orig)

	// Cross-heap lookup on `obj` using `h_rand` (different heap seed) still uses `obj`'s own slot seed.
	v_cross, ok_cross := query.member(&h_rand, obj, "k_19")
	n_cross, ok_nc := query.as_i64(v_cross)
	testing.expect(t, ok_cross == .Ok && ok_nc && n_cross == 19)
	query.release(&h_alt, v_cross)

	v_cow, ok_cow := query.member(&h_alt, cow, "k_13")
	n_cow, ok_ncow := query.as_i64(v_cow)
	testing.expect(t, ok_cow == .Ok && ok_ncow && n_cow == 13)
	query.release(&h_alt, v_cow)
	v_extra, ok_extra := query.member(&h_alt, cow, "extra")
	n_extra, ok_ne := query.as_i64(v_extra)
	testing.expect(t, ok_extra == .Ok && ok_ne && n_extra == 777)
	query.release(&h_alt, v_extra)
	v_miss, miss_st := query.member(&h_alt, obj, "extra")
	testing.expect(t, miss_st == .Ok && v_miss.kind == .Absent)
	query.release(&h_alt, obj)
	query.release(&h_alt, cow)

	// 4. Frozen `Hash_Index` built on `h_alt` probes accurately from a DIFFERENT-seed `h_rand`.
	idx: query.Hash_Index
	query.hash_index_init(&idx, &h_alt)
	defer query.hash_index_destroy(&idx)
	for i in 0 ..< 4 {
		k_row, kr_st := query.text_value(&h_alt, i % 2 == 0 ? "even" : "odd")
		testing.expect_value(t, kr_st, query.Status.Ok)
		testing.expect_value(t, query.hash_index_add_ordinal(&idx, k_row, query.int_value(i64(i)), u32(i)), query.Status.Ok)
		query.release(&h_alt, k_row)
	}
	testing.expect_value(t, query.hash_index_freeze(&idx, drop_packed_rows = true), query.Status.Ok)

	probe_k, pk_st := query.text_value(&h_rand, "even")
	testing.expect_value(t, pk_st, query.Status.Ok)
	defer query.release(&h_rand, probe_k)
	hits, hit_st := query.hash_index_lookup_indices(&idx, &h_rand, probe_k)
	testing.expect(t, hit_st == .Ok && len(hits) == 2 && hits[0] == 0 && hits[1] == 2)
}

@(test)
peg_embed_provider_scan_compile_run_and_budgets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `scan_embed_raw` scans balanced `~peg{...}` (ignoring braces in classes/strings/comments/regex)
	//    and raw `~peg#{...}#` delimiters.
	{
		src := `~peg{ blk <- { k: [^{}]+, '=', v: [0-9]+ :int } # } comment` + "\n}"
		res, matched := query.scan_embed_raw(transmute([]u8)src, "peg", 4, case_insensitive = false)
		testing.expect(t, matched && res.err == .None)
		testing.expect_value(t, res.end_pos, len(src))
		testing.expect(t, strings.contains(src[res.body_lo:res.body_hi], "k: [^{}]+"))

		raw_src := `~peg#{ blk <- '{' k: [a-z]+ '}' }#`
		rres, rmatched := query.scan_embed_raw(transmute([]u8)raw_src, "peg", 4, case_insensitive = false)
		testing.expect(t, rmatched && rres.err == .None)
		testing.expect_value(t, rres.end_pos, len(raw_src))
		testing.expect_value(t, raw_src[rres.body_lo:rres.body_hi], ` blk <- '{' k: [a-z]+ '}' `)
	}

	// 2. Compile errors (syntax and left recursion) map cleanly through `compile_embed`.
	reg: query.Embed_Registry
	reg.providers[.Peg] = query.peg_embed_provider()
	{
		_, bad_err := query.compile_embed(&reg, .Peg, {src = `a <- a 'x' / 'x'`, allocator = context.allocator})
		defer query.destroy_compile_error(&bad_err)
		testing.expect_value(t, bad_err.kind, query.Compile_Error_Kind.Syntax)
		testing.expect(t, strings.contains(bad_err.message, "left-recursive"), bad_err.message)
	}

	// 3. Compile, compose_plan, run on plain string, escaped JSON `.Node`, mismatch, non-string, and step cap.
	ep, cerr := query.compile_embed(&reg, .Peg, {
		src       = `doc <- { a: [a-z]+, '\n', k: [a-z]+, '=', v: [0-9]+ :int } !.`,
		allocator = context.allocator,
	})
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	defer query.destroy_embed_program(&ep)

	plan, plan_ok := ep.provider.compose_plan(ep.handle, {}, nil, context.allocator)
	testing.expect(t, plan_ok && plan.main.mode == .Whole && !plan.main.facts)
	query.destroy_plan(&plan)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0))
		query.heap_destroy(&h)
	}

	Capture :: struct {
		h:     ^query.Heap,
		val:   query.Value,
		count: int,
	}
	cap_emit :: proc(raw: rawptr, v: query.Value) -> bool {
		c := (^Capture)(raw)
		c.count += 1
		if c.count == 1 {
			c.val = v
		} else {
			query.release(c.h, v)
		}
		return true
	}

	// Escaped JSON string `.Node` decodes `\n` before PEG matching and does not fabricate flat coordinates.
	{
		doc, derr := json.build(transmute([]u8)string(`{"msg":"hi\nport=8080"}`))
		testing.expect(t, derr == nil)
		root, rst := query.document_value(&h, doc, owned = true)
		testing.expect_value(t, rst, query.Status.Ok)
		defer query.release(&h, root)
		msg, mst := query.member(&h, root, "msg")
		testing.expect_value(t, mst, query.Status.Ok)
		defer query.release(&h, msg)

		cap_state := Capture{h = &h, val = query.ABSENT}
		end := ep.provider.run({
			handle       = ep.handle,
			h            = &h,
			input        = msg,
			keep_origins = true,
		}, cap_emit, &cap_state)
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, cap_state.count, 1)
		defer query.release(&h, cap_state.val)

		vv, vst := query.member(&h, cap_state.val, "v")
		testing.expect_value(t, vst, query.Status.Ok)
		defer query.release(&h, vv)
		n, nok := query.as_i64(vv)
		testing.expect(t, nok && n == 8080)
		_, has_pl := query.value_place(&h, vv)
		testing.expect(t, !has_pl)
	}

	// Verbatim JSON string `.Node` preserves exact content-start `(byte, line, col)` when `keep_origins` is true,
	// and omits provenance when `keep_origins` is false.
	{
		ep_v, verr := query.compile_embed(&reg, .Peg, {
			src       = `doc <- { k: [a-z]+, '=', v: [0-9]+ :int, tag = 'fixed' } !.`,
			allocator = context.allocator,
		})
		testing.expect_value(t, verr.kind, query.Compile_Error_Kind.None)
		defer query.destroy_embed_program(&ep_v)

		doc, derr := json.build(transmute([]u8)string(`{"msg":"port=8080"}`))
		testing.expect(t, derr == nil)
		root, rst := query.document_value(&h, doc, owned = true)
		testing.expect_value(t, rst, query.Status.Ok)
		defer query.release(&h, root)
		msg, mst := query.member(&h, root, "msg")
		testing.expect_value(t, mst, query.Status.Ok)
		defer query.release(&h, msg)

		cap_orig := Capture{h = &h, val = query.ABSENT}
		end := ep_v.provider.run({handle = ep_v.handle, h = &h, input = msg, keep_origins = true}, cap_emit, &cap_orig)
		testing.expect_value(t, end, query.Run_End.Done)
		defer query.release(&h, cap_orig.val)

		vv, vst := query.member(&h, cap_orig.val, "v")
		testing.expect_value(t, vst, query.Status.Ok)
		defer query.release(&h, vv)
		pl, has_pl := query.value_place(&h, vv)
		testing.expect(t, has_pl)
		testing.expect_value(t, pl.byte, u64(13))
		testing.expect_value(t, pl.line, u64(1))
		testing.expect_value(t, pl.col, u64(14))

		// Parsing a PEG constant string (`tag = 'fixed'`) must not fabricate `{byte:0, line:1, col:1}`.
		tag_v, tst := query.member(&h, cap_orig.val, "tag")
		testing.expect_value(t, tst, query.Status.Ok)
		defer query.release(&h, tag_v)
		ep_const, cerr2 := query.compile_embed(&reg, .Peg, {src = `r <- [a-z]+ !.`, allocator = context.allocator})
		testing.expect_value(t, cerr2.kind, query.Compile_Error_Kind.None)
		defer query.destroy_embed_program(&ep_const)
		cap_c := Capture{h = &h, val = query.ABSENT}
		testing.expect_value(t, ep_const.provider.run({handle = ep_const.handle, h = &h, input = tag_v, keep_origins = true}, cap_emit, &cap_c), query.Run_End.Done)
		defer query.release(&h, cap_c.val)
		_, const_pl := query.value_place(&h, cap_c.val)
		testing.expect(t, !const_pl)

		// `keep_origins = false` produces synthetic values with no fabricated origin.
		cap_no := Capture{h = &h, val = query.ABSENT}
		testing.expect_value(t, ep_v.provider.run({handle = ep_v.handle, h = &h, input = msg, keep_origins = false}, cap_emit, &cap_no), query.Run_End.Done)
		defer query.release(&h, cap_no.val)
		vv2, _ := query.member(&h, cap_no.val, "v")
		defer query.release(&h, vv2)
		_, no_pl := query.value_place(&h, vv2)
		testing.expect(t, !no_pl)
	}

	// Parse mismatch with `err_msg != nil, err_msg_owned == nil` returns static fallback without leaking.
	{
		bad_in, bist := query.text_value(&h, "hi\nport=bad")
		testing.expect_value(t, bist, query.Status.Ok)
		defer query.release(&h, bad_in)
		err_msg := ""
		end := ep.provider.run({
			handle  = ep.handle,
			h       = &h,
			input   = bad_in,
			err_msg = &err_msg,
		}, nil, nil)
		testing.expect_value(t, end, query.Run_End.Failed)
		testing.expect_value(t, err_msg, "~peg: PEG parse failed")
	}

	// Parse mismatch reports line/col and rule name.
	{
		bad_in, bist := query.text_value(&h, "hi\nport=bad")
		testing.expect_value(t, bist, query.Status.Ok)
		defer query.release(&h, bad_in)
		err_msg := ""
		err_owned := false
		defer if err_owned && len(err_msg) > 0 { delete(err_msg, query.heap_allocator(&h)) }
		end := ep.provider.run({
			handle        = ep.handle,
			h             = &h,
			input         = bad_in,
			err_msg       = &err_msg,
			err_msg_owned = &err_owned,
		}, nil, nil)
		testing.expect_value(t, end, query.Run_End.Failed)
		testing.expect(t, strings.contains(err_msg, "~peg: PEG parse failed at line 2, col 6"), err_msg)
	}

	// Non-string input returns a clear error.
	{
		err_msg := ""
		err_owned := false
		end := ep.provider.run({
			handle        = ep.handle,
			h             = &h,
			input         = query.int_value(7),
			err_msg       = &err_msg,
			err_msg_owned = &err_owned,
		}, nil, nil)
		testing.expect_value(t, end, query.Run_End.Failed)
		testing.expect_value(t, err_msg, "~peg: requires string input")
		testing.expect(t, !err_owned)
	}

	// Zero remaining steps fails with `.Exceeded`.
	{
		ok_in, oist := query.text_value(&h, "hi\nport=1")
		testing.expect_value(t, oist, query.Status.Ok)
		defer query.release(&h, ok_in)
		rem := u64(0)
		end := ep.provider.run({
			handle          = ep.handle,
			h               = &h,
			input           = ok_in,
			steps_remaining = &rem,
		}, nil, nil)
		testing.expect_value(t, end, query.Run_End.Exceeded)
	}
}
