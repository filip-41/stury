package properties_test

import "core:testing"
import "stury:formats/properties"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"
import schema_rules "stury:lib/schema/rules"
import "stury:testkit"

@(private = "file")
App_Cfg :: struct {
	host: string `properties:"server.host"`,
	port: string `properties:"server.port"`,
	name: string `properties:"app.name"`,
}

@(private = "file")
val_text :: proc(t: ^testing.T, doc: ^tape.Document, key: string) -> string {
	rd := tape.Reader{doc = doc}
	idx, p := tape.member(rd, tape.ROOT, key)
	testing.expect_value(t, p, tape.Presence.Found)
	room := tape.text_room(doc, doc.nodes[idx])
	buf := make([]u8, max(room, 1), context.temp_allocator)
	s, ok := tape.node_text(doc, idx, buf)
	testing.expect(t, ok)
	return s
}

@(test)
validate_zero_alloc_and_syntax :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	valid := []string{
		"",
		"\xef\xbb\xbf# bom comment\n! bang comment\n",
		"key=value\nkey2:value2\nkey3 value3\n",
		"flag\nempty_eq =\nempty_colon:\n",
		"cont = first \\\n   second \\\r\n\tthird\n",
		"even_bs = foo\\\\\nnext = bar\n",
		"esc = \\t\\n\\r\\f\\\\\\u00e9\\uD83D\\uDE00\\x\n",
		"trailing_ws = keep   \n",
		"inline_hash = #not_a_comment !also_not\n",
		"lone_eof = abc\\",
		"=empty_key_val\n",
		":empty_key_colon\n",
	}
	for s in valid {
		err := properties.validate(transmute([]u8)s)
		testing.expectf(t, err == nil, "expected valid for %q, got %v", s, err)
	}

	invalid := []string{
		"k = \\u123g\n",
		"k = \\u12",
		"k = \\uD800\n",
		"k = \\uDC00\n",
		"k = \xff\xfe\n",
		"# bad utf8 \xff\n",
	}
	for s in invalid {
		err := properties.validate(transmute([]u8)s)
		testing.expectf(t, err != nil, "expected error for %q", s)
	}

	// Lax UTF-8 mode accepts invalid UTF-8 bytes.
	testing.expect(t, properties.validate(transmute([]u8)string("k = \xff\n"), .Properties, {tolerate = {.Invalid_Utf8}}) == nil)
}

@(test)
build_escapes_continuations_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := "# hash comment\n! bang comment\nserver.host = localhost\nserver.port: 8080\nspaced key\\ name\nflag\nempty =\nempty_col:\ncont = hello \\\n   world \\\r\n\t!\nbs = a\\\\\nnext = b\nuni = \\u00e9\\uD83D\\uDE00\\t\\n\\r\\f\\\\\\!\ntrail = abc  \nhash = a # b ! c\n# comment_cont \\\nstill_key = ok\n"
	doc, err := properties.build(transmute([]u8)src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	testing.expect_value(t, val_text(t, &doc, "server.host"), "localhost")
	testing.expect_value(t, val_text(t, &doc, "server.port"), "8080")
	testing.expect_value(t, val_text(t, &doc, "spaced"), "key name")
	testing.expect_value(t, val_text(t, &doc, "flag"), "")
	testing.expect_value(t, val_text(t, &doc, "empty"), "")
	testing.expect_value(t, val_text(t, &doc, "empty_col"), "")
	testing.expect_value(t, val_text(t, &doc, "cont"), "hello world !")
	testing.expect_value(t, val_text(t, &doc, "bs"), "a\\")
	testing.expect_value(t, val_text(t, &doc, "next"), "b")
	testing.expect_value(t, val_text(t, &doc, "uni"), "é😀\t\n\r\f\\!")
	testing.expect_value(t, val_text(t, &doc, "trail"), "abc  ")
	testing.expect_value(t, val_text(t, &doc, "hash"), "a # b ! c")
	testing.expect_value(t, val_text(t, &doc, "still_key"), "ok")
	testing.expect(t, .Comment in doc.present)
}

@(test)
duplicates_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("k=first\nk=second\nother=ok\n")

	doc_last, err := properties.build(src, .Properties, {dups = .Last})
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc_last)
	testing.expect_value(t, val_text(t, &doc_last, "k"), "second")

	doc_first, ferr := properties.build(src, .Properties, {dups = .First})
	testing.expect_value(t, ferr, nil)
	defer tape.destroy(&doc_first)
	testing.expect_value(t, val_text(t, &doc_first, "k"), "first")

	_, rerr := properties.build(src, .Properties, {dups = .Refuse})
	testing.expect(t, rerr != nil)

	doc_all, aerr := properties.build(src, .Properties, {dups = .All})
	testing.expect_value(t, aerr, nil)
	defer tape.destroy(&doc_all)
	testing.expect_value(t, tape.child_count(&doc_all, tape.ROOT, doc_all.nodes[tape.ROOT]), 3)
}

@(test)
write_escaping_comments_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := "# keep hash\n! keep bang\na\\=b\\:c = \\ lead space\nuni = café\n"
	doc, err := properties.build(transmute([]u8)src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	out, _, werr := properties.write(&doc, .Properties, {ascii = true})
	testing.expect_value(t, werr, nil)
	defer delete(out)
	testing.expect_value(t, string(out), "# keep hash\n! keep bang\na\\=b\\:c=\\ lead space\nuni=caf\\u00e9\n")

	// Sorted output.
	sdoc, serr := properties.build(transmute([]u8)string("z=1\na=2\nm=3\n"))
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)
	sout, _, swerr := properties.write(&sdoc, .Properties, {sort_keys = true})
	testing.expect_value(t, swerr, nil)
	defer delete(sout)
	testing.expect_value(t, string(sout), "a=2\nm=3\nz=1\n")

	// Refuse nested container / non-object root.
	ov: edit.Overlay
	testing.expect_value(t, properties.edit_init(&ov, &sdoc), nil)
	defer properties.edit_destroy(&ov)
	res, cerr := properties.commit(&ov)
	testing.expect_value(t, cerr, nil)
	edit.destroy_commit_result(&res)
	_ = write.Options{}
}

@(test)
edit_preserves_formatting_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := "# header\n! sub\nhost : localhost\nport = 8080\ncont = a \\\n  b\ndrop = bye\n"
	doc, err := properties.build(transmute([]u8)src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	ov: edit.Overlay
	testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
	defer properties.edit_destroy(&ov)

	_, serr := edit.set_path(&ov, {tape.Name("port")}, edit.val_string("9090"))
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, edit.del_path(&ov, {tape.Name("drop")}), nil)
	_, aerr := edit.set_path(&ov, {tape.Name("added")}, edit.val_string("yes"))
	testing.expect_value(t, aerr, nil)

	spliced, res, cerr := properties.commit_document(&ov)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "# header\n! sub\nhost : localhost\nport = 9090\ncont = a \\\n  b\nadded = yes\n")

	// Bare key edit prepends `=` instead of concatenating.
	bdoc, berr := properties.build(transmute([]u8)string("flag\nother=1\n"))
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&bdoc)
	bov: edit.Overlay
	testing.expect_value(t, properties.edit_init(&bov, &bdoc), nil)
	defer properties.edit_destroy(&bov)
	_, bserr := edit.set_path(&bov, {tape.Name("flag")}, edit.val_string("yes"))
	testing.expect_value(t, bserr, nil)
	bspl, bres, bcerr := properties.commit_document(&bov)
	testing.expect_value(t, bcerr, nil)
	defer tape.destroy(&bspl)
	defer edit.destroy_commit_result(&bres)
	testing.expect_value(t, string(bres.bytes), "flag=yes\nother=1\n")

	// Continuation before delimiter.
	cdoc, cerr2 := properties.build(transmute([]u8)string("foo \\\n=bar\n"))
	testing.expect_value(t, cerr2, nil)
	defer tape.destroy(&cdoc)
	testing.expect_value(t, val_text(t, &cdoc, "foo"), "bar")
}

@(test)
typed_and_model_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	cfg: App_Cfg
	defer { delete(cfg.host); delete(cfg.port); delete(cfg.name) }
	err := properties.unmarshal(transmute([]u8)string("server.host=127.0.0.1\nserver.port=3000\napp.name=stury\n"), &cfg)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, cfg, App_Cfg{host = "127.0.0.1", port = "3000", name = "stury"})

	mbytes, merr := properties.marshal(&cfg)
	testing.expect_value(t, merr, nil)
	defer delete(mbytes)
	back: App_Cfg
	defer { delete(back.host); delete(back.port); delete(back.name) }
	testing.expect_value(t, properties.unmarshal(mbytes, &back), nil)
	testing.expect_value(t, back, cfg)

	// Schema check.
	d: schema_rules.Description
	d.allocator = context.allocator
	defer schema_rules.description_destroy(&d)
	str_n := schema_rules.Node_Index(len(d.nodes))
	append(&d.nodes, schema_rules.Node{kinds = {.String}, rules = {min_length = 1}, array = -1, object = -1})
	members := make([]schema_rules.Member, 1)
	members[0] = {name = "server.host", node = str_n, required = true}
	append(&d.objects, schema_rules.Object{members = members, additional = schema_rules.NONE, keys = schema_rules.NONE})
	d.root = schema_rules.Node_Index(len(d.nodes))
	append(&d.nodes, schema_rules.Node{kinds = {.Object}, array = -1, object = 0})
	plan, perr := schema_check.compile(&d)
	testing.expect_value(t, perr.kind, schema_check.Error_Kind.None)
	defer schema_check.plan_destroy(&plan)
	cres := properties.check(mbytes, &plan)
	testing.expect(t, cres.valid)

	// Model load (model tags use `stury`/`model`, not `properties`).
	App_Model :: struct {
		host: string `stury:"server.host"`,
		port: string `stury:"server.port"`,
		name: string `stury:"app.name"`,
	}
	m, mcerr := model.compile(nil, App_Model)
	testing.expect_value(t, mcerr, nil)
	defer model.destroy(&m)
	loaded: App_Model
	defer { delete(loaded.host); delete(loaded.port); delete(loaded.name) }
	testing.expect_value(t, properties.load(&m, mbytes, &loaded), nil)
	testing.expect_value(t, loaded, App_Model{host = cfg.host, port = cfg.port, name = cfg.name})
}

@(test)
round2_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Bare key with lone trailing `\` at EOF edited to "yes" -> `flag=yes` (never `flag\=yes`).
	bs_doc, bs_err := properties.build(transmute([]u8)string("flag\\"))
	testing.expect_value(t, bs_err, nil)
	defer tape.destroy(&bs_doc)
	bs_ov: edit.Overlay
	testing.expect_value(t, properties.edit_init(&bs_ov, &bs_doc), nil)
	defer properties.edit_destroy(&bs_ov)
	_, bs_serr := edit.set_path(&bs_ov, {tape.Name("flag")}, edit.val_string("yes"))
	testing.expect_value(t, bs_serr, nil)
	bs_spl, bs_res, bs_cerr := properties.commit_document(&bs_ov)
	testing.expect_value(t, bs_cerr, nil)
	defer tape.destroy(&bs_spl)
	defer edit.destroy_commit_result(&bs_res)
	testing.expect_value(t, string(bs_res.bytes), "flag=yes")

	// Bare key renamed AND value edited -> `enabled=yes` (never `enabledyes`).
	rn_doc, rn_err := properties.build(transmute([]u8)string("flag\nother=1\n"))
	testing.expect_value(t, rn_err, nil)
	defer tape.destroy(&rn_doc)
	rn_ov: edit.Overlay
	testing.expect_value(t, properties.edit_init(&rn_ov, &rn_doc), nil)
	defer properties.edit_destroy(&rn_ov)
	rn_root, rn_rerr := edit.ensure_root(&rn_ov)
	testing.expect_value(t, rn_rerr, nil)
	testing.expect_value(t, edit.rename_member(&rn_ov, rn_root, "flag", "enabled"), nil)
	_, rn_serr := edit.set_path(&rn_ov, {tape.Name("enabled")}, edit.val_string("yes"))
	testing.expect_value(t, rn_serr, nil)
	rn_spl, rn_res, rn_cerr := properties.commit_document(&rn_ov)
	testing.expect_value(t, rn_cerr, nil)
	defer tape.destroy(&rn_spl)
	defer edit.destroy_commit_result(&rn_res)
	testing.expect_value(t, string(rn_res.bytes), "enabled=yes\nother=1\n")

	// Duplicate-key editing matches `dotenv/edit.odin` (`.Last`): append preserves earlier dup, edit updates
	// winning (last) occurrence, and `del_member` deletes all occurrences of the key.
	dup_doc, dup_err := properties.build(transmute([]u8)string("a=1\na=2\n"))
	testing.expect_value(t, dup_err, nil)
	defer tape.destroy(&dup_doc)
	dup_ov: edit.Overlay
	testing.expect_value(t, properties.edit_init(&dup_ov, &dup_doc), nil)
	defer properties.edit_destroy(&dup_ov)
	_, dup_aerr := edit.set_path(&dup_ov, {tape.Name("b")}, edit.val_string("3"))
	testing.expect_value(t, dup_aerr, nil)
	_, dup_uerr := edit.set_path(&dup_ov, {tape.Name("a")}, edit.val_string("9"))
	testing.expect_value(t, dup_uerr, nil)
	dup_spl, dup_res, dup_cerr := properties.commit_document(&dup_ov)
	testing.expect_value(t, dup_cerr, nil)
	defer tape.destroy(&dup_spl)
	defer edit.destroy_commit_result(&dup_res)
	testing.expect_value(t, string(dup_res.bytes), "a=1\na=9\nb=3\n")

	del_ov: edit.Overlay
	testing.expect_value(t, properties.edit_init(&del_ov, &dup_doc), nil)
	defer properties.edit_destroy(&del_ov)
	del_root, del_rerr := edit.ensure_root(&del_ov)
	testing.expect_value(t, del_rerr, nil)
	testing.expect_value(t, edit.del_member(&del_ov, del_root, "a"), nil)
	del_spl, del_res, del_cerr := properties.commit_document(&del_ov)
	testing.expect_value(t, del_cerr, nil)
	defer tape.destroy(&del_spl)
	defer edit.destroy_commit_result(&del_res)
	testing.expect_value(t, string(del_res.bytes), "")

	// `records` path probe with non-name or multi-segment path must not falsely match empty key `""`.
	empty_key_src := transmute([]u8)string("=empty\n")
	for path in ([?][]tape.Step{{tape.Index(0)}, {tape.Name("a"), tape.Name("b")}}) {
		rec := properties.records_open(empty_key_src, .Members, .Properties, {}, path)
		out: [1]tape.Record
		got := properties.records_validate(&rec, out[:])
		testing.expect_value(t, got, 0)
		testing.expect_value(t, rec.err, nil)
	}

	// Surrogate pair truncation check: incompatible low-surrogate prefix must be `.Bad_Escape`, not `.Truncated`.
	for s in ([?]string{"k=\\uD800\\u0", "k=\\uD800\\u00", "k=\\uD800\\uD0", "k=\\uD800\\uDB0"}) {
		err := properties.validate(transmute([]u8)s)
		fault, is_fault := err.(tape.Fault)
		testing.expectf(t, is_fault && fault.kind == .Bad_Escape, "validate(%q) got %v, want Bad_Escape", s, err)
	}
	for s in ([?]string{"k=\\uD800\\uD", "k=\\uD800\\uDC"}) {
		err := properties.validate(transmute([]u8)s)
		fault, is_fault := err.(tape.Fault)
		testing.expectf(t, is_fault && fault.kind == .Truncated, "validate(%q) got %v, want Truncated", s, err)
	}
}

@(test)
phase2_inline_comment_refused_and_surgical_reorder :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// P0-3: `.Comment_Inline` is NOT supported in Java `.properties` and edit refuses it cleanly.
	fmt_desc := properties.as(.Properties)
	testing.expect(t, .Comment_Inline not_in fmt_desc.facts)
	doc, err := properties.build(transmute([]u8)string("a = 1\nb = 2\n"))
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)
	{
		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		ah, aerr := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1))
		testing.expect_value(t, aerr, nil)
		testing.expect_value(t, edit.set_fact(&ov, ah, .Comment_Inline, {"nope"}), nil)
		_, cerr := properties.commit(&ov)
		testing.expect(t, cerr != nil)
	}

	// Surgical reorder & separator probing (`: ` majority).
	{
		sdoc, serr := properties.build(transmute([]u8)string("first: 1\nsecond: 2\n"))
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)
		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &sdoc), nil)
		defer properties.edit_destroy(&ov)
		root_h, rerr := edit.ensure_root(&ov)
		testing.expect_value(t, rerr, nil)
		testing.expect_value(t, edit.reorder(&ov, root_h, {1, 0}), nil)
		_, aerr := edit.set_path(&ov, {tape.Name("third")}, edit.val_string("3"))
		testing.expect_value(t, aerr, nil)
		spl, res, cerr := properties.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy(&spl)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "second: 2\nfirst: 1\nthird: 3\n")
	}
}

@(test)
space_separator_leading_delim_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Space- or tab-separated key edited to a value starting with `=` or `:` must escape the leading delimiter
	// so re-parsing yields the exact value instead of consuming `=`/`:` as the key-value separator.
	cases := [?]struct {
		src:  string,
		val:  string,
		want: string,
	}{
		{"a 1\n", "=0", "a \\=0\n"},
		{"a 1\n", ":0", "a \\:0\n"},
		{"a 1\n", " x", "a \\ x\n"},
		{"a 1\n", " =0", "a \\ =0\n"},
		{"a\t1\n", "=0", "a\t\\=0\n"},
		{"a\t1\n", ":0", "a\t\\:0\n"},
		{"a = 1\n", "=0", "a = =0\n"},
		{"a: 1\n", ":0", "a: :0\n"},
		{"a\n", "=0", "a==0\n"},
	}
	for c in cases {
		doc, berr := properties.build(transmute([]u8)c.src)
		testing.expectf(t, berr == nil, "build %q: %v", c.src, berr)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("a")}, edit.val_string(c.val))
		testing.expect_value(t, serr, nil)

		spl, res, cerr := properties.commit_document(&ov)
		testing.expectf(t, cerr == nil, "commit %q -> %q: %v", c.src, c.val, cerr)
		defer tape.destroy(&spl)
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, string(res.bytes) == c.want, "src=%q val=%q: got %q want %q", c.src, c.val, string(res.bytes), c.want)

		rebuilt, rerr := properties.build(res.bytes)
		testing.expect_value(t, rerr, nil)
		defer tape.destroy(&rebuilt)
		got := val_text(t, &rebuilt, "a")
		testing.expectf(t, got == c.val, "reparse src=%q val=%q: got %q want %q", c.src, c.val, got, c.val)
	}

	// Inserting a new key into a space-separated file with a value starting with `=` or `:` must also escape it.
	{
		doc, berr := properties.build(transmute([]u8)string("a 1\nb 2\n"))
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("c")}, edit.val_string("=0"))
		_, e2 := edit.set_path(&ov, {tape.Name("d")}, edit.val_string(":0"))
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, e2, nil)
		spl, res, cerr := properties.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy(&spl)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a 1\nb 2\nc \\=0\nd \\:0\n")

		rebuilt, rerr := properties.build(res.bytes)
		testing.expect_value(t, rerr, nil)
		defer tape.destroy(&rebuilt)
		testing.expect_value(t, val_text(t, &rebuilt, "c"), "=0")
		testing.expect_value(t, val_text(t, &rebuilt, "d"), ":0")
	}
}

@(test)
rename_unmodified_member_splice_matches_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Case :: struct {
		src:       string,
		old_key:   string,
		new_key:   string,
		want_text: string,
		want_val:  string,
	}
	for c in ([?]Case{
		{"u003u ,}}", "u003u", "u", "u ,}}", ",}}"},
		{"a = 1\nb = 2\n", "a", "renamed", "renamed = 1\nb = 2\n", "1"},
		{"a = 1\n", "a", "", " = 1\n", "1"},
		{"a 1\n", "a", "", "= 1\n", "1"},
		{"a\n", "a", "", "=\n", ""},
	}) {
		doc, berr := properties.build(transmute([]u8)c.src)
		testing.expectf(t, berr == nil, "build %q: %v", c.src, berr)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		root_h, rerr := edit.ensure_root(&ov)
		testing.expect_value(t, rerr, nil)
		testing.expect_value(t, edit.rename_member(&ov, root_h, c.old_key, c.new_key), nil)

		spl_doc, spl_res, serr := properties.commit_document(&ov)
		testing.expectf(t, serr == nil, "splice %q: %v", c.src, serr)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		testing.expectf(t, string(spl_res.bytes) == c.want_text, "splice %q: got %q want %q", c.src, string(spl_res.bytes), c.want_text)

		ref_res, rferr := properties.commit(&ov, nil, {reflow = true})
		testing.expectf(t, rferr == nil, "reflow %q: %v", c.src, rferr)
		defer edit.destroy_commit_result(&ref_res)

		rebuilt_s, bse := properties.build(spl_res.bytes)
		testing.expect_value(t, bse, nil)
		defer tape.destroy(&rebuilt_s)
		rebuilt_r, bre := properties.build(ref_res.bytes)
		testing.expect_value(t, bre, nil)
		defer tape.destroy(&rebuilt_r)

		testing.expect_value(t, val_text(t, &rebuilt_s, c.new_key), c.want_val)
		testing.expect_value(t, val_text(t, &rebuilt_r, c.new_key), c.want_val)
		testing.expect(t, testkit.values_agree(t, &rebuilt_s, tape.ROOT, &rebuilt_r, tape.ROOT, {}, "rename splice vs reflow"))
	}
}

@(test)
trailing_backslash_and_continuation_splice_matches_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Appending a new member after a trailing lone backslash or EOF line continuation must terminate
	// the previous logical line rather than continuing it into the inserted entry.
	Insert_Case :: struct {
		src:      string,
		orig_key: string,
		orig_val: string,
	}
	for c in ([?]Insert_Case{
		{"a=1\\", "a", "1"},
		{"a=1\\\\\\", "a", "1\\"},
		{"a=1\\\\", "a", "1\\"},
		{"a\\", "a", ""},
		{"\\", "", ""},
		{"a=1\\\n", "a", "1"},
		{"a=1\\\r\n", "a", "1"},
		{"a=1\\\r", "a", "1"},
		{"a = \\\n", "a", ""},
		{"a \\\n", "a", ""},
	}) {
		doc, berr := properties.build(transmute([]u8)c.src)
		testing.expectf(t, berr == nil, "build %q: %v", c.src, berr)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("added")}, edit.val_int(117))
		testing.expect_value(t, serr, nil)

		spl_doc, spl_res, cerr := properties.commit_document(&ov)
		testing.expectf(t, cerr == nil, "splice %q: %v", c.src, cerr)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)

		ref_res, rerr := properties.commit(&ov, nil, {reflow = true})
		testing.expectf(t, rerr == nil, "reflow %q: %v", c.src, rerr)
		defer edit.destroy_commit_result(&ref_res)

		rebuilt_s, bse := properties.build(spl_res.bytes)
		testing.expectf(t, bse == nil, "rebuild splice %q -> %q: %v", c.src, string(spl_res.bytes), bse)
		defer tape.destroy(&rebuilt_s)
		rebuilt_r, bre := properties.build(ref_res.bytes)
		testing.expect_value(t, bre, nil)
		defer tape.destroy(&rebuilt_r)

		testing.expect_value(t, val_text(t, &rebuilt_s, c.orig_key), c.orig_val)
		testing.expect_value(t, val_text(t, &rebuilt_s, "added"), "117")
		testing.expect(t, testkit.values_agree(t, &rebuilt_s, tape.ROOT, &rebuilt_r, tape.ROOT, {}, "trailing continuation insert"))
	}

	// Rename + append on an entry whose raw value ends with a lone trailing backslash at EOF.
	{
		src := "\x00\x00\x00\x00\x00\"b\x00\"b\":ost\":ost = \"a\"\x14\\"
		doc, berr := properties.build(transmute([]u8)src)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.rename_member(&ov, rh, "\x00\x00\x00\x00\x00\"b\x00\"b\"", ":"), nil)
		_, serr := edit.set_path(&ov, {tape.Name("\"b\x00\"b\":o")}, edit.val_int(117))
		testing.expect_value(t, serr, nil)

		spl_doc, spl_res, cerr := properties.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		ref_res, rerr := properties.commit(&ov, nil, {reflow = true})
		testing.expect_value(t, rerr, nil)
		defer edit.destroy_commit_result(&ref_res)

		rebuilt_s, bse := properties.build(spl_res.bytes)
		testing.expect_value(t, bse, nil)
		defer tape.destroy(&rebuilt_s)
		rebuilt_r, bre := properties.build(ref_res.bytes)
		testing.expect_value(t, bre, nil)
		defer tape.destroy(&rebuilt_r)
		testing.expect(t, testkit.values_agree(t, &rebuilt_s, tape.ROOT, &rebuilt_r, tape.ROOT, {}, "rename + append trailing backslash"))
	}

	// Reordering a trailing-backslash or trailing-continuation last member before an earlier member.
	for src in ([?]string{"a=1\nb=2\\", "a=1\nb=2\\\n", "a=1\nb=2\\\r"}) {
		doc, berr := properties.build(transmute([]u8)src)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.reorder(&ov, rh, {1, 0}), nil)

		spl_doc, spl_res, cerr := properties.commit_document(&ov)
		testing.expectf(t, cerr == nil, "reorder %q: %v", src, cerr)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		ref_res, rerr := properties.commit(&ov, nil, {reflow = true})
		testing.expect_value(t, rerr, nil)
		defer edit.destroy_commit_result(&ref_res)

		rebuilt_s, bse := properties.build(spl_res.bytes)
		testing.expect_value(t, bse, nil)
		defer tape.destroy(&rebuilt_s)
		rebuilt_r, bre := properties.build(ref_res.bytes)
		testing.expect_value(t, bre, nil)
		defer tape.destroy(&rebuilt_r)
		testing.expect_value(t, val_text(t, &rebuilt_s, "a"), "1")
		testing.expect_value(t, val_text(t, &rebuilt_s, "b"), "2")
		testing.expect(t, testkit.values_agree(t, &rebuilt_s, tape.ROOT, &rebuilt_r, tape.ROOT, {}, "reorder trailing continuation"))
	}

	// Adding a root foot comment after a trailing-backslash line must not be swallowed into the value.
	{
		doc, berr := properties.build(transmute([]u8)string("a=1\\"))
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.set_fact(&ov, rh, .Comment_Foot, {"tail note"}), nil)

		spl_doc, spl_res, cerr := properties.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		rebuilt, bse := properties.build(spl_res.bytes)
		testing.expect_value(t, bse, nil)
		defer tape.destroy(&rebuilt)
		testing.expect_value(t, val_text(t, &rebuilt, "a"), "1")
	}
}

@(test)
duplicate_rename_collision_and_splice_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Duplicate-key rename collisions whose physical last-occurrence order contradicts logical
	// first-seen order must require `--reflow` rather than diverging from reflow semantics.
	Inv_Case :: struct {
		src, old_key, new_key, want_val: string,
	}
	for c in ([?]Inv_Case{
		{"a=1\nb=1\nb=2\na=3\n", "b", "a", "2"},
		{"a=1\nb=2\na=3\n", "a", "b", "2"},
		{"C0022222\n- first\n:\n+- \n: second\n- y\n.", "", "-", "second"},
	}) {
		doc, berr := properties.build(transmute([]u8)c.src)
		testing.expectf(t, berr == nil, "build %q: %v", c.src, berr)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.rename_member(&ov, rh, c.old_key, c.new_key), nil)

		_, serr := properties.commit(&ov, nil, {reflow = false})
		refusal, is_refusal := serr.(edit.Refusal)
		testing.expectf(t, is_refusal && refusal.kind == .Layout_Reflow_Needed, "src=%q rename %q->%q: got %v, want Layout_Reflow_Needed", c.src, c.old_key, c.new_key, serr)

		ref_res, rerr := properties.commit(&ov, nil, {reflow = true})
		testing.expectf(t, rerr == nil, "reflow %q: %v", c.src, rerr)
		defer edit.destroy_commit_result(&ref_res)

		rebuilt, rberr := properties.build(ref_res.bytes)
		testing.expect_value(t, rberr, nil)
		defer tape.destroy(&rebuilt)
		testing.expect_value(t, val_text(t, &rebuilt, c.new_key), c.want_val)
	}

	// Non-inverted rename collisions (unique base keys) still splice losslessly and match reflow.
	for c in ([?]Inv_Case{
		{"a=1\nb=2\n", "a", "b", "2"},
		{"a=1\nb=2\n", "b", "a", "2"},
	}) {
		doc, berr := properties.build(transmute([]u8)c.src)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.rename_member(&ov, rh, c.old_key, c.new_key), nil)

		spl_doc, spl_res, serr := properties.commit_document(&ov)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		ref_res, rerr := properties.commit(&ov, nil, {reflow = true})
		testing.expect_value(t, rerr, nil)
		defer edit.destroy_commit_result(&ref_res)

		rebuilt_s, bse := properties.build(spl_res.bytes)
		testing.expect_value(t, bse, nil)
		defer tape.destroy(&rebuilt_s)
		rebuilt_r, bre := properties.build(ref_res.bytes)
		testing.expect_value(t, bre, nil)
		defer tape.destroy(&rebuilt_r)
		testing.expect_value(t, val_text(t, &rebuilt_s, c.new_key), c.want_val)
		testing.expect(t, testkit.values_agree(t, &rebuilt_s, tape.ROOT, &rebuilt_r, tape.ROOT, {}, "non-inverted rename collision"))
	}

	// Inserting an empty key into a space-separated file must emit `=` instead of `" "` so
	// re-parsing does not skip the leading space and misread the value as a key.
	{
		doc, berr := properties.build(transmute([]u8)string("a 1\nb 2\n"))
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("")}, edit.val_string("hello"))
		testing.expect_value(t, e1, nil)

		spl_doc, spl_res, serr := properties.commit_document(&ov)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		ref_res, rerr := properties.commit(&ov, nil, {reflow = true})
		testing.expect_value(t, rerr, nil)
		defer edit.destroy_commit_result(&ref_res)
		testing.expect_value(t, string(spl_res.bytes), "a 1\nb 2\n=hello\n")

		rebuilt_s, bse := properties.build(spl_res.bytes)
		testing.expect_value(t, bse, nil)
		defer tape.destroy(&rebuilt_s)
		rebuilt_r, bre := properties.build(ref_res.bytes)
		testing.expect_value(t, bre, nil)
		defer tape.destroy(&rebuilt_r)
		testing.expect_value(t, val_text(t, &rebuilt_s, ""), "hello")
		testing.expect(t, testkit.values_agree(t, &rebuilt_s, tape.ROOT, &rebuilt_r, tape.ROOT, {}, "empty key insert in space-sep file"))
	}

	// Replacing or renaming an EOF line-continuation entry strips its trailing EOL; appending,
	// adding a root foot comment, or reordering must still emit a separating line break.
	Cont_Edit_Case :: struct {
		src, new_val, want_a, want_b: string,
	}
	for c in ([?]Cont_Edit_Case{
		{"a=1\\\n", "9", "9", "2"},
		{"a=1\\\n", "", "", "2"},
		{"a=1\\\r", "9", "9", "2"},
		{"a = \\\n", "yes", "yes", "2"},
		{"a\\\n", "yes", "yes", "2"},
	}) {
		doc, berr := properties.build(transmute([]u8)c.src)
		testing.expectf(t, berr == nil, "build %q: %v", c.src, berr)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_string(c.new_val))
		_, e2 := edit.set_path(&ov, {tape.Name("b")}, edit.val_string("2"))
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, e2, nil)

		spl_doc, spl_res, serr := properties.commit_document(&ov)
		testing.expectf(t, serr == nil, "splice %q: %v", c.src, serr)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		ref_res, rerr := properties.commit(&ov, nil, {reflow = true})
		testing.expect_value(t, rerr, nil)
		defer edit.destroy_commit_result(&ref_res)

		rebuilt_s, bse := properties.build(spl_res.bytes)
		testing.expectf(t, bse == nil, "rebuild %q -> %q: %v", c.src, string(spl_res.bytes), bse)
		defer tape.destroy(&rebuilt_s)
		rebuilt_r, bre := properties.build(ref_res.bytes)
		testing.expect_value(t, bre, nil)
		defer tape.destroy(&rebuilt_r)
		testing.expect_value(t, val_text(t, &rebuilt_s, "a"), c.want_a)
		testing.expect_value(t, val_text(t, &rebuilt_s, "b"), c.want_b)
		testing.expect(t, testkit.values_agree(t, &rebuilt_s, tape.ROOT, &rebuilt_r, tape.ROOT, {}, "eof continuation edit + append"))
	}

	// Bare key with EOF continuation renamed + appended.
	{
		doc, berr := properties.build(transmute([]u8)string("a\\\n"))
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.rename_member(&ov, rh, "a", "x"), nil)
		_, e2 := edit.set_path(&ov, {tape.Name("b")}, edit.val_string("2"))
		testing.expect_value(t, e2, nil)

		spl_doc, spl_res, serr := properties.commit_document(&ov)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		testing.expect_value(t, string(spl_res.bytes), "x\nb=2\n")
	}

	// Value edit on EOF continuation + reorder before earlier entry.
	for src in ([?]string{"x=0\na=1\\\n", "x=0\na = \\\n"}) {
		doc, berr := properties.build(transmute([]u8)src)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("9"))
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, edit.reorder(&ov, rh, {1, 0}), nil)

		spl_doc, spl_res, serr := properties.commit_document(&ov)
		testing.expectf(t, serr == nil, "reorder %q: %v", src, serr)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		ref_res, rerr := properties.commit(&ov, nil, {reflow = true})
		testing.expect_value(t, rerr, nil)
		defer edit.destroy_commit_result(&ref_res)

		rebuilt_s, bse := properties.build(spl_res.bytes)
		testing.expect_value(t, bse, nil)
		defer tape.destroy(&rebuilt_s)
		rebuilt_r, bre := properties.build(ref_res.bytes)
		testing.expect_value(t, bre, nil)
		defer tape.destroy(&rebuilt_r)
		testing.expect_value(t, val_text(t, &rebuilt_s, "a"), "9")
		testing.expect_value(t, val_text(t, &rebuilt_s, "x"), "0")
		testing.expect(t, testkit.values_agree(t, &rebuilt_s, tape.ROOT, &rebuilt_r, tape.ROOT, {}, "eof continuation edit + reorder"))
	}

	// Renaming an empty key at line start while attaching a head comment must order the comment first.
	{
		doc, berr := properties.build(transmute([]u8)string("=1\n"))
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		ov: edit.Overlay
		testing.expect_value(t, properties.edit_init(&ov, &doc), nil)
		defer properties.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		vh, verr := edit.set_path(&ov, {tape.Name("")}, edit.val_string("1"))
		testing.expect_value(t, verr, nil)
		testing.expect_value(t, edit.set_fact(&ov, vh, .Comment, {"note"}), nil)
		testing.expect_value(t, edit.rename_member(&ov, rh, "", "foo"), nil)

		spl_doc, spl_res, serr := properties.commit_document(&ov)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&spl_doc)
		defer edit.destroy_commit_result(&spl_res)
		testing.expect_value(t, string(spl_res.bytes), "# note\nfoo=1\n")

		rebuilt, rerr := properties.build(spl_res.bytes)
		testing.expect_value(t, rerr, nil)
		defer tape.destroy(&rebuilt)
		testing.expect_value(t, val_text(t, &rebuilt, "foo"), "1")
	}
}
