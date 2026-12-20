package fuzz_query

import "base:runtime"
import "core:bytes"
import "core:c"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/html"
import "stury:formats/json"
import "stury:formats/parquet"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lang/sq"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import "stury:stury"

// Multi-format `sq` (Stury Query) harness covering:
// - compile options (`implicit_mode`, `shadow_policy`, `max_depth`)
// - query expressions (budgeted serial/whole vs unlocked fast-path differential oracle)
// - `update { ... }` blocks (`sq_edit` + `overlay_apply_sq` splice-vs-reflow parity)
// - `check { ... }` blocks and `shape` contracts (`sq_check` vs `sq_check_doc` parity)
// - `Aux_Source` joins (`t2`), `Session_Var` args, framed/slurped NDJSON, CBOR binary, and Parquet

@(private = "file")
SQ_SPECS :: [9]engine.Spec{
	json.Spec.Json,
	json.Spec.Jsonc,
	yaml.Spec.Yaml_1_2,
	toml.Spec.Toml_1_1,
	xml.Spec.Xml,
	html.Spec.Html,
	dsv.Spec.Csv,
	cbor.Spec.Cbor,
	parquet.Spec.Parquet,
}

@(export)
stury_fuzz_sq :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "sq", run_sq, max_bytes = 32 * 1024 * 1024)
}

@(private = "file")
verify_sq_update :: proc(
	prog: ^stury.Sq_Program,
	eff_src: []u8,
	spec: engine.Spec,
	spec_idx: u8,
	ropts: stury.Query_Options,
	budget: tape.Budget,
	edit_anchors: bool,
	slurp: bool,
	has_aux: bool,
	has_vars: bool,
	alloc: runtime.Allocator,
) {
	is_html := spec_idx == 5
	exact_cmp := spec_idx == 0 || spec_idx == 1 || spec_idx == 2 || spec_idx == 3 || spec_idx == 4 || spec_idx == 7
	reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
	src_opts := tape.Options{budget = budget, scratch = alloc}
	src_valid := !is_html || engine.validate(eff_src, spec, src_opts, alloc) == nil

	ropts_edit := ropts
	ropts_edit.edit = {edit_anchors = edit_anchors}
	out, res := stury.sq_edit(prog, eff_src, spec, ropts_edit, alloc)
	defer stury.query_result_destroy(&res)
	defer if out != nil {
		delete(out, alloc)
	}

	doc_edit: tape.Document
	has_doc_edit := false
	defer if has_doc_edit {
		tape.destroy(&doc_edit)
	}

	if res.err == .None {
		if !is_html || src_valid {
			if rv := engine.validate(out, spec, reopts, alloc); fc.is_syntax_err(rv) {
				fc.fuzz_abort("sq_edit(%v): committed output failed validate: %v", spec, rv)
			}
		}
		if d, berr := engine.build(out, spec, reopts, alloc); berr == nil {
			doc_edit = d
			has_doc_edit = true
		} else if fc.is_syntax_err(berr) {
			fc.fuzz_abort("sq_edit(%v): committed output failed rebuild: %v", spec, berr)
		}
	}

	if slurp || has_aux || has_vars || spec_idx == 8 {
		return
	}

	src_doc, sberr := engine.build(eff_src, spec, src_opts, alloc)
	if sberr != nil {
		return
	}
	defer tape.destroy(&src_doc)

	ov: edit.Overlay
	if edit.init(&ov, &src_doc, alloc) != nil {
		return
	}
	defer edit.destroy(&ov)

	ares := stury.overlay_apply_sq(&ov, prog, budget, alloc)
	defer stury.query_result_destroy(&ares)
	if ares.err != .None {
		return
	}

	res_s, err_s := engine.edit_commit(&ov, nil, {reflow = false, edit_anchors = edit_anchors}, alloc)
	has_s := err_s == nil
	defer if has_s {
		edit.destroy_commit_result(&res_s)
	}

	doc_s: tape.Document
	has_doc_s := false
	defer if has_doc_s {
		tape.destroy(&doc_s)
	}

	if has_s {
		if !is_html || src_valid {
			if rv := engine.validate(res_s.bytes, spec, reopts, alloc); fc.is_syntax_err(rv) {
				fc.fuzz_abort("overlay_apply_sq(%v, splice): committed output failed validate: %v", spec, rv)
			}
		}
		if d, berr := engine.build(res_s.bytes, spec, reopts, alloc); berr == nil {
			doc_s = d
			has_doc_s = true
		} else if fc.is_syntax_err(berr) {
			fc.fuzz_abort("overlay_apply_sq(%v, splice): committed output failed rebuild: %v", spec, berr)
		}
	}

	if exact_cmp && has_doc_edit && has_doc_s {
		chk.check_roundtrip_diff(&doc_edit, &doc_s, "sq(sq_edit vs overlay_apply_sq splice)", alloc)
	}

	res_r, err_r := engine.edit_commit(&ov, nil, {reflow = true, edit_anchors = edit_anchors}, alloc)
	if err_r != nil {
		return
	}
	defer edit.destroy_commit_result(&res_r)

	if !is_html || src_valid {
		if rv := engine.validate(res_r.bytes, spec, reopts, alloc); fc.is_syntax_err(rv) {
			fc.fuzz_abort("overlay_apply_sq(%v, reflow): committed output failed validate: %v", spec, rv)
		}
	}
	doc_r, berr_r := engine.build(res_r.bytes, spec, reopts, alloc)
	if berr_r != nil {
		if fc.is_syntax_err(berr_r) {
			fc.fuzz_abort("overlay_apply_sq(%v, reflow): committed output failed rebuild: %v", spec, berr_r)
		}
		return
	}
	defer tape.destroy(&doc_r)

	if exact_cmp && has_doc_s {
		chk.check_roundtrip_diff(&doc_s, &doc_r, "sq(splice vs reflow)", alloc)
	}
}

@(private = "file")
verify_sq_check :: proc(
	prog: ^stury.Sq_Program,
	eff_src: []u8,
	spec: engine.Spec,
	spec_idx: u8,
	ropts: stury.Query_Options,
	budget: tape.Budget,
	alloc: runtime.Allocator,
) {
	findings, res := stury.sq_check(prog, eff_src, spec, ropts, alloc)
	defer stury.query_result_destroy(&res)
	defer stury.sq_destroy_check_findings(findings, alloc)

	if stury.sq_program_raw_only(prog) || spec_idx == 8 {
		return
	}

	doc, berr := engine.build(eff_src, spec, {budget = budget, scratch = alloc}, alloc)
	if berr != nil {
		return
	}
	defer tape.destroy(&doc)

	findings2, res2 := stury.sq_check_doc(prog, &doc, ropts, alloc)
	defer stury.query_result_destroy(&res2)
	defer stury.sq_destroy_check_findings(findings2, alloc)

	if res.err != .None || res2.err != .None {
		return
	}
	if len(findings) != len(findings2) {
		fc.fuzz_abort("sq_check(%v): finding count mismatch (src=%d vs doc=%d)", spec, len(findings), len(findings2))
	}
	for i in 0 ..< len(findings) {
		a := findings[i]
		b := findings2[i]
		if a.severity != b.severity || a.message != b.message || a.has_loc != b.has_loc ||
			a.offset != b.offset || a.line != b.line || a.col != b.col {
			fc.fuzz_abort(
				"sq_check(%v): finding[%d] mismatch (src=%v/%q/loc=%v@%d:%d:%d vs doc=%v/%q/loc=%v@%d:%d:%d)",
				spec, i,
				a.severity, a.message, a.has_loc, a.offset, a.line, a.col,
				b.severity, b.message, b.has_loc, b.offset, b.line, b.col,
			)
		}
	}
}

@(private = "file")
run_sq :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 6 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	opts_b, _ := fc.cursor_u8(cur)

	specs := SQ_SPECS
	spec_idx := flags % u8(len(specs))
	spec := specs[spec_idx]

	has_aux := (flags & 0x20) != 0 && spec_idx != 7
	sq_b, src, aux_b: []u8
	if has_aux {
		sq_b, src, aux_b = fc.cursor_split_3(cur)
	} else if spec_idx == 7 {
		sq_b, src = fc.cursor_split_len(cur)
	} else {
		sq_b, src = fc.cursor_split_nul(cur)
	}
	if len(sq_b) > 2048 || len(src) > 16384 || len(aux_b) > 8192 {
		return
	}

	implicit_mode: sq.Body_Kind
	switch opts_b & 0x03 {
	case 2:
		implicit_mode = .Update
	case 3:
		implicit_mode = .Check
	case:
		implicit_mode = .Expr
	}
	shadow_policy := sq.Shadow_Policy((opts_b >> 2) & 0x03)
	tiny_budget := (flags & 0x80) != 0 && (len(src) & 0x07) == 7
	max_depth := 16 if tiny_budget else 64

	prog, cerr, cmsg := stury.sq_compile(string(sq_b), {
		max_depth     = max_depth,
		shadow_policy = shadow_policy,
		implicit_mode = implicit_mode,
	}, alloc)
	if len(cmsg) > 0 {
		delete(cmsg, alloc)
	}
	if cerr != .None || prog == nil {
		return
	}
	defer stury.sq_destroy(prog)

	budget := fc.fuzz_budget(0xF0 | (flags & 0x0F) if tiny_budget else 0, query_mode = true)

	// Encode valid JSON input to Parquet on the fly so columnar pushdown paths actually run.
	eff_src := src
	encoded_col: []u8
	defer if encoded_col != nil {
		delete(encoded_col, alloc)
	}
	if spec_idx == 8 {
		if jdoc, jerr := json.build(src, .Json, {budget = budget, scratch = alloc}, alloc); jerr == nil {
			defer tape.destroy(&jdoc)
			if out, _, werr := parquet.write(&jdoc, .Parquet, write.Options{}, {}, alloc); werr == nil {
				encoded_col = out
				eff_src = out
			}
		}
	}

	framing := engine.Framing.Single
	slurp := false
	if _, is_json := spec.(json.Spec); is_json {
		switch (opts_b >> 4) & 0x03 {
		case 1:
			framing = .Lines
		case 2:
			framing = .Elements
		case 3:
			framing = .Lines
			slurp = true
		}
	} else {
		slurp = (opts_b & 0x20) != 0
	}

	has_vars := (opts_b & 0x40) != 0
	vars_arr: [2]stury.Session_Var
	vars_slice: []stury.Session_Var
	if has_vars {
		vars_arr = {
			{name = "k", kind = .Text, text = "a"},
			{name = "n", kind = .Text, text = "2"},
		}
		vars_slice = vars_arr[:]
	}

	aux_arr: [1]engine.Aux_Source
	aux_slice: []engine.Aux_Source
	if has_aux && len(aux_b) > 0 {
		aux_arr[0] = engine.Aux_Source{
			name = "t2",
			src  = aux_b,
			spec = json.Spec.Json if (opts_b & 0x80) == 0 else dsv.Spec.Csv,
			opts = tape.Options{budget = budget, scratch = alloc},
		}
		aux_slice = aux_arr[:]
	}

	want_paths := (flags & 0x40) != 0
	ropts_whole := stury.Query_Options{
		want_paths = want_paths,
		read       = tape.Options{budget = budget, scratch = alloc},
		budget     = budget,
		framing    = framing,
		slurp      = slurp,
		vars       = vars_slice,
		aux        = aux_slice,
	}

	if stury.sq_program_is_update(prog) {
		verify_sq_update(prog, eff_src, spec, spec_idx, ropts_whole, budget, (opts_b & 0x80) != 0, slurp, has_aux, has_vars, alloc)
		return
	}
	if stury.sq_program_is_check(prog) {
		verify_sq_check(prog, eff_src, spec, spec_idx, ropts_whole, budget, alloc)
		return
	}

	// 1. Budgeted serial/whole run (`steps > 0, memory > 0`).
	ctx_whole := Query_Emit_Ctx{
		cap_limit = 16,
		alloc     = alloc,
		label     = "sq",
		stream    = make([dynamic]u8, 0, 256, alloc),
		record    = len(eff_src) <= 8192 && !has_aux && !want_paths,
	}
	defer delete(ctx_whole.stream)

	res_whole := stury.sq_eval(prog, eff_src, spec, emit_validate_json, &ctx_whole, ropts_whole, alloc)
	defer stury.query_result_destroy(&res_whole)

	// 2. Unlocked fast-path / projection-direct run (`steps = 0, memory = 0`) + differential oracle.
	if len(eff_src) <= 8192 && !has_aux && !want_paths && res_whole.err == .None && !ctx_whole.hit_cap {
		ctx_fast := Query_Emit_Ctx{
			cap_limit = 16,
			alloc     = alloc,
			label     = "sq(fast)",
			stream    = make([dynamic]u8, 0, 256, alloc),
			record    = true,
		}
		defer delete(ctx_fast.stream)

		ropts_fast := stury.Query_Options{
			read    = tape.Options{budget = {depth = 64}, scratch = alloc},
			budget  = {depth = 64},
			framing = framing,
			slurp   = slurp,
			vars    = vars_slice,
		}
		res_fast := stury.sq_eval(prog, eff_src, spec, emit_validate_json, &ctx_fast, ropts_fast, alloc)
		defer stury.query_result_destroy(&res_fast)
		if res_fast.err == .None && !ctx_fast.hit_cap && !bytes.equal(ctx_whole.stream[:], ctx_fast.stream[:]) {
			fc.fuzz_abort(
				"sq(%v, framing=%v, slurp=%v): fast-path vs serial-whole mismatch (fast=%d vs whole=%d bytes)",
				spec, framing, slurp, len(ctx_fast.stream), len(ctx_whole.stream),
			)
		}
	}
}
