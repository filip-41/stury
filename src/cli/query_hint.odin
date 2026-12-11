package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

// TTY-gated "did you mean" suggestions for plain filters.

@(private = "file")
TTY_HINT_MAX_BYTES :: 256 * 1024
@(private = "file")
TTY_HINT_MAX_KEYS :: 256
@(private = "file")
TTY_HINT_MAX_KEY_LEN :: 96

@(private)
should_emit_tty_field_hint :: proc "contextless" (o: ^Options) -> bool {
	if o == nil { return false }
	return o.stderr_is_tty && !o.raw && !o.exit_status &&
		!o.jsonpath && !o.sql && !o.null_input && !o.raw_input &&
		!o.stream && !o.slurp && !o.explain && !needs_provenance(o) && !o.follow && !o.each
}

@(private = "file")
tty_hint_ascii_lower :: #force_inline proc "contextless" (c: u8) -> u8 {
	return c + ('a' - 'A') if (c >= 'A' && c <= 'Z') else c
}

// Computes Damerau-Levenshtein edit distance (transpositions cost 1), returning 3 if > 2.
@(private)
tty_hint_edit_dist :: proc "contextless" (a, b: string, fold_case: bool) -> int {
	na, nb := len(a), len(b)
	if na == 0 || nb == 0 || na > TTY_HINT_MAX_KEY_LEN || nb > TTY_HINT_MAX_KEY_LEN {
		return 3
	}
	if abs(na - nb) > 2 {
		return 3
	}
	row0: [TTY_HINT_MAX_KEY_LEN + 1]int
	row1: [TTY_HINT_MAX_KEY_LEN + 1]int
	row2: [TTY_HINT_MAX_KEY_LEN + 1]int
	prev2, prev1, curr := row0[:], row1[:], row2[:]
	for j in 0 ..= nb { prev1[j] = j }
	for i in 1 ..= na {
		curr[0] = i
		ca := tty_hint_ascii_lower(a[i - 1]) if fold_case else a[i - 1]
		ca_prev := (tty_hint_ascii_lower(a[i - 2]) if fold_case else a[i - 2]) if i > 1 else 0
		row_min := curr[0]
		for j in 1 ..= nb {
			cb := tty_hint_ascii_lower(b[j - 1]) if fold_case else b[j - 1]
			cost := 0 if ca == cb else 1
			d := min(prev1[j] + 1, curr[j - 1] + 1, prev1[j - 1] + cost)
			if i > 1 && j > 1 {
				cb_prev := tty_hint_ascii_lower(b[j - 2]) if fold_case else b[j - 2]
				if ca == cb_prev && ca_prev == cb {
					d = min(d, prev2[j - 2] + 1)
				}
			}
			curr[j] = d
			if d < row_min { row_min = d }
		}
		if row_min > 2 {
			return 3
		}
		prev2, prev1, curr = prev1, curr, prev2
	}
	return prev1[nb]
}

@(private = "file")
tty_hint_append_step :: proc(sb: ^strings.Builder, step: tape.Step) {
	switch s in step {
	case tape.Name:
		name := string(s)
		if is_jq_ident(name) {
			fmt.sbprintf(sb, ".%s", name)
		} else {
			fmt.sbprintf(sb, "[%q]", name)
		}
	case tape.Index:
		fmt.sbprintf(sb, "[%d]", int(s))
	case tape.All:
		strings.write_string(sb, "[]")
	case tape.Slice:
		strings.write_string(sb, "[:]")
	case tape.Descend:
		strings.write_string(sb, "..")
	}
}

@(private = "file")
tty_hint_format_path :: proc(prefix: []tape.Step, leaf_key: string, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 48, alloc)
	need_dot := false
	if len(prefix) > 0 {
		switch s0 in prefix[0] {
		case tape.Name:
			need_dot = !is_jq_ident(string(s0))
		case tape.Index, tape.All, tape.Slice:
			need_dot = true
		case tape.Descend:
		}
	} else {
		need_dot = !is_jq_ident(leaf_key)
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

@(private = "file")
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
		ci := tty_hint_edit_dist(wanted, cand, fold_case = true)
		if ci > max_dist { continue }
		cs := tty_hint_edit_dist(wanted, cand, fold_case = false)
		if best_len == 0 || ci < best_ci || (ci == best_ci && (cs < best_cs || (cs == best_cs && cand < string(best_buf[:best_len])))) {
			copy(best_buf[:], cand)
			best_len = len(cand)
			best_ci = ci
			best_cs = cs
		}
	}
	if best_len == 0 {
		return "", false
	}
	cloned, aerr := strings.clone(string(best_buf[:best_len]), alloc)
	if aerr != nil { return "", false }
	return cloned, true
}

@(private = "file")
find_missing_field_in_doc :: proc(paths: []query.Demand_Path, doc: ^tape.Document, start_root: tape.Node_Index, alloc: runtime.Allocator) -> (missing_path, suggested_path: string, found: bool) {
	if doc == nil || len(doc.nodes) == 0 { return "", "", false }
	r := tape.Reader{doc = doc}
	for dp in paths {
		cur := start_root
		for step, si in dp.steps {
			if int(cur) >= len(doc.nodes) { break }
			switch s in step {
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
				break
			case tape.Index:
				if doc.nodes[cur].kind != .Array { break }
				if elem, pres := tape.element(r, cur, int(s)); pres == .Found {
					cur = elem
					continue
				}
				break
			case tape.All:
				if doc.nodes[cur].kind == .Array {
					if elem, pres := tape.element(r, cur, 0); pres == .Found {
						cur = elem
						continue
					}
				}
				break
			case tape.Slice, tape.Descend:
				break
			}
			break
		}
	}
	return "", "", false
}

// Inspects the first document of `src` against `paths` for a missing object key with a close
// sibling key (edit distance <= 2). Returns owned `(missing_path, suggested_path)` when found.
@(private)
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
	doc, berr := engine.build(rec_bytes, sp, local_ro, alloc)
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

@(private)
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
		defer {
			delete(hm, alloc)
			delete(hs, alloc)
		}
		fmt.wprintf(stderr_w, "stury: hint: field %q not found; did you mean %q?\n", hm, hs)
	}
}

@(private)
should_emit_csv_infer_hint :: proc "contextless" (o: ^Options) -> bool {
	if o == nil { return false }
	return o.stderr_is_tty && !o.raw && !o.exit_status &&
		!o.jsonpath && !o.null_input && !o.raw_input &&
		!o.stream && !o.explain && !needs_provenance(o) && !o.follow && !o.each &&
		!o.infer && !o.dsv_in.infer
}

@(private)
maybe_emit_csv_infer_hint :: proc(
	o: ^Options,
	sp: engine.Spec,
	has_num_cmp: bool,
	emitted: ^bool,
	stderr_w: io.Writer,
) {
	if emitted^ || !has_num_cmp || stderr_w.procedure == nil || !should_emit_csv_infer_hint(o) {
		return
	}
	if fe, ok := engine.entry_of_spec(sp); ok && fe.tabular {
		emitted^ = true
		fmt.wprintln(stderr_w, "stury: hint: CSV/TSV cells are strings by default; pass --infer for numeric comparisons")
	}
}

@(private)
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

@(private)
sql_saw_str_num_cmp :: proc(sh: ^Shared_Query_State, worker: ^Query_Worker) -> bool {
	if worker != nil && worker.sql_run.ec.saw_str_num_cmp {
		return true
	}
	if sh != nil && sh.cfg != nil && sync.atomic_load(&sh.cfg.sql_saw_str_num_cmp) != 0 {
		return true
	}
	return false
}

@(private)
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
	if sql_saw_str_num_cmp(sh, worker) || (static_num_cmp && should_emit_csv_infer_hint(o)) {
		emitted^ = true
		fmt.wprintln(stderr_w, "stury: hint: CSV/TSV cells are strings by default; pass --infer for numeric comparisons")
	}
}
