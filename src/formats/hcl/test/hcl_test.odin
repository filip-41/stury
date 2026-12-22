package hcl_tests

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/hcl"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

hcl_ops :: proc() -> testkit.Edit_Ops {
	return {
		build = proc(_: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return hcl.build(src, .Hcl, {}, a)
		},
		commit = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return hcl.commit(ov, .Hcl, opts, a)
		},
		commit_document = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return hcl.commit_document(ov, .Hcl, opts, a)
		},
	}
}

// Helper: reads decoded text of a node into a freshly allocated string (freed by caller or temp_allocator).
@(private)
read_text :: proc(doc: ^tape.Document, node: tape.Node_Index, allocator := context.temp_allocator) -> (string, bool) {
	room := tape.text_room(doc, node)
	if room <= 0 {
		return tape.node_text(doc, node, nil)
	}
	buf, err := make([]u8, room, allocator)
	if err != nil {
		return "", false
	}
	return tape.node_text(doc, node, buf)
}

@(private)
hcl_at :: proc(doc: ^tape.Document, path: ..tape.Step) -> (tape.Node_Index, tape.Presence) {
	r := tape.Reader{doc, nil}
	cur := tape.ROOT
	for s in path {
		p: tape.Presence
		#partial switch v in s {
		case tape.Name:
			cur, p = tape.member(r, cur, string(v))
		case tape.Index:
			cur, p = tape.element(r, cur, int(v))
		}
		if p != .Found {
			return tape.NO_NODE, p
		}
	}
	return cur, .Found
}

@(private = "file")
expect_members_text :: proc(t: ^testing.T, doc: ^tape.Document, parent: tape.Node_Index, pairs: [][2]string, loc := #caller_location) {
	r := tape.Reader{doc, nil}
	for kv in pairs {
		n, p := tape.member(r, parent, kv[0])
		testing.expectf(t, p == .Found, "member %q: presence=%v", kv[0], p, loc = loc)
		if p != .Found {
			continue
		}
		s, ok := read_text(doc, n)
		testing.expectf(t, ok && s == kv[1], "member %q: got %q (ok=%v), want %q", kv[0], s, ok, kv[1], loc = loc)
	}
}

@(private = "file")
expect_single_fact :: proc(t: ^testing.T, doc: ^tape.Document, node: tape.Node_Index, kind: tape.Fact_Kind, body: string, loc := #caller_location) {
	fs := tape.facts_of(doc, node)
	testing.expectf(t, len(fs) == 1 && fs[0].kind == kind && string(tape.fact_body(doc, fs[0])) == body, "node %d: got %d facts", node, len(fs), loc = loc)
}

@(private = "file")
hcl_expect_int :: proc(t: ^testing.T, doc: ^tape.Document, want: i64, path: ..tape.Step, loc := #caller_location) {
	n, p := hcl_at(doc, ..path)
	v, ok := tape.node_number(doc, n)
	testing.expectf(t, p == .Found && ok && v.kind == .Int && i64(v.bits) == want, "path %v: got %v (p=%v ok=%v), want %d", path, v, p, ok, want, loc = loc)
}

@(test)
hcl_empty_bom_and_basic_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Empty, whitespace-only, comment-only, and UTF-8 BOM inputs all build an empty `.Object`.
	for input in ([?]string{"", "   \n\t\r\n", "# only comment\n// line2\n/* block */\n", "\xEF\xBB\xBF\n"}) {
		src := transmute([]u8)input
		testing.expect_value(t, hcl.validate(src), nil)
		doc, err := hcl.build(src)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, doc.nodes[tape.ROOT].kind, tape.Kind.Object)
		n, _, lerr := tape.length(tape.Reader{&doc, nil}, tape.ROOT, context.allocator)
		testing.expect_value(t, lerr, nil)
		testing.expect_value(t, n, 0)
	}

	// BOM + basic attributes (strings, ints, floats, scientific, negative, bools, null).
	src := transmute([]u8)string("\xEF\xBB\xBFname = \"stury\"\ncount = 42\nneg = -17\npi = -3.14159\nsci = 1.5e-3\nok = true\nno = false\nnil_val = null\nmy-key = \"hyphen\"\n")
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	expect_members_text(t, &doc, tape.ROOT, {{"name", "stury"}, {"my-key", "hyphen"}})
	hcl_expect_int(t, &doc, 42, tape.Name("count"))
	hcl_expect_int(t, &doc, -17, tape.Name("neg"))
	n_pi, _ := hcl_at(&doc, tape.Name("pi"))
	num_pi, nok3 := tape.node_number(&doc, n_pi)
	testing.expect(t, nok3 && num_pi.kind == .Float)
	for kv in ([?]struct{ k: string, kind: tape.Kind }{{"sci", .Number}, {"ok", .True}, {"no", .False}, {"nil_val", .Null}}) {
		n, _ := hcl_at(&doc, tape.Name(kv.k))
		testing.expect_value(t, doc.nodes[n].kind, kv.kind)
	}
}

@(test)
hcl_blocks_labels_merging_and_repeated_arrays :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`
locals {
  env = "prod"
}

ingress {
  from_port = 80
}

ingress {
  from_port = 443
}

variable "region" {
  default = "us-east-1"
}

variable "tier" {
  default = "web"
}

resource "aws_instance" "web" {
  ami           = "ami-111"
  instance_type = "t3.micro"
}

resource "aws_instance" "db" {
  ami           = "ami-222"
  instance_type = "t3.large"
}

# Repeated identical (type, labels...) promotes to array
provisioner "local-exec" {
  command = "echo first"
}

provisioner "local-exec" {
  command = "echo second"
}

# Bare identifier label and single-line block
block bare_lbl { a = 1 }
`)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := tape.Reader{&doc, nil}

	for tc in ([?]struct{ path: []tape.Step, key, val: string }{
		{{tape.Name("locals")}, "env", "prod"},
		{{tape.Name("variable"), tape.Name("region")}, "default", "us-east-1"},
		{{tape.Name("variable"), tape.Name("tier")}, "default", "web"},
		{{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web")}, "ami", "ami-111"},
		{{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("db")}, "ami", "ami-222"},
		{{tape.Name("provisioner"), tape.Name("local-exec"), tape.Index(0)}, "command", "echo first"},
		{{tape.Name("provisioner"), tape.Name("local-exec"), tape.Index(1)}, "command", "echo second"},
	}) {
		parent, p := hcl_at(&doc, ..tc.path)
		testing.expect_value(t, p, tape.Presence.Found)
		expect_members_text(t, &doc, parent, {{tc.key, tc.val}})
	}
	ing, pi := hcl_at(&doc, tape.Name("ingress"))
	testing.expect(t, pi == .Found && doc.nodes[ing].kind == .Array)
	ing_len, _, _ := tape.length(r, ing, context.allocator)
	testing.expect_value(t, ing_len, 2)
	hcl_expect_int(t, &doc, 80, tape.Name("ingress"), tape.Index(0), tape.Name("from_port"))
	hcl_expect_int(t, &doc, 443, tape.Name("ingress"), tape.Index(1), tape.Name("from_port"))
	lexec, _ := hcl_at(&doc, tape.Name("provisioner"), tape.Name("local-exec"))
	testing.expect_value(t, doc.nodes[lexec].kind, tape.Kind.Array)
	hcl_expect_int(t, &doc, 1, tape.Name("block"), tape.Name("bare_lbl"), tape.Name("a"))
}

@(test)
hcl_comments_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`# hash lead
// slash lead
/* block lead */
a = 1 # inline hash
b = 2 // inline slash
c = 3 /* inline block */
# trailing foot
`)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	testing.expect(t, .Comment in doc.present)
	testing.expect(t, .Comment_Inline in doc.present)
	testing.expect(t, .Comment_Foot in doc.present)

	r := tape.Reader{&doc, nil}
	na, _ := tape.member(r, tape.ROOT, "a")
	fa := tape.facts_of(&doc, na)
	testing.expect_value(t, len(fa), 4) // 3 leading comments + 1 inline
	testing.expect_value(t, string(tape.fact_body(&doc, fa[0])), " hash lead")
	testing.expect_value(t, string(tape.fact_body(&doc, fa[1])), " slash lead")
	testing.expect_value(t, string(tape.fact_body(&doc, fa[2])), " block lead ")
	testing.expect_value(t, fa[3].kind, tape.Fact_Kind.Comment_Inline)
	testing.expect_value(t, string(tape.fact_body(&doc, fa[3])), " inline hash")

	nb, _ := tape.member(r, tape.ROOT, "b")
	fb := tape.facts_of(&doc, nb)
	testing.expect_value(t, len(fb), 1)
	testing.expect_value(t, string(tape.fact_body(&doc, fb[0])), " inline slash")

	nc, _ := tape.member(r, tape.ROOT, "c")
	fc := tape.facts_of(&doc, nc)
	testing.expect_value(t, len(fc), 1)
	testing.expect_value(t, string(tape.fact_body(&doc, fc[0])), " inline block ")

	froot := tape.facts_of(&doc, tape.ROOT)
	testing.expect_value(t, len(froot), 1)
	testing.expect_value(t, froot[0].kind, tape.Fact_Kind.Comment_Foot)
	testing.expect_value(t, string(tape.fact_body(&doc, froot[0])), " trailing foot")
}

@(test)
hcl_strings_escapes_surrogates_and_templates :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`
plain   = "hello world"
esc     = "a\nb\tc\"d\\e\rf"
uni     = "\u0041\u00e9\U0001F600"
surr    = "\uD83D\uDE00"
tpl     = "hi ${var.name}!"
tpl_esc = "lit $${not_tpl} and %%{not_dir} real ${merge({a = "x"}, var.b)}"
tpl_dir = "%{if var.ok}yes%{else}no%{endif}"
`)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := tape.Reader{&doc, nil}

	expect_members_text(t, &doc, tape.ROOT, {
		{"plain", "hello world"},
		{"esc", "a\nb\tc\"d\\e\rf"},
		{"uni", "Aé😀"},
		{"surr", "😀"},
		{"tpl", "hi ${var.name}!"},
		{"tpl_esc", `lit ${not_tpl} and %{not_dir} real ${merge({a = "x"}, var.b)}`},
		{"tpl_dir", "%{if var.ok}yes%{else}no%{endif}"},
	})
	// Plain ASCII string and live-template without escapes require no decode flag.
	for k in ([?]string{"plain", "tpl"}) {
		n, _ := tape.member(r, tape.ROOT, k)
		testing.expect(t, (doc.nodes[n].spelling & tape.SPELLING_DECODE) == 0)
	}
}

@(test)
hcl_heredocs_standard_indented_crlf_bare_cr_and_templates :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src_str := strings.concatenate({
		"raw = <<EOF\n  line1\n  line2\nEOF\n",
		"empty = <<END\nEND\n",
		"ind = <<-EOT\n    alpha\n      beta\n\n    gamma\n  EOT\n",
		"crlf = <<-CR\r\n  one\r\n\r\n    two\r\n  CR\r\n",
		"bare_cr = <<BCR\na\rb\nBCR\n",
		"tpl = <<-TPL\n  $${escaped} ${var.x} %%{dir}\n  TPL\n",
		"tab_ind = <<-TB\n\t hello\n\t world\nTB\n",
		"nbsp_ind = <<-NB\n\u00a0\u00a0hi\n\u00a0\u00a0\u00a0there\nNB\n",
		"blank_ws = <<-BW\n  \n    hello\nBW\n",
		"tpl_in = <<-TI\n    a ${var.x +\nvar.y\n    }\nTI\n",
	}, context.temp_allocator)
	src := transmute([]u8)src_str
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	expect_members_text(t, &doc, tape.ROOT, {
		{"raw", "  line1\n  line2\n"},
		{"empty", ""},
		{"ind", "alpha\n  beta\n\ngamma\n"},
		{"crlf", "one\n\n  two\n"},
		{"bare_cr", "a\rb\n"},
		{"tpl", "${escaped} ${var.x} %{dir}\n"},
		{"tab_ind", "hello\nworld\n"},
		{"nbsp_ind", "hi\n\u00a0there\n"},
		{"blank_ws", "  \nhello\n"},
		{"tpl_in", "a ${var.x +\nvar.y\n    }\n"},
	})

	// `G270-F05`: trailing hws on closing marker accepted; missing final newline after marker refused.
	testing.expect_value(t, hcl.validate(transmute([]u8)string("x = <<EOF\nhello\nEOF \n")), nil)
	bad_hd := transmute([]u8)string("x = <<EOF\nhello\nEOF")
	ferr := hcl.validate(bad_hd)
	f, is_f := ferr.(tape.Fault)
	testing.expect(t, is_f && f.kind == .Truncated)
}

@(test)
hcl_tuples_objects_and_special_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`
arr = [
  1,
  "two",
  true,
]
obj = {
  200 = "ok"
  "a.b" : "colon"
  for = 1
  (var.dyn_key) = "dynamic"
}
inline_obj = { x = 1, y : 2, }
`)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := tape.Reader{&doc, nil}

	arr, _ := tape.member(r, tape.ROOT, "arr")
	testing.expect_value(t, doc.nodes[arr].kind, tape.Kind.Array)
	alen, _, _ := tape.length(r, arr, context.allocator)
	testing.expect_value(t, alen, 3)

	obj, _ := tape.member(r, tape.ROOT, "obj")
	testing.expect_value(t, doc.nodes[obj].kind, tape.Kind.Object)
	n200, p200 := tape.member(r, obj, "200")
	s200, _ := read_text(&doc, n200)
	testing.expect(t, p200 == .Found && s200 == "ok")

	nab, pab := tape.member(r, obj, "a.b")
	sab, _ := read_text(&doc, nab)
	testing.expect(t, pab == .Found && sab == "colon")

	nfor, pfor := tape.member(r, obj, "for")
	vfor, _ := tape.node_number(&doc, nfor)
	testing.expect(t, pfor == .Found && vfor == spell.Number{1, .Int})

	ndyn, pdyn := tape.member(r, obj, "(var.dyn_key)")
	sdyn, _ := read_text(&doc, ndyn)
	testing.expect(t, pdyn == .Found && sdyn == "dynamic")

	iobj, _ := tape.member(r, tape.ROOT, "inline_obj")
	ilen, _, _ := tape.length(r, iobj, context.allocator)
	testing.expect_value(t, ilen, 2)
}

@(test)
hcl_terraform_expressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`
ref       = var.region
attr      = aws_vpc.main.id
splat     = aws_subnet.priv[*].id
legacy    = aws_subnet.priv.*.id
idx_expr  = [1, 2, 3][0]
call      = merge(var.tags, { Name = "web" })
scoped    = provider::aws::arn_parse(var.arn)
expand    = concat(var.a, var.b...)
arith     = -42 + 10 * (3 - 1)
cmp       = var.count >= 1 && !var.disabled
ternary   = (var.enabled ?
  "yes" : # true branch
  "no")
ternary2  = (var.enabled
  ? "on"
  : "off")
for_list  = [for s in var.list : upper(s) if s != ""]
for_map   = {for k, v in var.map : k => v... if v != null}
`)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := tape.Reader{&doc, nil}

	for name in ([?]string{"ref", "attr", "splat", "legacy", "idx_expr", "call", "scoped", "expand", "arith", "cmp", "ternary", "ternary2", "for_list", "for_map"}) {
		nd, p := tape.member(r, tape.ROOT, name)
		testing.expectf(t, p == .Found && doc.nodes[nd].kind == .Plain, "expected .Plain for %s, got %v", name, doc.nodes[nd].kind)
	}
	n_ref, _ := tape.member(r, tape.ROOT, "ref")
	s_ref, _ := read_text(&doc, n_ref)
	testing.expect_value(t, s_ref, "var.region")

	n_arith, _ := tape.member(r, tape.ROOT, "arith")
	s_arith, _ := read_text(&doc, n_arith)
	testing.expect_value(t, s_arith, "-42 + 10 * (3 - 1)")
}

@(test)
hcl_find_scan_and_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`
app = "stury"
ports = [80, 443, 8080]
resource "aws_instance" "web" {
  ami = "ami-999"
  count = 3
}
`)
	// `scan`
	d, derr := tape.demand_of({
		{tape.Name("ports"), tape.Index(-1)},
		{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("count")},
	})
	defer tape.destroy(&d)
	testing.expect_value(t, derr, nil)
	sdoc, serr := hcl.scan(src, &d)
	defer tape.destroy(&sdoc)
	testing.expect_value(t, serr, nil)

	a0, p0, h0 := tape.answer({&sdoc, nil}, 0, 0)
	v0, _ := tape.node_number(&sdoc, a0)
	testing.expect(t, h0 && p0 == .Found && v0 == spell.Number{8080, .Int})

	a1, p1, h1 := tape.answer({&sdoc, nil}, 1, 0)
	v1, _ := tape.node_number(&sdoc, a1)
	testing.expect(t, h1 && p1 == .Found && v1 == spell.Number{3, .Int})

	// `records`: `.Concatenated`
	rc := hcl.records_open(src, .Concatenated)
	defer tape.destroy_records(&rc)
	recs: [4]tape.Record
	bad_n := hcl.records_validate(&rc, recs[:])
	testing.expect_value(t, bad_n, 0)
	testing.expect_value(t, rc.err, nil)
	testing.expect_value(t, rc.index, u64(1))

	// `records`: `.Members`
	rm := hcl.records_open(src, .Members)
	defer tape.destroy_records(&rm)
	m_recs: [8]tape.Record
	got_m := hcl.records_next(&rm, m_recs[:])
	testing.expect_value(t, got_m, 3)
	testing.expect_value(t, rm.err, nil)

	// `records`: `.Elements` under path `ports`
	re := hcl.records_open(src, .Elements, .Hcl, {}, {tape.Name("ports")})
	defer tape.destroy_records(&re)
	e_recs: [8]tape.Record
	e_docs: [8]tape.Document
	ed, _ := tape.demand_of({{}})
	defer tape.destroy(&ed)
	got_e := hcl.records_scan(&re, &ed, e_recs[:], e_docs[:])
	testing.expect_value(t, got_e, 3)
	testing.expect_value(t, re.err, nil)
}

@(test)
hcl_write_write_to_and_token_writer :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`# header comment
b = "hello $${world}" # inline b
a = {
  "non-ident.key" = 1
  ok = true
}
list = [1, 2, 3]
expr = var.region
# footer comment
`)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)

	// `write` with `sort_keys` and custom `indent`
	out, dropped, werr := hcl.write(&doc, .Hcl, {indent = 4, sort_keys = true})
	defer delete(out)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, tape.Facts{})
	out_s := string(out)
	testing.expect(t, strings.contains(out_s, "# header comment"))
	testing.expect(t, strings.contains(out_s, `# inline b`))
	testing.expect(t, strings.contains(out_s, "# footer comment"))
	testing.expect(t, strings.contains(out_s, `"non-ident.key" = 1`))
	testing.expect(t, strings.contains(out_s, `"hello $${world}"`))
	testing.expect(t, strings.contains(out_s, "expr = var.region"))
	testing.expect(t, strings.index(out_s, "a = {") < strings.index(out_s, "b = "))

	// Round-trip re-parse
	rt, rterr := hcl.build(out)
	defer tape.destroy(&rt)
	testing.expect_value(t, rterr, nil)
	nb, _ := tape.member(tape.Reader{&rt, nil}, tape.ROOT, "b")
	sb, _ := read_text(&rt, nb)
	testing.expect_value(t, sb, "hello ${world}")

	// `write_to` sink parity
	buf: bytes.Buffer
	defer bytes.buffer_destroy(&buf)
	_, serr := hcl.write_to(bytes.buffer_to_stream(&buf), &doc, .Hcl, {indent = 4, sort_keys = true})
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), out_s)

	// `write` with tab + ascii + refusal checks
	{
		jdoc, jerr := json.build(transmute([]u8)string(`{"greeting":"café ${x}","nested":{"123":7}}`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		wt, _, wte := hcl.write(&jdoc, .Hcl, {tab = true, ascii = true})
		defer delete(wt)
		testing.expect_value(t, wte, nil)
		testing.expect(t, strings.contains(string(wt), `greeting = "caf\u00e9 $${x}"`))
		testing.expect(t, strings.contains(string(wt), "\t\"123\" = 7"))
	}

	// Refuse non-object root, invalid top-level identifier key, and duplicate key.
	for js in ([?]string{
		`[]`,
		`{"not valid key":1}`,
		`{"x":1,"x":2}`,
	}) {
		jdoc, jerr := json.build(transmute([]u8)js, .Json, {dups = .All})
		testing.expect_value(t, jerr, nil)
		bad_out, _, rerr := hcl.write(&jdoc)
		tape.destroy(&jdoc)
		delete(bad_out)
		ref, is_ref := rerr.(write.Refused)
		testing.expect(t, is_ref && ref.why == .No_Spelling)
	}
}

@(test)
hcl_lossless_edit_commit_and_commit_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	ops := hcl_ops()

	src_str := `# Production infrastructure
# Keep every single comment and alignment!
region = "us-east-1" # primary region

resource "aws_instance" "web" {
  ami           = "ami-old"   # ubuntu LTS
  instance_type = "t3.micro"
  ports         = [80, 443]
}
`

	// 1. Clean overlay -> verbatim byte-for-byte pass-through.
	if res, ok := testkit.run_edit(t, ops, src_str, nil, {}, alloc); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), src_str)
		testing.expect_value(t, len(res.splices), 0)
	}

	// 2. In-place scalar edit inside labeled block + inside tuple -> minimal `subtree_only` splices!
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ami")}, edit.val_string("ami-new"))
		testing.expect_value(tt, e1, nil)
		_, e2 := edit.set_path(ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ports"), tape.Index(1)}, edit.val_int(8443))
		testing.expect_value(tt, e2, nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.splices), 2)
		testing.expect(t, res.splices[0].subtree_only && res.splices[1].subtree_only)

		want := `# Production infrastructure
# Keep every single comment and alignment!
region = "us-east-1" # primary region

resource "aws_instance" "web" {
  ami           = "ami-new"   # ubuntu LTS
  instance_type = "t3.micro"
  ports         = [80, 8443]
}
`
		testing.expect_value(t, string(res.bytes), want)

		ami_n, _ := hcl_at(&new_doc, tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ami"))
		buf: [32]u8
		ami_txt, tok := tape.node_text(&new_doc, ami_n, buf[:])
		testing.expect(t, tok && ami_txt == "ami-new")
		p1_n, _ := hcl_at(&new_doc, tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ports"), tape.Index(1))
		p1_num, nok := tape.node_number(&new_doc, p1_n)
		testing.expect(t, nok && p1_num == spell.Number{8443, .Int})
	}

	// 3. Top-level insertion, rename, and deletion.
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect_value(tt, edit.rename_member(ov, root_h, "region", "aws_region"), nil)
		_, ins_err := edit.insert_member(ov, root_h, -1, "env", edit.val_string("prod"))
		testing.expect_value(tt, ins_err, nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, `aws_region = "us-east-1" # primary region`))
		testing.expect(t, strings.contains(got, `env = "prod"`))
		testing.expect(t, strings.contains(got, `resource "aws_instance" "web" {`))
		_, pe := tape.member(tape.Reader{&new_doc, nil}, tape.ROOT, "env")
		testing.expect_value(t, pe, tape.Presence.Found)
	}

	// 4. Clean overlay with `{reflow = true}` stays verbatim (G269-F03).
	if res, ok := testkit.run_edit(t, ops, src_str, nil, {reflow = true}, alloc); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.rewritten), 0)
		testing.expect_value(t, string(res.bytes), src_str)
	}
	// Dirty edit with `{reflow = true}` produces canonical HCL2 preserving comments.
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, e := edit.insert_member(ov, rh, 0, "top", edit.val_int(1))
		testing.expect_value(tt, e, nil)
	}, {reflow = true}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, len(res.rewritten) > 0)
		testing.expect(t, strings.contains(string(res.bytes), "# primary region"))
	}
}

@(test)
hcl_unmarshal_marshal_and_model :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Service :: struct {
		host: string `hcl:"host" model:"len>=1"`,
		port: i64    `hcl:"port" model:">=1,<=65535"`,
		tls:  bool   `hcl:"tls"`,
	}
	App_Config :: struct {
		name:    string   `hcl:"name" model:"len>=1"`,
		service: Service  `hcl:"service"`,
		tags:    []string `hcl:"tags"`,
	}

	src := transmute([]u8)string(`
name = "api"
tags = ["v1", "prod"]
service {
  host = "127.0.0.1"
  port = 8443
  tls  = true
}
`)
	got: App_Config
	uerr := hcl.unmarshal(src, &got, allocator = context.temp_allocator)
	testing.expect_value(t, uerr, nil)
	testing.expect_value(t, got.name, "api")
	testing.expect_value(t, got.service.host, "127.0.0.1")
	testing.expect_value(t, got.service.port, i64(8443))
	testing.expect_value(t, got.service.tls, true)
	testing.expect_value(t, len(got.tags), 2)
	testing.expect_value(t, got.tags[0], "v1")

	// `marshal` + `marshal_to` + round-trip `unmarshal`
	plan, perr := hcl.plan_make(App_Config)
	defer hcl.plan_destroy(&plan)
	testing.expect_value(t, perr, nil)

	out, merr := hcl.marshal(&got, .Hcl, {}, &plan)
	defer delete(out)
	testing.expect_value(t, merr, nil)

	buf: bytes.Buffer
	defer bytes.buffer_destroy(&buf)
	testing.expect_value(t, hcl.marshal_to(bytes.buffer_to_stream(&buf), &got, .Hcl, {}, &plan), nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), string(out))

	rt: App_Config
	testing.expect_value(t, hcl.unmarshal(out, &rt, allocator = context.temp_allocator), nil)
	testing.expect_value(t, rt.name, got.name)
	testing.expect_value(t, rt.service, got.service)

	// `model.compile` + `hcl.load` + `hcl.dump`
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, App_Config)
	testing.expect(t, cerr == nil)
	defer model.destroy(&m)

	loaded: App_Config
	lerr := hcl.load(&m, src, &loaded, allocator = context.temp_allocator)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, loaded.service.port, i64(8443))

	ddoc, derr := model.dump_document(&m, &loaded)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&ddoc)
	dumped, _, werr := hcl.write(&ddoc)
	defer delete(dumped)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, hcl.validate(dumped), nil)
}

@(test)
hcl_schema_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	ami_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {min_length = 4}, array = -1, object = -1})
	cnt_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Integer}, rules = {minimum = "1", maximum = "100"}, array = -1, object = -1})
	false_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1})

	srv_m := make([]rules.Member, 2)
	srv_m[0] = {name = "ami", node = ami_n, required = true}
	srv_m[1] = {name = "count", node = cnt_n, required = true}
	append(&d.objects, rules.Object{members = srv_m, additional = false_n, keys = rules.NONE})

	srv_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

	root_m := make([]rules.Member, 1)
	root_m[0] = {name = "server", node = srv_n, required = true}
	append(&d.objects, rules.Object{members = root_m, additional = false_n, keys = rules.NONE})

	root := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})
	d.root = root

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	Case :: struct {
		input: string,
		valid: bool,
	}
	cases := [?]Case{
		{"server {\n  ami = \"ami-123\"\n  count = 5\n}\n", true},
		{"server {\n  ami = \"ami-123\"\n  count = 500\n}\n", false},
		{"server {\n  ami = \"ami-123\"\n}\n", false},
	}
	for c in cases {
		src := transmute([]u8)c.input
		r_s := hcl.check(src, &plan)
		sink_s: check.Sink
		check.sink_init(&sink_s)
		r_ss := hcl.check(src, &plan, .Hcl, {}, &sink_s)
		testkit.check_parity(t, &plan, hcl.reads(.Hcl), hcl.as(.Hcl), src, c.valid, r_s, r_ss, &sink_s)
	}
	// `G009-F02`: `hcl.check` dispatches `$LAX` on `opts.budget.steps != 0`.
	valid_src := transmute([]u8)cases[0].input
	testing.expect(t, hcl.check(valid_src, &plan, .Hcl, {budget = {steps = 10_000}}).valid)
	r_step1 := hcl.check(valid_src, &plan, .Hcl, {budget = {steps = 1}})
	ex_s, is_es := r_step1.err.walk_err.(tape.Exceeded)
	testing.expect(t, !r_step1.valid && is_es && ex_s.kind == .Steps)
}

@(test)
hcl_budgets_depth_nodes_memory_steps_and_label_dos :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Depth budget on nested blocks (`G270-F08`: nested blocks require newlines inside braces).
	deep := transmute([]u8)string("a {\n  b {\n    c {\n      d = 1\n    }\n  }\n}\n")
	e_dep := hcl.validate(deep, .Hcl, {budget = {depth = 2}})
	ex_dep, is_dep := e_dep.(tape.Exceeded)
	testing.expect(t, is_dep && ex_dep.kind == .Depth)
	testing.expect_value(t, hcl.validate(deep, .Hcl, {budget = {depth = 4}}), nil)

	// 2. Depth budget enforced BEFORE collecting excessive block labels (anti-DoS!)
	lbl_sb: strings.Builder
	strings.builder_init(&lbl_sb, context.temp_allocator)
	strings.write_string(&lbl_sb, "blk")
	for _ in 0 ..< 200 {
		strings.write_string(&lbl_sb, ` "l"`)
	}
	strings.write_string(&lbl_sb, " {}\n")
	e_lbl := hcl.validate(transmute([]u8)strings.to_string(lbl_sb), .Hcl, {budget = {depth = 8}})
	ex_lbl, is_lbl := e_lbl.(tape.Exceeded)
	testing.expect(t, is_lbl && ex_lbl.kind == .Depth)

	// 3. Nodes budget
	many := transmute([]u8)string("a = 1\nb = 2\nc = 3\nd = 4\ne = 5\n")
	_, e_nod := hcl.build(many, .Hcl, {budget = {nodes = 4}})
	ex_nod, is_nod := e_nod.(tape.Exceeded)
	testing.expect(t, is_nod && ex_nod.kind == .Nodes)

	// 4. Steps budget (counts container opens)
	e_stp := hcl.validate(deep, .Hcl, {budget = {steps = 2}})
	ex_stp, is_stp := e_stp.(tape.Exceeded)
	testing.expect(t, is_stp && ex_stp.kind == .Steps)

	// 5. Memory budget
	_, e_mem := hcl.build(many, .Hcl, {budget = {memory = 64}})
	ex_mem, is_mem := e_mem.(tape.Exceeded)
	testing.expect(t, is_mem && ex_mem.kind == .Memory)
}

@(test)
hcl_malformed_inputs_and_exact_fault_offsets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		input: string,
		kind:  tape.Fault_Kind,
		at:    u64,
	}
	cases := [?]Case{
		{"a = 1\na = 2\n", .Duplicate_Key, 6},
		{"a = 1\na {}\n", .Duplicate_Key, 6},
		{"b \"x\" {}\nb \"x\" \"y\" {}\n", .Bad_Char, 9},
		{"/* unterminated", .Truncated, 0},
		{"a = \"unterminated", .Truncated, 4},
		{"a = \"bad\nline\"", .Bad_Char, 8},
		{"a = \"\\q\"", .Bad_Escape, 5},
		{"a = \"${var.x", .Truncated, 5},
		{"a = \"${var.x\"", .Truncated, 12},
		{"a = <<EOF\nhello\n", .Truncated, 4},
		{"a = 1 +++ 2\n", .Bad_Char, 7},
		{"a = +var.x\n", .Bad_Char, 4},
		{"a = [1 (2)]\n", .Bad_Char, 7},
		{"a = 1 2\n", .Bad_Char, 6},
		{"a = var.x ? 1\n", .Bad_Char, 13},
		{"[for]\n", .Bad_Char, 0},
		{"a = [for]\n", .Bad_Char, 8},
		{"a { b { c = 1 } }\n", .Bad_Char, 4},
		{"b \"${var.x}\" {}\n", .Bad_Char, 3},
		{"a = provider::aws::fn\n", .Bad_Char, 21},
		{"}\n", .Bad_Char, 0},
		{"block {\n  a = 1\n", .Truncated, 6},
		{"o = { a = 1, a = 2 }\n", .Duplicate_Key, 13},
	}

	testing.expect(t, .Template_Syntax in hcl.as(.Hcl).facts)
	// `G010-F04`: expr key vs literal key remain distinct under `tape.same_keys` and `Format.same_text`.
	kdoc, kerr := hcl.build(transmute([]u8)string("o = { local.k = 1, \"local.k\" = 2 }\n"))
	defer tape.destroy(&kdoc)
	testing.expect_value(t, kerr, nil)
	o_n, _ := hcl_at(&kdoc, tape.Name("o"))
	testing.expect(t, kdoc.nodes[o_n + 1].kind == .Plain && kdoc.nodes[o_n + 3].kind == .String)
	testing.expect(t, !hcl.as(.Hcl).same_text(kdoc.src, kdoc.nodes[o_n + 1], kdoc.src, kdoc.nodes[o_n + 3]))
	testing.expect(t, !tape.same_keys(hcl.as(.Hcl), kdoc.src, kdoc.nodes[o_n + 1], kdoc.src, kdoc.nodes[o_n + 3]))
	// `G270-F04`: leading zeros parse cleanly and normalize in `hcl_number`.
	zdoc, zerr := hcl.build(transmute([]u8)string("p = 01\nn = -01\nz = 00\nf = 01.5\ne = 01e1\n"))
	defer tape.destroy(&zdoc)
	testing.expect_value(t, zerr, nil)
	hcl_expect_int(t, &zdoc, 1, tape.Name("p"))
	hcl_expect_int(t, &zdoc, -1, tape.Name("n"))
	hcl_expect_int(t, &zdoc, 0, tape.Name("z"))
	// `G270-F02`/`F03`/`F06`/`R1-C4`/`R1-C5`/`R1-C8`: comments, glued dots, expr keys, template rollback, continued nodes.
	gdoc, gerr := hcl.build(transmute([]u8)string("a /* c1 */ = /* c2 */ f(1..., 1.5...)\nb = 1.foo\nc = 1.5e3.foo\nm = { 1 + 2 = \"three\" }\nt = [1, 2, 3, 4, 5][0]\n"), .Hcl, {budget = {nodes = 16}})
	defer tape.destroy(&gdoc)
	testing.expect_value(t, gerr, nil)
	an, _ := hcl_at(&gdoc, tape.Name("a"))
	testing.expect_value(t, len(tape.facts_of(&gdoc, an)), 2)
	_, c_err := hcl.validate(transmute([]u8)string("x = var.a\n  ? 1 : 2\n")).(tape.Fault)
	testing.expect(t, c_err)
	// `R1-C4`: `.Template_Syntax` must not leak when speculative `"${var.a}"` rolls back into `.Plain`.
	tdoc_r, terr_r := hcl.build(transmute([]u8)string("x = \"${var.a}\" + \"b\"\n"))
	defer tape.destroy(&tdoc_r)
	testing.expect_value(t, terr_r, nil)
	testing.expect(t, .Template_Syntax not_in tdoc_r.present)
	for c in cases {
		err := hcl.validate(transmute([]u8)c.input)
		f, ok := err.(tape.Fault)
		testing.expectf(t, ok, "expected Fault for %q, got %v", c.input, err)
		if ok {
			testing.expectf(t, f.kind == c.kind, "input %q: want kind %v, got %v", c.input, c.kind, f.kind)
			testing.expectf(t, f.at == c.at, "input %q: want at=%d, got at=%d", c.input, c.at, f.at)
		}
	}

	// Verify `error_message` formatting.
	bad_src := transmute([]u8)string("a = 1\na = 2\n")
	err := hcl.validate(bad_src)
	msg: [64]u8
	testing.expect_value(t, hcl.error_message(msg[:], err, bad_src), "2:1: Key defined twice")
}

@(test)
hcl_wide_1000_block_scaling :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	for i in 0 ..< 1000 {
		fmt.sbprintf(&sb, "resource \"aws_instance\" \"node_%d\" {{\n  ami = \"ami-%d\"\n  idx = %d\n}}\n", i, i, i)
	}
	src := transmute([]u8)strings.to_string(sb)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := tape.Reader{&doc, nil}
	res_n, _ := tape.member(r, tape.ROOT, "resource")
	aws_n, _ := tape.member(r, res_n, "aws_instance")
	cnt, _, lerr := tape.length(r, aws_n, context.allocator)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, cnt, 1000)

	// Spot-check first, middle, and last merged block.
	for idx in ([?]int{0, 500, 999}) {
		k := fmt.tprintf("node_%d", idx)
		nd, p := tape.member(r, aws_n, k)
		testing.expect_value(t, p, tape.Presence.Found)
		id_n, _ := tape.member(r, nd, "idx")
		num, nok := tape.node_number(&doc, id_n)
		testing.expect(t, nok && num == spell.Number{u64(idx), .Int})
	}

	// Write the 1,000-block merged document back to HCL (exercises wide O(N) duplicate check in writer) and re-validate.
	written, _, werr := hcl.write(&doc)
	defer delete(written)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, hcl.validate(written), nil)
}

@(test)
hcl_nested_block_array_edit_heredoc_edit_and_escaped_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	ops := hcl_ops()

	// 1. In-place edit inside promoted repeated block array inside labeled block + heredoc scalar replacement.
	src_str := `# Security group
resource "aws_security_group" "web" {
  description = <<EOF
old multi-line
description
EOF
  ingress {
    from_port = 80
    to_port   = 80
  }
  ingress {
    from_port = 443
    to_port   = 443
  }
}
extra = 1
`
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("resource"), tape.Name("aws_security_group"), tape.Name("web"), tape.Name("description")}, edit.val_string("updated"))
		testing.expect_value(tt, e1, nil)
		_, e2 := edit.set_path(ov, {tape.Name("resource"), tape.Name("aws_security_group"), tape.Name("web"), tape.Name("ingress"), tape.Index(0), tape.Name("to_port")}, edit.val_int(8080))
		testing.expect_value(tt, e2, nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.splices), 2)
		testing.expect(t, res.splices[0].subtree_only && res.splices[1].subtree_only)

		want := `# Security group
resource "aws_security_group" "web" {
  description = "updated"
  ingress {
    from_port = 80
    to_port   = 8080
  }
  ingress {
    from_port = 443
    to_port   = 443
  }
}
extra = 1
`
		testing.expect_value(t, string(res.bytes), want)
	}

	// 2. Top-level attribute deletion via splice, and block deletion via clean full-document fallback.
	if d2, r2, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(tt, edit.del_member(ov, rh, "extra"), nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&d2)
		defer edit.destroy_commit_result(&r2)
		testing.expect(t, !strings.contains(string(r2.bytes), "extra = 1"))
		testing.expect(t, strings.contains(string(r2.bytes), `resource "aws_security_group" "web"`))
	}
	if d3, r3, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(tt, edit.del_member(ov, rh, "resource"), nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&d3)
		defer edit.destroy_commit_result(&r3)
		testing.expect_value(t, string(r3.bytes), "extra = 1\n")
	}

	// 3. Escaped object keys detect duplicates (`"a"` vs `"\u0061"`) and escaped block labels merge/promote.
	dup_esc := transmute([]u8)string("o = { \"a\" = 1, \"\\u0061\" = 2 }\n")
	derr := hcl.validate(dup_esc)
	df, is_df := derr.(tape.Fault)
	testing.expect(t, is_df && df.kind == .Duplicate_Key)

	esc_lbl := transmute([]u8)string("blk \"fo\\u006f\" { a = 1 }\nblk \"foo\" { b = 2 }\n")
	edoc, eerr := hcl.build(esc_lbl)
	defer tape.destroy(&edoc)
	testing.expect_value(t, eerr, nil)
	er := tape.Reader{&edoc, nil}
	bn, _ := tape.member(er, tape.ROOT, "blk")
	fn, _ := tape.member(er, bn, "foo")
	testing.expect_value(t, edoc.nodes[fn].kind, tape.Kind.Array)
	elen, _, _ := tape.length(er, fn, context.allocator)
	testing.expect_value(t, elen, 2)

	// 4. Unicode identifier attribute.
	uni := transmute([]u8)string("café = \"espresso\"\n")
	udoc, uerr := hcl.build(uni)
	defer tape.destroy(&udoc)
	testing.expect_value(t, uerr, nil)
	un, up := tape.member(tape.Reader{&udoc, nil}, tape.ROOT, "café")
	testing.expect_value(t, up, tape.Presence.Found)
	utxt, uok := read_text(&udoc, un, context.temp_allocator)
	defer free_all(context.temp_allocator)
	testing.expect(t, uok && utxt == "espresso")
}

@(test)
hcl_comments_after_exprs_inline_block_and_template_non_ascii :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`ami = var.ami // ubuntu
ami2 = var.ami /* block comment */
div = var.a / var.b // division works
tup = [1 /* elem1 */, 2 /* elem2 */]
tup2 = [
  1
  # before comma
  ,
  2
]
obj = { a = 1 /* obj_a */, b = 2 /* obj_b */ }
tpl_utf8 = "${var.x # café
}"
`)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := tape.Reader{&doc, nil}

	// `ami = var.ami // ubuntu` parses cleanly with inline comment.
	expect_members_text(t, &doc, tape.ROOT, {{"ami", "var.ami"}, {"div", "var.a / var.b"}})
	n_ami, _ := tape.member(r, tape.ROOT, "ami")
	expect_single_fact(t, &doc, n_ami, .Comment_Inline, " ubuntu")
	n_ami2, _ := tape.member(r, tape.ROOT, "ami2")
	expect_single_fact(t, &doc, n_ami2, .Comment_Inline, " block comment ")

	// Inline `/* ... */` preserved on tuple elements and object entries; comment before newline-separated comma attaches to following element.
	e0, _ := hcl_at(&doc, tape.Name("tup"), tape.Index(0))
	e1, _ := hcl_at(&doc, tape.Name("tup"), tape.Index(1))
	t2_1, _ := hcl_at(&doc, tape.Name("tup2"), tape.Index(1))
	oa, _ := hcl_at(&doc, tape.Name("obj"), tape.Name("a"))
	ob, _ := hcl_at(&doc, tape.Name("obj"), tape.Name("b"))
	expect_single_fact(t, &doc, e0, .Comment_Inline, " elem1 ")
	expect_single_fact(t, &doc, e1, .Comment_Inline, " elem2 ")
	expect_single_fact(t, &doc, t2_1, .Comment, " before comma")
	expect_single_fact(t, &doc, oa, .Comment_Inline, " obj_a ")
	expect_single_fact(t, &doc, ob, .Comment_Inline, " obj_b ")

	// Non-ASCII comment inside `${...}` must clear `SPELLING_ASCII`.
	n_tpl, _ := tape.member(r, tape.ROOT, "tpl_utf8")
	testing.expect(t, n_tpl != tape.NO_NODE && doc.nodes[n_tpl].spelling & tape.SPELLING_ASCII == 0)
}

@(test)
hcl_bf_del_escapes_nested_templates_and_heredoc_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `\b`, `\f`, and `0x7F` (DEL) escape as `\u0008`, `\u000c`, `\u007f` and round-trip cleanly!
	jdoc, jerr := json.build(transmute([]u8)string("{\"ctrl\":\"a\\bb\\fc\x7fd\"}"))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)
	out, _, werr := hcl.write(&jdoc)
	defer delete(out)
	testing.expect_value(t, werr, nil)
	testing.expect(t, strings.contains(string(out), `"a\u0008b\u000cc\u007fd"`))

	rt, rterr := hcl.build(out)
	defer tape.destroy(&rt)
	testing.expect_value(t, rterr, nil)
	nc, _ := tape.member(tape.Reader{&rt, nil}, tape.ROOT, "ctrl")
	sc, okc := read_text(&rt, nc)
	testing.expect(t, okc && sc == "a\bb\fc\x7fd")

	// 2. Nested `"${"a ${"b"}"}"` templates and comments inside `${...}` in both strings and heredocs.
	nested := transmute([]u8)string("q = \"${\"a ${\"b\"}\"}\"\nh = <<-EOF\n  prefix ${\"a ${\"b\"}\"} suffix\n  $${literal_only}\n  EOF\n")
	ndoc, nerr := hcl.build(nested)
	defer tape.destroy(&ndoc)
	testing.expect_value(t, nerr, nil)
	nr := tape.Reader{&ndoc, nil}
	nq, _ := tape.member(nr, tape.ROOT, "q")
	sq, okq := read_text(&ndoc, nq)
	testing.expect(t, okq && sq == `${"a ${"b"}"}`)
	nh, _ := tape.member(nr, tape.ROOT, "h")
	sh, okh := read_text(&ndoc, nh)
	testing.expect(t, okh && sh == "prefix ${\"a ${\"b\"}\"} suffix\n${literal_only}\n")

	// 3. Heredoc template validation: unterminated `${...` rejected, depth enforced, `$${` allowed.
	bad_hd_tpl := transmute([]u8)string("x = <<EOF\nhello ${var.unclosed\nEOF\n")
	ferr := hcl.validate(bad_hd_tpl)
	f, is_f := ferr.(tape.Fault)
	testing.expect(t, is_f && f.kind == .Truncated)

	deep_hd_tpl := transmute([]u8)string("x = <<EOF\n${\"${\"${var.x}\"}\"}\nEOF\n")
	e_hd_dep := hcl.validate(deep_hd_tpl, .Hcl, {budget = {depth = 2}})
	ex_hd, is_ex := e_hd_dep.(tape.Exceeded)
	testing.expect(t, is_ex && ex_hd.kind == .Depth)

	esc_hd_tpl := transmute([]u8)string("x = <<EOF\n$${not_closed\nEOF\n")
	testing.expect_value(t, hcl.validate(esc_hd_tpl), nil)
	// 4. `G010-F03`: templates >4096 deep decode cleanly; >10_048 deep fail with `.Depth`.
	d4100 := strings.concatenate({"x = <<EOF\n", strings.repeat("${{a=", 4100, context.temp_allocator), "1", strings.repeat("}}", 4100, context.temp_allocator), "\n$${lit}\nEOF\n"}, context.temp_allocator)
	tdoc, terr := hcl.build(transmute([]u8)d4100, .Hcl, {budget = {depth = 20_000}})
	defer tape.destroy(&tdoc)
	testing.expect_value(t, terr, nil)
	tx, _ := hcl_at(&tdoc, tape.Name("x"))
	ts, tok := read_text(&tdoc, tx)
	testing.expect(t, tok && strings.has_suffix(ts, "\n${lit}\n"))
	d10050 := strings.concatenate({"x = \"", strings.repeat("${{a=", 10050, context.temp_allocator), "1", strings.repeat("}}", 10050, context.temp_allocator), "\"\n"}, context.temp_allocator)
	e_cap := hcl.validate(transmute([]u8)d10050, .Hcl, {budget = {depth = 20_000}})
	ex_cap, is_cap := e_cap.(tape.Exceeded)
	testing.expect(t, is_cap && ex_cap.kind == .Depth)
}

@(test)
hcl_large_escaped_keys_and_heredoc_streaming :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Build a 700-byte key (> 512 B) and its escaped equivalent (`\u0061` for `'a'`).
	long_plain := strings.repeat("a", 700, context.temp_allocator)
	long_esc := strings.concatenate({`\u0061`, strings.repeat("a", 699, context.temp_allocator)}, context.temp_allocator)

	// 1. Lookup via `tape.member` on a >512 B escaped key exercises unbounded streaming `same_text`/`key_hash`.
	ok_src := fmt.tprintf("o = {{\n  \"%s\" = 42\n}}\n", long_esc)
	doc, berr := hcl.build(transmute([]u8)ok_src)
	defer tape.destroy(&doc)
	testing.expect_value(t, berr, nil)
	r := tape.Reader{&doc, nil}
	on, _ := tape.member(r, tape.ROOT, "o")
	vn, pv := tape.member(r, on, long_plain)
	testing.expect_value(t, pv, tape.Presence.Found)
	num, nok := tape.node_number(&doc, vn)
	testing.expect(t, nok && num == spell.Number{42, .Int})

	// 3. Streaming `same_text` & `key_hash` on a >512 B heredoc vs quoted string.
	hd_src := fmt.tprintf("h = <<EOF\n%s\nEOF\ns = \"%s\\n\"\n", long_plain, long_plain)
	hdoc, herr := hcl.build(transmute([]u8)hd_src)
	defer tape.destroy(&hdoc)
	testing.expect_value(t, herr, nil)
	hr := tape.Reader{&hdoc, nil}
	hn, _ := tape.member(hr, tape.ROOT, "h")
	sn, _ := tape.member(hr, tape.ROOT, "s")
	hcl_fmt := hcl.as(.Hcl)
	testing.expect(t, hcl_fmt.same_text(hdoc.src, hdoc.nodes[hn], hdoc.src, hdoc.nodes[sn]))
	testing.expect_value(t, hcl_fmt.key_hash(hdoc.src, hdoc.nodes[hn]), hcl_fmt.key_hash(hdoc.src, hdoc.nodes[sn]))
}

@(test)
hcl_pieces_refusal_depth_boundary_and_model_node :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("a = 1\n")
	pieces: tape.Pieces
	opts := hcl.Options{pieces = &pieces}

	// 1. Every read entry refuses `opts.pieces != nil` with `Bad_Option{"pieces"}`.
	testing.expect_value(t, hcl.validate(src, .Hcl, opts), tape.Error(tape.Bad_Option{"pieces"}))
	_, berr := hcl.build(src, .Hcl, opts)
	testing.expect_value(t, berr, tape.Error(tape.Bad_Option{"pieces"}))
	d, _ := tape.demand_of({{tape.Name("a")}})
	defer tape.destroy(&d)
	_, serr := hcl.scan(src, &d, .Hcl, {}, opts)
	testing.expect_value(t, serr, tape.Error(tape.Bad_Option{"pieces"}))
	_, se_err := hcl.scan(src, &d, .Hcl, {stop_early = true})
	testing.expect_value(t, se_err, tape.Error(tape.Bad_Option{"stop_early"}))
	nh: hook.No_Hooks
	regs: hook.Regs
	_, werr, _ := hcl.walk(src, opts, &nh, &regs, hook.no_hook)
	testing.expect_value(t, werr, tape.Error(tape.Bad_Option{"pieces"}))
	S :: struct { a: i64 `hcl:"a"` }
	s: S
	testing.expect_value(t, hcl.unmarshal(src, &s, .Hcl, {}, opts), tape.Error(tape.Bad_Option{"pieces"}))

	// 2. Exact `budget.depth` boundary (scalars do not consume extra depth).
	arr1 := transmute([]u8)string("a = [1]\n")
	testing.expect_value(t, hcl.validate(arr1, .Hcl, {budget = {depth = 1}}), nil)

	arr2 := transmute([]u8)string("a = [[1]]\n")
	e_a1 := hcl.validate(arr2, .Hcl, {budget = {depth = 1}})
	ex_a1, is_a1 := e_a1.(tape.Exceeded)
	testing.expect(t, is_a1 && ex_a1.kind == .Depth)
	testing.expect_value(t, hcl.validate(arr2, .Hcl, {budget = {depth = 2}}), nil)

	obj1 := transmute([]u8)string("a = { k = 1 }\n")
	testing.expect_value(t, hcl.validate(obj1, .Hcl, {budget = {depth = 1}}), nil)

	// 3. `R1-C2`/`R1-C5`: `open_lo = max(u64)` returns false; direct `Format.decode` preserves raw undecoded text.
	pdoc, perr := hcl.build(transmute([]u8)string("o = {}\ns = \"raw\"\n"))
	defer tape.destroy(&pdoc)
	testing.expect_value(t, perr, nil)
	bad_nodes := make([]tape.Node, len(pdoc.nodes), context.temp_allocator)
	copy(bad_nodes, pdoc.nodes)
	on, _ := hcl_at(&pdoc, tape.Name("o"))
	bad_nodes[on] = {lo = max(u64), kind = .Object, spelling = 1 << 13}
	bad_doc := pdoc
	bad_doc.nodes = bad_nodes
	_, ce_ok := hcl.as(.Hcl).close_end(&bad_doc, on)
	testing.expect(t, !ce_ok)
	sn, _ := hcl_at(&pdoc, tape.Name("s"))
	dbuf: [8]u8
	ds, dok := hcl.as(.Hcl).decode(pdoc.src, pdoc.nodes[sn], dbuf[:], nil)
	testing.expect(t, dok && ds == "raw")
}

@(test)
hcl_write_idiomatic_blocks_style_facts_and_heredoc_plain :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Idiomatic block round-trip on native comment-free doc (fast path) AND sorted/commented doc (general path).
	src := transmute([]u8)string(`locals {
  env = "prod"
}
resource "aws_instance" "web" {
  ami = "ami-111"
  tags = {
    Name = "web"
  }
  ingress {
    from_port = 80
  }
  ingress {
    from_port = 443
  }
}
resource "aws_instance" "db" {
  ami = "ami-222"
}
`)
	doc, err := hcl.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)

	// Fast path
	out_fast, _, werr1 := hcl.write(&doc)
	defer delete(out_fast)
	testing.expect_value(t, werr1, nil)
	testing.expect_value(t, string(out_fast), string(src))

	// General path (`sort_keys = true` forces general path): verify real block headers emitted and round-trips!
	out_gen, _, werr2 := hcl.write(&doc, .Hcl, {sort_keys = true})
	defer delete(out_gen)
	testing.expect_value(t, werr2, nil)
	gen_s := string(out_gen)
	testing.expect(t, strings.contains(gen_s, "locals {\n"))
	testing.expect(t, strings.contains(gen_s, "resource \"aws_instance\" \"db\" {\n"))
	testing.expect(t, strings.contains(gen_s, "resource \"aws_instance\" \"web\" {\n"))
	testing.expect(t, strings.contains(gen_s, "  tags = {\n"))
	testing.expect(t, strings.contains(gen_s, "  ingress {\n"))
	testing.expect_value(t, hcl.validate(out_gen), nil)

	// 2. `.Plain` expression ending with a heredoc before `,` or inline comment round-trips cleanly!
	hd_plain := transmute([]u8)string("arr = [\n  var.ok ? \"a\" : <<EOF\nhi\nEOF\n  ,\n  \"next\"\n]\nx = var.ok ? \"a\" : <<EOF\nhi\nEOF\n")
	hdoc, herr := hcl.build(hd_plain)
	defer tape.destroy(&hdoc)
	testing.expect_value(t, herr, nil)
	hout, _, hwerr := hcl.write(&hdoc)
	defer delete(hout)
	testing.expect_value(t, hwerr, nil)
	testing.expect_value(t, hcl.validate(hout), nil)

	// 3. Explicit `.Style` facts: `.@style = "plain"` on string & `.@style = "block"` on object.
	if res, ok := testkit.run_edit(t, hcl_ops(), "a = \"old\"\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		ah, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_string("var.region"))
		testing.expect_value(tt, e1, nil)
		testing.expect_value(tt, edit.set_style(ov, ah, .Plain), nil)
		rh, _ := edit.ensure_root(ov)
		bh, e2 := edit.insert_member(ov, rh, -1, "custom", edit.val_object())
		testing.expect_value(tt, e2, nil)
		_, e3 := edit.insert_member(ov, bh, -1, "k", edit.val_int(1))
		testing.expect_value(tt, e3, nil)
		testing.expect_value(tt, edit.set_style(ov, bh, .Block), nil)
	}, {}, runtime.heap_allocator()); ok {
		defer edit.destroy_commit_result(&res)
		res_s := string(res.bytes)
		testing.expect(t, strings.contains(res_s, "a = var.region\n"))
		testing.expect(t, strings.contains(res_s, "custom {\n  k = 1\n}\n"))
		testing.expect_value(t, hcl.validate(res.bytes), nil)
	}
}

@(test)
hcledit_surgical_block_splices_and_edit_hardening :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	ops := hcl_ops()

	src_str := `# Production config
locals {
  env = "prod"
}

# Web tier
resource "aws_instance" "web" {
  ami           = var.ami     # ubuntu LTS
  instance_type = "t3.micro"
}

# DB tier
resource "aws_instance" "db" {
  ami           = "ami-db"
  instance_type = "t3.large"
}
`

	// 1. In-place attribute INSERT inside existing `STYLE_BLOCK` (preserves alignment, comments, and `db` block!).
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, ierr := edit.set_path(ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("monitoring")}, edit.val_bool(true))
		testing.expect_value(tt, ierr, nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.splices), 1)
		want := `# Production config
locals {
  env = "prod"
}

# Web tier
resource "aws_instance" "web" {
  ami           = var.ami     # ubuntu LTS
  instance_type = "t3.micro"
  monitoring = true
}

# DB tier
resource "aws_instance" "db" {
  ami           = "ami-db"
  instance_type = "t3.large"
}
`
		testing.expect_value(t, string(res.bytes), want)
	}

	// 2. In-place attribute DELETE and RENAME inside existing `STYLE_BLOCK`.
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		wn, _ := hcl_at(doc, tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"))
		web_h, werr := edit.handle_for_base(ov, wn)
		testing.expect_value(tt, werr, nil)
		testing.expect_value(tt, edit.rename_member(ov, web_h, "ami", "ami_id"), nil)
		testing.expect_value(tt, edit.del_member(ov, web_h, "instance_type"), nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.splices), 2)
		want := `# Production config
locals {
  env = "prod"
}

# Web tier
resource "aws_instance" "web" {
  ami_id           = var.ami     # ubuntu LTS
}

# DB tier
resource "aws_instance" "db" {
  ami           = "ami-db"
  instance_type = "t3.large"
}
`
		testing.expect_value(t, string(res.bytes), want)
	}

	// 3. In-place BLOCK DELETION (`del(.resource.aws_instance.web)`) preserving `locals` and `db` byte-for-byte!
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web")}), nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.splices), 1)
		got := string(res.bytes)
		testing.expect(t, !strings.contains(got, `resource "aws_instance" "web"`))
		testing.expect(t, !strings.contains(got, `# Web tier`))
		testing.expect(t, strings.contains(got, `# DB tier`))
		testing.expect(t, strings.contains(got, `ami           = "ami-db"`))
		testing.expect(t, strings.contains(got, "locals {\n  env = \"prod\"\n}"))
	}

	// 4. Dirty `--reflow` preserves BOTH real `STYLE_BLOCK` syntax AND unquoted `.Plain` expressions (`var.ami`)!
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, e := edit.insert_member(ov, rh, 0, "top", edit.val_int(1))
		testing.expect_value(tt, e, nil)
	}, {reflow = true}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, `resource "aws_instance" "web" {`))
		testing.expect(t, strings.contains(got, `ami = var.ami # ubuntu LTS`))
		testing.expect(t, strings.contains(got, `locals {`))
		testing.expect(t, !strings.contains(got, `"var.ami"`))
	}

	// 5. Hardening: invalid `.Number_Text` and `.Raw` with trailing `#` comment are refused; inserted node with fact falls back cleanly.
	for bad_val in ([?]edit.Edit_Value{edit.val_number_text("01"), edit.Edit_Value{kind = .Raw, text = "1 # bad trailing comment"}}) {
		bv := bad_val
		testkit.expect_edit_refusal(t, ops, src_str, &bv, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, p: rawptr) {
			_, _ = edit.set_path(ov, {tape.Name("locals"), tape.Name("env")}, (^edit.Edit_Value)(p)^)
		}, .Format_Impossible, .Unspellable_Value, {}, alloc)
	}
	if res, ok := testkit.run_edit(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		ih, _ := edit.insert_member(ov, rh, -1, "added", edit.val_int(99))
		testing.expect_value(tt, edit.set_fact(ov, ih, .Comment, {"added comment"}), nil)
	}, {}, alloc); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "# added comment\nadded = 99\n"))
	}
}

@(test)
hcl_round2_number_form_depth_parity_and_streaming_wide_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `tape.number_form` on HCL floats, exponents, and signed integers.
	num_src := transmute([]u8)string("pi = 3.14\nsci = 1.5e2\nneg = -42\nzero = 0\n")
	ndoc, nerr := hcl.build(num_src)
	defer tape.destroy(&ndoc)
	testing.expect_value(t, nerr, nil)
	nr := tape.Reader{&ndoc, nil}
	for nc in ([?]struct {
		key:         string,
		int_d, fr_d: u8,
		exp:         bool,
	}{
		{"pi", 1, 2, false},
		{"sci", 1, 1, true},
		{"neg", 2, 0, false},
		{"zero", 1, 0, false},
	}) {
		n, _ := tape.member(nr, tape.ROOT, nc.key)
		nf, ok := tape.number_form(&ndoc, n)
		testing.expect(t, ok && nf.int_digits == nc.int_d && nf.frac_digits == nc.fr_d && nf.exponent == nc.exp)
	}

	// 2. Nested repeated-block `budget.depth = 4` parity between `hcl.validate` and `hcl.build`:
	//    a(1) -> b(2) -> c(3); second `b {}` bumps c to 4; second `a {}` bumps c to 5 (> 4)!
	deep_rep := transmute([]u8)string("a {\n  b {\n    c {}\n  }\n  b {}\n}\na {}\n")
	v_err4 := hcl.validate(deep_rep, .Hcl, {budget = {depth = 4}})
	_, b_err4 := hcl.build(deep_rep, .Hcl, {budget = {depth = 4}})
	vex4, is_vex4 := v_err4.(tape.Exceeded)
	bex4, is_bex4 := b_err4.(tape.Exceeded)
	testing.expect(t, is_vex4 && vex4.kind == .Depth)
	testing.expect(t, is_bex4 && bex4.kind == .Depth)

	// At `budget.depth = 5`, both `validate` and `build` succeed.
	testing.expect_value(t, hcl.validate(deep_rep, .Hcl, {budget = {depth = 5}}), nil)
	ddoc5, b_err5 := hcl.build(deep_rep, .Hcl, {budget = {depth = 5}})
	defer tape.destroy(&ddoc5)
	testing.expect_value(t, b_err5, nil)

	// 3. Zero-alloc streaming Bloom/hash/compare in indexed (`> 16` keys) objects across boundary lengths.
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	for target_len in ([?]int{1, 4, 16, 17, 600}) {
		plain := strings.repeat("k", target_len, context.temp_allocator)
		esc := strings.concatenate({`\u006b`, strings.repeat("k", target_len - 1, context.temp_allocator)}, context.temp_allocator)
		strings.builder_reset(&sb)
		strings.write_string(&sb, "o = {\n")
		for i in 0 ..< 20 {
			fmt.sbprintf(&sb, "  \"pad_%d\" = %d\n", i, i)
		}
		fmt.sbprintf(&sb, "  \"%s\" = 1\n  \"%s\" = 2\n}\n", plain, esc)
		derr := hcl.validate(transmute([]u8)strings.to_string(sb))
		df, is_df := derr.(tape.Fault)
		testing.expectf(t, is_df && df.kind == .Duplicate_Key, "len=%d: expected Duplicate_Key, got %v", target_len, derr)

		// Also verify `records_open` (`find_child_str`) lookup on the indexed escaped key.
		strings.builder_reset(&sb)
		strings.write_string(&sb, "o = {\n")
		for i in 0 ..< 20 {
			fmt.sbprintf(&sb, "  \"pad_%d\" = %d\n", i, i)
		}
		fmt.sbprintf(&sb, "  \"%s\" = {{ hit = 7 }}\n}}\n", esc)
		rec_src := transmute([]u8)strings.to_string(sb)
		r := hcl.records_open(rec_src, .Members, .Hcl, {}, {tape.Name("o"), tape.Name(plain)})
		defer tape.destroy(&r)
		recs: [4]tape.Record
		bad_n := hcl.records_validate(&r, recs[:])
		testing.expectf(t, bad_n == 0 && r.err == nil && r.index == 1, "len=%d: expected 1 valid record, got bad=%d idx=%d err=%v", target_len, bad_n, r.index, r.err)
	}
	// `R1-C2`/`R1-C3`/`R1-C6`/`R1-C7`: seed, deep continued tuple, u64 wrap, literal-over-expr key preference.
	testing.expect_value(t, hcl.validate(transmute([]u8)string("a = 1\nb = 2\n"), .Hcl, {seed = 0x1234_5678}), nil)
	deep_cont := strings.concatenate({"x = ", strings.repeat("[", 64, context.temp_allocator), "1", strings.repeat("]+1", 64, context.temp_allocator), "\n"}, context.temp_allocator)
	testing.expect_value(t, hcl.validate(transmute([]u8)deep_cont), nil)
	w_doc, w_err := hcl.build(transmute([]u8)string("a = 1\n"), .Hcl, {budget = {nodes = max(u32)}})
	defer tape.destroy(&w_doc)
	testing.expect_value(t, w_err, nil)
	rk_src := transmute([]u8)string("o = { local.k = { e = 1 }, \"local.k\" = { l = 2 } }\n")
	rk := hcl.records_open(rk_src, .Members, .Hcl, {}, {tape.Name("o"), tape.Name("local.k")})
	defer tape.destroy(&rk)
	rk_recs: [2]tape.Record
	testing.expect_value(t, hcl.records_next(&rk, rk_recs[:]), 1)
	testing.expect_value(t, string(rk_src[rk_recs[0].key.lo:][:rk_recs[0].key.n]), "l")
}

@(test)
hcl_reflow_validation_style_tightening_and_dropped_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	ops := hcl_ops()
	base_str := "a = 1\nb = \"hi\"\n"

	// 1-2. `--reflow` refuses invalid `.Raw` and invalid `.Number_Text` (`01`, `NaN`, `Inf`, `bogus`).
	for bad_val in ([?]edit.Edit_Value{
		edit.Edit_Value{kind = .Raw, text = "1\ninjected = 2"}, edit.Edit_Value{kind = .Raw, text = "var.x\n"}, edit.Edit_Value{kind = .Raw, text = "\nvar.x"}, edit.Edit_Value{kind = .Raw, text = "var.x # c"},
		edit.val_number_text("01"), edit.val_number_text("NaN"), edit.val_number_text("Inf"), edit.val_number_text("-Infinity"), edit.val_number_text("bogus"),
	}) {
		bv := bad_val
		testkit.expect_edit_refusal(t, ops, base_str, &bv, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, p: rawptr) {
			_, _ = edit.set_path(ov, {tape.Name("a")}, (^edit.Edit_Value)(p)^)
		}, .Format_Impossible, .Unspellable_Value, {reflow = true}, alloc)
	}

	// 3. `.Style = .Plain` on `.String` refuses non-`.Plain` literals (e.g. `"42"`) by quoting them,
	//    and foreign (non-HCL) documents with `.Style = .Plain` facts are always quoted.
	if res, ok := testkit.run_edit(t, ops, base_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		bh, _ := edit.set_path(ov, {tape.Name("b")}, edit.val_string("42"))
		testing.expect_value(tt, edit.set_style(ov, bh, .Plain), nil)
	}, {reflow = true}, alloc); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "b = \"42\"\n"))
	}

	// Materialize WITHOUT `target_format = as(.Hcl)` to simulate a foreign (e.g. YAML) document with `.Style = .Plain`.
	{
		doc, err := hcl.build(transmute([]u8)base_str, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		bh, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_string("var.region"))
		testing.expect_value(t, edit.set_style(&ov, bh, .Plain), nil)
		foreign_doc, merr := edit.materialize_subtree(&ov, ov.root, tape.ROOT, {}, alloc)
		defer tape.destroy_document(&foreign_doc)
		testing.expect_value(t, merr, nil)
		out, fdrop, werr := hcl.write(&foreign_doc, .Hcl, {}, alloc)
		defer delete(out, alloc)
		testing.expect_value(t, werr, nil)
		testing.expect(t, .Style in fdrop)
		testing.expect(t, strings.contains(string(out), "b = \"var.region\"\n"))
	}

	// 4. Unemitted `.Comment_Foot` / `.Comment_Inline` on `.Implicit_Labels` / `.Implicit_Array` frames are recorded in `dropped`.
	{
		blk_src := transmute([]u8)string("resource \"aws_instance\" \"web\" {\n  ami = \"ami-1\"\n}\n")
		bdoc, berr := hcl.build(blk_src, .Hcl, {}, alloc)
		defer tape.destroy_document(&bdoc)
		testing.expect_value(t, berr, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &bdoc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		res_n, _ := tape.member(tape.Reader{&bdoc, nil}, tape.ROOT, "resource")
		res_h, herr := edit.handle_for_base(&ov, res_n)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.set_fact(&ov, res_h, .Comment_Foot, {"dropped foot"}), nil)
		testing.expect_value(t, edit.set_fact(&ov, res_h, .Comment_Inline, {"dropped inline"}), nil)
		testing.expect_value(t, edit.ensure_linked(&ov), nil)

		mat, merr := edit.materialize_subtree(&ov, ov.root, tape.ROOT, {target_format = hcl.as(.Hcl)}, alloc)
		defer tape.destroy_document(&mat)
		testing.expect_value(t, merr, nil)
		out, dropped, werr := hcl.write(&mat, .Hcl, {}, alloc)
		defer delete(out, alloc)
		testing.expect_value(t, werr, nil)
		testing.expect(t, .Comment_Foot in dropped && .Comment_Inline in dropped)
		// Multi-line `.Comment_Inline` after heredoc is dropped without inserting a spurious blank line (R1 C6).
		hd_doc, hd_err := hcl.build(transmute([]u8)string("a = <<EOT\nhi\nEOT\n"), .Hcl, {}, alloc)
		defer tape.destroy_document(&hd_doc)
		testing.expect_value(t, hd_err, nil)
		hov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&hov, &hd_doc, alloc), nil)
		defer hcl.edit_destroy(&hov)
		an, _ := tape.member(tape.Reader{&hd_doc, nil}, tape.ROOT, "a")
		ah, _ := edit.handle_for_base(&hov, an)
		testing.expect_value(t, edit.set_fact(&hov, ah, .Comment_Inline, {"l1\nl2"}), nil)
		testing.expect_value(t, edit.ensure_linked(&hov), nil)
		hmat, hmerr := edit.materialize_subtree(&hov, hov.root, tape.ROOT, {target_format = hcl.as(.Hcl)}, alloc)
		defer tape.destroy_document(&hmat)
		testing.expect_value(t, hmerr, nil)
		hout, hdrop, hwerr := hcl.write(&hmat, .Hcl, {}, alloc)
		defer delete(hout, alloc)
		testing.expect_value(t, hwerr, nil)
		testing.expect(t, .Comment_Inline in hdrop && !strings.contains(string(hout), "\n\n"), string(hout))
	}
	// G269-F02 / R1-C2 / R1-C3: unplaceable comments refused on same-format reflow.
	testkit.expect_edit_refusal(t, ops, base_str, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, _ := hcl_at(doc, tape.Name("a"))
		ah, _ := edit.handle_for_base(ov, an)
		testing.expect_value(tt, edit.set_fact(ov, ah, .Comment_Foot, {"bad foot"}), nil)
	}, .Format_Impossible, .Fact_No_Place, {reflow = true}, alloc)
	testkit.expect_edit_refusal(t, ops, "resource \"r\" \"x\" {\n  k = 1\n}\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rn, _ := hcl_at(doc, tape.Name("resource"))
		rh, _ := edit.handle_for_base(ov, rn)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment_Inline, {"bad implicit"}), nil)
	}, .Format_Impossible, .Fact_No_Place, {reflow = true}, alloc)
}

@(test)
hcl_edit_nested_del_dup_keys_multiline_comments_and_heredoc :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	ops := hcl_ops()

	// 1. Nested `STYLE_IMPLICIT` block deletion preserves outer block header & same-line outer comment!
	{
		src_str := `resource "aws_security_group" "sg" { # keep outer comment
  # ingress 1 comment
  ingress {
    from_port = 80
  }
  # ingress 2 comment
  ingress {
    from_port = 443
  }
  # ingress 3 comment
  ingress {
    from_port = 8080
  }
}
`
		if new_doc, res, ok := testkit.run_edit_doc(t, ops, src_str, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			testing.expect_value(tt, edit.del_path(ov, {tape.Name("resource"), tape.Name("aws_security_group"), tape.Name("sg"), tape.Name("ingress"), tape.Index(0)}), nil)
		}, {}, alloc); ok {
			defer tape.destroy_document(&new_doc)
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, len(res.splices), 1)
			want := `resource "aws_security_group" "sg" { # keep outer comment
  # ingress 2 comment
  ingress {
    from_port = 443
  }
  # ingress 3 comment
  ingress {
    from_port = 8080
  }
}
`
			testing.expect_value(t, string(res.bytes), want)
		}
	}

	// 2. Duplicate key refusal on surgical insert & rename (body & label map).
	testkit.expect_edit_refusal(t, ops, "a = 1\nb = 2\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, _ = edit.insert_member(ov, rh, -1, "a", edit.val_int(9))
	}, .Format_Impossible, .Bad_Name, {}, alloc)
	testkit.expect_edit_refusal(t, ops, "a = 1\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(tt, edit.rename_member(ov, rh, "b", "a"), nil)
	}, .Format_Impossible, .Bad_Name, {}, alloc)

	// 3. Multi-line `/* ... */` comment on deleted attribute and deleted block refuses without `--reflow` and falls back cleanly with `reflow = true`!
	del_a_fn :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(tt, edit.del_member(ov, rh, "a"), nil)
	}
	testkit.expect_edit_refusal(t, ops, "a = 1 /* multi\nline */\nb = 2\n", del_a_fn, .Layout_Conflict, .Layout_Reflow_Needed, {}, alloc)
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, "a = 1 /* multi\nline */\nb = 2\n", del_a_fn, {reflow = true}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, hcl.validate(res.bytes), nil)
		testing.expect(t, !strings.contains(string(res.bytes), "a = 1") && strings.contains(string(res.bytes), "b = 2"))
	}
	del_web_fn :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web")}), nil)
	}
	web_src := "/* multi\nline */ resource \"aws_instance\" \"web\" {\n  ami = \"ami-1\"\n}\nresource \"aws_instance\" \"db\" {\n  ami = \"ami-2\"\n}\n"
	testkit.expect_edit_refusal(t, ops, web_src, del_web_fn, .Layout_Conflict, .Layout_Reflow_Needed, {}, alloc)
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, web_src, del_web_fn, {reflow = true}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, hcl.validate(res.bytes), nil)
		testing.expect(t, !strings.contains(string(res.bytes), `"web"`) && strings.contains(string(res.bytes), `"db"`))
	}

	// 4. Inserting a non-indented `<<EOF` heredoc into an indented block refuses without `--reflow` and falls back cleanly with `reflow = true`.
	ins_heredoc_fn :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("locals"), tape.Name("msg")}, edit.Edit_Value{kind = .Raw, text = "<<EOF\nhello\nEOF"})
		testing.expect_value(tt, serr, nil)
	}
	testkit.expect_edit_refusal(t, ops, "locals {\n  env = \"prod\"\n}\n", ins_heredoc_fn, .Layout_Conflict, .Layout_Reflow_Needed, {}, alloc)
	if new_doc, res, ok := testkit.run_edit_doc(t, ops, "locals {\n  env = \"prod\"\n}\n", ins_heredoc_fn, {reflow = true}, alloc); ok {
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, hcl.validate(res.bytes), nil)
		msg, pm := hcl_at(&new_doc, tape.Name("locals"), tape.Name("msg"))
		testing.expect_value(t, pm, tape.Presence.Found)
		msg_s, mok := read_text(&new_doc, msg)
		defer free_all(context.temp_allocator)
		testing.expect(t, mok && msg_s == "hello\n")
	}
}

@(test)
hcledit_sibling_block_insert_label_rename_and_array_append :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	ops := hcl_ops()

	web_src := `# Production web server
resource "aws_instance" "web" {
  ami           = var.ami # ubuntu
  instance_type = "t3.micro"
}
`
	Splice_Case :: struct {
		src, want:    string,
		want_splices: int,
		mutate:       testkit.Edit_Mutate_Proc,
	}
	for tc in ([?]Splice_Case{
		// 1. Sibling labeled-block insertion.
		{web_src, `# Production web server
resource "aws_instance" "web" {
  ami           = var.ami # ubuntu
  instance_type = "t3.micro"
}

resource "aws_instance" "db" {
  ami = "ami-999"
}
`, 1, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			db_h, e1 := edit.set_path(ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("db")}, edit.val_object())
			testing.expect_value(tt, e1, nil)
			_, e2 := edit.insert_member(ov, db_h, -1, "ami", edit.val_string("ami-999"))
			testing.expect_value(tt, e2, nil)
		}},
		// 2. In-place block label rename: `"web"` -> `"api"`.
		{web_src, `# Production web server
resource "aws_instance" "api" {
  ami           = var.ami # ubuntu
  instance_type = "t3.micro"
}
`, 1, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			an, _ := hcl_at(doc, tape.Name("resource"), tape.Name("aws_instance"))
			aws_h, aerr := edit.handle_for_base(ov, an)
			testing.expect_value(tt, aerr, nil)
			testing.expect_value(tt, edit.rename_member(ov, aws_h, "web", "api"), nil)
		}},
		// 2b. In-place label rename across repeated labeled blocks.
		{`# Provisioners
provisioner "local-exec" {
  command = "echo 1" # first
}
provisioner "local-exec" {
  command = "echo 2" # second
}
`, `# Provisioners
provisioner "remote-exec" {
  command = "echo 1" # first
}
provisioner "remote-exec" {
  command = "echo 2" # second
}
`, 2, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			pn, _ := hcl_at(doc, tape.Name("provisioner"))
			prov_h, perr := edit.handle_for_base(ov, pn)
			testing.expect_value(tt, perr, nil)
			testing.expect_value(tt, edit.rename_member(ov, prov_h, "local-exec", "remote-exec"), nil)
		}},
		// 3a. Appending a new block to a nested repeated-block array.
		{`# Security group
resource "aws_security_group" "sg" {
  # HTTP
  ingress {
    from_port = 80
    to_port   = 80
  }
  # SSH
  ingress {
    from_port = 22
    to_port   = 22
  }
}
`, `# Security group
resource "aws_security_group" "sg" {
  # HTTP
  ingress {
    from_port = 80
    to_port   = 80
  }
  # SSH
  ingress {
    from_port = 22
    to_port   = 22
  }
  ingress {
    from_port = 443
  }
}
`, 1, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			in_n, _ := hcl_at(doc, tape.Name("resource"), tape.Name("aws_security_group"), tape.Name("sg"), tape.Name("ingress"))
			ing_h, ierr := edit.handle_for_base(ov, in_n)
			testing.expect_value(tt, ierr, nil)
			new_ing, e1 := edit.insert_element(ov, ing_h, -1, edit.val_object())
			testing.expect_value(tt, e1, nil)
			_, e2 := edit.insert_member(ov, new_ing, -1, "from_port", edit.val_int(443))
			testing.expect_value(tt, e2, nil)
		}},
		// 3b. Appending a new block to a root repeated-block array.
		{`# Rule 1
ingress {
  from_port = 80
}
# Rule 2
ingress {
  from_port = 22
}
`, `# Rule 1
ingress {
  from_port = 80
}
# Rule 2
ingress {
  from_port = 22
}
ingress {
  from_port = 443
}
`, 1, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			in_n, _ := hcl_at(doc, tape.Name("ingress"))
			ing_h, ierr := edit.handle_for_base(ov, in_n)
			testing.expect_value(tt, ierr, nil)
			new_ing, e1 := edit.insert_element(ov, ing_h, -1, edit.val_object())
			testing.expect_value(tt, e1, nil)
			_, e2 := edit.insert_member(ov, new_ing, -1, "from_port", edit.val_int(443))
			testing.expect_value(tt, e2, nil)
		}},
	}) {
		if new_doc, res, ok := testkit.run_edit_doc(t, ops, tc.src, tc.mutate, {}, alloc); ok {
			defer tape.destroy_document(&new_doc)
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, len(res.splices), tc.want_splices)
			testing.expect_value(t, string(res.bytes), tc.want)
		}
	}
}

@(test)
regression_round3_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator
	ops := hcl_ops()
	defer free_all(context.temp_allocator)

	// 1. P0-1: Interleaved blocks + `commit_document` preserves `db.ami` offsets accurately.
	if ndoc, res, ok := testkit.run_edit_doc(t, ops, "resource \"aws_instance\" \"web\" { ami = \"ami-1\" }\nlocals { x = \"a\" }\nresource \"aws_instance\" \"db\" { ami = \"ami-2\" }\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("locals"), tape.Name("x")}, edit.val_string("much_longer_replacement_string"))
		testing.expect_value(tt, serr, nil)
	}, {}, alloc); ok {
		defer tape.destroy_document(&ndoc)
		defer edit.destroy_commit_result(&res)
		ami_n, p := hcl_at(&ndoc, tape.Name("resource"), tape.Name("aws_instance"), tape.Name("db"), tape.Name("ami"))
		testing.expect_value(t, p, tape.Presence.Found)
		buf: [64]u8
		s, tok := tape.node_text(&ndoc, ami_n, buf[:])
		testing.expect(t, tok && s == "ami-2")
	}

	// 2. P0-2: Partial (`scan`) containers are refused with `Refused{.Partial}` by `hcl.write`.
	{
		src := transmute([]u8)string("a = 1\nb = 2\nports = [80, 443, 8080]\n")
		dm, derr := tape.demand_of([][]tape.Step{{tape.Name("a")}, {tape.Name("ports"), tape.Index(2)}}, allocator = alloc)
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dm)

		pdoc, serr := hcl.scan(src, &dm, .Hcl, {}, {}, alloc)
		testing.expect_value(t, serr, nil)
		defer tape.destroy_document(&pdoc)

		_, _, werr := hcl.write(&pdoc, .Hcl, {}, alloc)
		ref, rok := werr.(write.Refused)
		testing.expectf(t, rok && ref.why == .Partial, "expected Refused.Partial on partial doc, got %v", werr)
	}

	// 3. P0-3: Interleaved labeled blocks report full span in `close_end`.
	{
		src := transmute([]u8)string("resource \"aws_instance\" \"a\" { x = 1 }\nresource \"aws_s3_bucket\" \"b\" { y = 2 }\nresource \"aws_instance\" \"c\" { z = 3 }\n")
		doc, berr := hcl.build(src, .Hcl, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		res_at, res_pres := tape.member({doc = &doc}, tape.ROOT, "resource")
		testing.expect_value(t, res_pres, tape.Presence.Found)
		end, ok := hcl.as(.Hcl).close_end(&doc, res_at)
		testing.expect(t, ok)
		testing.expect_value(t, end, u64(len(src) - 1))
	}

	// 4. P0-4: `edit.val_raw` parity between surgical splice and `--reflow`; rejects trailing newline/comments.
	set_a_raw :: proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, p: rawptr) {
		_, serr := edit.set_path(ov, {tape.Name("a")}, edit.Edit_Value{kind = .Raw, text = (^string)(p)^})
		testing.expect_value(tt, serr, nil)
	}
	for raw in ([?]string{"42", "true", `"hi"`, "[1, 2]", "{ k = 1 }"}) {
		gr := raw
		for reflow in ([2]bool{false, true}) {
			if res, ok := testkit.run_edit(t, ops, "a = 0\n", &gr, set_a_raw, {reflow = reflow}, alloc); ok {
				edit.destroy_commit_result(&res)
			}
		}
	}
	for raw in ([?]string{"1\n", "1 /* comment */", "1 # comment"}) {
		br := raw
		testkit.expect_edit_refusal(t, ops, "a = 0\n", &br, set_a_raw, .Format_Impossible, .Unspellable_Value, {}, alloc)
	}

	// 5. P1-1 & P1-5: BOM preserved on line-1 block/attr delete; delete-at-EOF + append adds no blank line.
	testkit.expect_edit(t, ops, "\xEF\xBB\xBFlocals {\n  a = 1\n}\nb = 2\n", "\xEF\xBB\xBFb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("locals")}), nil)
	}, {}, alloc)
	testkit.expect_edit(t, ops, "a = 1\nb = 2", "a = 1\nc = 3\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("b")}), nil)
		_, serr := edit.set_path(ov, {tape.Name("c")}, edit.val_int(3))
		testing.expect_value(tt, serr, nil)
	}, {}, alloc)

	// 6. P1-2: `reflow` honors `opts.indent`/`opts.tab` and enforces `opts.budget`.
	{
		src := transmute([]u8)string("locals {\n  a = 1\n}\n")
		doc, err := hcl.build(src, .Hcl, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("locals"), tape.Name("b")}, edit.val_int(2))
		testing.expect_value(t, serr, nil)
		res, cerr := hcl.commit(&ov, .Hcl, {reflow = true, indent = 4}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "locals {\n    a = 1\n    b = 2\n}\n")

		_, berr := hcl.commit(&ov, .Hcl, {reflow = true, budget = {nodes = 4}}, alloc)
		exc, eok := berr.(tape.Exceeded)
		testing.expectf(t, eok && exc.kind == .Nodes, "expected Exceeded.Nodes, got %v", berr)
	}

	// 7. P1-6: Reject `<<<` operator; accept unparenthesized expression object keys.
	testing.expect(t, hcl.validate(transmute([]u8)string("a = 1 <<<EOF\nhi\nEOF\n"), .Hcl, {}, alloc) != nil)
	testing.expect_value(t, hcl.validate(transmute([]u8)string("m = {\n  var.k = 1\n  lower(\"A\") = 2\n  -1 = \"neg\"\n}\n"), .Hcl, {}, alloc), nil)

	// 8. BOM + root `.Comment` inserts AFTER `\xEF\xBB\xBF`, and inline comment on `x = [1, 2]` uses `/* ... */` (or refuses on `*/`).
	testkit.expect_edit(t, ops, "\xEF\xBB\xBFa = 1\n", "\xEF\xBB\xBF# header\na = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, herr := edit.handle_for_base(ov, tape.ROOT)
		testing.expect_value(tt, herr, nil)
		testing.expect_value(tt, edit.set_fact(ov, rh, .Comment, {"header"}), nil)
	}, {}, alloc)

	set_e0_inline :: proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, p: rawptr) {
		e0, e0p := hcl_at(doc, tape.Name("x"), tape.Index(0))
		testing.expect_value(tt, e0p, tape.Presence.Found)
		h0, h0err := edit.handle_for_base(ov, e0)
		testing.expect_value(tt, h0err, nil)
		testing.expect_value(tt, edit.set_fact(ov, h0, .Comment_Inline, {(^string)(p)^}), nil)
	}
	ok_note, bad_note := "note", "bad */ text"
	if res, ok := testkit.run_edit(t, ops, "x = [1, 2]\n", &ok_note, set_e0_inline, {}, alloc); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "x = [1 /* note */, 2]\n")
		testing.expect_value(t, hcl.validate(res.bytes, .Hcl, {}, alloc), nil)
	}
	testkit.expect_edit_refusal(t, ops, "x = [1, 2]\n", &bad_note, set_e0_inline, .Format_Impossible, .Fact_No_Place, {}, alloc)
}

@(test)
hcledit_delete_leading_and_floating_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	ops := hcl_ops()

	// 1. Deleting an attribute removes its contiguous leading comment(s) without orphaning them onto the next sibling.
	testkit.expect_edit(t, ops, "# about a\na = 1\nb = 2\n", "b = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
	}, {}, alloc)
	testkit.expect_edit(t, ops, "// c1\n# c2\na = 1\nb = 2\n", "b = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
	}, {}, alloc)

	// 2. Blank-line-fenced floating comments survive attribute delete and block delete.
	testkit.expect_edit(t, ops, "# floating\n\na = 1\nb = 2\n", "# floating\n\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
	}, {}, alloc)
	testkit.expect_edit(t, ops, "# floating\n\n# about a\na = 1\nb = 2\n", "# floating\n\nb = 2\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(tt, edit.del_path(ov, {tape.Name("a")}), nil)
	}, {}, alloc)
	testkit.expect_edit(
		t, ops,
		"# floating\n\nresource \"r\" \"x\" {\n  k = 1\n}\nresource \"r\" \"y\" {\n  k = 2\n}\n",
		"# floating\n\nresource \"r\" \"y\" {\n  k = 2\n}\n",
		proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			testing.expect_value(tt, edit.del_path(ov, {tape.Name("resource"), tape.Name("r"), tape.Name("x")}), nil)
		},
		{}, alloc,
	)
	testkit.expect_edit(
		t, ops,
		"# floating\n\n# about x\nresource \"r\" \"x\" {\n  k = 1\n}\n",
		"# floating\n\n",
		proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			testing.expect_value(tt, edit.del_path(ov, {tape.Name("resource")}), nil)
		},
		{}, alloc,
	)
}

@(test)
hcl_computed_keys_and_literal_container_surgical_edits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	ops := hcl_ops()

	// 1. Computed object keys stay unquoted across fast write, general write, and reflow edit,
	//    while quoted `"(var.region)"` stays distinct from computed `(var.region)`.
	{
		src := "m = {\n  (var.region) = \"us-east-1\"\n  \"(var.region)\" = \"lit\"\n  local.k = 1\n  fn() = 2\n  -a = 3\n  !a = 4\n}\n"
		doc, err := hcl.build(transmute([]u8)src, .Hcl, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		fast_out, _, fwerr := hcl.write(&doc, .Hcl, {}, alloc)
		testing.expect_value(t, fwerr, nil)
		defer delete(fast_out, alloc)
		testing.expect_value(t, string(fast_out), src)

		gen_out, _, gwerr := hcl.write(&doc, .Hcl, {sort_keys = true}, alloc)
		testing.expect_value(t, gwerr, nil)
		defer delete(gen_out, alloc)
		gen_s := string(gen_out)
		testing.expect(t, strings.contains(gen_s, "  (var.region) = \"us-east-1\"\n"), gen_s)
		testing.expect(t, strings.contains(gen_s, "  \"(var.region)\" = \"lit\"\n"), gen_s)
		testing.expect(t, strings.contains(gen_s, "  local.k = 1\n"), gen_s)
		testing.expect(t, strings.contains(gen_s, "  fn() = 2\n"), gen_s)
		testing.expect(t, strings.contains(gen_s, "  -a = 3\n"), gen_s)
		testing.expect(t, strings.contains(gen_s, "  !a = 4\n"), gen_s)

		// Reflow edit preserves computed key `(var.region)` unquoted.
		src_expr := "m = {\n  (var.region) = \"us-east-1\"\n  local.k = 1\n  fn() = 2\n  -a = 3\n  !a = 4\n}\n"
		if ndoc, res, ok := testkit.run_edit_doc(t, ops, src_expr, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("m"), tape.Name("env")}, edit.val_string("prod"))
			testing.expect_value(tt, serr, nil)
		}, {reflow = true}, alloc); ok {
			defer tape.destroy_document(&ndoc)
			defer edit.destroy_commit_result(&res)
			rs := string(res.bytes)
			testing.expect(t, strings.contains(rs, "  (var.region) = \"us-east-1\"\n"), rs)
			testing.expect(t, strings.contains(rs, "  local.k = 1\n"), rs)
			testing.expect(t, strings.contains(rs, "  fn() = 2\n"), rs)
			testing.expect(t, strings.contains(rs, "  -a = 3\n"), rs)
			testing.expect(t, strings.contains(rs, "  !a = 4\n"), rs)
			testing.expect(t, strings.contains(rs, "  env = \"prod\"\n"), rs)
		}
	}

	// 2. Surgical add and value edit inside multiline `tags = { ... }` preserves blank lines, `=` alignment, and computed keys.
	{
		src := "" +
			"tags = {\n" +
			"  Name        = \"web\"\n" +
			"  Env         = \"prod\"\n" +
			"\n" +
			"  (var.extra) = \"dyn\"\n" +
			"}\n"
		want := "" +
			"tags = {\n" +
			"  Name        = \"web\"\n" +
			"  Env         = \"staging\"\n" +
			"\n" +
			"  (var.extra) = \"dyn\"\n" +
			"  Team = \"infra\"\n" +
			"}\n"
		testkit.expect_edit(t, ops, src, want, proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			_, e1 := edit.set_path(ov, {tape.Name("tags"), tape.Name("Env")}, edit.val_string("staging"))
			testing.expect_value(tt, e1, nil)
			_, e2 := edit.set_path(ov, {tape.Name("tags"), tape.Name("Team")}, edit.val_string("infra"))
			testing.expect_value(tt, e2, nil)
		}, {}, alloc)
	}

	// 3. Surgical edits inside single-line and multiline literal arrays & objects (comma preservation + reordering).
	testkit.expect_edit(t, ops, "ports = [\n  80,\n  443\n]\n", "ports = [\n  80,\n  443,\n  8080\n]\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		pn, _ := hcl_at(doc, tape.Name("ports"))
		ph, herr := edit.handle_for_base(ov, pn)
		testing.expect_value(tt, herr, nil)
		_, e1 := edit.insert_element(ov, ph, -1, edit.val_int(8080))
		testing.expect_value(tt, e1, nil)
	}, {}, alloc)
	testkit.expect_edit(t, ops, "ports = [\n  80,\n  443,\n]\n", "ports = [\n  80,\n  443,\n  8080,\n]\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		pn, _ := hcl_at(doc, tape.Name("ports"))
		ph, herr := edit.handle_for_base(ov, pn)
		testing.expect_value(tt, herr, nil)
		_, e1 := edit.insert_element(ov, ph, -1, edit.val_int(8080))
		testing.expect_value(tt, e1, nil)
	}, {}, alloc)
	testkit.expect_edit(t, ops, "ports = [80, 443]\n", "ports = [443, 80]\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		pn, _ := hcl_at(doc, tape.Name("ports"))
		ph, herr := edit.handle_for_base(ov, pn)
		testing.expect_value(tt, herr, nil)
		testing.expect_value(tt, edit.reorder(ov, ph, {1, 0}), nil)
	}, {}, alloc)
	testkit.expect_edit(t, ops, "tags = { a = 1, b = 2 }\n", "tags = { b = 2, a = 1 }\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		tn, _ := hcl_at(doc, tape.Name("tags"))
		th, herr := edit.handle_for_base(ov, tn)
		testing.expect_value(tt, herr, nil)
		testing.expect_value(tt, edit.reorder(ov, th, {1, 0}), nil)
	}, {}, alloc)

	// 4. Replacing root requires `--reflow` (`.Layout_Reflow_Needed` when `!opts.reflow`).
	testkit.expect_edit_refusal(t, ops, "a = 1\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, serr := edit.set_path(ov, nil, edit.val_object())
		testing.expect_value(tt, serr, nil)
	}, .Layout_Conflict, .Layout_Reflow_Needed, {}, alloc)

	// 5. Coexisting computed `(var.region)` and quoted `"(var.region)"` succeed in non-reflow surgical edit,
	//    and `hcl.write` with `opts.ascii` refuses non-ASCII computed expression keys with `.No_Spelling`.
	{
		co_src := "tags = {\n  (var.region) = \"us-east-1\"\n  \"(var.region)\" = \"lit\"\n  env = \"dev\"\n}\n"
		co_want := "tags = {\n  (var.region) = \"us-east-1\"\n  \"(var.region)\" = \"lit\"\n  env = \"prod\"\n}\n"
		testkit.expect_edit(t, ops, co_src, co_want, proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("tags"), tape.Name("env")}, edit.val_string("prod"))
			testing.expect_value(tt, serr, nil)
		}, {}, alloc)

		// R1-C4: new `.Comment` inside a single-line container falls back to reflow (own line above member).
		testkit.expect_edit(t, ops, "locals { a = 1 }\n", "locals {\n  # note\n  a = 1\n}\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			an, _ := hcl_at(doc, tape.Name("locals"), tape.Name("a"))
			ah, _ := edit.handle_for_base(ov, an)
			testing.expect_value(tt, edit.set_fact(ov, ah, .Comment, {"note"}), nil)
		}, {reflow = true}, alloc)
		// R1-C8: CRLF preserved when indenting multi-line inserted container.
		if res, ok := testkit.run_edit(t, ops, "locals {\r\n  a = 1\r\n}\r\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			bh, _ := edit.set_path(ov, {tape.Name("locals"), tape.Name("b")}, edit.val_object())
			_, _ = edit.insert_member(ov, bh, -1, "k", edit.val_int(2))
		}, {}, alloc); ok {
			defer edit.destroy_commit_result(&res)
			s := string(res.bytes)
			testing.expect(t, strings.contains(s, "\r\n") && !strings.contains(s, "\r\r\n"), s)
		}
		// R1-C9: positional heredoc insert into multiline array falls back to reflow instead of emitting `EOT,`.
		testkit.expect_edit_refusal(t, ops, "arr = [\n  \"b\"\n]\n", proc(_: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			an, _ := hcl_at(doc, tape.Name("arr"))
			ah, _ := edit.handle_for_base(ov, an)
			_, _ = edit.insert_element(ov, ah, 0, edit.Edit_Value{kind = .Raw, text = "<<-EOT\n    hi\n  EOT"})
		}, .Layout_Conflict, .Layout_Reflow_Needed, {}, alloc)
		if ndoc, res, ok := testkit.run_edit_doc(t, ops, "arr = [\n  \"b\"\n]\n", proc(_: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			an, _ := hcl_at(doc, tape.Name("arr"))
			ah, _ := edit.handle_for_base(ov, an)
			_, _ = edit.insert_element(ov, ah, 0, edit.Edit_Value{kind = .Raw, text = "<<-EOT\n    hi\n  EOT"})
		}, {reflow = true}, alloc); ok {
			defer tape.destroy_document(&ndoc)
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, hcl.validate(res.bytes), nil)
			testing.expect(t, !strings.contains(string(res.bytes), "EOT,"), string(res.bytes))
		}
		// R1-C10: heredoc replacement + `.Comment_Inline` falls back to reflow instead of emitting `EOF # note`.
		if ndoc, res, ok := testkit.run_edit_doc(t, ops, "a = \"old\"\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			ah, _ := edit.set_path(ov, {tape.Name("a")}, edit.Edit_Value{kind = .Raw, text = "<<EOT\nhi\nEOT"})
			testing.expect_value(tt, edit.set_fact(ov, ah, .Comment_Inline, {"note"}), nil)
		}, {reflow = true}, alloc); ok {
			defer tape.destroy_document(&ndoc)
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, hcl.validate(res.bytes), nil)
			testing.expect(t, !strings.contains(string(res.bytes), "EOT #"), string(res.bytes))
		}
		// R1-C11: `"<<"` inside string literal does not block indented insertion.
		testkit.expect_edit(t, ops, "locals {\n  a = 1\n}\n", "locals {\n  a = 1\n  b = \"a<<b\"\n}\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("locals"), tape.Name("b")}, edit.val_string("a<<b"))
		}, {}, alloc)
		// G269-F05 / R1-C13: `--indent 4` honored on inserted container; `.Style = .Block` keeps 4-space step inside 4-space block.
		testkit.expect_edit(t, ops, "locals {\n    a = 1\n}\n", "locals {\n    a = 1\n    sub {\n        k = 2\n    }\n}\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			sh, _ := edit.set_path(ov, {tape.Name("locals"), tape.Name("sub")}, edit.val_object())
			testing.expect_value(tt, edit.set_style(ov, sh, .Block), nil)
			_, _ = edit.insert_member(ov, sh, -1, "k", edit.val_int(2))
		}, {}, alloc)
		testkit.expect_edit(t, ops, "a = 1\n", "a = 1\nm = {\n    k = 2\n}\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			mh, _ := edit.set_path(ov, {tape.Name("m")}, edit.val_object())
			_, _ = edit.insert_member(ov, mh, -1, "k", edit.val_int(2))
		}, {indent = 4}, alloc)
		// R1-C1: invalid `edit.reorder` permutation returns an error instead of silently dropping items.
		testkit.expect_edit_refusal(t, ops, "a = [1, 2]\n", proc(tt: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			an, _ := hcl_at(doc, tape.Name("a"))
			ah, _ := edit.handle_for_base(ov, an)
			testing.expect_value(tt, edit.reorder(ov, ah, {0, 0}), nil)
		}, .Format_Impossible, .Bad_Order, {}, alloc)
		// R1-C6: `append_formatted_block` preserves computed `(var.k)` key unquoted.
		testkit.expect_edit(t, ops, "m = {\n  (var.region) = \"us-east-1\"\n  \"(var.region)\" = \"lit\"\n  env = \"dev\"\n}\n", "m = {\n  (var.region) = \"us-east-1\"\n  \"(var.region)\" = \"lit\"\n  env = \"prod\"\n}\n", proc(tt: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("m"), tape.Name("env")}, edit.val_string("prod"))
		}, {}, alloc)
		non_ascii_src := "m = {\n  (var.caf\xc3\xa9) = 1\n}\n"
		ndoc, nerr := hcl.build(transmute([]u8)non_ascii_src, .Hcl, {}, alloc)
		testing.expect_value(t, nerr, nil)
		defer tape.destroy_document(&ndoc)
		aout, _, aerr := hcl.write(&ndoc, .Hcl, {ascii = true}, alloc)
		defer delete(aout, alloc)
		ref, is_ref := aerr.(write.Refused)
		testing.expect(t, is_ref && ref.why == .No_Spelling, "expected .No_Spelling under opts.ascii for non-ASCII computed key")

		// Non-ASCII identifier key in a literal object quotes & `\uXXXX`-escapes under `opts.ascii = true`.
		id_src := "m = {\n  caf\xc3\xa9 = 1\n}\n"
		idoc, ierr := hcl.build(transmute([]u8)id_src, .Hcl, {}, alloc)
		testing.expect_value(t, ierr, nil)
		defer tape.destroy_document(&idoc)
		iout, _, iwerr := hcl.write(&idoc, .Hcl, {ascii = true}, alloc)
		testing.expect_value(t, iwerr, nil)
		defer delete(iout, alloc)
		testing.expect(t, strings.contains(string(iout), `"caf\u00e9" = 1`), string(iout))
	}
}

@(test)
hcl_control_byte_comment_to_jsonc :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	alloc := context.allocator

	for src in ([?]string{
		"#z(#\x00\x00\x00\x01\x00\x00\x00\x00",
		"# lead\x00ctrl\na = 1 # inline\x01ctrl\n# foot\x02ctrl\n",
	}) {
		doc, berr := hcl.build(transmute([]u8)src, .Hcl, {}, alloc)
		testing.expectf(t, berr == nil, "hcl build %q: %v", src, berr)
		defer tape.destroy(&doc)

		for spec in ([?]json.Spec{.Jsonc, .Json5}) {
			for indent in ([?]u8{0, 2}) {
				out, dropped, werr := json.write(&doc, spec, {indent = indent}, alloc)
				testing.expectf(t, werr == nil, "hcl->%v indent=%d: %v", spec, indent, werr)
				defer delete(out, alloc)
				testing.expectf(t, json.validate(out, spec, {}, alloc) == nil, "hcl->%v invalid output %q", spec, string(out))
				testing.expect(t, dropped & tape.COMMENTS != {}, "expected unspellable control-byte comment in dropped")
			}
		}
	}
}

@(test)
hcl_leading_zero_numbers_to_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	alloc := context.allocator

	src := "a = 08\nb = -007\nc = 00.5\nd = 00\n"
	doc, berr := hcl.build(transmute([]u8)src, .Hcl, {}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	for spec in ([?]json.Spec{.Json, .Jsonc, .Json5}) {
		out, _, werr := json.write(&doc, spec, {}, alloc)
		testing.expectf(t, werr == nil, "hcl->%v: %v", spec, werr)
		defer delete(out, alloc)
		testing.expectf(t, json.validate(out, spec, {}, alloc) == nil, "hcl->%v invalid output %q", spec, string(out))
		testing.expect_value(t, string(out), `{"a":8,"b":-7,"c":0.5,"d":0}`)
	}
}
