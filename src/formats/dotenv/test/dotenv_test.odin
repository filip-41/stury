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
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

@(private = "file")
dotenv_ops :: proc() -> testkit.Edit_Ops {
	return {
		build = proc(_: rawptr, src: []u8, a: mem.Allocator) -> (tape.Document, tape.Error) {
			return dotenv.build(src, .Dotenv, {}, a)
		},
		commit = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: mem.Allocator) -> (edit.Commit_Result, edit.Error) {
			return dotenv.commit(ov, .Dotenv, opts, a)
		},
		commit_document = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: mem.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return dotenv.commit_document(ov, .Dotenv, opts, a)
		},
	}
}

@(private = "file")
read_member :: proc(t: ^testing.T, doc: ^tape.Document, key: string, loc := #caller_location) -> string {
	r := tape.Reader{doc = doc}
	node, pres := tape.member(r, tape.ROOT, key)
	testing.expect_value(t, pres, tape.Presence.Found, loc = loc)
	if pres != .Found {
		return ""
	}
	room := tape.text_room(doc, doc.nodes[node])
	buf := make([]u8, max(room, 1), context.temp_allocator)
	s, ok := tape.node_text(doc, node, buf)
	testing.expect(t, ok, loc = loc)
	return s
}

@(private = "file")
expect_members :: proc(t: ^testing.T, doc: ^tape.Document, pairs: [][2]string, loc := #caller_location) {
	for kv in pairs {
		testing.expect_value(t, read_member(t, doc, kv[0], loc), kv[1], loc = loc)
	}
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
	_, is_fault := err2.(tape.Fault)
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
		"export\t= 2\n" +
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
	defer tape.destroy(&doc)

	expect_members(t, &doc, {
		{"DB_HOST", "localhost"},
		{"PORT", "5432"},
		{"export", "2"},
		{"exported", "literal_exported_key"},
		{"_PRIVATE", "secret"},
		{"app.service-name", "billing"},
		{"EMPTY", ""},
		{"EMPTY_WITH_COMMENT", ""},
		{"COLOR", "#ff0000"},
		{"COLOR_CMT", "#00ff00"},
		{"DOUBLE", "line1\nline2\r\t\\\"$\x00\b\f\vA\U0001F600"},
		{"DOUBLE_ML", "hello\nworld"},
		{"SINGLE", "literal \\n \\t $VAR\nsecond line"},
		{"BACKTICK", "say \"hi\" and 'bye'\nnext"},
		{"BOOL_STR", "true"},
		{"NUM_STR", "8080"},
	})

	// Verify all values are `.String` and styles are preserved.
	r := tape.Reader{doc = &doc}
	for sc in ([?]struct {
		key:   string,
		style: tape.Style,
	}{{"NUM_STR", .Plain}, {"DOUBLE", .Double}, {"SINGLE", .Single}, {"BACKTICK", .Literal}}) {
		n, _ := tape.member(r, tape.ROOT, sc.key)
		testing.expect_value(t, doc.nodes[n].kind, tape.Kind.String)
		testing.expect_value(t, tape.style(&doc, n), sc.style)
	}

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
		kind: tape.Fault_Kind,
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
		{"KEY=\"\\u", .Truncated, 7},
		{"KEY=\"\\u12", .Truncated, 9},
		{"KEY=\"\\u12\"", .Bad_Escape, 5},
		{"KEY=\"\\uD83D\\u12", .Truncated, 15},
		{"KEY=\"\\u12G", .Bad_Escape, 5},
		{"KEY=\"ok\" garbage\n", .Bad_Char, 9},
		{"KEY='ok' garbage\n", .Bad_Char, 9},
		{"KEY=`ok` garbage\n", .Bad_Char, 9},
	}

	for c in cases {
		err := dotenv.validate(transmute([]u8)c.src)
		f, ok := err.(tape.Fault)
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
	defer tape.destroy(&doc_last)
	testing.expect_value(t, read_member(t, &doc_last, "A"), "third")
	n_last, _, _ := tape.length(tape.Reader{doc = &doc_last}, tape.ROOT, context.allocator)
	testing.expect_value(t, n_last, 2)

	// `.First` keeps the first value.
	doc_first, err_first := dotenv.build(src, .Dotenv, {dups = .First})
	testing.expect_value(t, err_first, nil)
	defer tape.destroy(&doc_first)
	testing.expect_value(t, read_member(t, &doc_first, "A"), "first")
	n_first, _, _ := tape.length(tape.Reader{doc = &doc_first}, tape.ROOT, context.allocator)
	testing.expect_value(t, n_first, 2)

	// `.All` keeps all 4 entries (1 root + 4*2 = 9 nodes); `children(..., .Group)` visits every raw member.
	doc_all, err_all := dotenv.build(src, .Dotenv, {dups = .All})
	testing.expect_value(t, err_all, nil)
	defer tape.destroy(&doc_all)
	testing.expect_value(t, len(doc_all.nodes), 9)
	r_all := tape.Reader{doc = &doc_all}
	ch_all, _, cerr_all := tape.children(r_all, tape.ROOT, context.allocator, .Group)
	testing.expect_value(t, cerr_all, nil)
	defer tape.destroy_children(&ch_all)
	n_all := 0
	for {
		_, _, p := tape.next_child(r_all, &ch_all, .Group)
		if p != .Found {
			break
		}
		n_all += 1
	}
	testing.expect_value(t, n_all, 4)

	// `.Refuse` rejects duplicate keys with `.Duplicate_Key`.
	_, err_ref := dotenv.build(src, .Dotenv, {dups = .Refuse})
	f, is_fault := err_ref.(tape.Fault)
	testing.expect(t, is_fault)
	if is_fault {
		testing.expect_value(t, f.kind, tape.Fault_Kind.Duplicate_Key)
	}
}

@(test)
test_scan_subset_and_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("# keep comment\nA=1 # inline a\nB=2\nC=\"3\\n4\"\n")

	d, derr := tape.demand_of({{tape.Name("A")}, {tape.Name("C")}}, facts = true)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&d)

	doc, err := dotenv.scan(src, &d)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	expect_members(t, &doc, {{"A", "1"}, {"C", "3\n4"}})
	_, b_pres := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "B")
	testing.expect_value(t, b_pres, tape.Presence.Not_Loaded)
	testing.expect(t, .Comment in doc.present)
	testing.expect(t, .Comment_Inline in doc.present)

	// Empty demand keeps whole root object (exercises `.Keep` hook path).
	d_root, drerr := tape.demand_of({{}}, facts = true)
	testing.expect_value(t, drerr, nil)
	defer tape.destroy(&d_root)
	doc_root, rerr := dotenv.scan(src, &d_root)
	testing.expect_value(t, rerr, nil)
	defer tape.destroy(&doc_root)
	expect_members(t, &doc_root, {{"A", "1"}, {"B", "2"}, {"C", "3\n4"}})
}

@(test)
test_records_concatenated_and_members :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("# comment\nA=alpha\nexport B=\"beta\"\nC='gamma'\n")

	// `.Concatenated`: 1 whole-document record.
	rc := dotenv.records_open(src, .Concatenated)
	defer tape.destroy_records(&rc)
	recs: [4]tape.Record
	cdocs: [4]tape.Document
	dem, derr := tape.demand_of({{tape.Name("B")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)
	nc := dotenv.records_scan(&rc, &dem, recs[:], cdocs[:])
	defer for i in 0 ..< nc {
		tape.destroy(&cdocs[i])
	}
	testing.expect_value(t, nc, 1)
	testing.expect_value(t, rc.err, nil)
	testing.expect_value(t, read_member(t, &cdocs[0], "B"), "beta")

	// `.Members`: 3 scalar member records with keys `A`, `B`, `C`.
	rm := dotenv.records_open(src, .Members)
	defer tape.destroy_records(&rm)
	mrecs: [8]tape.Record
	docs: [8]tape.Document
	nm := dotenv.records_scan(&rm, &tape.Demand{}, mrecs[:], docs[:])
	testing.expect_value(t, nm, 3)
	testing.expect_value(t, rm.err, nil)
	testing.expect_value(t, string(src[mrecs[0].key.lo:][:mrecs[0].key.n]), "A")
	testing.expect_value(t, string(src[mrecs[1].key.lo:][:mrecs[1].key.n]), "B")
	testing.expect_value(t, string(src[mrecs[2].key.lo:][:mrecs[2].key.n]), "C")

	// `records_validate` under `.Members` catches zero errors on valid input.
	rv := dotenv.records_open(src, .Members)
	defer tape.destroy_records(&rv)
	bad_out: [4]tape.Record
	nbad := dotenv.records_validate(&rv, bad_out[:])
	testing.expect_value(t, nbad, 0)
	testing.expect_value(t, rv.err, nil)

	rm2 := dotenv.records_open(src, .Members)
	defer tape.destroy_records(&rm2)
	testing.expect_value(t, dotenv.records_next(&rm2, bad_out[:]), 3)
	testing.expect_value(t, rm2.err, nil)

	// Refused framings (`.Lines`, `.Elements`).
	rl := dotenv.records_open(src, .Lines)
	defer tape.destroy_records(&rl)
	_, bad_lines := rl.err.(tape.Bad_Option)
	testing.expect(t, bad_lines)

	// R1-C6: inline comment tolerance outside `[lo, hi)` must not set `.Tolerated` on the member doc.
	tol_src := []u8{'A', '=', 'o', 'k', ' ', '#', ' ', 0xFF, '\n'}
	rt := dotenv.records_open(tol_src, .Members, .Dotenv, {tolerate = {.Invalid_Utf8}})
	defer tape.destroy_records(&rt)
	tdocs: [1]tape.Document
	trecs: [1]tape.Record
	dem_t, _ := tape.demand_of({{}}, {.Whole})
	defer tape.destroy_demand(&dem_t)
	if dotenv.records_scan(&rt, &dem_t, trecs[:], tdocs[:]) == 1 {
		testing.expect(t, .Tolerated not_in tdocs[0].flags)
		tape.destroy(&tdocs[0])
	}
}

@(test)
test_write_write_to_writer_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Round-trip comments, quoting styles, `sort_keys`, and `ascii`.
	src := transmute([]u8)string("# lead b\nB='café'\n# lead a\nA=hello # inline a\n# foot\n")
	doc, err := dotenv.build(src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	out_sorted, dropped, werr := dotenv.write(&doc, .Dotenv, {sort_keys = true, ascii = true})
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, tape.Facts{})
	defer delete(out_sorted)

	got := string(out_sorted)
	testing.expect(t, strings.contains(got, "# lead a\nA=hello # inline a\n"))
	testing.expect(t, strings.contains(got, "# lead b\nB=\"caf\\u00e9\"\n"))
	testing.expect(t, strings.contains(got, "# foot\n"))
	testing.expect(t, strings.index(got, "A=") < strings.index(got, "B="))

	// `write_to` matches `write` byte-for-byte.
	expect_write_to_matches(t, &doc, {sort_keys = true, ascii = true}, got)

	// JSON -> dotenv conversion (scalars: string, number, bool, null, DEL).
	jdoc, jerr := json.build(transmute([]u8)string(`{"HOST":"localhost","PORT":8080,"DEBUG":true,"EMPTY":null,"MSG":"hi # there","DEL":"x\u007fy"}`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	env_bytes, _, cwerr := dotenv.write(&jdoc)
	testing.expect_value(t, cwerr, nil)
	defer delete(env_bytes)
	testing.expect_value(t, string(env_bytes), "HOST=localhost\nPORT=8080\nDEBUG=true\nEMPTY=\nMSG=\"hi # there\"\nDEL=\"x\\u007fy\"\n")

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
		tape.destroy(&bd)
		ref, is_ref := rerr.(write.Refused)
		testing.expectf(t, is_ref && ref.why == .No_Spelling, "case %s: got %v", bc, rerr)
	}
}

@(test)
test_edit_commit_and_commit_document :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := "# App config\n" +
		"export APP_ENV=development # local\n" +
		"\n" +
		"SECRET='old_secret'\n" +
		"DROP_ME=bye\n" +
		"OLD_NAME=keep_val\n"

	// In-place replace preserving `export ` + inline comment, single-quote preservation, delete, rename, EOF insert.
	mutate :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("APP_ENV")}, edit.val_string("production"))
		testing.expect_value(tt, e1, nil)
		_, e2 := edit.set_path(ov, {tape.Name("SECRET")}, edit.val_string("new_secret"))
		testing.expect_value(tt, e2, nil)
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("DROP_ME")}), nil)
		testing.expect_value(tt, edit.rename_member(ov, ov.root, "OLD_NAME", "NEW_NAME"), nil)
		_, e5 := edit.set_path(ov, {tape.Name("ADDED")}, edit.val_string("hello world"))
		testing.expect_value(tt, e5, nil)
	}

	new_doc, res, ok := testkit.run_edit_doc(t, dotenv_ops(), src, mutate)
	if !ok {
		return
	}
	defer tape.destroy(&new_doc)
	defer edit.destroy_commit_result(&res)

	got := string(res.bytes)
	for want_sub in ([?]string{
		"# App config\n",
		"export APP_ENV=production # local\n\n",
		"SECRET='new_secret'\n",
		"NEW_NAME=keep_val\n",
		"ADDED=hello world\n",
	}) {
		testing.expect(t, strings.contains(got, want_sub))
	}
	testing.expect(t, !strings.contains(got, "DROP_ME"))
	expect_members(t, &new_doc, {{"APP_ENV", "production"}, {"SECRET", "new_secret"}, {"NEW_NAME", "keep_val"}, {"ADDED", "hello world"}})

	// Reflow mode produces clean rewritten dotenv.
	if res_reflow, rok := testkit.run_edit(t, dotenv_ops(), src, mutate, {reflow = true}); rok {
		defer edit.destroy_commit_result(&res_reflow)
		testing.expect_value(t, dotenv.validate(res_reflow.bytes), nil)
	}

	// Leading `#` and DEL (`0x7F`) are quoted/escaped when editing values.
	if hdoc, hres, hok := testkit.run_edit_doc(t, dotenv_ops(), "KEY = old\nSINGLE='keep'\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, s1 := edit.set_path(ov, {tape.Name("KEY")}, edit.val_string("#ff0000"))
		testing.expect_value(tt, s1, nil)
		_, s2 := edit.set_path(ov, {tape.Name("SINGLE")}, edit.val_string("a\x7fb"))
		testing.expect_value(tt, s2, nil)
	}); hok {
		defer tape.destroy(&hdoc)
		defer edit.destroy_commit_result(&hres)
		testing.expect_value(t, string(hres.bytes), "KEY = \"#ff0000\"\nSINGLE=\"a\\u007fb\"\n")
		expect_members(t, &hdoc, {{"KEY", "#ff0000"}, {"SINGLE", "a\x7fb"}})
	}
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
	df, is_df := duperr.(tape.Fault)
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

	for cc in ([?]struct {
		src:   string,
		opts:  check.Options,
		valid: bool,
	}{
		{"HOST=example.com\n", {}, true},
		{"HOST=\n", {}, false},
		{"HOST=ok\nEXTRA=1\n", {}, false},
		{"HOST=a\nHOST=b\n", {dups = .Refuse}, false},
	}) {
		res := dotenv.check(transmute([]u8)cc.src, &plan, .Dotenv, cc.opts)
		testing.expect_value(t, res.valid, cc.valid)
		check.result_destroy(&res)
	}
	for d in ([2]tape.Duplicates{.All, tape.Duplicates(99)}) {
		br := dotenv.check(transmute([]u8)string("HOST=a\n"), &plan, .Dotenv, {dups = d})
		testing.expect(t, !br.valid && br.err.kind == .Bad_Option && br.err.keyword == "dups")
		check.result_destroy(&br)
	}
	fr := dotenv.check(transmute([]u8)string("HOST=a\n"), &plan, .Dotenv, {format = tape.Dsv_Options{}})
	testing.expect(t, !fr.valid && fr.err.kind == .Bad_Option && fr.err.keyword == "format")
	check.result_destroy(&fr)

	// Model `load` + `model.dump_document` -> `dotenv.write` / `dotenv.write_to`.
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
	for dsrc in ([2]string{"HOST=a\nHOST=b\n", "HOST=a\nDUP=1\nDUP=2\n"}) {
		dup_loaded: App_Model
		de := dotenv.load(&m, transmute([]u8)dsrc, &dup_loaded)
		delete(dup_loaded.host)
		me, mok := de.(model.Model_Error)
		testing.expect(t, mok && me.kind == .Duplicate_Key)
	}
	bad_loaded: App_Model
	fe := dotenv.load(&m, transmute([]u8)string("HOST=a\n"), &bad_loaded, .Dotenv, nil, {format = tape.Dsv_Options{}})
	delete(bad_loaded.host)
	fme, fmok := fe.(model.Model_Error)
	testing.expect(t, fmok && fme.kind == .Bad_Option && fme.want.text == "format")

	ddoc, derr := model.dump_document(&m, &loaded)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&ddoc)
	dumped, _, werr := dotenv.write(&ddoc)
	testing.expect_value(t, werr, nil)
	defer delete(dumped)
	testing.expect_value(t, string(dumped), "HOST=db.local\n")

	expect_write_to_matches(t, &ddoc, {}, "HOST=db.local\n")
}

expect_write_to_matches :: proc(t: ^testing.T, doc: ^tape.Document, opts: write.Options, want: string, loc := #caller_location) {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 128)
	defer bytes.buffer_destroy(&buf)
	_, err := dotenv.write_to(bytes.buffer_to_stream(&buf), doc, .Dotenv, opts)
	testing.expect_value(t, err, nil, loc = loc)
	testing.expect_value(t, bytes.buffer_to_string(&buf), want, loc = loc)
}

@(test)
test_budgets_and_invalid_utf8 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string("A=1\nB=2\nC=3\nD=4\nE=5\n")

	// `budget.nodes` enforced by `validate` and `build`.
	err_nodes := dotenv.validate(src, .Dotenv, {budget = {nodes = 4}})
	en, ok_n := err_nodes.(tape.Exceeded)
	testing.expect(t, ok_n && en.kind == .Nodes)

	_, err_bnodes := dotenv.build(src, .Dotenv, {budget = {nodes = 4}})
	ebn, ok_bn := err_bnodes.(tape.Exceeded)
	testing.expect(t, ok_bn && ebn.kind == .Nodes)

	// `budget.steps` enforced by `validate` and `build`.
	err_steps := dotenv.validate(src, .Dotenv, {budget = {steps = 3}})
	es, ok_s := err_steps.(tape.Exceeded)
	testing.expect(t, ok_s && es.kind == .Steps)

	// `budget.memory` enforced by `build`.
	_, err_mem := dotenv.build(src, .Dotenv, {budget = {memory = 16}})
	em, ok_m := err_mem.(tape.Exceeded)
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
	fs, is_fs := err_strict.(tape.Fault)
	testing.expect(t, is_fs && fs.kind == .Bad_Char)

	doc_lax, err_lax := dotenv.build(bad_utf8, .Dotenv, {tolerate = {.Invalid_Utf8}})
	testing.expect_value(t, err_lax, nil)
	defer tape.destroy(&doc_lax)
	testing.expect(t, .Tolerated in doc_lax.flags)
	expect_members(t, &doc_lax, {{"BARE", "a\uFFFDb"}, {"SQ", "x\uFFFDy"}, {"BT", "p\uFFFDq"}, {"DQ", "m\n\uFFFDz"}})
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
	defer tape.destroy(&doc)

	cnt, _, lerr := tape.length(tape.Reader{doc = &doc}, tape.ROOT, context.allocator)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, cnt, N)
	expect_members(t, &doc, {{"KEY_0000", "value_0"}, {"KEY_2500", "value_2500"}, {"KEY_4999", "value_4999"}})

	// Write back all 5,000 keys and verify byte-exact equality.
	written, _, werr := dotenv.write(&doc)
	testing.expect_value(t, werr, nil)
	defer delete(written)
	testing.expect_value(t, string(written), string(raw))

	// In-place edit of 1 key out of 5,000.
	ov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
	defer dotenv.edit_destroy(&ov)
	_, serr := edit.set_path(&ov, {tape.Name("KEY_4999")}, edit.val_string("updated_last"))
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
			testing.expect_value(t, doc.nodes[tape.ROOT].kind, tape.Kind.Object)
			tape.destroy(&doc)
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
	defer tape.destroy(&rdoc)
	testing.expect_value(t, read_member(t, &rdoc, "B"), "2")

	// Editing an empty value followed by an inline comment keeps the space before `#`.
	testkit.expect_edit(t, dotenv_ops(), "KEY= # keep me\n", "KEY=filled # keep me\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e := edit.set_path(ov, {tape.Name("KEY")}, edit.val_string("filled"))
		testing.expect_value(tt, e, nil)
	})

	// Refusal of nested array value in edit.
	testkit.expect_edit_refusal(t, dotenv_ops(), "KEY= # keep me\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e := edit.set_path(ov, {tape.Name("KEY")}, edit.val_array())
		testing.expect_value(tt, e, nil)
	}, .Format_Impossible)

	// Sub-object write (`opts.node != ROOT`) from a nested JSON document.
	jdoc, jerr := json.build(transmute([]u8)string(`{"env":{"FOO":"bar","NUM":7}}`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)
	env_node, epres := tape.member(tape.Reader{doc = &jdoc}, tape.ROOT, "env")
	testing.expect_value(t, epres, tape.Presence.Found)
	sub_bytes, _, swerr := dotenv.write(&jdoc, .Dotenv, {node = env_node})
	testing.expect_value(t, swerr, nil)
	defer delete(sub_bytes)
	testing.expect_value(t, string(sub_bytes), "FOO=bar\nNUM=7\n")

	// `.Members` with non-empty path: scalar target returns `Bad_Option{"framing"}`, missing path yields 0 records.
	rp1 := dotenv.records_open(sample, .Members, .Dotenv, {}, {tape.Name("A")})
	defer tape.destroy_records(&rp1)
	out_rec: [2]tape.Record
	_ = dotenv.records_validate(&rp1, out_rec[:], mem.nil_allocator())
	bo, is_bo := rp1.err.(tape.Bad_Option)
	testing.expect(t, is_bo && bo.option == "framing")

	rp1b := dotenv.records_open(sample, .Members, .Dotenv, {budget = {memory = 16}}, {tape.Name("A")})
	defer tape.destroy_records(&rp1b)
	_ = dotenv.records_validate(&rp1b, out_rec[:])
	bo2, is_bo2 := rp1b.err.(tape.Bad_Option)
	testing.expect(t, is_bo2 && bo2.option == "framing")

	rp2 := dotenv.records_open(sample, .Members, .Dotenv, {}, {tape.Name("NOPE")})
	defer tape.destroy_records(&rp2)
	testing.expect_value(t, dotenv.records_validate(&rp2, out_rec[:]), 0)
	testing.expect_value(t, rp2.err, nil)
}

@(test)
test_edit_positional_insert_facts_and_raw_hardening :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := dotenv_ops()
	src := "A=1\nB=2\n"

	// Positional insert at index 0 preserves order via `commit_document`.
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, src, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, root_err := edit.ensure_root(ov)
		testing.expect_value(tt, root_err, nil)
		ins_h, ierr := edit.insert_member(ov, rh, 0, "FIRST", edit.val_string("0"))
		testing.expect_value(tt, ierr, nil)
		testing.expect_value(tt, edit.set_fact(ov, ins_h, .Comment, {"inserted lead"}), nil)
		testing.expect_value(tt, edit.set_fact(ov, ins_h, .Comment_Inline, {"inserted inline"}), nil)
	}); ok {
		defer tape.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "# inserted lead\nFIRST=0 # inserted inline\nA=1\nB=2\n")
		expect_members(t, &ndoc, {{"FIRST", "0"}, {"A", "1"}, {"B", "2"}})
		testing.expect(t, .Comment in ndoc.present && .Comment_Inline in ndoc.present)
	}

	// `set_raw` refuses comment, newline, leading `#`, and trailing-garbage injections.
	for raw in ([?]string{"#injected", " #injected", "val # injected comment", "val\nEVIL=1", "val\n", "val   ", "\"ok\" # injected"}) {
		br := raw
		testkit.expect_edit_refusal(t, ops, src, &br, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, p: rawptr) {
			_, serr := edit.set_path(ov, {tape.Name("A")}, edit.Edit_Value{kind = .Raw, text = (^string)(p)^})
			testing.expect_value(tt, serr, nil)
		}, .Format_Impossible)
	}

		// Valid raw fragments succeed.
	if ok_doc, ok_res, ok := testkit.run_edit_doc(t, ops, src, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, sok := edit.set_path(ov, {tape.Name("A")}, edit.Edit_Value{kind = .Raw, text = `"quoted\nval"`})
		testing.expect_value(tt, sok, nil)
	}); ok {
		defer tape.destroy(&ok_doc)
		defer edit.destroy_commit_result(&ok_res)
		testing.expect_value(t, read_member(t, &ok_doc, "A"), "quoted\nval")
	}

	// G027-F03 + R1-C3: explicit `.Style` on insert; extra `.Comment_Inline` recorded in `dropped`.
	if sdoc, sres, sok := testkit.run_edit_doc(t, ops, "A=1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		ih, _ := edit.insert_member(ov, rh, 1, "B", edit.val_string("hi"))
		testing.expect_value(tt, edit.set_style(ov, ih, .Single), nil)
		testing.expect_value(tt, edit.set_fact(ov, ih, .Comment_Inline, {"first"}), nil)
		in_node, _ := edit.get_node(ov, ih)
		v2 := make([]string, 1, ov.allocator)
		v2[0] = strings.clone("second", ov.allocator)
		append(&in_node.facts, edit.Fact_Override{kind = .Comment_Inline, values = v2, padded = true})
	}); sok {
		defer tape.destroy(&sdoc)
		defer edit.destroy_commit_result(&sres)
		testing.expect_value(t, string(sres.bytes), "A=1\nB='hi' # first\n")
		testing.expect(t, .Comment_Inline in sres.dropped)
	}

	// G027-F01 + R1-C1 + G027-F02: root comment/foot ordering, EOF point+insert, delete+reorder comment preservation.
	testkit.expect_edit(t, ops, "A=1\nB=2\n", "# hdr\nB=2\nA=1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {"hdr"}), nil)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit(t, ops, "", "# hdr\nA=1\n# ft\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {"hdr"}), nil)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment_Foot, {"ft"}), nil)
		_, _ = edit.set_path(ov, {tape.Name("A")}, edit.val_int(1))
	})
	testkit.expect_edit(t, ops, "A=", "A=1\nB=2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("A")}, edit.val_int(1))
		_, _ = edit.set_path(ov, {tape.Name("B")}, edit.val_int(2))
	})
	testkit.expect_edit(t, ops, "A=1", "A=1 # inl\nB=2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		a_at, _ := tape.member({doc = doc}, tape.ROOT, "A")
		ah, _ := edit.handle_for_base(ov, a_at)
		testing.expect_value(tt, edit.set_fact(ov, ah, .Comment_Inline, {"inl"}), nil)
		_, _ = edit.set_path(ov, {tape.Name("B")}, edit.val_int(2))
	})
	testkit.expect_edit(t, ops, "# about A\nA=1\nB=2\nC=3\n", "# about A\nC=3\nB=2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("A")}), nil)
		testing.expect_value(tt, edit.reorder(ov, rh, {2, 1}), nil)
	})
}

@(test)
test_root_comment_inline_dropped :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Root `.Comment_Inline` fact must be reported in `dropped` rather than silently lost.
	src := transmute([]u8)string("A=1\n")
	doc, err := dotenv.build(src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	ov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&ov, &doc), nil)
	defer dotenv.edit_destroy(&ov)
	rh, rerr := edit.ensure_root(&ov)
	testing.expect_value(t, rerr, nil)
	testing.expect_value(t, edit.set_fact(&ov, rh, .Comment_Inline, {"root inline"}), nil)

	mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {flags = {.Include_Root_Comments}}, context.allocator)
	testing.expect_value(t, merr, nil)
	defer tape.destroy(&mat)

	out, dropped, werr := dotenv.write(&mat)
	testing.expect_value(t, werr, nil)
	defer delete(out)
	testing.expect(t, .Comment_Inline in dropped)
	testing.expect_value(t, string(out), "A=1\n")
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

	// Fast write path allocation budget: <= 1 alloc for small docs and 5,000 keys, 0 leaks.
	small_src := transmute([]u8)string("A=1\nB=\"hello\"\nC='world'\nD=`lit`\nE=\nCOLOR=#ff0000\n")
	sdoc, serr := dotenv.build(small_src)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)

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
	defer tape.destroy(&mdoc)

	track_mixed: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track_mixed, context.allocator)
	defer mem.tracking_allocator_destroy(&track_mixed)
	ta_mixed := mem.tracking_allocator(&track_mixed)

	mw, _, mwerr := dotenv.write(&mdoc, .Dotenv, {}, ta_mixed)
	testing.expect_value(t, mwerr, nil)
	testing.expect_value(t, string(mw), mixed_str)
	delete(mw, ta_mixed)
	testing.expect_value(t, len(track_mixed.allocation_map), 0)

	expect_write_to_matches(t, &mdoc, {}, mixed_str)

	// Fast path on 5,000 keys: exactly 2 allocations (output buffer + pre-sized `Dup_Slot` table).
	b5k := strings.builder_make()
	defer strings.builder_destroy(&b5k)
	for i in 0 ..< 5000 {
		fmt.sbprintf(&b5k, "K_%04d=v_%d\n", i, i)
	}
	raw5k := transmute([]u8)strings.to_string(b5k)
	doc5k, e5k := dotenv.build(raw5k)
	testing.expect_value(t, e5k, nil)
	defer tape.destroy(&doc5k)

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
	defer tape.destroy(&nndoc)
	nnov: dotenv.Overlay
	testing.expect_value(t, dotenv.edit_init(&nnov, &nndoc), nil)
	defer dotenv.edit_destroy(&nnov)
	testing.expect_value(t, edit.del_path(&nnov, {tape.Name("A")}), nil)
	_, serr2 := edit.set_path(&nnov, {tape.Name("B")}, edit.val_string("2"))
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
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	n_slit, _ := tape.member(r, tape.ROOT, "S_LIT")
	n_slf, _ := tape.member(r, tape.ROOT, "S_LF")
	n_dlit, _ := tape.member(r, tape.ROOT, "D_LIT")
	n_dlf, _ := tape.member(r, tape.ROOT, "D_LF")
	n_braw, _ := tape.member(r, tape.ROOT, "B_RAW")

	t_slit := doc.nodes[n_slit]
	t_slf := doc.nodes[n_slf]
	t_dlit := doc.nodes[n_dlit]
	t_dlf := doc.nodes[n_dlf]
	t_braw := doc.nodes[n_braw]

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
	defer tape.destroy(&ldoc)

	lr := tape.Reader{doc = &ldoc}
	Tok_Case :: struct {
		bytes: []u8,
		tok:   tape.Token,
	}
	n_pl, _ := tape.member(lr, tape.ROOT, "PL")
	n_dl, _ := tape.member(lr, tape.ROOT, "DL")
	n_de, _ := tape.member(lr, tape.ROOT, "DE")
	n_r1, _ := tape.member(lr, tape.ROOT, "R1")
	n_r2, _ := tape.member(lr, tape.ROOT, "R2")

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
	testing.expect_value(t, f.key_hash(src, {lo = 999, n = 1}, 42), tape.text_hash(nil, 42))
}

@(test)
test_edit_inline_comment_dups_and_cross_format :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Helper verifying `commit` and `commit_document` agree 100% with fresh `dotenv.build(res.bytes)` and preserve `# comment`.
	check_edit_case :: proc(t: ^testing.T, base_src: string, val: edit.Edit_Value, want_val: string, loc := #caller_location) {
		ops := dotenv_ops()
		v := val
		set_key :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, p: rawptr) {
			_, s := edit.set_path(ov, {tape.Name("KEY")}, (^edit.Edit_Value)(p)^)
			testing.expect_value(tt, s, nil)
		}
		res_c, ok1 := testkit.run_edit(t, ops, base_src, &v, set_key, loc = loc)
		if !ok1 {
			return
		}
		defer edit.destroy_commit_result(&res_c)
		cdoc, res_cd, ok2 := testkit.run_edit_doc(t, ops, base_src, &v, set_key, loc = loc)
		if !ok2 {
			return
		}
		defer tape.destroy(&cdoc)
		defer edit.destroy_commit_result(&res_cd)

		testing.expect_value(t, string(res_cd.bytes), string(res_c.bytes), loc = loc)

		rebuilt, rerr := dotenv.build(res_cd.bytes)
		testing.expect_value(t, rerr, nil, loc = loc)
		defer tape.destroy(&rebuilt)

		testing.expect_value(t, read_member(t, &cdoc, "KEY", loc), want_val, loc = loc)
		testing.expect_value(t, read_member(t, &rebuilt, "KEY", loc), want_val, loc = loc)

		nc, _ := tape.member(tape.Reader{doc = &cdoc}, tape.ROOT, "KEY")
		nr, _ := tape.member(tape.Reader{doc = &rebuilt}, tape.ROOT, "KEY")
		testing.expect_value(t, tape.style(&cdoc, nc), tape.style(&rebuilt, nr), loc = loc)

		// `# comment` inline comment must be preserved on BOTH `commit_document` and rebuilt doc.
		c_facts, r_facts := tape.facts_of(&cdoc, nc), tape.facts_of(&rebuilt, nr)
		testing.expect_value(t, len(c_facts), 1, loc = loc)
		testing.expect_value(t, len(r_facts), 1, loc = loc)
		if len(c_facts) == 1 && len(r_facts) == 1 {
			testing.expect_value(t, c_facts[0].kind, tape.Fact_Kind.Comment_Inline, loc = loc)
			testing.expect_value(t, r_facts[0].kind, tape.Fact_Kind.Comment_Inline, loc = loc)
			testing.expect_value(t, string(tape.fact_body(&cdoc, c_facts[0])), " comment", loc = loc)
			testing.expect_value(t, string(tape.fact_body(&rebuilt, r_facts[0])), " comment", loc = loc)
		}
	}

	// `KEY="old"# comment\n` edited to 42, "", null, and "it's", plus `KEY='old'# comment\n` edited to "it's" (falls back to bare).
	for ec in ([?]struct {
		src:  string,
		val:  edit.Edit_Value,
		want: string,
	}{
		{"KEY=\"old\"# comment\n", edit.val_int(42), "42"},
		{"KEY=\"old\"# comment\n", edit.val_string(""), ""},
		{"KEY=\"old\"# comment\n", edit.val_null(), ""},
		{"KEY=\"old\"# comment\n", edit.val_string("it's"), "it's"},
		{"KEY='old'# comment\n", edit.val_string("it's"), "it's"},
	}) {
		check_edit_case(t, ec.src, ec.val, ec.want)
	}

	ops := dotenv_ops()
	dup_src := "export A=1\nB=2\nA=3\n"

	// Deleting a duplicate key in `A=1\nB=2\nA=3\n` must NOT resurrect `A=1` and must preserve `B=2`.
	if del_doc, del_res, ok := testkit.run_edit_doc(t, ops, dup_src, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("A")}), nil)
	}); ok {
		defer tape.destroy(&del_doc)
		defer edit.destroy_commit_result(&del_res)
		testing.expect_value(t, string(del_res.bytes), "B=2\n")
		_, a_del_pres := tape.member(tape.Reader{doc = &del_doc}, tape.ROOT, "A")
		testing.expect_value(t, a_del_pres, tape.Presence.Missing)
		testing.expect_value(t, read_member(t, &del_doc, "B"), "2")
	}

	// Renaming a duplicate key in `A=1\nB=2\nA=3\n` must NOT resurrect `A=1` and must preserve `B=2` and `C=3`.
	ren_mutate :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		ren_root, rroot_err := edit.ensure_root(ov)
		testing.expect_value(tt, rroot_err, nil)
		testing.expect_value(tt, edit.rename_member(ov, ren_root, "A", "C"), nil)
	}
	if ren_c, ok1 := testkit.run_edit(t, ops, dup_src, ren_mutate); ok1 {
		defer edit.destroy_commit_result(&ren_c)
		if ren_doc, ren_res, ok2 := testkit.run_edit_doc(t, ops, dup_src, ren_mutate); ok2 {
			defer tape.destroy(&ren_doc)
			defer edit.destroy_commit_result(&ren_res)
			testing.expect_value(t, string(ren_res.bytes), string(ren_c.bytes))
			_, a_ren_pres := tape.member(tape.Reader{doc = &ren_doc}, tape.ROOT, "A")
			testing.expect_value(t, a_ren_pres, tape.Presence.Missing)
			expect_members(t, &ren_doc, {{"B", "2"}, {"C", "3"}})
		}
	}

	// Cross-format `dotenv.commit` on a JSON base document falls back cleanly to valid dotenv (never splices into JSON).
	json_to_dotenv := testkit.Edit_Ops{
		build = proc(_: rawptr, src: []u8, a: mem.Allocator) -> (tape.Document, tape.Error) {
			return json.build(src, .Json, {}, a)
		},
		commit_document = ops.commit_document,
	}
	if j_cdoc, j_res, ok := testkit.run_edit_doc(t, json_to_dotenv, `{"HOST":"localhost","PORT":8080}`, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, jset_err := edit.set_path(ov, {tape.Name("HOST")}, edit.val_string("db.internal"))
		testing.expect_value(tt, jset_err, nil)
	}); ok {
		defer tape.destroy(&j_cdoc)
		defer edit.destroy_commit_result(&j_res)
		testing.expect_value(t, dotenv.validate(j_res.bytes), nil)
		testing.expect_value(t, string(j_res.bytes), "HOST=db.internal\nPORT=8080\n")
		expect_members(t, &j_cdoc, {{"HOST", "db.internal"}, {"PORT", "8080"}})
	}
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
	defer tape.destroy(&doc)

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
		for sub in ([?]string{
			"A_BARE_TAB=\"x\\ty\"\n",
			"C_BARE_DEL=\"x\\u007fy\"\n",
			"D_DBL_TAB=\"x\\ty\"\n",
			"F_DBL_DEL=\"x\\u007fy\"\n",
			"G_SGL_TAB='x\ty'\n",
			"H_SGL_DEL=\"x\\u007fy\"\n",
			"J_BT_DEL=\"x\\u007fy\"\n",
		}) {
			testing.expect(t, strings.contains(string(fast_b), sub))
		}

		// Verify round-trip parses back identically.
		rt, rterr := dotenv.build(fast_b)
		testing.expect_value(t, rterr, nil)
		expect_members(t, &rt, {
			{"A_BARE_TAB", "x\ty"},
			{"C_BARE_DEL", "x\x7fy"},
			{"F_DBL_DEL", "x\x7fy"},
			{"G_SGL_TAB", "x\ty"},
			{"H_SGL_DEL", "x\x7fy"},
		})
		tape.destroy(&rt)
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

	// 3. `.Key`-attached comments and value `.Comment_Foot` are reported in `dropped` under BOTH `!opts.sort_keys` and `opts.sort_keys`.
	ksrc := transmute([]u8)string("A1#keylead#keyinl#vallead#valfoot")
	knodes := [3]tape.Node{
		{kind = .Object, role = .Value, lo = 0, n = 3},
		{kind = .String, role = .Key, lo = 0, n = 1, spelling = tape.SPELLING_ASCII},
		{kind = .String, role = .Value, lo = 1, n = 1, spelling = tape.SPELLING_ASCII},
	}
	kfacts := [4]tape.Fact{
		{node = 1, kind = .Comment, lo = 2, n = 8, spelling = tape.fact_spelling(1, 0)},
		{node = 1, kind = .Comment_Inline, lo = 10, n = 7, spelling = tape.fact_spelling(1, 0)},
		{node = 2, kind = .Comment, lo = 17, n = 8, spelling = tape.fact_spelling(1, 0)},
		{node = 2, kind = .Comment_Foot, lo = 25, n = 8, spelling = tape.fact_spelling(1, 0)},
	}
	kdoc := tape.Document{
		src     = ksrc,
		nodes   = knodes[:],
		facts   = kfacts[:],
		present = {.Comment, .Comment_Inline, .Comment_Foot},
		format  = dotenv.as(.Dotenv),
	}
	for sorted in ([2]bool{false, true}) {
		out_k, dropped_k, kerr := dotenv.write(&kdoc, .Dotenv, {sort_keys = sorted})
		testing.expect_value(t, kerr, nil)
		defer delete(out_k)
		testing.expect(t, .Comment in dropped_k && .Comment_Inline in dropped_k && .Comment_Foot in dropped_k)
		testing.expect_value(t, string(out_k), "# vallead\nA=1\n")
	}
}

@(test)
test_dotenv_bom_root_comment_and_utf8_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	ops := dotenv_ops()

	// 1. Root `.Comment` inserts AFTER leading UTF-8 BOM (never before `\xEF\xBB\xBF`).
	testkit.expect_edit(t, ops, "\xEF\xBB\xBFA=1\nB=2\n", "\xEF\xBB\xBF# header\nA=1\nB=2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, herr := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, herr, nil)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {"header"}), nil)
	})

	// 2. Invalid UTF-8 in comment text is rejected cleanly with `.Fact_No_Place`.
	testkit.expect_edit_refusal(t, ops, "A=1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		bad := [2]u8{0xFF, 0xFE}
		rh, herr := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, herr, nil)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {string(bad[:])}), nil)
	}, .Format_Impossible, .Fact_No_Place)
}

@(test)
test_edit_duplicate_key_value_add_and_delete_preserve_export :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := dotenv_ops()
	src := "# top\nexport A=1\nA=2\nB=\"x\" # inline\n"

	Edit_Case :: struct {
		src, want: string,
		mutate:    testkit.Edit_Mutate_Proc,
	}
	for tc in ([?]Edit_Case{
		// A value edit targets the last duplicate and leaves the earlier `export A=1` untouched.
		{src, "# top\nexport A=1\nA=3\nB=\"x\" # inline\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("A")}, edit.val_int(3))
			testing.expect_value(tt, serr, nil)
		}},
		// Adding a key keeps all duplicates and the leading comment.
		{src, "# top\nexport A=1\nA=2\nB=\"x\" # inline\nC=3\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("C")}, edit.val_int(3))
			testing.expect_value(tt, serr, nil)
		}},
		// Comment fact edit on a duplicated key attaches to the targeted (last) occurrence, not the first.
		{"A=1\nB=2\nA=3\n", "A=1\nB=2\n# for last A\nA=3\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			_, rerr := edit.ensure_root(ov)
			testing.expect_value(tt, rerr, nil)
			a_at, a_p := tape.member({doc = doc}, tape.ROOT, "A")
			testing.expect_value(tt, a_p, tape.Presence.Found)
			ah, aerr := edit.handle_for_base(ov, a_at)
			testing.expect_value(tt, aerr, nil)
			testing.expect_value(tt, edit.set_fact(ov, ah, .Comment, {"for last A"}), nil)
		}},
	}) {
		testkit.expect_edit(t, ops, tc.src, tc.want, tc.mutate)
	}
}

@(test)
test_dotenv_export_write_duplicate_append_reorder_and_reflow_gate :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := dotenv_ops()

	// 1. Appending to `# header comment\nexport A=1\nexport B=2\nA=3\n` keeps `A=1`, `# header comment`, and `export ` verbatim.
	{
		src := "# header comment\nexport A=1\nexport B=2\nA=3\n"
		want := "# header comment\nexport A=1\nexport B=2\nA=3\nC=4\n"
		testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("C")}, edit.val_int(4))
			testing.expect_value(tt, serr, nil)
		})
	}

	// 2. `dotenv.write` (fast, general, sorted) and `--reflow` preserve `export ` prefixes.
	{
		src := transmute([]u8)string("export B=2\nexport A=1\nC=3\nA=4\n")
		doc, err := dotenv.build(src)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		fast_out, _, fwerr := dotenv.write(&doc)
		testing.expect_value(t, fwerr, nil)
		defer delete(fast_out)
		testing.expect_value(t, string(fast_out), string(src))

		sort_out, _, swerr := dotenv.write(&doc, .Dotenv, {sort_keys = true})
		testing.expect_value(t, swerr, nil)
		defer delete(sort_out)
		testing.expect_value(t, string(sort_out), "export A=1\nA=4\nexport B=2\nC=3\n")

		testkit.expect_edit(t, ops, string(src), "export B=2\nexport A=4\nC=3\nD=4\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("D")}, edit.val_int(4))
			testing.expect_value(tt, serr, nil)
		}, {reflow = true})
	}

	// 3. Surgical `edit.Move` line reordering preserves `export `, comments, quotes, and inner edits.
	{
		src := "# header\n\n# about A\nexport A='1'\nB=2 # inline B\n"
		want := "# header\n\nB=2 # inline B\n# about A\nexport A='1'\n"
		testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, herr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
		})
	}

	// 4. Reordering with duplicate keys refuses `.Layout_Reflow_Needed` unless `reflow = true`.
	{
		src := "A=1\nA=2\nB=3\n"
		reord := proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, herr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
		}
		testkit.expect_edit_refusal(t, ops, src, reord, .Layout_Conflict, .Layout_Reflow_Needed)
		testkit.expect_edit(t, ops, src, "B=3\nA=2\n", reord, {reflow = true})
	}

	// 5. Reordering an unterminated EOF empty-value or inline-comment entry retains its value/comment.
	{
		testkit.expect_edit(t, ops, "A=1\nB=", "B=2\nA=1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("B")}, edit.val_int(2))
			testing.expect_value(tt, serr, nil)
			rh, herr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
		})
		testkit.expect_edit(t, ops, "A=1\nB=", "B=2 # note\nA=1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			bh, serr := edit.set_path(ov, {tape.Name("B")}, edit.val_int(2))
			testing.expect_value(tt, serr, nil)
			testing.expect_value(tt, edit.set_fact(ov, bh, .Comment_Inline, {"note"}), nil)
			rh, herr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
		})
	}
}

@(test)
dotenv_edit_bad_reorder_refused_and_model_node_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := dotenv_ops()
	testkit.expect_edit_refusal(t, ops, "A=1\nB=2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {0, 0}), nil)
	}, .Format_Impossible, .Bad_Order)

	Cfg :: struct { a: string `stury:"A"` }
	m, cerr := model.compile(nil, Cfg)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)
	out: Cfg
	lerr := dotenv.load(&m, transmute([]u8)string("A=1\nU1=2\nU2=3\nU3=4\nU4=5\n"), &out, .Dotenv, nil, {budget = {nodes = 4}})
	defer model.error_destroy(lerr)
	te, is_te := lerr.(tape.Error)
	exc: tape.Exceeded
	is_exc := false
	if is_te { exc, is_exc = te.(tape.Exceeded) }
	testing.expectf(t, is_exc && exc.kind == .Nodes, "expected Exceeded.Nodes on skipped unknown fields, got %v", lerr)
}

@(test)
dotenv_double_lax_trailing_backslash_preserved :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`abc\`)
	sp := tape.SPELLING_QUOTED | tape.text_style_bits(.Double) | tape.SPELLING_DECODE | tape.SPELLING_LAX
	doc := tape.Document{
		src    = src,
		nodes  = {tape.Node{lo = 0, n = u32(len(src)), kind = .String, role = .Value, spelling = sp}},
		format = dotenv.as(.Dotenv),
	}
	buf: [16]u8
	got, ok := tape.node_text(&doc, doc.nodes[0], buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, got, `abc\`)

	plain_src := transmute([]u8)string(`abc\`)
	plain_tok := tape.Node{lo = 0, n = u32(len(plain_src)), kind = .String, role = .Value}
	testing.expect(t, doc.format.same_text(src, doc.nodes[0], plain_src, plain_tok))
	testing.expect_value(t, doc.format.key_hash(src, doc.nodes[0], 0), doc.format.key_hash(plain_src, plain_tok, 0))
}

@(test)
dotenv_truncated_high_surrogate_escape :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		src:  string,
		kind: tape.Fault_Kind,
		at:   u64,
	}
	cases := [?]Case{
		{"g=\"\x00\\uD800", .Truncated, 10},
		{"g=\"\\uD800", .Truncated, 9},
		{"g=\"\\uD800\\", .Truncated, 10},
		{"g=\"\\uD800\\u", .Truncated, 11},
		{"g=\"\\uD800\\uDC", .Truncated, 13},
		{"g=\"\\uD800x\"", .Bad_Escape, 3},
		{"g=\"\\uD800\\x\"", .Bad_Escape, 3},
	}
	for c in cases {
		err := dotenv.validate(transmute([]u8)c.src)
		f, is_f := err.(tape.Fault)
		testing.expectf(t, is_f && f.kind == c.kind && f.at == c.at, "src=%q got=%v want=(%v,%d)", c.src, err, c.kind, c.at)
	}
}
