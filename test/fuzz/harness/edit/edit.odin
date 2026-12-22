package fuzz_edit

import "base:runtime"
import "core:c"
import "core:unicode/utf8"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:engine"
import "stury:formats/dotenv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/lua"
import "stury:formats/properties"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import "stury:stury"

// Stateful lossless overlay edits across all 19 editable formats (including ODS/XLSX,
// container mutations: reorder/insert_member/insert_element/nested values, YAML edit_anchors,
// `stury.overlay_apply_jq` reconciliation, splice == reflow semantic parity) and `engine.format_range`.

@(private = "file")
EDIT_SPECS :: [21]engine.Format_Id{
	.Json, .Jsonc, .Json5, .Yaml, .Yaml_Merge,
	.Toml_1_0, .Toml_1_1, .Xml, .Html, .Html_Fragment,
	.Csv, .Tsv, .Cbor, .Msgpack, .Hcl, .Ini, .Dotenv, .Properties, .Lua, .Xlsx, .Ods,
}

@(private = "file")
fuzz_safe_str :: proc(src: []u8, seed: u8, fallback: string) -> string {
	if len(src) == 0 {
		return fallback
	}
	lo := int(seed) % len(src)
	hi := min(lo + 1 + int((seed >> 4) & 0x0F), len(src))
	cand := string(src[lo:hi])
	if len(cand) > 0 && utf8.valid_string(cand) {
		return cand
	}
	return fallback
}

@(export)
stury_fuzz_edit :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "edit", run_edit)
}

@(private = "file")
verify_commit_both :: proc(
	ov: ^edit.Overlay,
	fid: engine.Format_Id,
	spec: engine.Spec,
	src_valid: bool,
	is_html: bool,
	edit_anchors: bool,
	alloc: runtime.Allocator,
) {
	reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
	exact_cmp := fid == .Json || fid == .Jsonc || fid == .Json5 ||
		fid == .Toml_1_0 || fid == .Toml_1_1 || fid == .Yaml ||
		fid == .Cbor || fid == .Msgpack || fid == .Hcl ||
		fid == .Ini || fid == .Dotenv || fid == .Properties || fid == .Lua || fid == .Xml

	// 1. Lossless splice commit.
	res_s, err_s := engine.edit_commit(ov, nil, {reflow = false, edit_anchors = edit_anchors}, alloc)
	has_s := err_s == nil
	defer if has_s { edit.destroy_commit_result(&res_s) }

	doc_s: tape.Document
	has_doc_s := false
	defer if has_doc_s { tape.destroy(&doc_s) }

	if has_s {
		if !is_html || src_valid {
			if rv := engine.validate(res_s.bytes, spec, reopts, alloc); fc.is_syntax_err(rv) {
				fc.fuzz_abort("edit(%v, splice): committed output failed validate: %v", fid, rv)
			}
		}
		if d, berr := engine.build(res_s.bytes, spec, reopts, alloc); berr == nil {
			doc_s = d
			has_doc_s = true
		} else if fc.is_syntax_err(berr) {
			fc.fuzz_abort("edit(%v, splice): committed output failed rebuild: %v", fid, berr)
		}
	}

	// 2. Full reflow commit + semantic parity against splice.
	res_r, err_r := engine.edit_commit(ov, nil, {reflow = true, edit_anchors = edit_anchors}, alloc)
	if err_r != nil {
		return
	}
	defer edit.destroy_commit_result(&res_r)

	if !is_html || src_valid {
		if rv := engine.validate(res_r.bytes, spec, reopts, alloc); fc.is_syntax_err(rv) {
			fc.fuzz_abort("edit(%v, reflow): committed output failed validate: %v", fid, rv)
		}
	}
	doc_r, berr_r := engine.build(res_r.bytes, spec, reopts, alloc)
	if berr_r != nil {
		if fc.is_syntax_err(berr_r) {
			fc.fuzz_abort("edit(%v, reflow): committed output failed rebuild: %v", fid, berr_r)
		}
		return
	}
	defer tape.destroy(&doc_r)

	if exact_cmp && has_doc_s {
		chk.check_roundtrip_diff(&doc_s, &doc_r, "edit(splice vs reflow)", alloc)
	}
}

@(private = "file")
run_edit :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 5 {
		return
	}
	fmt_b, _ := fc.cursor_u8(cur)
	op1, _ := fc.cursor_u8(cur)
	op2, _ := fc.cursor_u8(cur)
	op3, _ := fc.cursor_u8(cur)

	edit_specs := EDIT_SPECS
	fid := edit_specs[fmt_b % u8(len(edit_specs))]
	spec := engine.spec_of_id(fid)
	is_html := fid == .Html || fid == .Html_Fragment
	opts := tape.Options{budget = fc.fuzz_budget(fmt_b), scratch = alloc}

	// Mode B (`op1 & 0x80 != 0` and `(fmt_b & 0x80) != 0`): `stury.overlay_apply_jq` reconciliation!
	if (fmt_b & 0x80) != 0 && (op1 & 0x80) != 0 && fid != .Cbor && fid != .Msgpack && fid != .Xlsx && fid != .Ods {
		filt_b, src := fc.cursor_split_nul(cur)
		if len(filt_b) > 1024 || len(src) > 16384 {
			return
		}
		prog, errs := stury.jq_compile(string(filt_b), jq.Compile_Options{}, alloc)
		defer stury.jq_destroy(prog)
		if len(errs) > 0 || prog == nil {
			return
		}
		src_valid := !is_html || engine.validate(src, spec, opts, alloc) == nil
		doc, berr := engine.build(src, spec, opts, alloc)
		if berr != nil {
			return
		}
		defer tape.destroy(&doc)
		ov: edit.Overlay
		if edit.init(&ov, &doc, alloc) != nil {
			return
		}
		defer edit.destroy(&ov)
		ares := stury.overlay_apply_jq(&ov, prog, fc.fuzz_budget(op2, query_mode = true), alloc)
		defer stury.query_result_destroy(&ares)
		if ares.err == .None {
			verify_commit_both(&ov, fid, spec, src_valid, is_html, (op2 & 0x01) != 0, alloc)
		}
		return
	}

	src := fc.cursor_rest(cur)
	if len(src) > 32768 {
		return
	}

	src_valid := !is_html || engine.validate(src, spec, opts, alloc) == nil
	doc, berr := engine.build(src, spec, opts, alloc)
	if berr != nil {
		return
	}
	defer tape.destroy(&doc)

	paths := make([dynamic]chk.Harvested_Path, 0, 16, alloc)
	defer delete(paths)
	keys_buf := make([dynamic]string, 0, 16, alloc)
	defer {
		for k in keys_buf { delete(k, alloc) }
		delete(keys_buf)
	}
	chk.harvest_paths(&doc, &paths, &keys_buf, alloc)
	if len(paths) == 0 {
		return
	}

	ov: edit.Overlay
	if edit.init(&ov, &doc, alloc) != nil {
		return
	}
	defer edit.destroy(&ov)

	// Apply a 3-operation command stream over real paths harvested from `doc` (scalars, deletes,
	// renames, comments, insert_member, insert_element, reorder, and nested containers).
	ops := [3]u8{op1, op2, op3}
	for op in ops {
		p := paths[int(op & 0x0F) % len(paths)]
		steps := p.steps[:p.len]
		switch (op >> 4) & 0x0F {
		case 0:
			_, _ = edit.set_path(&ov, steps, edit.val_int(i64(i8(op))))
		case 1:
			_, _ = edit.set_path(&ov, steps, edit.val_string(fuzz_safe_str(src, op, "fuzzed_val")))
		case 2:
			_, _ = edit.set_path(&ov, steps, edit.val_bool((op & 1) != 0))
		case 3:
			_, _ = edit.set_path(&ov, steps, edit.val_null())
		case 4:
			_ = edit.del_path(&ov, steps)
		case 5:
			if len(keys_buf) > 0 {
				if root_h, rerr := edit.ensure_root(&ov); rerr == nil {
					old_k := keys_buf[int(op) % len(keys_buf)]
					_ = edit.rename_member(&ov, root_h, old_k, fuzz_safe_str(src, op ~ 0x55, "renamed_key"))
				}
			}
		case 6:
			if root_h, rerr := edit.ensure_root(&ov); rerr == nil {
				cvals := [1]string{fuzz_safe_str(src, op, "fuzz comment")}
				_ = edit.set_fact(&ov, root_h, .Comment, cvals[:])
			}
		case 7:
			new_steps := [1]tape.Step{tape.Name(fuzz_safe_str(src, op, "stury_added"))}
			_, _ = edit.set_path(&ov, new_steps[:], edit.val_int(i64(op)))
		case 8:
			// `insert_member` at fuzzed index on root object.
			if root_h, rerr := edit.ensure_root(&ov); rerr == nil {
				at := int(i8(op)) % 5
				_, _ = edit.insert_member(&ov, root_h, at, fuzz_safe_str(src, op, "ins_k"), edit.val_string("v"))
			}
		case 9:
			// `insert_element` at fuzzed index on root array.
			if root_h, rerr := edit.ensure_root(&ov); rerr == nil {
				at := int(i8(op)) % 5
				_, _ = edit.insert_element(&ov, root_h, at, edit.val_int(i64(op)))
			}
		case 10:
			// `reorder` root container members/elements.
			if root_h, rerr := edit.ensure_root(&ov); rerr == nil {
				r := tape.Reader{doc = &doc}
				if root_idx, rp := tape.root(r); rp == .Found {
					if n_ch, lp, lerr := tape.length(r, root_idx, alloc); lerr == nil && lp == .Found && n_ch >= 2 && n_ch <= 16 {
						ord := make([]u32, n_ch, alloc)
						defer delete(ord, alloc)
						for i in 0 ..< n_ch {
							ord[i] = u32(n_ch - 1 - i)
						}
						_ = edit.reorder(&ov, root_h, ord)
					}
				}
			}
		case 11:
			// Nested container value: array of 2 scalars.
			if h1, e1 := edit.new_node(&ov, edit.val_int(1)); e1 == nil {
				if h2, e2 := edit.new_node(&ov, edit.val_string("nested")); e2 == nil {
					elems := [2]edit.Handle{h1, h2}
					_, _ = edit.set_path(&ov, steps, edit.val_array(elems[:]))
				}
			}
		case 12:
			// Nested container value: object with 1 member.
			if h1, e1 := edit.new_node(&ov, edit.val_bool(true)); e1 == nil {
				ents := [1]edit.Object_Entry{{key = "k", value = h1}}
				_, _ = edit.set_path(&ov, steps, edit.val_object(ents[:]))
			}
		case:
			_, _ = edit.set_path(&ov, steps, edit.val_float(1.5))
		}
	}

	verify_commit_both(&ov, fid, spec, src_valid, is_html, (op3 & 0x80) != 0, alloc)
}

// ---- Range Formatting (`engine.format_range`) ----

@(export)
stury_fuzz_fmt_range :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "fmt_range", run_fmt_range)
}

@(private = "file")
RANGE_SPECS :: [12]engine.Spec{
	json.Spec.Json, json.Spec.Jsonc, json.Spec.Json5,
	yaml.Spec.Yaml_1_2, toml.Spec.Toml_1_1, xml.Spec.Xml,
	hcl.Spec.Hcl, ini.Spec.Ini, dotenv.Spec.Dotenv, properties.Spec.Properties, lua.Spec.Lua, html.Spec.Html,
}

@(private = "file")
run_fmt_range :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 6 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	sl, _ := fc.cursor_u8(cur)
	sc, _ := fc.cursor_u8(cur)
	el, _ := fc.cursor_u8(cur)
	ec, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	if len(src) > 16384 {
		return
	}

	specs := RANGE_SPECS
	spec := specs[flags % u8(len(specs))]
	s_line := 1 + u32(sl & 0x1F)
	e_line := 1 + u32(el & 0x1F)
	// Avoid ~50% wasted inverted-range rejects while keeping negative coverage on `(flags & 0xC0) == 0xC0`.
	if s_line > e_line && (flags & 0xC0) != 0xC0 {
		s_line, e_line = e_line, s_line
	}
	rng := engine.Range_Spec{
		start_line = s_line,
		start_col  = 1 + u32(sc & 0x3F),
		end_line   = e_line,
		end_col    = 1 + u32(ec & 0x3F),
	}
	opts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}
	wopts := write.Options{indent = 2 if (flags & 0x10) != 0 else 0, sort_keys = (flags & 0x20) != 0}

	out, _, rerr, ferr := engine.format_range(src, spec, rng, opts, wopts, alloc)
	if rerr != .None || ferr != nil {
		return
	}
	defer delete(out, alloc)

	reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
	_, is_html := spec.(html.Spec)
	if !is_html {
		if rv := engine.validate(out, spec, reopts, alloc); fc.is_syntax_err(rv) {
			fc.fuzz_abort("fmt_range(%v): formatted output failed validate: %v", spec, rv)
		}
	}
	_, is_json := spec.(json.Spec)
	_, is_toml := spec.(toml.Spec)
	_, is_yaml := spec.(yaml.Spec)
	if is_json || is_toml || is_yaml {
		doc1, e1 := engine.build(src, spec, reopts, alloc)
		if e1 != nil {
			return
		}
		defer tape.destroy(&doc1)
		doc2, e2 := engine.build(out, spec, reopts, alloc)
		if e2 != nil {
			if fc.is_syntax_err(e2) {
				fc.fuzz_abort("fmt_range(%v): formatted output failed rebuild: %v", spec, e2)
			}
			return
		}
		defer tape.destroy(&doc2)
		chk.check_roundtrip_diff(&doc1, &doc2, "fmt_range", alloc)
	} else {
		if doc2, e2 := engine.build(out, spec, reopts, alloc); e2 == nil {
			tape.destroy(&doc2)
		} else if fc.is_syntax_err(e2) {
			fc.fuzz_abort("fmt_range(%v): formatted output failed rebuild: %v", spec, e2)
		}
	}
}
