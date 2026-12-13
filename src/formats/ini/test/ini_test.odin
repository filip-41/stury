package ini_tests

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/ini"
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
ini_edit_expect :: proc(t: ^testing.T, src: string, mutate: proc(t: ^testing.T, ov: ^ini.Overlay), want: string, loc := #caller_location) {
	doc, err := ini.build(transmute([]u8)src)
	defer ini.destroy(&doc)
	testing.expect_value(t, err, nil, loc = loc)
	ov: ini.Overlay
	testing.expect_value(t, ini.edit_init(&ov, &doc), nil, loc = loc)
	defer ini.edit_destroy(&ov)
	mutate(t, &ov)
	res, cerr := ini.commit(&ov)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, cerr, nil, loc = loc)
	testing.expect_value(t, string(res.bytes), want, loc = loc)
}

@(private = "file")
ini_expect_keys :: proc(t: ^testing.T, doc: ^tape.Document, parent: tape.Node_Index, want: []string, loc := #caller_location) {
	r := ini.Reader{doc = doc}
	ch, _, cherr := ini.children(r, parent, context.allocator)
	testing.expect_value(t, cherr, nil, loc = loc)
	defer tape.destroy_children(&ch)
	keys: [dynamic]string
	defer delete(keys)
	for {
		kn, _, np := ini.next_child(r, &ch)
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
		defer ini.destroy(&doc)
		testing.expect_value(t, doc.nodes[tape.ROOT].kind, tape.Kind.Object)
		n, p, lerr := ini.length({doc = &doc}, tape.ROOT, context.allocator)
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
	defer ini.destroy(&doc)

	expect_member_str(t, &doc, tape.ROOT, "app", "stury")
	expect_member_str(t, &doc, tape.ROOT, "empty", "")
	expect_member_str(t, &doc, tape.ROOT, "neg_zero", "-0")
	expect_member_str(t, &doc, tape.ROOT, "leading_zero", "007")
	expect_member_str(t, &doc, tape.ROOT, "color", "#ff0000")
	expect_member_str(t, &doc, tape.ROOT, "url", "https://a.b#c")
	expect_member_str(t, &doc, tape.ROOT, "semi", "a;b")
	expect_member_str(t, &doc, tape.ROOT, "win_path", `C:\Users\filip`)

	// Verify inferred kinds.
	dbg_at, _ := ini.member({doc = &doc}, tape.ROOT, "debug")
	testing.expect_value(t, doc.nodes[dbg_at].kind, tape.Kind.True)

	ratio_at, _ := ini.member({doc = &doc}, tape.ROOT, "ratio")
	testing.expect_value(t, doc.nodes[ratio_at].kind, tape.Kind.Number)
	rnum, rok := ini.node_number(&doc, ratio_at)
	testing.expect(t, rok && rnum.kind == .Float && transmute(f64)rnum.bits == 3.5)

	nz_at, _ := ini.member({doc = &doc}, tape.ROOT, "neg_zero")
	testing.expect_value(t, doc.nodes[nz_at].kind, tape.Kind.String)
	testing.expect_value(t, ini.style(&doc, nz_at), tape.Style.Plain)

	empty_at, _ := ini.member({doc = &doc}, tape.ROOT, "empty")
	testing.expect_value(t, doc.nodes[empty_at].kind, tape.Kind.String)

	// Reopened `[server]` merged in original order (`server` stays before `other`, and `timeout` joins `server`).
	srv_at, srv_p := ini.member({doc = &doc}, tape.ROOT, "server")
	testing.expect_value(t, srv_p, tape.Presence.Found)
	testing.expect_value(t, doc.nodes[srv_at].kind, tape.Kind.Object)
	expect_member_str(t, &doc, srv_at, "host", "localhost")

	port_at, _ := ini.member({doc = &doc}, srv_at, "port")
	testing.expect_value(t, doc.nodes[port_at].kind, tape.Kind.Number)
	pnum, pok := ini.node_number(&doc, port_at)
	testing.expect(t, pok && pnum.kind == .Int && i64(pnum.bits) == 8080)

	tls_at, _ := ini.member({doc = &doc}, srv_at, "tls")
	testing.expect_value(t, doc.nodes[tls_at].kind, tape.Kind.False)

	to_at, to_p := ini.member({doc = &doc}, srv_at, "timeout")
	testing.expect_value(t, to_p, tape.Presence.Found)
	tonum, took := ini.node_number(&doc, to_at)
	testing.expect(t, took && tonum.kind == .Int && i64(tonum.bits) == 30)

	// Check section order: `server` comes before `other`.
	r := ini.Reader{doc = &doc}
	ch, _, cerr := ini.children(r, tape.ROOT, context.allocator)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy_children(&ch)
	seen_server, seen_other_after_server := false, false
	for {
		kn, _, np := ini.next_child(r, &ch)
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
	defer ini.destroy(&doc)

	expect_member_str(t, &doc, tape.ROOT, "dq", "hello\n\t\"world\"A\u00e9\U0001F600;#\x00\b\f")
	expect_member_str(t, &doc, tape.ROOT, "sq", `literal\n\t"quotes"`)
	expect_member_str(t, &doc, tape.ROOT, "plain_dq", "no escapes")
	expect_member_str(t, &doc, tape.ROOT, "cont", "hello world again")
	expect_member_str(t, &doc, tape.ROOT, "tight_cont", "foobar")
	expect_member_str(t, &doc, tape.ROOT, "dq_num", "42")
	expect_member_str(t, &doc, tape.ROOT, "sq_bool", "true")

	// Verify style facts on nodes.
	dq_at, _ := ini.member({doc = &doc}, tape.ROOT, "dq")
	sq_at, _ := ini.member({doc = &doc}, tape.ROOT, "sq")
	plain_dq_at, _ := ini.member({doc = &doc}, tape.ROOT, "plain_dq")
	cont_at, _ := ini.member({doc = &doc}, tape.ROOT, "cont")

	testing.expect_value(t, ini.style(&doc, dq_at), tape.Style.Double)
	testing.expect_value(t, ini.style(&doc, sq_at), tape.Style.Single)
	testing.expect_value(t, ini.style(&doc, plain_dq_at), tape.Style.Double)
	testing.expect_value(t, ini.style(&doc, cont_at), tape.Style.Plain)
	// Plain double-quoted string with no escapes should NOT set `SPELLING_DECODE`.
	testing.expect(t, doc.nodes[plain_dq_at].spelling & tape.SPELLING_DECODE == 0)
	testing.expect(t, doc.nodes[dq_at].spelling & tape.SPELLING_DECODE != 0)
	testing.expect(t, doc.nodes[cont_at].spelling & tape.SPELLING_DECODE != 0)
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
	defer ini.destroy(&doc)

	expect_member_str(t, &doc, tape.ROOT, "empty_semi", "")
	expect_member_str(t, &doc, tape.ROOT, "empty_hash", "")
	expect_member_str(t, &doc, tape.ROOT, "hex_color", "#ff00aa")

	testing.expect(t, .Comment in doc.present)
	testing.expect(t, .Comment_Inline in doc.present)
	testing.expect(t, .Comment_Foot in doc.present)
	testing.expect(t, .Style in doc.present)

	// Verify specific attached comments.
	root_facts := ini.facts_of(&doc, tape.ROOT)
	has_head, has_foot := false, false
	for f in root_facts {
		body := string(tape.fact_body(&doc, f))
		if f.kind == .Comment && body == " root header" {
			has_head = true
		}
		if f.kind == .Comment_Foot && body == " trailing foot" {
			has_foot = true
		}
	}
	testing.expect(t, has_head && has_foot)

	sec_at, _ := ini.member({doc = &doc}, tape.ROOT, "sec")
	sec_facts := ini.facts_of(&doc, sec_at)
	has_sec_head, has_sec_inline := false, false
	for f in sec_facts {
		if f.kind == .Comment && string(tape.fact_body(&doc, f)) == " before section" {
			has_sec_head = true
		}
		if f.kind == .Comment_Inline && string(tape.fact_body(&doc, f)) == " sec inline" {
			has_sec_inline = true
		}
	}
	testing.expect(t, has_sec_head && has_sec_inline)
}

@(test)
duplicate_policies_and_collisions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	dup_src := transmute([]u8)string("k = 1\nk = 2\n[s]\nx = first\n[s]\nx = second\n")

	// Default -> Last
	doc_def, err_def := ini.build(dup_src)
	testing.expect_value(t, err_def, nil)
	defer ini.destroy(&doc_def)
	k_def, _ := ini.member({doc = &doc_def}, tape.ROOT, "k")
	n_def, _ := ini.node_number(&doc_def, k_def)
	testing.expect_value(t, i64(n_def.bits), i64(2))
	s_def, _ := ini.member({doc = &doc_def}, tape.ROOT, "s")
	expect_member_str(t, &doc_def, s_def, "x", "second")

	// Last
	doc_last, err_last := ini.build(dup_src, .Ini, {dups = .Last})
	testing.expect_value(t, err_last, nil)
	defer ini.destroy(&doc_last)
	k_last, _ := ini.member({doc = &doc_last}, tape.ROOT, "k")
	n_last, _ := ini.node_number(&doc_last, k_last)
	testing.expect_value(t, i64(n_last.bits), i64(2))

	// First
	doc_first, err_first := ini.build(dup_src, .Ini, {dups = .First})
	testing.expect_value(t, err_first, nil)
	defer ini.destroy(&doc_first)
	k_first, _ := ini.member({doc = &doc_first}, tape.ROOT, "k")
	n_first, _ := ini.node_number(&doc_first, k_first)
	testing.expect_value(t, i64(n_first.bits), i64(1))
	s_first, _ := ini.member({doc = &doc_first}, tape.ROOT, "s")
	expect_member_str(t, &doc_first, s_first, "x", "first")

	// All: keeps both members in `doc.nodes`
	doc_all, err_all := ini.build(dup_src, .Ini, {dups = .All})
	testing.expect_value(t, err_all, nil)
	defer ini.destroy(&doc_all)
	r_all := ini.Reader{doc = &doc_all}
	c_all, _, _ := ini.children(r_all, tape.ROOT, context.allocator)
	defer tape.destroy_children(&c_all)
	k_count := 0
	for {
		kn, _, np := ini.next_child(r_all, &c_all, .Group)
		if np != .Found {
			break
		}
		if read_str(&doc_all, kn) == "k" {
			k_count += 1
		}
	}
	testing.expect_value(t, k_count, 2)

	// Refuse: fails in `validate`, `build`, `find`, `scan`!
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
find_and_scan :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("g = top\n[db]\nhost = db.local\nport = 5432\n[cache]\nhost = redis.local\n")

	ans, ferr := ini.find(src, {tape.Name("db"), tape.Name("host")})
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, ans.outcome, tape.Presence.Found)
	testing.expect_value(t, string(src[ans.lo:ans.hi]), "db.local")

	ans_stop, serr := ini.find(src, {tape.Name("g")}, .Ini, {stop_early = true}, {dups = .First})
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, ans_stop.outcome, tape.Presence.Found)
	testing.expect_value(t, string(src[ans_stop.lo:ans_stop.hi]), "top")

	miss, merr := ini.find(src, {tape.Name("db"), tape.Name("nope")})
	testing.expect_value(t, merr, nil)
	testing.expect_value(t, miss.outcome, tape.Presence.Missing)

	wrong, werr := ini.find(src, {tape.Name("g"), tape.Name("sub")})
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, wrong.outcome, tape.Presence.Wrong_Kind)

	// Scan multiple paths into partial document.
	p1 := []tape.Step{tape.Name("g")}
	p2 := []tape.Step{tape.Name("db"), tape.Name("port")}
	p3 := []tape.Step{tape.Name("cache"), tape.Name("host")}
	dm, derr := ini.demand_of([][]tape.Step{p1, p2, p3})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	pdoc, scerr := ini.scan(src, &dm)
	testing.expect_value(t, scerr, nil)
	defer ini.destroy(&pdoc)

	expect_member_str(t, &pdoc, tape.ROOT, "g", "top")
	db_at, _ := ini.member({doc = &pdoc}, tape.ROOT, "db")
	port_at, _ := ini.member({doc = &pdoc}, db_at, "port")
	pnum, _ := ini.node_number(&pdoc, port_at)
	testing.expect_value(t, i64(pnum.bits), i64(5432))
	cache_at, _ := ini.member({doc = &pdoc}, tape.ROOT, "cache")
	expect_member_str(t, &pdoc, cache_at, "host", "redis.local")
}

@(test)
records_concatenated_and_members :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("g = 1\n[a]\nx = 10\ny = 20\n[b]\nz = 30\n")

	// 1. `.Concatenated`
	rc := ini.records_open(src, .Concatenated)
	defer tape.destroy(&rc)
	out_c: [4]tape.Record
	ans_c: [4]tape.Span_Answer
	nc := ini.records_find(&rc, {tape.Name("a"), tape.Name("y")}, out_c[:], ans_c[:])
	testing.expect_value(t, nc, 1)
	testing.expect_value(t, rc.err, nil)
	testing.expect_value(t, ans_c[0].outcome, tape.Presence.Found)
	testing.expect_value(t, string(src[ans_c[0].lo:ans_c[0].hi]), "20")

	// 2. `.Members` over root (yields `g`, `a`, `b`)
	rm := ini.records_open(src, .Members)
	defer tape.destroy(&rm)
	out_m: [8]tape.Record
	ans_m: [8]tape.Span_Answer
	nm := ini.records_find(&rm, {tape.Name("x")}, out_m[:], ans_m[:])
	testing.expect_value(t, nm, 3)
	testing.expect_value(t, rm.err, nil)
	testing.expect_value(t, string(src[out_m[0].key.lo:][:out_m[0].key.n]), "g")
	testing.expect_value(t, ans_m[0].outcome, tape.Presence.Wrong_Kind)
	testing.expect_value(t, string(src[out_m[1].key.lo:][:out_m[1].key.n]), "a")
	testing.expect_value(t, ans_m[1].outcome, tape.Presence.Found)
	testing.expect_value(t, string(src[ans_m[1].lo:ans_m[1].hi]), "10")
	testing.expect_value(t, string(src[out_m[2].key.lo:][:out_m[2].key.n]), "b")
	testing.expect_value(t, ans_m[2].outcome, tape.Presence.Missing)

	// 3. `.Members` with path `[a]` (yields `x`, `y`)
	rs := ini.records_open(src, .Members, .Ini, {}, {tape.Name("a")})
	defer tape.destroy(&rs)
	out_s: [8]tape.Record
	docs_s: [8]tape.Document
	dm, _ := ini.demand_of([][]tape.Step{{}})
	defer tape.destroy(&dm)
	ns := ini.records_scan(&rs, &dm, out_s[:], docs_s[:])
	testing.expect_value(t, ns, 2)
	testing.expect_value(t, rs.err, nil)
	testing.expect_value(t, string(src[out_s[0].key.lo:][:out_s[0].key.n]), "x")
	testing.expect_value(t, string(src[out_s[1].key.lo:][:out_s[1].key.n]), "y")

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
	defer ini.destroy(&doc)

	out, dropped, werr := ini.write(&doc, .Ini, {sort_keys = true})
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, tape.Facts{})
	defer delete(out)

	// Re-parse written output and verify semantic equivalence & comments preserved!
	doc2, err2 := ini.build(out)
	testing.expect_value(t, err2, nil)
	defer ini.destroy(&doc2)
	expect_member_str(t, &doc2, tape.ROOT, "a", "true")
	expect_member_str(t, &doc2, tape.ROOT, "empty", "")
	expect_member_str(t, &doc2, tape.ROOT, "spaced", " hi ")
	expect_member_str(t, &doc2, tape.ROOT, "z", "plain")
	alpha_at, _ := ini.member({doc = &doc2}, tape.ROOT, "alpha")
	expect_member_str(t, &doc2, alpha_at, "a", "a\nb")
	beta_at, _ := ini.member({doc = &doc2}, tape.ROOT, "beta")
	expect_member_str(t, &doc2, beta_at, "k", "#ff0000")
	testing.expect(t, .Comment in doc2.present && .Comment_Inline in doc2.present && .Comment_Foot in doc2.present)

	// Verify `write_to` matches `write`.
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256, context.allocator)
	defer bytes.buffer_destroy(&buf)
	_, wto_err := ini.write_to(bytes.buffer_to_stream(&buf), &doc, .Ini, {sort_keys = true})
	testing.expect_value(t, wto_err, nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), string(out))

	// Streaming `Writer` with `ascii = true`.
	w: ini.Writer
	testing.expect_value(t, ini.writer_start(&w, .Ini, {ascii = true}), nil)
	testing.expect_value(t, ini.token(&w, .Object), nil)
	testing.expect_value(t, ini.token(&w, .Key, "greet"), nil)
	testing.expect_value(t, ini.token(&w, .String, "caf\u00e9"), nil)
	testing.expect_value(t, ini.token(&w, .Key, "sec"), nil)
	testing.expect_value(t, ini.token(&w, .Object), nil)
	testing.expect_value(t, ini.token(&w, .Key, "n"), nil)
	testing.expect_value(t, ini.token(&w, .Number, "7"), nil)
	testing.expect_value(t, ini.token(&w, .Close), nil)
	testing.expect_value(t, ini.token(&w, .Close), nil)
	wbytes, wend_err := ini.writer_end(&w)
	testing.expect_value(t, wend_err, nil)
	defer delete(wbytes)
	testing.expect_value(t, string(wbytes), "greet = \"caf\\u00e9\"\n\n[sec]\nn = 7\n")

	// Refusals: non-object root, nested object depth > 2, array, null, invalid key, duplicate section/key collision.
	Tok :: struct {
		kind: ini.Token_Kind,
		text: string,
	}
	for seq in ([?][]Tok{
		{{.Array, ""}, {.Close, ""}},                                                                                                         // non-object root
		{{.Object, ""}, {.Key, "a"}, {.Object, ""}, {.Key, "b"}, {.Object, ""}, {.Close, ""}, {.Close, ""}, {.Close, ""}},                    // depth > 2
		{{.Object, ""}, {.Key, "k"}, {.Null, ""}, {.Close, ""}},                                                                              // null refused
		{{.Object, ""}, {.Key, "s"}, {.Number, "1"}, {.Key, "s"}, {.Object, ""}, {.Close, ""}, {.Close, ""}},                                 // section colliding with global
		{{.Object, ""}, {.Key, "a=b"}, {.Number, "1"}, {.Close, ""}},                                                                         // invalid key
	}) {
		wr: ini.Writer
		testing.expect_value(t, ini.writer_start(&wr), nil)
		for tk in seq {
			testing.expect_value(t, ini.token(&wr, tk.kind, tk.text), nil)
		}
		_, rerr := ini.writer_end(&wr)
		ref, ok := rerr.(ops_write.Refused)
		testing.expect(t, ok && ref.why == .No_Spelling)
	}
	// Duplicate scalar keys round-trip cleanly (last-wins on read, matching default INI grammar).
	{
		wr: ini.Writer
		testing.expect_value(t, ini.writer_start(&wr), nil)
		for tk in ([?]Tok{{.Object, ""}, {.Key, "k"}, {.Number, "1"}, {.Key, "k"}, {.Number, "2"}, {.Close, ""}}) {
			testing.expect_value(t, ini.token(&wr, tk.kind, tk.text), nil)
		}
		wout, rerr := ini.writer_end(&wr)
		testing.expect_value(t, rerr, nil)
		defer delete(wout)
		testing.expect_value(t, string(wout), "k = 1\nk = 2\n")
	}
}

@(test)
edit_lossless_inplace_and_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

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

	doc, err := ini.build(transmute([]u8)orig)
	testing.expect_value(t, err, nil)
	defer ini.destroy(&doc)

	// 1. Clean overlay -> verbatim pass-through!
	{
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		res, cerr := ini.commit(&ov)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), orig)
	}

	// 2. In-place value edit + delete + rename + insert inside section -> preserves untouched bytes & comments!
	{
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)

		_, e1 := edit.set_path(&ov, {tape.Name("app")}, edit.val_string("stury"))
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("remove_me")}), nil)
		_, e2 := edit.set_path(&ov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090))
		testing.expect_value(t, e2, nil)
		srv_base, _ := ini.member({doc = &doc}, tape.ROOT, "server")
		srv_h, e3 := edit.handle_for_base(&ov, srv_base)
		testing.expect_value(t, e3, nil)
		testing.expect_value(t, edit.rename_member(&ov, srv_h, "host", "bind"), nil)
		_, e4 := edit.set_path(&ov, {tape.Name("server"), tape.Name("tls")}, edit.val_bool(true))
		testing.expect_value(t, e4, nil)

		new_doc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&new_doc)
		defer edit.destroy_commit_result(&res)

		want := "" +
			"# File banner\n" +
			"app: stury # keep comment\n" +
			"\n" +
			"; Server config\n" +
			"[server]\n" +
			"  bind: 127.0.0.1 ; local\n" +
			"  port = 9090\n" +
			"  tls = true\n" +
			"\n" +
			"[untouched]\n" +
			"  keep:   verbatim   # exact bytes\n"
		testing.expect_value(t, string(res.bytes), want)

		// Verify returned `new_doc` is queryable and consistent!
		expect_member_str(t, &new_doc, tape.ROOT, "app", "stury")
		srv_at, _ := ini.member({doc = &new_doc}, tape.ROOT, "server")
		expect_member_str(t, &new_doc, srv_at, "bind", "127.0.0.1")
		p_at, _ := ini.member({doc = &new_doc}, srv_at, "port")
		pn, _ := ini.node_number(&new_doc, p_at)
		testing.expect_value(t, i64(pn.bits), i64(9090))
		tls_at, _ := ini.member({doc = &new_doc}, srv_at, "tls")
		testing.expect_value(t, new_doc.nodes[tls_at].kind, tape.Kind.True)
	}

	// 3. Reflow option rewrites document cleanly.
	{
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		res, cerr := ini.commit(&ov, .Ini, {reflow = true})
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, ini.validate(res.bytes), nil)
	}

	// 4. Section delete + new section insert falls back cleanly to full spell and produces valid INI.
	{
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("untouched")}), nil)
		_, e_sec := edit.set_path(&ov, {tape.Name("metrics")}, edit.val_object())
		testing.expect_value(t, e_sec, nil)
		_, e_m := edit.set_path(&ov, {tape.Name("metrics"), tape.Name("enabled")}, edit.val_bool(true))
		testing.expect_value(t, e_m, nil)

		new_doc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&new_doc)
		defer edit.destroy_commit_result(&res)
		_, up := ini.member({doc = &new_doc}, tape.ROOT, "untouched")
		testing.expect_value(t, up, tape.Presence.Missing)
		mat, mp := ini.member({doc = &new_doc}, tape.ROOT, "metrics")
		testing.expect_value(t, mp, tape.Presence.Found)
		eat, ep := ini.member({doc = &new_doc}, mat, "enabled")
		testing.expect_value(t, ep, tape.Presence.Found)
		testing.expect_value(t, new_doc.nodes[eat].kind, tape.Kind.True)
	}

	// 5. Replacing an empty value `k =\n` with a non-empty value inserts a separating space cleanly.
	ini_edit_expect(t, "k =\n[s]\nx =\n", proc(tt: ^testing.T, ov: ^ini.Overlay) {
		_, e1 := edit.set_path(ov, {tape.Name("k")}, edit.val_string("filled"))
		testing.expect_value(tt, e1, nil)
		_, e2 := edit.set_path(ov, {tape.Name("s"), tape.Name("x")}, edit.val_number_text("42.5"))
		testing.expect_value(tt, e2, nil)
	}, "k = filled\n[s]\nx = 42.5\n")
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
	dumped, derr := ini.dump(&m, &orig)
	testing.expect_value(t, derr, nil)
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

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 128, context.allocator)
	defer bytes.buffer_destroy(&buf)
	testing.expect_value(t, ini.dump_to(bytes.buffer_to_stream(&buf), &m, &orig), nil)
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
	strings.builder_init(&big_sb)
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
	strings.builder_init(&sb)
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
	defer ini.destroy(&doc)

	wide_at, wp := ini.member({doc = &doc}, tape.ROOT, "wide")
	testing.expect_value(t, wp, tape.Presence.Found)
	n, lp, lerr := ini.length({doc = &doc}, wide_at, context.allocator)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, lp, tape.Presence.Found)
	testing.expect_value(t, n, 2001)

	last_at, last_p := ini.member({doc = &doc}, wide_at, "key_2000")
	testing.expect_value(t, last_p, tape.Presence.Found)
	num, nok := ini.node_number(&doc, last_at)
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
	strings.builder_init(&sb_esc)
	defer strings.builder_destroy(&sb_esc)
	sb_raw: strings.Builder
	strings.builder_init(&sb_raw)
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
	defer ini.destroy(&doc)

	a_at, a_p := ini.member({doc = &doc}, tape.ROOT, "a")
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
	strings.builder_init(&sb_cont)
	defer strings.builder_destroy(&sb_cont)
	sb_cont_raw: strings.Builder
	strings.builder_init(&sb_cont_raw)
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
	defer ini.destroy(&cdoc)
	c_at, _ := ini.member({doc = &cdoc}, tape.ROOT, "c")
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
	defer ini.destroy(&del_doc)
	expect_member_str(t, &del_doc, tape.ROOT, "a", "x\x7fy")
	del_written, _, del_werr := ini.write(&del_doc)
	testing.expect_value(t, del_werr, nil)
	defer delete(del_written)
	testing.expect_value(t, string(del_written), "a = \"x\\u007fy\"\n")
	testing.expect_value(t, ini.validate(del_written), nil)

	// 2. `.Number` `-0` writes as `0` and re-parses as `.Number`, never mutating to string.
	{
		w: ini.Writer
		testing.expect_value(t, ini.writer_start(&w), nil)
		testing.expect_value(t, ini.token(&w, .Object), nil)
		testing.expect_value(t, ini.token(&w, .Key, "z"), nil)
		testing.expect_value(t, ini.token(&w, .Number, "-0"), nil)
		testing.expect_value(t, ini.token(&w, .Close), nil)
		out, werr := ini.writer_end(&w)
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), "z = 0\n")
		d2, e2 := ini.build(out)
		testing.expect_value(t, e2, nil)
		defer ini.destroy(&d2)
		z_at, _ := ini.member({doc = &d2}, tape.ROOT, "z")
		testing.expect_value(t, d2.nodes[z_at].kind, tape.Kind.Number)
	}

	// 3. BOM-leading key refused in both general writer and fast writer.
	{
		w: ini.Writer
		testing.expect_value(t, ini.writer_start(&w), nil)
		testing.expect_value(t, ini.token(&w, .Object), nil)
		testing.expect_value(t, ini.token(&w, .Key, "\xEF\xBB\xBFbad"), nil)
		testing.expect_value(t, ini.token(&w, .Number, "1"), nil)
		testing.expect_value(t, ini.token(&w, .Close), nil)
		_, werr := ini.writer_end(&w)
		ref, ok := werr.(ops_write.Refused)
		testing.expect(t, ok && ref.why == .No_Spelling)
	}
	{
		// Line 2 BOM-leading key parsed into native doc must also be refused by `write_ini_fast`.
		bom_doc, berr := ini.build(transmute([]u8)string("a = 1\n\xEF\xBB\xBFb = 2\n"))
		testing.expect_value(t, berr, nil)
		defer ini.destroy(&bom_doc)
		_, _, werr := ini.write(&bom_doc)
		ref, ok := werr.(ops_write.Refused)
		testing.expect(t, ok && ref.why == .No_Spelling)
	}

	// 4. `.Bytes` whose base64 is `"true"` (`0xb6, 0xbb, 0x9e`) must be quoted so it re-parses as `.String`.
	{
		raw_true_b64 := [3]u8{0xb6, 0xbb, 0x9e}
		base_doc, berr := ini.build(transmute([]u8)string("b = x\n"))
		testing.expect_value(t, berr, nil)
		defer ini.destroy(&base_doc)
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &base_doc), nil)
		defer ini.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("b")}, edit.val_bytes(raw_true_b64[:]))
		testing.expect_value(t, serr, nil)
		d2, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&d2)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "b = \"true\"\n")
		b_at, _ := ini.member({doc = &d2}, tape.ROOT, "b")
		testing.expect_value(t, d2.nodes[b_at].kind, tape.Kind.String)
		expect_member_str(t, &d2, tape.ROOT, "b", "true")
	}

	// 5. Internal `\t` in keys and section names round-trips cleanly between parse and write.
	{
		tab_src := transmute([]u8)string("a\tb = 1\n\n[s\tt]\nc\td = ok\n")
		tdoc, terr := ini.build(tab_src)
		testing.expect_value(t, terr, nil)
		defer ini.destroy(&tdoc)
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
	{
		dup_src := transmute([]u8)string("g = 1\ng = 2\n\n[s]\na = 1\na = 2\n")
		dup_doc, derr := ini.build(dup_src)
		testing.expect_value(t, derr, nil)
		defer ini.destroy(&dup_doc)
		out, _, werr := ini.write(&dup_doc)
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), string(dup_src))
		out_s, _, werr_s := ini.write(&dup_doc, .Ini, {sort_keys = true})
		testing.expect_value(t, werr_s, nil)
		defer delete(out_s)
		testing.expect_value(t, string(out_s), string(dup_src))
	}
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "[wide]\n")
		for i in 0 ..< 20 {
			fmt.sbprintf(&sb, "k%d = %d\n", i, i)
		}
		strings.write_string(&sb, "k5 = 999\n")
		wdoc, werr0 := ini.build(transmute([]u8)strings.to_string(sb), .Ini, {dups = .All})
		testing.expect_value(t, werr0, nil)
		defer ini.destroy(&wdoc)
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
	defer ini.destroy(&cdoc)
	expect_member_str(t, &cdoc, tape.ROOT, "k1", "foo")
	expect_member_str(t, &cdoc, tape.ROOT, "k2", "bar")
	expect_member_str(t, &cdoc, tape.ROOT, "k3", "a b")
	k1_at, _ := ini.member({doc = &cdoc}, tape.ROOT, "k1")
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

	// 1. In-place scalar edit directly before `#` / `;` preserves inline comment.
	{
		doc, err := ini.build(transmute([]u8)string("k = # note\nm =; semi\nh = foo #bar\n"))
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("k")}, edit.val_string("hello"))
		testing.expect_value(t, e1, nil)
		_, e2 := edit.set_path(&ov, {tape.Name("m")}, edit.val_string("world"))
		testing.expect_value(t, e2, nil)
		_, e3 := edit.set_path(&ov, {tape.Name("h")}, edit.val_string(""))
		testing.expect_value(t, e3, nil)

		ndoc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "k = hello # note\nm = world ; semi\nh = \"\" #bar\n")
		expect_member_str(t, &ndoc, tape.ROOT, "k", "hello")
		expect_member_str(t, &ndoc, tape.ROOT, "m", "world")
		expect_member_str(t, &ndoc, tape.ROOT, "h", "")
	}

	// 2. Global insert when 0 existing global keys does NOT steal first `[section]`'s header comment.
	{
		orig := "# server header\n[server]\nhost = localhost\n"
		doc, err := ini.build(transmute([]u8)orig)
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("app")}, edit.val_string("stury"))
		testing.expect_value(t, e1, nil)

		ndoc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "app = stury\n\n# server header\n[server]\nhost = localhost\n")
		srv_at, _ := ini.member({doc = &ndoc}, tape.ROOT, "server")
		found_hdr := false
		for f in ini.facts_of(&ndoc, srv_at) {
			if f.kind == .Comment && string(tape.fact_body(&ndoc, f)) == " server header" {
				found_hdr = true
			}
		}
		testing.expect(t, found_hdr)
	}

	// 3. Bare `\r` line deletion and `-0` number edit.
	{
		doc, err := ini.build(transmute([]u8)string("a = 1\rb = 2\r"))
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("a")}), nil)
		_, e1 := edit.set_path(&ov, {tape.Name("b")}, edit.val_number_text("-0"))
		testing.expect_value(t, e1, nil)

		ndoc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "b = 0\r")
		b_at, _ := ini.member({doc = &ndoc}, tape.ROOT, "b")
		testing.expect_value(t, ndoc.nodes[b_at].kind, tape.Kind.Number)
	}

	// 4. `.Base_Ref` scalar (pointing at a commented scalar) does NOT splice comments, and `.Raw` clears `.Subtree_Only`.
	{
		doc, err := ini.build(transmute([]u8)string("# lead comment\na = hello # inline\nb = old\nc = 1\n"))
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)
		a_base, _ := ini.member({doc = &doc}, tape.ROOT, "a")
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("b")}, edit.val_base_ref(a_base))
		testing.expect_value(t, e1, nil)
		_, e2 := edit.set_path(&ov, {tape.Name("c")}, edit.val_raw("42"))
		testing.expect_value(t, e2, nil)

		ndoc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "# lead comment\na = hello # inline\nb = hello\nc = 42\n")
		expect_member_str(t, &ndoc, tape.ROOT, "b", "hello")
		c_at, _ := ini.member({doc = &ndoc}, tape.ROOT, "c")
		testing.expect_value(t, ndoc.nodes[c_at].kind, tape.Kind.Number)
	}
}

@(test)
regression_members_dedup_and_zero_alloc_validate :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `.Members` honors `opts.dups` (`.Default`/`.Last`, `.First`, `.All`) on both root and `[section]`.
	src := transmute([]u8)string("k = 1\nk = 2\n[a]\nx = 10\nx = 20\n")
	{
		rm := ini.records_open(src, .Members) // .Default -> .Last
		defer tape.destroy(&rm)
		out: [8]tape.Record
		ans: [8]tape.Span_Answer
		n := ini.records_find(&rm, nil, out[:], ans[:])
		testing.expect_value(t, rm.err, nil)
		testing.expect_value(t, n, 2) // `k` (deduped to 2) + `a`
		testing.expect_value(t, string(src[out[0].key.lo:][:out[0].key.n]), "k")
		testing.expect_value(t, string(src[ans[0].lo:ans[0].hi]), "2")
		testing.expect_value(t, string(src[out[1].key.lo:][:out[1].key.n]), "a")
	}
	{
		rm := ini.records_open(src, .Members, .Ini, {dups = .First})
		defer tape.destroy(&rm)
		out: [8]tape.Record
		ans: [8]tape.Span_Answer
		n := ini.records_find(&rm, nil, out[:], ans[:])
		testing.expect_value(t, rm.err, nil)
		testing.expect_value(t, n, 2)
		testing.expect_value(t, string(src[ans[0].lo:ans[0].hi]), "1")
	}
	{
		rm := ini.records_open(src, .Members, .Ini, {dups = .All})
		defer tape.destroy(&rm)
		out: [8]tape.Record
		n := ini.records_validate(&rm, out[:])
		testing.expect_value(t, rm.err, nil)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, rm.index, u64(3)) // both `k`s + `a`
	}
	{
		rs := ini.records_open(src, .Members, .Ini, {dups = .Last}, {tape.Name("a")})
		defer tape.destroy(&rs)
		out: [8]tape.Record
		ans: [8]tape.Span_Answer
		n := ini.records_find(&rs, nil, out[:], ans[:])
		testing.expect_value(t, rs.err, nil)
		testing.expect_value(t, n, 1)
		testing.expect_value(t, string(src[ans[0].lo:ans[0].hi]), "20")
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
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		for s in 0 ..< 100 {
			fmt.sbprintf(&sb, "# comment %d\n[sec_%03d]\nkey_a = hello_world\nkey_b = %d\nkey_c = true\n\n", s, s, s)
		}
		sec_only := transmute([]u8)strings.to_string(sb)
		testing.expect_value(t, ini.validate(sec_only, .Ini, {}, mem.nil_allocator()), nil)
	}
}

@(test)
regression_round2_edit_and_budget_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `commit_document` editing a reopened `[section]` document (`b.y` shrinks from `200000` to `2`; `a.z` stays intact).
	{
		orig := "[a]\nx=1\n[b]\ny=200000\n[a]\nz=3\n"
		doc, err := ini.build(transmute([]u8)orig)
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)

		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("b"), tape.Name("y")}, edit.val_int(2))
		testing.expect_value(t, serr, nil)

		ndoc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)

		testing.expect_value(t, string(res.bytes), "[a]\nx=1\n[b]\ny=2\n[a]\nz=3\n")
		a_at, ap := ini.member({doc = &ndoc}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		z_at, zp := ini.member({doc = &ndoc}, a_at, "z")
		testing.expect_value(t, zp, tape.Presence.Found)
		znum, zok := ini.node_number(&ndoc, z_at)
		testing.expect(t, zok && znum.kind == .Int && i64(znum.bits) == 3)
		b_at, _ := ini.member({doc = &ndoc}, tape.ROOT, "b")
		y_at, _ := ini.member({doc = &ndoc}, b_at, "y")
		ynum, yok := ini.node_number(&ndoc, y_at)
		testing.expect(t, yok && ynum.kind == .Int && i64(ynum.bits) == 2)
	}

	// 2. Editing/deleting/renaming keys in a duplicate-key base document (`.Default` and `.Last` / `.Dropped`).
	for pol in ([?]tape.Duplicates{.Default, .Last}) {
		orig := "a = 1\nb = 2\na = 3\n"
		doc, err := ini.build(transmute([]u8)orig, .Ini, {dups = pol})
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)

		// Delete `a` must preserve `b = 2` and NOT resurrect `a = 1`.
		{
			ov: ini.Overlay
			testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
			defer ini.edit_destroy(&ov)
			testing.expect_value(t, edit.del_path(&ov, {tape.Name("a")}), nil)

			ndoc, res, cerr := ini.commit_document(&ov)
			testing.expect_value(t, cerr, nil)
			defer ini.destroy(&ndoc)
			defer edit.destroy_commit_result(&res)

			_, ap := ini.member({doc = &ndoc}, tape.ROOT, "a")
			testing.expect_value(t, ap, tape.Presence.Missing)
			b_at, bp := ini.member({doc = &ndoc}, tape.ROOT, "b")
			testing.expect_value(t, bp, tape.Presence.Found)
			bnum, bok := ini.node_number(&ndoc, b_at)
			testing.expect(t, bok && bnum.kind == .Int && i64(bnum.bits) == 2)
		}

		// Rename `a` -> `c` must keep `c = 3` and NOT resurrect `a = 1`.
		{
			ov: ini.Overlay
			testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
			defer ini.edit_destroy(&ov)
			rh, rerr := edit.handle_for_base(&ov, tape.ROOT)
			testing.expect_value(t, rerr, nil)
			testing.expect_value(t, edit.rename_member(&ov, rh, "a", "c"), nil)

			ndoc, res, cerr := ini.commit_document(&ov)
			testing.expect_value(t, cerr, nil)
			defer ini.destroy(&ndoc)
			defer edit.destroy_commit_result(&res)

			_, ap := ini.member({doc = &ndoc}, tape.ROOT, "a")
			testing.expect_value(t, ap, tape.Presence.Missing)
			c_at, cp := ini.member({doc = &ndoc}, tape.ROOT, "c")
			testing.expect_value(t, cp, tape.Presence.Found)
			cnum, cok := ini.node_number(&ndoc, c_at)
			testing.expect(t, cok && cnum.kind == .Int && i64(cnum.bits) == 3)
		}
	}

	// Duplicate keys inside `[section]` also fall back cleanly on delete.
	{
		doc, err := ini.build(transmute([]u8)string("[s]\nx = 1\ny = 2\nx = 3\n"))
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)

		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("s"), tape.Name("x")}), nil)

		ndoc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)

		s_at, _ := ini.member({doc = &ndoc}, tape.ROOT, "s")
		_, xp := ini.member({doc = &ndoc}, s_at, "x")
		testing.expect_value(t, xp, tape.Presence.Missing)
		y_at, yp := ini.member({doc = &ndoc}, s_at, "y")
		testing.expect_value(t, yp, tape.Presence.Found)
		ynum, yok := ini.node_number(&ndoc, y_at)
		testing.expect(t, yok && ynum.kind == .Int && i64(ynum.bits) == 2)
	}

	// 3. Replacing `k="foo"# comment\n` with `""` quotes `""` so it re-parses as `k == ""` + `# comment`.
	{
		doc, err := ini.build(transmute([]u8)string("k=\"foo\"# comment\nc:\"bar\"# colon\n"))
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)

		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("k")}, edit.val_string(""))
		testing.expect_value(t, e1, nil)
		_, e2 := edit.set_path(&ov, {tape.Name("c")}, edit.val_string(""))
		testing.expect_value(t, e2, nil)

		ndoc, res, cerr := ini.commit_document(&ov)
		testing.expect_value(t, cerr, nil)
		defer ini.destroy(&ndoc)
		defer edit.destroy_commit_result(&res)

		testing.expect_value(t, string(res.bytes), "k=\"\"# comment\nc:\"\"# colon\n")
		expect_member_str(t, &ndoc, tape.ROOT, "k", "")
		expect_member_str(t, &ndoc, tape.ROOT, "c", "")
		k_at, _ := ini.member({doc = &ndoc}, tape.ROOT, "k")
		has_comment := false
		for f in ini.facts_of(&ndoc, k_at) {
			if f.kind == .Comment_Inline && string(tape.fact_body(&ndoc, f)) == " comment" {
				has_comment = true
			}
		}
		testing.expect(t, has_comment)
	}

	// 4. Positional insert at index 0 inside a `[section]` and in root preserves member order!
	{
		doc, err := ini.build(transmute([]u8)string("g1 = 1\ng2 = 2\n\n[s]\nx = 10\ny = 20\n"))
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)

		// Positional insert at index 0 in root.
		{
			ov: ini.Overlay
			testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
			defer ini.edit_destroy(&ov)
			rh, rerr := edit.handle_for_base(&ov, tape.ROOT)
			testing.expect_value(t, rerr, nil)
			_, ierr := edit.insert_member(&ov, rh, 0, "g0", edit.val_int(0))
			testing.expect_value(t, ierr, nil)

			ndoc, res, cerr := ini.commit_document(&ov)
			testing.expect_value(t, cerr, nil)
			defer ini.destroy(&ndoc)
			defer edit.destroy_commit_result(&res)

			ini_expect_keys(t, &ndoc, tape.ROOT, {"g0", "g1", "g2", "s"})
		}

		// Positional insert at index 0 inside `[s]`.
		{
			ov: ini.Overlay
			testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
			defer ini.edit_destroy(&ov)
			s_base, _ := ini.member({doc = &doc}, tape.ROOT, "s")
			s_h, herr := edit.handle_for_base(&ov, s_base)
			testing.expect_value(t, herr, nil)
			_, ierr := edit.insert_member(&ov, s_h, 0, "w", edit.val_int(5))
			testing.expect_value(t, ierr, nil)

			ndoc, res, cerr := ini.commit_document(&ov)
			testing.expect_value(t, cerr, nil)
			defer ini.destroy(&ndoc)
			defer edit.destroy_commit_result(&res)

			s_at, _ := ini.member({doc = &ndoc}, tape.ROOT, "s")
			ini_expect_keys(t, &ndoc, s_at, {"w", "x", "y"})
		}
	}

	// 5. `opts.dups = .Refuse` + tight `opts.budget.nodes` parity between `validate` and `build` (global & section).
	{
		// Global duplicate on the exact node-budget boundary (root=1 + `a=1`=2 -> 3 nodes; `a=2` hits dup before nodes).
		g_dup := transmute([]u8)string("a = 1\na = 2\n")
		opts_g := ini.Options{dups = .Refuse, budget = {nodes = 3}}
		verr := ini.validate(g_dup, .Ini, opts_g)
		_, berr := ini.build(g_dup, .Ini, opts_g)
		vf, vok := verr.(tape.Fault)
		bf, bok := berr.(tape.Fault)
		testing.expect(t, vok && vf.kind == .Duplicate_Key && vf.at == 6)
		testing.expect(t, bok && bf.kind == .Duplicate_Key && bf.at == 6)

		// Section duplicate on the exact node-budget boundary (root=1 + `[s]`=2 + `x=1`=2 -> 5 nodes; `x=2` hits dup before nodes).
		s_dup := transmute([]u8)string("[s]\nx = 1\nx = 2\n")
		opts_s := ini.Options{dups = .Refuse, budget = {nodes = 5}}
		sverr := ini.validate(s_dup, .Ini, opts_s)
		_, sberr := ini.build(s_dup, .Ini, opts_s)
		svf, svok := sverr.(tape.Fault)
		sbf, sbok := sberr.(tape.Fault)
		testing.expect(t, svok && svf.kind == .Duplicate_Key && svf.at == 10)
		testing.expect(t, sbok && sbf.kind == .Duplicate_Key && sbf.at == 10)

		// Non-duplicate exceeding `budget.nodes` before a later duplicate: both agree on `.Exceeded{.Nodes}`!
		s_over := transmute([]u8)string("a = 1\nb = 2\nb = 3\n")
		over_v := ini.validate(s_over, .Ini, opts_g)
		_, over_b := ini.build(s_over, .Ini, opts_g)
		ov_e, ov_ok := over_v.(tape.Exceeded)
		ob_e, ob_ok := over_b.(tape.Exceeded)
		testing.expect(t, ov_ok && ov_e.kind == .Nodes && ov_e.at == 6)
		testing.expect(t, ob_ok && ob_e.kind == .Nodes && ob_e.at == 6)
	}
}

@(test)
regression_round3_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Style preservation in `ini.write` (fast + general/sorted) and `ini.edit` (in-place + reflow).
	{
		src := transmute([]u8)string("a = 'hello'\nb = \"world\"\nc = plain\n")
		doc, err := ini.build(src)
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)

		out_fast, _, werr1 := ini.write(&doc)
		testing.expect_value(t, werr1, nil)
		defer delete(out_fast)
		testing.expect_value(t, string(out_fast), string(src))

		out_sort, _, werr2 := ini.write(&doc, .Ini, {sort_keys = true})
		testing.expect_value(t, werr2, nil)
		defer delete(out_sort)
		testing.expect_value(t, string(out_sort), string(src))

		// In-place edit of single-quoted and double-quoted strings preserves inherited quote style.
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		_, serr1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("updated"))
		testing.expect_value(t, serr1, nil)
		_, serr2 := edit.set_path(&ov, {tape.Name("b")}, edit.val_string("second"))
		testing.expect_value(t, serr2, nil)
		res, cerr := ini.commit(&ov)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a = 'updated'\nb = \"second\"\nc = plain\n")
	}

	// 2. `edit.val_raw` rejects multi-line / comment injection payloads.
	{
		src := transmute([]u8)string("a = 1\nb = 2\n")
		doc, err := ini.build(src)
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)

		for bad_raw in ([?]string{"1\nc = 3", "1 # evil", "; comment", "# comment"}) {
			ov: ini.Overlay
			testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
			defer ini.edit_destroy(&ov)
			_, serr := edit.set_path(&ov, {tape.Name("a")}, edit.val_raw(bad_raw))
			testing.expect_value(t, serr, nil)
			_, cerr := ini.commit(&ov)
			ref, ok := cerr.(edit.Refusal)
			testing.expectf(t, ok && ref.kind == .Unspellable_Value, "raw %q: got %v", bad_raw, cerr)
		}
	}

	// 3. `fallback_full_spell` enforces `opts.budget` and propagates `dropped` facts.
	{
		src := transmute([]u8)string("[s]\na = 1\nb = 2\n")
		doc, err := ini.build(src)
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)

		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("s"), tape.Name("c")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)
		_, cerr := ini.commit(&ov, .Ini, {reflow = true, budget = {nodes = 5}})
		exc, ok := cerr.(tape.Exceeded)
		testing.expectf(t, ok && exc.kind == .Nodes, "expected Exceeded.Nodes on reflow, got %v", cerr)
	}

	// 4. BOM preserved when deleting line 1; no spurious blank line on delete-at-EOF + insert.
	ini_edit_expect(t, "\xEF\xBB\xBFa = 1\nb = 2\n", proc(tt: ^testing.T, ov: ^ini.Overlay) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
	}, "\xEF\xBB\xBFb = 2\n")
	ini_edit_expect(t, "a = 1\nb = 2", proc(tt: ^testing.T, ov: ^ini.Overlay) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("b")}), nil)
		_, serr := edit.set_path(ov, {tape.Name("c")}, edit.val_int(3))
		testing.expect_value(tt, serr, nil)
	}, "a = 1\nc = 3\n")

	// 5. `.Concatenated` record `lo` skips leading UTF-8 BOM.
	{
		bom_src := transmute([]u8)string("\xEF\xBB\xBFa = 1\n")
		rec := ini.records_open(bom_src, .Concatenated)
		defer tape.destroy(&rec)
		out: [4]tape.Record
		ans: [4]tape.Span_Answer
		n := ini.records_find(&rec, {tape.Name("a")}, out[:], ans[:])
		testing.expect_value(t, n, 1)
		testing.expect_value(t, out[0].lo, u64(3))
		testing.expect_value(t, out[0].hi, u64(len(bom_src)))
		testing.expect_value(t, ans[0].outcome, tape.Presence.Found)
	}

	// 6. Root foot comment without any other comments is preserved by `ini.build`.
	{
		foot_src := transmute([]u8)string("a = 1\n# trailing foot\n")
		doc, err := ini.build(foot_src)
		testing.expect_value(t, err, nil)
		defer ini.destroy(&doc)
		out, _, werr := ini.write(&doc)
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect(t, strings.contains(string(out), "# trailing foot"), string(out))
	}

	// 7. Root `.Comment` inserts AFTER leading UTF-8 BOM (never before `\xEF\xBB\xBF`).
	ini_edit_expect(t, "\xEF\xBB\xBF[sec]\na = 1\n", proc(tt: ^testing.T, ov: ^ini.Overlay) {
		rh, herr := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, herr, nil)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {"header"}), nil)
	}, "\xEF\xBB\xBF# header\n[sec]\na = 1\n")
}

@(test)
test_edit_section_insert_and_delete_preserve_surrounding_bytes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "; top\n[sec]\nkey = 1 ; inline\n; foot\n\n[other]\nx: 2\n"

	// A new section is appended at EOF; every existing byte, including `;` comments and `:` separators, stays put.
	ini_edit_expect(t, src, proc(tt: ^testing.T, ov: ^ini.Overlay) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		nh, nerr := edit.insert_member(ov, rh, -1, "newsec", edit.val_object())
		testing.expect_value(tt, nerr, nil)
		_, aerr := edit.insert_member(ov, nh, -1, "a", edit.val_int(1))
		testing.expect_value(tt, aerr, nil)
	}, "; top\n[sec]\nkey = 1 ; inline\n; foot\n\n[other]\nx: 2\n\n[newsec]\na = 1\n")

	// Deleting a section removes its block; `; foot` precedes `[other]` as a `.Comment` fact and stays preserved.
	ini_edit_expect(t, src, proc(tt: ^testing.T, ov: ^ini.Overlay) {
		testing.expect_value(tt, edit.del_path(ov, {ini.Name("sec")}), nil)
	}, "; top\n; foot\n\n[other]\nx: 2\n")
}

@(test)
test_edit_root_scalar_and_new_section_any_order :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "[sec]\na=1\n"
	want := "topkey = 9\n\n[sec]\na=1\n\n[newsec]\nb = 2\n"

	// Scalar inserted before the new section: the scalar is a root key, before [sec].
	ini_edit_expect(t, src, proc(tt: ^testing.T, ov: ^ini.Overlay) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		_, e1 := edit.insert_member(ov, rh, -1, "topkey", edit.val_int(9))
		testing.expect_value(tt, e1, nil)
		nh, e2 := edit.insert_member(ov, rh, -1, "newsec", edit.val_object())
		testing.expect_value(tt, e2, nil)
		_, e3 := edit.insert_member(ov, nh, -1, "b", edit.val_int(2))
		testing.expect_value(tt, e3, nil)
	}, want)

	// Section inserted before the scalar: same placement (scalar stays in the root, not in [newsec]).
	ini_edit_expect(t, src, proc(tt: ^testing.T, ov: ^ini.Overlay) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		nh, e1 := edit.insert_member(ov, rh, -1, "newsec", edit.val_object())
		testing.expect_value(tt, e1, nil)
		_, e2 := edit.insert_member(ov, nh, -1, "b", edit.val_int(2))
		testing.expect_value(tt, e2, nil)
		_, e3 := edit.insert_member(ov, rh, -1, "topkey", edit.val_int(9))
		testing.expect_value(tt, e3, nil)
	}, want)
}

@(test)
test_edit_delete_first_section_preserves_bom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	del_sec :: proc(tt: ^testing.T, ov: ^ini.Overlay) {
		testing.expect_value(tt, edit.del_path(ov, {ini.Name("sec")}), nil)
	}
	ini_edit_expect(t, "\xEF\xBB\xBF[sec]\na = 1\n[other]\nb = 2\n", del_sec, "\xEF\xBB\xBF[other]\nb = 2\n")
	ini_edit_expect(t, "\xEF\xBB\xBF[sec]\na = 1\n", del_sec, "\xEF\xBB\xBF")
}

@(test)
test_edit_ini_reopened_comments_crlf_and_positional_section :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Interleaved reopened sections: deleting `[a]` removes both blocks, deleting `[b]` keeps both `[a]` blocks.
	{
		src := "[a]\nx = 1\n[b]\ny = 2\n[a]\nz = 3\n"
		doc, err := ini.build(transmute([]u8)src)
		defer ini.destroy(&doc)
		testing.expect_value(t, err, nil)

		ov1: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov1, &doc), nil)
		defer ini.edit_destroy(&ov1)
		testing.expect_value(t, edit.del_path(&ov1, {ini.Name("a")}), nil)
		new_doc1, res1, cerr1 := ini.commit_document(&ov1)
		defer ini.destroy(&new_doc1)
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, cerr1, nil)
		_, pa := tape.member({doc = &new_doc1}, tape.ROOT, "a")
		testing.expect_value(t, pa, tape.Presence.Missing)
		b_at, pb := tape.member({doc = &new_doc1}, tape.ROOT, "b")
		testing.expect_value(t, pb, tape.Presence.Found)
		expect_member_str(t, &new_doc1, b_at, "y", "2")

		ov2: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov2, &doc), nil)
		defer ini.edit_destroy(&ov2)
		testing.expect_value(t, edit.del_path(&ov2, {ini.Name("b")}), nil)
		new_doc2, res2, cerr2 := ini.commit_document(&ov2)
		defer ini.destroy(&new_doc2)
		defer edit.destroy_commit_result(&res2)
		testing.expect_value(t, cerr2, nil)
		a_at, pa2 := tape.member({doc = &new_doc2}, tape.ROOT, "a")
		testing.expect_value(t, pa2, tape.Presence.Found)
		expect_member_str(t, &new_doc2, a_at, "x", "1")
		expect_member_str(t, &new_doc2, a_at, "z", "3")
	}

	// 2. Consecutive reopened sections `[a]\n...\n[a]\n`: renaming `[a]` renames all entries together without leaving a second `[a]`.
	{
		src := "[a]\nx = 1\n[a]\nz = 3\n"
		doc, err := ini.build(transmute([]u8)src)
		defer ini.destroy(&doc)
		testing.expect_value(t, err, nil)

		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		rh, herr := edit.ensure_root(&ov)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.rename_member(&ov, rh, "a", "a2"), nil)
		new_doc, res, cerr := ini.commit_document(&ov)
		defer ini.destroy(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		_, pa := tape.member({doc = &new_doc}, tape.ROOT, "a")
		testing.expect_value(t, pa, tape.Presence.Missing)
		a2_at, pa2 := tape.member({doc = &new_doc}, tape.ROOT, "a2")
		testing.expect_value(t, pa2, tape.Presence.Found)
		expect_member_str(t, &new_doc, a2_at, "x", "1")
		expect_member_str(t, &new_doc, a2_at, "z", "3")
	}

	// 3. Deleting the last section preserves trailing root `.Comment_Foot`.
	ini_edit_expect(t, "[a]\nx = 1\n\n[b]\ny = 2\n# root foot\n", proc(tt: ^testing.T, ov: ^ini.Overlay) {
		testing.expect_value(tt, edit.del_path(ov, {ini.Name("b")}), nil)
	}, "[a]\nx = 1\n\n# root foot\n")

	// 4. CRLF blank-line detection and CRLF spelling for newly inserted sections; BOM-only has no spurious blank line.
	ini_edit_expect(t, "a = 1\r\n", proc(tt: ^testing.T, ov: ^ini.Overlay) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		nh, nerr := edit.insert_member(ov, rh, -1, "sec", edit.val_object())
		testing.expect_value(tt, nerr, nil)
		_, aerr := edit.insert_member(ov, nh, -1, "k", edit.val_int(2))
		testing.expect_value(tt, aerr, nil)
	}, "a = 1\r\n\r\n[sec]\r\nk = 2\r\n")
	ini_edit_expect(t, "\xEF\xBB\xBF", proc(tt: ^testing.T, ov: ^ini.Overlay) {
		rh, herr := edit.ensure_root(ov)
		testing.expect_value(tt, herr, nil)
		nh, nerr := edit.insert_member(ov, rh, -1, "sec", edit.val_object())
		testing.expect_value(tt, nerr, nil)
		_, aerr := edit.insert_member(ov, nh, -1, "k", edit.val_int(1))
		testing.expect_value(tt, aerr, nil)
	}, "\xEF\xBB\xBF[sec]\nk = 1\n")

	// 5. Inserting a section before an existing surviving section preserves the requested order.
	{
		doc, err := ini.build(transmute([]u8)string("[second]\na = 1\n"))
		defer ini.destroy(&doc)
		testing.expect_value(t, err, nil)
		ov: ini.Overlay
		testing.expect_value(t, ini.edit_init(&ov, &doc), nil)
		defer ini.edit_destroy(&ov)
		rh, herr := edit.ensure_root(&ov)
		testing.expect_value(t, herr, nil)
		nh, nerr := edit.insert_member(&ov, rh, 0, "first", edit.val_object())
		testing.expect_value(t, nerr, nil)
		_, aerr := edit.insert_member(&ov, nh, -1, "b", edit.val_int(2))
		testing.expect_value(t, aerr, nil)
		res, cerr := ini.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		i_first := strings.index(string(res.bytes), "[first]")
		i_second := strings.index(string(res.bytes), "[second]")
		testing.expectf(t, i_first >= 0 && i_second > i_first, "expected [first] before [second], got %q", string(res.bytes))
	}
}
