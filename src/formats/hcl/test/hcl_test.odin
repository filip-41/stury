package hcl_tests

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/hcl"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

// Helper: reads decoded text of a node into a freshly allocated string (freed by caller or temp_allocator).
@(private = "file")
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

@(test)
hcl_empty_bom_and_basic_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Empty, whitespace-only, comment-only, and UTF-8 BOM inputs all build an empty `.Object`.
	for input in ([?]string{"", "   \n\t\r\n", "# only comment\n// line2\n/* block */\n", "\xEF\xBB\xBF\n"}) {
		src := transmute([]u8)input
		testing.expect_value(t, hcl.validate(src), nil)
		doc, err := hcl.build(src)
		defer hcl.destroy(&doc)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, doc.nodes[hcl.ROOT].kind, hcl.Kind.Object)
		n, _, lerr := hcl.length(hcl.Reader{&doc, nil}, hcl.ROOT, context.allocator)
		testing.expect_value(t, lerr, nil)
		testing.expect_value(t, n, 0)
	}

	// BOM + basic attributes (strings, ints, floats, scientific, negative, bools, null).
	src := transmute([]u8)string("\xEF\xBB\xBFname = \"stury\"\ncount = 42\nneg = -17\npi = -3.14159\nsci = 1.5e-3\nok = true\nno = false\nnil_val = null\nmy-key = \"hyphen\"\n")
	doc, err := hcl.build(src)
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := hcl.Reader{&doc, nil}

	n_name, p1 := hcl.member(r, hcl.ROOT, "name")
	s_name, ok1 := read_text(&doc, n_name)
	testing.expect(t, p1 == .Found && ok1 && s_name == "stury")

	n_cnt, _ := hcl.member(r, hcl.ROOT, "count")
	num_cnt, nok := hcl.node_number(&doc, n_cnt)
	testing.expect(t, nok && num_cnt == hcl.Number{42, .Int})

	n_neg, _ := hcl.member(r, hcl.ROOT, "neg")
	num_neg, nok2 := hcl.node_number(&doc, n_neg)
	testing.expect(t, nok2 && num_neg.kind == .Int && i64(num_neg.bits) == -17)

	n_pi, _ := hcl.member(r, hcl.ROOT, "pi")
	num_pi, nok3 := hcl.node_number(&doc, n_pi)
	testing.expect(t, nok3 && num_pi.kind == .Float)

	n_sci, _ := hcl.member(r, hcl.ROOT, "sci")
	testing.expect_value(t, doc.nodes[n_sci].kind, hcl.Kind.Number)

	n_ok, _ := hcl.member(r, hcl.ROOT, "ok")
	testing.expect_value(t, doc.nodes[n_ok].kind, hcl.Kind.True)
	n_no, _ := hcl.member(r, hcl.ROOT, "no")
	testing.expect_value(t, doc.nodes[n_no].kind, hcl.Kind.False)
	n_nil, _ := hcl.member(r, hcl.ROOT, "nil_val")
	testing.expect_value(t, doc.nodes[n_nil].kind, hcl.Kind.Null)

	n_hy, p_hy := hcl.member(r, hcl.ROOT, "my-key")
	s_hy, _ := read_text(&doc, n_hy)
	testing.expect(t, p_hy == .Found && s_hy == "hyphen")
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
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := hcl.Reader{&doc, nil}

	// 0-label single block -> Object
	loc, pl := hcl.member(r, hcl.ROOT, "locals")
	testing.expect(t, pl == .Found && doc.nodes[loc].kind == .Object)
	env_n, _ := hcl.member(r, loc, "env")
	env_s, _ := read_text(&doc, env_n)
	testing.expect_value(t, env_s, "prod")

	// 0-label repeated block -> Array of Objects
	ing, pi := hcl.member(r, hcl.ROOT, "ingress")
	testing.expect(t, pi == .Found && doc.nodes[ing].kind == .Array)
	ing_len, _, _ := hcl.length(r, ing, context.allocator)
	testing.expect_value(t, ing_len, 2)
	ing0, _ := hcl.element(r, ing, 0)
	ing1, _ := hcl.element(r, ing, 1)
	p0_n, _ := hcl.member(r, ing0, "from_port")
	p1_n, _ := hcl.member(r, ing1, "from_port")
	p0_v, _ := hcl.node_number(&doc, p0_n)
	p1_v, _ := hcl.node_number(&doc, p1_n)
	testing.expect_value(t, p0_v, hcl.Number{80, .Int})
	testing.expect_value(t, p1_v, hcl.Number{443, .Int})

	// 1-label merged sibling blocks
	vars, _ := hcl.member(r, hcl.ROOT, "variable")
	v_reg, _ := hcl.member(r, vars, "region")
	v_tier, _ := hcl.member(r, vars, "tier")
	reg_d, _ := hcl.member(r, v_reg, "default")
	tier_d, _ := hcl.member(r, v_tier, "default")
	reg_s, _ := read_text(&doc, reg_d)
	tier_s, _ := read_text(&doc, tier_d)
	testing.expect_value(t, reg_s, "us-east-1")
	testing.expect_value(t, tier_s, "web")

	// 2-label merged sibling blocks
	res, _ := hcl.member(r, hcl.ROOT, "resource")
	aws, _ := hcl.member(r, res, "aws_instance")
	web, _ := hcl.member(r, aws, "web")
	db, _ := hcl.member(r, aws, "db")
	web_ami, _ := hcl.member(r, web, "ami")
	db_ami, _ := hcl.member(r, db, "ami")
	web_s, _ := read_text(&doc, web_ami)
	db_s, _ := read_text(&doc, db_ami)
	testing.expect_value(t, web_s, "ami-111")
	testing.expect_value(t, db_s, "ami-222")

	// Repeated identical labeled block -> promoted to Array
	prov, _ := hcl.member(r, hcl.ROOT, "provisioner")
	lexec, _ := hcl.member(r, prov, "local-exec")
	testing.expect_value(t, doc.nodes[lexec].kind, hcl.Kind.Array)
	le0, _ := hcl.element(r, lexec, 0)
	le1, _ := hcl.element(r, lexec, 1)
	c0, _ := hcl.member(r, le0, "command")
	c1, _ := hcl.member(r, le1, "command")
	c0_s, _ := read_text(&doc, c0)
	c1_s, _ := read_text(&doc, c1)
	testing.expect_value(t, c0_s, "echo first")
	testing.expect_value(t, c1_s, "echo second")

	// Bare identifier label & single-line block
	blk, _ := hcl.member(r, hcl.ROOT, "block")
	bare, _ := hcl.member(r, blk, "bare_lbl")
	an, _ := hcl.member(r, bare, "a")
	av, _ := hcl.node_number(&doc, an)
	testing.expect_value(t, av, hcl.Number{1, .Int})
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
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	testing.expect(t, .Comment in doc.present)
	testing.expect(t, .Comment_Inline in doc.present)
	testing.expect(t, .Comment_Foot in doc.present)

	r := hcl.Reader{&doc, nil}
	na, _ := hcl.member(r, hcl.ROOT, "a")
	fa := hcl.facts_of(&doc, na)
	testing.expect_value(t, len(fa), 4) // 3 leading comments + 1 inline
	testing.expect_value(t, string(tape.fact_body(&doc, fa[0])), " hash lead")
	testing.expect_value(t, string(tape.fact_body(&doc, fa[1])), " slash lead")
	testing.expect_value(t, string(tape.fact_body(&doc, fa[2])), " block lead ")
	testing.expect_value(t, fa[3].kind, hcl.Fact_Kind.Comment_Inline)
	testing.expect_value(t, string(tape.fact_body(&doc, fa[3])), " inline hash")

	nb, _ := hcl.member(r, hcl.ROOT, "b")
	fb := hcl.facts_of(&doc, nb)
	testing.expect_value(t, len(fb), 1)
	testing.expect_value(t, string(tape.fact_body(&doc, fb[0])), " inline slash")

	nc, _ := hcl.member(r, hcl.ROOT, "c")
	fc := hcl.facts_of(&doc, nc)
	testing.expect_value(t, len(fc), 1)
	testing.expect_value(t, string(tape.fact_body(&doc, fc[0])), " inline block ")

	froot := hcl.facts_of(&doc, hcl.ROOT)
	testing.expect_value(t, len(froot), 1)
	testing.expect_value(t, froot[0].kind, hcl.Fact_Kind.Comment_Foot)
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
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := hcl.Reader{&doc, nil}

	n_plain, _ := hcl.member(r, hcl.ROOT, "plain")
	// Plain ASCII string requires no decode flag.
	testing.expect(t, (doc.nodes[n_plain].spelling & tape.SPELLING_DECODE) == 0)
	s_plain, _ := read_text(&doc, n_plain)
	testing.expect_value(t, s_plain, "hello world")

	n_esc, _ := hcl.member(r, hcl.ROOT, "esc")
	s_esc, ok_esc := read_text(&doc, n_esc)
	testing.expect(t, ok_esc && s_esc == "a\nb\tc\"d\\e\rf")

	n_uni, _ := hcl.member(r, hcl.ROOT, "uni")
	s_uni, ok_uni := read_text(&doc, n_uni)
	testing.expect(t, ok_uni && s_uni == "Aé😀")

	n_surr, _ := hcl.member(r, hcl.ROOT, "surr")
	s_surr, ok_surr := read_text(&doc, n_surr)
	testing.expect(t, ok_surr && s_surr == "😀")

	n_tpl, _ := hcl.member(r, hcl.ROOT, "tpl")
	testing.expect(t, (doc.nodes[n_tpl].spelling & tape.SPELLING_DECODE) == 0)
	s_tpl, _ := read_text(&doc, n_tpl)
	testing.expect_value(t, s_tpl, "hi ${var.name}!")

	n_te, _ := hcl.member(r, hcl.ROOT, "tpl_esc")
	s_te, ok_te := read_text(&doc, n_te)
	testing.expect(t, ok_te && s_te == `lit ${not_tpl} and %{not_dir} real ${merge({a = "x"}, var.b)}`)

	n_td, _ := hcl.member(r, hcl.ROOT, "tpl_dir")
	s_td, ok_td := read_text(&doc, n_td)
	testing.expect(t, ok_td && s_td == "%{if var.ok}yes%{else}no%{endif}")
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
	}, context.temp_allocator)
	src := transmute([]u8)src_str
	doc, err := hcl.build(src)
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := hcl.Reader{&doc, nil}

	n_raw, _ := hcl.member(r, hcl.ROOT, "raw")
	s_raw, ok1 := read_text(&doc, n_raw)
	testing.expect(t, ok1 && s_raw == "  line1\n  line2\n")

	n_emp, _ := hcl.member(r, hcl.ROOT, "empty")
	s_emp, ok2 := read_text(&doc, n_emp)
	testing.expect(t, ok2 && s_emp == "")

	n_ind, _ := hcl.member(r, hcl.ROOT, "ind")
	s_ind, ok3 := read_text(&doc, n_ind)
	testing.expect(t, ok3 && s_ind == "alpha\n  beta\n\ngamma\n")

	n_crlf, _ := hcl.member(r, hcl.ROOT, "crlf")
	s_crlf, ok4 := read_text(&doc, n_crlf)
	testing.expect(t, ok4 && s_crlf == "one\n\n  two\n")

	n_bcr, _ := hcl.member(r, hcl.ROOT, "bare_cr")
	s_bcr, ok5 := read_text(&doc, n_bcr)
	testing.expect(t, ok5 && s_bcr == "a\rb\n")

	n_tpl, _ := hcl.member(r, hcl.ROOT, "tpl")
	s_tpl, ok6 := read_text(&doc, n_tpl)
	testing.expect(t, ok6 && s_tpl == "${escaped} ${var.x} %{dir}\n")

	// Strict closing marker: trailing space after closing marker does NOT close the heredoc.
	bad_hd := transmute([]u8)string("x = <<EOF\nhello\nEOF \n")
	ferr := hcl.validate(bad_hd)
	f, is_f := ferr.(hcl.Fault)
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
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := hcl.Reader{&doc, nil}

	arr, _ := hcl.member(r, hcl.ROOT, "arr")
	testing.expect_value(t, doc.nodes[arr].kind, hcl.Kind.Array)
	alen, _, _ := hcl.length(r, arr, context.allocator)
	testing.expect_value(t, alen, 3)

	obj, _ := hcl.member(r, hcl.ROOT, "obj")
	testing.expect_value(t, doc.nodes[obj].kind, hcl.Kind.Object)
	n200, p200 := hcl.member(r, obj, "200")
	s200, _ := read_text(&doc, n200)
	testing.expect(t, p200 == .Found && s200 == "ok")

	nab, pab := hcl.member(r, obj, "a.b")
	sab, _ := read_text(&doc, nab)
	testing.expect(t, pab == .Found && sab == "colon")

	nfor, pfor := hcl.member(r, obj, "for")
	vfor, _ := hcl.node_number(&doc, nfor)
	testing.expect(t, pfor == .Found && vfor == hcl.Number{1, .Int})

	ndyn, pdyn := hcl.member(r, obj, "(var.dyn_key)")
	sdyn, _ := read_text(&doc, ndyn)
	testing.expect(t, pdyn == .Found && sdyn == "dynamic")

	iobj, _ := hcl.member(r, hcl.ROOT, "inline_obj")
	ilen, _, _ := hcl.length(r, iobj, context.allocator)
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
ternary   = var.enabled ?
  "yes" : # true branch
  "no"
ternary2  = var.enabled
  ? "on"
  : "off"
for_list  = [for s in var.list : upper(s) if s != ""]
for_map   = {for k, v in var.map : k => v... if v != null}
`)
	doc, err := hcl.build(src)
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := hcl.Reader{&doc, nil}

	for name in ([?]string{"ref", "attr", "splat", "legacy", "idx_expr", "call", "scoped", "expand", "arith", "cmp", "ternary", "ternary2", "for_list", "for_map"}) {
		nd, p := hcl.member(r, hcl.ROOT, name)
		testing.expectf(t, p == .Found && doc.nodes[nd].kind == .Plain, "expected .Plain for %s, got %v", name, doc.nodes[nd].kind)
	}
	n_ref, _ := hcl.member(r, hcl.ROOT, "ref")
	s_ref, _ := read_text(&doc, n_ref)
	testing.expect_value(t, s_ref, "var.region")

	n_arith, _ := hcl.member(r, hcl.ROOT, "arith")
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
	// `find`
	path := []hcl.Step{hcl.Name("resource"), hcl.Name("aws_instance"), hcl.Name("web"), hcl.Name("ami")}
	ans, ferr := hcl.find(src, path)
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, ans.outcome, hcl.Presence.Found)
	ami_s, ok := hcl.node_text(hcl.as(.Hcl), src, hcl.answer_node(ans), nil)
	testing.expect(t, ok && ami_s == "ami-999")

	// `scan`
	d, derr := hcl.demand_of({
		{hcl.Name("ports"), hcl.Index(-1)},
		{hcl.Name("resource"), hcl.Name("aws_instance"), hcl.Name("web"), hcl.Name("count")},
	})
	defer hcl.destroy(&d)
	testing.expect_value(t, derr, nil)
	sdoc, serr := hcl.scan(src, &d)
	defer hcl.destroy(&sdoc)
	testing.expect_value(t, serr, nil)

	a0, p0, h0 := hcl.answer({&sdoc, nil}, 0, 0)
	v0, _ := hcl.node_number(&sdoc, a0)
	testing.expect(t, h0 && p0 == .Found && v0 == hcl.Number{8080, .Int})

	a1, p1, h1 := hcl.answer({&sdoc, nil}, 1, 0)
	v1, _ := hcl.node_number(&sdoc, a1)
	testing.expect(t, h1 && p1 == .Found && v1 == hcl.Number{3, .Int})

	// `records`: `.Concatenated`
	rc := hcl.records_open(src, .Concatenated)
	defer tape.destroy_records(&rc)
	recs: [4]hcl.Record
	bad_n := hcl.records_validate(&rc, recs[:])
	testing.expect_value(t, bad_n, 0)
	testing.expect_value(t, rc.err, nil)
	testing.expect_value(t, rc.index, u64(1))

	// `records`: `.Members`
	rm := hcl.records_open(src, .Members)
	defer tape.destroy_records(&rm)
	m_recs: [8]hcl.Record
	m_ans: [8]hcl.Span_Answer
	got_m := hcl.records_find(&rm, nil, m_recs[:], m_ans[:])
	testing.expect_value(t, got_m, 3)
	testing.expect_value(t, rm.err, nil)

	// `records`: `.Elements` under path `ports`
	re := hcl.records_open(src, .Elements, .Hcl, {}, {hcl.Name("ports")})
	defer tape.destroy_records(&re)
	e_recs: [8]hcl.Record
	e_docs: [8]hcl.Document
	ed, _ := hcl.demand_of({{}})
	defer hcl.destroy(&ed)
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
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)

	// `write` with `sort_keys` and custom `indent`
	out, dropped, werr := hcl.write(&doc, .Hcl, {indent = 4, sort_keys = true})
	defer delete(out)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, hcl.Facts{})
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
	defer hcl.destroy(&rt)
	testing.expect_value(t, rterr, nil)
	nb, _ := hcl.member(hcl.Reader{&rt, nil}, hcl.ROOT, "b")
	sb, _ := read_text(&rt, nb)
	testing.expect_value(t, sb, "hello ${world}")

	// `write_to` sink parity
	buf: bytes.Buffer
	defer bytes.buffer_destroy(&buf)
	_, serr := hcl.write_to(bytes.buffer_to_stream(&buf), &doc, .Hcl, {indent = 4, sort_keys = true})
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), out_s)

	// Token `Writer` + refusal checks
	w: hcl.Writer
	testing.expect_value(t, hcl.writer_start(&w, .Hcl, {tab = true, ascii = true}), nil)
	testing.expect_value(t, hcl.token(&w, .Object), nil)
	testing.expect_value(t, hcl.token(&w, .Key, "greeting"), nil)
	testing.expect_value(t, hcl.token(&w, .String, "café ${x}"), nil)
	testing.expect_value(t, hcl.token(&w, .Key, "nested"), nil)
	testing.expect_value(t, hcl.token(&w, .Object), nil)
	testing.expect_value(t, hcl.token(&w, .Key, "123"), nil)
	testing.expect_value(t, hcl.token(&w, .Number, "7"), nil)
	testing.expect_value(t, hcl.token(&w, .Close), nil)
	testing.expect_value(t, hcl.token(&w, .Close), nil)
	wt, wte := hcl.writer_end(&w)
	defer delete(wt)
	testing.expect_value(t, wte, nil)
	testing.expect(t, strings.contains(string(wt), `greeting = "caf\u00e9 $${x}"`))
	testing.expect(t, strings.contains(string(wt), "\t\"123\" = 7"))

	// Refuse non-object root
	w_bad_root: hcl.Writer
	testing.expect_value(t, hcl.writer_start(&w_bad_root), nil)
	testing.expect_value(t, hcl.token(&w_bad_root, .Array), nil)
	testing.expect_value(t, hcl.token(&w_bad_root, .Close), nil)
	_, rerr := hcl.writer_end(&w_bad_root)
	ref, is_ref := rerr.(write.Refused)
	testing.expect(t, is_ref && ref.why == .No_Spelling)

	// Refuse invalid top-level identifier key
	w_bad_key: hcl.Writer
	testing.expect_value(t, hcl.writer_start(&w_bad_key), nil)
	testing.expect_value(t, hcl.token(&w_bad_key, .Object), nil)
	testing.expect_value(t, hcl.token(&w_bad_key, .Key, "not valid key"), nil)
	testing.expect_value(t, hcl.token(&w_bad_key, .Number, "1"), nil)
	testing.expect_value(t, hcl.token(&w_bad_key, .Close), nil)
	_, kerr := hcl.writer_end(&w_bad_key)
	kref, is_kref := kerr.(write.Refused)
	testing.expect(t, is_kref && kref.why == .No_Spelling)

	// Refuse duplicate key
	w_dup: hcl.Writer
	testing.expect_value(t, hcl.writer_start(&w_dup), nil)
	testing.expect_value(t, hcl.token(&w_dup, .Object), nil)
	testing.expect_value(t, hcl.token(&w_dup, .Key, "x"), nil)
	testing.expect_value(t, hcl.token(&w_dup, .Number, "1"), nil)
	testing.expect_value(t, hcl.token(&w_dup, .Key, "x"), nil)
	testing.expect_value(t, hcl.token(&w_dup, .Number, "2"), nil)
	testing.expect_value(t, hcl.token(&w_dup, .Close), nil)
	dup_out, derr2 := hcl.writer_end(&w_dup)
	defer delete(dup_out)
	dref, is_dref := derr2.(write.Refused)
	testing.expect(t, is_dref && dref.why == .No_Spelling)
}

@(test)
hcl_lossless_edit_commit_and_commit_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	src_str := `# Production infrastructure
# Keep every single comment and alignment!
region = "us-east-1" # primary region

resource "aws_instance" "web" {
  ami           = "ami-old"   # ubuntu LTS
  instance_type = "t3.micro"
  ports         = [80, 443]
}
`
	src := transmute([]u8)src_str
	doc, err := hcl.build(src, .Hcl, {}, alloc)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err, nil)

	// 1. Clean overlay -> verbatim byte-for-byte pass-through.
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		res, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), src_str)
		testing.expect_value(t, len(res.splices), 0)
	}

	// 2. In-place scalar edit inside labeled block + inside tuple -> minimal `subtree_only` splices!
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ami")}, edit.val_string("ami-new"))
		testing.expect_value(t, e1, nil)
		_, e2 := edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ports"), tape.Index(1)}, edit.val_int(8443))
		testing.expect_value(t, e2, nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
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

		// Verify spliced `new_doc` matches updated values.
		nr := tape.Reader{&new_doc, nil}
		r_n, _ := tape.member(nr, tape.ROOT, "resource")
		a_n, _ := tape.member(nr, r_n, "aws_instance")
		w_n, _ := tape.member(nr, a_n, "web")
		ami_n, _ := tape.member(nr, w_n, "ami")
		buf: [32]u8
		ami_txt, ok := tape.node_text(&new_doc, ami_n, buf[:])
		testing.expect(t, ok && ami_txt == "ami-new")
		ports_n, _ := tape.member(nr, w_n, "ports")
		p1_n, _ := tape.element(nr, ports_n, 1)
		p1_num, nok := tape.node_number(&new_doc, p1_n)
		testing.expect(t, nok && p1_num == hcl.Number{8443, .Int})
	}

	// 3. Top-level insertion, rename, and deletion.
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.rename_member(&ov, root_h, "region", "aws_region"), nil)
		_, ins_err := edit.insert_member(&ov, root_h, -1, "env", edit.val_string("prod"))
		testing.expect_value(t, ins_err, nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, `aws_region = "us-east-1" # primary region`))
		testing.expect(t, strings.contains(got, `env = "prod"`))
		testing.expect(t, strings.contains(got, `resource "aws_instance" "web" {`))
		_, pe := tape.member(tape.Reader{&new_doc, nil}, tape.ROOT, "env")
		testing.expect_value(t, pe, tape.Presence.Found)
	}

	// 4. `--reflow` produces clean canonical HCL2 preserving comments.
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {reflow = true}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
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

	dumped, derr := hcl.dump(&m, &loaded)
	defer delete(dumped)
	testing.expect_value(t, derr, nil)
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
}

@(test)
hcl_budgets_depth_nodes_memory_steps_and_label_dos :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Depth budget on nested blocks
	deep := transmute([]u8)string("a { b { c { d = 1 } } }\n")
	e_dep := hcl.validate(deep, .Hcl, {budget = {depth = 2}})
	ex_dep, is_dep := e_dep.(hcl.Exceeded)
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
	ex_lbl, is_lbl := e_lbl.(hcl.Exceeded)
	testing.expect(t, is_lbl && ex_lbl.kind == .Depth)

	// 3. Nodes budget
	many := transmute([]u8)string("a = 1\nb = 2\nc = 3\nd = 4\ne = 5\n")
	_, e_nod := hcl.build(many, .Hcl, {budget = {nodes = 4}})
	ex_nod, is_nod := e_nod.(hcl.Exceeded)
	testing.expect(t, is_nod && ex_nod.kind == .Nodes)

	// 4. Steps budget (counts container opens)
	e_stp := hcl.validate(deep, .Hcl, {budget = {steps = 2}})
	ex_stp, is_stp := e_stp.(hcl.Exceeded)
	testing.expect(t, is_stp && ex_stp.kind == .Steps)

	// 5. Memory budget
	_, e_mem := hcl.build(many, .Hcl, {budget = {memory = 64}})
	ex_mem, is_mem := e_mem.(hcl.Exceeded)
	testing.expect(t, is_mem && ex_mem.kind == .Memory)
}

@(test)
hcl_malformed_inputs_and_exact_fault_offsets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		input: string,
		kind:  hcl.Fault_Kind,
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
		{"a = 01\n", .Bad_Number, 4},
		{"a = var.x ? 1\n", .Bad_Char, 14},
		{"}\n", .Bad_Char, 0},
		{"block {\n  a = 1\n", .Truncated, 6},
		{"o = { a = 1, a = 2 }\n", .Duplicate_Key, 13},
	}

	for c in cases {
		err := hcl.validate(transmute([]u8)c.input)
		f, ok := err.(hcl.Fault)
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
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := hcl.Reader{&doc, nil}
	res_n, _ := hcl.member(r, hcl.ROOT, "resource")
	aws_n, _ := hcl.member(r, res_n, "aws_instance")
	cnt, _, lerr := hcl.length(r, aws_n, context.allocator)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, cnt, 1000)

	// Spot-check first, middle, and last merged block.
	for idx in ([?]int{0, 500, 999}) {
		k := fmt.tprintf("node_%d", idx)
		nd, p := hcl.member(r, aws_n, k)
		testing.expect_value(t, p, hcl.Presence.Found)
		id_n, _ := hcl.member(r, nd, "idx")
		num, nok := hcl.node_number(&doc, id_n)
		testing.expect(t, nok && num == hcl.Number{u64(idx), .Int})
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
	src := transmute([]u8)src_str
	doc, err := hcl.build(src, .Hcl, {}, alloc)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err, nil)

	ov: hcl.Overlay
	testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
	defer hcl.edit_destroy(&ov)

	_, e1 := edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_security_group"), tape.Name("web"), tape.Name("description")}, edit.val_string("updated"))
	testing.expect_value(t, e1, nil)
	_, e2 := edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_security_group"), tape.Name("web"), tape.Name("ingress"), tape.Index(0), tape.Name("to_port")}, edit.val_int(8080))
	testing.expect_value(t, e2, nil)

	new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
	defer tape.destroy_document(&new_doc)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, cerr, nil)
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

	// 2. Top-level attribute deletion via splice, and block deletion via clean full-document fallback.
	{
		ov2: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov2, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov2)
		rh, _ := edit.ensure_root(&ov2)
		testing.expect_value(t, edit.del_member(&ov2, rh, "extra"), nil)
		d2, r2, ce2 := hcl.commit_document(&ov2, .Hcl, {}, alloc)
		defer tape.destroy_document(&d2)
		defer edit.destroy_commit_result(&r2)
		testing.expect_value(t, ce2, nil)
		testing.expect(t, !strings.contains(string(r2.bytes), "extra = 1"))
		testing.expect(t, strings.contains(string(r2.bytes), `resource "aws_security_group" "web"`))
	}
	{
		ov3: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov3, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov3)
		rh, _ := edit.ensure_root(&ov3)
		testing.expect_value(t, edit.del_member(&ov3, rh, "resource"), nil)
		d3, r3, ce3 := hcl.commit_document(&ov3, .Hcl, {}, alloc)
		defer tape.destroy_document(&d3)
		defer edit.destroy_commit_result(&r3)
		testing.expect_value(t, ce3, nil)
		testing.expect_value(t, string(r3.bytes), "extra = 1\n")
	}

	// 3. Escaped object keys detect duplicates (`"a"` vs `"\u0061"`) and escaped block labels merge/promote.
	dup_esc := transmute([]u8)string("o = { \"a\" = 1, \"\\u0061\" = 2 }\n")
	derr := hcl.validate(dup_esc)
	df, is_df := derr.(hcl.Fault)
	testing.expect(t, is_df && df.kind == .Duplicate_Key)

	esc_lbl := transmute([]u8)string("blk \"fo\\u006f\" { a = 1 }\nblk \"foo\" { b = 2 }\n")
	edoc, eerr := hcl.build(esc_lbl)
	defer hcl.destroy(&edoc)
	testing.expect_value(t, eerr, nil)
	er := hcl.Reader{&edoc, nil}
	bn, _ := hcl.member(er, hcl.ROOT, "blk")
	fn, _ := hcl.member(er, bn, "foo")
	testing.expect_value(t, edoc.nodes[fn].kind, hcl.Kind.Array)
	elen, _, _ := hcl.length(er, fn, context.allocator)
	testing.expect_value(t, elen, 2)

	// 4. Unicode identifier attribute.
	uni := transmute([]u8)string("café = \"espresso\"\n")
	udoc, uerr := hcl.build(uni)
	defer hcl.destroy(&udoc)
	testing.expect_value(t, uerr, nil)
	un, up := hcl.member(hcl.Reader{&udoc, nil}, hcl.ROOT, "café")
	testing.expect_value(t, up, hcl.Presence.Found)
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
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	r := hcl.Reader{&doc, nil}

	// `ami = var.ami // ubuntu` parses cleanly with inline comment.
	n_ami, p_ami := hcl.member(r, hcl.ROOT, "ami")
	testing.expect_value(t, p_ami, hcl.Presence.Found)
	s_ami, _ := read_text(&doc, n_ami)
	testing.expect_value(t, s_ami, "var.ami")
	f_ami := hcl.facts_of(&doc, n_ami)
	testing.expect(t, len(f_ami) == 1 && f_ami[0].kind == .Comment_Inline && string(tape.fact_body(&doc, f_ami[0])) == " ubuntu")

	n_ami2, _ := hcl.member(r, hcl.ROOT, "ami2")
	f_ami2 := hcl.facts_of(&doc, n_ami2)
	testing.expect(t, len(f_ami2) == 1 && f_ami2[0].kind == .Comment_Inline && string(tape.fact_body(&doc, f_ami2[0])) == " block comment ")

	n_div, _ := hcl.member(r, hcl.ROOT, "div")
	s_div, _ := read_text(&doc, n_div)
	testing.expect_value(t, s_div, "var.a / var.b")

	// Inline `/* ... */` preserved on tuple elements and object entries.
	n_tup, _ := hcl.member(r, hcl.ROOT, "tup")
	e0, _ := hcl.element(r, n_tup, 0)
	e1, _ := hcl.element(r, n_tup, 1)
	fe0 := hcl.facts_of(&doc, e0)
	fe1 := hcl.facts_of(&doc, e1)
	testing.expect(t, len(fe0) == 1 && fe0[0].kind == .Comment_Inline && string(tape.fact_body(&doc, fe0[0])) == " elem1 ")
	testing.expect(t, len(fe1) == 1 && fe1[0].kind == .Comment_Inline && string(tape.fact_body(&doc, fe1[0])) == " elem2 ")

	// Comment before newline-separated comma attaches to following element (not orphaned).
	n_tup2, _ := hcl.member(r, hcl.ROOT, "tup2")
	t2_1, _ := hcl.element(r, n_tup2, 1)
	ft2_1 := hcl.facts_of(&doc, t2_1)
	testing.expect(t, len(ft2_1) == 1 && ft2_1[0].kind == .Comment && string(tape.fact_body(&doc, ft2_1[0])) == " before comma")

	n_obj, _ := hcl.member(r, hcl.ROOT, "obj")
	oa, _ := hcl.member(r, n_obj, "a")
	ob, _ := hcl.member(r, n_obj, "b")
	foa := hcl.facts_of(&doc, oa)
	fob := hcl.facts_of(&doc, ob)
	testing.expect(t, len(foa) == 1 && foa[0].kind == .Comment_Inline && string(tape.fact_body(&doc, foa[0])) == " obj_a ")
	testing.expect(t, len(fob) == 1 && fob[0].kind == .Comment_Inline && string(tape.fact_body(&doc, fob[0])) == " obj_b ")

	// Non-ASCII comment inside `${...}` must clear `SPELLING_ASCII`.
	n_tpl, _ := hcl.member(r, hcl.ROOT, "tpl_utf8")
	tpl_ascii, tpl_ok := hcl.text_is_ascii(&doc, n_tpl, nil)
	testing.expect(t, tpl_ok && !tpl_ascii)
}

@(test)
hcl_bf_del_escapes_nested_templates_and_heredoc_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `\b`, `\f`, and `0x7F` (DEL) escape as `\u0008`, `\u000c`, `\u007f` and round-trip cleanly!
	w: hcl.Writer
	testing.expect_value(t, hcl.writer_start(&w), nil)
	testing.expect_value(t, hcl.token(&w, .Object), nil)
	testing.expect_value(t, hcl.token(&w, .Key, "ctrl"), nil)
	testing.expect_value(t, hcl.token(&w, .String, "a\bb\fc\x7fd"), nil)
	testing.expect_value(t, hcl.token(&w, .Close), nil)
	out, werr := hcl.writer_end(&w)
	defer delete(out)
	testing.expect_value(t, werr, nil)
	testing.expect(t, strings.contains(string(out), `"a\u0008b\u000cc\u007fd"`))

	rt, rterr := hcl.build(out)
	defer hcl.destroy(&rt)
	testing.expect_value(t, rterr, nil)
	nc, _ := hcl.member(hcl.Reader{&rt, nil}, hcl.ROOT, "ctrl")
	sc, okc := read_text(&rt, nc)
	testing.expect(t, okc && sc == "a\bb\fc\x7fd")

	// 2. Nested `"${"a ${"b"}"}"` templates and comments inside `${...}` in both strings and heredocs.
	nested := transmute([]u8)string("q = \"${\"a ${\"b\"}\"}\"\nh = <<-EOF\n  prefix ${\"a ${\"b\"}\"} suffix\n  $${literal_only}\n  EOF\n")
	ndoc, nerr := hcl.build(nested)
	defer hcl.destroy(&ndoc)
	testing.expect_value(t, nerr, nil)
	nr := hcl.Reader{&ndoc, nil}
	nq, _ := hcl.member(nr, hcl.ROOT, "q")
	sq, okq := read_text(&ndoc, nq)
	testing.expect(t, okq && sq == `${"a ${"b"}"}`)
	nh, _ := hcl.member(nr, hcl.ROOT, "h")
	sh, okh := read_text(&ndoc, nh)
	testing.expect(t, okh && sh == "prefix ${\"a ${\"b\"}\"} suffix\n${literal_only}\n")

	// 3. Heredoc template validation: unterminated `${...` rejected, depth enforced, `$${` allowed.
	bad_hd_tpl := transmute([]u8)string("x = <<EOF\nhello ${var.unclosed\nEOF\n")
	ferr := hcl.validate(bad_hd_tpl)
	f, is_f := ferr.(hcl.Fault)
	testing.expect(t, is_f && f.kind == .Truncated)

	deep_hd_tpl := transmute([]u8)string("x = <<EOF\n${\"${\"${var.x}\"}\"}\nEOF\n")
	e_hd_dep := hcl.validate(deep_hd_tpl, .Hcl, {budget = {depth = 2}})
	ex_hd, is_ex := e_hd_dep.(hcl.Exceeded)
	testing.expect(t, is_ex && ex_hd.kind == .Depth)

	esc_hd_tpl := transmute([]u8)string("x = <<EOF\n$${not_closed\nEOF\n")
	testing.expect_value(t, hcl.validate(esc_hd_tpl), nil)
}

@(test)
hcl_large_escaped_keys_and_heredoc_streaming :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Build a 700-byte key (> 512 B) and its escaped equivalent (`\u0061` for `'a'`).
	long_plain := strings.repeat("a", 700, context.temp_allocator)
	long_esc := strings.concatenate({`\u0061`, strings.repeat("a", 699, context.temp_allocator)}, context.temp_allocator)

	// 1. Duplicate detection on >512 B escaped vs plain key.
	dup_src := fmt.tprintf("o = {{\n  \"%s\" = 1\n  \"%s\" = 2\n}}\n", long_plain, long_esc)
	derr := hcl.validate(transmute([]u8)dup_src)
	df, is_df := derr.(hcl.Fault)
	testing.expect(t, is_df && df.kind == .Duplicate_Key)

	// 2. Lookup via `hcl.member` on a >512 B escaped key exercises unbounded streaming `same_text`/`key_hash`.
	ok_src := fmt.tprintf("o = {{\n  \"%s\" = 42\n}}\n", long_esc)
	doc, berr := hcl.build(transmute([]u8)ok_src)
	defer hcl.destroy(&doc)
	testing.expect_value(t, berr, nil)
	r := hcl.Reader{&doc, nil}
	on, _ := hcl.member(r, hcl.ROOT, "o")
	vn, pv := hcl.member(r, on, long_plain)
	testing.expect_value(t, pv, hcl.Presence.Found)
	num, nok := hcl.node_number(&doc, vn)
	testing.expect(t, nok && num == hcl.Number{42, .Int})

	// 3. Streaming `same_text` & `key_hash` on a >512 B heredoc vs quoted string.
	hd_src := fmt.tprintf("h = <<EOF\n%s\nEOF\ns = \"%s\\n\"\n", long_plain, long_plain)
	hdoc, herr := hcl.build(transmute([]u8)hd_src)
	defer hcl.destroy(&hdoc)
	testing.expect_value(t, herr, nil)
	hr := hcl.Reader{&hdoc, nil}
	hn, _ := hcl.member(hr, hcl.ROOT, "h")
	sn, _ := hcl.member(hr, hcl.ROOT, "s")
	hcl_fmt := hcl.as(.Hcl)
	testing.expect(t, hcl_fmt.same_text(hdoc.src, hdoc.nodes[hn], hdoc.src, hdoc.nodes[sn]))
	testing.expect_value(t, hcl_fmt.key_hash(hdoc.src, hdoc.nodes[hn]), hcl_fmt.key_hash(hdoc.src, hdoc.nodes[sn]))
}

@(test)
hcl_pieces_refusal_depth_boundary_and_model_node :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("a = 1\n")
	pieces: hcl.Pieces
	opts := hcl.Options{pieces = &pieces}

	// 1. Every read entry refuses `opts.pieces != nil` with `Bad_Option{"pieces"}`.
	testing.expect_value(t, hcl.validate(src, .Hcl, opts), hcl.Error(hcl.Bad_Option{"pieces"}))
	_, berr := hcl.build(src, .Hcl, opts)
	testing.expect_value(t, berr, hcl.Error(hcl.Bad_Option{"pieces"}))
	_, ferr := hcl.find(src, {hcl.Name("a")}, .Hcl, {}, opts)
	testing.expect_value(t, ferr, hcl.Error(hcl.Bad_Option{"pieces"}))
	d, _ := hcl.demand_of({{hcl.Name("a")}})
	defer hcl.destroy(&d)
	_, serr := hcl.scan(src, &d, .Hcl, {}, opts)
	testing.expect_value(t, serr, hcl.Error(hcl.Bad_Option{"pieces"}))
	nh: hook.No_Hooks
	regs: hook.Regs
	_, werr, _ := hcl.walk(src, .Hcl, opts, &nh, &regs, hook.no_hook)
	testing.expect_value(t, werr, hcl.Error(hcl.Bad_Option{"pieces"}))
	S :: struct { a: i64 `hcl:"a"` }
	s: S
	testing.expect_value(t, hcl.unmarshal(src, &s, .Hcl, {}, opts), hcl.Error(hcl.Bad_Option{"pieces"}))

	// 2. Exact `budget.depth` boundary (scalars do not consume extra depth).
	blk2 := transmute([]u8)string("a { b { d = 1 } }\n")
	testing.expect_value(t, hcl.validate(blk2, .Hcl, {budget = {depth = 2}}), nil)
	e_b1 := hcl.validate(blk2, .Hcl, {budget = {depth = 1}})
	ex_b1, is_b1 := e_b1.(hcl.Exceeded)
	testing.expect(t, is_b1 && ex_b1.kind == .Depth)

	arr1 := transmute([]u8)string("a = [1]\n")
	testing.expect_value(t, hcl.validate(arr1, .Hcl, {budget = {depth = 1}}), nil)

	arr2 := transmute([]u8)string("a = [[1]]\n")
	e_a1 := hcl.validate(arr2, .Hcl, {budget = {depth = 1}})
	ex_a1, is_a1 := e_a1.(hcl.Exceeded)
	testing.expect(t, is_a1 && ex_a1.kind == .Depth)
	testing.expect_value(t, hcl.validate(arr2, .Hcl, {budget = {depth = 2}}), nil)

	obj1 := transmute([]u8)string("a = { k = 1 }\n")
	testing.expect_value(t, hcl.validate(obj1, .Hcl, {budget = {depth = 1}}), nil)

	// 3. `model.dump` and `model.dump_to` refuse `wopts.node != 0`.
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, S)
	testing.expect(t, cerr == nil)
	defer model.destroy(&m)
	v := S{a = 7}
	_, derr := hcl.dump(&m, &v, .Hcl, {}, {node = 1})
	we, is_we := derr.(hcl.Write_Error)
	bo, is_bo := we.(hcl.Bad_Option)
	testing.expect(t, is_we && is_bo && bo.option == "node")
	buf: bytes.Buffer
	defer bytes.buffer_destroy(&buf)
	derr2 := hcl.dump_to(bytes.buffer_to_stream(&buf), &m, &v, .Hcl, {}, {node = 1})
	we2, is_we2 := derr2.(hcl.Write_Error)
	bo2, is_bo2 := we2.(hcl.Bad_Option)
	testing.expect(t, is_we2 && is_bo2 && bo2.option == "node")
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
	defer hcl.destroy(&doc)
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
	defer hcl.destroy(&hdoc)
	testing.expect_value(t, herr, nil)
	hout, _, hwerr := hcl.write(&hdoc)
	defer delete(hout)
	testing.expect_value(t, hwerr, nil)
	testing.expect_value(t, hcl.validate(hout), nil)

	// 3. Explicit `.Style` facts: `.@style = "plain"` on string & `.@style = "block"` on object.
	{
		alloc := runtime.heap_allocator()
		base_src := transmute([]u8)string("a = \"old\"\n")
		bdoc, berr := hcl.build(base_src, .Hcl, {}, alloc)
		defer tape.destroy_document(&bdoc)
		testing.expect_value(t, berr, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &bdoc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		ah, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("var.region"))
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, edit.set_style(&ov, ah, .Plain), nil)

		rh, _ := edit.ensure_root(&ov)
		bh, e2 := edit.insert_member(&ov, rh, -1, "custom", edit.val_object())
		testing.expect_value(t, e2, nil)
		_, e3 := edit.insert_member(&ov, bh, -1, "k", edit.val_int(1))
		testing.expect_value(t, e3, nil)
		testing.expect_value(t, edit.set_style(&ov, bh, .Block), nil)

		res, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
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
	src := transmute([]u8)src_str
	doc, err := hcl.build(src, .Hcl, {}, alloc)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err, nil)

	// 1. In-place attribute INSERT inside existing `STYLE_BLOCK` (preserves alignment, comments, and `db` block!).
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, ierr := edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("monitoring")}, edit.val_bool(true))
		testing.expect_value(t, ierr, nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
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
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		r := tape.Reader{&doc, nil}
		rn, _ := tape.member(r, tape.ROOT, "resource")
		an, _ := tape.member(r, rn, "aws_instance")
		wn, _ := tape.member(r, an, "web")
		web_h, werr := edit.handle_for_base(&ov, wn)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, edit.rename_member(&ov, web_h, "ami", "ami_id"), nil)
		testing.expect_value(t, edit.del_member(&ov, web_h, "instance_type"), nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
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
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web")}), nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, len(res.splices), 1)
		got := string(res.bytes)
		testing.expect(t, !strings.contains(got, `resource "aws_instance" "web"`))
		testing.expect(t, !strings.contains(got, `# Web tier`))
		testing.expect(t, strings.contains(got, `# DB tier`))
		testing.expect(t, strings.contains(got, `ami           = "ami-db"`))
		testing.expect(t, strings.contains(got, "locals {\n  env = \"prod\"\n}"))
	}

	// 4. `--reflow` preserves BOTH real `STYLE_BLOCK` syntax AND unquoted `.Plain` expressions (`var.ami`)!
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {reflow = true}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, `resource "aws_instance" "web" {`))
		testing.expect(t, strings.contains(got, `ami = var.ami # ubuntu LTS`))
		testing.expect(t, strings.contains(got, `locals {`))
		testing.expect(t, !strings.contains(got, `"var.ami"`))
	}

	// 5. Hardening: invalid `.Number_Text` and `.Raw` with trailing `#` comment are refused; inserted node with fact falls back cleanly.
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("locals"), tape.Name("env")}, edit.val_number_text("01"))
		_, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Unspellable_Value)
	}
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("locals"), tape.Name("env")}, edit.val_raw("1 # bad trailing comment"))
		_, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Unspellable_Value)
	}
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		ih, _ := edit.insert_member(&ov, rh, -1, "added", edit.val_int(99))
		testing.expect_value(t, edit.set_fact(&ov, ih, .Comment, {"added comment"}), nil)
		res, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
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
	defer hcl.destroy(&ndoc)
	testing.expect_value(t, nerr, nil)
	nr := hcl.Reader{&ndoc, nil}

	n_pi, _ := hcl.member(nr, hcl.ROOT, "pi")
	f_pi, ok_pi := tape.number_form(&ndoc, n_pi)
	testing.expect(t, ok_pi && f_pi.int_digits == 1 && f_pi.frac_digits == 2 && !f_pi.exponent)

	n_sci, _ := hcl.member(nr, hcl.ROOT, "sci")
	f_sci, ok_sci := tape.number_form(&ndoc, n_sci)
	testing.expect(t, ok_sci && f_sci.int_digits == 1 && f_sci.frac_digits == 1 && f_sci.exponent)

	n_neg, _ := hcl.member(nr, hcl.ROOT, "neg")
	f_neg, ok_neg := tape.number_form(&ndoc, n_neg)
	testing.expect(t, ok_neg && f_neg.int_digits == 2 && f_neg.frac_digits == 0 && !f_neg.exponent)

	n_zero, _ := hcl.member(nr, hcl.ROOT, "zero")
	f_zero, ok_zero := tape.number_form(&ndoc, n_zero)
	testing.expect(t, ok_zero && f_zero.int_digits == 1 && f_zero.frac_digits == 0 && !f_zero.exponent)

	// 2. Nested repeated-block `budget.depth = 4` parity between `hcl.validate` and `hcl.build`:
	//    a(1) -> b(2) -> c(3); second `b {}` bumps c to 4; second `a {}` bumps c to 5 (> 4)!
	deep_rep := transmute([]u8)string("a {\n  b {\n    c {}\n  }\n  b {}\n}\na {}\n")
	v_err4 := hcl.validate(deep_rep, .Hcl, {budget = {depth = 4}})
	_, b_err4 := hcl.build(deep_rep, .Hcl, {budget = {depth = 4}})
	vex4, is_vex4 := v_err4.(hcl.Exceeded)
	bex4, is_bex4 := b_err4.(hcl.Exceeded)
	testing.expect(t, is_vex4 && vex4.kind == .Depth)
	testing.expect(t, is_bex4 && bex4.kind == .Depth)

	// At `budget.depth = 5`, both `validate` and `build` succeed.
	testing.expect_value(t, hcl.validate(deep_rep, .Hcl, {budget = {depth = 5}}), nil)
	ddoc5, b_err5 := hcl.build(deep_rep, .Hcl, {budget = {depth = 5}})
	defer hcl.destroy(&ddoc5)
	testing.expect_value(t, b_err5, nil)

	// 3. Zero-alloc streaming Bloom/hash/compare in indexed (`> 16` keys) objects across key lengths 1..600.
	for target_len in ([?]int{1, 3, 4, 8, 16, 17, 32, 33, 600}) {
		plain := strings.repeat("k", target_len, context.temp_allocator)
		esc := strings.concatenate({`\u006b`, strings.repeat("k", target_len - 1, context.temp_allocator)}, context.temp_allocator)
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, "o = {\n")
		for i in 0 ..< 20 {
			fmt.sbprintf(&sb, "  \"pad_%d\" = %d\n", i, i)
		}
		fmt.sbprintf(&sb, "  \"%s\" = 1\n  \"%s\" = 2\n}\n", plain, esc)
		derr := hcl.validate(transmute([]u8)strings.to_string(sb))
		df, is_df := derr.(hcl.Fault)
		testing.expectf(t, is_df && df.kind == .Duplicate_Key, "len=%d: expected Duplicate_Key, got %v", target_len, derr)

		// Also verify `records_open` (`find_child_str`) lookup on the indexed escaped key.
		sb2: strings.Builder
		strings.builder_init(&sb2, context.temp_allocator)
		strings.write_string(&sb2, "o = {\n")
		for i in 0 ..< 20 {
			fmt.sbprintf(&sb2, "  \"pad_%d\" = %d\n", i, i)
		}
		fmt.sbprintf(&sb2, "  \"%s\" = {{ hit = 7 }}\n}}\n", esc)
		rec_src := transmute([]u8)strings.to_string(sb2)
		r := hcl.records_open(rec_src, .Members, .Hcl, {}, {hcl.Name("o"), hcl.Name(plain)})
		defer hcl.destroy(&r)
		recs: [4]tape.Record
		bad_n := hcl.records_validate(&r, recs[:])
		testing.expectf(t, bad_n == 0 && r.err == nil && r.index == 1, "len=%d: expected 1 valid record, got bad=%d idx=%d err=%v", target_len, bad_n, r.index, r.err)
	}
}

@(test)
hcl_round2_reflow_validation_style_tightening_and_dropped_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	base_src := transmute([]u8)string("a = 1\nb = \"hi\"\n")
	doc, err := hcl.build(base_src, .Hcl, {}, alloc)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err, nil)

	// 1. `--reflow` refuses `edit.val_raw("1\ninjected = 2")` and trailing-newline raw expressions.
	for bad_raw in ([?]string{"1\ninjected = 2", "var.x\n", "\nvar.x", "var.x # c"}) {
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_raw(bad_raw))
		_, cerr := hcl.commit(&ov, .Hcl, {reflow = true}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unspellable_Value, "bad_raw=%q: expected Unspellable_Value, got %v", bad_raw, cerr)
	}

	// 2. `--reflow` refuses invalid `.Number_Text` (`01`, `NaN`, `Inf`, `bogus`).
	for bad_num in ([?]string{"01", "NaN", "Inf", "-Infinity", "bogus"}) {
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_number_text(bad_num))
		_, cerr := hcl.commit(&ov, .Hcl, {reflow = true}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unspellable_Value, "bad_num=%q: expected Unspellable_Value, got %v", bad_num, cerr)
	}

	// 3. `.Style = .Plain` on `.String` refuses non-`.Plain` literals (e.g. `"42"`, `"true"`, `"var.x\n"`) by quoting them,
	//    and foreign (non-HCL) documents with `.Style = .Plain` facts are always quoted.
	{
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		bh, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_string("42"))
		testing.expect_value(t, edit.set_style(&ov, bh, .Plain), nil)
		res, cerr := hcl.commit(&ov, .Hcl, {reflow = true}, alloc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect(t, strings.contains(string(res.bytes), "b = \"42\"\n"))
	}
	{
		// Materialize WITHOUT `target_format = as(.Hcl)` to simulate a foreign (e.g. YAML) document with `.Style = .Plain`.
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		bh, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_string("var.region"))
		testing.expect_value(t, edit.set_style(&ov, bh, .Plain), nil)
		foreign_doc, merr := edit.materialize_subtree(&ov, ov.root, tape.ROOT, {}, alloc)
		defer tape.destroy_document(&foreign_doc)
		testing.expect_value(t, merr, nil)
		out, _, werr := hcl.write(&foreign_doc, .Hcl, {}, alloc)
		defer delete(out, alloc)
		testing.expect_value(t, werr, nil)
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
		r := tape.Reader{&bdoc, nil}
		res_n, _ := tape.member(r, tape.ROOT, "resource")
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
	}
}

@(test)
hcl_round2_edit_nested_del_dup_keys_multiline_comments_and_heredoc :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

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
		doc, err := hcl.build(transmute([]u8)src_str, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("resource"), tape.Name("aws_security_group"), tape.Name("sg"), tape.Name("ingress"), tape.Index(0)}), nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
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

	// 2. Duplicate key refusal on surgical insert & rename (body & label map).
	{
		src := transmute([]u8)string("a = 1\nb = 2\n")
		doc, err := hcl.build(src, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		// Duplicate insert
		ov1: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov1, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov1)
		rh1, _ := edit.ensure_root(&ov1)
		_, _ = edit.insert_member(&ov1, rh1, -1, "a", edit.val_int(9))
		_, ce1 := hcl.commit(&ov1, .Hcl, {}, alloc)
		r1, is_r1 := ce1.(edit.Refusal)
		testing.expect(t, is_r1 && r1.kind == .Bad_Name)

		// Duplicate rename (`b` -> `a`)
		ov2: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov2, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov2)
		rh2, _ := edit.ensure_root(&ov2)
		testing.expect_value(t, edit.rename_member(&ov2, rh2, "b", "a"), nil)
		_, ce2 := hcl.commit(&ov2, .Hcl, {}, alloc)
		r2, is_r2 := ce2.(edit.Refusal)
		testing.expect(t, is_r2 && r2.kind == .Bad_Name)
	}

	// 3. Multi-line `/* ... */` comment on deleted attribute and deleted block falls back cleanly to valid HCL!
	{
		src := transmute([]u8)string("a = 1 /* multi\nline */\nb = 2\n")
		doc, err := hcl.build(src, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_member(&ov, rh, "a"), nil)
		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, hcl.validate(res.bytes), nil)
		testing.expect(t, !strings.contains(string(res.bytes), "a = 1"))
		testing.expect(t, strings.contains(string(res.bytes), "b = 2"))
	}
	{
		src := transmute([]u8)string("/* multi\nline */ resource \"aws_instance\" \"web\" {\n  ami = \"ami-1\"\n}\nresource \"aws_instance\" \"db\" {\n  ami = \"ami-2\"\n}\n")
		doc, err := hcl.build(src, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web")}), nil)
		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, hcl.validate(res.bytes), nil)
		testing.expect(t, !strings.contains(string(res.bytes), `"web"`))
		testing.expect(t, strings.contains(string(res.bytes), `"db"`))
	}

	// 4. Inserting a non-indented `<<EOF` heredoc into an indented block falls back cleanly without indenting the heredoc body/marker.
	{
		src := transmute([]u8)string("locals {\n  env = \"prod\"\n}\n")
		doc, err := hcl.build(src, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("locals"), tape.Name("msg")}, edit.val_raw("<<EOF\nhello\nEOF"))
		testing.expect_value(t, serr, nil)
		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, hcl.validate(res.bytes), nil)

		r := tape.Reader{&new_doc, nil}
		loc, _ := tape.member(r, tape.ROOT, "locals")
		msg, pm := tape.member(r, loc, "msg")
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

	// 1. Sibling labeled-block insertion: `.resource.aws_instance.db = {ami: "ami-999"}` keeps `web` + comments + `=` alignment verbatim!
	{
		src_str := `# Production web server
resource "aws_instance" "web" {
  ami           = var.ami # ubuntu
  instance_type = "t3.micro"
}
`
		doc, err := hcl.build(transmute([]u8)src_str, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		db_h, e1 := edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("db")}, edit.val_object())
		testing.expect_value(t, e1, nil)
		_, e2 := edit.insert_member(&ov, db_h, -1, "ami", edit.val_string("ami-999"))
		testing.expect_value(t, e2, nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, len(res.splices), 1)
		want := `# Production web server
resource "aws_instance" "web" {
  ami           = var.ami # ubuntu
  instance_type = "t3.micro"
}

resource "aws_instance" "db" {
  ami = "ami-999"
}
`
		testing.expect_value(t, string(res.bytes), want)
	}

	// 2. In-place block label rename: `"web"` -> `"api"` keeps body, comments, and alignment 100% verbatim!
	{
		src_str := `# Production web server
resource "aws_instance" "web" {
  ami           = var.ami # ubuntu
  instance_type = "t3.micro"
}
`
		doc, err := hcl.build(transmute([]u8)src_str, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		r := tape.Reader{&doc, nil}
		rn, _ := tape.member(r, tape.ROOT, "resource")
		an, _ := tape.member(r, rn, "aws_instance")
		aws_h, aerr := edit.handle_for_base(&ov, an)
		testing.expect_value(t, aerr, nil)
		testing.expect_value(t, edit.rename_member(&ov, aws_h, "web", "api"), nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, len(res.splices), 1)
		want := `# Production web server
resource "aws_instance" "api" {
  ami           = var.ami # ubuntu
  instance_type = "t3.micro"
}
`
		testing.expect_value(t, string(res.bytes), want)
	}

	// 2b. In-place label rename across repeated labeled blocks (`provisioner "local-exec"` x2 -> `"remote-exec"`).
	{
		src_str := `# Provisioners
provisioner "local-exec" {
  command = "echo 1" # first
}
provisioner "local-exec" {
  command = "echo 2" # second
}
`
		doc, err := hcl.build(transmute([]u8)src_str, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		r := tape.Reader{&doc, nil}
		pn, _ := tape.member(r, tape.ROOT, "provisioner")
		prov_h, perr := edit.handle_for_base(&ov, pn)
		testing.expect_value(t, perr, nil)
		testing.expect_value(t, edit.rename_member(&ov, prov_h, "local-exec", "remote-exec"), nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, len(res.splices), 2)
		want := `# Provisioners
provisioner "remote-exec" {
  command = "echo 1" # first
}
provisioner "remote-exec" {
  command = "echo 2" # second
}
`
		testing.expect_value(t, string(res.bytes), want)
	}

	// 3. Appending a new block to a repeated-block array (nested inside `aws_security_group` AND at root) keeps earlier blocks & comments verbatim!
	{
		src_str := `# Security group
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
`
		doc, err := hcl.build(transmute([]u8)src_str, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		r := tape.Reader{&doc, nil}
		rn, _ := tape.member(r, tape.ROOT, "resource")
		sgn, _ := tape.member(r, rn, "aws_security_group")
		sn, _ := tape.member(r, sgn, "sg")
		in_n, _ := tape.member(r, sn, "ingress")
		ing_h, ierr := edit.handle_for_base(&ov, in_n)
		testing.expect_value(t, ierr, nil)
		new_ing, e1 := edit.insert_element(&ov, ing_h, -1, edit.val_object())
		testing.expect_value(t, e1, nil)
		_, e2 := edit.insert_member(&ov, new_ing, -1, "from_port", edit.val_int(443))
		testing.expect_value(t, e2, nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, len(res.splices), 1)
		want := `# Security group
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
`
		testing.expect_value(t, string(res.bytes), want)
	}
	{
		src_str := `# Rule 1
ingress {
  from_port = 80
}
# Rule 2
ingress {
  from_port = 22
}
`
		doc, err := hcl.build(transmute([]u8)src_str, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		r := tape.Reader{&doc, nil}
		in_n, _ := tape.member(r, tape.ROOT, "ingress")
		ing_h, ierr := edit.handle_for_base(&ov, in_n)
		testing.expect_value(t, ierr, nil)
		new_ing, e1 := edit.insert_element(&ov, ing_h, -1, edit.val_object())
		testing.expect_value(t, e1, nil)
		_, e2 := edit.insert_member(&ov, new_ing, -1, "from_port", edit.val_int(443))
		testing.expect_value(t, e2, nil)

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, len(res.splices), 1)
		want := `# Rule 1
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
`
		testing.expect_value(t, string(res.bytes), want)
	}
}

@(test)
regression_round3_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator
	defer free_all(context.temp_allocator)

	// 1. P0-1: Interleaved blocks + `commit_document` preserves `db.ami` offsets accurately.
	{
		src := transmute([]u8)string("resource \"aws_instance\" \"web\" { ami = \"ami-1\" }\nlocals { x = \"a\" }\nresource \"aws_instance\" \"db\" { ami = \"ami-2\" }\n")
		doc, err := hcl.build(src, .Hcl, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("locals"), tape.Name("x")}, edit.val_string("much_longer_replacement_string"))
		testing.expect_value(t, serr, nil)

		ndoc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy_document(&ndoc)
		defer edit.destroy_commit_result(&res)

		r := tape.Reader{&ndoc, nil}
		res_n, _ := tape.member(r, tape.ROOT, "resource")
		aws_n, _ := tape.member(r, res_n, "aws_instance")
		db_n, _ := tape.member(r, aws_n, "db")
		ami_n, p := tape.member(r, db_n, "ami")
		testing.expect_value(t, p, tape.Presence.Found)
		buf: [64]u8
		s, ok := tape.node_text(&ndoc, ami_n, buf[:])
		testing.expect(t, ok && s == "ami-2")
	}

	// 2. P0-2: Partial (`scan`) containers are refused with `Refused{.Partial}` by `hcl.write`.
	{
		src := transmute([]u8)string("a = 1\nb = 2\nports = [80, 443, 8080]\n")
		dm, derr := hcl.demand_of([][]tape.Step{{tape.Name("a")}, {tape.Name("ports"), tape.Index(2)}}, allocator = alloc)
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dm)

		pdoc, serr := hcl.scan(src, &dm, .Hcl, {}, {}, alloc)
		testing.expect_value(t, serr, nil)
		defer tape.destroy_document(&pdoc)

		_, _, werr := hcl.write(&pdoc, .Hcl, {}, alloc)
		ref, rok := werr.(write.Refused)
		testing.expectf(t, rok && ref.why == .Partial, "expected Refused.Partial on partial doc, got %v", werr)
	}

	// 3. P0-3: Interleaved labeled blocks report full span in `hcl.find` and `close_end`.
	{
		src := transmute([]u8)string("resource \"aws_instance\" \"a\" { x = 1 }\nresource \"aws_s3_bucket\" \"b\" { y = 2 }\nresource \"aws_instance\" \"c\" { z = 3 }\n")
		ans, ferr := hcl.find(src, {tape.Name("resource")}, .Hcl, {}, {}, alloc)
		testing.expect_value(t, ferr, nil)
		testing.expect_value(t, ans.outcome, tape.Presence.Found)
		testing.expect_value(t, ans.hi, u64(len(src) - 1))
	}

	// 4. P0-4: `edit.val_raw` parity between surgical splice and `--reflow`; rejects trailing newline/comments.
	{
		src := transmute([]u8)string("a = 0\n")
		doc, err := hcl.build(src, .Hcl, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		for good_raw in ([?]string{"42", "true", `"hi"`, "[1, 2]", "{ k = 1 }"}) {
			for reflow in ([2]bool{false, true}) {
				ov: hcl.Overlay
				testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
				defer hcl.edit_destroy(&ov)
				_, serr := edit.set_path(&ov, {tape.Name("a")}, edit.val_raw(good_raw))
				testing.expect_value(t, serr, nil)
				res, cerr := hcl.commit(&ov, .Hcl, {reflow = reflow}, alloc)
				testing.expectf(t, cerr == nil, "raw %q reflow=%v failed: %v", good_raw, reflow, cerr)
				defer edit.destroy_commit_result(&res)
			}
		}

		for bad_raw in ([?]string{"1\n", "1 /* comment */", "1 # comment"}) {
			ov: hcl.Overlay
			testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
			defer hcl.edit_destroy(&ov)
			_, serr := edit.set_path(&ov, {tape.Name("a")}, edit.val_raw(bad_raw))
			testing.expect_value(t, serr, nil)
			_, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
			ref, ok := cerr.(edit.Refusal)
			testing.expectf(t, ok && ref.kind == .Unspellable_Value, "bad raw %q got %v", bad_raw, cerr)
		}
	}

	// 5. P1-1 & P1-5: BOM preserved on line-1 block/attr delete; delete-at-EOF + append adds no blank line.
	{
		bom_blk := transmute([]u8)string("\xEF\xBB\xBFlocals {\n  a = 1\n}\nb = 2\n")
		doc, err := hcl.build(bom_blk, .Hcl, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("locals")}), nil)
		res, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "\xEF\xBB\xBFb = 2\n")
	}
	{
		eof_src := transmute([]u8)string("a = 1\nb = 2")
		doc, err := hcl.build(eof_src, .Hcl, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("b")}), nil)
		_, serr := edit.set_path(&ov, {tape.Name("c")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)
		res, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a = 1\nc = 3\n")
	}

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
	{
		testing.expect(t, hcl.validate(transmute([]u8)string("a = 1 <<<EOF\nhi\nEOF\n"), .Hcl, {}, alloc) != nil)
		testing.expect_value(t, hcl.validate(transmute([]u8)string("m = {\n  var.k = 1\n  lower(\"A\") = 2\n  -1 = \"neg\"\n}\n"), .Hcl, {}, alloc), nil)
	}

	// 8. BOM + root `.Comment` inserts AFTER `\xEF\xBB\xBF`, and inline comment on `x = [1, 2]` uses `/* ... */` (or refuses on `*/`).
	{
		bom_src := transmute([]u8)string("\xEF\xBB\xBFa = 1\n")
		doc, err := hcl.build(bom_src, .Hcl, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		rh, herr := edit.handle_for_base(&ov, tape.ROOT)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.set_fact(&ov, rh, .Comment, {"header"}), nil)
		res, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "\xEF\xBB\xBF# header\na = 1\n")
	}
	{
		arr_src := transmute([]u8)string("x = [1, 2]\n")
		doc, err := hcl.build(arr_src, .Hcl, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		r := hcl.Reader{doc = &doc}
		x_node, xp := hcl.member(r, tape.ROOT, "x")
		testing.expect_value(t, xp, hcl.Presence.Found)
		e0, e0p := hcl.element(r, x_node, 0)
		testing.expect_value(t, e0p, hcl.Presence.Found)

		// Inline comment before `, 2]` emits `/* note */` instead of commenting out `, 2]`.
		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		h0, h0err := edit.handle_for_base(&ov, e0)
		testing.expect_value(t, h0err, nil)
		testing.expect_value(t, edit.set_fact(&ov, h0, .Comment_Inline, {"note"}), nil)
		res, cerr := hcl.commit(&ov, .Hcl, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "x = [1 /* note */, 2]\n")
		testing.expect_value(t, hcl.validate(res.bytes, .Hcl, {}, alloc), nil)

		// Inline comment containing `*/` before `, 2]` refuses cleanly with `.Fact_No_Place`.
		ov2: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov2, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov2)
		h0_2, h0_2err := edit.handle_for_base(&ov2, e0)
		testing.expect_value(t, h0_2err, nil)
		testing.expect_value(t, edit.set_fact(&ov2, h0_2, .Comment_Inline, {"bad */ text"}), nil)
		_, cerr2 := hcl.commit(&ov2, .Hcl, {}, alloc)
		ref, rok := cerr2.(edit.Refusal)
		testing.expectf(t, rok && ref.kind == .Fact_No_Place, "expected Fact_No_Place for */ in inline comment, got %v", cerr2)
	}
}
