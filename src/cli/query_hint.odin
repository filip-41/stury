package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// TTY-gated "did you mean" suggestions for plain filters.

@(private = "file")
TTY_HINT_MAX_BYTES :: 256 * 1024
@(private = "file")
TTY_HINT_MAX_KEYS :: 256
@(private = "file")
TTY_HINT_MAX_KEY_LEN :: 96

@(private = "file")
CSV_INFER_HINT_MSG :: "stury: hint: CSV/TSV cells are strings by default; pass --infer for numeric comparisons"

@(private, optimization_mode = "favor_size")
should_emit_tty_hint :: proc "contextless" (o: ^Options, csv_infer := false) -> bool {
	if o == nil { return false }
	if !o.stderr_is_tty || o.raw || o.exit_status || o.jsonpath || o.null_input || o.raw_input ||
		o.stream || o.explain || needs_provenance(o) || o.follow || o.each {
		return false
	}
	if csv_infer { return !o.infer && !o.dsv_in.infer }
	return !o.sql && !o.slurp
}

@(private = "file", optimization_mode = "favor_size")
tty_hint_append_step :: proc(sb: ^strings.Builder, step: tape.Step) {
	engine.append_step_text(sb, step, bracket_quote = true, show_bounds = false)
}

@(private = "file", optimization_mode = "favor_size")
tty_hint_format_path :: proc(prefix: []tape.Step, leaf_key: string, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 48, alloc)
	need_dot := !spell.is_simple_ident(leaf_key)
	if len(prefix) > 0 {
		#partial switch s0 in prefix[0] {
		case tape.Name:   need_dot = !spell.is_simple_ident(string(s0))
		case tape.Descend: need_dot = false
		case:             need_dot = true
		}
	}
	if need_dot {
		strings.write_byte(&sb, '.')
	}
	for step in prefix {
		tty_hint_append_step(&sb, step)
	}
	tty_hint_append_step(&sb, tape.Name(leaf_key))
	return strings.to_string(sb)
}

@(private = "file", optimization_mode = "favor_size")
tty_hint_closest_key :: proc(r: tape.Reader, obj: tape.Node_Index, wanted: string, alloc: runtime.Allocator) -> (best: string, ok: bool) {
	if len(wanted) == 0 || len(wanted) > TTY_HINT_MAX_KEY_LEN {
		return "", false
	}
	it, _, cerr := tape.children(r, obj, alloc)
	if cerr != nil { return "", false }
	defer tape.destroy_children(&it)

	max_dist := 0 if len(wanted) <= 1 else (1 if len(wanted) <= 2 else 2)
	best_buf: [TTY_HINT_MAX_KEY_LEN]u8
	best_len := 0
	best_ci := 3
	best_cs := 4
	key_buf: [TTY_HINT_MAX_KEY_LEN]u8
	seen := 0
	for seen < TTY_HINT_MAX_KEYS {
		knode, _, pres := tape.next_child(r, &it, .Last)
		if pres != .Found { break }
		seen += 1
		tok: tape.Token
		if knode != tape.NO_NODE {
			if tape.text_room(r.doc, knode) > len(key_buf) { continue }
			tok = r.doc.nodes[knode]
		} else if it.keys_n != 0 {
			tok = tape.cell_key(r, it)
		} else {
			continue
		}
		cand, kowned, kst := tape.decode_text(r.doc, tok, key_buf[:], alloc)
		defer if kowned != nil { delete(kowned, alloc) }
		if kst != .Ok || len(cand) == 0 || len(cand) > TTY_HINT_MAX_KEY_LEN || cand == wanted { continue }
		if spell.did_you_mean_better(wanted, cand, string(best_buf[:best_len]), max_dist, &best_ci, &best_cs) {
			copy(best_buf[:], cand)
			best_len = len(cand)
		}
	}
	if best_len == 0 {
		return "", false
	}
	cloned, aerr := strings.clone(string(best_buf[:best_len]), alloc)
	if aerr != nil { return "", false }
	return cloned, true
}

@(private = "file", optimization_mode = "favor_size")
find_missing_field_in_doc :: proc(paths: []query.Demand_Path, doc: ^tape.Document, start_root: tape.Node_Index, alloc: runtime.Allocator) -> (missing_path, suggested_path: string, found: bool) {
	if doc == nil || len(doc.nodes) == 0 { return "", "", false }
	r := tape.Reader{doc = doc}
	for dp in paths {
		cur := start_root
		for step, si in dp.steps {
			if uint(cur) >= uint(len(doc.nodes)) { break }
			#partial switch s in step {
			case tape.Name:
				if doc.nodes[cur].kind != .Object { break }
				wanted := string(s)
				if child, pres := tape.member(r, cur, wanted); pres == .Found {
					cur = child
					continue
				}
				if best_key, ok := tty_hint_closest_key(r, cur, wanted, alloc); ok {
					defer delete(best_key, alloc)
					return tty_hint_format_path(dp.steps[:si], wanted, alloc), tty_hint_format_path(dp.steps[:si], best_key, alloc), true
				}
			case tape.Index:
				if doc.nodes[cur].kind != .Array { break }
				if elem, pres := tape.element(r, cur, int(s)); pres == .Found {
					cur = elem
					continue
				}
			case tape.All:
				if doc.nodes[cur].kind == .Array {
					if elem, pres := tape.element(r, cur, 0); pres == .Found {
						cur = elem
						continue
					}
				}
			}
			break
		}
	}
	return "", "", false
}

// Inspects the first document of `src` against `paths` for a missing object key with a close
// sibling key (edit distance <= 2). Returns owned `(missing_path, suggested_path)` when found.
@(private, optimization_mode = "favor_size")
find_missing_field_suggestion :: proc(
	paths: []query.Demand_Path,
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	alloc: runtime.Allocator,
) -> (missing_path, suggested_path: string, found: bool) {
	if len(paths) == 0 || len(src) == 0 {
		return "", "", false
	}
	e, ok := engine.entry_of_spec(sp)
	if !ok { return "", "", false }
	local_ro := ro
	local_ro.runner = nil
	eff_fr := promote_single_framing(e, fr)
	rec_bytes := src
	doc: tape.Document
	berr: tape.Error
	if e.family == .Bstury {
		if len(src) == 0 || len(src) > TTY_HINT_MAX_BYTES {
			return "", "", false
		}
		doc, berr = engine.bstury_build_at(src, 0, local_ro, alloc)
	} else {
		if !e.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
			it, iok := rec_loop_open(src, sp, eff_fr, local_ro, true, "", io.Writer{}, alloc)
			if !iok { return "", "", false }
			defer rec_loop_close(&it)
			got_rec := false
			for rec, _, err in rec_loop_next(&it) {
				if err != nil { continue }
				rec_bytes = rec
				got_rec = true
				break
			}
			if !got_rec { return "", "", false }
		}
		if len(rec_bytes) == 0 || len(rec_bytes) > TTY_HINT_MAX_BYTES {
			return "", "", false
		}
		doc, berr = engine.build(rec_bytes, sp, local_ro, alloc)
	}
	if berr != nil { return "", "", false }
	defer tape.destroy_document(&doc)

	start_root := tape.ROOT
	if e.tabular && len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Array {
		if first_row, pres := tape.element({doc = &doc}, tape.ROOT, 0); pres == .Found {
			start_root = first_row
		}
	}
	return find_missing_field_in_doc(paths, &doc, start_root, alloc)
}

@(private, optimization_mode = "favor_size")
emit_tty_field_hint :: proc(
	paths: []query.Demand_Path,
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) {
	if stderr_w.procedure == nil { return }
	if hm, hs, hok := find_missing_field_suggestion(paths, src, sp, fr, ro, alloc); hok {
		flush_tty_field_hint(&hm, &hs, stderr_w, alloc)
	}
}

@(private, optimization_mode = "favor_size")
flush_tty_field_hint :: proc(missing, suggest: ^string, stderr_w: io.Writer, alloc: runtime.Allocator) {
	if suggest^ == "" { return }
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: hint: field %q not found; did you mean %q?\n", missing^, suggest^)
	}
	delete(missing^, alloc); missing^ = ""
	delete(suggest^, alloc); suggest^ = ""
}

@(private, optimization_mode = "favor_size")
maybe_emit_csv_infer_hint :: proc(
	o: ^Options,
	sp: engine.Spec,
	emitted: ^bool,
	stderr_w: io.Writer,
) {
	if emitted^ || stderr_w.procedure == nil || !should_emit_tty_hint(o, csv_infer = true) {
		return
	}
	if fe, ok := engine.entry_of_spec(sp); ok && fe.tabular {
		emitted^ = true
		fmt.wprintln(stderr_w, CSV_INFER_HINT_MSG)
	}
}

@(private = "file", optimization_mode = "favor_size")
aux_set_has_tabular :: proc "contextless" (sh: ^Shared_Query_State) -> bool {
	if sh == nil || !sh.has_aux { return false }
	for &b in sh.aux_set.bindings {
		if fe, ok := engine.entry_of_spec(b.spec); ok && fe.tabular {
			if sh.sql_prog == nil { return true }
			if _, ref := query.aux_named_for(&sh.sql_prog.doc_plan, b.name); ref { return true }
			if _, ref := query.aux_named_for(&sh.sql_prog.plan, b.name); ref { return true }
		}
	}
	return false
}

@(private, optimization_mode = "favor_size")
paths_any_tabular :: proc(o: ^Options, paths: []string, alloc: runtime.Allocator) -> bool {
	for p in paths {
		psp, _ := detect_file_spec(o, p, alloc)
		if pfe, pok := engine.entry_of_spec(psp); pok && pfe.tabular {
			return true
		}
	}
	return false
}

@(private, optimization_mode = "favor_size")
maybe_emit_sql_csv_infer_hint :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	has_tabular_input: bool,
	static_num_cmp: bool,
	emitted: ^bool,
	stderr_w: io.Writer,
) {
	if emitted^ || o == nil || !o.sql || o.infer || o.dsv_in.infer || o.explain || needs_provenance(o) || o.exit_status || stderr_w.procedure == nil {
		return
	}
	if !(has_tabular_input || aux_set_has_tabular(sh)) {
		return
	}
	saw_cmp := (worker != nil && worker.sql_run.ec.saw_str_num_cmp) || (sh != nil && sh.cfg != nil && sync.atomic_load(&sh.cfg.sql_saw_str_num_cmp) != 0)
	if saw_cmp || (static_num_cmp && should_emit_tty_hint(o, csv_infer = true)) {
		emitted^ = true
		fmt.wprintln(stderr_w, CSV_INFER_HINT_MSG)
	}
}

@(private, optimization_mode = "favor_size")
maybe_emit_sql_arg_type_warning :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	warned_mask: ^u64,
	stderr_w: io.Writer,
) {
	if o == nil || !o.sql || o.explain || len(o.vars) == 0 || stderr_w.procedure == nil {
		return
	}
	mask: u64
	if worker != nil {
		mask |= worker.sql_run.ec.param_str_num_mask
	}
	if sh != nil && sh.cfg != nil {
		mask |= sync.atomic_load(&sh.cfg.sql_param_str_num_mask)
	}
	pending := mask &~ warned_mask^
	if pending == 0 {
		return
	}
	lim := min(len(o.vars), 64)
	for i in 0 ..< lim {
		bit := u64(1) << u64(i)
		if (pending & bit) == 0 { continue }
		vs := o.vars[i]
		if vs.kind != .Arg { continue }
		warned_mask^ |= bit
		fmt.wprintf(stderr_w, "stury: warning: --arg %s binds string %q, compared against a number (strict typing: no coercion); use --argjson %s <value> for a numeric parameter\n", vs.name, vs.raw, vs.name)
	}
}
