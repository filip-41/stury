package dotenv_tests

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/dotenv"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

@(private = "file")
read_member :: proc(t: ^testing.T, doc: ^dotenv.Document, key: string, loc := #caller_location) -> string {
	r := dotenv.Reader{doc = doc}
	node, pres := dotenv.member(r, dotenv.ROOT, key)
	testing.expect_value(t, pres, dotenv.Presence.Found, loc = loc)
	if pres != .Found {
		return ""
	}
	room := dotenv.text_room(doc, doc.nodes[node])
	buf := make([]u8, max(room, 1), context.temp_allocator)
	s, ok := dotenv.node_text(doc, node, buf)
	testing.expect(t, ok, loc = loc)
	return s
}

@(test)
test_validate_zero_allocations :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sample := "\xef\xbb\xbf# top comment\r\n" +
		"export APP_NAME=\"stury\\napp\\u0021\"\r\n" +
		"PORT=8080 # inline comment\n" +
		"COLOR=#ff0000\n" +
		"SINGLE='hello\\nworld'\n" +
		"BACKTICK=`both \"double\" and 'single'`\n" +
		"EMPTY=\n" +
		"EMPTY_CMT= # only comment\n" +
		"export=1\n" +
		"exported=2\n" +
		"app.dotted-key=ok\n" +
		"# trailing foot\n"

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	ta := mem.tracking_allocator(&track)

	err := dotenv.validate(transmute([]u8)sample, .Dotenv, {}, ta)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, track.total_allocation_count, 0)
	testing.expect_value(t, len(track.allocation_map), 0)

	// Also verify zero allocations on invalid input and budgeted validation.
	bad_src := transmute([]u8)string("OK=1\nNOT_A_PAIR\n")
	err2 := dotenv.validate(bad_src, .Dotenv, {}, ta)
	_, is_fault := err2.(dotenv.Fault)
	testing.expect(t, is_fault)
	testing.expect_value(t, track.total_allocation_count, 0)

	err3 := dotenv.validate(transmute([]u8)sample, .Dotenv, {budget = {nodes = 50, steps = 50}}, ta)
	testing.expect_value(t, err3, nil)
	testing.expect_value(t, track.total_allocation_count, 0)
}

@(test)
test_build_grammar_quotes_escapes_comments_bom_crlf :: proc(t: ^testing.T) {
	testkit.deadline(t)

	input := "\xef\xbb\xbf# Header line 1\r\n" +
		"# Header line 2\n" +
		"export DB_HOST = localhost # db host\r\n" +
		"export\tPORT=5432\n" +
		"export=literal_export_key\n" +
		"exported=literal_exported_key\n" +
		"_PRIVATE=secret\n" +
		"app.service-name=billing\n" +
		"EMPTY=\n" +
		"EMPTY_WITH_COMMENT=   # trailing note\n" +
		"COLOR=#ff0000\n" +
		"COLOR_CMT=#00ff00 # green\n" +
		"DOUBLE=\"line1\\nline2\\r\\t\\\\\\\"\\$\\0\\b\\f\\v\\u0041\\uD83D\\uDE00\" # dq\n" +
		"DOUBLE_ML=\"hello\nworld\"\n" +
		"SINGLE='literal \\n \\t $VAR\nsecond line' # sq\n" +
		"BACKTICK=`say \"hi\" and 'bye'\nnext` # bt\n" +
		"BOOL_STR=true\n" +
		"NUM_STR=8080\n" +
		"# Footer comment\n"

	doc, err := dotenv.build(transmute([]u8)input)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)

	testing.expect_value(t, read_member(t, &doc, "DB_HOST"), "localhost")
	testing.expect_value(t, read_member(t, &doc, "PORT"), "5432")
	testing.expect_value(t, read_member(t, &doc, "export"), "literal_export_key")
	testing.expect_value(t, read_member(t, &doc, "exported"), "literal_exported_key")
	testing.expect_value(t, read_member(t, &doc, "_PRIVATE"), "secret")
	testing.expect_value(t, read_member(t, &doc, "app.service-name"), "billing")
	testing.expect_value(t, read_member(t, &doc, "EMPTY"), "")
	testing.expect_value(t, read_member(t, &doc, "EMPTY_WITH_COMMENT"), "")
	testing.expect_value(t, read_member(t, &doc, "COLOR"), "#ff0000")
	testing.expect_value(t, read_member(t, &doc, "COLOR_CMT"), "#00ff00")
	testing.expect_value(t, read_member(t, &doc, "DOUBLE"), "line1\nline2\r\t\\\"$\x00\b\f\vA\U0001F600")
	testing.expect_value(t, read_member(t, &doc, "DOUBLE_ML"), "hello\nworld")
	testing.expect_value(t, read_member(t, &doc, "SINGLE"), "literal \\n \\t $VAR\nsecond line")
	testing.expect_value(t, read_member(t, &doc, "BACKTICK"), "say \"hi\" and 'bye'\nnext")
	testing.expect_value(t, read_member(t, &doc, "BOOL_STR"), "true")
	testing.expect_value(t, read_member(t, &doc, "NUM_STR"), "8080")

	// Verify all values are `.String` and styles are preserved.
	r := dotenv.Reader{doc = &doc}
	n_num, _ := dotenv.member(r, dotenv.ROOT, "NUM_STR")
	testing.expect_value(t, doc.nodes[n_num].kind, dotenv.Kind.String)
	testing.expect_value(t, dotenv.style(&doc, n_num), dotenv.Style.Plain)

	n_dbl, _ := dotenv.member(r, dotenv.ROOT, "DOUBLE")
	testing.expect_value(t, dotenv.style(&doc, n_dbl), dotenv.Style.Double)
	n_sgl, _ := dotenv.member(r, dotenv.ROOT, "SINGLE")
	testing.expect_value(t, dotenv.style(&doc, n_sgl), dotenv.Style.Single)
	n_bt, _ := dotenv.member(r, dotenv.ROOT, "BACKTICK")
	testing.expect_value(t, dotenv.style(&doc, n_bt), dotenv.Style.Literal)

	// Verify comments (.Comment, .Comment_Inline, .Comment_Foot) were captured.
	testing.expect(t, .Comment in doc.present)
	testing.expect(t, .Comment_Inline in doc.present)
	testing.expect(t, .Comment_Foot in doc.present)
}

@(test)
test_faults_and_error_offsets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Fault_Case :: struct {
		src:  string,
		kind: dotenv.Fault_Kind,
		at:   u64,
	}
	cases := [?]Fault_Case{
		{"1BAD=val\n", .Bad_Char, 0},
		{"=no_key\n", .Bad_Char, 0},
		{"export \n", .Bad_Char, 7},
		{"NO_EQUALS\n", .Bad_Char, 9},
		{"BAD$KEY=1\n", .Bad_Char, 3},
		{"KEY=\"unclosed", .Truncated, 13},
		{"KEY='unclosed", .Truncated, 13},
		{"KEY=`unclosed", .Truncated, 13},
		{"KEY=\"bad\\u123G\"", .Bad_Escape, 8},
		{"KEY=\"ok\" garbage\n", .Bad_Char, 9},
		{"KEY='ok' garbage\n", .Bad_Char, 9},
		{"KEY=`ok` garbage\n", .Bad_Char, 9},
	}

	for c in cases {
		err := dotenv.validate(transmute([]u8)c.src)
		f, ok := err.(dotenv.Fault)
		testing.expectf(t, ok, "expected Fault for %q, got %v", c.src, err)
		if ok {
			testing.expectf(t, f.kind == c.kind, "case %q: kind=%v want %v", c.src, f.kind, c.kind)
			testing.expectf(t, f.at == c.at, "case %q: at=%d want %d", c.src, f.at, c.at)
			msg_buf: [128]u8
			msg := dotenv.error_message(msg_buf[:], err, transmute([]u8)c.src)
			testing.expect(t, len(msg) > 0)
		}
	}
}

@(test)
test_duplicate_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("A=first\nB=only\nA=second\nA=third\n")

	// `.Default` (`.Last`) keeps the last value.
	doc_last, err_last := dotenv.build(src)
	testing.expect_value(t, err_last, nil)
	defer dotenv.destroy(&doc_last)
	testing.expect_value(t, read_member(t, &doc_last, "A"), "third")
	n_last, _, _ := dotenv.length(dotenv.Reader{doc = &doc_last}, dotenv.ROOT, context.allocator)
	testing.expect_value(t, n_last, 2)

	// `.First` keeps the first value.
	doc_first, err_first := dotenv.build(src, .Dotenv, {dups = .First})
	testing.expect_value(t, err_first, nil)
	defer dotenv.destroy(&doc_first)
	testing.expect_value(t, read_member(t, &doc_first, "A"), "first")
	n_first, _, _ := dotenv.length(dotenv.Reader{doc = &doc_first}, dotenv.ROOT, context.allocator)
	testing.expect_value(t, n_first, 2)

	// `.All` keeps all 4 entries (1 root + 4*2 = 9 nodes); `children(..., .Group)` visits every raw member.
	doc_all, err_all := dotenv.build(src, .Dotenv, {dups = .All})
	testing.expect_value(t, err_all, nil)
	defer dotenv.destroy(&doc_all)
	testing.expect_value(t, len(doc_all.nodes), 9)
	r_all := dotenv.Reader{doc = &doc_all}
	ch_all, _, cerr_all := dotenv.children(r_all, dotenv.ROOT, context.allocator, .Group)
	testing.expect_value(t, cerr_all, nil)
	defer tape.destroy_children(&ch_all)
	n_all := 0
	for {
		_, _, p := dotenv.next_child(r_all, &ch_all, .Group)
		if p != .Found {
			break
		}
		n_all += 1
	}
	testing.expect_value(t, n_all, 4)

	// `.Refuse` rejects duplicate keys with `.Duplicate_Key`.
	_, err_ref := dotenv.build(src, .Dotenv, {dups = .Refuse})
	f, is_fault := err_ref.(dotenv.Fault)
	testing.expect(t, is_fault)
	if is_fault {
		testing.expect_value(t, f.kind, dotenv.Fault_Kind.Duplicate_Key)
	}
}

@(test)
test_find_and_stop_early :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Default `.Last`: finds last occurrence of duplicate key.
	src := transmute([]u8)string("K=one\nOTHER=two\nK=three\n")
	ans, err := dotenv.find(src, {dotenv.Name("K")})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, ans.outcome, dotenv.Presence.Found)
	testing.expect_value(t, string(src[ans.lo:ans.hi]), "three")

	// `stop_early = true` + `dups = .First`: stops immediately on match without parsing trailing broken syntax!
	broken_tail := transmute([]u8)string("TARGET=found_early\n!!!INVALID LINE THAT MUST NOT BE PARSED\n")
	ans_early, err_early := dotenv.find(broken_tail, {dotenv.Name("TARGET")}, .Dotenv, {stop_early = true}, {dups = .First})
	testing.expect_value(t, err_early, nil)
	testing.expect_value(t, ans_early.outcome, dotenv.Presence.Found)
	testing.expect_value(t, string(broken_tail[ans_early.lo:ans_early.hi]), "found_early")

	// Without `stop_early`, the broken tail MUST still be caught as a fault.
	_, err_full := dotenv.find(broken_tail, {dotenv.Name("TARGET")}, .Dotenv, {stop_early = false}, {dups = .First})
	_, is_fault := err_full.(dotenv.Fault)
	testing.expect(t, is_fault)
}

@(test)
test_scan_subset_and_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("# keep comment\nA=1 # inline a\nB=2\nC=\"3\\n4\"\n")

	d, derr := dotenv.demand_of({{dotenv.Name("A")}, {dotenv.Name("C")}}, facts = true)
	testing.expect_value(t, derr, nil)
	defer dotenv.destroy(&d)

	doc, err := dotenv.scan(src, &d)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)

	testing.expect_value(t, read_member(t, &doc, "A"), "1")
	testing.expect_value(t, read_member(t, &doc, "C"), "3\n4")
	_, b_pres := dotenv.member(dotenv.Reader{doc = &doc}, dotenv.ROOT, "B")
	testing.expect_value(t, b_pres, dotenv.Presence.Not_Loaded)
	testing.expect(t, .Comment in doc.present)
	testing.expect(t, .Comment_Inline in doc.present)

	// Empty demand keeps whole root object (exercises `.Keep` hook path).
	d_root, drerr := dotenv.demand_of({{}}, facts = true)
	testing.expect_value(t, drerr, nil)
	defer dotenv.destroy(&d_root)
	doc_root, rerr := dotenv.scan(src, &d_root)
	testing.expect_value(t, rerr, nil)
	defer dotenv.destroy(&doc_root)
	testing.expect_value(t, read_member(t, &doc_root, "A"), "1")
	testing.expect_value(t, read_member(t, &doc_root, "B"), "2")
	testing.expect_value(t, read_member(t, &doc_root, "C"), "3\n4")
}

@(test)
test_records_concatenated_and_members :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("# comment\nA=alpha\nexport B=\"beta\"\nC='gamma'\n")

	// `.Concatenated`: 1 whole-document record.
	rc := dotenv.records_open(src, .Concatenated)
	defer tape.destroy_records(&rc)
	recs: [4]dotenv.Record
	ans: [4]dotenv.Span_Answer
	nc := dotenv.records_find(&rc, {dotenv.Name("B")}, recs[:], ans[:])
	testing.expect_value(t, nc, 1)
	testing.expect_value(t, rc.err, nil)
	testing.expect_value(t, ans[0].outcome, dotenv.Presence.Found)
	testing.expect_value(t, string(src[ans[0].lo:ans[0].hi]), `"beta"`)

	// `.Members`: 3 scalar member records with keys `A`, `B`, `C`.
	rm := dotenv.records_open(src, .Members)
	defer tape.destroy_records(&rm)
	mrecs: [8]dotenv.Record
	docs: [8]dotenv.Document
	nm := dotenv.records_scan(&rm, &tape.Demand{}, mrecs[:], docs[:])
	testing.expect_value(t, nm, 3)
	testing.expect_value(t, rm.err, nil)
	testing.expect_value(t, string(src[mrecs[0].key.lo:][:mrecs[0].key.n]), "A")
	testing.expect_value(t, string(src[mrecs[1].key.lo:][:mrecs[1].key.n]), "B")
	testing.expect_value(t, string(src[mrecs[2].key.lo:][:mrecs[2].key.n]), "C")

	// `records_validate` under `.Members` catches zero errors on valid input.
	rv := dotenv.records_open(src, .Members)
	defer tape.destroy_records(&rv)
	bad_out: [4]dotenv.Record
	nbad := dotenv.records_validate(&rv, bad_out[:])
	testing.expect_value(t, nbad, 0)
	testing.expect_value(t, rv.err, nil)

	// Refused framings (`.Lines`, `.Elements`).
	rl := dotenv.records_open(src, .Lines)
	defer tape.destroy_records(&rl)
	_, bad_lines := rl.err.(dotenv.Bad_Option)
	testing.expect(t, bad_lines)
}

@(test)
test_write_write_to_writer_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Round-trip comments, quoting styles, `sort_keys`, and `ascii`.
	src := transmute([]u8)string("# lead b\nB='café'\n# lead a\nA=hello # inline a\n# foot\n")
	doc, err := dotenv.build(src)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)

	out_sorted, dropped, werr := dotenv.write(&doc, .Dotenv, {sort_keys = true, ascii = true})
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, dotenv.Facts{})
	defer delete(out_sorted)

	got := string(out_sorted)
	testing.expect(t, strings.contains(got, "# lead a\nA=hello # inline a\n"))
	testing.expect(t, strings.contains(got, "# lead b\nB=\"caf\\u00e9\"\n"))
	testing.expect(t, strings.contains(got, "# foot\n"))
	testing.expect(t, strings.index(got, "A=") < strings.index(got, "B="))

	// `write_to` matches `write` byte-for-byte.
	var_buf: bytes.Buffer
	bytes.buffer_init_allocator(&var_buf, 0, 128)
	defer bytes.buffer_destroy(&var_buf)
	_, to_err := dotenv.write_to(bytes.buffer_to_stream(&var_buf), &doc, .Dotenv, {sort_keys = true, ascii = true})
	testing.expect_value(t, to_err, nil)
	testing.expect_value(t, bytes.buffer_to_string(&var_buf), got)

	// JSON -> dotenv conversion (scalars: string, number, bool, null).
	jdoc, jerr := json.build(transmute([]u8)string(`{"HOST":"localhost","PORT":8080,"DEBUG":true,"EMPTY":null,"MSG":"hi # there"}`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)

	env_bytes, _, cwerr := dotenv.write(&jdoc)
	testing.expect_value(t, cwerr, nil)
	defer delete(env_bytes)
	testing.expect_value(t, string(env_bytes), "HOST=localhost\nPORT=8080\nDEBUG=true\nEMPTY=\nMSG=\"hi # there\"\n")

	// Streaming `Writer` token API.
	w: dotenv.Writer
	testing.expect_value(t, dotenv.writer_start(&w), nil)
	testing.expect_value(t, dotenv.token(&w, .Object), nil)
	testing.expect_value(t, dotenv.token(&w, .Key, "FOO"), nil)
	testing.expect_value(t, dotenv.token(&w, .String, "bar"), nil)
	testing.expect_value(t, dotenv.token(&w, .Key, "N"), nil)
	testing.expect_value(t, dotenv.token(&w, .Number, "42"), nil)
	testing.expect_value(t, dotenv.token(&w, .Close), nil)
	wbytes, wend_err := dotenv.writer_end(&w)
	testing.expect_value(t, wend_err, nil)
	defer delete(wbytes)
	testing.expect_value(t, string(wbytes), "FOO=bar\nN=42\n")

	// Refusals: non-object root, nested array/object, invalid key.
	bad_cases := [?]string{
		`[1, 2]`,
		`{"NESTED": {"a": 1}}`,
		`{"ARR": [1]}`,
		`{"1BAD": "x"}`,
	}
	for bc in bad_cases {
		bd, berr := json.build(transmute([]u8)bc, .Json, {dups = .All})
		testing.expect_value(t, berr, nil)
		_, _, rerr := dotenv.write(&bd)
		json.destroy(&bd)
		ref, is_ref := rerr.(dotenv.Refused)
		testing.expectf(t, is_ref && ref.why == .No_Spelling, "case %s: got %v", bc, rerr)
	}
}

@(test)
test_edit_commit_and_commit_document :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string(
		"# App config\n" +
		"export APP_ENV=development # local\n" +
		"\n" +
		"SECRET='old_secret'\n" +
		"DROP_ME=bye\n" +
		"OLD_NAME=keep_val\n",
	)
	doc, berr := dotenv.build(src)
	testing.expect_value(t, berr, nil)
	defer dotenv.destroy(&doc)

	ov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
	defer dotenv.edit_destroy(&ov)

	// In-place replace preserving `export ` + inline comment, single-quote preservation, delete, rename, EOF insert.
	_, e1 := edit.set_path(&ov, {dotenv.Name("APP_ENV")}, edit.val_string("production"))
	testing.expect_value(t, e1, nil)
	_, e2 := edit.set_path(&ov, {dotenv.Name("SECRET")}, edit.val_string("new_secret"))
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, edit.del_path(&ov, {dotenv.Name("DROP_ME")}), nil)
	testing.expect_value(t, edit.rename_member(&ov, ov.root, "OLD_NAME", "NEW_NAME"), nil)
	_, e5 := edit.set_path(&ov, {dotenv.Name("ADDED")}, edit.val_string("hello world"))
	testing.expect_value(t, e5, nil)

	new_doc, res, cerr := dotenv.commit_document(&ov)
	testing.expect_value(t, cerr, nil)
	defer dotenv.destroy(&new_doc)
	defer edit.destroy_commit_result(&res)

	got := string(res.bytes)
	testing.expect(t, strings.contains(got, "# App config\n"))
	testing.expect(t, strings.contains(got, "export APP_ENV=production # local\n\n"))
	testing.expect(t, strings.contains(got, "SECRET='new_secret'\n"))
	testing.expect(t, !strings.contains(got, "DROP_ME"))
	testing.expect(t, strings.contains(got, "NEW_NAME=keep_val\n"))
	testing.expect(t, strings.contains(got, "ADDED=hello world\n"))

	// `commit_document` returns a valid document reflecting every edit.
	testing.expect_value(t, read_member(t, &new_doc, "APP_ENV"), "production")
	testing.expect_value(t, read_member(t, &new_doc, "SECRET"), "new_secret")
	testing.expect_value(t, read_member(t, &new_doc, "NEW_NAME"), "keep_val")
	testing.expect_value(t, read_member(t, &new_doc, "ADDED"), "hello world")

	// Reflow mode produces clean rewritten dotenv.
	res_reflow, rerr := dotenv.commit(&ov, .Dotenv, {reflow = true})
	testing.expect_value(t, rerr, nil)
	defer edit.destroy_commit_result(&res_reflow)
	testing.expect_value(t, dotenv.validate(res_reflow.bytes), nil)
}

@(test)
test_unmarshal_marshal_and_plan :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Env_Cfg :: struct {
		host: string `dotenv:"DB_HOST"`,
		port: string `dotenv:"DB_PORT"`,
		mode: string `dotenv:"APP_MODE"`,
	}

	plan, perr := dotenv.plan_make(Env_Cfg)
	testing.expect_value(t, perr, nil)
	defer dotenv.plan_destroy(&plan)

	src := transmute([]u8)string("export DB_HOST=127.0.0.1\nDB_PORT=5432\nAPP_MODE=\"prod\\nmode\"\nIGNORED=abc\n")
	cfg: Env_Cfg
	uerr := dotenv.unmarshal(src, &cfg, .Dotenv, {plan = &plan})
	testing.expect_value(t, uerr, nil)
	defer {
		delete(cfg.host)
		delete(cfg.port)
		delete(cfg.mode)
	}
	testing.expect_value(t, cfg.host, "127.0.0.1")
	testing.expect_value(t, cfg.port, "5432")
	testing.expect_value(t, cfg.mode, "prod\nmode")

	// Duplicate refusal during `unmarshal`.
	dup_src := transmute([]u8)string("DB_HOST=a\nDB_HOST=b\n")
	cfg2: Env_Cfg
	duperr := dotenv.unmarshal(dup_src, &cfg2, .Dotenv, {borrow_strings = true}, {dups = .Refuse})
	df, is_df := duperr.(dotenv.Fault)
	testing.expect(t, is_df && df.kind == .Duplicate_Key)

	// Marshal + marshal_to round-trip.
	out, merr := dotenv.marshal(&cfg, .Dotenv, {}, &plan)
	testing.expect_value(t, merr, nil)
	defer delete(out)
	testing.expect_value(t, string(out), "DB_HOST=127.0.0.1\nDB_PORT=5432\nAPP_MODE=\"prod\\nmode\"\n")

	var_buf: bytes.Buffer
	bytes.buffer_init_allocator(&var_buf, 0, 128)
	defer bytes.buffer_destroy(&var_buf)
	testing.expect_value(t, dotenv.marshal_to(bytes.buffer_to_stream(&var_buf), &cfg, .Dotenv, {}, &plan), nil)
	testing.expect_value(t, bytes.buffer_to_string(&var_buf), string(out))
}

@(test)
test_schema_check_and_model :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a JSON Schema requiring `HOST` (minLength 1) and forbidding additionalProperties.
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	str_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {min_length = 1}, array = -1, object = -1})
	false_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1})

	members := make([]rules.Member, 1)
	members[0] = {name = "HOST", node = str_n, required = true}
	append(&d.objects, rules.Object{members = members, additional = false_n, keys = rules.NONE})

	root := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	d.root = root

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	ok_res := dotenv.check(transmute([]u8)string("HOST=example.com\n"), &plan)
	defer check.result_destroy(&ok_res)
	testing.expect(t, ok_res.valid)

	empty_res := dotenv.check(transmute([]u8)string("HOST=\n"), &plan)
	defer check.result_destroy(&empty_res)
	testing.expect(t, !empty_res.valid)

	extra_res := dotenv.check(transmute([]u8)string("HOST=ok\nEXTRA=1\n"), &plan)
	defer check.result_destroy(&extra_res)
	testing.expect(t, !extra_res.valid)

	dup_res := dotenv.check(transmute([]u8)string("HOST=a\nHOST=b\n"), &plan, .Dotenv, {dups = .Refuse})
	defer check.result_destroy(&dup_res)
	testing.expect(t, !dup_res.valid)

	// Model `load` / `dump` / `dump_to`.
	App_Model :: struct {
		host: string `stury:"HOST"`,
	}
	m, merr := model.compile(nil, App_Model)
	testing.expect_value(t, merr, nil)
	defer model.destroy(&m)

	loaded: App_Model
	lerr := dotenv.load(&m, transmute([]u8)string("HOST=db.local\n"), &loaded)
	testing.expect_value(t, lerr, nil)
	defer delete(loaded.host)
	testing.expect_value(t, loaded.host, "db.local")

	dumped, derr := dotenv.dump(&m, &loaded)
	testing.expect_value(t, derr, nil)
	defer delete(dumped)
	testing.expect_value(t, string(dumped), "HOST=db.local\n")

	var_buf: bytes.Buffer
	bytes.buffer_init_allocator(&var_buf, 0, 64)
	defer bytes.buffer_destroy(&var_buf)
	testing.expect_value(t, dotenv.dump_to(bytes.buffer_to_stream(&var_buf), &m, &loaded), nil)
	testing.expect_value(t, bytes.buffer_to_string(&var_buf), "HOST=db.local\n")
}

@(test)
test_budgets_and_invalid_utf8 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string("A=1\nB=2\nC=3\nD=4\nE=5\n")

	// `budget.nodes` enforced by `validate` and `build`.
	err_nodes := dotenv.validate(src, .Dotenv, {budget = {nodes = 4}})
	en, ok_n := err_nodes.(dotenv.Exceeded)
	testing.expect(t, ok_n && en.kind == .Nodes)

	_, err_bnodes := dotenv.build(src, .Dotenv, {budget = {nodes = 4}})
	ebn, ok_bn := err_bnodes.(dotenv.Exceeded)
	testing.expect(t, ok_bn && ebn.kind == .Nodes)

	// `budget.steps` enforced by `validate` and `build`.
	err_steps := dotenv.validate(src, .Dotenv, {budget = {steps = 3}})
	es, ok_s := err_steps.(dotenv.Exceeded)
	testing.expect(t, ok_s && es.kind == .Steps)

	// `budget.memory` enforced by `build`.
	_, err_mem := dotenv.build(src, .Dotenv, {budget = {memory = 16}})
	em, ok_m := err_mem.(dotenv.Exceeded)
	testing.expect(t, ok_m && em.kind == .Memory)

	// Invalid UTF-8: refused strictly, replaced with U+FFFD under `.Invalid_Utf8`.
	bad_utf8 := []u8{
		'#', ' ', 0xFF, '\n',
		'B', 'A', 'R', 'E', '=', 'a', 0xFF, 'b', '\n',
		'S', 'Q', '=', '\'', 'x', 0xFE, 'y', '\'', '\n',
		'B', 'T', '=', '`', 'p', 0x80, 'q', '`', '\n',
		'D', 'Q', '=', '"', 'm', '\\', 'n', 0xFF, 'z', '"', '\n',
	}
	err_strict := dotenv.validate(bad_utf8)
	fs, is_fs := err_strict.(dotenv.Fault)
	testing.expect(t, is_fs && fs.kind == .Bad_Char)

	doc_lax, err_lax := dotenv.build(bad_utf8, .Dotenv, {tolerate = {.Invalid_Utf8}})
	testing.expect_value(t, err_lax, nil)
	defer dotenv.destroy(&doc_lax)
	testing.expect(t, .Tolerated in doc_lax.flags)
	testing.expect_value(t, read_member(t, &doc_lax, "BARE"), "a\uFFFDb")
	testing.expect_value(t, read_member(t, &doc_lax, "SQ"), "x\uFFFDy")
	testing.expect_value(t, read_member(t, &doc_lax, "BT"), "p\uFFFDq")
	testing.expect_value(t, read_member(t, &doc_lax, "DQ"), "m\n\uFFFDz")
}

@(test)
test_wide_5000_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	N :: 5000
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for i in 0 ..< N {
		fmt.sbprintf(&b, "KEY_%04d=value_%d\n", i, i)
	}
	raw := transmute([]u8)strings.to_string(b)

	// Zero-alloc validate on 5,000 keys.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	testing.expect_value(t, dotenv.validate(raw, .Dotenv, {}, mem.tracking_allocator(&track)), nil)
	testing.expect_value(t, track.total_allocation_count, 0)

	// Build & verify count + first/middle/last lookups.
	doc, err := dotenv.build(raw)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)

	cnt, _, lerr := dotenv.length(dotenv.Reader{doc = &doc}, dotenv.ROOT, context.allocator)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, cnt, N)
	testing.expect_value(t, read_member(t, &doc, "KEY_0000"), "value_0")
	testing.expect_value(t, read_member(t, &doc, "KEY_2500"), "value_2500")
	testing.expect_value(t, read_member(t, &doc, "KEY_4999"), "value_4999")

	// Find early key with `stop_early`.
	ans, ferr := dotenv.find(raw, {dotenv.Name("KEY_0010")}, .Dotenv, {stop_early = true}, {dups = .First})
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, ans.outcome, dotenv.Presence.Found)
	testing.expect_value(t, string(raw[ans.lo:ans.hi]), "value_10")

	// Write back all 5,000 keys and verify byte-exact equality.
	written, _, werr := dotenv.write(&doc)
	testing.expect_value(t, werr, nil)
	defer delete(written)
	testing.expect_value(t, string(written), string(raw))

	// In-place edit of 1 key out of 5,000.
	ov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
	defer dotenv.edit_destroy(&ov)
	_, serr := edit.set_path(&ov, {dotenv.Name("KEY_4999")}, edit.val_string("updated_last"))
	testing.expect_value(t, serr, nil)
	res, cerr := dotenv.commit(&ov)
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&res)
	testing.expect(t, strings.has_suffix(string(res.bytes), "KEY_4999=updated_last\n"))
}

@(test)
test_edge_cases_reads_and_edit_details :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Empty, whitespace-only, comments-only, and bare `\r` line endings.
	empty_inputs := [?]string{
		"",
		"   \t  \n\r\n",
		"# only a comment\n# second\n",
		"\xef\xbb\xbf",
		"A=1\rB=2\r",
	}
	for s in empty_inputs {
		doc, err := dotenv.build(transmute([]u8)s)
		testing.expectf(t, err == nil, "input %q failed: %v", s, err)
		if err == nil {
			testing.expect_value(t, doc.nodes[dotenv.ROOT].kind, dotenv.Kind.Object)
			dotenv.destroy(&doc)
		}
	}

	// Runtime `reads(.Dotenv)` dispatch table.
	f := dotenv.as(.Dotenv)
	rds := dotenv.reads(.Dotenv)
	testing.expect(t, f != nil && rds != nil)
	sample := transmute([]u8)string("A=1\nB=2\n")
	testing.expect_value(t, rds.validate(f, sample, {}, context.allocator), nil)
	rdoc, rerr := rds.build(f, sample, {}, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer dotenv.destroy(&rdoc)
	testing.expect_value(t, read_member(t, &rdoc, "B"), "2")

	// `find` with empty path selects root object (exercises `.Skip` on root).
	root_ans, rf_err := dotenv.find(sample, {})
	testing.expect_value(t, rf_err, nil)
	testing.expect_value(t, root_ans.outcome, dotenv.Presence.Found)
	testing.expect_value(t, root_ans.kind, dotenv.Kind.Object)

	// Editing an empty value followed by an inline comment keeps the space before `#`.
	inline_src := transmute([]u8)string("KEY= # keep me\n")
	idoc, ierr := dotenv.build(inline_src)
	testing.expect_value(t, ierr, nil)
	defer dotenv.destroy(&idoc)
	iov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&iov, &idoc), nil)
	defer dotenv.edit_destroy(&iov)
	_, e_set := edit.set_path(&iov, {dotenv.Name("KEY")}, edit.val_string("filled"))
	testing.expect_value(t, e_set, nil)
	ires, icerr := dotenv.commit(&iov)
	testing.expect_value(t, icerr, nil)
	defer edit.destroy_commit_result(&ires)
	testing.expect_value(t, string(ires.bytes), "KEY=filled # keep me\n")

	// Refusal of invalid key rename and nested array value in edit.
	iov2: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&iov2, &idoc), nil)
	defer dotenv.edit_destroy(&iov2)
	_, e_arr := edit.set_path(&iov2, {dotenv.Name("KEY")}, edit.val_array())
	testing.expect_value(t, e_arr, nil)
	_, arr_cerr := dotenv.commit(&iov2)
	testing.expect(t, arr_cerr != nil)

	// Sub-object write (`opts.node != ROOT`) from a nested JSON document.
	jdoc, jerr := json.build(transmute([]u8)string(`{"env":{"FOO":"bar","NUM":7}}`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)
	env_node, epres := json.member(json.Reader{doc = &jdoc}, json.ROOT, "env")
	testing.expect_value(t, epres, json.Presence.Found)
	sub_bytes, _, swerr := dotenv.write(&jdoc, .Dotenv, {node = env_node})
	testing.expect_value(t, swerr, nil)
	defer delete(sub_bytes)
	testing.expect_value(t, string(sub_bytes), "FOO=bar\nNUM=7\n")

	// `.Members` with non-empty path: scalar target returns `Bad_Option{"framing"}`, missing path yields 0 records.
	rp1 := dotenv.records_open(sample, .Members, .Dotenv, {}, {dotenv.Name("A")})
	defer tape.destroy_records(&rp1)
	out_rec: [2]dotenv.Record
	_ = dotenv.records_validate(&rp1, out_rec[:])
	_, is_bo := rp1.err.(dotenv.Bad_Option)
	testing.expect(t, is_bo)

	rp2 := dotenv.records_open(sample, .Members, .Dotenv, {}, {dotenv.Name("NOPE")})
	defer tape.destroy_records(&rp2)
	testing.expect_value(t, dotenv.records_validate(&rp2, out_rec[:]), 0)
	testing.expect_value(t, rp2.err, nil)
}

@(test)
test_export_as_key_and_hash_del_quoting :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `export = 1` and `export\t= 2` must parse as key `"export"`, while `export FOO=bar` strips `export `.
	src := transmute([]u8)string("export = 1\nexport FOO = bar\n")
	doc, err := dotenv.build(src)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)
	testing.expect_value(t, read_member(t, &doc, "export"), "1")
	testing.expect_value(t, read_member(t, &doc, "FOO"), "bar")

	src_tab := transmute([]u8)string("export\t= 2\n")
	doc_tab, err_tab := dotenv.build(src_tab)
	testing.expect_value(t, err_tab, nil)
	defer dotenv.destroy(&doc_tab)
	testing.expect_value(t, read_member(t, &doc_tab, "export"), "2")

	// Editing `KEY = old` to `"#ff0000"` must quote it so it does not turn into empty value + inline comment.
	edit_src := transmute([]u8)string("KEY = old\nSINGLE='keep'\n")
	edoc, eerr := dotenv.build(edit_src)
	testing.expect_value(t, eerr, nil)
	defer dotenv.destroy(&edoc)

	ov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov, &edoc), nil)
	defer dotenv.edit_destroy(&ov)
	_, s1 := edit.set_path(&ov, {dotenv.Name("KEY")}, edit.val_string("#ff0000"))
	testing.expect_value(t, s1, nil)
	_, s2 := edit.set_path(&ov, {dotenv.Name("SINGLE")}, edit.val_string("a\x7fb"))
	testing.expect_value(t, s2, nil)

	ndoc, res, cerr := dotenv.commit_document(&ov)
	testing.expect_value(t, cerr, nil)
	defer dotenv.destroy(&ndoc)
	defer edit.destroy_commit_result(&res)

	testing.expect_value(t, string(res.bytes), "KEY = \"#ff0000\"\nSINGLE=\"a\\u007fb\"\n")
	testing.expect_value(t, read_member(t, &ndoc, "KEY"), "#ff0000")
	testing.expect_value(t, read_member(t, &ndoc, "SINGLE"), "a\x7fb")

	// Cross-format JSON -> dotenv also quotes leading `#` and escapes `0x7F` (DEL).
	jdoc, jerr := json.build(transmute([]u8)string(`{"COLOR":"#ff0000","DEL":"x\u007fy"}`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)
	wbytes, _, werr := dotenv.write(&jdoc)
	testing.expect_value(t, werr, nil)
	defer delete(wbytes)
	testing.expect_value(t, string(wbytes), "COLOR=\"#ff0000\"\nDEL=\"x\\u007fy\"\n")
}

@(test)
test_edit_positional_insert_facts_and_raw_hardening :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Positional insert at index 0 preserves order via `commit_document`.
	src := transmute([]u8)string("A=1\nB=2\n")
	doc, err := dotenv.build(src)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)

	ov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
	defer dotenv.edit_destroy(&ov)

	rh, root_err := edit.ensure_root(&ov)
	testing.expect_value(t, root_err, nil)
	ins_h, ierr := edit.insert_member(&ov, rh, 0, "FIRST", edit.val_string("0"))
	testing.expect_value(t, ierr, nil)
	testing.expect_value(t, edit.set_fact(&ov, ins_h, .Comment, {"inserted lead"}), nil)
	testing.expect_value(t, edit.set_fact(&ov, ins_h, .Comment_Inline, {"inserted inline"}), nil)

	ndoc, res, cerr := dotenv.commit_document(&ov)
	testing.expect_value(t, cerr, nil)
	defer dotenv.destroy(&ndoc)
	defer edit.destroy_commit_result(&res)

	got := string(res.bytes)
	testing.expect_value(t, got, "# inserted lead\nFIRST=0 # inserted inline\nA=1\nB=2\n")
	testing.expect_value(t, read_member(t, &ndoc, "FIRST"), "0")
	testing.expect_value(t, read_member(t, &ndoc, "A"), "1")
	testing.expect_value(t, read_member(t, &ndoc, "B"), "2")
	testing.expect(t, .Comment in ndoc.present)
	testing.expect(t, .Comment_Inline in ndoc.present)

	// `set_raw` refuses comment, newline, leading `#`, and trailing-garbage injections.
	bad_raws := [?]string{
		"#injected",
		" #injected",
		"val # injected comment",
		"val\nEVIL=1",
		"val\n",
		"val   ",
		"\"ok\" # injected",
	}
	for br in bad_raws {
		ov_bad: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov_bad, &doc), nil)
		_, serr := edit.set_path(&ov_bad, {dotenv.Name("A")}, edit.val_raw(br))
		testing.expect_value(t, serr, nil)
		_, rerr := dotenv.commit(&ov_bad)
		dotenv.edit_destroy(&ov_bad)
		testing.expectf(t, rerr != nil, "expected raw value %q to be refused", br)
	}

	// Valid raw fragments succeed.
	ov_ok: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov_ok, &doc), nil)
	defer dotenv.edit_destroy(&ov_ok)
	_, sok := edit.set_path(&ov_ok, {dotenv.Name("A")}, edit.val_raw(`"quoted\nval"`))
	testing.expect_value(t, sok, nil)
	ok_doc, ok_res, ok_err := dotenv.commit_document(&ov_ok)
	testing.expect_value(t, ok_err, nil)
	defer dotenv.destroy(&ok_doc)
	defer edit.destroy_commit_result(&ok_res)
	testing.expect_value(t, read_member(t, &ok_doc, "A"), "quoted\nval")
}

@(test)
test_root_comment_inline_and_records_members_stop :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Root `.Comment_Inline` fact must be reported in `dropped` rather than silently lost.
	src := transmute([]u8)string("A=1\n")
	doc, err := dotenv.build(src)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)

	ov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
	defer dotenv.edit_destroy(&ov)
	rh, rerr := edit.ensure_root(&ov)
	testing.expect_value(t, rerr, nil)
	testing.expect_value(t, edit.set_fact(&ov, rh, .Comment_Inline, {"root inline"}), nil)

	mat, merr := edit.materialize_subtree(&ov, rh, dotenv.ROOT, {flags = {.Include_Root_Comments}}, context.allocator)
	testing.expect_value(t, merr, nil)
	defer dotenv.destroy(&mat)

	out, dropped, werr := dotenv.write(&mat)
	testing.expect_value(t, werr, nil)
	defer delete(out)
	testing.expect(t, .Comment_Inline in dropped)
	testing.expect_value(t, string(out), "A=1\n")

	// `records` `.Members` clean `.Stop` (e.g. `records_find` with empty path and `stop_early = true`).
	msrc := transmute([]u8)string("A=alpha\nB=\"beta\"\nC='gamma'\n")
	rm := dotenv.records_open(msrc, .Members)
	defer tape.destroy_records(&rm)
	recs: [4]dotenv.Record
	ans: [4]dotenv.Span_Answer
	nf := dotenv.records_find(&rm, {}, recs[:], ans[:], {stop_early = true})
	testing.expect_value(t, nf, 3)
	testing.expect_value(t, rm.err, nil)
	testing.expect_value(t, ans[0].outcome, dotenv.Presence.Found)
	testing.expect_value(t, ans[1].outcome, dotenv.Presence.Found)
	testing.expect_value(t, ans[2].outcome, dotenv.Presence.Found)
	testing.expect_value(t, string(msrc[ans[0].lo:ans[0].hi]), "alpha")
	testing.expect_value(t, string(msrc[ans[1].lo:ans[1].hi]), `"beta"`)
	testing.expect_value(t, string(msrc[ans[2].lo:ans[2].hi]), `'gamma'`)
}

@(test)
test_long_escaped_same_text_and_fast_write :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// >512 B escaped value comparison and hashing via `Format.same_text` / `Format.key_hash`.
	f := dotenv.as(.Dotenv)
	sb_raw := strings.builder_make()
	defer strings.builder_destroy(&sb_raw)
	sb_dec := strings.builder_make()
	defer strings.builder_destroy(&sb_dec)
	for _ in 0 ..< 100 {
		strings.write_string(&sb_raw, `abcdef\n\t\\`)
		strings.write_string(&sb_dec, "abcdef\n\t\\")
	}
	raw_b := transmute([]u8)strings.to_string(sb_raw)
	dec_b := transmute([]u8)strings.to_string(sb_dec)
	tok_esc := tape.Token{
		kind     = .String,
		lo       = 0,
		n        = u32(len(raw_b)),
		spelling = tape.SPELLING_QUOTED | tape.SPELLING_DECODE | tape.text_style_bits(.Double),
	}
	tok_raw := tape.Token{kind = .String, lo = 0, n = u32(len(dec_b)), spelling = tape.text_style_bits(.Plain)}
	testing.expect(t, f.same_text(raw_b, tok_esc, dec_b, tok_raw))
	testing.expect(t, f.same_text(dec_b, tok_raw, raw_b, tok_esc))
	testing.expect_value(t, f.key_hash(raw_b, tok_esc), f.key_hash(dec_b, tok_raw))

	// Difference past 512 B must compare unequal.
	dec_diff := make([]u8, len(dec_b))
	defer delete(dec_diff)
	copy(dec_diff, dec_b)
	dec_diff[len(dec_diff) - 1] = 'X'
	testing.expect(t, !f.same_text(raw_b, tok_esc, dec_diff, tok_raw))

	// >512 B double-quoted value with BOTH escapes and lax invalid UTF-8.
	lax_raw := make([dynamic]u8)
	defer delete(lax_raw)
	lax_dec := make([dynamic]u8)
	defer delete(lax_dec)
	for _ in 0 ..< 100 {
		append(&lax_raw, `xy\n`)
		append(&lax_raw, u8(0xFF))
		append(&lax_dec, "xy\n\uFFFD")
	}
	tok_lax := tape.Token{
		kind     = .String,
		lo       = 0,
		n        = u32(len(lax_raw)),
		spelling = tape.SPELLING_QUOTED | tape.SPELLING_DECODE | tape.SPELLING_LAX | tape.text_style_bits(.Double),
	}
	tok_lax_dec := tape.Token{kind = .String, lo = 0, n = u32(len(lax_dec)), spelling = 0}
	testing.expect(t, f.same_text(lax_raw[:], tok_lax, lax_dec[:], tok_lax_dec))
	testing.expect_value(t, f.key_hash(lax_raw[:], tok_lax), f.key_hash(lax_dec[:], tok_lax_dec))

	// Fast write path allocation budget: <= 1 alloc for <= 32 keys, <= 2 allocs for 5,000 keys, 0 leaks.
	small_src := transmute([]u8)string("A=1\nB=\"hello\"\nC='world'\nD=`lit`\nE=\nCOLOR=#ff0000\n")
	sdoc, serr := dotenv.build(small_src)
	testing.expect_value(t, serr, nil)
	defer dotenv.destroy(&sdoc)

	track_small: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track_small, context.allocator)
	defer mem.tracking_allocator_destroy(&track_small)
	ta_small := mem.tracking_allocator(&track_small)

	sw, _, swerr := dotenv.write(&sdoc, .Dotenv, {}, ta_small)
	testing.expect_value(t, swerr, nil)
	testing.expect_value(t, string(sw), "A=1\nB=\"hello\"\nC='world'\nD=`lit`\nE=\nCOLOR=\"#ff0000\"\n")
	testing.expect_value(t, track_small.total_allocation_count, 1)
	delete(sw, ta_small)
	testing.expect_value(t, len(track_small.allocation_map), 0)

	// Fast path with escaped value (allocating `w.scratch`) + long (>512 B) value + `write_to` sink parity, zero leaks.
	long_val := strings.repeat("Z", 700)
	defer delete(long_val)
	mixed_str := fmt.tprintf("ESC=\"line1\\nline2\"\nLONG=%s\nPLAIN=ok\n", long_val)
	mdoc, merr := dotenv.build(transmute([]u8)mixed_str)
	testing.expect_value(t, merr, nil)
	defer dotenv.destroy(&mdoc)

	track_mixed: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track_mixed, context.allocator)
	defer mem.tracking_allocator_destroy(&track_mixed)
	ta_mixed := mem.tracking_allocator(&track_mixed)

	mw, _, mwerr := dotenv.write(&mdoc, .Dotenv, {}, ta_mixed)
	testing.expect_value(t, mwerr, nil)
	testing.expect_value(t, string(mw), mixed_str)
	delete(mw, ta_mixed)
	testing.expect_value(t, len(track_mixed.allocation_map), 0)

	var_buf: bytes.Buffer
	bytes.buffer_init_allocator(&var_buf, 0, 128)
	defer bytes.buffer_destroy(&var_buf)
	_, mto_err := dotenv.write_to(bytes.buffer_to_stream(&var_buf), &mdoc)
	testing.expect_value(t, mto_err, nil)
	testing.expect_value(t, bytes.buffer_to_string(&var_buf), mixed_str)

	// Fast path on 5,000 keys: exactly 2 allocations (output buffer + pre-sized `Dup_Slot` table).
	b5k := strings.builder_make()
	defer strings.builder_destroy(&b5k)
	for i in 0 ..< 5000 {
		fmt.sbprintf(&b5k, "K_%04d=v_%d\n", i, i)
	}
	raw5k := transmute([]u8)strings.to_string(b5k)
	doc5k, e5k := dotenv.build(raw5k)
	testing.expect_value(t, e5k, nil)
	defer dotenv.destroy(&doc5k)

	track5k: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track5k, context.allocator)
	defer mem.tracking_allocator_destroy(&track5k)
	ta5k := mem.tracking_allocator(&track5k)

	w5k, _, w5k_err := dotenv.write(&doc5k, .Dotenv, {}, ta5k)
	testing.expect_value(t, w5k_err, nil)
	testing.expect_value(t, string(w5k), string(raw5k))
	testing.expect(t, track5k.total_allocation_count <= 1)
	delete(w5k, ta5k)
	testing.expect_value(t, len(track5k.allocation_map), 0)

	// Duplicate keys in default-built dotenv round-trip cleanly on both fast and sorted write paths.
	dup_src := transmute([]u8)string("HOST=localhost\nPORT=8080\nHOST=prod\n")
	dup_doc, derr := dotenv.build(dup_src)
	testing.expect_value(t, derr, nil)
	defer dotenv.destroy(&dup_doc)
	dup_out, _, dup_werr := dotenv.write(&dup_doc)
	testing.expect_value(t, dup_werr, nil)
	defer delete(dup_out)
	testing.expect_value(t, string(dup_out), "HOST=localhost\nPORT=8080\nHOST=prod\n")

	dup_sorted, _, dup_serr := dotenv.write(&dup_doc, .Dotenv, {sort_keys = true})
	testing.expect_value(t, dup_serr, nil)
	defer delete(dup_sorted)
	testing.expect_value(t, string(dup_sorted), "HOST=localhost\nHOST=prod\nPORT=8080\n")

	// Incomplete UTF-8 lead byte before closing `'` or `` ` `` reports `.Bad_Char` / `.Invalid_Utf8`, not `.Truncated`.
	for q in ([2]u8{'\'', '`'}) {
		bad_lit := []u8{'K', '=', q, 0xC3, q, '\n', 'B', '=', '1', '\n'}
		lerr := dotenv.validate(bad_lit)
		lf, is_lf := lerr.(tape.Fault)
		testing.expectf(t, is_lf && lf.at == 3 && lf.kind == .Bad_Char && lf.rules != nil && lf.rules.details[lf.detail].code == "invalid_utf8", "quote=%c got %v", q, lerr)
	}

	// Deleting the sole line of a no-trailing-newline file while inserting does not prepend a blank line.
	no_nl := transmute([]u8)string("A=1")
	nndoc, nnerr := dotenv.build(no_nl)
	testing.expect_value(t, nnerr, nil)
	defer dotenv.destroy(&nndoc)
	nnov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&nnov, &nndoc), nil)
	defer dotenv.edit_destroy(&nnov)
	testing.expect_value(t, edit.del_path(&nnov, {dotenv.Name("A")}), nil)
	_, serr2 := edit.set_path(&nnov, {dotenv.Name("B")}, edit.val_string("2"))
	testing.expect_value(t, serr2, nil)
	nnres, nncerr := dotenv.commit(&nnov)
	testing.expect_value(t, nncerr, nil)
	defer edit.destroy_commit_result(&nnres)
	testing.expect_value(t, string(nnres.bytes), "B=2\n")

	// Budget failure on post-splice validation preserves `tape.Exceeded` with zero leaks.
	_, bud_err := dotenv.commit(&nnov, .Dotenv, {budget = {steps = 1}})
	_, is_exc := bud_err.(tape.Exceeded)
	testing.expectf(t, is_exc, "expected tape.Exceeded, got %v", bud_err)
}

@(test)
test_same_text_key_hash_and_decode_matrix :: proc(t: ^testing.T) {
	testkit.deadline(t)

	f := dotenv.as(.Dotenv)

	// Parsed tokens: single-quoted `'a\nb'` (literal backslash-n) vs single-quoted `'a\n'` (actual LF) vs double-quoted `"a\\nb"` vs `"a\n"`.
	src := transmute([]u8)string("S_LIT='a\\nb'\nS_LF='a\n'\nD_LIT=\"a\\\\nb\"\nD_LF=\"a\\n\"\nB_RAW=a\\nb\n")
	doc, err := dotenv.build(src)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)

	r := dotenv.Reader{doc = &doc}
	n_slit, _ := dotenv.member(r, dotenv.ROOT, "S_LIT")
	n_slf, _ := dotenv.member(r, dotenv.ROOT, "S_LF")
	n_dlit, _ := dotenv.member(r, dotenv.ROOT, "D_LIT")
	n_dlf, _ := dotenv.member(r, dotenv.ROOT, "D_LF")
	n_braw, _ := dotenv.member(r, dotenv.ROOT, "B_RAW")

	t_slit := doc.nodes[n_slit]
	t_slf := doc.nodes[n_slf]
	t_dlit := doc.nodes[n_dlit]
	t_dlf := doc.nodes[n_dlf]
	t_braw := doc.nodes[n_braw]

	// `'a\nb'` != `'a\n'` (actual LF), `'a\nb'` == `"a\\nb"`, `'a\nb'` == bare `a\nb`, `'a\n'` == `"a\n"`.
	testing.expect(t, !f.same_text(src, t_slit, src, t_slf))
	testing.expect(t, !f.same_text(src, t_slf, src, t_slit))
	testing.expect(t, f.same_text(src, t_slit, src, t_dlit))
	testing.expect(t, f.same_text(src, t_dlit, src, t_slit))
	testing.expect(t, f.same_text(src, t_slit, src, t_braw))
	testing.expect(t, f.same_text(src, t_slf, src, t_dlf))
	testing.expect(t, f.same_text(src, t_dlf, src, t_slf))
	testing.expect(t, !f.same_text(src, t_dlit, src, t_dlf))

	testing.expect_value(t, f.key_hash(src, t_slit), f.key_hash(src, t_dlit))
	testing.expect_value(t, f.key_hash(src, t_slit), f.key_hash(src, t_braw))
	testing.expect_value(t, f.key_hash(src, t_slf), f.key_hash(src, t_dlf))
	testing.expect_value(t, f.key_hash(src, t_slit), tape.text_hash(transmute([]u8)string(`a\nb`)))
	testing.expect_value(t, f.key_hash(src, t_slf), tape.text_hash(transmute([]u8)string("a\n")))

	// Full pairwise agreement across raw, single-quoted, double-quoted, lax plain, and double-lax (escapes + invalid UTF-8).
	lax_src := []u8{
		'P', 'L', '=', '\'', 'x', 0xFF, 'y', '\'', '\n',
		'D', 'L', '=', '"', 'x', '\\', 'n', 0xFF, 'y', '"', '\n',
		'D', 'E', '=', '"', 'x', '\\', 0xFF, 'y', '"', '\n',
		'R', '1', '=', 'x', 0xEF, 0xBF, 0xBD, 'y', '\n',
		'R', '2', '=', '"', 'x', '\n', 0xEF, 0xBF, 0xBD, 'y', '"', '\n',
	}
	ldoc, lerr := dotenv.build(lax_src, .Dotenv, {tolerate = {.Invalid_Utf8}})
	testing.expect_value(t, lerr, nil)
	defer dotenv.destroy(&ldoc)

	lr := dotenv.Reader{doc = &ldoc}
	Tok_Case :: struct {
		bytes: []u8,
		tok:   tape.Token,
	}
	n_pl, _ := dotenv.member(lr, dotenv.ROOT, "PL")
	n_dl, _ := dotenv.member(lr, dotenv.ROOT, "DL")
	n_de, _ := dotenv.member(lr, dotenv.ROOT, "DE")
	n_r1, _ := dotenv.member(lr, dotenv.ROOT, "R1")
	n_r2, _ := dotenv.member(lr, dotenv.ROOT, "R2")

	cases := [?]Tok_Case{
		{src, t_slit},
		{src, t_slf},
		{src, t_dlit},
		{src, t_dlf},
		{src, t_braw},
		{lax_src, ldoc.nodes[n_pl]},
		{lax_src, ldoc.nodes[n_dl]},
		{lax_src, ldoc.nodes[n_de]},
		{lax_src, ldoc.nodes[n_r1]},
		{lax_src, ldoc.nodes[n_r2]},
	}

	decoded: [len(cases)]string
	bufs: [len(cases)][64]u8
	for c, i in cases {
		s, ok := f.decode(c.bytes, c.tok, bufs[i][:], nil)
		testing.expect(t, ok)
		decoded[i] = s
		testing.expect_value(t, f.key_hash(c.bytes, c.tok), tape.text_hash(transmute([]u8)s))
	}
	for a, i in cases {
		for b, j in cases {
			want := decoded[i] == decoded[j]
			testing.expectf(t, f.same_text(a.bytes, a.tok, b.bytes, b.tok) == want, "same_text mismatch for pair (%d, %d): %q vs %q", i, j, decoded[i], decoded[j])
		}
	}
}

@(test)
test_edit_inline_comment_dups_and_cross_format :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Helper verifying `commit` and `commit_document` agree 100% with fresh `dotenv.build(res.bytes)` and preserve `# comment`.
	check_edit_case :: proc(t: ^testing.T, base_src: string, val: edit.Edit_Value, want_val: string, loc := #caller_location) {
		doc, berr := dotenv.build(transmute([]u8)base_src)
		testing.expect_value(t, berr, nil, loc = loc)
		defer dotenv.destroy(&doc)

		ov1: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov1, &doc), nil, loc = loc)
		defer dotenv.edit_destroy(&ov1)
		_, s1 := edit.set_path(&ov1, {dotenv.Name("KEY")}, val)
		testing.expect_value(t, s1, nil, loc = loc)
		res_c, cerr := dotenv.commit(&ov1)
		testing.expect_value(t, cerr, nil, loc = loc)
		defer edit.destroy_commit_result(&res_c)

		ov2: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov2, &doc), nil, loc = loc)
		defer dotenv.edit_destroy(&ov2)
		_, s2 := edit.set_path(&ov2, {dotenv.Name("KEY")}, val)
		testing.expect_value(t, s2, nil, loc = loc)
		cdoc, res_cd, cderr := dotenv.commit_document(&ov2)
		testing.expect_value(t, cderr, nil, loc = loc)
		defer dotenv.destroy(&cdoc)
		defer edit.destroy_commit_result(&res_cd)

		testing.expect_value(t, string(res_cd.bytes), string(res_c.bytes), loc = loc)

		rebuilt, rerr := dotenv.build(res_cd.bytes)
		testing.expect_value(t, rerr, nil, loc = loc)
		defer dotenv.destroy(&rebuilt)

		testing.expect_value(t, read_member(t, &cdoc, "KEY", loc), want_val, loc = loc)
		testing.expect_value(t, read_member(t, &rebuilt, "KEY", loc), want_val, loc = loc)

		nc, _ := dotenv.member(dotenv.Reader{doc = &cdoc}, dotenv.ROOT, "KEY")
		nr, _ := dotenv.member(dotenv.Reader{doc = &rebuilt}, dotenv.ROOT, "KEY")
		testing.expect_value(t, dotenv.style(&cdoc, nc), dotenv.style(&rebuilt, nr), loc = loc)

		// `# comment` inline comment must be preserved on BOTH `commit_document` and rebuilt doc.
		c_facts := dotenv.facts_of(&cdoc, nc)
		r_facts := dotenv.facts_of(&rebuilt, nr)
		testing.expect_value(t, len(c_facts), 1, loc = loc)
		testing.expect_value(t, len(r_facts), 1, loc = loc)
		if len(c_facts) == 1 && len(r_facts) == 1 {
			testing.expect_value(t, c_facts[0].kind, dotenv.Fact_Kind.Comment_Inline, loc = loc)
			testing.expect_value(t, r_facts[0].kind, dotenv.Fact_Kind.Comment_Inline, loc = loc)
			testing.expect_value(t, string(tape.fact_body(&cdoc, c_facts[0])), " comment", loc = loc)
			testing.expect_value(t, string(tape.fact_body(&rebuilt, r_facts[0])), " comment", loc = loc)
		}
	}

	// `KEY="old"# comment\n` edited to 42, "", null, and "it's", plus `KEY='old'# comment\n` edited to "it's" (falls back to bare).
	check_edit_case(t, "KEY=\"old\"# comment\n", edit.val_int(42), "42")
	check_edit_case(t, "KEY=\"old\"# comment\n", edit.val_string(""), "")
	check_edit_case(t, "KEY=\"old\"# comment\n", edit.val_null(), "")
	check_edit_case(t, "KEY=\"old\"# comment\n", edit.val_string("it's"), "it's")
	check_edit_case(t, "KEY='old'# comment\n", edit.val_string("it's"), "it's")

	// Deleting a duplicate key in `A=1\nB=2\nA=3\n` must NOT resurrect `A=1` and must preserve `B=2`.
	dup_src := transmute([]u8)string("A=1\nB=2\nA=3\n")
	dup_doc, derr := dotenv.build(dup_src)
	testing.expect_value(t, derr, nil)
	defer dotenv.destroy(&dup_doc)

	ov_del: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov_del, &dup_doc), nil)
	defer dotenv.edit_destroy(&ov_del)
	testing.expect_value(t, edit.del_path(&ov_del, {dotenv.Name("A")}), nil)

	del_doc, del_res, del_err := dotenv.commit_document(&ov_del)
	testing.expect_value(t, del_err, nil)
	defer dotenv.destroy(&del_doc)
	defer edit.destroy_commit_result(&del_res)
	testing.expect_value(t, string(del_res.bytes), "B=2\n")
	_, a_del_pres := dotenv.member(dotenv.Reader{doc = &del_doc}, dotenv.ROOT, "A")
	testing.expect_value(t, a_del_pres, dotenv.Presence.Missing)
	testing.expect_value(t, read_member(t, &del_doc, "B"), "2")

	// Renaming a duplicate key in `A=1\nB=2\nA=3\n` must NOT resurrect `A=1` and must preserve `B=2` and `C=3`.
	ov_ren: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov_ren, &dup_doc), nil)
	defer dotenv.edit_destroy(&ov_ren)
	ren_root, rroot_err := edit.ensure_root(&ov_ren)
	testing.expect_value(t, rroot_err, nil)
	testing.expect_value(t, edit.rename_member(&ov_ren, ren_root, "A", "C"), nil)

	ren_c, renc_err := dotenv.commit(&ov_ren)
	testing.expect_value(t, renc_err, nil)
	defer edit.destroy_commit_result(&ren_c)

	ren_doc, ren_res, ren_err := dotenv.commit_document(&ov_ren)
	testing.expect_value(t, ren_err, nil)
	defer dotenv.destroy(&ren_doc)
	defer edit.destroy_commit_result(&ren_res)
	testing.expect_value(t, string(ren_res.bytes), string(ren_c.bytes))
	_, a_ren_pres := dotenv.member(dotenv.Reader{doc = &ren_doc}, dotenv.ROOT, "A")
	testing.expect_value(t, a_ren_pres, dotenv.Presence.Missing)
	testing.expect_value(t, read_member(t, &ren_doc, "B"), "2")
	testing.expect_value(t, read_member(t, &ren_doc, "C"), "3")

	// Cross-format `dotenv.commit` on a JSON base document falls back cleanly to valid dotenv (never splices into JSON).
	jdoc, jerr := json.build(transmute([]u8)string(`{"HOST":"localhost","PORT":8080}`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)

	ov_json: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov_json, &jdoc), nil)
	defer dotenv.edit_destroy(&ov_json)
	_, jset_err := edit.set_path(&ov_json, {dotenv.Name("HOST")}, edit.val_string("db.internal"))
	testing.expect_value(t, jset_err, nil)

	j_cdoc, j_res, j_cerr := dotenv.commit_document(&ov_json)
	testing.expect_value(t, j_cerr, nil)
	defer dotenv.destroy(&j_cdoc)
	defer edit.destroy_commit_result(&j_res)
	testing.expect_value(t, dotenv.validate(j_res.bytes), nil)
	testing.expect_value(t, string(j_res.bytes), "HOST=db.internal\nPORT=8080\n")
	testing.expect_value(t, read_member(t, &j_cdoc, "HOST"), "db.internal")
	testing.expect_value(t, read_member(t, &j_cdoc, "PORT"), "8080")
}

@(test)
test_write_fast_slow_parity_and_key_comment_drops :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Already-sorted keys so `sort_keys = false` (fast path) and `sort_keys = true` (slow `write_member` path) must match byte-for-byte!
	src := transmute([]u8)string(
		"A_BARE_TAB=x\ty\n" +
		"B_BARE_CTRL=x\x01y\n" +
		"C_BARE_DEL=x\x7fy\n" +
		"D_DBL_TAB=\"x\ty\"\n" +
		"E_DBL_NL=\"x\ny\"\n" +
		"F_DBL_DEL=\"x\x7fy\"\n" +
		"G_SGL_TAB='x\ty'\n" +
		"H_SGL_DEL='x\x7fy'\n" +
		"I_BT_TAB=`x\ty`\n" +
		"J_BT_DEL=`x\x7fy`\n" +
		"K_DBL_SAFE=\"plain\"\n" +
		"L_SGL_SAFE='plain'\n" +
		"M_BT_SAFE=`plain`\n" +
		"N_UTF8=\"café\"\n",
	)
	doc, err := dotenv.build(src)
	testing.expect_value(t, err, nil)
	defer dotenv.destroy(&doc)

	// 1. Styled fast vs slow parity (both default and `ascii = true`).
	for ascii in ([2]bool{false, true}) {
		fast_b, _, ferr := dotenv.write(&doc, .Dotenv, {sort_keys = false, ascii = ascii})
		testing.expect_value(t, ferr, nil)
		defer delete(fast_b)

		slow_b, _, serr := dotenv.write(&doc, .Dotenv, {sort_keys = true, ascii = ascii})
		testing.expect_value(t, serr, nil)
		defer delete(slow_b)

		testing.expect_value(t, string(fast_b), string(slow_b))
		// Verify control/DEL escaping happened on bare/double and DEL on single/backtick.
		testing.expect(t, strings.contains(string(fast_b), "A_BARE_TAB=\"x\\ty\"\n"))
		testing.expect(t, strings.contains(string(fast_b), "C_BARE_DEL=\"x\\u007fy\"\n"))
		testing.expect(t, strings.contains(string(fast_b), "D_DBL_TAB=\"x\\ty\"\n"))
		testing.expect(t, strings.contains(string(fast_b), "F_DBL_DEL=\"x\\u007fy\"\n"))
		testing.expect(t, strings.contains(string(fast_b), "G_SGL_TAB='x\ty'\n"))
		testing.expect(t, strings.contains(string(fast_b), "H_SGL_DEL=\"x\\u007fy\"\n"))
		testing.expect(t, strings.contains(string(fast_b), "J_BT_DEL=\"x\\u007fy\"\n"))

		// Verify round-trip parses back identically.
		rt, rterr := dotenv.build(fast_b)
		testing.expect_value(t, rterr, nil)
		testing.expect_value(t, read_member(t, &rt, "A_BARE_TAB"), "x\ty")
		testing.expect_value(t, read_member(t, &rt, "C_BARE_DEL"), "x\x7fy")
		testing.expect_value(t, read_member(t, &rt, "F_DBL_DEL"), "x\x7fy")
		testing.expect_value(t, read_member(t, &rt, "G_SGL_TAB"), "x\ty")
		testing.expect_value(t, read_member(t, &rt, "H_SGL_DEL"), "x\x7fy")
		dotenv.destroy(&rt)
	}

	// 2. Stripping `.Style` (`styled == false`) writes safe strings bare consistently between `sort_keys = false` and `sort_keys = true`.
	doc_nostyle := doc
	doc_nostyle.present -= {.Style}
	ns_unsorted, _, nsu_err := dotenv.write(&doc_nostyle, .Dotenv, {sort_keys = false})
	testing.expect_value(t, nsu_err, nil)
	defer delete(ns_unsorted)
	ns_sorted, _, nss_err := dotenv.write(&doc_nostyle, .Dotenv, {sort_keys = true})
	testing.expect_value(t, nss_err, nil)
	defer delete(ns_sorted)
	testing.expect_value(t, string(ns_unsorted), string(ns_sorted))
	testing.expect(t, strings.contains(string(ns_unsorted), "K_DBL_SAFE=plain\n"))
	testing.expect(t, strings.contains(string(ns_unsorted), "L_SGL_SAFE=plain\n"))
	testing.expect(t, strings.contains(string(ns_unsorted), "M_BT_SAFE=plain\n"))

	// 3. `.Key`-attached comments are reported in `dropped` under BOTH `!opts.sort_keys` and `opts.sort_keys`.
	ksrc := transmute([]u8)string("A1#keylead#keyinl#vallead")
	knodes := [3]tape.Node{
		{kind = .Object, role = .Value, lo = 0, n = 3},
		{kind = .String, role = .Key, lo = 0, n = 1, spelling = tape.SPELLING_ASCII},
		{kind = .String, role = .Value, lo = 1, n = 1, spelling = tape.SPELLING_ASCII},
	}
	kfacts := [3]tape.Fact{
		{node = 1, kind = .Comment, lo = 2, n = 8, spelling = tape.fact_spelling(1, 0)},
		{node = 1, kind = .Comment_Inline, lo = 10, n = 7, spelling = tape.fact_spelling(1, 0)},
		{node = 2, kind = .Comment, lo = 17, n = 8, spelling = tape.fact_spelling(1, 0)},
	}
	kdoc := tape.Document{
		src     = ksrc,
		nodes   = knodes[:],
		facts   = kfacts[:],
		present = {.Comment, .Comment_Inline},
		format  = dotenv.as(.Dotenv),
	}
	for sorted in ([2]bool{false, true}) {
		out_k, dropped_k, kerr := dotenv.write(&kdoc, .Dotenv, {sort_keys = sorted})
		testing.expect_value(t, kerr, nil)
		defer delete(out_k)
		testing.expect(t, .Comment in dropped_k)
		testing.expect(t, .Comment_Inline in dropped_k)
		testing.expect_value(t, string(out_k), "# vallead\nA=1\n")
	}
}

@(test)
dotenv_bom_root_comment_and_utf8_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Root `.Comment` inserts AFTER leading UTF-8 BOM (never before `\xEF\xBB\xBF`).
	{
		src := transmute([]u8)string("\xEF\xBB\xBFA=1\nB=2\n")
		doc, err := dotenv.build(src)
		testing.expect_value(t, err, nil)
		defer dotenv.destroy(&doc)

		ov: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
		defer dotenv.edit_destroy(&ov)

		rh, herr := edit.handle_for_base(&ov, tape.ROOT)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.set_fact(&ov, rh, .Comment, {"header"}), nil)
		res, cerr := dotenv.commit(&ov)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "\xEF\xBB\xBF# header\nA=1\nB=2\n")
	}

	// 2. Invalid UTF-8 in comment text is rejected cleanly with `.Fact_No_Place`.
	{
		src := transmute([]u8)string("A=1\n")
		doc, err := dotenv.build(src)
		testing.expect_value(t, err, nil)
		defer dotenv.destroy(&doc)

		ov: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
		defer dotenv.edit_destroy(&ov)

		bad := [2]u8{0xFF, 0xFE}
		rh, herr := edit.handle_for_base(&ov, tape.ROOT)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.set_fact(&ov, rh, .Comment, {string(bad[:])}), nil)
		_, cerr := dotenv.commit(&ov)
		ref, rok := cerr.(edit.Refusal)
		testing.expectf(t, rok && ref.kind == .Fact_No_Place, "expected Fact_No_Place for invalid UTF-8 comment, got %v", cerr)
	}
}

@(test)
test_edit_duplicate_key_value_add_and_delete_preserve_export :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "# top\nexport A=1\nA=2\nB=\"x\" # inline\n"

	// A value edit targets the last duplicate and leaves the earlier `export A=1` untouched.
	{
		doc, err := dotenv.build(transmute([]u8)src)
		defer dotenv.destroy(&doc)
		testing.expect_value(t, err, nil)

		ov: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
		defer dotenv.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {dotenv.Name("A")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)

		res, cerr := dotenv.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "# top\nexport A=1\nA=3\nB=\"x\" # inline\n")
	}

	// Adding a key keeps all duplicates and the leading comment.
	{
		doc, err := dotenv.build(transmute([]u8)src)
		defer dotenv.destroy(&doc)
		testing.expect_value(t, err, nil)

		ov: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
		defer dotenv.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {dotenv.Name("C")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)

		res, cerr := dotenv.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "# top\nexport A=1\nA=2\nB=\"x\" # inline\nC=3\n")
	}

	// Deleting a duplicate key removes every occurrence, not just the last.
	{
		doc, err := dotenv.build(transmute([]u8)src)
		defer dotenv.destroy(&doc)
		testing.expect_value(t, err, nil)

		ov: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
		defer dotenv.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {dotenv.Name("A")}), nil)

		res, cerr := dotenv.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "# top\nB=\"x\" # inline\n")
	}

	// Positional insert before an existing key falls back to full rewalk so order is preserved.
	{
		doc, err := dotenv.build(transmute([]u8)string("A=1\nB=2\n"))
		defer dotenv.destroy(&doc)
		testing.expect_value(t, err, nil)

		ov: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
		defer dotenv.edit_destroy(&ov)
		rh, herr := edit.ensure_root(&ov)
		testing.expect_value(t, herr, nil)
		_, ierr := edit.insert_member(&ov, rh, 0, "FIRST", edit.val_int(0))
		testing.expect_value(t, ierr, nil)

		res, cerr := dotenv.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "FIRST=0\nA=1\nB=2\n")
	}

	// Comment fact edit on a duplicated key attaches to the targeted (last) occurrence, not the first.
	{
		dup_src := "A=1\nB=2\nA=3\n"
		doc, err := dotenv.build(transmute([]u8)dup_src)
		defer dotenv.destroy(&doc)
		testing.expect_value(t, err, nil)

		ov: dotenv.Overlay
		testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
		defer dotenv.edit_destroy(&ov)
		_, rerr := edit.ensure_root(&ov)
		testing.expect_value(t, rerr, nil)
		a_at, a_p := tape.member({doc = &doc}, tape.ROOT, "A")
		testing.expect_value(t, a_p, tape.Presence.Found)
		ah, aerr := edit.handle_for_base(&ov, a_at)
		testing.expect_value(t, aerr, nil)
		testing.expect_value(t, edit.set_fact(&ov, ah, .Comment, {"for last A"}), nil)

		res, cerr := dotenv.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "A=1\nB=2\n# for last A\nA=3\n")
	}
}
