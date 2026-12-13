package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
html_fmt_full_document_carries_doctype :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Fragmentary input read as a full document formats to a document `check` accepts.
	r1 := invoke_str({"fmt", "--from", "html", "--to", "html"}, `<p>x</p>`); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, "<!DOCTYPE html>\n<html>\n  <head></head>\n  <body>\n    <p>x</p>\n  </body>\n</html>\n")
	testing.expect_value(t, r1.stderr, "")

	rc1 := invoke_str({"check", "--from", "html"}, r1.stdout); defer run_out_destroy(&rc1)
	testing.expect_value(t, rc1.code, 0)

	// `fmt --check` accepts the formatted file and rejects the same document without a doctype.
	f1 := write_tmp_file(t, dir, "formatted.html", transmute([]u8)r1.stdout); defer delete(f1)
	rchk := invoke({"fmt", "--check", f1}); defer run_out_destroy(&rchk)
	testing.expect_value(t, rchk.code, 0)

	f2 := write_tmp_file(t, dir, "plain.html", transmute([]u8)string("<html><body><p>x</p></body></html>\n")); defer delete(f2)
	rchk2 := invoke({"fmt", "--check", f2}); defer run_out_destroy(&rchk2)
	testing.expect_value(t, rchk2.code, 1)

	// Idempotent: formatting the formatted output changes nothing.
	r1b := invoke_str({"fmt", "--from", "html", "--to", "html"}, r1.stdout); defer run_out_destroy(&r1b)
	testing.expect_value(t, r1b.code, 0)
	testing.expect_value(t, r1b.stdout, r1.stdout)

	// `html:fragment` input remains usable: fragment targets stay fragmentary,
	// while a fragment written to `html` gains a doctype `check` accepts.
	rf := invoke_str({"fmt", "--from", "html:fragment", "--to", "html:fragment"}, `<p>x</p>`); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, "<p>x</p>\n")

	rcf := invoke_str({"check", "--from", "html:fragment"}, rf.stdout); defer run_out_destroy(&rcf)
	testing.expect_value(t, rcf.code, 0)

	rh := invoke_str({"fmt", "--from", "html:fragment", "--to", "html"}, `<p>x</p>`); defer run_out_destroy(&rh)
	testing.expect_value(t, rh.code, 0)
	testing.expect_value(t, rh.stdout, "<!DOCTYPE html>\n<p>x</p>\n")

	rch := invoke_str({"check", "--from", "html"}, rh.stdout); defer run_out_destroy(&rch)
	testing.expect_value(t, rch.code, 0)

	// A document that already has a doctype keeps exactly one, and stays stable.
	rd := invoke_str({"fmt", "--from", "html", "--to", "html"}, `<!DOCTYPE html><html><head><title>t</title></head><body><p>x</p></body></html>`); defer run_out_destroy(&rd)
	testing.expect_value(t, rd.code, 0)
	testing.expect_value(t, strings.count(rd.stdout, "<!DOCTYPE"), 1)
	rdb := invoke_str({"fmt", "--from", "html", "--to", "html"}, rd.stdout); defer run_out_destroy(&rdb)
	testing.expect_value(t, rdb.stdout, rd.stdout)

	// Leading comments survive synthesis and the result is stable under re-formatting.
	rl := invoke_str({"fmt", "--from", "html", "--to", "html"}, `<!-- lead --><html><body><p>x</p></body></html>`); defer run_out_destroy(&rl)
	testing.expect_value(t, rl.code, 0)
	testing.expect(t, strings.contains(rl.stdout, "<!DOCTYPE html>") && strings.contains(rl.stdout, "<!-- lead -->"), rl.stdout)
	rlb := invoke_str({"fmt", "--from", "html", "--to", "html"}, rl.stdout); defer run_out_destroy(&rlb)
	testing.expect_value(t, rlb.stdout, rl.stdout)
	rcl := invoke_str({"check", "--from", "html"}, rl.stdout); defer run_out_destroy(&rcl)
	testing.expect_value(t, rcl.code, 0)

	// Compact output carries the doctype with no added whitespace.
	rco := invoke_str({"fmt", "--from", "html", "--to", "html", "--compact-output"}, `<p>x</p>`); defer run_out_destroy(&rco)
	testing.expect_value(t, rco.code, 0)
	testing.expect_value(t, rco.stdout, "<!DOCTYPE html><html><head></head><body><p>x</p></body></html>\n")
}

@(test)
html_fmt_with_attrs_materialized_round_trip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Regression: multiple attribute-only `<meta>` siblings materialized by `--with-attrs`
	// must spell back to HTML with every attribute preserved.
	src := `<html><head><meta charset="utf-8"><meta name="x" content="y"></head><body><p>x</p></body></html>`
	r := invoke_str({"fmt", "--from", "html", "--to", "html", "--with-attrs"}, src); defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.stderr, "")
	testing.expect_value(t, r.stdout, "<!DOCTYPE html>\n<html>\n  <head>\n    <meta charset=\"utf-8\">\n    <meta name=\"x\" content=\"y\">\n  </head>\n  <body>\n    <p>x</p>\n  </body>\n</html>\n")

	rc := invoke_str({"check", "--from", "html"}, r.stdout); defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 0)

	// The attributed output is a fixed point of plain `fmt`.
	r2 := invoke_str({"fmt", "--from", "html", "--to", "html"}, r.stdout); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, r.stdout)

	// Single attribute-only void elements, attributed text elements, and containers.
	for tc in ([?]struct {
		src, want: string,
	}{
		{`<html><head><meta charset="utf-8"></head><body><p>x</p></body></html>`, `<meta charset="utf-8">`},
		{`<html><body><p class="x">hi</p></body></html>`, `<p class="x">hi</p>`},
		{`<html><body><div class="x"><p>hi</p></div></body></html>`, `<div class="x">`},
		{`<html><body><img src="a.png" alt="A"></body></html>`, `<img src="a.png" alt="A">`},
		{`<html><body><p class="a">1</p><p class="b">2</p></body></html>`, `<p class="b">2</p>`},
	}) {
		rf := invoke_str({"fmt", "--from", "html", "--to", "html", "--with-attrs"}, tc.src); defer run_out_destroy(&rf)
		testing.expectf(t, rf.code == 0 && strings.contains(rf.stdout, tc.want), "src=%q code=%d out=%q err=%q want %q", tc.src, rf.code, rf.stdout, rf.stderr, tc.want)
	}

	// Fragment materialization spells attributed and void elements without a doctype.
	rfr := invoke_str({"fmt", "--from", "html:fragment", "--to", "html:fragment", "--with-attrs"}, `<p class="x">hi</p><img src="a.png">`); defer run_out_destroy(&rfr)
	testing.expect_value(t, rfr.code, 0)
	testing.expect_value(t, rfr.stdout, "<p class=\"x\">hi</p>\n<img src=\"a.png\">\n")

	// A void element with content members has no HTML spelling and is refused deliberately.
	rv := invoke_str({"--from", "json", "--to", "html", "."}, `{"br":{"@class":"x","#text":"hi"}}`); defer run_out_destroy(&rv)
	testing.expect_value(t, rv.code, 5)
	testing.expect(t, strings.contains(rv.stderr, "cannot be spelled"), rv.stderr)
}
