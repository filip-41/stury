package ini_tests

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

@(private = "file")
read_str :: proc(doc: ^tape.Document, at: tape.Node_Index) -> string {
	room := tape.text_room(doc, at)
	buf := make([]u8, max(room, 1), context.temp_allocator)
	s, ok := tape.node_text(doc, at, buf)
	if !ok {
		return ""
	}
	return s
}

@(private = "file")
expect_member_str :: proc(t: ^testing.T, doc: ^tape.Document, parent: tape.Node_Index, key, want: string, dups := tape.Duplicates.Default, loc := #caller_location) {
	at, p := tape.member({doc = doc}, parent, key, dups)
	testing.expectf(t, p == .Found, "member %q: got presence %v", key, p, loc = loc)
	if p != .Found {
		return
	}
	got := read_str(doc, at)
	testing.expectf(t, got == want, "member %q: got %q, want %q", key, got, want, loc = loc)
}

@(private = "file")
ini_ops :: proc(dups: ^tape.Duplicates = nil) -> testkit.Edit_Ops {
	return {
		ctx = dups,
		build = proc(ctx: rawptr, src: []u8, a: mem.Allocator) -> (tape.Document, tape.Error) {
			d := (^tape.Duplicates)(ctx)^ if ctx != nil else tape.Duplicates.Default
			return ini.build(src, .Ini, {dups = d}, a)
		},
		commit = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: mem.Allocator) -> (edit.Commit_Result, edit.Error) {
			return ini.commit(ov, .Ini, opts, a)
		},
		commit_document = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: mem.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return ini.commit_document(ov, .Ini, opts, a)
		},
	}
}

@(private = "file")
expect_members_str :: proc(t: ^testing.T, doc: ^tape.Document, parent: tape.Node_Index, pairs: [][2]string, loc := #caller_location) {
	for kv in pairs {
		expect_member_str(t, doc, parent, kv[0], kv[1], loc = loc)
	}
}

@(private = "file")
expect_member_int :: proc(t: ^testing.T, doc: ^tape.Document, parent: tape.Node_Index, key: string, want: i64, loc := #caller_location) {
	at, p := tape.member({doc = doc}, parent, key)
	testing.expectf(t, p == .Found, "member %q: got presence %v", key, p, loc = loc)
	if p != .Found {
		return
	}
	num, ok := tape.node_number(doc, at)
	testing.expectf(t, ok && num.kind == .Int && i64(num.bits) == want, "member %q: got %v (ok=%v), want int %d", key, num, ok, want, loc = loc)
}

@(private = "file")
ini_expect_keys :: proc(t: ^testing.T, doc: ^tape.Document, parent: tape.Node_Index, want: []string, loc := #caller_location) {
	r := tape.Reader{doc = doc}
	ch, _, cherr := tape.children(r, parent, context.allocator)
	testing.expect_value(t, cherr, nil, loc = loc)
	defer tape.destroy_children(&ch)
	keys: [dynamic]string
	defer delete(keys)
	for {
		kn, _, np := tape.next_child(r, &ch)
		if np != .Found {
			break
		}
		append(&keys, read_str(doc, kn))
	}
	testing.expect_value(t, len(keys), len(want), loc = loc)
	for w, i in want {
		if i < len(keys) {
			testing.expect_value(t, keys[i], w, loc = loc)
		}
	}
}

@(test)
validate_and_basic_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Empty, whitespace-only, comment-only inputs build an empty root `.Object`.
	for empty_src in ([?]string{"", "   \t\r\n\n", "# comment\n; another\n", "\xEF\xBB\xBF# bom + comment\r\n"}) {
		raw := transmute([]u8)empty_src
		testing.expect_value(t, ini.validate(raw), nil)
		doc, err := ini.build(raw)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		testing.expect_value(t, doc.nodes[tape.ROOT].kind, tape.Kind.Object)
		n, p, lerr := tape.length({doc = &doc}, tape.ROOT, context.allocator)
		testing.expect_value(t, lerr, nil)
		testing.expect_value(t, p, tape.Presence.Found)
		testing.expect_value(t, n, 0)
	}

	// BOM + CRLF + globals + sections + `=` and `:` + scalar inference + reopened section merge.
	input := "\xEF\xBB\xBF" +
		"app = stury\r\n" +
		"debug: true\r\n" +
		"ratio = 3.5\r\n" +
		"empty =\r\n" +
		"neg_zero = -0\r\n" +
		"leading_zero = 007\r\n" +
		"color = #ff0000\r\n" +
		"url = https://a.b#c\r\n" +
		"semi = a;b\r\n" +
		"win_path = C:\\Users\\filip\r\n" +
		"\r\n" +
		"[server]\r\n" +
		"host = localhost\r\n" +
		"port: 8080\r\n" +
		"tls = false\r\n" +
		"[other]\r\n" +
		"flag = true\r\n" +
		"[server]\r\n" +
		"timeout = 30\r\n"

	src := transmute([]u8)input
	testing.expect_value(t, ini.validate(src), nil)

	doc, err := ini.build(src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	expect_members_str(t, &doc, tape.ROOT, {
		{"app", "stury"},
		{"empty", ""},
		{"neg_zero", "-0"},
		{"leading_zero", "007"},
		{"color", "#ff0000"},
		{"url", "https://a.b#c"},
		{"semi", "a;b"},
		{"win_path", `C:\Users\filip`},
	})

	// Verify inferred kinds.
	dbg_at, _ := tape.member({doc = &doc}, tape.ROOT, "debug")
	testing.expect_value(t, doc.nodes[dbg_at].kind, tape.Kind.True)

	ratio_at, _ := tape.member({doc = &doc}, tape.ROOT, "ratio")
	testing.expect_value(t, doc.nodes[ratio_at].kind, tape.Kind.Number)
	rnum, rok := tape.node_number(&doc, ratio_at)
	testing.expect(t, rok && rnum.kind == .Float && transmute(f64)rnum.bits == 3.5)

	nz_at, _ := tape.member({doc = &doc}, tape.ROOT, "neg_zero")
	testing.expect_value(t, doc.nodes[nz_at].kind, tape.Kind.String)
	testing.expect_value(t, tape.style(&doc, nz_at), tape.Style.Plain)

	empty_at, _ := tape.member({doc = &doc}, tape.ROOT, "empty")
	testing.expect_value(t, doc.nodes[empty_at].kind, tape.Kind.String)

	// Reopened `[server]` merged in original order (`server` stays before `other`, and `timeout` joins `server`).
	srv_at, srv_p := tape.member({doc = &doc}, tape.ROOT, "server")
	testing.expect_value(t, srv_p, tape.Presence.Found)
	testing.expect_value(t, doc.nodes[srv_at].kind, tape.Kind.Object)
	expect_member_str(t, &doc, srv_at, "host", "localhost")
	expect_member_int(t, &doc, srv_at, "port", 8080)
	expect_member_int(t, &doc, srv_at, "timeout", 30)

	tls_at, _ := tape.member({doc = &doc}, srv_at, "tls")
	testing.expect_value(t, doc.nodes[tls_at].kind, tape.Kind.False)

	// Check section order: `server` comes before `other`.
	r := tape.Reader{doc = &doc}
	ch, _, cerr := tape.children(r, tape.ROOT, context.allocator)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy_children(&ch)
	seen_server, seen_other_after_server := false, false
	for {
		kn, _, np := tape.next_child(r, &ch)
		if np != .Found {
			break
		}
		k := read_str(&doc, kn)
		if k == "server" {
			seen_server = true
		} else if k == "other" && seen_server {
			seen_other_after_server = true
		}
	}
	testing.expect(t, seen_server && seen_other_after_server)
}

@(test)
quotes_escapes_and_continuations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	input := "" +
		`dq = "hello\n\t\"world\"\x41\u00e9\U0001F600\;\#\0\b\f"` + "\n" +
		"sq = 'literal\\n\\t\"quotes\"'\n" +
		"plain_dq = \"no escapes\"\n" +
		"cont = hello \\\n" +
		"   world \\\r\n" +
		"   again # inline note\n" +
		"tight_cont = foo\\\n" +
		"bar\n" +
		"dq_num = \"42\"\n" +
		"sq_bool = 'true'\n"

	src := transmute([]u8)input
	doc, err := ini.build(src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	expect_members_str(t, &doc, tape.ROOT, {
		{"dq", "hello\n\t\"world\"A\u00e9\U0001F600;#\x00\b\f"},
		{"sq", `literal\n\t"quotes"`},
		{"plain_dq", "no escapes"},
		{"cont", "hello world again"},
		{"tight_cont", "foobar"},
		{"dq_num", "42"},
		{"sq_bool", "true"},
	})

	// Verify style facts and `SPELLING_DECODE` flags on nodes.
	for sc in ([?]struct {
		key:    string,
		style:  tape.Style,
		decode: bool,
	}{
		{"dq", .Double, true},
		{"sq", .Single, false},
		{"plain_dq", .Double, false},
		{"cont", .Plain, true},
	}) {
		at, _ := tape.member({doc = &doc}, tape.ROOT, sc.key)
		testing.expect_value(t, tape.style(&doc, at), sc.style)
		testing.expect_value(t, doc.nodes[at].spelling & tape.SPELLING_DECODE != 0, sc.decode)
	}
}

@(test)
comments_facts_and_inline_rules :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	input := "" +
		"# root header\n\n" +
		"; before a\n" +
		"a = 1 # inline a\n" +
		"empty_semi =; semi comment\n" +
		"empty_hash = # hash comment\n" +
		"hex_color = #ff00aa ; trailing semi\n" +
		"# before section\n" +
		"[sec] # sec inline\n" +
		"# before x\n" +
		"x = hello ; inline x\n" +
		"# trailing foot\n"

	src := transmute([]u8)input
	doc, err := ini.build(src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	expect_member_str(t, &doc, tape.ROOT, "empty_semi", "")
	expect_member_str(t, &doc, tape.ROOT, "empty_hash", "")
	expect_member_str(t, &doc, tape.ROOT, "hex_color", "#ff00aa")

	testing.expect(t, .Comment in doc.present)
	testing.expect(t, .Comment_Inline in doc.present)
	testing.expect(t, .Comment_Foot in doc.present)
	testing.expect(t, .Style in doc.present)

	// Verify specific attached comments.
	has_fact :: proc(doc: ^tape.Document, node: tape.Node_Index, kind: tape.Fact_Kind, body: string) -> bool {
		for f in tape.facts_of(doc, node) {
			if f.kind == kind && string(tape.fact_body(doc, f)) == body {
				return true
			}
		}
		return false
	}
	testing.expect(t, has_fact(&doc, tape.ROOT, .Comment, " root header"))
	testing.expect(t, has_fact(&doc, tape.ROOT, .Comment_Foot, " trailing foot"))
	sec_at, _ := tape.member({doc = &doc}, tape.ROOT, "sec")
	testing.expect(t, has_fact(&doc, sec_at, .Comment, " before section"))
	testing.expect(t, has_fact(&doc, sec_at, .Comment_Inline, " sec inline"))
}

@(test)
duplicate_policies_and_collisions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	dup_src := transmute([]u8)string("k = 1\nk = 2\n[s]\nx = first\n[s]\nx = second\n")

	// Default -> Last, Last, First
	for sc in ([?]struct{ dups: tape.Duplicates, k: i64, x: string }{
		{.Default, 2, "second"},
		{.Last, 2, "second"},
		{.First, 1, "first"},
	}) {
		doc, err := ini.build(dup_src, .Ini, {dups = sc.dups})
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		km, _ := tape.member({doc = &doc}, tape.ROOT, "k")
		kn, _ := tape.node_number(&doc, km)
		testing.expect_value(t, i64(kn.bits), sc.k)
		sm, _ := tape.member({doc = &doc}, tape.ROOT, "s")
		expect_member_str(t, &doc, sm, "x", sc.x)
	}

	// All: keeps both members in `doc.nodes`
	doc_all, err_all := ini.build(dup_src, .Ini, {dups = .All})
	testing.expect_value(t, err_all, nil)
	defer tape.destroy(&doc_all)
	r_all := tape.Reader{doc = &doc_all}
	c_all, _, _ := tape.children(r_all, tape.ROOT, context.allocator)
	defer tape.destroy_children(&c_all)
	k_count := 0
	for {
		kn, _, np := tape.next_child(r_all, &c_all, .Group)
		if np != .Found {
			break
		}
		if read_str(&doc_all, kn) == "k" {
			k_count += 1
		}
	}
	testing.expect_value(t, k_count, 2)

	// Refuse: fails in `validate`, `build`, `scan`!
	verr := ini.validate(dup_src, .Ini, {dups = .Refuse})
	vf, v_ok := verr.(tape.Fault)
	testing.expect(t, v_ok && vf.kind == .Duplicate_Key && vf.at == 6)

	_, berr := ini.build(dup_src, .Ini, {dups = .Refuse})
	bf, b_ok := berr.(tape.Fault)
	testing.expect(t, b_ok && bf.kind == .Duplicate_Key && bf.at == 6)

	// Reopened-section duplicate under `.Refuse`
	sec_dup := transmute([]u8)string("[a]\nx = 1\n[b]\ny = 2\n[a]\nx = 3\n")
	sverr := ini.validate(sec_dup, .Ini, {dups = .Refuse})
	svf, sv_ok := sverr.(tape.Fault)
	testing.expect(t, sv_ok && svf.kind == .Duplicate_Key && svf.at == 24)

	// Global key vs `[section]` name collision ALWAYS faults with `.Duplicate_Key` under any policy!
	col_src := transmute([]u8)string("foo = 1\n[foo]\nbar = 2\n")
	for pol in ([?]tape.Duplicates{.Default, .Last, .First, .All, .Refuse}) {
		cerr := ini.validate(col_src, .Ini, {dups = pol})
		cf, c_ok := cerr.(tape.Fault)
		testing.expectf(t, c_ok && cf.kind == .Duplicate_Key && cf.at == 8, "policy %v: got %v", pol, cerr)
	}
}

@(test)
scan_paths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("g = top\n[db]\nhost = db.local\nport = 5432\n[cache]\nhost = redis.local\n")

	// Scan multiple paths into partial document.
	p1 := []tape.Step{tape.Name("g")}
	p2 := []tape.Step{tape.Name("db"), tape.Name("port")}
	p3 := []tape.Step{tape.Name("cache"), tape.Name("host")}
	dm, derr := tape.demand_of([][]tape.Step{p1, p2, p3})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	pdoc, scerr := ini.scan(src, &dm)
	testing.expect_value(t, scerr, nil)
	defer tape.destroy(&pdoc)

	expect_member_str(t, &pdoc, tape.ROOT, "g", "top")
	db_at, _ := tape.member({doc = &pdoc}, tape.ROOT, "db")
	port_at, _ := tape.member({doc = &pdoc}, db_at, "port")
	pnum, _ := tape.node_number(&pdoc, port_at)
	testing.expect_value(t, i64(pnum.bits), i64(5432))
	cache_at, _ := tape.member({doc = &pdoc}, tape.ROOT, "cache")
	expect_member_str(t, &pdoc, cache_at, "host", "redis.local")
}

@(test)
records_concatenated_and_members :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("g = 1\n[a]\nx = 10\ny = 20\n[b]\nz = 30\n")

	out: [8]tape.Record
	docs: [8]tape.Document

	// 1. `.Concatenated`
	rc := ini.records_open(src, .Concatenated)
	defer tape.destroy(&rc)
	dem_c, derr_c := tape.demand_of({{tape.Name("a"), tape.Name("y")}})
	testing.expect_value(t, derr_c, nil)
	defer tape.destroy(&dem_c)
	nc := ini.records_scan(&rc, &dem_c, out[:], docs[:])
	testing.expect_value(t, nc, 1)
	testing.expect_value(t, rc.err, nil)
	a_at, a_pres := tape.member({doc = &docs[0]}, tape.ROOT, "a")
	testing.expect_value(t, a_pres, tape.Presence.Found)
	y_at, y_pres := tape.member({doc = &docs[0]}, a_at, "y")
	testing.expect_value(t, y_pres, tape.Presence.Found)
	y_num, _ := tape.node_number(&docs[0], y_at)
	testing.expect_value(t, i64(y_num.bits), i64(20))
	for i in 0 ..< nc { tape.destroy(&docs[i]) }

	// 2. `.Members` over root (yields `g`, `a`, `b`)
	rm := ini.records_open(src, .Members)
	defer tape.destroy(&rm)
	dem_m, derr_m := tape.demand_of({{tape.Name("x")}})
	testing.expect_value(t, derr_m, nil)
	defer tape.destroy(&dem_m)
	nm := ini.records_scan(&rm, &dem_m, out[:], docs[:])
	testing.expect_value(t, nm, 3)
	testing.expect_value(t, rm.err, nil)
	testing.expect_value(t, string(src[out[0].key.lo:][:out[0].key.n]), "g")
	_, gx_pres := tape.member({doc = &docs[0]}, tape.ROOT, "x")
	testing.expect_value(t, gx_pres, tape.Presence.Wrong_Kind)
	testing.expect_value(t, string(src[out[1].key.lo:][:out[1].key.n]), "a")
	ax_at, ax_pres := tape.member({doc = &docs[1]}, tape.ROOT, "x")
	testing.expect_value(t, ax_pres, tape.Presence.Found)
	ax_num, _ := tape.node_number(&docs[1], ax_at)
	testing.expect_value(t, i64(ax_num.bits), i64(10))
	testing.expect_value(t, string(src[out[2].key.lo:][:out[2].key.n]), "b")
	_, bx_pres := tape.member({doc = &docs[2]}, tape.ROOT, "x")
	testing.expect_value(t, bx_pres, tape.Presence.Missing)
	for i in 0 ..< nm { tape.destroy(&docs[i]) }

	// 3. `.Members` with path `[a]` (yields `x`, `y`)
	rs := ini.records_open(src, .Members, .Ini, {}, {tape.Name("a")})
	defer tape.destroy(&rs)
	dm, _ := tape.demand_of([][]tape.Step{{}})
	defer tape.destroy(&dm)
	ns := ini.records_scan(&rs, &dm, out[:], docs[:])
	testing.expect_value(t, ns, 2)
	testing.expect_value(t, rs.err, nil)
	testing.expect_value(t, string(src[out[0].key.lo:][:out[0].key.n]), "x")
	testing.expect_value(t, string(src[out[1].key.lo:][:out[1].key.n]), "y")

	// 4. Refused framings (`.Lines`, `.Elements`)
	rl := ini.records_open(src, .Lines)
	defer tape.destroy(&rl)
	testing.expect_value(t, rl.err, tape.Error(tape.Bad_Option{"framing"}))
}

@(test)
writer_comments_quoting_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Round-trip comments, sorting, minimal quoting, and `write_to`.
	input := "" +
		"# head\n\n" +
		"z = plain\n" +
		"a = \"true\" # quoted bool\n" +
		"empty =\n" +
		"spaced = \" hi \"\n" +
		"num = 42\n" +
		"\n" +
		"# sec comment\n" +
		"[beta]\n" +
		"k = \"#ff0000\"\n" +
		"[alpha]\n" +
		"b = 1\n" +
		"a = \"a\\nb\"\n" +
		"# foot\n"

	doc, err := ini.build(transmute([]u8)input)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	out, dropped, werr := ini.write(&doc, .Ini, {sort_keys = true})
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, tape.Facts{})
	defer delete(out)

	// Re-parse written output and verify semantic equivalence & comments preserved!
	doc2, err2 := ini.build(out)
	testing.expect_value(t, err2, nil)
	defer tape.destroy(&doc2)
	expect_members_str(t, &doc2, tape.ROOT, {{"a", "true"}, {"empty", ""}, {"spaced", " hi "}, {"z", "plain"}})
	alpha_at, _ := tape.member({doc = &doc2}, tape.ROOT, "alpha")
	expect_member_str(t, &doc2, alpha_at, "a", "a\nb")
	beta_at, _ := tape.member({doc = &doc2}, tape.ROOT, "beta")
	expect_member_str(t, &doc2, beta_at, "k", "#ff0000")
	testing.expect(t, .Comment in doc2.present && .Comment_Inline in doc2.present && .Comment_Foot in doc2.present)

	// Verify `write_to` matches `write`.
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256, context.allocator)
	defer bytes.buffer_destroy(&buf)
	_, wto_err := ini.write_to(bytes.buffer_to_stream(&buf), &doc, .Ini, {sort_keys = true})
	testing.expect_value(t, wto_err, nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), string(out))

	// `write` with `ascii = true`.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`{"greet":"caf\u00e9","sec":{"n":7}}`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		wbytes, _, wend_err := ini.write(&jdoc, .Ini, {ascii = true})
		testing.expect_value(t, wend_err, nil)
		defer delete(wbytes)
		testing.expect_value(t, string(wbytes), "greet = \"caf\\u00e9\"\n\n[sec]\nn = 7\n")
	}

	// Refusals: non-object root, nested object depth > 2, array, null, invalid key, duplicate section/key collision.
	for js in ([?]string{
		`[]`,
		`{"a":{"b":{}}}`,
		`{"k":null}`,
		`{"s":1,"s":{}}`,
		`{"a=b":1}`,
	}) {
		jdoc, jerr := json.build(transmute([]u8)js, .Json, {dups = .All})
		testing.expect_value(t, jerr, nil)
		_, _, rerr := ini.write(&jdoc)
		tape.destroy(&jdoc)
		ref, ok := rerr.(ops_write.Refused)
		testing.expect(t, ok && ref.why == .No_Spelling)
	}
	// Duplicate scalar keys round-trip cleanly (last-wins on read, matching default INI grammar).
	{
		jdoc, jerr := json.build(transmute([]u8)string(`{"k":1,"k":2}`), .Json, {dups = .All})
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		wout, _, rerr := ini.write(&jdoc)
		testing.expect_value(t, rerr, nil)
		defer delete(wout)
		testing.expect_value(t, string(wout), "k = 1\nk = 2\n")
	}
}

@(test)
edit_lossless_inplace_and_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	ops := ini_ops()

	orig := "" +
		"# File banner\n" +
		"app: old_name # keep comment\n" +
		"remove_me = gone\n" +
		"\n" +
		"; Server config\n" +
		"[server]\n" +
		"  host: 127.0.0.1 ; local\n" +
		"  port = 8080\n" +
		"\n" +
		"[untouched]\n" +
		"  keep:   verbatim   # exact bytes\n"

	// 1. Clean overlay -> verbatim pass-through!
	testkit.expect_edit(t, ops, orig, orig, nil)

	// 2. In-place value edit + delete + rename + insert inside section -> preserves untouched bytes & comments!
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, orig, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("app")}, edit.val_string("stury"))
		testing.expect_value(tt, e1, nil)
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("remove_me")}), nil)
		_, e2 := edit.set_path(ov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090))
		testing.expect_value(tt, e2, nil)
		srv_base, _ := tape.member({doc = doc}, tape.ROOT, "server")
		srv_h, e3 := edit.handle_for_base(ov, srv_base)
		testing.expect_value(tt, e3, nil)
		testing.expect_value(tt, edit.rename_member(ov, srv_h, "host", "bind"), nil)
		_, e4 := edit.set_path(ov, {tape.Name("server"), tape.Name("tls")}, edit.val_bool(true))
		testing.expect_value(tt, e4, nil)
	}); ok {
		defer tape.destroy(&new_doc)
		defer edit.destroy_commit_result(&res)
		want := "# File banner\napp: stury # keep comment\n\n; Server config\n[server]\n  bind: 127.0.0.1 ; local\n  port = 9090\n  tls = true\n\n[untouched]\n  keep:   verbatim   # exact bytes\n"
		testing.expect_value(t, string(res.bytes), want)
		expect_member_str(t, &new_doc, tape.ROOT, "app", "stury")
		srv_at, _ := tape.member({doc = &new_doc}, tape.ROOT, "server")
		expect_member_str(t, &new_doc, srv_at, "bind", "127.0.0.1")
		expect_member_int(t, &new_doc, srv_at, "port", 9090)
		tls_at, _ := tape.member({doc = &new_doc}, srv_at, "tls")
		testing.expect_value(t, new_doc.nodes[tls_at].kind, tape.Kind.True)
	}

	// 3. Reflow option rewrites document cleanly.
	if res, ok := testkit.run_edit(t, ops, orig, nil, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, ini.validate(res.bytes), nil)
	}

	// 4. Section delete + new section insert falls back cleanly to full spell and produces valid INI.
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, orig, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("untouched")}), nil)
		_, e_sec := edit.set_path(ov, {tape.Name("metrics")}, edit.val_object())
		testing.expect_value(tt, e_sec, nil)
		_, e_m := edit.set_path(ov, {tape.Name("metrics"), tape.Name("enabled")}, edit.val_bool(true))
		testing.expect_value(tt, e_m, nil)
	}); ok {
		defer tape.destroy(&new_doc); defer edit.destroy_commit_result(&res)
		_, up := tape.member({doc = &new_doc}, tape.ROOT, "untouched")
		testing.expect_value(t, up, tape.Presence.Missing)
		mat, mp := tape.member({doc = &new_doc}, tape.ROOT, "metrics")
		testing.expect_value(t, mp, tape.Presence.Found)
		eat, ep := tape.member({doc = &new_doc}, mat, "enabled")
		testing.expect_value(t, ep, tape.Presence.Found)
		testing.expect_value(t, new_doc.nodes[eat].kind, tape.Kind.True)
	}

	// 5. Replacing an empty value `k =\n` with a non-empty value inserts a separating space cleanly.
	testkit.expect_edit(t, ops, "k =\n[s]\nx =\n", "k = filled\n[s]\nx = 42.5\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("k")}, edit.val_string("filled"))
		testing.expect_value(tt, e1, nil)
		_, e2 := edit.set_path(ov, {tape.Name("s"), tape.Name("x")}, edit.val_number_text("42.5"))
		testing.expect_value(tt, e2, nil)
	})
}

@(test)
typed_unmarshal_and_marshal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Server :: struct {
		host: string `ini:"host"`,
		port: i64    `ini:"port"`,
		tls:  bool   `ini:"tls"`,
	}
	Cfg :: struct {
		app:    string `ini:"app"`,
		debug:  bool   `ini:"debug"`,
		server: Server `ini:"server"`,
	}

	src := transmute([]u8)string("app = demo\ndebug = true\n[server]\nhost = 0.0.0.0\nport = 8443\ntls = true\n")
	plan, perr := ini.plan_make(Cfg)
	testing.expect_value(t, perr, nil)
	defer ini.plan_destroy(&plan)

	cfg: Cfg
	uerr := ini.unmarshal(src, &cfg, .Ini, {plan = &plan})
	testing.expect_value(t, uerr, nil)
	defer delete(cfg.app)
	defer delete(cfg.server.host)

	testing.expect_value(t, cfg.app, "demo")
	testing.expect_value(t, cfg.debug, true)
	testing.expect_value(t, cfg.server.host, "0.0.0.0")
	testing.expect_value(t, cfg.server.port, i64(8443))
	testing.expect_value(t, cfg.server.tls, true)

	encoded, merr := ini.marshal(&cfg, .Ini, {}, &plan)
	testing.expect_value(t, merr, nil)
	defer delete(encoded)

	cfg2: Cfg
	uerr2 := ini.unmarshal(encoded, &cfg2, .Ini, {plan = &plan})
	testing.expect_value(t, uerr2, nil)
	defer delete(cfg2.app)
	defer delete(cfg2.server.host)
	testing.expect_value(t, cfg2.app, cfg.app)
	testing.expect_value(t, cfg2.debug, cfg.debug)
	testing.expect_value(t, cfg2.server.host, cfg.server.host)
	testing.expect_value(t, cfg2.server.port, cfg.server.port)
	testing.expect_value(t, cfg2.server.tls, cfg.server.tls)

	// `marshal_to`
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 128, context.allocator)
	defer bytes.buffer_destroy(&buf)
	testing.expect_value(t, ini.marshal_to(bytes.buffer_to_stream(&buf), &cfg, .Ini, {}, &plan), nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), string(encoded))
}

@(test)
schema_check_and_model_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. JSON Schema `check`
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	host_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {min_length = 1}, array = -1, object = -1})
	port_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Integer}, rules = {minimum = "1", maximum = "65535"}, array = -1, object = -1})
	false_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1})

	srv_members := make([]rules.Member, 2)
	srv_members[0] = {name = "host", node = host_n, required = true}
	srv_members[1] = {name = "port", node = port_n, required = true}
	append(&d.objects, rules.Object{members = srv_members, additional = false_n, keys = rules.NONE})

	srv_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

	root_members := make([]rules.Member, 1)
	root_members[0] = {name = "server", node = srv_n, required = true}
	append(&d.objects, rules.Object{members = root_members, additional = false_n, keys = rules.NONE})

	root := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})
	d.root = root

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	ok_src := transmute([]u8)string("[server]\nhost = localhost\nport = 8080\n")
	ok_res := ini.check(ok_src, &plan)
	ok_sink: check.Sink
	check.sink_init(&ok_sink)
	ok_res_s := ini.check(ok_src, &plan, .Ini, {}, &ok_sink)
	testkit.check_parity(t, &plan, ini.reads(.Ini), ini.as(.Ini), ok_src, true, ok_res, ok_res_s, &ok_sink)

	bad_src := transmute([]u8)string("[server]\nhost = localhost\nport = 99999\n")
	bad_res := ini.check(bad_src, &plan)
	bad_sink: check.Sink
	check.sink_init(&bad_sink)
	bad_res_s := ini.check(bad_src, &plan, .Ini, {}, &bad_sink)
	testkit.check_parity(t, &plan, ini.reads(.Ini), ini.as(.Ini), bad_src, false, bad_res, bad_res_s, &bad_sink)

	// G011-F06 + R1-C1: explicit .Refuse yields Duplicate_Key (and sink entry); foreign format refused.
	dup_chk_src := transmute([]u8)string("[server]\nhost = a\nhost = b\nport = 8080\n")
	ds: check.Sink
	check.sink_init(&ds)
	defer check.sink_destroy(&ds)
	dr := ini.check(dup_chk_src, &plan, .Ini, {dups = .Refuse}, &ds)
	testing.expect(t, !dr.valid && dr.err.kind == .Duplicate_Key && len(ds.entries) > 0)
	fcr := ini.check(ok_src, &plan, .Ini, {format = tape.Dsv_Options{}})
	testing.expect(t, !fcr.valid && fcr.err.kind == .Bad_Option && fcr.err.keyword == "format")

	// 2. Model `load` / `dump` / `dump_to` (including `.Last` dup fallback)
	Endpoint :: struct {
		host: string `model:"len>=1"`,
		port: i64    `model:">=1,<=65535"`,
	}
	App_Model :: struct {
		name:     string   `model:"len>=2"`,
		endpoint: Endpoint,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, merr := model.compile(&reg, App_Model)
	testing.expect_value(t, merr, nil)
	defer model.destroy(&m)

	orig := App_Model{name = "stury", endpoint = {host = "localhost", port = 8080}}
	ddoc, derr := model.dump_document(&m, &orig)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&ddoc)
	dumped, _, werr := ini.write(&ddoc)
	testing.expect_value(t, werr, nil)
	defer delete(dumped)

	loaded: App_Model
	lerr := ini.load(&m, dumped, &loaded)
	testing.expect_value(t, lerr, nil)
	defer delete(loaded.name)
	defer delete(loaded.endpoint.host)
	testing.expect_value(t, loaded.name, "stury")
	testing.expect_value(t, loaded.endpoint.host, "localhost")
	testing.expect_value(t, loaded.endpoint.port, i64(8080))

	// Load with `dups = .Last` exercises the document fallback path too.
	dup_ini := transmute([]u8)string("name = old\nname = stury\n[endpoint]\nhost = a\nhost = localhost\nport = 8080\n")
	loaded_dup: App_Model
	lderr := ini.load(&m, dup_ini, &loaded_dup, .Ini, nil, {dups = .Last})
	testing.expect_value(t, lderr, nil)
	defer delete(loaded_dup.name)
	defer delete(loaded_dup.endpoint.host)
	testing.expect_value(t, loaded_dup.name, "stury")
	testing.expect_value(t, loaded_dup.endpoint.host, "localhost")
	// G011-F06 + R1-C1: model.load explicit .Refuse yields Duplicate_Key; foreign format refused.
	l_ref := App_Model{}
	ls: model.Sink
	defer model.destroy(&ls)
	lr_err := ini.load(&m, dup_ini, &l_ref, .Ini, &ls, {dups = .Refuse})
	lme, lme_ok := lr_err.(model.Model_Error)
	testing.expect(t, lme_ok && lme.kind == .Duplicate_Key && len(ls.entries) > 0)
	lf_err := ini.load(&m, dumped, &l_ref, .Ini, nil, {format = tape.Dsv_Options{}})
	lfe, lfe_ok := lf_err.(model.Model_Error)
	testing.expect(t, lfe_ok && lfe.kind == .Bad_Option && lfe.want.text == "format")

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 128, context.allocator)
	defer bytes.buffer_destroy(&buf)
	_, wto_err := ini.write_to(bytes.buffer_to_stream(&buf), &ddoc)
	testing.expect_value(t, wto_err, nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), string(dumped))
}

@(test)
budgets_and_malformed_faults :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Budgets: depth, steps, nodes, memory.
	sec_src := transmute([]u8)string("[a]\nx = 1\n[b]\ny = 2\n")

	d_err := ini.validate(sec_src, .Ini, {budget = {depth = 1}})
	de, d_ok := d_err.(tape.Exceeded)
	testing.expect(t, d_ok && de.kind == .Depth && de.at == 0)

	s_err := ini.validate(sec_src, .Ini, {budget = {steps = 2}})
	se, s_ok := s_err.(tape.Exceeded)
	testing.expect(t, s_ok && se.kind == .Steps && se.at == 10)

	n_err := ini.validate(sec_src, .Ini, {budget = {nodes = 4}})
	ne, n_ok := n_err.(tape.Exceeded)
	testing.expect(t, n_ok && ne.kind == .Nodes)

	_, bn_err := ini.build(sec_src, .Ini, {budget = {nodes = 4}})
	bne, bn_ok := bn_err.(tape.Exceeded)
	testing.expect(t, bn_ok && bne.kind == .Nodes)

	// Tight memory budget fails with `.Memory`.
	big_sb: strings.Builder
	defer strings.builder_destroy(&big_sb)
	for i in 0 ..< 100 {
		fmt.sbprintf(&big_sb, "k%d = v%d\n", i, i)
	}
	mem_err := ini.validate(transmute([]u8)strings.to_string(big_sb), .Ini, {budget = {memory = 64}})
	me, m_ok := mem_err.(tape.Exceeded)
	testing.expect(t, m_ok && me.kind == .Memory)

	// Malformed inputs & exact fault offsets/kinds.
	Bad_Case :: struct {
		src:  string,
		kind: tape.Fault_Kind,
		at:   u64,
	}
	cases := [?]Bad_Case{
		{"= val\n", .Bad_Char, 0},                     // empty key
		{"just_a_key\n", .Bad_Char, 10},              // missing separator at EOL
		{"just_a_key", .Truncated, 10},               // missing separator at EOF
		{"[]\n", .Bad_Char, 1},                       // empty section
		{"[   ]\n", .Bad_Char, 4},                    // whitespace-only section
		{"[unclosed\n", .Bad_Char, 9},                // unclosed section at EOL
		{"[unclosed", .Truncated, 9},                 // unclosed section at EOF
		{"[ok] garbage\n", .Bad_Char, 5},             // trailing garbage after `]`
		{"k = \"unclosed", .Truncated, 13},           // unclosed double quote at EOF
		{"k = \"line\nbreak\"\n", .Bad_Char, 9},      // newline inside double quote
		{"k = 'unclosed", .Truncated, 13},            // unclosed single quote at EOF
		{"k = \"\\q\"\n", .Bad_Escape, 5},            // invalid escape
		{"k = \"ok\" junk\n", .Bad_Char, 9},          // trailing garbage after quote
		{"k = 'ok' junk\n", .Bad_Char, 9},            // trailing garbage after single quote
		{"k = \xFF\n", .Bad_Char, 4},                 // invalid UTF-8
		{"k = \xC3", .Truncated, 4},                  // cut UTF-8
		{"k = a\x01b\n", .Bad_Char, 5},               // control char
	}
	for c in cases {
		ferr := ini.validate(transmute([]u8)c.src)
		f, ok := ferr.(tape.Fault)
		testing.expectf(t, ok && f.kind == c.kind && f.at == c.at, "src %q: got %v, want %v @ %d", c.src, ferr, c.kind, c.at)
	}
}

@(test)
wide_section_and_many_sections_scaling :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	sb: strings.Builder
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "[wide]\n")
	for i in 0 ..< 2000 {
		fmt.sbprintf(&sb, "key_%04d = %d\n", i, i)
	}
	for s in 0 ..< 200 {
		fmt.sbprintf(&sb, "[sec_%03d]\nv = %d\n", s, s)
	}
	// Reopen `[wide]` at the end!
	strings.write_string(&sb, "[wide]\nkey_2000 = 2000\n")

	src := transmute([]u8)strings.to_string(sb)
	testing.expect_value(t, ini.validate(src, .Ini, {dups = .Refuse}), nil)

	doc, err := ini.build(src, .Ini, {dups = .Refuse})
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	wide_at, wp := tape.member({doc = &doc}, tape.ROOT, "wide")
	testing.expect_value(t, wp, tape.Presence.Found)
	n, lp, lerr := tape.length({doc = &doc}, wide_at, context.allocator)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, lp, tape.Presence.Found)
	testing.expect_value(t, n, 2001)

	last_at, last_p := tape.member({doc = &doc}, wide_at, "key_2000")
	testing.expect_value(t, last_p, tape.Presence.Found)
	num, nok := tape.node_number(&doc, last_at)
	testing.expect(t, nok && num.kind == .Int && i64(num.bits) == 2000)

	out, _, werr := ini.write(&doc)
	testing.expect_value(t, werr, nil)
	defer delete(out)
	testing.expect_value(t, ini.validate(out, .Ini, {dups = .Refuse}), nil)
}

@(test)
regression_long_stream_text_and_escapes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// >512 B double-quoted escaped string and continuation string: unbounded allocation-free `same_text` / `key_hash`.
	f := ini.as(.Ini)
	sb_esc: strings.Builder
	defer strings.builder_destroy(&sb_esc)
	sb_raw: strings.Builder
	defer strings.builder_destroy(&sb_raw)

	strings.write_string(&sb_esc, `a = "`)
	for i in 0 ..< 80 {
		strings.write_string(&sb_esc, `hello\n\x41\u00e9`)
		strings.write_string(&sb_raw, "hello\nA\u00e9")
		_ = i
	}
	strings.write_string(&sb_esc, "\"\n")

	esc_src := transmute([]u8)strings.to_string(sb_esc)
	raw_str := strings.to_string(sb_raw)
	raw_bytes := transmute([]u8)raw_str
	testing.expect(t, len(raw_bytes) > 600)

	doc, err := ini.build(esc_src)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	a_at, a_p := tape.member({doc = &doc}, tape.ROOT, "a")
	testing.expect_value(t, a_p, tape.Presence.Found)
	a_tok := doc.nodes[a_at]
	raw_tok := tape.Token{lo = 0, n = u32(len(raw_bytes)), kind = .String, role = .Value}

	testing.expect(t, f.same_text(esc_src, a_tok, raw_bytes, raw_tok))
	testing.expect(t, f.same_text(raw_bytes, raw_tok, esc_src, a_tok))
	testing.expect_value(t, f.key_hash(esc_src, a_tok), f.key_hash(raw_bytes, raw_tok))
	testing.expect_value(t, f.key_hash(esc_src, a_tok), tape.text_hash(raw_bytes))

	// Single-byte mismatch past byte 512 must return false.
	mut_raw := make([]u8, len(raw_bytes))
	defer delete(mut_raw)
	copy(mut_raw, raw_bytes)
	mut_raw[600] ~= 1
	testing.expect(t, !f.same_text(esc_src, a_tok, mut_raw, raw_tok))

	// >512 B continuation string.
	sb_cont: strings.Builder
	defer strings.builder_destroy(&sb_cont)
	sb_cont_raw: strings.Builder
	defer strings.builder_destroy(&sb_cont_raw)
	strings.write_string(&sb_cont, "c = ")
	for i in 0 ..< 80 {
		strings.write_string(&sb_cont, "chunk_0123 \\\n  ")
		strings.write_string(&sb_cont_raw, "chunk_0123 ")
		_ = i
	}
	strings.write_string(&sb_cont, "end\n")
	strings.write_string(&sb_cont_raw, "end")

	c_src := transmute([]u8)strings.to_string(sb_cont)
	c_want := transmute([]u8)strings.to_string(sb_cont_raw)
	cdoc, cerr := ini.build(c_src)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)
	c_at, _ := tape.member({doc = &cdoc}, tape.ROOT, "c")
	c_tok := cdoc.nodes[c_at]
	c_want_tok := tape.Token{lo = 0, n = u32(len(c_want)), kind = .String, role = .Value}
	testing.expect(t, f.same_text(c_src, c_tok, c_want, c_want_tok))
	testing.expect_value(t, f.key_hash(c_src, c_tok), tape.text_hash(c_want))
}

@(test)
regression_roundtrip_fidelity_del_bom_negzero_bytes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Raw `0x7F` (DEL) rejected in every position; escaped `\u007f` round-trips losslessly.
	for bad_del in ([?]string{"a\x7fb = 1\n", "[s\x7fe]\na = 1\n", "a = 'x\x7fy'\n", "a = \"x\x7fy\"\n", "a = x\x7fy\n", "\x7fa = 1\n"}) {
		ferr := ini.validate(transmute([]u8)bad_del)
		f, ok := ferr.(tape.Fault)
		testing.expectf(t, ok && f.kind == .Bad_Char, "DEL input %q: got %v", bad_del, ferr)
	}
	del_ok := transmute([]u8)string("a = \"x\\u007fy\"\n")
	del_doc, del_err := ini.build(del_ok)
	testing.expect_value(t, del_err, nil)
	defer tape.destroy(&del_doc)
	expect_member_str(t, &del_doc, tape.ROOT, "a", "x\x7fy")
	del_written, _, del_werr := ini.write(&del_doc)
	testing.expect_value(t, del_werr, nil)
	defer delete(del_written)
	testing.expect_value(t, string(del_written), "a = \"x\\u007fy\"\n")
	testing.expect_value(t, ini.validate(del_written), nil)

	// 2. `.Number` `-0` writes as `0` and re-parses as `.Number`, never mutating to string.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`{"z":-0}`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		out, _, werr := ini.write(&jdoc)
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), "z = 0\n")
		d2, e2 := ini.build(out)
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&d2)
		z_at, _ := tape.member({doc = &d2}, tape.ROOT, "z")
		testing.expect_value(t, d2.nodes[z_at].kind, tape.Kind.Number)
	}

	// 3. BOM-leading key refused in both general writer and fast writer.
	{
		jdoc, jerr := json.build(transmute([]u8)string("{\"\xEF\xBB\xBFbad\":1}"))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		_, _, werr := ini.write(&jdoc)
		ref, ok := werr.(ops_write.Refused)
		testing.expect(t, ok && ref.why == .No_Spelling)
	}
	{
		// Line 2 BOM-leading key parsed into native doc must also be refused by `write_ini_fast`.
		bom_doc, berr := ini.build(transmute([]u8)string("a = 1\n\xEF\xBB\xBFb = 2\n"))
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&bom_doc)
		_, _, werr := ini.write(&bom_doc)
		ref, ok := werr.(ops_write.Refused)
		testing.expect(t, ok && ref.why == .No_Spelling)
	}

	// 4. `.Bytes` whose base64 is `"true"` (`0xb6, 0xbb, 0x9e`) must be quoted so it re-parses as `.String`.
	if d2, res, ok := testkit.run_edit_doc(t, ini_ops(), "b = x\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		raw_true_b64 := [3]u8{0xb6, 0xbb, 0x9e}
		_, serr := edit.set_path(ov, {tape.Name("b")}, edit.val_bytes(raw_true_b64[:]))
		testing.expect_value(tt, serr, nil)
	}); ok {
		defer tape.destroy(&d2)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "b = \"true\"\n")
		b_at, _ := tape.member({doc = &d2}, tape.ROOT, "b")
		testing.expect_value(t, d2.nodes[b_at].kind, tape.Kind.String)
		expect_member_str(t, &d2, tape.ROOT, "b", "true")
	}

	// 5. Internal `\t` in keys and section names round-trips cleanly between parse and write.
	{
		tab_src := transmute([]u8)string("a\tb = 1\n\n[s\tt]\nc\td = ok\n")
		tdoc, terr := ini.build(tab_src)
		testing.expect_value(t, terr, nil)
		defer tape.destroy(&tdoc)
		tout, _, twerr := ini.write(&tdoc)
		testing.expect_value(t, twerr, nil)
		defer delete(tout)
		testing.expect_value(t, string(tout), string(tab_src))
		// Sorted path too!
		tout_s, _, twerr_s := ini.write(&tdoc, .Ini, {sort_keys = true})
		testing.expect_value(t, twerr_s, nil)
		defer delete(tout_s)
		testing.expect_value(t, string(tout_s), string(tab_src))
	}

	// 6. Fast & sorted writers round-trip duplicate scalar keys (default-built and `.All`, small & wide sections + globals).
	for sort in ([?]bool{false, true}) {
		dup_src := transmute([]u8)string("g = 1\ng = 2\n\n[s]\na = 1\na = 2\n")
		dup_doc, derr := ini.build(dup_src)
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dup_doc)
		out, _, werr := ini.write(&dup_doc, .Ini, {sort_keys = sort})
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), string(dup_src))
	}
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "[wide]\n")
		for i in 0 ..< 20 { fmt.sbprintf(&sb, "k%d = %d\n", i, i) }
		strings.write_string(&sb, "k5 = 999\n")
		wdoc, werr0 := ini.build(transmute([]u8)strings.to_string(sb), .Ini, {dups = .All})
		testing.expect_value(t, werr0, nil)
		defer tape.destroy(&wdoc)
		out, _, werr := ini.write(&wdoc)
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), strings.to_string(sb))
	}
}

@(test)
regression_schema_string_parity_continuations_and_steps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `ini.check` MUST keep `"null"`, `"-0"`, and `"1\\\n2"` as strings (never coerced by `.Plain`!).
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)
	str_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
	ms := make([]rules.Member, 3)
	ms[0] = {name = "a", node = str_n, required = true}
	ms[1] = {name = "b", node = str_n, required = true}
	ms[2] = {name = "c", node = str_n, required = true}
	append(&d.objects, rules.Object{members = ms, additional = rules.NONE, keys = rules.NONE})
	root := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	d.root = root
	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	src := transmute([]u8)string("a = null\nb = -0\nc = 1\\\n2\n")
	r1 := ini.check(src, &plan)
	s1: check.Sink
	check.sink_init(&s1)
	r1s := ini.check(src, &plan, .Ini, {}, &s1)
	testkit.check_parity(t, &plan, ini.reads(.Ini), ini.as(.Ini), src, true, r1, r1s, &s1)

	// `ini.check` rejects `.All` and out-of-range `dups`.
	bad_dup_res := ini.check(src, &plan, .Ini, {dups = .All})
	testing.expect(t, !bad_dup_res.valid && bad_dup_res.err.kind == .Bad_Option)
	oob_dup_res := ini.check(src, &plan, .Ini, {dups = tape.Duplicates(99)})
	testing.expect(t, !oob_dup_res.valid && oob_dup_res.err.kind == .Bad_Option)

	// 2. Line continuations before inline comments and blank lines trim trailing whitespace cleanly.
	cont_src := transmute([]u8)string("k1 = foo \\\n  # comment\nk2 = bar \\\n  \nk3 = a \\\n  b  # note\n")
	cdoc, cberr := ini.build(cont_src)
	testing.expect_value(t, cberr, nil)
	defer tape.destroy(&cdoc)
	expect_member_str(t, &cdoc, tape.ROOT, "k1", "foo")
	expect_member_str(t, &cdoc, tape.ROOT, "k2", "bar")
	expect_member_str(t, &cdoc, tape.ROOT, "k3", "a b")
	k1_at, _ := tape.member({doc = &cdoc}, tape.ROOT, "k1")
	k1_tok := cdoc.nodes[k1_at]
	// `val_hi` stops before `#`!
	testing.expect(t, k1_tok.lo + u64(k1_tok.n) <= u64(strings.index(string(cont_src), "# comment")))

	// 3. Reopened `[section]` headers decrement `steps_left` (prevents empty-reopen bypass).
	reopen_src := transmute([]u8)string("[a]\n[a]\n[a]\n")
	st_err := ini.validate(reopen_src, .Ini, {budget = {steps = 2}})
	se, s_ok := st_err.(tape.Exceeded)
	testing.expect(t, s_ok && se.kind == .Steps && se.at == 4)
}

@(test)
regression_edit_comments_globals_cr_and_negzero :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	ops := ini_ops()

	// 1. In-place scalar edit directly before `#` / `;` preserves inline comment.
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, "k = # note\nm =; semi\nh = foo #bar\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("k")}, edit.val_string("hello"))
		_, e2 := edit.set_path(ov, {tape.Name("m")}, edit.val_string("world"))
		_, e3 := edit.set_path(ov, {tape.Name("h")}, edit.val_string(""))
		testing.expect(tt, e1 == nil && e2 == nil && e3 == nil)
	}); ok {
		defer tape.destroy(&ndoc); defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "k = hello # note\nm = world ; semi\nh = \"\" #bar\n")
		expect_members_str(t, &ndoc, tape.ROOT, {{"k", "hello"}, {"m", "world"}, {"h", ""}})
	}

	// 2. Global insert when 0 existing global keys does NOT steal first `[section]`'s header comment.
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, "# server header\n[server]\nhost = localhost\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("app")}, edit.val_string("stury"))
		testing.expect_value(tt, e1, nil)
	}); ok {
		defer tape.destroy(&ndoc); defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "app = stury\n\n# server header\n[server]\nhost = localhost\n")
		srv_at, _ := tape.member({doc = &ndoc}, tape.ROOT, "server")
		found := false
		for f in tape.facts_of(&ndoc, srv_at) {
			if f.kind == .Comment && string(tape.fact_body(&ndoc, f)) == " server header" { found = true }
		}
		testing.expect(t, found)
	}

	// 3. Bare `\r` line deletion and `-0` number edit.
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, "a = 1\rb = 2\r", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
		_, e1 := edit.set_path(ov, {tape.Name("b")}, edit.val_number_text("-0"))
		testing.expect_value(tt, e1, nil)
	}); ok {
		defer tape.destroy(&ndoc); defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "b = 0\r")
		b_at, _ := tape.member({doc = &ndoc}, tape.ROOT, "b")
		testing.expect_value(t, ndoc.nodes[b_at].kind, tape.Kind.Number)
	}

	// 4. `.Base_Ref` scalar (pointing at a commented scalar) does NOT splice comments, and `.Raw` clears `.Subtree_Only`.
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, "# lead comment\na = hello # inline\nb = old\nc = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		a_base, _ := tape.member({doc = doc}, tape.ROOT, "a")
		_, e1 := edit.set_path(ov, {tape.Name("b")}, edit.val_base_ref(a_base))
		_, e2 := edit.set_path(ov, {tape.Name("c")}, edit.Edit_Value{kind = .Raw, text = "42"})
		testing.expect(tt, e1 == nil && e2 == nil)
	}); ok {
		defer tape.destroy(&ndoc); defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "# lead comment\na = hello # inline\nb = hello\nc = 42\n")
		expect_member_str(t, &ndoc, tape.ROOT, "b", "hello")
		c_at, _ := tape.member({doc = &ndoc}, tape.ROOT, "c")
		testing.expect_value(t, ndoc.nodes[c_at].kind, tape.Kind.Number)
	}
}

@(test)
regression_members_dedup_and_zero_alloc_validate :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `.Members` honors `opts.dups` (`.Default`/`.Last`, `.First`, `.All`) on both root and `[section]`.
	src := transmute([]u8)string("k = 1\nk = 2\n[a]\nx = 10\nx = 20\n")
	for sc in ([?]struct{ dups: tape.Duplicates, want: string, n: int }{
		{.Default, "2", 2},
		{.First, "1", 2},
	}) {
		rm := ini.records_open(src, .Members, .Ini, {dups = sc.dups})
		defer tape.destroy(&rm)
		out: [8]tape.Record
		n := ini.records_next(&rm, out[:])
		testing.expect_value(t, rm.err, nil)
		testing.expect_value(t, n, sc.n)
		testing.expect_value(t, string(src[out[0].lo:out[0].hi]), sc.want)
	}
	{
		rm := ini.records_open(src, .Members, .Ini, {dups = .All})
		defer tape.destroy(&rm)
		out: [8]tape.Record
		testing.expect_value(t, ini.records_validate(&rm, out[:]), 0)
		testing.expect_value(t, rm.err, nil)
		testing.expect_value(t, rm.index, u64(3))
	}
	{
		rs := ini.records_open(src, .Members, .Ini, {dups = .Last}, {tape.Name("a")})
		defer tape.destroy(&rs)
		out: [8]tape.Record
		testing.expect_value(t, ini.records_next(&rs, out[:]), 1)
		testing.expect_value(t, rs.err, nil)
		testing.expect_value(t, string(src[out[0].lo:out[0].hi]), "20")
	}
	// G002-F01: root .Members dedups section entries and updates sec.count for budget.nodes.
	for sc in ([?]struct{ dups: tape.Duplicates, want: string }{ {.Last, "20"}, {.First, "10"} }) {
		rm := ini.records_open(src, .Members, .Ini, {dups = sc.dups, budget = {nodes = 3}})
		defer tape.destroy(&rm)
		out: [8]tape.Record
		testing.expect_value(t, ini.records_next(&rm, out[:]), 2)
		testing.expect_value(t, rm.err, nil)
		testing.expect(t, strings.contains(string(src[out[1].lo:out[1].hi]), sc.want))
	}
	// R1-C3: .Members records_scan caps held tree + scan under budget.memory.
	{
		rm := ini.records_open(transmute([]u8)string("[a]\nx = 1\ny = 2\n[b]\nz = 3\n"), .Members, .Ini, {budget = {memory = 512}})
		defer tape.destroy(&rm)
		dm, _ := tape.demand_of([][]tape.Step{{}})
		defer tape.destroy(&dm)
		out: [4]tape.Record
		docs: [4]tape.Document
		n := ini.records_scan(&rm, &dm, out[:], docs[:])
		for i in 0 ..< n { tape.destroy(&docs[i]) }
		ex, ok := rm.err.(tape.Exceeded)
		testing.expect(t, ok && ex.kind == .Memory)
	}
	// R1-C4: non-zero outcome uses sec.close_hi, reporting Exceeded.Nodes (not Too_Wide).
	{
		wsrc := transmute([]u8)string("[s]\na=1\nb=2\n[tail]\npadding=01234567890123456789\n")
		rm := ini.records_open(wsrc, .Members, .Ini, {budget = {nodes = 3}})
		rm.max_bytes = 16
		defer tape.destroy(&rm)
		out: [4]tape.Record
		n := ini.records_validate(&rm, out[:])
		testing.expect(t, n >= 1)
		ex, ok := out[0].err.(tape.Exceeded)
		testing.expect(t, ok && ex.kind == .Nodes)
	}

	// 2. `.Members` enforces `budget.nodes` per record (not on whole-file open).
	{
		nsrc := transmute([]u8)string("[small]\nx = 1\n[big]\na = 1\nb = 2\n")
		rm := ini.records_open(nsrc, .Members, .Ini, {budget = {nodes = 3}})
		defer tape.destroy(&rm)
		out: [4]tape.Record
		n := ini.records_validate(&rm, out[:])
		testing.expect_value(t, rm.err, nil)
		testing.expect_value(t, rm.index, u64(2)) // `[small]` passed, `[big]` failed
		testing.expect_value(t, n, 1)            // `records_validate` collects only failing records
		ne, ok := out[0].err.(tape.Exceeded)
		testing.expect(t, ok && ne.kind == .Nodes)
		testing.expect_value(t, string(nsrc[out[0].key.lo:][:out[0].key.n]), "big")
	}

	// 3. Zero-allocation `ini.validate` on section-only INI (proven using `mem.nil_allocator()`!).
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		for s in 0 ..< 100 {
			fmt.sbprintf(&sb, "# comment %d\n[sec_%03d]\nkey_a = hello_world\nkey_b = %d\nkey_c = true\n\n", s, s, s)
		}
		sec_only := transmute([]u8)strings.to_string(sb)
		testing.expect_value(t, ini.validate(sec_only, .Ini, {}, mem.nil_allocator()), nil)
		// G011-F08 / R1-C2: zero-alloc validate with <= 32 globals, sections, and global-only .Refuse.
		testing.expect_value(t, ini.validate(transmute([]u8)string("a = 1\nb = 2\n[s]\nx = 3\n"), .Ini, {}, mem.nil_allocator()), nil)
		testing.expect_value(t, ini.validate(transmute([]u8)string("a = 1\nb = 2\n"), .Ini, {dups = .Refuse}, mem.nil_allocator()), nil)
		// R1-C1: opts.seed honored in validate/build.
		testing.expect_value(t, ini.validate(transmute([]u8)string("a = 1\nb = 2\na = 3\n"), .Ini, {dups = .Refuse, seed = 42}) != nil, true)
		// G011-F07: budget.nodes skips eager presize on sparse whitespace.
		tr: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tr, context.allocator)
		defer mem.tracking_allocator_destroy(&tr)
		ws := make([]u8, 65536)
		defer delete(ws)
		for i in 0 ..< len(ws) { ws[i] = '\n' }
		if d, e := ini.build(ws, .Ini, {budget = {nodes = 1}, scratch = mem.tracking_allocator(&tr)}); e == nil {
			tape.destroy(&d)
		}
		testing.expect(t, tr.peak_memory_allocated < 2048, "budget.nodes bypassed presize")
		// G275-F01: reopened section header inline comment preserved.
		if d, e := ini.build(transmute([]u8)string("[s] # one\na=1\n[s] # two\nb=2\n")); e == nil {
			defer tape.destroy(&d)
			out, _, werr := ini.write(&d)
			defer delete(out)
			testing.expect_value(t, werr, nil)
			testing.expect(t, strings.contains(string(out), "# one") && strings.contains(string(out), "# two"), string(out))
		}
		// R1-C3: skipped key/section emits no .Comment_Inline.
		pk := []tape.Step{tape.Name("keep")}
		dm, dmerr := tape.demand_of([][]tape.Step{pk})
		testing.expect_value(t, dmerr, nil)
		defer tape.destroy(&dm)
		if d, e := ini.scan(transmute([]u8)string("skip = 1 # dropped\n[skipsec] # dropped2\nx = 2\nkeep = 3\n"), &dm); e == nil {
			defer tape.destroy(&d)
			for f in d.facts {
				testing.expect(t, f.kind != .Comment_Inline, "unexpected Comment_Inline on skipped item")
			}
		}
	}
}

@(test)
regression_round2_edit_and_budget_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	ops := ini_ops()

	// 1. `commit_document` editing a reopened `[section]` document (`b.y` shrinks from `200000` to `2`; `a.z` stays intact).
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, "[a]\nx=1\n[b]\ny=200000\n[a]\nz=3\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("b"), tape.Name("y")}, edit.val_int(2))
		testing.expect_value(tt, serr, nil)
	}); ok {
		defer tape.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[a]\nx=1\n[b]\ny=2\n[a]\nz=3\n")
		a_at, ap := tape.member({doc = &ndoc}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		expect_member_int(t, &ndoc, a_at, "z", 3)
		b_at, _ := tape.member({doc = &ndoc}, tape.ROOT, "b")
		expect_member_int(t, &ndoc, b_at, "y", 2)
	}

	// 2. Editing/deleting/renaming keys in a duplicate-key base document (`.Default` and `.Last` / `.Dropped`) refuses without `--reflow` and succeeds with `reflow = true`.
	for p in ([?]tape.Duplicates{.Default, .Last}) {
		pol := p
		pops := ini_ops(&pol)
		orig := "a = 1\nb = 2\na = 3\n"
		del_a := proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
		}
		testkit.expect_edit_refusal(t, pops, orig, del_a, .Layout_Conflict, .Layout_Reflow_Needed)
		// Delete `a` must preserve `b = 2` and NOT resurrect `a = 1`.
		if ndoc, res, ok := testkit.run_edit_doc(t, pops, orig, del_a, {reflow = true}); ok {
			defer tape.destroy(&ndoc)
			defer edit.destroy_commit_result(&res)
			_, ap := tape.member({doc = &ndoc}, tape.ROOT, "a")
			testing.expect_value(t, ap, tape.Presence.Missing)
			expect_member_int(t, &ndoc, tape.ROOT, "b", 2)
		}
		ren_a := proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, rerr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, rerr, nil)
			testing.expect_value(tt, edit.rename_member(ov, rh, "a", "c"), nil)
		}
		testkit.expect_edit_refusal(t, pops, orig, ren_a, .Layout_Conflict, .Layout_Reflow_Needed)
		// Rename `a` -> `c` must keep `c = 3` and NOT resurrect `a = 1`.
		if ndoc, res, ok := testkit.run_edit_doc(t, pops, orig, ren_a, {reflow = true}); ok {
			defer tape.destroy(&ndoc)
			defer edit.destroy_commit_result(&res)
			_, ap := tape.member({doc = &ndoc}, tape.ROOT, "a")
			testing.expect_value(t, ap, tape.Presence.Missing)
			expect_member_int(t, &ndoc, tape.ROOT, "c", 3)
		}
	}

	// Duplicate keys inside `[section]` also refuse without `--reflow` and fall back cleanly with `reflow = true`.
	del_sx := proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("s"), tape.Name("x")}), nil)
	}
	testkit.expect_edit_refusal(t, ops, "[s]\nx = 1\ny = 2\nx = 3\n", del_sx, .Layout_Conflict, .Layout_Reflow_Needed)
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, "[s]\nx = 1\ny = 2\nx = 3\n", del_sx, {reflow = true}); ok {
		defer tape.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		s_at, _ := tape.member({doc = &ndoc}, tape.ROOT, "s")
		_, xp := tape.member({doc = &ndoc}, s_at, "x")
		testing.expect_value(t, xp, tape.Presence.Missing)
		expect_member_int(t, &ndoc, s_at, "y", 2)
	}

	// 3. Replacing `k="foo"# comment\n` with `""` quotes `""` so it re-parses as `k == ""` + `# comment`.
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, "k=\"foo\"# comment\nc:\"bar\"# colon\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("k")}, edit.val_string(""))
		testing.expect_value(tt, e1, nil)
		_, e2 := edit.set_path(ov, {tape.Name("c")}, edit.val_string(""))
		testing.expect_value(tt, e2, nil)
	}); ok {
		defer tape.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "k=\"\"# comment\nc:\"\"# colon\n")
		expect_members_str(t, &ndoc, tape.ROOT, {{"k", ""}, {"c", ""}})
		k_at, _ := tape.member({doc = &ndoc}, tape.ROOT, "k")
		has_comment := false
		for f in tape.facts_of(&ndoc, k_at) {
			if f.kind == .Comment_Inline && string(tape.fact_body(&ndoc, f)) == " comment" {
				has_comment = true
			}
		}
		testing.expect(t, has_comment)
	}

	// 4. Positional insert at index 0 inside a `[section]` and in root preserves member order!
	pos_src := "g1 = 1\ng2 = 2\n\n[s]\nx = 10\ny = 20\n"
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, pos_src, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, rerr := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, rerr, nil)
		_, ierr := edit.insert_member(ov, rh, 0, "g0", edit.val_int(0))
		testing.expect_value(tt, ierr, nil)
	}); ok {
		defer tape.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		ini_expect_keys(t, &ndoc, tape.ROOT, {"g0", "g1", "g2", "s"})
	}
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, pos_src, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		s_base, _ := tape.member({doc = doc}, tape.ROOT, "s")
		s_h, herr := edit.handle_for_base(ov, s_base)
		testing.expect_value(tt, herr, nil)
		_, ierr := edit.insert_member(ov, s_h, 0, "w", edit.val_int(5))
		testing.expect_value(tt, ierr, nil)
	}); ok {
		defer tape.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		s_at, _ := tape.member({doc = &ndoc}, tape.ROOT, "s")
		ini_expect_keys(t, &ndoc, s_at, {"w", "x", "y"})
	}

	// 5. `opts.dups = .Refuse` + tight `opts.budget.nodes` parity between `validate` and `build` (global & section).
	for bc in ([?]struct {
		src:       string,
		nodes:     u32,
		at:        u64,
		is_exceed: bool,
	}{
		{"a = 1\na = 2\n", 3, 6, false},
		{"[s]\nx = 1\nx = 2\n", 5, 10, false},
		{"a = 1\nb = 2\nb = 3\n", 3, 6, true},
	}) {
		raw := transmute([]u8)bc.src
		o := ini.Options{dups = .Refuse, budget = {nodes = bc.nodes}}
		verr := ini.validate(raw, .Ini, o)
		_, berr := ini.build(raw, .Ini, o)
		if bc.is_exceed {
			ve, vok := verr.(tape.Exceeded)
			be, bok := berr.(tape.Exceeded)
			testing.expect(t, vok && ve.kind == .Nodes && ve.at == bc.at)
			testing.expect(t, bok && be.kind == .Nodes && be.at == bc.at)
		} else {
			vf, vok := verr.(tape.Fault)
			bf, bok := berr.(tape.Fault)
			testing.expect(t, vok && vf.kind == .Duplicate_Key && vf.at == bc.at)
			testing.expect(t, bok && bf.kind == .Duplicate_Key && bf.at == bc.at)
		}
	}
}

@(test)
regression_round3_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	ops := ini_ops()

	// 1. Style preservation in `ini.write` (fast + general/sorted) and `ini.edit` (in-place + reflow).
	{
		src_str := "a = 'hello'\nb = \"world\"\nc = plain\n"
		src := transmute([]u8)src_str
		doc, err := ini.build(src)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		for sorted in ([2]bool{false, true}) {
			out, _, werr := ini.write(&doc, .Ini, {sort_keys = sorted})
			testing.expect_value(t, werr, nil)
			testing.expect_value(t, string(out), src_str)
			delete(out)
		}

		testkit.expect_edit(t, ops, src_str, "a = 'updated'\nb = \"second\"\nc = plain\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr1 := edit.set_path(ov, {tape.Name("a")}, edit.val_string("updated"))
			testing.expect_value(tt, serr1, nil)
			_, serr2 := edit.set_path(ov, {tape.Name("b")}, edit.val_string("second"))
			testing.expect_value(tt, serr2, nil)
		})
	}

	// 2. `edit.val_raw` rejects multi-line / comment injection payloads.
	for raw in ([?]string{"1\nc = 3", "1 # evil", "; comment", "# comment"}) {
		br := raw
		testkit.expect_edit_refusal(t, ops, "a = 1\nb = 2\n", &br, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, p: rawptr) {
			_, serr := edit.set_path(ov, {tape.Name("a")}, edit.Edit_Value{kind = .Raw, text = (^string)(p)^})
			testing.expect_value(tt, serr, nil)
		}, .Format_Impossible, .Unspellable_Value)
	}

	// 3. `fallback_full_spell` enforces `opts.budget` and propagates `dropped` facts.
	{
		doc, err := ini.build(transmute([]u8)string("[s]\na = 1\nb = 2\n"))
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("s"), tape.Name("c")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)
		_, cerr := ini.commit(&ov, .Ini, {reflow = true, budget = {nodes = 5}})
		exc, ok := cerr.(tape.Exceeded)
		testing.expectf(t, ok && exc.kind == .Nodes, "expected Exceeded.Nodes on reflow, got %v", cerr)
	}

	// 4. BOM preserved when deleting line 1 or first section; no spurious blank line on delete-at-EOF + insert.
	testkit.expect_edit(t, ops, "\xEF\xBB\xBFa = 1\nb = 2\n", "\xEF\xBB\xBFb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
	})
	testkit.expect_edit(t, ops, "a = 1\nb = 2", "a = 1\nc = 3\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("b")}), nil)
		_, serr := edit.set_path(ov, {tape.Name("c")}, edit.val_int(3))
		testing.expect_value(tt, serr, nil)
	})
	del_sec :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("sec")}), nil)
	}
	testkit.expect_edit(t, ops, "\xEF\xBB\xBF[sec]\na = 1\n[other]\nb = 2\n", "\xEF\xBB\xBF[other]\nb = 2\n", del_sec)
	testkit.expect_edit(t, ops, "\xEF\xBB\xBF[sec]\na = 1\n", "\xEF\xBB\xBF", del_sec)

	// 5. `.Concatenated` record `lo` skips leading UTF-8 BOM.
	{
		bom_src := transmute([]u8)string("\xEF\xBB\xBFa = 1\n")
		rec := ini.records_open(bom_src, .Concatenated)
		defer tape.destroy(&rec)
		out: [4]tape.Record
		n := ini.records_next(&rec, out[:])
		testing.expect_value(t, n, 1)
		testing.expect_value(t, out[0].lo, u64(3))
		testing.expect_value(t, out[0].hi, u64(len(bom_src)))
	}

	// 6. Root foot comment without any other comments is preserved by `ini.build`.
	{
		doc, err := ini.build(transmute([]u8)string("a = 1\n# trailing foot\n"))
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		out, _, werr := ini.write(&doc)
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect(t, strings.contains(string(out), "# trailing foot"), string(out))
	}

	// 7. Root `.Comment` inserts AFTER leading UTF-8 BOM (never before `\xEF\xBB\xBF`).
	testkit.expect_edit(t, ops, "\xEF\xBB\xBF[sec]\na = 1\n", "\xEF\xBB\xBF# header\n[sec]\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, herr := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, herr, nil)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {"header"}), nil)
	})
}

@(test)
test_edit_section_insert_and_delete_preserve_surrounding_bytes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := ini_ops()
	src := "; top\n[sec]\nkey = 1 ; inline\n; foot\n\n[other]\nx: 2\n"

	// A new section is appended at EOF; every existing byte, including `;` comments and `:` separators, stays put.
	testkit.expect_edit(t, ops, src, "; top\n[sec]\nkey = 1 ; inline\n; foot\n\n[other]\nx: 2\n\n[newsec]\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		nh, nerr := edit.insert_member(ov, rh, -1, "newsec", edit.val_object())
		testing.expect_value(tt, nerr, nil)
		_, aerr := edit.insert_member(ov, nh, -1, "a", edit.val_int(1))
		testing.expect_value(tt, aerr, nil)
	})

	// Deleting a section removes its block; `; foot` precedes `[other]` as a `.Comment` fact and stays preserved.
	testkit.expect_edit(t, ops, src, "; top\n; foot\n\n[other]\nx: 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("sec")}), nil)
	})
}

@(test)
test_edit_root_scalar_and_new_section_any_order :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := ini_ops()
	src := "[sec]\na=1\n"
	want := "topkey = 9\n\n[sec]\na=1\n\n[newsec]\nb = 2\n"

	// Scalar inserted before the new section: the scalar is a root key, before [sec].
	testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		_, e1 := edit.insert_member(ov, rh, -1, "topkey", edit.val_int(9))
		testing.expect_value(tt, e1, nil)
		nh, e2 := edit.insert_member(ov, rh, -1, "newsec", edit.val_object())
		testing.expect_value(tt, e2, nil)
		_, e3 := edit.insert_member(ov, nh, -1, "b", edit.val_int(2))
		testing.expect_value(tt, e3, nil)
	})

	// Section inserted before the scalar: same placement (scalar stays in the root, not in [newsec]).
	testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		nh, e1 := edit.insert_member(ov, rh, -1, "newsec", edit.val_object())
		testing.expect_value(tt, e1, nil)
		_, e2 := edit.insert_member(ov, nh, -1, "b", edit.val_int(2))
		testing.expect_value(tt, e2, nil)
		_, e3 := edit.insert_member(ov, rh, -1, "topkey", edit.val_int(9))
		testing.expect_value(tt, e3, nil)
	})
}

@(test)
test_edit_ini_reopened_comments_crlf_and_positional_section :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := ini_ops()

	// 1. Interleaved reopened sections refuse without `--reflow` and reflow cleanly under `reflow = true`.
	inter := "[a]\nx = 1\n[b]\ny = 2\n[a]\nz = 3\n"
	del_sec_a := proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
	}
	del_sec_b := proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("b")}), nil)
	}
	testkit.expect_edit_refusal(t, ops, inter, del_sec_a, .Layout_Conflict, .Layout_Reflow_Needed)
	testkit.expect_edit_refusal(t, ops, inter, del_sec_b, .Layout_Conflict, .Layout_Reflow_Needed)
	if new_doc1, res1, ok := testkit.run_edit_doc(t, ops, inter, del_sec_a, {reflow = true}); ok {
		defer tape.destroy(&new_doc1)
		defer edit.destroy_commit_result(&res1)
		_, pa := tape.member({doc = &new_doc1}, tape.ROOT, "a")
		testing.expect_value(t, pa, tape.Presence.Missing)
		b_at, pb := tape.member({doc = &new_doc1}, tape.ROOT, "b")
		testing.expect_value(t, pb, tape.Presence.Found)
		expect_member_str(t, &new_doc1, b_at, "y", "2")
	}
	if new_doc2, res2, ok := testkit.run_edit_doc(t, ops, inter, del_sec_b, {reflow = true}); ok {
		defer tape.destroy(&new_doc2)
		defer edit.destroy_commit_result(&res2)
		a_at, pa2 := tape.member({doc = &new_doc2}, tape.ROOT, "a")
		testing.expect_value(t, pa2, tape.Presence.Found)
		expect_members_str(t, &new_doc2, a_at, {{"x", "1"}, {"z", "3"}})
	}

	// 2. Consecutive reopened sections `[a]\n...\n[a]\n`: renaming `[a]` refuses without `--reflow` and reflows cleanly with `reflow = true`.
	ren_sec_a := proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		testing.expect_value(tt, edit.rename_member(ov, rh, "a", "a2"), nil)
	}
	testkit.expect_edit_refusal(t, ops, "[a]\nx = 1\n[a]\nz = 3\n", ren_sec_a, .Layout_Conflict, .Layout_Reflow_Needed)
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, "[a]\nx = 1\n[a]\nz = 3\n", ren_sec_a, {reflow = true}); ok {
		defer tape.destroy(&new_doc)
		defer edit.destroy_commit_result(&res)
		_, pa := tape.member({doc = &new_doc}, tape.ROOT, "a")
		testing.expect_value(t, pa, tape.Presence.Missing)
		a2_at, pa2 := tape.member({doc = &new_doc}, tape.ROOT, "a2")
		testing.expect_value(t, pa2, tape.Presence.Found)
		expect_members_str(t, &new_doc, a2_at, {{"x", "1"}, {"z", "3"}})
	}

	// 3. Deleting the last section preserves trailing root `.Comment_Foot`.
	testkit.expect_edit(t, ops, "[a]\nx = 1\n\n[b]\ny = 2\n# root foot\n", "[a]\nx = 1\n\n# root foot\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("b")}), nil)
	})

	// 4. CRLF blank-line detection and CRLF spelling for newly inserted sections; BOM-only has no spurious blank line.
	add_sec :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, vp: rawptr) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		nh, nerr := edit.insert_member(ov, rh, -1, "sec", edit.val_object())
		testing.expect_value(tt, nerr, nil)
		_, aerr := edit.insert_member(ov, nh, -1, "k", edit.val_int((^i64)(vp)^))
		testing.expect_value(tt, aerr, nil)
	}
	v2, v1: i64 = 2, 1
	testkit.expect_edit(t, ops, "a = 1\r\n", "a = 1\r\n\r\n[sec]\r\nk = 2\r\n", &v2, add_sec)
	testkit.expect_edit(t, ops, "\xEF\xBB\xBF", "\xEF\xBB\xBF[sec]\nk = 1\n", &v1, add_sec)

	// 5. Inserting a section before an existing surviving section preserves the requested order.
	if res, ok := testkit.run_edit(t, ops, "[second]\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		nh, nerr := edit.insert_member(ov, rh, 0, "first", edit.val_object())
		testing.expect_value(tt, nerr, nil)
		_, aerr := edit.insert_member(ov, nh, -1, "b", edit.val_int(2))
		testing.expect_value(tt, aerr, nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		i_first := strings.index(string(res.bytes), "[first]")
		i_second := strings.index(string(res.bytes), "[second]")
		testing.expectf(t, i_first >= 0 && i_second > i_first, "expected [first] before [second], got %q", string(res.bytes))
	}
}

@(test)
test_edit_ini_surgical_reorder_and_reflow_gate :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := ini_ops()

	// 1. Scalar reorder inside `[section]` preserves `;` comments, `:` separators, indent, and inline comments.
	{
		src := "; section lead\n[server]\n  ; about host\n  host : 127.0.0.1 ; local\n  port = 8080\n"
		want := "; section lead\n[server]\n  port = 8080\n  ; about host\n  host : 127.0.0.1 ; local\n"
		testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			sn, _ := tape.member({doc = doc}, tape.ROOT, "server")
			sh, herr := edit.handle_for_base(ov, sn)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, sh, {1, 0}), nil)
		})
	}

	// 2. Non-reopened `[section]` block reorder preserves `;`, `:`, indent, blank lines, and inner edits/appends.
	{
		src := "# Banner\n\n; Sec A\n[alpha]\n  a : 1 ; keep\n\n; Sec B\n[beta]\n  b : 2\n"
		want := "# Banner\n\n; Sec B\n[beta]\n  b : 9\n\n; Sec A\n[alpha]\n  a : 1 ; keep\n  extra = true\n"
		testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, herr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
			_, e1 := edit.set_path(ov, {tape.Name("beta"), tape.Name("b")}, edit.val_int(9))
			testing.expect_value(tt, e1, nil)
			_, e2 := edit.set_path(ov, {tape.Name("alpha"), tape.Name("extra")}, edit.val_bool(true))
			testing.expect_value(tt, e2, nil)
		})
	}

	// 3. Reopened `[section]` reorder refuses without `--reflow` and succeeds with `reflow = true`.
	{
		src := "[a]\nx = 1\n[b]\ny = 2\n[a]\nz = 3\n"
		reord := proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, herr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
		}
		testkit.expect_edit_refusal(t, ops, src, reord, .Layout_Conflict, .Layout_Reflow_Needed)
		if res, ok := testkit.run_edit(t, ops, src, reord, {reflow = true}); ok {
			defer edit.destroy_commit_result(&res)
			i_b := strings.index(string(res.bytes), "[b]")
			i_a := strings.index(string(res.bytes), "[a]")
			testing.expectf(t, i_b >= 0 && i_a > i_b, "expected [b] before [a], got %q", string(res.bytes))
		}
	}

	// 4. Root scalar insert immediately before a reordered `[section]` emits ahead of the moved section.
	{
		src := "g = 1\n[alpha]\na = 1\n[beta]\nb = 2\n"
		want := "g = 1\ng2 = 2\n[beta]\nb = 2\n[alpha]\na = 1\n"
		testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, e1 := edit.set_path(ov, {tape.Name("g2")}, edit.val_int(2))
			testing.expect_value(tt, e1, nil)
			rh, herr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, rh, {0, 2, 1, 3}), nil)
		})
	}

	// 5. EOF unterminated scalar with inline comment or empty-value edit retains suffix when reordered first.
	{
		testkit.expect_edit(t, ops, "[s]\na = 1\nb = 2", "[s]\nb = 2 # keep\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			sn, _ := tape.member({doc = doc}, tape.ROOT, "s")
			sh, herr := edit.handle_for_base(ov, sn)
			testing.expect_value(tt, herr, nil)
			bh, berr := edit.set_path(ov, {tape.Name("s"), tape.Name("b")}, edit.val_int(2))
			testing.expect_value(tt, berr, nil)
			testing.expect_value(tt, edit.set_fact(ov, bh, .Comment_Inline, {"keep"}), nil)
			testing.expect_value(tt, edit.reorder(ov, sh, {1, 0}), nil)
		})
		testkit.expect_edit(t, ops, "a = 1\nb =", "b = 2\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
			testing.expect_value(tt, serr, nil)
			rh, herr := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, herr, nil)
			testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
		})
	}

	// G011-F01: section .Comment_Inline splices after `]`.
	testkit.expect_edit(t, ops, "[s]\na = 1\n", "[s] # hi\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		sn, _ := tape.member({doc = doc}, tape.ROOT, "s")
		sh, _ := edit.handle_for_base(ov, sn)
		testing.expect_value(tt, edit.set_fact(ov, sh, .Comment_Inline, {"hi"}), nil)
	})
	// G011-F02: section names allow `=`/`:` and reject `]`.
	testkit.expect_edit(t, ops, "a = 1\n", "a = 1\n\n[a=b]\nx = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("a=b"), tape.Name("x")}, edit.val_int(1))
		testing.expect_value(tt, e1, nil)
	})
	testkit.expect_edit_refusal(t, ops, "[a]\nx = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.rename_member(ov, rh, "a", "a]b"), nil)
	}, .Format_Impossible, .Bad_Name)
	// G011-F03: non-root .Comment_Foot refused.
	testkit.expect_edit_refusal(t, ops, "[s]\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		sn, _ := tape.member({doc = doc}, tape.ROOT, "s")
		sh, _ := edit.handle_for_base(ov, sn)
		testing.expect_value(tt, edit.set_fact(ov, sh, .Comment_Foot, {"foot"}), nil)
	}, .Format_Impossible, .Fact_No_Place)
	// G011-F04: new root section inserts before existing trailing root .Comment_Foot.
	testkit.expect_edit(t, ops, "[a]\nx = 1\n# foot\n", "[a]\nx = 1\n\n[b]\ny = 2\n\n# foot\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("b"), tape.Name("y")}, edit.val_int(2))
		testing.expect_value(tt, e1, nil)
	})
	// G011-F05: ini_spell_section honors opts.indent (and >8 -> 2).
	if res, ok := testkit.run_edit(t, ops, "a = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("s"), tape.Name("x")}, edit.val_int(1))
		testing.expect_value(tt, e1, nil)
	}, {indent = 4}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a = 1\n\n[s]\n    x = 1\n")
	}
	// R1-C2: child+root insert at EOF without trailing newline emits one blank line.
	testkit.expect_edit(t, ops, "[s]\na = 1", "[s]\na = 1\nc = 3\n\n[t]\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("s"), tape.Name("c")}, edit.val_int(3))
		_, e2 := edit.set_path(ov, {tape.Name("t"), tape.Name("b")}, edit.val_int(2))
		testing.expect(tt, e1 == nil && e2 == nil)
	})
	// R1-C3: continuation line starting with `[` is not treated as a section header.
	testkit.expect_edit(t, ops, "[a]\nlist = hello \\\n  [not_a_sec]\n[b]\ny = 2\n", "[a]\nlist = hello \\\n  [not_a_sec]\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("b")}), nil)
	})
	// G011-F09: scalar reorder with blank gap refuses without reflow.
	testkit.expect_edit_refusal(t, ops, "a = 1\n\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	}, .Layout_Conflict, .Layout_Reflow_Needed)
	// G011-F10: section reorder with mixed gaps refuses without reflow.
	testkit.expect_edit_refusal(t, ops, "[a]\nx=1\n\n[b]\ny=2\n[c]\nz=3\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {2, 1, 0}), nil)
	}, .Layout_Conflict, .Layout_Reflow_Needed)
	// R1-C4: fast vs general writer agree on unescaped double-quoted string with literal `\t`.
	if td, terr := ini.build(transmute([]u8)string("k = \"a\tb\"\n")); terr == nil {
		defer tape.destroy(&td)
		wf, _, ef := ini.write(&td)
		wg, _, eg := ini.write(&td, .Ini, {indent = 2})
		defer delete(wf); defer delete(wg)
		testing.expect(t, ef == nil && eg == nil && string(wf) == string(wg))
	}
	// G002-F07: fast-path guard drops non-held facts identically to slow path.
	if gd, gerr := ini.build(transmute([]u8)string("k = 1\n")); gerr == nil {
		defer tape.destroy(&gd)
		extra_facts := [1]tape.Fact{{node = 0, kind = .Tag}}
		old_facts := gd.facts
		gd.facts = extra_facts[:]
		gd.present += {.Tag}
		defer { gd.facts = old_facts }
		out, dropped, werr := ini.write(&gd)
		defer delete(out)
		testing.expect(t, werr == nil && .Tag in dropped)
	}
}

@(test)
ini_edit_bad_reorder_refused_and_model_node_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := ini_ops()
	testkit.expect_edit_refusal(t, ops, "a = 1\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {0, 0}), nil)
	}, .Format_Impossible, .Bad_Order)

	Cfg :: struct { a: i64 `ini:"a"` }
	m, cerr := model.compile(nil, Cfg)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)
	out: Cfg
	lerr := ini.load(&m, transmute([]u8)string("a = 1\nu1 = 2\nu2 = 3\nu3 = 4\nu4 = 5\n"), &out, .Ini, nil, {budget = {nodes = 4}})
	defer model.error_destroy(lerr)
	te, is_te := lerr.(tape.Error)
	exc: tape.Exceeded
	is_exc := false
	if is_te { exc, is_exc = te.(tape.Exceeded) }
	testing.expectf(t, is_exc && exc.kind == .Nodes, "expected Exceeded.Nodes on skipped unknown fields, got %v", lerr)
}

@(test)
ini_edit_delete_respects_blank_line_comment_fence :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := ini_ops()
	// Deleting `[a]` preserves a comment attached to `[b]` and stops at blank lines.
	src := "# banner\n\n[a]\nx = 1\n\n# b header\n[b]\ny = 2\n"
	testkit.expect_edit(t, ops, src, "# banner\n\n# b header\n[b]\ny = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
	})
	// Global insert when no global keys exist does NOT steal `# banner` separated by a blank line.
	src2 := "# banner\n\n[s]\nk = v\n"
	res, ok := testkit.run_edit(t, ops, src2, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("g")}, edit.val_int(1))
		testing.expect_value(tt, err, nil)
	})
	if ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "# banner\n\ng = 1\n\n[s]"), string(res.bytes))
	}
}

@(test)
ini_edit_trailing_backslash_and_eof_continuations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops := ini_ops()

	// 1. Literal trailing `\` at EOF (no newline): insert scalar, insert section, and add root foot comment.
	{
		src := "BBBBBBBBBBB:BBBBBBBBBBBBBBBBBBBBB\\"
		want := "B:BBBBBBBBBBBBBBBBBBBBB\\ \nBBBBBBBB = 117\n"
		testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.handle_for_base(ov, tape.ROOT)
			testing.expect_value(tt, edit.rename_member(ov, rh, "BBBBBBBBBBB", "B"), nil)
			_, err := edit.set_path(ov, {tape.Name("BBBBBBBB")}, edit.val_int(117))
			testing.expect_value(tt, err, nil)
		})
		if doc, berr := ini.build(transmute([]u8)want); berr == nil {
			defer tape.destroy(&doc)
			expect_member_str(t, &doc, tape.ROOT, "B", "BBBBBBBBBBBBBBBBBBBBB\\")
		} else {
			testing.expect_value(t, berr, nil)
		}
	}
	testkit.expect_edit(t, ops, "k = val\\", "k = val\\ \n\n[s]\nx = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("s"), tape.Name("x")}, edit.val_int(1))
		testing.expect_value(tt, err, nil)
	})
	testkit.expect_edit(t, ops, "k = val\\", "k = val\\ \n# foot\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment_Foot, {"foot"}), nil)
	})
	// Section scalar ending in literal `\` at EOF: child insert, new section, and root foot comment.
	testkit.expect_edit(t, ops, "[a]\nk = val\\", "[a]\nk = val\\ \nm = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("a"), tape.Name("m")}, edit.val_int(2))
		testing.expect_value(tt, err, nil)
	})
	testkit.expect_edit(t, ops, "[a]\nk = val\\", "[a]\nk = val\\ \n\n[b]\ny = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("b"), tape.Name("y")}, edit.val_int(2))
		testing.expect_value(tt, err, nil)
	})
	testkit.expect_edit(t, ops, "[a]\nk = val\\", "[a]\nk = val\\ \n# foot\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment_Foot, {"foot"}), nil)
	})
	// Multi-line continuation ending in literal `\` at EOF.
	testkit.expect_edit(t, ops, "k = foo\\\n  bar\\", "k = foo\\\n  bar\\ \nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(tt, err, nil)
	})

	// 2. Open `\<eol>` continuation at EOF (LF, CRLF, bare CR): insert scalar, root foot comment, and value replacement stripping EOL.
	testkit.expect_edit(t, ops, "k = foo\\\n", "k = foo\\\n\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(tt, err, nil)
	})
	testkit.expect_edit(t, ops, "k = foo\\\r\n", "k = foo\\\r\n\r\nb = 2\r\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(tt, err, nil)
	})
	testkit.expect_edit(t, ops, "k = foo\\\r", "k = foo\\\r\n\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(tt, err, nil)
	})
	testkit.expect_edit(t, ops, "k = foo\\\n", "k = foo\\\n\n# foot\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment_Foot, {"foot"}), nil)
	})
	testkit.expect_edit(t, ops, "k = foo\\\n", "k = 42\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("k")}, edit.val_int(42))
		_, e2 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect(tt, e1 == nil && e2 == nil)
	})
	testkit.expect_edit(t, ops, "k = foo\\\n", "k = \nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("k")}, edit.val_string(""))
		_, e2 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect(tt, e1 == nil && e2 == nil)
	})

	// 3. Reordering EOF scalars and sections ending in `\` or `\<eol>`.
	testkit.expect_edit(t, ops, "a = 1\nb = foo\\", "b = foo\\ \na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit(t, ops, "a = 1\nb = foo\\\n", "b = foo\\\n\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit(t, ops, "a = 1\nb = foo\\\n", "b = 42\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(42))
		testing.expect_value(tt, e1, nil)
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit(t, ops, "[a]\nx = 1\n[b]\ny = foo\\", "[b]\ny = foo\\ \n[a]\nx = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit(t, ops, "[a]\nx = 1\n[b]\ny = foo\\\n", "[b]\ny = foo\\\n\n[a]\nx = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit(t, ops, "[a]\nx = 1\n[b]\ny = foo\\", "[b]\ny = foo\\ \nz = 2\n[a]\nx = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("b"), tape.Name("z")}, edit.val_int(2))
		testing.expect_value(tt, e1, nil)
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})

	// 4. Deleting an inline comment after a trailing `\` or open continuation does not swallow the next line.
	testkit.expect_edit(t, ops, "k = foo\\ # old\nb = 2\n", "k = foo\\ \nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		kn, _ := tape.member({doc = doc}, tape.ROOT, "k")
		kh, _ := edit.handle_for_base(ov, kn)
		testing.expect_value(tt, edit.del_fact(ov, kh, .Comment_Inline), nil)
	})
	testkit.expect_edit(t, ops, "k = foo\\\n  # old", "k = foo\\\n\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		kn, _ := tape.member({doc = doc}, tape.ROOT, "k")
		kh, _ := edit.handle_for_base(ov, kn)
		testing.expect_value(tt, edit.del_fact(ov, kh, .Comment_Inline), nil)
		_, err := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(tt, err, nil)
	})

	// 5. EOF point splice ordering (empty value edit, inline comment) before EOF appends and root foot comments.
	testkit.expect_edit(t, ops, "k =", "k = 42\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("k")}, edit.val_int(42))
		_, e2 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect(tt, e1 == nil && e2 == nil)
	})
	testkit.expect_edit(t, ops, "k = 1", "k = 1 # hi\nb = 2\n# foot\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		kn, _ := tape.member({doc = doc}, tape.ROOT, "k")
		kh, _ := edit.handle_for_base(ov, kn)
		testing.expect_value(tt, edit.set_fact(ov, kh, .Comment_Inline, {"hi"}), nil)
		_, e1 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(tt, e1, nil)
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment_Foot, {"foot"}), nil)
	})
	testkit.expect_edit(t, ops, "k = foo\\\n", "k = foo\\\n # hi\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		kn, _ := tape.member({doc = doc}, tape.ROOT, "k")
		kh, _ := edit.handle_for_base(ov, kn)
		testing.expect_value(tt, edit.set_fact(ov, kh, .Comment_Inline, {"hi"}), nil)
		_, e1 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(tt, e1, nil)
	})

	// 6. Raw value ending in `\` before newline or EOF insert stays literal.
	testkit.expect_edit(t, ops, "k = 1\nb = 2\n", "k = foo\\ \nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("k")}, edit.Edit_Value{kind = .Raw, text = "foo\\"})
		testing.expect_value(tt, err, nil)
	})
	testkit.expect_edit(t, ops, "k = 1", "k = foo\\ \nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("k")}, edit.Edit_Value{kind = .Raw, text = "foo\\"})
		_, e2 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect(tt, e1 == nil && e2 == nil)
	})

	// 7. Root head comment stays at top on scalar or section reorder; duplicate section rename refuses.
	testkit.expect_edit(t, ops, "a = 1\nb = 2\n", "# banner\nb = 2\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {"banner"}), nil)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit(t, ops, "[a]\nx = 1\n\n[b]\ny = 2\n", "# banner\n[b]\ny = 2\n\n[a]\nx = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {"banner"}), nil)
		testing.expect_value(tt, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit_refusal(t, ops, "[a]\nx = 1\n[b]\ny = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, edit.rename_member(ov, rh, "a", "b"), nil)
	}, .Format_Impossible, .Unspellable_Value)
}
