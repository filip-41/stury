package dsv_tests

import "core:strings"
import "core:testing"
import "stury:formats/dsv"
import "stury:host"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
row_cursor_csv_tsv_plain_and_decode :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// CSV: unquoted, quoted, escaped quotes, embedded comma/LF/CRLF/CR, blank lines, trailing empty cell at EOF.
	csv_text := "\n\r\n1,alpha,\"hi, \"\"world\"\"\"\r\n2,\"line1\nline2\",\"r\rkeep\"\n3,\"\",\n4,tail,"
	src := transmute([]u8)csv_text
	cur := dsv.row_cursor_init()
	pos := 0
	cells: [3]dsv.Cell
	dec_buf: [64]u8

	r0, ok0, bad0 := dsv.row_cursor_next(&cur, src, &pos, len(src), .Csv, ',', cells[:])
	testing.expect(t, ok0 && !bad0 && r0.had_quoted)
	s0, dok0 := dsv.cell_decode(src, .Csv, cells[2], dec_buf[:])
	testing.expect(t, dok0 && s0 == `hi, "world"`)

	r1, ok1, bad1 := dsv.row_cursor_next(&cur, src, &pos, len(src), .Csv, ',', cells[:])
	testing.expect(t, ok1 && !bad1 && r1.had_quoted)
	s1, dok1 := dsv.cell_decode(src, .Csv, cells[1], dec_buf[:])
	testing.expect(t, dok1 && s1 == "line1\nline2")
	s1c, dok1c := dsv.cell_decode(src, .Csv, cells[2], dec_buf[:])
	testing.expect(t, dok1c && s1c == "r\rkeep")

	r2, ok2, bad2 := dsv.row_cursor_next(&cur, src, &pos, len(src), .Csv, ',', cells[:])
	testing.expect(t, ok2 && !bad2 && r2.had_quoted)
	testing.expect(t, cells[1].quoted && cells[1].lo == cells[1].hi)
	testing.expect(t, !cells[2].quoted && cells[2].lo == cells[2].hi)

	r3, ok3, bad3 := dsv.row_cursor_next(&cur, src, &pos, len(src), .Csv, ',', cells[:])
	testing.expect(t, ok3 && !bad3 && !r3.had_quoted)
	testing.expect_value(t, string(src[cells[1].lo:cells[1].hi]), "tail")
	testing.expect(t, !cells[2].quoted && cells[2].lo == cells[2].hi)

	_, ok4, bad4 := dsv.row_cursor_next(&cur, src, &pos, len(src), .Csv, ',', cells[:])
	testing.expect(t, !ok4 && !bad4)
	testing.expect(t, dsv.row_cursor_valid_utf8(&cur, src[:pos]))

	// TSV: escapes (\t \n \r \0 \\) and literal quotes.
	tsv_text := "a\\tb\tc\\nd\\re\\0f\\\\\t\"lit\"\nplain1\tplain2\tplain3"
	tsrc := transmute([]u8)tsv_text
	tcur := dsv.row_cursor_init()
	tpos := 0
	tr0, tok0, tbad0 := dsv.row_cursor_next(&tcur, tsrc, &tpos, len(tsrc), .Tsv, '\t', cells[:])
	testing.expect(t, tok0 && !tbad0 && !tr0.had_quoted)
	testing.expect(t, cells[0].has_esc && cells[1].has_esc && !cells[2].has_esc)
	ts0, td0 := dsv.cell_decode(tsrc, .Tsv, cells[0], dec_buf[:])
	testing.expect(t, td0 && ts0 == "a\tb")
	ts1, td1 := dsv.cell_decode(tsrc, .Tsv, cells[1], dec_buf[:])
	testing.expect(t, td1 && ts1 == "c\nd\re\x00f\\")
	ts2, td2 := dsv.cell_decode(tsrc, .Tsv, cells[2], dec_buf[:])
	testing.expect(t, td2 && ts2 == `"lit"`)

	_, tok1, tbad1 := dsv.row_cursor_next(&tcur, tsrc, &tpos, len(tsrc), .Tsv, '\t', cells[:])
	testing.expect(t, tok1 && !tbad1)
	testing.expect(t, dsv.row_cursor_valid_utf8(&tcur, tsrc[:tpos]))

	// Plain: custom delimiter, quotes and backslashes stay literal.
	plain_text := "a\"b;c\\d;e\n"
	psrc := transmute([]u8)plain_text
	pcur := dsv.row_cursor_init()
	ppos := 0
	_, pok, pbad := dsv.row_cursor_next(&pcur, psrc, &ppos, len(psrc), .Plain, ';', cells[:])
	testing.expect(t, pok && !pbad)
	testing.expect_value(t, string(psrc[cells[0].lo:cells[0].hi]), `a"b`)
	testing.expect_value(t, string(psrc[cells[1].lo:cells[1].hi]), `c\d`)
	testing.expect(t, dsv.row_cursor_valid_utf8(&pcur, psrc[:ppos]))
}

@(test)
row_cursor_plain_and_utf8_checks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Short tail (< 64B): zero-padding in SIMD block load must not mark plain rows as non-plain.
	cells: [2]dsv.Cell
	for tc in ([]struct {
		spec:  dsv.Spec,
		delim: u8,
		text:  string,
		plain: bool,
	}{
		{.Csv, ',', "abc,123\n", true},
		{.Csv, ',', "a\\b,123\n", false},
		{.Csv, ',', "a\tb,123\n", false},
		{.Csv, ',', "a\x7fb,123\n", false},
		{.Csv, ',', "\"abc\",123\n", false},
		{.Csv, '\t', "abc\t123\n", true},
		{.Tsv, '\t', "abc\t123\n", true},
		{.Tsv, '\t', "a\"b\t123\n", false},
		{.Tsv, '\t', "a\\tb\t123\n", false},
		{.Tsv, ';', "a\tb;123\n", false},
		{.Plain, ';', "abc;123\n", true},
		{.Plain, ';', "a\"b;123\n", false},
		{.Plain, ';', "a\\b;123\n", false},
	}) {
		src := transmute([]u8)tc.text
		cur := dsv.row_cursor_init()
		pos := 0
		row, ok, astray := dsv.row_cursor_next_plain(&cur, src, &pos, len(src), tc.spec, tc.delim, cells[:])
		testing.expectf(t, ok && !astray, "%v %q: expected valid row", tc.spec, tc.text)
		testing.expectf(t, row.plain == tc.plain, "%v %q: expected plain=%v, got %v", tc.spec, tc.text, tc.plain, row.plain)
		testing.expect(t, dsv.row_cursor_valid_utf8(&cur, src[:pos]))
	}

	// Valid and invalid UTF-8 (both unquoted and quoted).
	valid_u8 := "caf\xc3\xa9,\"\xf0\x9f\x98\x80\"\n"
	vcur := dsv.row_cursor_init()
	vpos := 0
	_, vok, vbad := dsv.row_cursor_next(&vcur, transmute([]u8)valid_u8, &vpos, len(valid_u8), .Csv, ',', cells[:])
	testing.expect(t, vok && !vbad && dsv.row_cursor_valid_utf8(&vcur, (transmute([]u8)valid_u8)[:vpos]))

	for bad_u8 in ([]string{"ok,x\xFFy\n", "ok,\"x\xFFy\"\n", "ok,\xC0\xAF\n"}) {
		bcur := dsv.row_cursor_init()
		bpos := 0
		bsrc := transmute([]u8)bad_u8
		_, bok, bbad := dsv.row_cursor_next(&bcur, bsrc, &bpos, len(bsrc), .Csv, ',', cells[:])
		testing.expect(t, bok && !bbad)
		testing.expectf(t, !dsv.row_cursor_valid_utf8(&bcur, bsrc[:bpos]), "%q: expected invalid UTF-8", bad_u8)
	}
}

@(test)
row_cursor_astray_on_faults :: proc(t: ^testing.T) {
	testkit.deadline(t)

	cells: [2]dsv.Cell
	for tc in ([]struct {
		spec:  dsv.Spec,
		delim: u8,
		text:  string,
	}{
		{.Csv, ',', "a,b,c\n"}, // too wide
		{.Csv, ',', "only_one\n"}, // too narrow
		{.Csv, ',', "a\"b,c\n"}, // bare quote
		{.Csv, ',', "\"a\"x,c\n"}, // char after closing quote
		{.Csv, ',', "\"unclosed,c\n"}, // unclosed quote
		{.Csv, ',', "a,b\r"}, // lone CR at EOF
		{.Csv, ',', "a\rb,c\n"}, // lone CR mid-cell
		{.Tsv, '\t', "a\\x\tb\n"}, // bad TSV escape
		{.Tsv, '\t', "a\tb\\"}, // trailing lone backslash
	}) {
		src := transmute([]u8)tc.text
		cur := dsv.row_cursor_init()
		pos := 0
		_, ok, astray := dsv.row_cursor_next(&cur, src, &pos, len(src), tc.spec, tc.delim, cells[:])
		testing.expectf(t, !ok && astray, "%v %q: expected astray", tc.spec, tc.text)
	}

	// Zero-width cells slice must report astray without panicking.
	zcur := dsv.row_cursor_init()
	zpos := 0
	_, zok, zbad := dsv.row_cursor_next(&zcur, transmute([]u8)string("a,b\n"), &zpos, 4, .Csv, ',', nil)
	testing.expect(t, !zok && zbad)
}

@(test)
plan_chunks_preserves_multiline_quoted_csv :: proc(t: ^testing.T) {
	testkit.deadline(t)

	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "id,note\n")
	header_end := u64(strings.builder_len(b))
	n_rows := 4000
	for i in 0 ..< n_rows {
		if i % 7 == 0 {
			strings.write_string(&b, "1,\"lineA\nlineB\n\"\"quoted\"\"\"\n")
		} else {
			strings.write_string(&b, "2,plain_value_payload_padding_0123456789\n")
		}
	}
	src := transmute([]u8)strings.to_string(b)

	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 4), nil)
	defer host.pool_destroy(&pool)

	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk
	nc := dsv.plan_chunks(src, header_end, .Csv, &pool.runner, chunks[:16])
	testing.expect(t, nc >= 2)

	// Every chunk boundary must align to a valid record boundary and sum to all `n_rows`.
	total := 0
	cells: [2]dsv.Cell
	for k in 0 ..< nc {
		c := chunks[k]
		if k == 0 {
			testing.expect_value(t, c.lo, header_end)
		} else {
			testing.expect_value(t, c.lo, chunks[k - 1].hi)
		}
		cur := dsv.row_cursor_init()
		pos := int(c.lo)
		for pos < int(c.hi) {
			_, ok, astray := dsv.row_cursor_next(&cur, src, &pos, int(c.hi), .Csv, ',', cells[:])
			testing.expectf(t, !astray, "chunk %d hit astray at %d", k, pos)
			if !ok {
				break
			}
			total += 1
		}
		testing.expect(t, dsv.row_cursor_valid_utf8(&cur, src[c.lo:pos]))
	}
	testing.expect_value(t, chunks[nc - 1].hi, u64(len(src)))
	testing.expect_value(t, total, n_rows)

	// Partial window ending inside an open quoted cell must stop before the open quote.
	partial_src := src[:len(src) - 10]
	for len(partial_src) > int(header_end) {
		// Truncate inside the last multi-line quoted cell (`"lineA\n` before its closing quote).
		if strings.has_suffix(string(partial_src), "\"lineA\n") {
			break
		}
		partial_src = partial_src[:len(partial_src) - 1]
	}
	pnc := dsv.plan_chunks(partial_src, header_end, .Csv, &pool.runner, chunks[:16], partial = true)
	testing.expect(t, pnc >= 1 && chunks[pnc - 1].hi < u64(len(partial_src)))
}

@(test)
records_scan_and_find_fast_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Covers whole-root, multi-name, duplicate paths, partial/all-missing names, infer, quoted/escaped cells,
	// mid-batch syntax fault, mid-batch invalid UTF-8, and wide (>128 col) headers.
	inputs := [?]struct {
		spec: dsv.Spec,
		opts: dsv.Options,
		text: string,
	}{
		{.Csv, {}, "id,name,qty,note\n1,a,10,\"x, \"\"y\"\"\"\n2,,20,\"\"\n3,c,30,plain\n"},
		{.Csv, {format = tape.Dsv_Options{infer = true}}, "id,ok,price,code\n1,true,12.5,US\n2,false,-7,\n3,\"true\",\"42\",EU\n"},
		{.Tsv, {}, "id\tname\tqty\n1\ta\\tb\t10\n2\tc\\nd\t20\n3\t\t30\n"},
		// Mid-batch syntax fault (narrow row, bare quote, bad TSV escape) followed by valid row.
		{.Csv, {}, "id,name,qty\n1,ok,10\n2,bad\"q,20\n3,after,30\n"},
		{.Csv, {}, "id,name,qty\n1,ok,10\n2,short\n3,after,30\n"},
		{.Tsv, {}, "id\tname\n1\tok\n2\tbad\\x\n3\tafter\n"},
		// Mid-batch invalid UTF-8: row 0 valid, row 1 faults, row 2 valid.
		{.Csv, {}, "id,name\n1,ok\n2,bad\xFFbyte\n3,after\n"},
		// Duplicate header key (both demanded and non-demanded).
		{.Csv, {dups = .First}, "a,b,a\n1,2,3\n4,5,6\n"},
		{.Csv, {dups = .Last}, "a,b,a\n1,2,3\n4,5,6\n"},
	}

	p_whole := [0]tape.Step{}
	p_id := [1]tape.Step{tape.Name("id")}
	p_qty := [1]tape.Step{tape.Name("qty")}
	p_name := [1]tape.Step{tape.Name("name")}
	p_miss := [1]tape.Step{tape.Name("absent")}
	p_a := [1]tape.Step{tape.Name("a")}
	p_b := [1]tape.Step{tape.Name("b")}

	demands_spec := [?][][]tape.Step{
		{p_whole[:]},
		{p_qty[:], p_id[:]},
		{p_id[:], p_id[:], p_miss[:]},
		{p_miss[:]},
		{p_name[:], p_miss[:]},
		{p_a[:], p_b[:]},
		{p_b[:]},
	}

	for tc in inputs {
		src := transmute([]u8)tc.text
		for paths in demands_spec {
			dem, derr := dsv.demand_of(paths, allocator = context.allocator)
			testing.expect_value(t, derr, nil)
			defer dsv.destroy(&dem)

			// Compare default `records_scan` (takes fast path) against `stop_early = true` / oracle row-by-row checks.
			// Use `budget.steps = max(u64) - 1` on oracle to force `build.records_scan` slow path for exact 1:1 comparison!
			r_fast := dsv.records_open(src, .Lines, tc.spec, tc.opts)
			defer tape.destroy_records(&r_fast)
			oracle_opts := tc.opts
			oracle_opts.budget.steps = 1 << 30
			r_slow := dsv.records_open(src, .Lines, tc.spec, oracle_opts)
			defer tape.destroy_records(&r_slow)

			out_f, out_s: [8]tape.Record
			doc_f, doc_s: [8]tape.Document
			for {
				nf := dsv.records_scan(&r_fast, &dem, out_f[:], doc_f[:])
				ns := dsv.records_scan(&r_slow, &dem, out_s[:], doc_s[:])
				testing.expect_value(t, nf, ns)
				for i in 0 ..< min(nf, ns) {
					testing.expect_value(t, out_f[i].lo, out_s[i].lo)
					testing.expect_value(t, out_f[i].hi, out_s[i].hi)
					testing.expect_value(t, out_f[i].err, out_s[i].err)
					if out_f[i].err == nil {
						testing.expect_value(t, len(doc_f[i].nodes), len(doc_s[i].nodes))
						testing.expect_value(t, doc_f[i].root_close, doc_s[i].root_close)
						for j in 0 ..< min(len(doc_f[i].nodes), len(doc_s[i].nodes)) {
							testing.expect_value(t, doc_f[i].nodes[j], doc_s[i].nodes[j])
						}
						rf := tape.Reader{doc = &doc_f[i]}
						rs := tape.Reader{doc = &doc_s[i]}
						for p in 0 ..< len(paths) {
							for k := 0; ; k += 1 {
								nf_a, pf_a, okf := tape.answer(rf, p, k)
								ns_a, ps_a, oks := tape.answer(rs, p, k)
								testing.expect_value(t, okf, oks)
								if !okf || !oks { break }
								testing.expect_value(t, nf_a, ns_a)
								testing.expect_value(t, pf_a, ps_a)
							}
						}
						// Verify missing-name query agrees (`.Missing` vs `.Not_Loaded`).
						for probe_name in ([]string{"id", "qty", "name", "absent", "other_unasked"}) {
							nf_m, pf_m := tape.member(rf, tape.ROOT, probe_name)
							ns_m, ps_m := tape.member(rs, tape.ROOT, probe_name)
							testing.expect_value(t, pf_m, ps_m)
							testing.expect_value(t, nf_m, ns_m)
						}
					}
				}
				if nf < len(out_f) || ns < len(out_s) {
					break
				}
			}
			testing.expect_value(t, r_fast.err, r_slow.err)
			testing.expect_value(t, r_fast.index, r_slow.index)
		}

		// Also verify `records_find` fast path against slow path oracle.
		for fp in ([][]tape.Step{p_id[:], p_qty[:], p_name[:], p_miss[:], p_a[:]}) {
			r_fast := dsv.records_open(src, .Lines, tc.spec, tc.opts)
			defer tape.destroy_records(&r_fast)
			oracle_opts := tc.opts
			oracle_opts.budget.steps = 1 << 30
			r_slow := dsv.records_open(src, .Lines, tc.spec, oracle_opts)
			defer tape.destroy_records(&r_slow)

			out_f, out_s: [8]tape.Record
			ans_f, ans_s: [8]tape.Span_Answer
			for {
				nf := dsv.records_find(&r_fast, fp, out_f[:], ans_f[:])
				ns := dsv.records_find(&r_slow, fp, out_s[:], ans_s[:])
				testing.expect_value(t, nf, ns)
				for i in 0 ..< min(nf, ns) {
					testing.expect_value(t, out_f[i], out_s[i])
					testing.expect_value(t, ans_f[i], ans_s[i])
				}
				if nf < len(out_f) || ns < len(out_s) {
					break
				}
			}
			testing.expect_value(t, r_fast.err, r_slow.err)
			testing.expect_value(t, r_fast.index, r_slow.index)
		}
	}

	// Verify `facts = true` whole-root demand falls back cleanly and preserves quoted-cell style facts.
	{
		fsrc := transmute([]u8)(string("a,b\n\"x\",y\n"))
		fdem, fderr := dsv.demand_of([][]tape.Step{p_whole[:]}, facts = true, allocator = context.allocator)
		testing.expect_value(t, fderr, nil)
		defer dsv.destroy(&fdem)
		rf := dsv.records_open(fsrc, .Lines, .Csv)
		defer tape.destroy_records(&rf)
		frecs: [2]tape.Record
		fdocs: [2]tape.Document
		fn := dsv.records_scan(&rf, &fdem, frecs[:], fdocs[:])
		testing.expect_value(t, fn, 1)
		testing.expect_value(t, frecs[0].err, nil)
		testing.expect(t, fdocs[0].partial != nil && fdocs[0].partial.facts)
	}

	// Wide (> 128 cols) header test exercising heap `cells` path in `records_scan_fast` / `records_find_fast`.
	wb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&wb)
	W :: 140
	for c in 0 ..< W {
		if c > 0 { strings.write_byte(&wb, ',') }
		strings.write_byte(&wb, 'c')
		strings.write_int(&wb, c)
	}
	strings.write_byte(&wb, '\n')
	for row in 0 ..< 5 {
		for c in 0 ..< W {
			if c > 0 { strings.write_byte(&wb, ',') }
			strings.write_int(&wb, row * 1000 + c)
		}
		strings.write_byte(&wb, '\n')
	}
	wsrc := transmute([]u8)strings.to_string(wb)
	p_c135 := [1]tape.Step{tape.Name("c135")}
	p_c0 := [1]tape.Step{tape.Name("c0")}
	wdem, wderr := dsv.demand_of([][]tape.Step{p_c135[:], p_c0[:]}, allocator = context.allocator)
	testing.expect_value(t, wderr, nil)
	defer dsv.destroy(&wdem)

	wr := dsv.records_open(wsrc, .Lines, .Csv)
	defer tape.destroy_records(&wr)
	wrecs: [8]tape.Record
	wdocs: [8]tape.Document
	wn := dsv.records_scan(&wr, &wdem, wrecs[:], wdocs[:])
	testing.expect_value(t, wn, 5)
	for i in 0 ..< wn {
		testing.expect_value(t, wrecs[i].err, nil)
		wr_i := tape.Reader{doc = &wdocs[i]}
		_, p0, ok0 := tape.answer(wr_i, 0, 0)
		_, p1, ok1 := tape.answer(wr_i, 1, 0)
		testing.expect(t, ok0 && p0 == .Found)
		testing.expect(t, ok1 && p1 == .Found)
		testing.expect_value(t, len(wdocs[i].nodes), 5)
	}
}
