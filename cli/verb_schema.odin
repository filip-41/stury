package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// ---- `stury diff` ----

@(private = "file", rodata)
DIFF_OP_NAMES := [engine.Diff_Op]string{.Added = "added", .Removed = "removed", .Changed = "changed", .Fact = "fact"}

@(private)
Diff_Doc :: struct {
	doc:      tape.Document,
	tt:       engine.Write_Token_Tape,
	using_tt: bool,
}

@(private)
diff_doc_destroy :: proc(d: ^Diff_Doc) {
	if d.using_tt { engine.token_tape_drop(&d.tt) } else { tape.destroy_document(&d.doc) }
}

@(private)
build_diff_document :: proc(o: ^Options, src: []u8, display: string, sp: engine.Spec, fr: engine.Framing, ro: tape.Options, stderr_w: io.Writer, alloc: runtime.Allocator) -> (res: Diff_Doc, ok: bool) {
	e, _ := engine.entry_of_spec(sp)
	if !e.tabular && (fr == .Lines || fr == .Seq) {
		it, iok := rec_loop_open(src, sp, fr, ro, false, display, stderr_w, alloc)
		if !iok { return {}, false }
		defer rec_loop_close(&it)
		if engine.token_tape_start(&res.tt, false, int(o.budget.depth), alloc) != nil { return {}, false }
		keep := false
		defer if !keep { engine.token_tape_drop(&res.tt) }
		if engine.token_tape_take(&res.tt, .Array, "") != nil { return {}, false }
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil { _ = print_tape_error(stderr_w, display, err, src, sp); return {}, false }
			rdoc, berr := engine.build(rec, sp, ro, alloc)
			if berr != nil { _ = print_tape_error(stderr_w, display, berr, rec, sp, false, src, rinfo.lo); return {}, false }
			werr := engine.tokens_of(&rdoc, tape.ROOT, &res.tt, engine.token_tape_take, alloc)
			tape.destroy_document(&rdoc)
			if werr != nil { return {}, false }
		}
		if it.tail_err != nil || engine.token_tape_take(&res.tt, .Close, "") != nil { return {}, false }
		tdoc, derr := engine.token_tape_document(&res.tt)
		if derr != nil { return {}, false }
		res.doc, res.using_tt, keep = tdoc, true, true
		return res, true
	}
	bdoc, berr := engine.build(src, sp, ro, alloc)
	if berr == nil {
		return {doc = bdoc}, true
	}
	// Multi-doc YAML, multi-item CBOR, or concatenated JSON fallback for diff.
	if fr == .Single && (e.family == .Yaml || e.family == .Cbor || e.family == .Json) {
		it, iok := rec_loop_open(src, sp, .Concatenated, ro, false, display, io.Writer{}, alloc)
		if iok {
			defer rec_loop_close(&it)
			if engine.token_tape_start(&res.tt, false, int(o.budget.depth), alloc) == nil {
				keep := false
				defer if !keep { engine.token_tape_drop(&res.tt) }
				if engine.token_tape_take(&res.tt, .Array, "") == nil {
					cnt := 0
					all_ok := true
					for rec, _, err in rec_loop_next(&it) {
						if err != nil { all_ok = false; break }
						rdoc, rberr := engine.build(rec, sp, ro, alloc)
						if rberr != nil { all_ok = false; break }
						werr := engine.tokens_of(&rdoc, tape.ROOT, &res.tt, engine.token_tape_take, alloc)
						tape.destroy_document(&rdoc)
						if werr != nil { all_ok = false; break }
						cnt += 1
					}
					if all_ok && it.tail_err == nil && cnt > 1 && engine.token_tape_take(&res.tt, .Close, "") == nil {
						if tdoc, derr := engine.token_tape_document(&res.tt); derr == nil {
							res.doc, res.using_tt, keep = tdoc, true, true
							return res, true
						}
					}
				}
			}
		}
	}
	_ = print_tape_error(stderr_w, display, berr, src, sp)
	return {}, false
}

run_diff :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	fast_exit := rctx_fast_exit(rctx)
	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))

	two_named := o.old_schema != "" && o.new_schema != ""
	schema_two := (o.schema_file != "" || o.schema_flag_set) && len(o.files) == 2 && o.old_schema == "" && o.new_schema == ""
	if two_named || schema_two {
		sa, _, oka := compile_schema_file(o, o.old_schema if two_named else o.files[0], stderr_w, alloc, stdin_override)
		sb, _, okb := compile_schema_file(o, o.new_schema if two_named else o.files[1], stderr_w, alloc, stdin_override)
		defer if !fast_exit { schema.destroy(sa) }
		defer if !fast_exit { schema.destroy(sb) }
		if !oka || !okb { return EXIT_USAGE }
		new_path := o.new_schema if two_named else o.files[1]
		code := report_schema_compare(o, sa.description, sb.description, new_path, &osink, stderr_w, alloc)
		return report_stdout_error(stderr_w, osink.io_err) if !out_stream_flush(&osink) else code
	}

	if (o.schema_file != "" || o.old_schema != "" || o.new_schema != "") && len(o.files) == 1 {
		sp_file := o.schema_file if o.schema_file != "" else o.old_schema if o.old_schema != "" else o.new_schema
		sc, _, ok := compile_schema_file(o, sp_file, stderr_w, alloc, stdin_override)
		defer if !fast_exit { schema.destroy(sc) }
		if !ok { return EXIT_USAGE }
		sp, _ := detect_file_spec(o, o.files[0])
		e_f, _ := engine.entry_of_spec(sp)
		v, rok := read_input_view(o.files[0], stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e_f))
		if !rok { return EXIT_RUNTIME if v.data_err else EXIT_USAGE }
		defer if !fast_exit { input_view_release(&v) }
		src := v.data
		disp := "<stdin>" if o.files[0] == "-" else o.files[0]
		chk := check_bytes_schema(o, sc, disp, src, sp, 1, nil, &osink, stderr_w, alloc)
		if chk == EXIT_RUNTIME || chk == EXIT_USAGE {
			return report_stdout_error(stderr_w, osink.io_err) if chk == EXIT_USAGE else EXIT_RUNTIME
		}
		seen, scode := infer_one_desc(o, o.files[0], stdin_override, runner, stderr_w, alloc, sc.description)
		defer if !fast_exit { engine.destroy_schema_description(&seen) }
		if scode != EXIT_OK { return scode }
		cmp, cerr := schema.compare(sc.description, &seen, {format_assert = o.format_assert}, alloc)
		if cerr != nil { return EXIT_RUNTIME }
		defer if !fast_exit { schema.comparison_destroy(&cmp) }

		drifted := false
		sb := strings.builder_make(alloc)
		defer if !fast_exit { strings.builder_destroy(&sb) }
		for ch in cmp.changes {
			if ch.keyword == "properties" && ch.old == nil && ch.effect != .Unknown {
				drifted = true
				strings.builder_reset(&sb)
				if o.diff_json {
					strings.write_string(&sb, `{"path":`)
					write_steps(&sb, ch.path, true)
					strings.write_string(&sb, ",\"undescribed\":true}\n")
				} else {
					strings.write_string(&sb, "+ ")
					write_steps(&sb, ch.path, false)
					strings.write_string(&sb, "  not described by schema\n")
				}
				if !out_stream_bytes(&osink, transmute([]u8)strings.to_string(sb)) {
					return report_stdout_error(stderr_w, osink.io_err)
				}
			}
		}
		if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		return EXIT_FALSY if (chk != EXIT_OK || drifted) else EXIT_OK
	}

	if o.diff_shape {
		if len(o.files) != 2 { fmt.wprintln(stderr_w, "stury: --shape requires two files"); return EXIT_USAGE }
		da, code_a := infer_one_desc(o, o.files[0], stdin_override, runner, stderr_w, alloc)
		defer if !fast_exit { engine.destroy_schema_description(&da) }
		if code_a != EXIT_OK { return code_a }
		db, code_b := infer_one_desc(o, o.files[1], stdin_override, runner, stderr_w, alloc)
		defer if !fast_exit { engine.destroy_schema_description(&db) }
		if code_b != EXIT_OK { return code_b }
		code := report_schema_compare(o, &da, &db, o.files[1], &osink, stderr_w, alloc)
		return report_stdout_error(stderr_w, osink.io_err) if !out_stream_flush(&osink) else code
	}

	if len(o.files) != 2 { fmt.wprintln(stderr_w, "stury: diff takes two files, OLD and NEW"); return EXIT_USAGE }
	if o.files[0] == "-" && o.files[1] == "-" { fmt.wprintln(stderr_w, "stury: diff cannot read stdin (-) twice"); return EXIT_USAGE }

	sp_a, fr_a := detect_file_spec(o, o.files[0])
	sp_b, fr_b := detect_file_spec(o, o.files[1])
	ea, _ := engine.entry_of_spec(sp_a)
	eb, _ := engine.entry_of_spec(sp_b)
	va, ok_a := read_input_view(o.files[0], stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(ea))
	if !ok_a { return EXIT_RUNTIME if va.data_err else EXIT_USAGE }
	defer if !fast_exit { input_view_release(&va) }
	vb, ok_b := read_input_view(o.files[1], stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(eb))
	if !ok_b { return EXIT_RUNTIME if vb.data_err else EXIT_USAGE }
	defer if !fast_exit { input_view_release(&vb) }
	src_a, src_b := va.data, vb.data

	da, build_a := build_diff_document(o, src_a, "<stdin>" if o.files[0] == "-" else o.files[0], sp_a, fr_a, read_opts_of(o, sp_a, runner), stderr_w, alloc)
	if !build_a { return EXIT_RUNTIME }
	defer if !fast_exit { diff_doc_destroy(&da) }
	db, build_b := build_diff_document(o, src_b, "<stdin>" if o.files[1] == "-" else o.files[1], sp_b, fr_b, read_opts_of(o, sp_b, runner), stderr_w, alloc)
	if !build_b { return EXIT_RUNTIME }
	defer if !fast_exit { diff_doc_destroy(&db) }

	markup_attrs := ea.family == .Html || ea.family == .Xml || eb.family == .Html || eb.family == .Xml
	dopts := engine.Diff_Options{
		arrays     = o.diff_arrays,
		keys       = o.diff_keys[:],
		facts      = o.diff_facts,
		attributes = markup_attrs && !o.diff_patch && !o.diff_merge_patch,
		max_depth  = int(o.budget.depth),
	}
	if o.diff_patch {
		patch, perr := engine.diff_to_patch(&da.doc, &db.doc, dopts, alloc)
		if perr != nil { return EXIT_RUNTIME }
		defer if !fast_exit { engine.destroy_diff_patch(&patch) }
		if patch.too_deep { fmt.wprintln(stderr_w, "stury: error: value nests past --max-depth"); return EXIT_RUNTIME }
		if !print_rfc6902_patch(&osink, &patch, alloc) || !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		return EXIT_FALSY if len(patch.ops) > 0 else EXIT_OK
	}
	if o.diff_merge_patch {
		h: query.Heap
		query.heap_init(&h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
		defer query.heap_destroy(&h)
		va_val, sa := query.document_value(&h, da.doc, owned = false)
		vb_val, sb := query.document_value(&h, db.doc, owned = false)
		if sa != .Ok || sb != .Ok {
			query.release(&h, va_val)
			query.release(&h, vb_val)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer query.release(&h, va_val)
		defer query.release(&h, vb_val)
		mp, mps := query.diff_merge_patch(&h, va_val, vb_val)
		if mps != .Ok {
			e := query.take_error(&h)
			msg := e.detail if e.detail != "" else "cannot compute merge patch"
			fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
			query.destroy_error(&h, &e)
			return EXIT_RUNTIME
		}
		defer query.release(&h, mp)
		eq, eqs := query.equal(&h, va_val, vb_val)
		if eqs != .Ok {
			fmt.wprintln(stderr_w, "stury: error: diff comparison failed")
			return EXIT_RUNTIME
		}
		buf := make([dynamic]u8, 0, 128, alloc)
		defer delete(buf)
		wopts := make_write_opts(o, engine.spec_of_id(.Json), 0 if o.compact else o.indent)
		ok_w, emsg := write_value_as_format(&h, mp, engine.spec_of_id(.Json), wopts, &buf, {}, int(o.budget.depth), alloc)
		if !ok_w {
			fmt.wprintf(stderr_w, "stury: error: %s\n", emsg)
			delete(emsg, alloc)
			return EXIT_RUNTIME
		}
		if !out_stream_bytes_nl(&osink, buf[:]) || !out_stream_flush(&osink) {
			return report_stdout_error(stderr_w, osink.io_err)
		}
		return EXIT_OK if eq else EXIT_FALSY
	}

	res, derr := engine.diff_documents(&da.doc, &db.doc, dopts, alloc)
	if derr != nil { return EXIT_RUNTIME }
	defer if !fast_exit { engine.destroy_diff_result(&res) }
	if res.too_deep { fmt.wprintln(stderr_w, "stury: error: value nests past --max-depth"); return EXIT_RUNTIME }
	if len(res.unused_keys) > 0 {
		idx := res.unused_keys[0]
		fmt.wprintf(stderr_w, "stury: --key %s matched no array element\n", o.diff_keys_raw[idx] if (idx >= 0 && idx < len(o.diff_keys_raw)) else "?")
		return EXIT_USAGE
	}
	if !print_diff_changes(&osink, &da.doc, &db.doc, res.changes, o.diff_json, "", alloc) || !out_stream_flush(&osink) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_FALSY if len(res.changes) > 0 else EXIT_OK
}

@(private = "file")
print_rfc6902_patch :: proc(osink: ^Out_Stream, patch: ^engine.Diff_Patch, alloc: runtime.Allocator) -> bool {
	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)
	if engine.token_tape_take(&tt, .Array, "") != nil { return false }
	for po in patch.ops {
		if engine.token_tape_take(&tt, .Object, "") != nil { return false }
		if !tt_kv(&tt, "op", .String, "remove" if po.op == .Remove else "replace" if po.op == .Replace else "add") { return false }
		if !tt_kv(&tt, "path", .String, po.path) { return false }
		if po.op != .Remove {
			if engine.token_tape_take(&tt, .Key, "value") != nil { return false }
			if po.doc != nil && po.node != tape.NO_NODE {
				if engine.tokens_of(po.doc, po.node, &tt, engine.token_tape_take, alloc) != nil { return false }
			} else if po.doc != nil && len(po.nodes) > 0 {
				if engine.token_tape_take(&tt, .Array, "") != nil { return false }
				for n in po.nodes {
					if engine.tokens_of(po.doc, n, &tt, engine.token_tape_take, alloc) != nil { return false }
				}
				if engine.token_tape_take(&tt, .Close, "") != nil { return false }
			} else {
				if engine.token_tape_take(&tt, .Null, "") != nil { return false }
			}
		}
		if engine.token_tape_take(&tt, .Close, "") != nil { return false }
	}
	if engine.token_tape_take(&tt, .Close, "") != nil { return false }
	if doc, derr := engine.token_tape_document(&tt); derr == nil {
		return write_doc_line(osink, &doc, engine.spec_of_id(.Json), {indent = 2}, alloc)
	}
	return false
}

@(private = "file")
node_json_text :: proc(doc: ^tape.Document, node: tape.Node_Index, fallback: string, alloc: runtime.Allocator) -> (string, bool) {
	if doc == nil || node == tape.NO_NODE { return fallback if fallback != "" else "null", false }
	if txt, _, werr := engine.write(doc, engine.spec_of_id(.Json), {node = node}, alloc); werr == nil {
		return string(txt), true
	}
	return "null", false
}

@(private = "file", rodata)
FACT_JSON_NAMES := #partial [tape.Fact_Kind]string{
	.Comment        = "comment",
	.Comment_Inline = "comment_inline",
	.Comment_Foot   = "comment_foot",
	.Tag            = "tag",
	.Tag_Number     = "tag_number",
	.Anchor         = "anchor",
	.Attribute      = "attribute",
}

@(private = "file", rodata)
FACT_STEP_NAMES := #partial [tape.Fact_Kind]string{
	.Comment        = "@comment",
	.Comment_Inline = "@comment_inline",
	.Comment_Foot   = "@comment_foot",
	.Tag            = "@tag",
	.Tag_Number     = "@tag",
	.Anchor         = "@anchor",
}

@(private = "file")
Attr_KV :: struct {
	k, v: string,
}

@(private = "file")
free_attr_kvs :: proc(attrs: ^[dynamic]Attr_KV, alloc: runtime.Allocator) {
	for kv in attrs^ {
		delete(kv.k, alloc)
		delete(kv.v, alloc)
	}
	clear(attrs)
}

@(private = "file")
collect_node_attrs :: proc(doc: ^tape.Document, node: tape.Node_Index, out: ^[dynamic]Attr_KV, alloc: runtime.Allocator) {
	free_attr_kvs(out, alloc)
	if doc == nil || node == tape.NO_NODE || len(doc.facts) == 0 { return }
	for f in tape.facts_of(doc, node) {
		if f.kind != .Attribute { continue }
		kt, vt := tape.attribute(doc, f)
		kbuf := make([]u8, max(tape.text_room(doc, kt), 1), alloc)
		vbuf := make([]u8, max(tape.text_room(doc, vt), 1), alloc)
		ks, okk := tape.node_text(doc, kt, kbuf)
		vs, okv := tape.node_text(doc, vt, vbuf)
		if okk && okv {
			append(out, Attr_KV{k = strings.clone(ks, alloc), v = strings.clone(vs, alloc)})
		}
		delete(kbuf, alloc)
		delete(vbuf, alloc)
	}
	slice.sort_by(out[:], proc(a, b: Attr_KV) -> bool {
		return a.k < b.k if a.k != b.k else a.v < b.v
	})
}

@(private = "file")
write_fact_diff_line :: proc(sb: ^strings.Builder, steps: []tape.Step, prefix, name, old_v, new_v: string, has_old, has_new: bool) {
	strings.write_string(sb, "~ " if (has_old && has_new) else "- " if has_old else "+ ")
	write_steps(sb, steps, false)
	if len(steps) > 0 { strings.write_byte(sb, '.') }
	strings.write_string(sb, prefix)
	strings.write_string(sb, name)
	strings.write_string(sb, ": ")
	if has_old {
		write_json_escaped_string(sb, old_v)
		if has_new {
			strings.write_string(sb, " -> ")
			write_json_escaped_string(sb, new_v)
		}
	} else {
		write_json_escaped_string(sb, new_v)
	}
	strings.write_byte(sb, '\n')
}

@(private)
print_diff_changes :: proc(osink: ^Out_Stream, doc_a, doc_b: ^tape.Document, changes: []engine.Diff_Change, as_json: bool, file: string, alloc: runtime.Allocator) -> bool {
	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	old_attrs, new_attrs: [dynamic]Attr_KV
	old_attrs.allocator, new_attrs.allocator = alloc, alloc
	defer {
		free_attr_kvs(&old_attrs, alloc); delete(old_attrs)
		free_attr_kvs(&new_attrs, alloc); delete(new_attrs)
	}
	if file != "" && len(changes) > 0 && !as_json {
		fmt.sbprintf(&sb, "--- %s\n", file)
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}
	for c in changes {
		strings.builder_reset(&sb)
		ot, ow := c.old_text, false
		nt, nw := c.new_text, false
		if c.op != .Fact {
			if c.op != .Added { ot, ow = node_json_text(doc_a, c.old_node, c.old_text, alloc) }
			if c.op != .Removed { nt, nw = node_json_text(doc_b, c.new_node, c.new_text, alloc) }
		}
		defer {
			if ow { delete(ot, alloc) }
			if nw { delete(nt, alloc) }
		}
		if as_json {
			strings.write_string(&sb, `{"path":`)
			write_steps(&sb, c.path, true)
			fmt.sbprintf(&sb, ",\"op\":\"%s\"", DIFF_OP_NAMES[c.op])
			if c.op == .Fact {
				jname := FACT_JSON_NAMES[c.fact_kind]
				fmt.sbprintf(&sb, ",\"fact\":\"%s\"", jname if jname != "" else "fact")
			}
			if c.op != .Added {
				strings.write_string(&sb, `,"old":`)
				if c.op == .Fact { write_json_escaped_string(&sb, ot) } else { strings.write_string(&sb, ot if ot != "" else "null") }
			}
			if c.op != .Removed {
				strings.write_string(&sb, `,"new":`)
				if c.op == .Fact { write_json_escaped_string(&sb, nt) } else { strings.write_string(&sb, nt if nt != "" else "null") }
			}
			strings.write_string(&sb, "}\n")
		} else if c.op == .Fact && c.fact_kind == .Attribute {
			collect_node_attrs(doc_a, c.old_node, &old_attrs, alloc)
			collect_node_attrs(doc_b, c.new_node, &new_attrs, alloc)
			ia, ib := 0, 0
			for ia < len(old_attrs) || ib < len(new_attrs) {
				if ia < len(old_attrs) && ib < len(new_attrs) && old_attrs[ia].k == new_attrs[ib].k {
					key := old_attrs[ia].k
					end_a, end_b := ia + 1, ib + 1
					for end_a < len(old_attrs) && old_attrs[end_a].k == key { end_a += 1 }
					for end_b < len(new_attrs) && new_attrs[end_b].k == key { end_b += 1 }
					if end_a - ia == 1 && end_b - ib == 1 {
						if old_attrs[ia].v != new_attrs[ib].v {
							write_fact_diff_line(&sb, c.path, "&", key, old_attrs[ia].v, new_attrs[ib].v, true, true)
						}
					} else {
						pa, pb := ia, ib
						for pa < end_a || pb < end_b {
							if pa < end_a && pb < end_b && old_attrs[pa].v == new_attrs[pb].v {
								pa += 1; pb += 1
							} else if pb >= end_b || (pa < end_a && old_attrs[pa].v < new_attrs[pb].v) {
								write_fact_diff_line(&sb, c.path, "&", key, old_attrs[pa].v, "", true, false)
								pa += 1
							} else {
								write_fact_diff_line(&sb, c.path, "&", key, "", new_attrs[pb].v, false, true)
								pb += 1
							}
						}
					}
					ia, ib = end_a, end_b
				} else if ib >= len(new_attrs) || (ia < len(old_attrs) && old_attrs[ia].k < new_attrs[ib].k) {
					write_fact_diff_line(&sb, c.path, "&", old_attrs[ia].k, old_attrs[ia].v, "", true, false)
					ia += 1
				} else {
					write_fact_diff_line(&sb, c.path, "&", new_attrs[ib].k, "", new_attrs[ib].v, false, true)
					ib += 1
				}
			}
		} else if c.op == .Fact {
			step := FACT_STEP_NAMES[c.fact_kind]
			write_fact_diff_line(&sb, c.path, "", step if step != "" else "@fact", ot, nt, ot != "", nt != "" || ot == "")
		} else {
			fmt.sbprintf(&sb, "%c ", '+' if c.op == .Added else '-' if c.op == .Removed else '~')
			write_steps(&sb, c.path, false)
			#partial switch c.op {
			case .Added:   fmt.sbprintf(&sb, ": %s\n", nt)
			case .Removed: fmt.sbprintf(&sb, ": %s\n", ot)
			case .Changed: fmt.sbprintf(&sb, ": %s -> %s\n", ot, nt)
			}
		}
		if strings.builder_len(sb) > 0 && !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}
	return true
}

@(private = "file")
write_json_escaped_string :: proc(sb: ^strings.Builder, s: string) {
	hex := "0123456789abcdef"
	strings.write_byte(sb, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\b': strings.write_string(sb, `\b`)
		case '\f': strings.write_string(sb, `\f`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:
			if c < 0x20 {
				buf := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f]}
				strings.write_bytes(sb, buf[:])
			} else {
				strings.write_byte(sb, c)
			}
		}
	}
	strings.write_byte(sb, '"')
}

@(private)
write_steps :: proc(sb: ^strings.Builder, steps: []tape.Step, as_json: bool) {
	strings.write_byte(sb, '[' if as_json else '.')
	for s, i in steps {
		if as_json && i > 0 { strings.write_byte(sb, ',') }
		if v, ok := s.(tape.Name); ok {
			if as_json {
				write_json_escaped_string(sb, string(v))
			} else {
				fmt.sbprintf(sb, ".%s" if i > 0 else "%s", string(v))
			}
		} else if iv, iok := s.(tape.Index); iok {
			fmt.sbprintf(sb, "%d" if as_json else "[%d]", int(iv))
		} else if as_json {
			strings.write_string(sb, "null")
		}
	}
	if as_json { strings.write_byte(sb, ']') }
}

@(private = "file")
report_schema_compare :: proc(o: ^Options, old, new: ^engine.Schema_Description, new_path: string, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	c, err := schema.compare(old, new, {format_assert = o.format_assert}, alloc)
	if err != nil { fmt.wprintln(stderr_w, "stury: error: out of memory"); return EXIT_RUNTIME }
	defer schema.comparison_destroy(&c)

	proven := c.old_in_new.verdict == .Yes && c.new_in_old.verdict == .Yes
	exit_code := EXIT_FALSY
	switch o.compat {
	case .None:     exit_code = EXIT_OK if (proven && len(c.changes) == 0) else EXIT_FALSY
	case .Backward: exit_code = EXIT_OK if c.old_in_new.verdict == .Yes else EXIT_FALSY
	case .Forward:  exit_code = EXIT_OK if c.new_in_old.verdict == .Yes else EXIT_FALSY
	case .Full:     exit_code = EXIT_OK if proven else EXIT_FALSY
	}

	if is_ci_report(o.report) {
		bguard: Locked_Allocator
		balloc := locked_allocator_of(&bguard, alloc, o.budget.memory) if o.budget.memory > 0 else alloc
		defer if o.budget.memory > 0 { locked_allocator_destroy(&bguard) }

		ci_rep: CI_Report
		ci_report_init(&ci_rep, balloc, "stury diff --compat")
		defer ci_report_destroy(&ci_rep)
		_ = ci_report_add_target(&ci_rep, new_path, "<schema>")
		if exit_code != EXIT_OK && !ci_record_compat_findings(&ci_rep, o, new_path, &c, alloc) {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		if ecode, eok := ci_report_finish_emit(&ci_rep, o.report, osink, stderr_w, alloc); !eok { return ecode }
		return exit_code
	}

	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	for ch in c.changes {
		strings.builder_reset(&sb)
		os_txt, ns_txt := "none", "none"
		os_own, ns_own := false, false
		if ov, ok := ch.old.?; ok {
			if jt, jok := value_json_text(ov, alloc); jok { os_txt, os_own = jt, true }
		}
		if nv, ok := ch.new.?; ok {
			if jt, jok := value_json_text(nv, alloc); jok { ns_txt, ns_own = jt, true }
		}
		if o.diff_json {
			strings.write_string(&sb, `{"path":`)
			write_steps(&sb, ch.path, true)
			strings.write_string(&sb, `,"keyword":`)
			write_json_escaped_string(&sb, ch.keyword)
			if os_own { fmt.sbprintf(&sb, ",\"old\":%s", os_txt) }
			if ns_own { fmt.sbprintf(&sb, ",\"new\":%s", ns_txt) }
			fmt.sbprintf(&sb, ",\"effect\":\"%v\"}\n", ch.effect)
		} else {
			write_steps(&sb, ch.path, false)
			fmt.sbprintf(&sb, "  %s: %s -> %s  %v\n", ch.keyword, os_txt, ns_txt, ch.effect)
		}
		if os_own { delete(os_txt, alloc) }
		if ns_own { delete(ns_txt, alloc) }
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return EXIT_USAGE }
	}
	if !print_inclusion(osink, &sb, o.diff_json, "backward", c.old_in_new, "old", "new", alloc) ||
	   !print_inclusion(osink, &sb, o.diff_json, "forward", c.new_in_old, "new", "old", alloc) {
		return EXIT_USAGE
	}
	return exit_code
}

// The compact JSON text of `v`, owned by the caller. False when `v` has no JSON spelling.
@(private)
value_json_text :: proc(v: engine.Schema_Value, alloc: runtime.Allocator) -> (string, bool) {
	doc, ok := schema.value_document(v, alloc)
	if !ok { return "", false }
	defer tape.destroy_document(&doc)
	return json_text(&doc, alloc)
}

@(private)
json_text :: proc(doc: ^tape.Document, alloc: runtime.Allocator) -> (string, bool) {
	text, _, err := engine.write(doc, engine.spec_of_id(.Json), {}, alloc)
	if err != nil {
		delete(text, alloc)
		return "", false
	}
	return string(text), true
}

@(private = "file")
print_inclusion :: proc(osink: ^Out_Stream, sb: ^strings.Builder, as_json: bool, name: string, inc: schema.Inclusion, from, to: string, alloc: runtime.Allocator) -> bool {
	strings.builder_reset(sb)
	witness_doc := inc.witness
	witness, has_witness := "", len(witness_doc.nodes) > 0
	if has_witness {
		w, wok := json_text(&witness_doc, alloc)
		if !wok {
			has_witness = false
		} else {
			witness = w
		}
	}
	defer if has_witness { delete(witness, alloc) }
	if as_json {
		fmt.sbprintf(sb, "{{\"%s\":{{\"verdict\":\"%v\"", name, inc.verdict)
		if has_witness { fmt.sbprintf(sb, ",\"witness\":%s", witness) }
		if inc.reason != "" {
			strings.write_string(sb, `,"reason":`)
			write_json_escaped_string(sb, inc.reason)
		}
		strings.write_string(sb, "}}\n")
	} else {
		fmt.sbprintf(sb, "%s: %v", name, inc.verdict)
		if inc.verdict == .No {
			fmt.sbprintf(sb, ", %s passes %s and fails %s", witness, from, to)
		} else if inc.verdict == .Unknown && inc.reason != "" {
			fmt.sbprintf(sb, ", not proven at %s", inc.reason)
		}
		strings.write_byte(sb, '\n')
	}
	return out_stream_write(osink, transmute([]u8)strings.to_string(sb^))
}

// ---- `stury schema` ----

@(private = "file")
infer_one_desc :: proc(o: ^Options, path: string, stdin_override: Maybe([]u8), runner: ^tape.Runner, stderr_w: io.Writer, alloc: runtime.Allocator, xml_desc: ^engine.Schema_Description = nil) -> (engine.Schema_Description, int) {
	inf := schema.Inferred{ranges = o.ranges}
	defer schema.inferred_destroy(&inf)
	if code := infer_file_into(&inf, o, path, stdin_override, runner, stderr_w, alloc, xml_desc); code != EXIT_OK {
		return {}, code
	}
	out, ierr := schema.inferred(&inf, alloc)
	return out, EXIT_OK if ierr == nil else EXIT_RUNTIME
}

@(private = "file")
infer_file_into :: proc(inf: ^schema.Inferred, o: ^Options, path: string, stdin_override: Maybe([]u8), runner: ^tape.Runner, stderr_w: io.Writer, alloc: runtime.Allocator, xml_desc: ^engine.Schema_Description = nil) -> int {
	display := "<stdin>" if path == "-" else path
	sp, fr := detect_file_spec(o, path)
	ro := read_opts_of(o, sp, runner)
	se, ok_e := engine.entry_of_spec(sp)
	v, rok := read_input_view(path, stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(se))
	if !rok { return EXIT_RUNTIME if v.data_err else EXIT_USAGE }
	defer input_view_release(&v)
	src := v.data
	eff_fr := engine.Framing.Concatenated if (ok_e && fr == .Single && (se.family == .Json || se.family == .Yaml || se.family == .Cbor || se.family == .Msgpack)) else fr
	if ok_e && !se.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		it, ok := rec_loop_open(src, sp, eff_fr, ro, false, display, stderr_w, alloc)
		if !ok { return EXIT_RUNTIME }
		defer rec_loop_close(&it)
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil { _ = print_tape_error(stderr_w, display, err, src, sp); return EXIT_RUNTIME }
			doc, berr := engine.build(rec, sp, ro, alloc)
			if berr != nil { _ = print_tape_error(stderr_w, display, berr, rec, sp, false, src, rinfo.lo); return EXIT_RUNTIME }
			ierr := schema.infer_document(inf, &doc, tape.ROOT, alloc)
			tape.destroy_document(&doc)
			if ierr != nil { return EXIT_RUNTIME }
		}
		return EXIT_OK if it.tail_err == nil else EXIT_RUNTIME
	}
	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil { _ = print_tape_error(stderr_w, display, berr, src, sp); return EXIT_RUNTIME }
	defer tape.destroy_document(&doc)
	if ok_e && se.family == .Xml && o.xml_arrays == .Schema && xml_desc != nil {
		if nerr := engine.apply_xml_arrays(&doc, .Schema, xml_desc, alloc); nerr != nil {
			_ = print_tape_error(stderr_w, display, nerr, src, sp)
			return EXIT_RUNTIME
		}
	}
	return EXIT_OK if schema.infer_document(inf, &doc, tape.ROOT, alloc) == nil else EXIT_RUNTIME
}

// Writes schema document `doc` as the output format asks, or as JSON spelled by `json_opts` for none. `ind` is the indent
// of another format's text. `formatted_ok` is false when the document cannot be spelled that way, and `io_ok` when
// the output failed.
@(private = "file")
emit_schema_doc :: proc(osink: ^Out_Stream, doc: ^tape.Document, o: ^Options, json_opts: engine.Write_Options, ind: i8, alloc: runtime.Allocator) -> (formatted_ok, io_ok: bool) {
	if o.to_render != .None {
		ft, werr := write_doc_render(doc, o.to_render, {sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}, alloc)
		if werr != nil { return false, true }
		defer delete(ft, alloc)
		return true, out_stream_bytes_nl(osink, ft)
	}
	to, wopts := engine.spec_of_id(.Json), json_opts
	if o.has_to && !(o.to_spec == engine.spec_of_id(.Json) && o.to_framing == .Single) {
		to, wopts = o.to_spec, make_write_opts(o, o.to_spec, ind)
	}
	ft, _, ferr := engine.write(doc, to, wopts, alloc)
	if ferr != nil { return false, true }
	defer delete(ft, alloc)
	return true, out_stream_bytes_nl(osink, ft)
}

run_schema :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	fast_exit := rctx_fast_exit(rctx)
	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	switch o.schema_verb {
	case .None:
		fmt.wprintln(stderr_w, "stury: schema takes infer, sample, odin, check, or diff")
		return EXIT_USAGE
	case .Check:
		return run_check(o, stdin_override, stdout_w, stderr_w, runner, alloc, rctx)
	case .Diff:
		if !o.diff_shape && o.old_schema == "" && o.new_schema == "" {
			o.schema_flag_set = true
		}
		return run_diff(o, stdin_override, stdout_w, stderr_w, runner, alloc, rctx)
	case .Infer:
		inf := schema.Inferred{ranges = o.ranges}
		defer if !fast_exit { schema.inferred_destroy(&inf) }
		fb := [1]string{"-"}
		paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
		has_open_err, has_fault := false, false
		for p in paths {
			if walk_report_unlisted(o, p, stderr_w) {
				has_open_err = true
				continue
			}
			if code := infer_file_into(&inf, o, p, stdin_override, runner, stderr_w, alloc); code != EXIT_OK {
				if code == EXIT_USAGE {
					has_open_err = true
				} else {
					has_fault = true
				}
			}
		}
		if has_open_err { return EXIT_USAGE }
		if has_fault { return EXIT_RUNTIME }
		desc, ierr := schema.inferred(&inf, alloc)
		if ierr != nil { return EXIT_RUNTIME }
		defer if !fast_exit { engine.destroy_schema_description(&desc) }
		jopts := engine.Write_Options{indent = 0 if o.compact else u8(max(o.indent, 0)), tab = o.tab && !o.compact}
		sdoc, werr := schema.write_schema(&desc, alloc)
		if werr.kind != .None {
			fmt.wprintf(stderr_w, "stury: error: %s\n", werr.message)
			schema.error_destroy(&werr)
			return EXIT_RUNTIME
		}
		defer if !fast_exit { tape.destroy_document(&sdoc) }
		fok, iok := emit_schema_doc(&osink, &sdoc, o, jopts, i8(jopts.indent), alloc)
		if !fok { fmt.wprintln(stderr_w, "stury: error formatting inferred schema"); return EXIT_RUNTIME }
		return report_stdout_error(stderr_w, osink.io_err) if (!iok || !out_stream_flush(&osink)) else EXIT_OK
	case .Sample, .Odin:
		spath := o.files[0] if len(o.files) == 1 else o.schema_file
		if spath == "" || len(o.files) > 1 {
			verb_name := "sample" if o.schema_verb == .Sample else "odin"
			fmt.wprintf(stderr_w, "stury: schema %s takes one schema file\n", verb_name)
			return EXIT_USAGE
		}
		sc, _, ok := compile_schema_file(o, spath, stderr_w, alloc, stdin_override)
		if !ok { return EXIT_USAGE }
		defer if !fast_exit { schema.destroy(sc) }

		if o.schema_verb == .Sample {
			SOut :: struct { osink: ^Out_Stream, o: ^Options, json_opts: engine.Write_Options, alloc: runtime.Allocator, is_yaml: bool, emitted: int }
			to_is_yaml := false
			if o.has_to && o.to_render == .None {
				if te, tok := engine.entry_of_spec(o.to_spec); tok && te.family == .Yaml { to_is_yaml = true }
			}
			sout := SOut{
				osink = &osink, o = o, alloc = alloc, is_yaml = to_is_yaml,
				json_opts = {indent = u8(max(o.indent, 0)) if o.indent_set && !o.compact else 0, tab = o.tab && !o.compact},
			}
			sopts := schema.Sample_Options{seed = o.seed, count = o.count if o.count > 0 else 1, invalid = o.invalid, format_assert = o.format_assert, comments = o.comments}
			serr := schema.sample_each(sc.description, sopts, proc(doc: ^tape.Document, user: rawptr) {
				so := (^SOut)(user)
				if so.osink.failed { return }
				if so.is_yaml && so.emitted > 0 {
					if !out_stream_write(so.osink, transmute([]u8)string("---\n")) { return }
				}
				if fok, _ := emit_schema_doc(so.osink, doc, so.o, so.json_opts, so.o.indent if so.o.indent_set else 0, so.alloc); !fok {
					if text, _, werr := engine.write(doc, engine.spec_of_id(.Json), so.json_opts, so.alloc); werr == nil {
						defer delete(text, so.alloc)
						_ = out_stream_bytes_nl(so.osink, text)
					}
				}
				so.emitted += 1
			}, &sout, alloc)
			if osink.failed || !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
			if serr.kind != .None {
				fmt.wprintf(stderr_w, "stury: error: schema sample %s: %s\n", spath, serr.message)
				schema.error_destroy(&serr)
				return EXIT_FALSY
			}
			return EXIT_OK
		}
		pkg := strings.clone(o.schema_package, alloc) if o.schema_package != "" else strings.to_snake_case(filepath.short_stem(spath), alloc)
		defer delete(pkg, alloc)
		if pkg == "" { pkg = strings.clone("schema_types", alloc) }
		src, oerr := model.write_odin(sc.description, pkg, o.format_assert, alloc)
		if oerr != nil {
			me, is_model := oerr.(model.Model_Error)
			if is_model {
				if me.operand != "" && me.want.text != "" {
					fmt.wprintf(stderr_w, "stury: error: schema odin %s: %s %s\n", spath, me.operand, me.want.text)
				} else if me.operand != "" || me.want.text != "" {
					fmt.wprintf(stderr_w, "stury: error: schema odin %s: %s\n", spath, me.operand if me.operand != "" else me.want.text)
				} else {
					fmt.wprintf(stderr_w, "stury: error: schema odin %s: %v\n", spath, me.kind)
				}
			} else {
				fmt.wprintf(stderr_w, "stury: error: schema odin %s: %v\n", spath, oerr)
			}
			model.error_destroy(oerr, alloc)
			return EXIT_FALSY
		}
		defer delete(src, alloc)
		return report_stdout_error(stderr_w, osink.io_err) if (!out_stream_bytes(&osink, transmute([]u8)src) || !out_stream_flush(&osink)) else EXIT_OK
	}
	return EXIT_USAGE
}
