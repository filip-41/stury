package query_test

import "core:strings"
import "core:testing"
import "stury:lib/base/peg"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(private = "file")
must_compile_peg :: proc(t: ^testing.T, grammar: string, loc := #caller_location) -> ^peg.Program {
	prog, err, ok := peg.compile(grammar, context.allocator)
	if !ok {
		defer peg.error_destroy(&err, context.allocator)
		testing.expectf(t, false, "PEG compile failed at %d:%d: %s", err.line, err.col, err.message, loc = loc)
		return nil
	}
	return prog
}

@(test)
peg_scalar_coercions_and_constants :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	grammar := `
		%skip := [ \t\r\n]+
		doc   <- {
			tag     = 'record',
			ver     = 7,
			ratio   = 2.5,
			whole_f = 3.0,
			ok_c    = true,
			no_c    = false,
			nil_c   = null,
			empty_c = '',
			s:      str_tok,
			i_pos:  int_tok,
			i_neg:  int_tok,
			f_sci:  flt_tok,
			b1:     bool_tok,
			b2:     bool_tok,
			b3:     bool_tok,
			b4:     bool_tok,
			b5:     bool_tok,
			b6:     bool_tok,
			n1:     null_tok,
			n2:     null_tok,
			n3:     null_tok,
			n4:     null_tok,
			opt_present: ('P' [0-9]+ :str)?,
			opt_absent:  ('Q' [0-9]+ :str)?
		}
		str_tok  := [a-z]+ :str
		int_tok  := [+-]? [0-9]+ :int
		flt_tok  := [+-]? [0-9]+ ('.' [0-9]+)? ([eE] [+-]? [0-9]+)? :float
		bool_tok := [a-zA-Z]+ :bool
		null_tok := ([a-zA-Z]+ / '~') :null
	`
	prog := must_compile_peg(t, grammar)
	defer peg.destroy_program(prog)

	scratch: peg.Scratch
	defer peg.scratch_destroy(&scratch)

	input := "hello +42 -17 -3.5e2 true FALSE On Off YES no null NIL None ~ P99"
	val, res, st := query.peg_parse_to_document(h, prog, &scratch, input, prog.entry_rule)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect_value(t, res.status, peg.Status.Ok)
	defer query.release(h, val)

	// Verify document layout, root_close, and raw_span exclusion of trailing pool.
	doc, root_at, dok := query.value_origin_doc(val)
	testing.expect(t, dok && doc != nil && root_at == tape.ROOT)
	testing.expect_value(t, doc.format, &query.PEG_FORMAT)
	testing.expect_value(t, doc.root_close, u64(len(input)))
	testing.expect(t, len(doc.src) > len(input))
	rlo, rhi, rok := tape.node_raw_span(doc, tape.ROOT)
	testing.expect(t, rok && rlo == 0 && rhi == u64(len(input)))
	testing.expect_value(t, string(doc.src[rlo:rhi]), input)

	// Verify scalar coercions via `query.member`, `tape.node_text`, and `tape.node_number`.
	check_str :: proc(t: ^testing.T, h: ^query.Heap, obj: query.Value, key, want: string, is_const: bool, loc := #caller_location) {
		v, s := query.member(h, obj, key)
		testing.expect_value(t, s, query.Status.Ok, loc = loc)
		defer query.release(h, v)
		testing.expect_value(t, query.type_of(v), query.Type.String, loc = loc)
		testing.expect_value(t, query.text_of(v), want, loc = loc)
		d, at, ok_d := query.value_origin_doc(v)
		testing.expect(t, ok_d, loc = loc)
		buf: [64]u8
		txt, tok := tape.node_text(d, at, buf[:])
		testing.expect(t, tok && txt == want, loc = loc)
		_, has_place := query.value_place(h, v)
		testing.expect_value(t, has_place, !is_const, loc = loc)
	}
	check_int :: proc(t: ^testing.T, h: ^query.Heap, obj: query.Value, key: string, want: i64, is_const: bool, loc := #caller_location) {
		v, s := query.member(h, obj, key)
		testing.expect_value(t, s, query.Status.Ok, loc = loc)
		defer query.release(h, v)
		testing.expect_value(t, query.type_of(v), query.Type.Number, loc = loc)
		got, iok := query.as_i64(v)
		testing.expect(t, iok && got == want, loc = loc)
		d, at, ok_d := query.value_origin_doc(v)
		testing.expect(t, ok_d, loc = loc)
		num, nok := tape.node_number(d, at)
		testing.expect(t, nok && num.kind == .Int && i64(num.bits) == want, loc = loc)
		_, has_place := query.value_place(h, v)
		testing.expect_value(t, has_place, !is_const, loc = loc)
	}
	check_float :: proc(t: ^testing.T, h: ^query.Heap, obj: query.Value, key: string, want: f64, is_const: bool, loc := #caller_location) {
		v, s := query.member(h, obj, key)
		testing.expect_value(t, s, query.Status.Ok, loc = loc)
		defer query.release(h, v)
		testing.expect_value(t, query.type_of(v), query.Type.Number, loc = loc)
		testing.expect_value(t, query.as_f64(v), want, loc = loc)
		d, at, ok_d := query.value_origin_doc(v)
		testing.expect(t, ok_d, loc = loc)
		num, nok := tape.node_number(d, at)
		testing.expect(t, nok && num.kind == .Float && (transmute(f64)num.bits) == want, loc = loc)
		_, has_place := query.value_place(h, v)
		testing.expect_value(t, has_place, !is_const, loc = loc)
	}
	check_bool :: proc(t: ^testing.T, h: ^query.Heap, obj: query.Value, key: string, want: bool, is_const: bool, loc := #caller_location) {
		v, s := query.member(h, obj, key)
		testing.expect_value(t, s, query.Status.Ok, loc = loc)
		defer query.release(h, v)
		want_t := query.Type.True if want else query.Type.False
		testing.expect_value(t, query.type_of(v), want_t, loc = loc)
		_, has_place := query.value_place(h, v)
		testing.expect_value(t, has_place, !is_const, loc = loc)
	}
	check_null :: proc(t: ^testing.T, h: ^query.Heap, obj: query.Value, key: string, is_const: bool, loc := #caller_location) {
		v, s := query.member(h, obj, key)
		testing.expect_value(t, s, query.Status.Ok, loc = loc)
		defer query.release(h, v)
		testing.expect_value(t, query.type_of(v), query.Type.Null, loc = loc)
		_, has_place := query.value_place(h, v)
		testing.expect_value(t, has_place, !is_const, loc = loc)
	}

	check_str(t, h, val, "tag", "record", is_const = true)
	check_str(t, h, val, "empty_c", "", is_const = true)
	check_int(t, h, val, "ver", 7, is_const = true)
	check_float(t, h, val, "ratio", 2.5, is_const = true)
	check_float(t, h, val, "whole_f", 3.0, is_const = true)
	check_bool(t, h, val, "ok_c", true, is_const = true)
	check_bool(t, h, val, "no_c", false, is_const = true)
	check_null(t, h, val, "nil_c", is_const = true)

	check_str(t, h, val, "s", "hello", is_const = false)
	check_int(t, h, val, "i_pos", 42, is_const = false)
	check_int(t, h, val, "i_neg", -17, is_const = false)
	check_float(t, h, val, "f_sci", -350.0, is_const = false)
	check_bool(t, h, val, "b1", true, is_const = false)
	check_bool(t, h, val, "b2", false, is_const = false)
	check_bool(t, h, val, "b3", true, is_const = false)
	check_bool(t, h, val, "b4", false, is_const = false)
	check_bool(t, h, val, "b5", true, is_const = false)
	check_bool(t, h, val, "b6", false, is_const = false)
	check_null(t, h, val, "n1", is_const = false)
	check_null(t, h, val, "n2", is_const = false)
	check_null(t, h, val, "n3", is_const = false)
	check_null(t, h, val, "n4", is_const = false)
	check_str(t, h, val, "opt_present", "P99", is_const = false)

	// Optional field that did not match MUST be omitted (`ABSENT`).
	opt_abs, opt_st := query.member(h, val, "opt_absent")
	testing.expect_value(t, opt_st, query.Status.Ok)
	testing.expect_value(t, opt_abs.kind, query.Kind.Absent)
	testing.expect(t, !query.has_member(h, val, "opt_absent"))

	// JSON serialization of `+42` normalizes to valid JSON `42` (no leading `+`), while `-3.5e2` preserves valid JSON spelling.
	j := as_json(h, val)
	testing.expectf(t, strings.contains(j, `"i_pos":42`), "expected valid JSON int without '+', got: %s", j)
	testing.expectf(t, strings.contains(j, `"f_sci":-3.5e2`), "expected -3.5e2 in JSON, got: %s", j)
}

@(test)
peg_nested_nginx_and_sexpr_with_places_and_origin :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// 1. Nginx-like nested blocks and directives with constant tags + exact line/col places + origin propagation.
	nginx_grammar := `
		%skip     := ([ \t\r\n] / '#' [^\n]*)+
		file      <- @[ stmt* ] !.
		stmt      <- block / directive
		block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
		directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
		ident     := [a-zA-Z_][a-zA-Z0-9_-]*
		arg       <- num / bool_kw / quoted / bare
		num       := [0-9]+ ![^ \t\r\n;{}#"] :int
		bool_kw   := ('on' / 'off') ![^ \t\r\n;{}#"] :bool
		quoted    := '"' <~r/(?:[^"\\]|\\.)*/> '"'
		bare      := [^ \t\r\n;{}#"]+
	`
	nginx := must_compile_peg(t, nginx_grammar)
	defer peg.destroy_program(nginx)

	scratch: peg.Scratch
	defer peg.scratch_destroy(&scratch)

	conf := "server {\n  listen 80;\n  location /api {\n    gzip on;\n    proxy_pass \"http://up\";\n  }\n}\n"

	// Without origin.
	root, res, st := query.peg_parse_to_document(h, nginx, &scratch, conf, nginx.entry_rule)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect_value(t, res.status, peg.Status.Ok)
	defer query.release(h, root)

	testing.expect_value(t, query.length_of(h, root), 1)
	srv, s1 := query.element(h, root, 0)
	testing.expect_value(t, s1, query.Status.Ok)
	defer query.release(h, srv)

	// Container place on `server { ... }` is line 1, col 1, byte 0.
	srv_pl, srv_ok := query.value_place(h, srv)
	testing.expect(t, srv_ok && srv_pl.byte == 0 && srv_pl.line == 1 && srv_pl.col == 1)

	// Constant field `kind = 'block'` has NO source place.
	kind_v, sk := query.member(h, srv, "kind")
	testing.expect_value(t, sk, query.Status.Ok)
	defer query.release(h, kind_v)
	testing.expect_value(t, query.text_of(kind_v), "block")
	_, kind_has_place := query.value_place(h, kind_v)
	testing.expect(t, !kind_has_place)

	// Navigate to `location /api` -> `proxy_pass "http://up";`.
	srv_body, sb := query.member(h, srv, "body")
	testing.expect_value(t, sb, query.Status.Ok)
	defer query.release(h, srv_body)
	testing.expect_value(t, query.length_of(h, srv_body), 2)

	loc_blk, sl := query.element(h, srv_body, 1)
	testing.expect_value(t, sl, query.Status.Ok)
	defer query.release(h, loc_blk)
	loc_pl, loc_ok := query.value_place(h, loc_blk)
	testing.expect(t, loc_ok && loc_pl.line == 3 && loc_pl.col == 3)

	loc_body, slb := query.member(h, loc_blk, "body")
	testing.expect_value(t, slb, query.Status.Ok)
	defer query.release(h, loc_body)

	gzip_dir, sg := query.element(h, loc_body, 0)
	testing.expect_value(t, sg, query.Status.Ok)
	defer query.release(h, gzip_dir)
	gzip_args, sga := query.member(h, gzip_dir, "args")
	testing.expect_value(t, sga, query.Status.Ok)
	defer query.release(h, gzip_args)
	gzip_on, sgo := query.element(h, gzip_args, 0)
	testing.expect_value(t, sgo, query.Status.Ok)
	defer query.release(h, gzip_on)
	testing.expect_value(t, query.type_of(gzip_on), query.Type.True)
	on_pl, on_ok := query.value_place(h, gzip_on)
	testing.expect(t, on_ok && on_pl.line == 4 && on_pl.col == 10)

	pp_dir, sp := query.element(h, loc_body, 1)
	testing.expect_value(t, sp, query.Status.Ok)
	defer query.release(h, pp_dir)
	pp_pl, pp_ok := query.value_place(h, pp_dir)
	testing.expect(t, pp_ok && pp_pl.line == 5 && pp_pl.col == 5)

	// Origin propagation: offset document as if embedded at byte 100, line 10 (0-based 9), col 5 (0-based 4).
	orig := tape.Origin{byte = 100, line = 9, col = 4}
	root_o, res_o, st_o := query.peg_parse_to_document(h, nginx, &scratch, conf, nginx.entry_rule, origin = orig)
	testing.expect_value(t, st_o, query.Status.Ok)
	testing.expect_value(t, res_o.status, peg.Status.Ok)
	defer query.release(h, root_o)

	srv_o, _ := query.element(h, root_o, 0)
	defer query.release(h, srv_o)
	srv_opl, srv_ook := query.value_place(h, srv_o)
	// First line shifts by origin.col; subsequent lines only shift by origin.line and origin.byte.
	testing.expect(t, srv_ook && srv_opl.byte == 100 && srv_opl.line == 10 && srv_opl.col == 5)

	srv_obody, _ := query.member(h, srv_o, "body")
	defer query.release(h, srv_obody)
	listen_o, _ := query.element(h, srv_obody, 0)
	defer query.release(h, listen_o)
	listen_opl, listen_ook := query.value_place(h, listen_o)
	testing.expect(t, listen_ook && listen_opl.byte == 100 + 11 && listen_opl.line == 11 && listen_opl.col == 3)

	// 2. Recursive S-expressions.
	sexp_grammar := `
		%skip := ([ \t\r\n] / ';' [^\n]*)+
		expr  <- list / num / sym
		list  <- '(' @[ expr* ] ')'
		num   := '-'? [0-9]+ ('.' [0-9]+)? :float
		sym   := [^() \t\r\n;]+
	`
	sexp := must_compile_peg(t, sexp_grammar)
	defer peg.destroy_program(sexp)

	sexp_val, sres, sst := query.peg_parse_to_document(h, sexp, &scratch, "(+ 10 (* 3 4))", sexp.entry_rule)
	testing.expect_value(t, sst, query.Status.Ok)
	testing.expect_value(t, sres.status, peg.Status.Ok)
	defer query.release(h, sexp_val)
	testing.expect_value(t, as_json(h, sexp_val), `["+",10,["*",3,4]]`)
}

@(test)
peg_partial_full_custom_rule_and_empty_events :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	grammar := `
		%skip  := [ \t]+
		main   <- { k: ident '=' v: num }
		ident  := [a-z]+
		num    := [0-9]+ :int
		_quiet := [a-z]+
	`
	prog := must_compile_peg(t, grammar)
	defer peg.destroy_program(prog)

	scratch: peg.Scratch
	defer peg.scratch_destroy(&scratch)

	// Full match rejects trailing garbage; partial match succeeds with exact end_pos.
	v_fail, r_fail, st_fail := query.peg_parse_to_document(h, prog, &scratch, "foo=123 trailing", prog.entry_rule, partial = false)
	testing.expect_value(t, st_fail, query.Status.Ok)
	testing.expect_value(t, r_fail.status, peg.Status.No_Match)
	testing.expect_value(t, v_fail.kind, query.Kind.Absent)

	v_part, r_part, st_part := query.peg_parse_to_document(h, prog, &scratch, "foo=123 trailing", prog.entry_rule, partial = true)
	testing.expect_value(t, st_part, query.Status.Ok)
	testing.expect_value(t, r_part.status, peg.Status.Ok)
	testing.expect_value(t, r_part.end_pos, 7)
	defer query.release(h, v_part)
	testing.expect_value(t, as_json(h, v_part), `{"k":"foo","v":123}`)
	pdoc, _, pdok := query.value_origin_doc(v_part)
	testing.expect(t, pdok && pdoc.root_close == 7)
	plo, phi, prok := tape.node_raw_span(pdoc, tape.ROOT)
	testing.expect(t, prok && string(pdoc.src[plo:phi]) == "foo=123")

	// Partial match over large trailing tail copies only matched prefix (O(matched), not O(input)).
	{
		tail_in := strings.concatenate({"foo=123 ", strings.repeat("x", 4096, context.temp_allocator)}, context.temp_allocator)
		v_big, r_big, st_big := query.peg_parse_to_document(h, prog, &scratch, tail_in, prog.entry_rule, partial = true)
		testing.expect_value(t, st_big, query.Status.Ok)
		testing.expect_value(t, r_big.status, peg.Status.Ok)
		testing.expect_value(t, r_big.end_pos, 7)
		defer query.release(h, v_big)
		bdoc, _, bdok := query.value_origin_doc(v_big)
		testing.expect(t, bdok && bdoc.root_close == 7 && len(bdoc.src) < 64)
		blo, bhi, brok := tape.node_raw_span(bdoc, tape.ROOT)
		testing.expect(t, brok && string(bdoc.src[blo:bhi]) == "foo=123")
	}

	// Custom `rule_id` (`num`) at non-zero start offset in partial mode.
	// Copies ONLY the matched slice (`doc.root_close == end_pos - start`) while preserving exact input place.
	num_id, found_num := peg.find_rule(prog, "num")
	testing.expect(t, found_num)
	v_num, r_num, st_num := query.peg_parse_to_document(h, prog, &scratch, "xx 9876 yy", num_id, partial = true, start = 3)
	testing.expect_value(t, st_num, query.Status.Ok)
	testing.expect_value(t, r_num.status, peg.Status.Ok)
	testing.expect_value(t, r_num.end_pos, 7)
	defer query.release(h, v_num)
	n_val, nok := query.as_i64(v_num)
	testing.expect(t, nok && n_val == 9876)
	n_pl, np_ok := query.value_place(h, v_num)
	testing.expect(t, np_ok && n_pl.byte == 3 && n_pl.line == 1 && n_pl.col == 4)
	ndoc, _, ndok := query.value_origin_doc(v_num)
	testing.expect(t, ndok && ndoc.root_close == 4 && len(ndoc.src) == 4)
	nlo, nhi, nrok := tape.node_raw_span(ndoc, tape.ROOT)
	testing.expect(t, nrok && string(ndoc.src[nlo:nhi]) == "9876")

	// Partial match at large non-zero `start` offset copies O(matched) (not O(start + matched)) and folds multi-line origin.
	{
		pfx := strings.repeat("a", 4096)
		defer delete(pfx)
		mid_in := strings.concatenate({pfx, "\n  foo=42 trailing"})
		defer delete(mid_in)
		start_off := len(pfx) + 3 // points at "foo=42" on line 2, col 3
		v_mid, r_mid, st_mid := query.peg_parse_to_document(h, prog, &scratch, mid_in, prog.entry_rule, partial = true, start = start_off, origin = tape.Origin{byte = 10, line = 5, col = 4})
		testing.expect_value(t, st_mid, query.Status.Ok)
		testing.expect_value(t, r_mid.status, peg.Status.Ok)
		testing.expect_value(t, r_mid.end_pos, start_off + 6)
		defer query.release(h, v_mid)
		testing.expect_value(t, as_json(h, v_mid), `{"k":"foo","v":42}`)
		mdoc, _, mdok := query.value_origin_doc(v_mid)
		testing.expect(t, mdok && mdoc.root_close == 6 && len(mdoc.src) < 64)
		mlo, mhi, mrok := tape.node_raw_span(mdoc, tape.ROOT)
		testing.expect(t, mrok && string(mdoc.src[mlo:mhi]) == "foo=42")
		v_field, _ := query.member(h, v_mid, "v")
		defer query.release(h, v_field)
		v_pl, v_pok := query.value_place(h, v_field)
		// Origin was line 6 (0-based 5); prefix added 1 newline -> line 7; "  foo=" is 6 bytes -> "42" is col 7.
		testing.expect(t, v_pok && v_pl.byte == u64(10 + start_off + 4) && v_pl.line == 7 && v_pl.col == 7)
	}

	// Silent rule emits zero events -> materializes as single `.String` token `[start..end_pos)`.
	quiet_id, found_quiet := peg.find_rule(prog, "_quiet")
	testing.expect(t, found_quiet)
	v_q, r_q, st_q := query.peg_parse_to_document(h, prog, &scratch, "abc123", quiet_id, partial = true)
	testing.expect_value(t, st_q, query.Status.Ok)
	testing.expect_value(t, r_q.status, peg.Status.Ok)
	testing.expect_value(t, r_q.end_pos, 3)
	defer query.release(h, v_q)
	testing.expect_value(t, query.type_of(v_q), query.Type.String)
	testing.expect_value(t, query.text_of(v_q), "abc")
	q_pl, qp_ok := query.value_place(h, v_q)
	testing.expect(t, qp_ok && q_pl.byte == 0 && q_pl.line == 1 && q_pl.col == 1)
	qdoc, _, qdok := query.value_origin_doc(v_q)
	testing.expect(t, qdok && qdoc.root_close == 3 && len(qdoc.src) == 3)
	qlo, qhi, qrok := tape.node_raw_span(qdoc, tape.ROOT)
	testing.expect(t, qrok && string(qdoc.src[qlo:qhi]) == "abc")

	// Empty input (`N == 0`, `doc.root_close == 0`) with matched empty array + constant tag:
	// root has valid place `{0, 1, 1}`, constant field has NO place, and `node_raw_span(ROOT)` is empty `""`.
	empty_prog := must_compile_peg(t, `doc <- { kind = 'empty', items: @[ [a-z]* ] }`)
	defer peg.destroy_program(empty_prog)
	v_empty, r_empty, st_empty := query.peg_parse_to_document(h, empty_prog, &scratch, "", empty_prog.entry_rule)
	testing.expect_value(t, st_empty, query.Status.Ok)
	testing.expect_value(t, r_empty.status, peg.Status.Ok)
	defer query.release(h, v_empty)
	ed, _, edok := query.value_origin_doc(v_empty)
	testing.expect(t, edok && ed.root_close == 0)
	elo, ehi, erok := tape.node_raw_span(ed, tape.ROOT)
	testing.expect(t, erok && elo == 0 && ehi == 0)
	e_pl, e_ok := query.value_place(h, v_empty)
	testing.expect(t, e_ok && e_pl.byte == 0 && e_pl.line == 1 && e_pl.col == 1)
	ek_v, _ := query.member(h, v_empty, "kind")
	defer query.release(h, ek_v)
	testing.expect_value(t, query.text_of(ek_v), "empty")
	_, ek_has_place := query.value_place(h, ek_v)
	testing.expect(t, !ek_has_place)

	// Invalid rule returns `.Invalid_Rule` with `.Ok` query status.
	v_inv, r_inv, st_inv := query.peg_parse_to_document(h, prog, &scratch, "abc", u16(999))
	testing.expect_value(t, st_inv, query.Status.Ok)
	testing.expect_value(t, r_inv.status, peg.Status.Invalid_Rule)
	testing.expect_value(t, v_inv.kind, query.Kind.Absent)
}

@(test)
peg_budgets_steps_oom_depth_nodes_and_cancel :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Step_Budget exhaustion and deduction.
	{
		x: Test_Heap
		heap_start(&x)
		defer heap_done(t, &x)
		h := &x.h

		prog := must_compile_peg(t, `doc <- @[ item+ ] !. ; item := [a-z]+ ','?`)
		defer peg.destroy_program(prog)
		scratch: peg.Scratch
		defer peg.scratch_destroy(&scratch)

		// Exhausted budget fails immediately.
		sb_zero := query.step_budget_init(1, nil)
		query.step_budget_spend(&sb_zero, 1)
		_, r0, s0 := query.peg_parse_to_document(h, prog, &scratch, "a,b,c", prog.entry_rule, budget = &sb_zero)
		testing.expect_value(t, s0, query.Status.Error)
		testing.expect_value(t, r0.status, peg.Status.Steps_Limit)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
		testing.expect_value(t, h.err.budget, tape.Budget_Kind.Steps)
		query.clear_error(h)

		// Tight step budget aborts mid-run and deducts spent steps.
		long_in := strings.repeat("abc,", 200, context.temp_allocator)
		sb_tight := query.step_budget_init(50, nil)
		_, rt, st := query.peg_parse_to_document(h, prog, &scratch, long_in, prog.entry_rule, budget = &sb_tight)
		testing.expect_value(t, st, query.Status.Error)
		testing.expect_value(t, rt.status, peg.Status.Steps_Limit)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
		testing.expect_value(t, h.err.budget, tape.Budget_Kind.Steps)
		rem, limited := query.step_budget_remaining(&sb_tight)
		testing.expect(t, limited && rem == 0)
		query.clear_error(h)

		// Generous budget succeeds and deducts steps.
		sb_ok := query.step_budget_init(100_000, nil)
		r_ok, m_st := query.peg_match_full(h, prog, &scratch, "a,b,c", prog.entry_rule, emit = false, budget = &sb_ok)
		testing.expect_value(t, m_st, query.Status.Ok)
		testing.expect_value(t, r_ok.status, peg.Status.Ok)
		rem2, _ := query.step_budget_remaining(&sb_ok)
		testing.expect(t, rem2 < 100_000)
	}

	// 2. Atomic cancel flag aborts immediately.
	{
		x: Test_Heap
		heap_start(&x)
		defer heap_done(t, &x)
		h := &x.h

		prog := must_compile_peg(t, `doc <- [a-z]+`)
		defer peg.destroy_program(prog)
		scratch: peg.Scratch
		defer peg.scratch_destroy(&scratch)

		cancel_flag: u32 = 1
		sb := query.step_budget_init(0, &cancel_flag)
		r, st := query.peg_match_full(h, prog, &scratch, "hello", prog.entry_rule, emit = false, budget = &sb)
		testing.expect_value(t, st, query.Status.Error)
		testing.expect_value(t, r.status, peg.Status.Cancelled)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
		testing.expect_value(t, h.err.budget, tape.Budget_Kind.Steps)
		query.clear_error(h)
	}

	// 3. Depth limit (both recursive VM depth and non-recursive container depth).
	{
		x: Test_Heap
		heap_start(&x)
		defer heap_done(t, &x)
		h := &x.h
		h.depth = 3

		rec_prog := must_compile_peg(t, `e <- '(' @[ e ] ')' / 'x'`)
		defer peg.destroy_program(rec_prog)
		scratch: peg.Scratch
		defer peg.scratch_destroy(&scratch)

		_, rd, sd := query.peg_parse_to_document(h, rec_prog, &scratch, "(((((x)))))", rec_prog.entry_rule)
		testing.expect_value(t, sd, query.Status.Error)
		testing.expect_value(t, rd.status, peg.Status.Depth_Limit)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Depth)
		query.clear_error(h)

		// Non-recursive 4-level nested containers hit materializer depth_limit == 3.
		flat_prog := must_compile_peg(t, `doc <- @[ @[ @[ @[ 'x' ] ] ] ]`)
		defer peg.destroy_program(flat_prog)
		_, _, sf := query.peg_parse_to_document(h, flat_prog, &scratch, "x", flat_prog.entry_rule)
		testing.expect_value(t, sf, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Depth)
		query.clear_error(h)
	}

	// 4. Node cap (`max_nodes`).
	{
		x: Test_Heap
		heap_start(&x)
		defer heap_done(t, &x)
		h := &x.h

		prog := must_compile_peg(t, `doc <- @[ item+ ] !. ; item := [a-z]`)
		defer peg.destroy_program(prog)
		scratch: peg.Scratch
		defer peg.scratch_destroy(&scratch)

		// "abcd" -> 1 array + 4 scalars = 5 nodes; cap 4 fails with .Budget (.Nodes).
		_, _, s_cap := query.peg_parse_to_document(h, prog, &scratch, "abcd", prog.entry_rule, max_nodes = 4)
		testing.expect_value(t, s_cap, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
		testing.expect_value(t, h.err.budget, tape.Budget_Kind.Nodes)
		query.clear_error(h)

		// Cap 5 succeeds.
		v5, r5, s5 := query.peg_parse_to_document(h, prog, &scratch, "abcd", prog.entry_rule, max_nodes = 5)
		testing.expect_value(t, s5, query.Status.Ok)
		testing.expect_value(t, r5.status, peg.Status.Ok)
		query.release(h, v5)
	}

	// 5. Heap.limit OOM at every materialization point returns `.Memory` with zero leaks.
	{
		x: Test_Heap
		heap_start(&x)
		defer heap_done(t, &x)
		h := &x.h

		prog := must_compile_peg(t, `doc <- { kind = 'item', items: @[ word+ ] } ; word := [a-z]+ ' '?`)
		defer peg.destroy_program(prog)

		scratch: peg.Scratch
		testing.expect(t, peg.scratch_init(&scratch, context.allocator))
		defer peg.scratch_destroy(&scratch)

		input := strings.repeat("word ", 64, context.temp_allocator)

		// Sweep tight heap limits from 1 byte up to 16 KiB to cover every allocation failure path cleanly.
		hit_oom := false
		hit_ok := false
		for lim := u64(1); lim <= 16384; lim = lim * 2 {
			h.limit = h.used + lim
			v, _, st := query.peg_parse_to_document(h, prog, &scratch, input, prog.entry_rule, origin = tape.Origin{byte = 10, line = 1, col = 2})
			if st == .Ok {
				hit_ok = true
				query.release(h, v)
				break
			}
			hit_oom = true
			testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
			query.clear_error(h)
			testing.expect_value(t, query.heap_live(h), u64(0))
		}
		h.limit = 0
		testing.expect(t, hit_oom && hit_ok)
		testing.expect_value(t, query.heap_live(h), u64(0))
	}

	// 6. `peg_limits` scales `max_memo_bytes` to `min(DEFAULT_MEMO_BYTES, remaining_heap / 4)`.
	{
		x: Test_Heap
		heap_start(&x)
		defer heap_done(t, &x)
		h := &x.h
		h.limit = h.used + 40_000
		lim := query.peg_limits(h, nil)
		testing.expect_value(t, lim.max_memo_bytes, 10_000)

		h.limit = h.used + 3 // rem_heap / 4 == 0 -> memo disabled
		lim_full := query.peg_limits(h, nil)
		testing.expect_value(t, lim_full.max_memo_bytes, -1)
	}
}

@(test)
embed_scan_sq_peg_balanced_and_raw_delimiters :: proc(t: ^testing.T) {
	util.deadline(t)
	Case :: struct {
		src, want_body: string,
	}
	cases := [?]Case{
		// Basic balanced `~peg{ ... }` inside `~sq{ ... }`.
		{
			`~sq{ let g = ~peg{ a <- { x: [a-z]+ } }; parse(s, g) }`,
			` let g = ~peg{ a <- { x: [a-z]+ } }; parse(s, g) `,
		},
		// Unmatched `{` / `}` inside `'...'` (with `''` and `\'`), `"..."` (with `\"` and `\\`), char classes, comments, and `~r/.../`.
		{
			`~sq{ ~peg{ a <- 'it''s }' '\'' "a\"}" [}] [\]}] [^\]{}] [\\] # } comment` + "\n" + ` ~r/a\/}[/}][]/][^]/][[:alpha:]/]+/ims } }`,
			" ~peg{ a <- 'it''s }' '\\'' \"a\\\"}\" [}] [\\]}] [^\\]{}] [\\\\] # } comment\n ~r/a\\/}[/}][]/][^]/][[:alpha:]/]+/ims } ",
		},
		// Escaped quote `\'` inside `'...'` followed by `'}'` inside `~sq{ ~peg{ ... } }`.
		{
			`~sq{ ~peg{ r <- '\''; b <- '}' } }`,
			` ~peg{ r <- '\''; b <- '}' } `,
		},
		// POSIX character class `[:alpha:]` inside `~r/.../` containing `/`.
		{
			`~sq{ ~peg{ r <- ~r/[[:alpha:]/]+/; b <- '}' } }`,
			` ~peg{ r <- ~r/[[:alpha:]/]+/; b <- '}' } `,
		},
		// Empty char class `[]` closes at the first `]` (matching `peg/parse.odin`).
		{
			`~sq{ ~peg{ a <- [] } }`,
			` ~peg{ a <- [] } `,
		},
		// Array constructor `@[ ... ]` containing `{ ... }` and char class `[}]` inside balanced `~peg{ ... }`.
		{
			`~sq{ ~peg{ file <- @[ { k: [}] } ] } }`,
			` ~peg{ file <- @[ { k: [}] } ] } `,
		},
		// Repeat quantifier `{1,3}` inside balanced `~peg{ ... }`.
		{
			`~sq{ ~peg{ id := [a-z]{1,3} } }`,
			` ~peg{ id := [a-z]{1,3} } `,
		},
		// Raw `#`-delimited `~peg#{ ... }#` hiding unmatched braces, quotes, classes, and comments.
		{
			`~sq{ let nginx = ~peg#{ block <- { '{' '}' '"' "'" '[' } }#; parse(raw(input), nginx) }`,
			` let nginx = ~peg#{ block <- { '{' '}' '"' "'" '[' } }#; parse(raw(input), nginx) `,
		},
		// Multi-hash raw delimiter `~peg##{ ... }##` containing literal `}#`.
		{
			`~sq{ ~peg##{ a <- '}#' '}' }## }`,
			` ~peg##{ a <- '}#' '}' }## `,
		},
		// `~peg` not followed by `{` or `#+{` is not treated as a PEG literal.
		{
			`~sq{ let x = 1; ~pegs }`,
			` let x = 1; ~pegs `,
		},
	}
	for c in cases {
		res, matched := query.scan_embed_raw(transmute([]u8)c.src, "sq", 3, false)
		testing.expectf(t, matched, "src=%q not matched", c.src)
		testing.expectf(t, res.err == .None, "src=%q err=%v", c.src, res.err)
		testing.expectf(t, c.src[res.body_lo:res.body_hi] == c.want_body, "src=%q body=%q want=%q", c.src, c.src[res.body_lo:res.body_hi], c.want_body)
		testing.expectf(t, res.end_pos == len(c.src), "src=%q end=%d want=%d", c.src, res.end_pos, len(c.src))
	}

	// Unterminated `~peg{...}` and `~peg#{...}#` inside `~sq{...}` report `.Unterminated`.
	bad := [?]string{
		`~sq{ ~peg{ a <- 'unterminated } }`,
		`~sq{ ~peg{ a <- "unterminated } }`,
		`~sq{ ~peg{ a <- [unterminated } }`,
		`~sq{ ~peg{ a <- ~r/unterminated } }`,
		`~sq{ ~peg{ a <- { x: 'ok' } }`,
		`~sq{ ~peg#{ a <- '}' } }`,
		`~sq{ ~peg##{ a <- '}#' }# }`,
	}
	for s in bad {
		res, matched := query.scan_embed_raw(transmute([]u8)s, "sq", 3, false)
		testing.expectf(t, matched, "src=%q not matched", s)
		testing.expectf(t, res.err == .Unterminated, "src=%q err=%v", s, res.err)
	}

	// Direct `query.scan_peg_literal` regression checks.
	{
		s := `~peg{ r <- '\''; b <- '}' }`
		blo, bhi, end, _, err_msg, ok := query.scan_peg_literal(s, 0)
		testing.expect(t, ok && err_msg == "" && end == len(s))
		testing.expect_value(t, s[blo:bhi], ` r <- '\''; b <- '}' `)
	}
	{
		s := `~peg{ r <- ~r/[[:alpha:]/]+/; b <- '}' }`
		blo, bhi, end, _, err_msg, ok := query.scan_peg_literal(s, 0)
		testing.expect(t, ok && err_msg == "" && end == len(s))
		testing.expect_value(t, s[blo:bhi], ` r <- ~r/[[:alpha:]/]+/; b <- '}' `)
	}
	// Delegated `peg.scan_regex_literal`: `(?#...)` comments containing `/` or `}` and `&&[...]` nested classes.
	{
		s := `~sq{ ~peg{ r <- ~r/(?# / } )a[a-z&&[^/}] ]+/i; b <- '}' } }`
		res, matched := query.scan_embed_raw(transmute([]u8)s, "sq", 3, false)
		testing.expect(t, matched && res.err == .None && res.end_pos == len(s))
		testing.expect_value(t, s[res.body_lo:res.body_hi], ` ~peg{ r <- ~r/(?# / } )a[a-z&&[^/}] ]+/i; b <- '}' } `)
	}
	{
		s := `~peg{ r <- ~r/(?#unclosed/; b <- '}' }`
		_, _, _, _, err_msg, ok := query.scan_peg_literal(s, 0)
		testing.expect(t, ok && err_msg != "")
	}
}

@(test)
peg_number_spelling_and_built_deep :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	grammar := `
		%skip := [ \t\r\n]+
		doc   <- {
			c_int = 7,
			c_flt = 2.5,
			c_whole = 3.0,
			c_flt2 = 2.5,
			sci: flt_tok,
			dec: flt_tok,
			whole: flt_tok,
			i_pos: int_tok,
		}
		int_tok := [+-]? [0-9]+ :int
		flt_tok := [+-]? [0-9]+ ('.' [0-9]+)? ([eE] [+-]? [0-9]+)? :float
	`
	prog := must_compile_peg(t, grammar)
	defer peg.destroy_program(prog)

	scratch: peg.Scratch
	defer peg.scratch_destroy(&scratch)

	val, res, st := query.peg_parse_to_document(h, prog, &scratch, "-3.5e2 0.75 1.0 +42", prog.entry_rule)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect_value(t, res.status, peg.Status.Ok)
	defer query.release(h, val)

	check_form :: proc(t: ^testing.T, h: ^query.Heap, obj: query.Value, key: string, want_int, want_frac: u8, want_exp: bool, want_f64: f64, loc := #caller_location) {
		v, ms := query.member(h, obj, key)
		testing.expect_value(t, ms, query.Status.Ok, loc = loc)
		defer query.release(h, v)
		d, at, dok := query.value_origin_doc(v)
		testing.expect(t, dok, loc = loc)
		form, fok := tape.number_form(d, at)
		testing.expect(t, fok, loc = loc)
		testing.expect_value(t, form.int_digits, want_int, loc = loc)
		testing.expect_value(t, form.frac_digits, want_frac, loc = loc)
		testing.expect_value(t, form.exponent, want_exp, loc = loc)
		nv, nst := query.number_of(h, v)
		testing.expect_value(t, nst, query.Status.Ok, loc = loc)
		defer query.release(h, nv)
		testing.expect_value(t, query.as_f64(nv), want_f64, loc = loc)
	}

	check_form(t, h, val, "sci", 1, 1, true, -350.0)
	check_form(t, h, val, "dec", 1, 2, false, 0.75)
	check_form(t, h, val, "whole", 1, 1, false, 1.0)
	check_form(t, h, val, "i_pos", 2, 0, false, 42.0)
	check_form(t, h, val, "c_int", 1, 0, false, 7.0)
	check_form(t, h, val, "c_flt", 1, 1, false, 2.5)
	check_form(t, h, val, "c_whole", 1, 1, false, 3.0)
	check_form(t, h, val, "c_flt2", 1, 1, false, 2.5)

	plain_val, pst := query.built_deep(h, val)
	testing.expect_value(t, pst, query.Status.Ok)
	defer query.release(h, plain_val)
	testing.expect_value(t, query.type_of(plain_val), query.Type.Object)
}

@(test)
peg_origin_spans_projection_and_partial :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	grammar := `
		%skip := [ \t\r\n]+
		doc   <- @[ pair+ ]
		pair  <- { k: [a-z]+, '=', v: [0-9]+ :int }
	`
	prog := must_compile_peg(t, grammar)
	defer peg.destroy_program(prog)

	scratch: peg.Scratch
	defer peg.scratch_destroy(&scratch)

	// Simulate JSON string `{"s":"a=1\nb=22\nc=333"}` where `a` is at byte 6 (line 1 col 7),
	// `\n` escapes at bytes 9 and 15, so `b=22` is on line 1 col 12 (byte 11) and `c=333` is on line 1 col 18 (byte 17).
	dec := "a=1\nb=22\nc=333"
	spans := [?]tape.Origin_Span{
		{dec_lo = 0, byte = 6, line = 1, col = 7, fixed = false},
		{dec_lo = 3, byte = 9, line = 1, col = 10, fixed = true},
		{dec_lo = 4, byte = 11, line = 1, col = 12, fixed = false},
		{dec_lo = 8, byte = 15, line = 1, col = 16, fixed = true},
		{dec_lo = 9, byte = 17, line = 1, col = 18, fixed = false},
	}

	// 1. Full parse with `origin_spans`: every element maps to exact line 1 and raw JSON column/byte.
	full_val, full_res, full_st := query.peg_parse_to_document(
		h, prog, &scratch, dec, prog.entry_rule,
		origin_spans = spans[:],
	)
	testing.expect_value(t, full_st, query.Status.Ok)
	testing.expect_value(t, full_res.status, peg.Status.Ok)
	defer query.release(h, full_val)

	e1, _ := query.element(h, full_val, 1)
	defer query.release(h, e1)
	v1, _ := query.member(h, e1, "v")
	defer query.release(h, v1)
	p1, ok1 := query.value_place(h, v1)
	testing.expect(t, ok1)
	testing.expect_value(t, p1, tape.Place{byte = 13, line = 1, col = 14, ok = true})

	e2, _ := query.element(h, full_val, 2)
	defer query.release(h, e2)
	v2, _ := query.member(h, e2, "v")
	defer query.release(h, v2)
	p2, ok2 := query.value_place(h, v2)
	testing.expect(t, ok2)
	testing.expect_value(t, p2, tape.Place{byte = 19, line = 1, col = 20, ok = true})

	// 2. Partial parse starting at offset 4 (`"b=22\nc=333"`) rebases `origin_spans` cleanly.
	part_val, part_res, part_st := query.peg_parse_to_document(
		h, prog, &scratch, dec, prog.entry_rule,
		partial = true, start = 4,
		origin_spans = spans[:],
	)
	testing.expect_value(t, part_st, query.Status.Ok)
	testing.expect_value(t, part_res.status, peg.Status.Ok)
	defer query.release(h, part_val)

	pe0, _ := query.element(h, part_val, 0)
	defer query.release(h, pe0)
	pv0, _ := query.member(h, pe0, "v")
	defer query.release(h, pv0)
	pp0, pok0 := query.value_place(h, pv0)
	testing.expect(t, pok0)
	testing.expect_value(t, pp0, tape.Place{byte = 13, line = 1, col = 14, ok = true})

	pe1, _ := query.element(h, part_val, 1)
	defer query.release(h, pe1)
	pv1, _ := query.member(h, pe1, "v")
	defer query.release(h, pv1)
	pp1, pok1 := query.value_place(h, pv1)
	testing.expect(t, pok1)
	testing.expect_value(t, pp1, tape.Place{byte = 19, line = 1, col = 20, ok = true})

	// 3. `synthetic: true` suppresses `origin_spans` and `value_place`.
	syn_val, syn_res, syn_st := query.peg_parse_to_document(
		h, prog, &scratch, dec, prog.entry_rule,
		synthetic = true, origin_spans = spans[:],
	)
	testing.expect_value(t, syn_st, query.Status.Ok)
	testing.expect_value(t, syn_res.status, peg.Status.Ok)
	defer query.release(h, syn_val)
	_, syn_ok := query.value_place(h, syn_val)
	testing.expect(t, !syn_ok)
}
