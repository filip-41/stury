package lua_test

import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/lua"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"
import "stury:testkit"

@(private = "file")
Cfg :: struct {
	host:    string `lua:"host"`,
	port:    i64    `lua:"port"`,
	enabled: bool   `lua:"enabled"`,
}

@(private = "file")
member_text :: proc(t: ^testing.T, doc: ^tape.Document, parent: tape.Node_Index, key: string) -> string {
	rd := tape.Reader{doc = doc}
	idx, p := tape.member(rd, parent, key)
	testing.expect_value(t, p, tape.Presence.Found)
	room := tape.text_room(doc, doc.nodes[idx])
	buf := make([]u8, max(room, 1), context.temp_allocator)
	s, ok := tape.node_text(doc, idx, buf)
	testing.expect(t, ok)
	return s
}

@(test)
validate_accepts_data_and_refuses_code :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	valid := []string{
		"",
		"-- just a comment\n--[=[ block\ncomment ]=]\n",
		"#!/usr/bin/env lua\nreturn { a = 1, b = 'two', c = \"three\", d = true, e = false, f = nil }\n",
		"host = 'localhost'\nport = 8080;\nflags = { 1, 2, 3; }\n",
		"return { [\"k\"] = 0xFF, [1] = 0x1.8p1, [2] = .5, [3] = 5., [4] = +7, [5] = -3 }\n",
		"return { s = [[line1\r\nline2]], s2 = [=[a ]] b]=], esc = \"\\a\\b\\f\\n\\r\\t\\v\\\\\\\"\\'\\z  end\\u{1F600}\\x41\\066\" }\n",
		"return { 'pos1', key = 'val', 'pos2' }\n",
		"return { utf = \"\\xC3\\xA9\" }\n",
	}
	for s in valid {
		err := lua.validate(transmute([]u8)s)
		testing.expectf(t, err == nil, "expected valid for %q, got %v", s, err)
	}

	invalid := []string{
		"local x = 1\n",
		"return function() end\n",
		"return foo()\n",
		"return foo \"bar\"\n",
		"return foo { 1 }\n",
		"return a:b()\n",
		"if true then return {} end\n",
		"for i = 1, 10 do end\n",
		"while true do end\n",
		"repeat until true\n",
		"do end\n",
		"goto lbl\n",
		"return 1 + 2\n",
		"return 'a' .. 'b'\n",
		"return bar\n",
		"return setmetatable({}, {})\n",
		"a = 1\nreturn { b = 2 }\n",
		"return { a = 1 } extra\n",
		"return { --[[ unclosed\n",
		"return { a = 'unclosed\n",
		"return { a = \"\\xFF\" }\n",
		"return { a = \"\\xC3\\xA9\\xFF\" }\n",
		"return { a = \"\\xC3\\xA9\\xFF\\xFE\" }\n",
		"return { a = \"\\xC3\\xA9\\xC3\" }\n",
		"return { a = \"\\xC3\\xA9\\x80\\x80\" }\n",
		"return { a = 1e400 }\n",
		"return { a = 0x1p2000 }\n",
		"return { a = \"\\u{D800}\" }\n",
		"return { a = \"\\u{110000}\" }\n",
	}
	for s in invalid {
		err := lua.validate(transmute([]u8)s)
		testing.expectf(t, err != nil, "expected error for %q", s)
	}

	// Lax UTF-8 allows raw `\xFF`.
	testing.expect(t, lua.validate(transmute([]u8)string("return { a = \"\\xFF\" }"), .Lua, {tolerate = {.Invalid_Utf8}}) == nil)
}

@(test)
build_tables_numbers_strings_and_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := "-- head\nreturn {\n  host = 'localhost',\n  hex = 0x10,\n  hflt = 0x1.8p1,\n  arr = { 1, 2, 3 },\n  mixed = { 'first', a = 'named', 'second' },\n  long = [[\r\nhello\r\nworld]],\n  esc = \"\\u{1F600}\\x41\\066\\z   ok\",\n  empty = {},\n  dup = 'old',\n  dup = 'new',\n}\n"
	doc, err := lua.build(transmute([]u8)src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	rd := tape.Reader{doc = &doc}
	testing.expect_value(t, member_text(t, &doc, tape.ROOT, "host"), "localhost")
	testing.expect_value(t, member_text(t, &doc, tape.ROOT, "long"), "hello\nworld")
	testing.expect_value(t, member_text(t, &doc, tape.ROOT, "esc"), "😀ABok")
	testing.expect_value(t, member_text(t, &doc, tape.ROOT, "dup"), "new")

	hex_n, hp := tape.member(rd, tape.ROOT, "hex")
	testing.expect_value(t, hp, tape.Presence.Found)
	testing.expect_value(t, tape.style(&doc, hex_n), tape.Style.Hex)
	hnum := doc.format.number(doc.src, doc.nodes[hex_n])
	testing.expect_value(t, hnum.kind, spell.Number_Kind.Int)
	testing.expect_value(t, i64(hnum.bits), i64(16))

	arr_n, ap := tape.member(rd, tape.ROOT, "arr")
	testing.expect_value(t, ap, tape.Presence.Found)
	testing.expect_value(t, doc.nodes[arr_n].kind, tape.Kind.Array)

	empty_n, ep := tape.member(rd, tape.ROOT, "empty")
	testing.expect_value(t, ep, tape.Presence.Found)
	testing.expect_value(t, doc.nodes[empty_n].kind, tape.Kind.Object)

	mixed_n, mp := tape.member(rd, tape.ROOT, "mixed")
	testing.expect_value(t, mp, tape.Presence.Found)
	testing.expect_value(t, doc.nodes[mixed_n].kind, tape.Kind.Object)
	testing.expect_value(t, member_text(t, &doc, mixed_n, "1"), "first")
	testing.expect_value(t, member_text(t, &doc, mixed_n, "2"), "second")
	testing.expect_value(t, member_text(t, &doc, mixed_n, "a"), "named")

	// Refuse duplicate keys on validate and build.
	_, rerr := lua.build(transmute([]u8)string("return { a = 1, a = 2 }"), .Lua, {dups = .Refuse})
	testing.expect(t, rerr != nil)
	testing.expect(t, lua.validate(transmute([]u8)string("return { a = 1, a = 2 }"), .Lua, {dups = .Refuse}) != nil)
}

@(test)
write_edit_typed_and_model :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := "-- top\nreturn {\n  host = 'localhost',\n  port = 8080,\n  enabled = true\n}\n"
	doc, err := lua.build(transmute([]u8)src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	out, _, werr := lua.write(&doc, .Lua, {sort_keys = true})
	testing.expect_value(t, werr, nil)
	defer delete(out)
	testing.expect(t, lua.validate(out) == nil)

	flow_doc, ferr := lua.build(transmute([]u8)string("return { host = 'localhost', port = 8080 }"))
	testing.expect_value(t, ferr, nil)
	defer tape.destroy(&flow_doc)
	compact, _, cwerr := lua.write(&flow_doc, .Lua, {})
	testing.expect_value(t, cwerr, nil)
	defer delete(compact)
	testing.expect_value(t, string(compact), "return {host='localhost',port=8080}")
	pretty, _, pwerr := lua.write(&flow_doc, .Lua, {indent = 2})
	testing.expect_value(t, pwerr, nil)
	defer delete(pretty)
	testing.expect_value(t, string(pretty), "return {host = 'localhost', port = 8080}\n")
	tabbed, _, twerr := lua.write(&doc, .Lua, {tab = true})
	testing.expect_value(t, twerr, nil)
	defer delete(tabbed)
	testing.expect_value(t, string(tabbed), "-- top\nreturn {\n\thost = 'localhost',\n\tport = 8080,\n\tenabled = true\n}\n")

	// Comma must appear BEFORE inline comment, and long bracket strings ending in `]=*` or containing `\r` stay valid.
	ic_doc, ic_err := lua.build(transmute([]u8)string("return {\n  a = 1, -- first\n  b = 2 -- last\n}\n"))
	testing.expect_value(t, ic_err, nil)
	defer tape.destroy(&ic_doc)
	ic_out, _, ic_werr := lua.write(&ic_doc, .Lua, {indent = 2})
	testing.expect_value(t, ic_werr, nil)
	defer delete(ic_out)
	testing.expect_value(t, string(ic_out), "return {\n  a = 1, -- first\n  b = 2 -- last\n}\n")
	testing.expect_value(t, lua.validate(ic_out), nil)

	// In-place edit preserves formatting.
	ov: edit.Overlay
	testing.expect_value(t, lua.edit_init(&ov, &doc), nil)
	defer lua.edit_destroy(&ov)
	_, serr := edit.set_path(&ov, {tape.Name("port")}, edit.val_int(9090))
	testing.expect_value(t, serr, nil)
	spliced, res, cerr := lua.commit_document(&ov)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "-- top\nreturn {\n  host = 'localhost',\n  port = 9090,\n  enabled = true\n}\n")

	// Typed unmarshal & marshal.
	cfg: Cfg
	defer delete(cfg.host)
	testing.expect_value(t, lua.unmarshal(transmute([]u8)src, &cfg), nil)
	testing.expect_value(t, cfg, Cfg{host = "localhost", port = 8080, enabled = true})
	mbytes, merr := lua.marshal(&cfg)
	testing.expect_value(t, merr, nil)
	defer delete(mbytes)
	back: Cfg
	defer delete(back.host)
	testing.expect_value(t, lua.unmarshal(mbytes, &back), nil)
	testing.expect_value(t, back, cfg)

	// Model load.
	m, mcerr := model.compile(nil, Cfg)
	testing.expect_value(t, mcerr, nil)
	defer model.destroy(&m)
	loaded: Cfg
	defer delete(loaded.host)
	testing.expect_value(t, lua.load(&m, mbytes, &loaded), nil)
	testing.expect_value(t, loaded, cfg)
}

@(test)
round2_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Signed numbers after `,` and `;`.
	signed_cases := [?]string{
		"return { 1, -2 }",
		"return { 1, +2 }",
		"return { a = 1, -3.14 }",
		"return { 1; -0x10 }",
	}
	for s in signed_cases {
		doc, err := lua.build(transmute([]u8)s)
		testing.expectf(t, err == nil, "lua.build(%q) failed: %v", s, err)
		if err == nil {
			tape.destroy(&doc)
		}
	}

	// Exact IEEE-754 binary64 hex floats (including subnormal boundary & tie-to-even).
	hex_cases := [?]struct {
		src:  string,
		want: f64,
	}{
		{"return 0x1.00000000000001p-1075", math.ldexp_f64(1.0, -1074)},
		{"return 0x1.0p-1075", 0.0},
		{"return 0x1.00000000000008p0", 1.0},
		{"return 0x1p-1074", math.ldexp_f64(1.0, -1074)},
		{"return 0x1.fffffffffffffp1023", max(f64)},
	}
	for tc in hex_cases {
		doc, err := lua.build(transmute([]u8)tc.src)
		testing.expectf(t, err == nil, "lua.build(%q) failed: %v", tc.src, err)
		if err != nil { continue }
		nv := doc.format.number(doc.src, doc.nodes[tape.ROOT])
		testing.expect_value(t, nv.kind, spell.Number_Kind.Float)
		got := transmute(f64)nv.bits
		testing.expectf(t, transmute(u64)got == transmute(u64)tc.want, "hex %q got 0x%x want 0x%x", tc.src, transmute(u64)got, transmute(u64)tc.want)
		tape.destroy(&doc)
	}

	// Deeply nested sorted object with escaped/decoded keys forcing `sorted_keys` buffer growth.
	nested_src := `return {
  ["z\u{0020}long_key_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] = {
    ["b\u{0020}inner_key_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"] = 2,
    ["a\u{0020}inner_key_cccccccccccccccccccccccccccccccccccccccccccc"] = 1,
  },
  ["a\u{0020}long_key_dddddddddddddddddddddddddddddddddddddddddddddddd"] = {
    ["y\u{0020}inner_key_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"] = 4,
    ["x\u{0020}inner_key_ffffffffffffffffffffffffffffffffffffffffffff"] = 3,
  },
}`
	ndoc, nerr := lua.build(transmute([]u8)nested_src)
	testing.expect_value(t, nerr, nil)
	defer tape.destroy(&ndoc)
	nout, _, nwerr := lua.write(&ndoc, .Lua, {indent = 2, sort_keys = true})
	testing.expect_value(t, nwerr, nil)
	defer delete(nout)
	testing.expect_value(t, lua.validate(nout), nil)
	vdoc, verr := lua.build(nout)
	testing.expect_value(t, verr, nil)
	defer tape.destroy(&vdoc)
	rd := tape.Reader{doc = &vdoc}
	a_idx, a_ok := tape.member(rd, tape.ROOT, "a long_key_dddddddddddddddddddddddddddddddddddddddddddddddd")
	testing.expect_value(t, a_ok, tape.Presence.Found)
	_, x_ok := tape.member(rd, a_idx, "x inner_key_ffffffffffffffffffffffffffffffffffffffffffff")
	testing.expect_value(t, x_ok, tape.Presence.Found)
	z_idx, z_ok := tape.member(rd, tape.ROOT, "z long_key_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	testing.expect_value(t, z_ok, tape.Presence.Found)
	_, az_ok := tape.member(rd, z_idx, "a inner_key_cccccccccccccccccccccccccccccccccccccccccccc")
	testing.expect_value(t, az_ok, tape.Presence.Found)

	// Compact output with root inline comment + root foot comment separates them with `\n`.
	rf_src := "return {a=1} -- inline\n-- foot\n"
	rf_doc, rf_err := lua.build(transmute([]u8)rf_src)
	testing.expect_value(t, rf_err, nil)
	defer tape.destroy(&rf_doc)
	rf_out, _, rf_werr := lua.write(&rf_doc, .Lua, {})
	testing.expect_value(t, rf_werr, nil)
	defer delete(rf_out)
	testing.expect_value(t, lua.validate(rf_out), nil)
	testing.expect_value(t, string(rf_out), "return {a=1} -- inline\n-- foot\n")
}

@(test)
phase2_validate_zero_alloc_scan_records_and_surgical_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Zero-allocation streaming `lua.validate`.
	{
		ta: mem.Tracking_Allocator
		mem.tracking_allocator_init(&ta, context.allocator)
		defer mem.tracking_allocator_destroy(&ta)
		a := mem.tracking_allocator(&ta)
		sample := "-- header\nreturn {\n  host = 'localhost',\n  port = 8080,\n  nested = { 1, 2, 3, ok = true },\n}\n"
		testing.expect_value(t, lua.validate(transmute([]u8)sample, .Lua, {}, a), nil)
		testing.expect_value(t, ta.total_allocation_count, 0)
		testing.expect_value(t, ta.current_memory_allocated, 0)
	}

	// 2. `read.stop_early` in `lua.scan`.
	{
		src := transmute([]u8)string("return { a = 1, b = 2, c = 3 }")
		p := [1]tape.Step{tape.Name("a")}
		paths := [1][]tape.Step{p[:]}
		dm, derr := tape.demand_of(paths[:])
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dm)
		doc, serr := lua.scan(src, &dm, .Lua, {stop_early = true})
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&doc)
		testing.expect_value(t, member_text(t, &doc, tape.ROOT, "a"), "1")
	}

	// 3. `.Members` and `.Elements` record framing.
	{
		msrc := transmute([]u8)string("return { a = 1, b = 'two', items = { 10, 20, 30 } }")
		mr := lua.records_open(msrc, .Members)
		defer tape.destroy(&mr)
		recs: [8]tape.Record
		testing.expect_value(t, lua.records_validate(&mr, recs[:]), 0)
		testing.expect_value(t, mr.err, nil)
		testing.expect_value(t, mr.index, u64(3))

		ipath := [1]tape.Step{tape.Name("items")}
		er := lua.records_open(msrc, .Elements, .Lua, {}, ipath[:])
		defer tape.destroy(&er)
		testing.expect_value(t, lua.records_validate(&er, recs[:]), 0)
		testing.expect_value(t, er.err, nil)
		testing.expect_value(t, er.index, u64(3))
	}

	// 4. P0-4 regression: adding `.@comment_inline` on a table entry MUST place it after trailing `,`/`;`!
	{
		src := "return {\n  a = 1,\n  b = 2\n}\n"
		doc, err := lua.build(transmute([]u8)src)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect_value(t, lua.edit_init(&ov, &doc), nil)
		defer lua.edit_destroy(&ov)
		ah, ap := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1))
		testing.expect_value(t, ap, nil)
		testing.expect_value(t, edit.set_fact(&ov, ah, .Comment_Inline, {"note"}), nil)
		spl, res, cerr := lua.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy(&spl)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "return {\n  a = 1, -- note\n  b = 2\n}\n")
		testing.expect_value(t, lua.validate(res.bytes), nil)
	}

	// 5. Surgical Lua table edits (insert, delete, rename, reorder, nested delta) WITHOUT `--reflow`.
	{
		src := "-- hdr\nreturn {\n  host = 'localhost',\n  port = 8080,\n  drop = true,\n  nested = {\n    x = 1,\n    y = 2,\n  },\n}\n"
		doc, err := lua.build(transmute([]u8)src)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect_value(t, lua.edit_init(&ov, &doc), nil)
		defer lua.edit_destroy(&ov)
		root_h, rerr := edit.ensure_root(&ov)
		testing.expect_value(t, rerr, nil)
		testing.expect_value(t, edit.del_member(&ov, root_h, "drop"), nil)
		testing.expect_value(t, edit.rename_member(&ov, root_h, "host", "server"), nil)
		_, aerr := edit.set_path(&ov, {tape.Name("tls")}, edit.val_bool(true))
		testing.expect_value(t, aerr, nil)
		_, nerr := edit.set_path(&ov, {tape.Name("nested"), tape.Name("z")}, edit.val_int(3))
		testing.expect_value(t, nerr, nil)
		spl, res, cerr := lua.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy(&spl)
		defer edit.destroy_commit_result(&res)
		out := string(res.bytes)
		testing.expect(t, strings.contains(out, "-- hdr\n"), out)
		testing.expect(t, strings.contains(out, "server = 'localhost',"), out)
		testing.expect(t, !strings.contains(out, "drop = true"), out)
		testing.expect(t, strings.contains(out, "z = 3,"), out)
		testing.expect(t, strings.contains(out, "tls = true,"), out)
		testing.expect_value(t, lua.validate(res.bytes), nil)
	}

	// 6. Surgical bare top-level assignment reorder & insert WITHOUT `--reflow`.
	{
		src := "a = 1\nb = 2\n"
		doc, err := lua.build(transmute([]u8)src)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect_value(t, lua.edit_init(&ov, &doc), nil)
		defer lua.edit_destroy(&ov)
		root_h, rerr := edit.ensure_root(&ov)
		testing.expect_value(t, rerr, nil)
		testing.expect_value(t, edit.reorder(&ov, root_h, {1, 0}), nil)
		spl, res, cerr := lua.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy(&spl)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "b = 2\na = 1\n")
	}

	// 7. Surgical array element edit inside Lua table.
	{
		src := "return {\n  ports = {\n    80,\n    443,\n  },\n}\n"
		doc, err := lua.build(transmute([]u8)src)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		ov: edit.Overlay
		testing.expect_value(t, lua.edit_init(&ov, &doc), nil)
		defer lua.edit_destroy(&ov)
		ports_h, perr := edit.resolve_path(&ov, edit.NO_HANDLE, {tape.Name("ports")})
		testing.expect_value(t, perr, nil)
		_, ierr := edit.insert_element(&ov, ports_h, 2, edit.val_int(8080))
		testing.expect_value(t, ierr, nil)
		spl, res, cerr := lua.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy(&spl)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "return {\n  ports = {\n    80,\n    443,\n    8080,\n  },\n}\n")
	}
}
