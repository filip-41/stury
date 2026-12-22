package engine

import "base:runtime"
import "core:bytes"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import schema_check "stury:lib/schema/check"

// Freestanding syntax- and schema-aware 3-way structural merge engine.

Check_Plan :: schema_check.Plan

Merge_Strategy :: enum u8 {
	Marker,
	Ours,
	Theirs,
}

Merge_Conflict_Kind :: enum u8 {
	Modify_Modify,
	Modify_Delete,
	Delete_Modify,
	Add_Add,
	Array_Insert,
	Fact_Conflict,
	Schema_Violation,
	Text_Conflict,
}

Merge_Conflict :: struct {
	path:   string,
	kind:   Merge_Conflict_Kind,
	detail: string,
}

@(private)
Tree_Conflict :: struct {
	steps:           [dynamic]tape.Step,
	path:            string,
	kind:            Merge_Conflict_Kind,
	detail:          string,
	base_node:       tape.Node_Index,
	ours_node:       tape.Node_Index,
	theirs_node:     tape.Node_Index,
	base_key_node:   tape.Node_Index,
	ours_key_node:   tape.Node_Index,
	theirs_key_node: tape.Node_Index,
}

Merge_Options :: struct {
	strategy:       Merge_Strategy,
	keys:           []diff.Key_Rule,
	facts:          bool,
	diff3_markers:  bool,
	marker_size:    int,
	ours_label:     string,
	base_label:     string,
	theirs_label:   string,
	reflow:         bool,
	edit_anchors:   bool,
	fallback_diff3: bool,
	schema_plan:    ^schema_check.Plan,
	schema_opts:    schema_check.Options,
	read:           tape.Options,
	budget:         tape.Budget,
	seed:           u64,
}

Merge_Outcome :: enum u8 {
	Clean,
	Conflict,
	Fallback_Clean,
	Fallback_Conflict,
	Error,
}

Merge_Result :: struct {
	bytes:      []u8,
	outcome:    Merge_Outcome,
	conflicts:  []Merge_Conflict,
	schema_res: schema_check.Result,
	err_detail: string,
	allocator:  runtime.Allocator,
}

@(private)
destroy_merge_conflicts :: proc(conflicts: []Merge_Conflict, alloc: runtime.Allocator) {
	for c in conflicts {
		if len(c.path) > 0 { delete(c.path, alloc) }
		if len(c.detail) > 0 { delete(c.detail, alloc) }
	}
}

@(private)
destroy_tree_conflicts :: proc(conflicts: []Tree_Conflict, alloc: runtime.Allocator) {
	for &c in conflicts {
		for st in c.steps {
			if name, ok := st.(tape.Name); ok && len(name) > 0 {
				delete(string(name), alloc)
			}
		}
		if len(c.steps) > 0 { delete(c.steps) }
		if len(c.path) > 0 { delete(c.path, alloc) }
		if len(c.detail) > 0 { delete(c.detail, alloc) }
	}
}

merge_result_destroy :: proc(res: ^Merge_Result) {
	if res == nil {
		return
	}
	schema_check.result_destroy(&res.schema_res)
	if res.allocator.procedure != nil {
		if len(res.bytes) > 0 { delete(res.bytes, res.allocator) }
		if len(res.conflicts) > 0 {
			destroy_merge_conflicts(res.conflicts, res.allocator)
			delete(res.conflicts, res.allocator)
		}
		if len(res.err_detail) > 0 { delete(res.err_detail, res.allocator) }
	}
	res^ = {}
}

@(private = "file")
clone_bytes :: proc(src: []u8, alloc: runtime.Allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	out = make([]u8, len(src), alloc) or_return
	copy(out, src)
	return out, nil
}

@(private = "file")
clone_str_opt :: proc(s: string, alloc: runtime.Allocator) -> string {
	if len(s) == 0 { return "" }
	b, err := make([]u8, len(s), alloc)
	if err != nil { return "" }
	copy(b, s)
	return string(b)
}

@(private = "file")
export_tree_conflicts :: proc(tcs: []Tree_Conflict, alloc: runtime.Allocator) -> (out: []Merge_Conflict, err: runtime.Allocator_Error) {
	if len(tcs) == 0 {
		return nil, nil
	}
	out = make([]Merge_Conflict, len(tcs), alloc) or_return
	for &tc, i in tcs {
		out[i] = {
			path   = tc.path,
			kind   = tc.kind,
			detail = tc.detail,
		}
		tc.path = ""
		tc.detail = ""
	}
	return out, nil
}

@(private = "file")
run_schema_post_check :: proc(res: ^Merge_Result, spec: Spec, opts: Merge_Options, alloc: runtime.Allocator, allow_multidoc := true) {
	if opts.schema_plan == nil || (res.outcome != .Clean && res.outcome != .Fallback_Clean) {
		return
	}
	sopts := opts.schema_opts
	if sopts.budget.depth == 0 && opts.budget.depth > 0 { sopts.budget.depth = opts.budget.depth }
	if sopts.budget.memory == 0 && opts.budget.memory > 0 { sopts.budget.memory = opts.budget.memory }
	if sopts.budget.nodes == 0 && opts.budget.nodes > 0 { sopts.budget.nodes = opts.budget.nodes }
	if sopts.budget.expansion == 0 && opts.budget.expansion > 0 { sopts.budget.expansion = opts.budget.expansion }
	if sopts.format == nil && opts.read.format != nil { sopts.format = opts.read.format }
	sres := check_schema(res.bytes, spec, opts.schema_plan, sopts, nil, alloc)
	if sres.valid {
		schema_check.result_destroy(&sres)
		return
	}
	if allow_multidoc {
		if e, eok := entry_of_spec(spec); eok && e.family == .Yaml {
			ro := opts.read
			if ro.budget == {} { ro.budget = opts.budget }
			if docs, _, ok := split_yaml_docs(res.bytes, spec, ro, alloc); ok && len(docs) > 1 {
				defer { for &d in docs { tape.destroy_document(&d) }; delete(docs) }
				schema_check.result_destroy(&sres)
				all_conflicts: [dynamic]Merge_Conflict
				all_conflicts.allocator = alloc
				any_conflict := false
				for &d in docs {
					check_single_yaml_doc_schema(d.src, spec, opts, &all_conflicts, &any_conflict, alloc)
				}
				if any_conflict {
					res.outcome = .Conflict
					res.conflicts = all_conflicts[:]
				} else {
					delete(all_conflicts)
				}
				return
			} else if ok {
				for &d in docs { tape.destroy_document(&d) }
				delete(docs)
			}
		}
	}
	res.outcome = .Conflict
	res.schema_res = sres
	conflicts, aerr := make([]Merge_Conflict, 1, alloc)
	if aerr == nil {
		conflicts[0] = {
			path   = clone_str_opt(sres.err.instance_location, alloc),
			kind   = .Schema_Violation,
			detail = clone_str_opt("merged document violates schema", alloc),
		}
		res.conflicts = conflicts
	}
}

@(private = "file")
run_diff3_fallback :: proc(base_src, ours_src, theirs_src: []u8, spec: Spec, opts: Merge_Options, alloc: runtime.Allocator) -> Merge_Result {
	out, has_c, err := merge_lines_diff3(base_src, ours_src, theirs_src, opts, alloc)
	if err != nil {
		return {outcome = .Error, err_detail = clone_str_opt("out of memory during diff3 fallback", alloc), allocator = alloc}
	}
	res := Merge_Result{
		bytes     = out,
		outcome   = .Fallback_Conflict if has_c else .Fallback_Clean,
		allocator = alloc,
	}
	if has_c {
		cs, cerr := make([]Merge_Conflict, 1, alloc)
		if cerr == nil {
			cs[0] = {
				kind   = .Text_Conflict,
				detail = clone_str_opt("line-based diff3 conflict", alloc),
			}
			res.conflicts = cs
		}
	} else {
		run_schema_post_check(&res, spec, opts, alloc)
	}
	return res
}

// Performs a 3-way structural merge on already-built documents.
@(require_results)
merge_documents :: proc(
	base_doc, ours_doc, theirs_doc: ^tape.Document,
	spec: Spec,
	opts := Merge_Options{},
	allocator := context.allocator,
) -> Merge_Result {
	if base_doc == nil || ours_doc == nil || theirs_doc == nil {
		return {outcome = .Error, err_detail = clone_str_opt("merge requires base, ours, and theirs documents", allocator), allocator = allocator}
	}
	e, eok := entry_of_spec(spec)
	if !eok {
		return {outcome = .Error, err_detail = clone_str_opt("unknown format spec", allocator), allocator = allocator}
	}

	ov: edit.Overlay
	if ierr := edit.init(&ov, ours_doc, allocator); ierr != nil {
		return {outcome = .Error, err_detail = clone_str_opt("cannot initialize overlay", allocator), allocator = allocator}
	}
	defer edit.destroy(&ov)

	tconflicts, needs_fb, terr := merge_tree_into_overlay(base_doc, ours_doc, theirs_doc, &ov, opts, allocator)
	if terr != nil {
		if opts.fallback_diff3 && !e.binary {
			return run_diff3_fallback(base_doc.src, ours_doc.src, theirs_doc.src, spec, opts, allocator)
		}
		return {outcome = .Error, err_detail = clone_str_opt("structural merge failed", allocator), allocator = allocator}
	}
	if needs_fb {
		if opts.fallback_diff3 && !e.binary {
			return run_diff3_fallback(base_doc.src, ours_doc.src, theirs_doc.src, spec, opts, allocator)
		}
		return {outcome = .Error, err_detail = clone_str_opt("duplicate object keys or alignment limit cannot be merged structurally", allocator), allocator = allocator}
	}
	defer {
		destroy_tree_conflicts(tconflicts[:], allocator)
		delete(tconflicts)
	}

	copts := edit.Options{
		budget       = opts.budget,
		format       = opts.read.format,
		tolerate     = opts.read.tolerate,
		reflow       = opts.reflow,
		edit_anchors = opts.edit_anchors,
	}
	cres, cerr := edit_commit(&ov, spec, copts, allocator)
	if cerr != nil {
		if opts.fallback_diff3 && !e.binary {
			return run_diff3_fallback(base_doc.src, ours_doc.src, theirs_doc.src, spec, opts, allocator)
		}
		msg := edit.format_error(cerr, allocator)
		return {outcome = .Error, err_detail = msg, allocator = allocator}
	}
	defer edit.destroy_commit_result(&cres)

	// Clean merge (0 structural conflicts).
	if len(tconflicts) == 0 {
		out_bytes, berr := clone_bytes(cres.bytes, allocator)
		if berr != nil {
			return {outcome = .Error, err_detail = clone_str_opt("out of memory", allocator), allocator = allocator}
		}
		res := Merge_Result{
			bytes     = out_bytes,
			outcome   = .Clean,
			allocator = allocator,
		}
		run_schema_post_check(&res, spec, opts, allocator)
		return res
	}

	// Conflicts exist: splice pinpoint markers into committed `ours` when line-isolated, else `diff3`.
	if !e.binary {
		ro := opts.read
		if ro.budget == {} { ro.budget = opts.budget }
		if cdoc, berr := build(cres.bytes, spec, ro, allocator); berr == nil {
			defer tape.destroy_document(&cdoc)
			if spliced, sok, serr := splice_pinpoint_conflicts(cres.bytes, &cdoc, base_doc, theirs_doc, spec, tconflicts[:], opts, allocator); serr == nil && sok {
				pub_c, eerr := export_tree_conflicts(tconflicts[:], allocator)
				if eerr != nil {
					delete(spliced, allocator)
					return {outcome = .Error, err_detail = clone_str_opt("out of memory", allocator), allocator = allocator}
				}
				return {
					bytes     = spliced,
					outcome   = .Conflict,
					conflicts = pub_c,
					allocator = allocator,
				}
			}
		}
		if opts.fallback_diff3 {
			// Pass unmutated `ours_doc.src` so conflict markers faithfully reflect `ours`.
			return run_diff3_fallback(base_doc.src, ours_doc.src, theirs_doc.src, spec, opts, allocator)
		}
		if opts.strategy == .Marker {
			return {
				outcome    = .Error,
				err_detail = clone_str_opt("conflict cannot be isolated for pinpoint markers without diff3 fallback", allocator),
				allocator  = allocator,
			}
		}
	}

	out_bytes, berr := clone_bytes(cres.bytes, allocator)
	if berr != nil {
		return {outcome = .Error, err_detail = clone_str_opt("out of memory", allocator), allocator = allocator}
	}
	pub_c, eerr := export_tree_conflicts(tconflicts[:], allocator)
	if eerr != nil {
		delete(out_bytes, allocator)
		return {outcome = .Error, err_detail = clone_str_opt("out of memory", allocator), allocator = allocator}
	}
	return {
		bytes     = out_bytes,
		outcome   = .Conflict,
		conflicts = pub_c,
		allocator = allocator,
	}
}

@(private = "file")
read_k8s_doc_key :: proc(doc: ^tape.Document, alloc: runtime.Allocator) -> (key: string, ok: bool) {
	if doc == nil || len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		return "", false
	}
	idx: tape.Doc_Index
	idx.allocator = alloc
	defer tape.destroy_index(&idx)
	r := tape.Reader{doc = doc, index = &idx}
	get_str :: proc(doc: ^tape.Document, r: tape.Reader, parent: tape.Node_Index, name: string, alloc: runtime.Allocator) -> (string, bool) {
		vn, p := tape.member(r, parent, name)
		if p != .Found || uint(vn) >= uint(len(doc.nodes)) || doc.nodes[vn].kind >= .Array {
			return "", false
		}
		s, ok, err := decode_token_owned(doc, doc.nodes[vn], alloc)
		return s, err == nil && ok
	}
	api, aok := get_str(doc, r, tape.ROOT, "apiVersion", alloc)
	defer if aok { delete(api, alloc) }
	kind, kok := get_str(doc, r, tape.ROOT, "kind", alloc)
	defer if kok { delete(kind, alloc) }
	meta, mp := tape.member(r, tape.ROOT, "metadata")
	if !aok || !kok || mp != .Found || uint(meta) >= uint(len(doc.nodes)) || doc.nodes[meta].kind != .Object {
		return "", false
	}
	name, nok := get_str(doc, r, meta, "name", alloc)
	defer if nok { delete(name, alloc) }
	if !nok {
		return "", false
	}
	ns, nsok := get_str(doc, r, meta, "namespace", alloc)
	defer if nsok { delete(ns, alloc) }
	sb, serr := make([dynamic]u8, 0, len(api) + len(kind) + len(ns) + len(name) + 3, alloc)
	if serr != nil { return "", false }
	if _, e := append(&sb, api); e != nil { delete(sb); return "", false }
	if _, e := append(&sb, 0); e != nil { delete(sb); return "", false }
	if _, e := append(&sb, kind); e != nil { delete(sb); return "", false }
	if _, e := append(&sb, 0); e != nil { delete(sb); return "", false }
	if _, e := append(&sb, ns); e != nil { delete(sb); return "", false }
	if _, e := append(&sb, 0); e != nil { delete(sb); return "", false }
	if _, e := append(&sb, name); e != nil { delete(sb); return "", false }
	return string(sb[:]), true
}

@(private = "file")
split_yaml_docs :: proc(src: []u8, spec: Spec, ro: tape.Options, alloc: runtime.Allocator) -> (docs: [dynamic]tape.Document, dup_key: bool, ok: bool) {
	docs.allocator = alloc
	ys, is_y := spec.(yaml.Spec)
	if !is_y {
		return docs, false, false
	}
	// `records_next` only frames document spans and rejects `dups = .Refuse`; enforce `ro.dups`
	// when building each split document below.
	rec_ro := ro
	if rec_ro.dups == .Refuse {
		rec_ro.dups = .Default
	}
	rec := yaml.records_open(src, .Concatenated, ys, rec_ro)
	defer tape.destroy_records(&rec)
	spans: [16]tape.Record = ---
	for {
		n := yaml.records_next(&rec, spans[:], alloc)
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			sp := spans[i]
			d, derr := build(src[sp.lo:sp.hi], spec, ro, alloc)
			if derr != nil {
				if f, is_f := derr.(tape.Fault); is_f && f.kind == .Duplicate_Key {
					dup_key = true
				}
				for &prev in docs { tape.destroy_document(&prev) }
				delete(docs)
				return nil, dup_key, false
			}
			if _, aerr := append(&docs, d); aerr != nil {
				tape.destroy_document(&d)
				for &prev in docs { tape.destroy_document(&prev) }
				delete(docs)
				return nil, false, false
			}
		}
	}
	if rec.err != nil {
		if f, is_f := rec.err.(tape.Fault); is_f && f.kind == .Duplicate_Key {
			dup_key = true
		}
		for &prev in docs { tape.destroy_document(&prev) }
		delete(docs)
		return nil, dup_key, false
	}
	return docs, false, true
}

@(private = "file")
append_cloned_conflicts :: proc(dst: ^[dynamic]Merge_Conflict, src: []Merge_Conflict, alloc: runtime.Allocator) {
	for c in src {
		p := clone_str_opt(c.path, alloc)
		d := clone_str_opt(c.detail, alloc)
		if _, err := append(dst, Merge_Conflict{path = p, kind = c.kind, detail = d}); err != nil {
			if len(p) > 0 { delete(p, alloc) }
			if len(d) > 0 { delete(d, alloc) }
		}
	}
}

@(private = "file")
check_single_yaml_doc_schema :: proc(
	doc_bytes: []u8,
	spec: Spec,
	opts: Merge_Options,
	all_conflicts: ^[dynamic]Merge_Conflict,
	any_conflict: ^bool,
	alloc: runtime.Allocator,
) {
	if opts.schema_plan == nil {
		return
	}
	tmp := Merge_Result{bytes = doc_bytes, outcome = .Clean, allocator = alloc}
	run_schema_post_check(&tmp, spec, opts, alloc, allow_multidoc = false)
	if tmp.outcome == .Conflict {
		any_conflict^ = true
		append_cloned_conflicts(all_conflicts, tmp.conflicts, alloc)
		tmp.bytes = nil // caller owns doc_bytes
		merge_result_destroy(&tmp)
	}
}

@(private = "file")
emit_k8s_conflict_block :: proc(
	out: ^[dynamic]u8,
	base_src, ours_src, theirs_src: []u8,
	opts: Merge_Options,
) -> runtime.Allocator_Error {
	eol := detect_merge_eol(ours_src if len(ours_src) > 0 else (theirs_src if len(theirs_src) > 0 else base_src))
	ms := effective_marker_size(opts)
	olbl := opts.ours_label if len(opts.ours_label) > 0 else "ours"
	blbl := opts.base_label if len(opts.base_label) > 0 else "base"
	tlbl := opts.theirs_label if len(opts.theirs_label) > 0 else "theirs"
	write_side :: proc(out: ^[dynamic]u8, s: []u8, eol: string) -> runtime.Allocator_Error {
		if len(s) == 0 { return nil }
		append(out, ..s) or_return
		if s[len(s) - 1] != '\n' {
			append(out, eol) or_return
		}
		return nil
	}
	write_marker_line(out, '<', ms, olbl, eol) or_return
	write_side(out, ours_src, eol) or_return
	if opts.diff3_markers {
		write_marker_line(out, '|', ms, blbl, eol) or_return
		write_side(out, base_src, eol) or_return
	}
	write_marker_line(out, '=', ms, "", eol) or_return
	write_side(out, theirs_src, eol) or_return
	write_marker_line(out, '>', ms, tlbl, eol) or_return
	return nil
}

@(private = "file")
merge_yaml_multidoc :: proc(base_src, ours_src, theirs_src: []u8, spec: Spec, opts: Merge_Options, ro: tape.Options, alloc: runtime.Allocator) -> (res: Merge_Result, handled: bool) {
	bd, bdup, bok := split_yaml_docs(base_src, spec, ro, alloc)
	if !bok {
		if ro.dups == .Refuse && bdup {
			return {outcome = .Error, err_detail = clone_str_opt("duplicate key refused in base document", alloc), allocator = alloc}, true
		}
		return {}, false
	}
	defer { for &d in bd { tape.destroy_document(&d) }; delete(bd) }
	od, odup, ook := split_yaml_docs(ours_src, spec, ro, alloc)
	if !ook {
		if ro.dups == .Refuse && odup {
			return {outcome = .Error, err_detail = clone_str_opt("duplicate key refused in ours document", alloc), allocator = alloc}, true
		}
		return {}, false
	}
	defer { for &d in od { tape.destroy_document(&d) }; delete(od) }
	td, tdup, tok := split_yaml_docs(theirs_src, spec, ro, alloc)
	if !tok {
		if ro.dups == .Refuse && tdup {
			return {outcome = .Error, err_detail = clone_str_opt("duplicate key refused in theirs document", alloc), allocator = alloc}, true
		}
		return {}, false
	}
	defer { for &d in td { tape.destroy_document(&d) }; delete(td) }

	if len(bd) <= 1 && len(od) <= 1 && len(td) <= 1 {
		return {}, false
	}

	// Check if all docs carry unique Kubernetes identity keys.
	all_k8s := true
	bk, bk_err := make([]string, len(bd), alloc); if bk_err != nil { return {}, false }
	defer { for s in bk { delete(s, alloc) }; delete(bk, alloc) }
	ok_keys, ok_err := make([]string, len(od), alloc); if ok_err != nil { return {}, false }
	defer { for s in ok_keys { delete(s, alloc) }; delete(ok_keys, alloc) }
	tk, tk_err := make([]string, len(td), alloc); if tk_err != nil { return {}, false }
	defer { for s in tk { delete(s, alloc) }; delete(tk, alloc) }
	for &d, i in bd { k, has := read_k8s_doc_key(&d, alloc); if !has { all_k8s = false; break }; bk[i] = k }
	if all_k8s {
		for &d, i in od { k, has := read_k8s_doc_key(&d, alloc); if !has { all_k8s = false; break }; ok_keys[i] = k }
	}
	if all_k8s {
		for &d, i in td { k, has := read_k8s_doc_key(&d, alloc); if !has { all_k8s = false; break }; tk[i] = k }
	}

	out, out_err := make([dynamic]u8, 0, max(len(ours_src), len(theirs_src)) + 64, alloc)
	if out_err != nil { return {}, false }
	all_conflicts: [dynamic]Merge_Conflict
	all_conflicts.allocator = alloc
	any_conflict := false

	cleanup_err :: proc(out: ^[dynamic]u8, cs: ^[dynamic]Merge_Conflict, alloc: runtime.Allocator) {
		destroy_merge_conflicts(cs[:], alloc)
		delete(cs^)
		delete(out^)
	}

	Doc_Start_Kind :: enum u8 {
		None,
		Marker,
		Directive,
	}

	chunk_doc_start_kind :: proc "contextless" (chunk: []u8) -> Doc_Start_Kind #no_bounds_check {
		i := 0
		n := len(chunk)
		for i < n {
			// Skip blank lines and comment lines before checking for a YAML document start marker or directive.
			line_start := i
			for i < n && (chunk[i] == ' ' || chunk[i] == '\t') { i += 1 }
			if i >= n { return .None }
			if chunk[i] == '\n' { i += 1; continue }
			if chunk[i] == '\r' {
				i += 1
				if i < n && chunk[i] == '\n' { i += 1 }
				continue
			}
			if chunk[i] == '#' {
				for i < n && chunk[i] != '\n' && chunk[i] != '\r' { i += 1 }
				continue
			}
			if i == line_start {
				if chunk[i] == '%' { return .Directive }
				if i + 3 <= n && chunk[i] == '-' && chunk[i + 1] == '-' && chunk[i + 2] == '-' {
					if i + 3 == n || chunk[i + 3] == ' ' || chunk[i + 3] == '\t' || chunk[i + 3] == '\n' || chunk[i + 3] == '\r' {
						return .Marker
					}
				}
			}
			return .None
		}
		return .None
	}

	out_ends_with_doc_end :: proc "contextless" (buf: []u8) -> bool #no_bounds_check {
		i := len(buf)
		for i > 0 {
			for i > 0 && (buf[i - 1] == '\n' || buf[i - 1] == '\r') { i -= 1 }
			if i == 0 { return false }
			line_end := i
			for i > 0 && buf[i - 1] != '\n' && buf[i - 1] != '\r' { i -= 1 }
			line := buf[i:line_end]
			j := 0
			for j < len(line) && (line[j] == ' ' || line[j] == '\t') { j += 1 }
			if j >= len(line) || line[j] == '#' {
				continue
			}
			if j == 0 && len(line) >= 3 && line[0] == '.' && line[1] == '.' && line[2] == '.' {
				return len(line) == 3 || line[3] == ' ' || line[3] == '\t'
			}
			return false
		}
		return false
	}

	append_doc_bytes :: proc(out: ^[dynamic]u8, chunk: []u8, doc_idx: int) -> runtime.Allocator_Error {
		if doc_idx > 0 {
			if len(out^) > 0 && out^[len(out^) - 1] != '\n' {
				append(out, '\n') or_return
			}
			switch chunk_doc_start_kind(chunk) {
			case .None:
				append(out, "---\n") or_return
			case .Directive:
				if !out_ends_with_doc_end(out^[:]) {
					append(out, "...\n") or_return
				}
			case .Marker:
			}
		}
		append(out, ..chunk) or_return
		if len(chunk) > 0 && chunk[len(chunk) - 1] != '\n' {
			append(out, '\n') or_return
		}
		return nil
	}

	push_conflict :: proc(cs: ^[dynamic]Merge_Conflict, kind: Merge_Conflict_Kind, detail: string, alloc: runtime.Allocator) {
		_, _ = append(cs, Merge_Conflict{
			path   = clone_str_opt("/", alloc),
			kind   = kind,
			detail = clone_str_opt(detail, alloc),
		})
	}

	out_n := 0
	if all_k8s {
		bm, bm_err := make(map[string]int, len(bd), alloc); if bm_err != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }; defer delete(bm)
		om, om_err := make(map[string]int, len(od), alloc); if om_err != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }; defer delete(om)
		tm, tm_err := make(map[string]int, len(td), alloc); if tm_err != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }; defer delete(tm)
		for k, i in bk { if k in bm { cleanup_err(&out, &all_conflicts, alloc); return {}, false }; bm[k] = i }
		for k, i in ok_keys { if k in om { cleanup_err(&out, &all_conflicts, alloc); return {}, false }; om[k] = i }
		for k, i in tk { if k in tm { cleanup_err(&out, &all_conflicts, alloc); return {}, false }; tm[k] = i }

		seen, sn_err := make(map[string]struct{}, len(od) + len(td), alloc); if sn_err != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }; defer delete(seen)
		order, or_err := make([dynamic]string, 0, len(od) + len(td), alloc); if or_err != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }; defer delete(order)
		for k in ok_keys { if k not_in seen { seen[k] = {}; if _, e := append(&order, k); e != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false } } }
		for k in tk { if k not_in seen { seen[k] = {}; if _, e := append(&order, k); e != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false } } }

		eq_opts := diff.Options{max_depth = int(opts.budget.depth), seed = opts.seed, facts = false, attributes = true}
		for k in order {
			bi, has_b := bm[k]
			oi, has_o := om[k]
			ti, has_t := tm[k]
			if has_o && has_t && has_b {
				mr := merge_documents(&bd[bi], &od[oi], &td[ti], spec, opts, alloc)
				defer merge_result_destroy(&mr)
				if mr.outcome == .Error {
					cleanup_err(&out, &all_conflicts, alloc)
					return {}, false
				}
				if mr.outcome == .Conflict || mr.outcome == .Fallback_Conflict {
					any_conflict = true
					append_cloned_conflicts(&all_conflicts, mr.conflicts, alloc)
				}
				if append_doc_bytes(&out, mr.bytes, out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
				out_n += 1
			} else if has_o && !has_t && has_b {
				eq, eq_err := diff.nodes_equal(&bd[bi], &od[oi], tape.ROOT, tape.ROOT, eq_opts, alloc)
				if eq_err != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
				if eq || opts.strategy == .Theirs {
					continue
				}
				if opts.strategy == .Ours {
					check_single_yaml_doc_schema(od[oi].src, spec, opts, &all_conflicts, &any_conflict, alloc)
					if append_doc_bytes(&out, od[oi].src, out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					out_n += 1
				} else {
					any_conflict = true
					push_conflict(&all_conflicts, .Modify_Delete, "ours modified document that theirs deleted", alloc)
					cblk: [dynamic]u8; cblk.allocator = alloc; defer delete(cblk)
					if emit_k8s_conflict_block(&cblk, bd[bi].src, od[oi].src, nil, opts) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					if append_doc_bytes(&out, cblk[:], out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					out_n += 1
				}
			} else if !has_o && has_t && has_b {
				eq, eq_err := diff.nodes_equal(&bd[bi], &td[ti], tape.ROOT, tape.ROOT, eq_opts, alloc)
				if eq_err != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
				if eq || opts.strategy == .Ours {
					continue
				}
				if opts.strategy == .Theirs {
					check_single_yaml_doc_schema(td[ti].src, spec, opts, &all_conflicts, &any_conflict, alloc)
					if append_doc_bytes(&out, td[ti].src, out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					out_n += 1
				} else {
					any_conflict = true
					push_conflict(&all_conflicts, .Delete_Modify, "ours deleted document that theirs modified", alloc)
					cblk: [dynamic]u8; cblk.allocator = alloc; defer delete(cblk)
					if emit_k8s_conflict_block(&cblk, bd[bi].src, nil, td[ti].src, opts) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					if append_doc_bytes(&out, cblk[:], out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					out_n += 1
				}
			} else if has_o && has_t && !has_b {
				eq, eq_err := diff.nodes_equal(&od[oi], &td[ti], tape.ROOT, tape.ROOT, eq_opts, alloc)
				if eq_err != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
				if eq || opts.strategy == .Ours {
					check_single_yaml_doc_schema(od[oi].src, spec, opts, &all_conflicts, &any_conflict, alloc)
					if append_doc_bytes(&out, od[oi].src, out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					out_n += 1
				} else if opts.strategy == .Theirs {
					check_single_yaml_doc_schema(td[ti].src, spec, opts, &all_conflicts, &any_conflict, alloc)
					if append_doc_bytes(&out, td[ti].src, out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					out_n += 1
				} else {
					any_conflict = true
					push_conflict(&all_conflicts, .Add_Add, "both branches added document with different contents", alloc)
					cblk: [dynamic]u8; cblk.allocator = alloc; defer delete(cblk)
					if emit_k8s_conflict_block(&cblk, nil, od[oi].src, td[ti].src, opts) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					if append_doc_bytes(&out, cblk[:], out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
					out_n += 1
				}
			} else if has_o {
				check_single_yaml_doc_schema(od[oi].src, spec, opts, &all_conflicts, &any_conflict, alloc)
				if append_doc_bytes(&out, od[oi].src, out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
				out_n += 1
			} else if has_t {
				check_single_yaml_doc_schema(td[ti].src, spec, opts, &all_conflicts, &any_conflict, alloc)
				if append_doc_bytes(&out, td[ti].src, out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
				out_n += 1
			}
		}
	} else {
		// Positional multi-doc merge.
		if len(bd) != len(od) || len(bd) != len(td) {
			cleanup_err(&out, &all_conflicts, alloc)
			return {}, false
		}
		for i in 0 ..< len(bd) {
			mr := merge_documents(&bd[i], &od[i], &td[i], spec, opts, alloc)
			defer merge_result_destroy(&mr)
			if mr.outcome == .Error {
				cleanup_err(&out, &all_conflicts, alloc)
				return {}, false
			}
			if mr.outcome == .Conflict || mr.outcome == .Fallback_Conflict {
				any_conflict = true
				append_cloned_conflicts(&all_conflicts, mr.conflicts, alloc)
			}
			if append_doc_bytes(&out, mr.bytes, out_n) != nil { cleanup_err(&out, &all_conflicts, alloc); return {}, false }
			out_n += 1
		}
	}

	out_bytes: []u8
	if len(out) > 0 {
		out_bytes = out[:]
	} else {
		delete(out)
	}
	res = {
		bytes     = out_bytes,
		outcome   = .Conflict if any_conflict else .Clean,
		conflicts = all_conflicts[:],
		allocator = alloc,
	}
	return res, true
}

// Performs a 3-way structural merge on raw formatted bytes with fast paths, multi-doc YAML support,
// optional post-merge schema validation, and transparent line-based `diff3` fallback.
@(require_results)
merge_bytes :: proc(
	base_src, ours_src, theirs_src: []u8,
	spec: Spec,
	opts := Merge_Options{},
	allocator := context.allocator,
) -> Merge_Result {
	e, eok := entry_of_spec(spec)
	if !eok {
		return {outcome = .Error, err_detail = clone_str_opt("unknown format spec", allocator), allocator = allocator}
	}

	ro := opts.read
	if ro.budget == {} { ro.budget = opts.budget }

	// Fast paths: identical sides. When `--dups refuse` is active, build-check the distinct sides
	// before accepting a side verbatim (zero-alloc `validate` does not track duplicate keys).
	if same_ours := bytes.equal(ours_src, theirs_src) || bytes.equal(base_src, theirs_src); same_ours || bytes.equal(base_src, ours_src) {
		winner := ours_src if same_ours else theirs_src
		if ro.dups == .Refuse {
			bd, berr := build(base_src, spec, ro, allocator)
			if berr == nil {
				tape.destroy_document(&bd)
			} else if f, is_f := berr.(tape.Fault); is_f && f.kind == .Duplicate_Key {
				return {outcome = .Error, err_detail = clone_str_opt("duplicate key refused in base document", allocator), allocator = allocator}
			} else if e.family == .Yaml {
				bdocs, bdup, bok := split_yaml_docs(base_src, spec, ro, allocator)
				if bok {
					for &d in bdocs { tape.destroy_document(&d) }
					delete(bdocs)
				} else if bdup {
					return {outcome = .Error, err_detail = clone_str_opt("duplicate key refused in base document", allocator), allocator = allocator}
				}
			}
			if !bytes.equal(winner, base_src) {
				wd, werr := build(winner, spec, ro, allocator)
				if werr == nil {
					tape.destroy_document(&wd)
				} else if f, is_f := werr.(tape.Fault); is_f && f.kind == .Duplicate_Key {
					msg := "duplicate key refused in ours document" if same_ours else "duplicate key refused in theirs document"
					return {outcome = .Error, err_detail = clone_str_opt(msg, allocator), allocator = allocator}
				} else if e.family == .Yaml {
					wdocs, wdup, wok := split_yaml_docs(winner, spec, ro, allocator)
					if wok {
						for &d in wdocs { tape.destroy_document(&d) }
						delete(wdocs)
					} else if wdup {
						msg := "duplicate key refused in ours document" if same_ours else "duplicate key refused in theirs document"
						return {outcome = .Error, err_detail = clone_str_opt(msg, allocator), allocator = allocator}
					}
				}
			}
		}
		out, berr := clone_bytes(winner, allocator)
		if berr != nil { return {outcome = .Error, err_detail = clone_str_opt("out of memory", allocator), allocator = allocator} }
		res := Merge_Result{bytes = out, outcome = .Clean, allocator = allocator}
		run_schema_post_check(&res, spec, opts, allocator)
		return res
	}

	base_doc, berr := build(base_src, spec, ro, allocator)
	ours_doc, oerr := build(ours_src, spec, ro, allocator)
	theirs_doc, terr := build(theirs_src, spec, ro, allocator)

	if berr != nil || oerr != nil || terr != nil {
		if berr == nil { tape.destroy_document(&base_doc) }
		if oerr == nil { tape.destroy_document(&ours_doc) }
		if terr == nil { tape.destroy_document(&theirs_doc) }

		// Explicit `--dups refuse` duplicate-key rejections must fail cleanly, never degrade to diff3.
		if ro.dups == .Refuse {
			is_dup :: proc "contextless" (err: tape.Error) -> bool {
				f, ok := err.(tape.Fault)
				return ok && f.kind == .Duplicate_Key
			}
			if is_dup(berr) {
				return {outcome = .Error, err_detail = clone_str_opt("duplicate key refused in base document", allocator), allocator = allocator}
			}
			if is_dup(oerr) {
				return {outcome = .Error, err_detail = clone_str_opt("duplicate key refused in ours document", allocator), allocator = allocator}
			}
			if is_dup(terr) {
				return {outcome = .Error, err_detail = clone_str_opt("duplicate key refused in theirs document", allocator), allocator = allocator}
			}
		}

		// Multi-document YAML (`---`) stream merge.
		if e.family == .Yaml {
			if mres, ok := merge_yaml_multidoc(base_src, ours_src, theirs_src, spec, opts, ro, allocator); ok {
				return mres
			}
		}
		if opts.fallback_diff3 && !e.binary {
			return run_diff3_fallback(base_src, ours_src, theirs_src, spec, opts, allocator)
		}
		detail := "failed to parse base document" if berr != nil else ("failed to parse ours document" if oerr != nil else "failed to parse theirs document")
		return {outcome = .Error, err_detail = clone_str_opt(detail, allocator), allocator = allocator}
	}
	defer tape.destroy_document(&base_doc)
	defer tape.destroy_document(&ours_doc)
	defer tape.destroy_document(&theirs_doc)

	return merge_documents(&base_doc, &ours_doc, &theirs_doc, spec, opts, allocator)
}
