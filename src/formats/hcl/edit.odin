package hcl

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Lossless byte-preserving HCL2 editing (`hcledit`-grade) over `edit.Overlay`:
// - Clean overlay -> verbatim pass-through via `edit.commit_guard`.
// - Scalar or literal-container value replacement anywhere in the tree -> minimal `subtree_only` byte splice
//   keeping untouched bytes, blocks, labels, alignment, and comments verbatim.
// - Surgical body-level splices at root AND inside any existing `STYLE_BLOCK` body:
//   in-place attribute insert (before block's closing `}` with matched indentation), attribute delete,
//   attribute rename, and block/labeled-block deletion (`del(.resource.aws_instance.web)`, `del(.locals)`, etc.).
// - Complex structural edits, reorders, fact overrides, or `opts.reflow` -> full-document spell via
//   `edit.materialize_subtree(target_format = as(spec))` + `hcl.write` (preserving blocks & `.Plain` expressions).

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

@(require_results)
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Hcl) or_return
	return commit_hcl(ov, resolved, opts, allocator)
}

@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	doc: tape.Document,
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Hcl) or_return
	res = commit_hcl(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(
		ov.base, &res, as(resolved), opts, resolved, build, allocator,
		full_opts = {budget = opts.budget},
		wrap_prefix = "v = ",
		strip_nodes = 2,
	) or_return
	return doc, res, nil
}

@(private = "file")
Validate_Cx :: struct {
	spec: Spec,
	opts: Edit_Options,
}

@(private = "file")
hcl_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Validate_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private = "file")
Splice_Ctx :: struct {
	spec:        Spec,
	ov:          ^Overlay,
	splices:     [dynamic]edit.Splice,
	owned_bufs:  [dynamic][dynamic]u8,
	owned_moves: [dynamic][]edit.Move,
	scratch:     runtime.Allocator,
}

@(private = "file")
push_owned_splice :: proc(
	scx: ^Splice_Ctx,
	lo, hi: u64,
	buf: ^[dynamic]u8,
	base_node: tape.Node_Index,
	subtree_only := false,
	full_rewalk := false,
	end_insert := false,
) -> Edit_Error {
	text := buf[:]
	if err := edit.push_splice(&scx.splices, lo, hi, text, base_node, subtree_only = subtree_only, full_rewalk = full_rewalk, end_insert = end_insert); err != nil {
		delete(buf^)
		buf^ = {}
		return err
	}
	if _, aerr := append(&scx.owned_bufs, buf^); aerr != nil {
		// Remove the splice we just appended so we don't hold a dangling slice.
		pop(&scx.splices)
		delete(buf^)
		buf^ = {}
		return aerr
	}
	buf^ = {} // ownership transferred to `scx.owned_bufs`
	return nil
}

@(private = "file", require_results)
full_rewrite_result :: proc(spec: Spec, ov: ^Overlay, opts: Edit_Options, scratch, allocator: runtime.Allocator) -> (res: Commit_Result, err: Edit_Error) {
	buf := make([dynamic]u8, scratch)
	defer delete(buf)
	dropped := hcl_spell_document(spec, ov, &buf, opts, scratch) or_return
	if opts.budget != {} {
		if verr := validate(buf[:], spec, {budget = opts.budget}, scratch); verr != nil {
			return {}, edit.convert_tape_error(verr)
		}
	}
	full_splice := [1]edit.Splice{{
		lo        = 0,
		hi        = u64(len(ov.base.src)),
		text      = buf[:],
		base_node = tape.ROOT,
		flags     = {.Full_Rewalk, .Rewritten},
	}}
	out, recs, rewr := edit.apply_splices(ov.base.src, full_splice[:], allocator) or_return
	return Commit_Result{bytes = out, splices = recs, rewritten = rewr, dropped = dropped, allocator = allocator}, nil
}

// Reports whether `doc` has non-monotonic byte offsets (e.g. interleaved sibling blocks merged into contiguous
// tape subtrees), where incremental `.Subtree_Only` splicing would shift the wrong node ranges.
@(private = "file")
doc_has_nonmonotonic_lo :: proc(doc: ^tape.Document) -> bool #no_bounds_check {
	max_lo := u64(0)
	for i := 1; i < len(doc.nodes); i += 1 {
		nd := doc.nodes[i]
		if nd.kind >= .Array && (nd.spelling & tape.CONTAINER_STYLE) == STYLE_IMPLICIT {
			continue
		}
		if nd.lo < max_lo {
			return true
		}
		max_lo = nd.lo
	}
	return false
}

@(private = "file")
commit_hcl :: proc(
	ov: ^Overlay,
	spec: Spec,
	opts: Edit_Options,
	allocator: runtime.Allocator,
) -> (
	res: Commit_Result,
	err: Edit_Error,
) {
	vcx := Validate_Cx{spec = spec, opts = opts}
	done, _, guard_res := edit.commit_guard(ov, as(spec), opts, !opts.reflow, hcl_edit_validate, &vcx, allocator) or_return
	if done {
		return guard_res, nil
	}
	doc := ov.base
	scratch := context.allocator if context.allocator.procedure != nil else allocator

	if ov.unlinked_parents {
		edit.ensure_linked(ov) or_return
	}

	same_format := doc.format == as(spec)
	root_node, has_root := edit.get_node(ov, ov.root)
	if opts.reflow || !same_format || !has_root || root_node.state == .Replaced || (len(root_node.facts) > 0 && !edit.facts_only_comments(root_node.facts[:], false)) ||
		len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object || .Held in doc.flags {
		if !opts.reflow && same_format {
			return {}, edit.refuse(.Layout_Reflow_Needed, "HCL edit requires --reflow", tape.ROOT)
		}
		return full_rewrite_result(spec, ov, opts, scratch, allocator)
	}

	scx := Splice_Ctx{
		spec        = spec,
		ov          = ov,
		splices     = make([dynamic]edit.Splice, scratch),
		owned_bufs  = make([dynamic][dynamic]u8, scratch),
		owned_moves = make([dynamic][]edit.Move, scratch),
		scratch     = scratch,
	}
	defer {
		for b in scx.owned_bufs {
			delete(b)
		}
		for mv in scx.owned_moves {
			delete(mv, scratch)
		}
		delete(scx.owned_moves)
		delete(scx.owned_bufs)
		delete(scx.splices)
	}

	ok_splice, serr := collect_splices(&scx, ov.root, true, tape.ROOT, 0)
	if serr != nil {
		return {}, serr
	}
	if !ok_splice {
		if !opts.reflow && same_format {
			return {}, edit.refuse(.Layout_Reflow_Needed, "HCL structural edit requires --reflow", tape.ROOT)
		}
		return full_rewrite_result(spec, ov, opts, scratch, allocator)
	}

	if len(scx.splices) == 0 {
		cloned := config.clone_exact_bytes(doc.src, allocator) or_return
		return Commit_Result{bytes = cloned, allocator = allocator}, nil
	}

	has_subtree_only := false
	for sp in scx.splices {
		if .Subtree_Only in sp.flags {
			has_subtree_only = true
			break
		}
	}
	if has_subtree_only && doc_has_nonmonotonic_lo(doc) {
		for &sp in scx.splices {
			sp.flags -= {.Subtree_Only}
			sp.flags += {.Full_Rewalk}
		}
	}

	out, recs, rewr := edit.apply_splices(doc.src, scx.splices[:], allocator) or_return
	has_non_subtree := false
	for r in recs {
		if !r.subtree_only {
			has_non_subtree = true
			break
		}
	}
	if has_non_subtree || opts.budget != {} {
		if verr := hcl_edit_validate(&vcx, out, scratch); verr != nil {
			delete(out, allocator)
			delete(recs, allocator)
			delete(rewr, allocator)
			return {}, edit.convert_tape_error(verr)
		}
	}
	return Commit_Result{bytes = out, splices = recs, rewritten = rewr, allocator = allocator}, nil
}

// Reports whether `src[lo:hi]` consists solely of horizontal ASCII whitespace (`' '` / `'\t'`).
@(private = "file")
only_hws :: proc "contextless" (src: []u8, lo, hi: u64) -> bool #no_bounds_check {
	a := min(lo, u64(len(src)))
	b := min(hi, u64(len(src)))
	for i := a; i < b; i += 1 {
		if !config.is_hws(src[i]) {
			return false
		}
	}
	return true
}

// Reports whether `src[pos:]` contains non-whitespace bytes before the next line break or EOF.
@(private = "file")
has_same_line_tail :: proc "contextless" (src: []u8, pos: u64) -> bool #no_bounds_check {
	n := u64(len(src))
	p := min(pos, n)
	for p < n && config.is_hws(src[p]) {
		p += 1
	}
	return p < n && src[p] != '\n' && src[p] != '\r'
}

// Reports whether `src[pos:]` up to the next line break or EOF contains only optional horizontal whitespace
// and at most inline comments (`#`, `//`, `/* ... */`), with no trailing code tokens (such as `}` on a single-line block).
@(private = "file")
line_tail_clean :: proc "contextless" (src: []u8, pos: u64) -> bool #no_bounds_check {
	_, _, clean, _ := scan_literal_tail(src, pos, u64(len(src)), allow_comma = false, eof_clean = true)
	return clean
}

// Appends one indentation step (`\t` if `parent_indent` starts with `\t`, else `"  "`) into `buf`.
@(private = "file")
make_child_indent :: proc "contextless" (parent_indent: []u8, buf: []u8) -> (child: []u8, ok: bool) #no_bounds_check {
	step := "\t" if (len(parent_indent) > 0 && parent_indent[0] == '\t') else "  "
	if len(parent_indent) + len(step) > len(buf) {
		return nil, false
	}
	copy(buf[:len(parent_indent)], parent_indent)
	copy(buf[len(parent_indent):], step)
	return buf[:len(parent_indent) + len(step)], true
}

// Minimum source offset allowed when walking backwards for leading comments inside `parent_body`.
@(private = "file")
body_min_bound :: proc "contextless" (doc: ^tape.Document, parent_body: tape.Node_Index, bom_len: u64) -> u64 #no_bounds_check {
	if parent_body != tape.ROOT {
		return max(bom_len, doc.nodes[parent_body].lo + 1)
	}
	return bom_len
}

// Reports whether `b` contains a `<<` heredoc opener.
@(private = "file")
contains_heredoc_opener :: proc "contextless" (b: []u8) -> bool #no_bounds_check {
	for i := 0; i + 1 < len(b); i += 1 {
		if b[i] == '<' && b[i + 1] == '<' {
			return true
		}
	}
	return false
}

// Leading horizontal whitespace bytes on the line containing `pos`.
@(private = "file")
line_indent_bytes :: proc "contextless" (src: []u8, pos: u64) -> []u8 #no_bounds_check {
	ls := edit.line_start(src, pos)
	p := ls
	n := u64(len(src))
	for p < n && config.is_hws(src[p]) {
		p += 1
	}
	return src[ls:p]
}

// Appends `text` to `out`, inserting `indent` immediately after every `\n` so multi-line values align inside blocks.
// Returns `ok = false` when `len(indent) > 0` and `text` contains a `<<` heredoc opener (falling back cleanly so
// non-indented `<<EOF` heredoc bodies/markers are never shifted).
@(private = "file")
append_indented_lines :: proc(out: ^[dynamic]u8, text: []u8, indent: []u8) -> (ok: bool, err: runtime.Allocator_Error) {
	if len(indent) == 0 {
		append(out, ..text) or_return
		return true, nil
	}
	if contains_heredoc_opener(text) {
		return false, nil
	}
	start := 0
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\n' {
			append(out, ..text[start : i + 1]) or_return
			if i + 1 < len(text) {
				append(out, ..indent) or_return
			}
			start = i + 1
		}
	}
	if start < len(text) {
		append(out, ..text[start:]) or_return
	}
	return true, nil
}

@(private = "file")
member_is_expr_key :: proc "contextless" (doc: ^tape.Document, m: edit.Effective_Member) -> bool #no_bounds_check {
	return !m.is_inserted && !m.renamed && m.base_key != tape.NO_NODE && u64(m.base_key) < u64(len(doc.nodes)) &&
		(doc.nodes[m.base_key].spelling & SPELLING_EXPR_KEY) != 0
}

// Rejects duplicate effective member keys (existing, renamed, or inserted) in O(N) time,
// keeping quoted literal keys (`"(var.x)"`) distinct from computed expression keys (`(var.x)`).
@(private = "file")
check_duplicate_member_keys :: proc(doc: ^tape.Document, members: []edit.Effective_Member, scratch: runtime.Allocator) -> Edit_Error {
	n := len(members)
	if n <= 1 {
		return nil
	}
	if n < INDEXED_AFTER {
		for i := 1; i < n; i += 1 {
			ki := members[i].key
			ei := member_is_expr_key(doc, members[i])
			for j := 0; j < i; j += 1 {
				if members[j].key == ki && member_is_expr_key(doc, members[j]) == ei {
					return edit.refuse(.Bad_Name, "duplicate HCL attribute or block name")
				}
			}
		}
		return nil
	}
	size := 64
	for 4 * n > 3 * size {
		size *= 2
	}
	slots, aerr := make([]u32, size, scratch)
	if aerr != nil {
		return aerr
	}
	defer delete(slots, scratch)
	mask := size - 1
	for m, idx in members {
		me := member_is_expr_key(doc, m)
		h := (int(tape.text_hash(transmute([]u8)m.key)) ~ (1 if me else 0)) & mask
		for slots[h] != 0 {
			prev := members[slots[h] - 1]
			if prev.key == m.key && member_is_expr_key(doc, prev) == me {
				return edit.refuse(.Bad_Name, "duplicate HCL attribute or block name")
			}
			h = (h + 1) & mask
		}
		slots[h] = u32(idx + 1)
	}
	return nil
}

// Parses a clean single-line block header `[line_start(brace_lo), brace_lo)` into its leading `indent`
// and ordered token byte ranges (`spans[0]` = block type identifier, `spans[1..]` = quoted or bare labels).
// Returns `ok = false` on single-line nested blocks, inline comments, or closing `*/` before `{`.
@(private = "file")
parse_block_header_spans :: proc(src: []u8, brace_lo: u64, spans: ^[dynamic]edit.Byte_Range) -> (indent: []u8, ok: bool, err: runtime.Allocator_Error) {
	clear(spans)
	if brace_lo >= u64(len(src)) || src[brace_lo] != '{' {
		return nil, false, nil
	}
	line_lo := max(edit.line_start(src, brace_lo), u64(spell.bom_length(src)))
	p := line_lo
	for p < brace_lo && config.is_hws(src[p]) {
		p += 1
	}
	indent = src[line_lo:p]
	for p < brace_lo {
		for p < brace_lo && config.is_hws(src[p]) {
			p += 1
		}
		if p >= brace_lo {
			break
		}
		c := src[p]
		if c == '"' {
			end := u64(skip_quoted_raw(src, int(p)))
			if end > brace_lo || end <= p + 1 || src[end - 1] != '"' {
				return nil, false, nil
			}
			append(spans, edit.Byte_Range{lo = p, hi = end}) or_return
			p = end
			continue
		}
		if c == '{' || c == '}' || c == '/' || c == '#' || c == '*' {
			return nil, false, nil
		}
		start := p
		for p < brace_lo && !config.is_hws(src[p]) && src[p] != '"' && src[p] != '{' && src[p] != '}' && src[p] != '/' && src[p] != '#' && src[p] != '*' {
			p += 1
		}
		if p <= start || !is_hcl_ident(string(src[start:p])) {
			return nil, false, nil
		}
		append(spans, edit.Byte_Range{lo = start, hi = p}) or_return
	}
	if len(spans) == 0 || !is_hcl_ident(string(src[spans[0].lo:spans[0].hi])) {
		return nil, false, nil
	}
	return indent, true, nil
}

// Detects child indentation and `Write_Options` for a block matching `blk_node`'s existing children (or `block_indent + "  "` / `\t`).
@(private = "file")
detect_block_indents :: proc(
	doc: ^tape.Document,
	blk_node: tape.Node_Index,
	block_indent: []u8,
	synth_buf: []u8,
	scratch: runtime.Allocator,
) -> (child_indent: []u8, wopts: Write_Options, ok: bool, err: Edit_Error) {
	bn := doc.nodes[blk_node]
	reader := tape.Reader{doc = doc}
	fc, fp, fcerr := tape.children(reader, blk_node, scratch, .All)
	if fcerr != nil {
		return nil, {}, false, fcerr
	}
	if fp == .Found {
		defer tape.destroy_children(&fc)
		kn, vn, fnp := tape.next_child(reader, &fc, .All)
		if fnp == .Found {
			ref_lo := doc.nodes[kn].lo if kn != tape.NO_NODE else doc.nodes[vn].lo
			if edit.line_start(doc.src, ref_lo) > bn.lo {
				ci := line_indent_bytes(doc.src, ref_lo)
				if len(ci) > len(block_indent) && string(ci[:len(block_indent)]) == string(block_indent) {
					step := ci[len(block_indent):]
					if step[0] == '\t' {
						return ci, {tab = true}, true, nil
					}
					if len(step) <= 8 {
						return ci, {indent = u8(len(step))}, true, nil
					}
				}
				return ci, {indent = 2}, true, nil
			}
		}
	}
	use_tab := len(block_indent) > 0 && block_indent[0] == '\t'
	step_s := "\t" if use_tab else "  "
	if len(block_indent) + len(step_s) > len(synth_buf) {
		return nil, {}, false, nil
	}
	copy(synth_buf[:len(block_indent)], block_indent)
	copy(synth_buf[len(block_indent):], step_s)
	return synth_buf[:len(block_indent) + len(step_s)], {tab = use_tab, indent = 0 if use_tab else 2}, true, nil
}

// Finds the leaf `STYLE_BLOCK` node with the largest `close_end` inside a `STYLE_BLOCK` or `STYLE_IMPLICIT` subtree.
@(private = "file")
find_last_block_in_subtree :: proc(doc: ^tape.Document, node: tape.Node_Index, scratch: runtime.Allocator) -> (best_blk: tape.Node_Index, best_hi: u64, ok: bool, err: Edit_Error) {
	nd := doc.nodes[node]
	st := nd.spelling & tape.CONTAINER_STYLE
	if nd.kind == .Object && st == STYLE_BLOCK {
		hi, cok := close_end(doc, node)
		if !cok || hi <= nd.lo {
			return tape.NO_NODE, 0, false, nil
		}
		return node, hi, true, nil
	}
	if st == STYLE_IMPLICIT && (nd.kind == .Object || nd.kind == .Array) {
		reader := tape.Reader{doc = doc}
		c, p, cerr := tape.children(reader, node, scratch, .All)
		if cerr != nil {
			return tape.NO_NODE, 0, false, cerr
		}
		if p != .Found {
			return tape.NO_NODE, 0, false, nil
		}
		defer tape.destroy_children(&c)
		best_blk = tape.NO_NODE
		for {
			_, vn, np := tape.next_child(reader, &c, .All)
			if np != .Found {
				break
			}
			sub_blk, sub_hi, sub_ok := find_last_block_in_subtree(doc, vn, scratch) or_return
			if !sub_ok {
				return tape.NO_NODE, 0, false, nil
			}
			if best_blk == tape.NO_NODE || sub_hi > best_hi {
				best_blk = sub_blk
				best_hi = sub_hi
			}
		}
		return best_blk, best_hi, best_blk != tape.NO_NODE, nil
	}
	return tape.NO_NODE, 0, false, nil
}

// Reports whether the line immediately preceding `line_lo` is blank (only horizontal whitespace).
@(private = "file")
preceded_by_blank_line :: proc "contextless" (src: []u8, line_lo: u64) -> bool #no_bounds_check {
	if line_lo == 0 || src[line_lo - 1] != '\n' {
		return false
	}
	prev_end := line_lo - 1
	if prev_end > 0 && src[prev_end - 1] == '\r' {
		prev_end -= 1
	}
	prev_start := edit.line_start(src, prev_end)
	return only_hws(src, prev_start, prev_end)
}

// Splices a renamed double-quoted block label at header token index `label_idx` on every leaf `STYLE_BLOCK` under `node`.
@(private = "file")
collect_rename_label_splices :: proc(
	scx: ^Splice_Ctx,
	node: tape.Node_Index,
	label_idx: int,
	quoted_label: []u8,
) -> (can_splice: bool, err: Edit_Error) {
	doc := scx.ov.base
	nd := doc.nodes[node]
	st := nd.spelling & tape.CONTAINER_STYLE
	if nd.kind == .Object && st == STYLE_BLOCK {
		hdr_spans := make([dynamic]edit.Byte_Range, scx.scratch)
		defer delete(hdr_spans)
		_, hok := parse_block_header_spans(doc.src, nd.lo, &hdr_spans) or_return
		if !hok || label_idx >= len(hdr_spans) {
			return false, nil
		}
		sp := hdr_spans[label_idx]
		lbuf := make([dynamic]u8, scx.scratch)
		if _, aerr := append(&lbuf, ..quoted_label); aerr != nil {
			delete(lbuf)
			return false, aerr
		}
		push_owned_splice(scx, sp.lo, sp.hi, &lbuf, node, full_rewalk = true) or_return
		return true, nil
	}
	if st == STYLE_IMPLICIT && (nd.kind == .Object || nd.kind == .Array) {
		reader := tape.Reader{doc = doc}
		c, p, cerr := tape.children(reader, node, scx.scratch, .All)
		if cerr != nil {
			return false, cerr
		}
		if p != .Found {
			return false, nil
		}
		defer tape.destroy_children(&c)
		found_any := false
		for {
			_, vn, np := tape.next_child(reader, &c, .All)
			if np != .Found {
				break
			}
			found_any = true
			ok := collect_rename_label_splices(scx, vn, label_idx, quoted_label) or_return
			if !ok {
				return false, nil
			}
		}
		return found_any, nil
	}
	return false, nil
}

// Formats an inserted `.Object` handle `blk_h` as a real HCL2 block with `prefix_spans` + `extra_labels` into `out`.
@(private = "file")
append_formatted_block :: proc(
	out: ^[dynamic]u8,
	scx: ^Splice_Ctx,
	blk_h: Handle,
	src: []u8,
	prefix_spans: []edit.Byte_Range,
	extra_labels: []string,
	block_indent: []u8,
	child_indent: []u8,
	wopts: Write_Options,
	eol: string,
	leading_blank: bool,
	allow_block_style := false,
) -> (can_splice: bool, err: Edit_Error) {
	blk_node, ok := edit.get_node(scx.ov, blk_h)
	if !ok {
		return false, nil
	}
	for f in blk_node.facts {
		if f.deleted {
			continue
		}
		if allow_block_style && f.kind == .Style && f.style == .Block {
			continue
		}
		return false, nil
	}
	tmp_doc := edit.materialize_subtree(scx.ov, blk_h, tape.NO_NODE, {
		target_format = as(scx.spec),
	}, scx.scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	if len(tmp_doc.nodes) == 0 || tmp_doc.nodes[tape.ROOT].kind != .Object {
		return false, nil
	}
	if tmp_doc.present & tape.COMMENTS != {} {
		for f in tape.facts_of(&tmp_doc, tape.ROOT) {
			if f.kind == .Comment || f.kind == .Comment_Inline {
				return false, nil
			}
		}
	}
	body_bytes, _, werr := write(&tmp_doc, scx.spec, wopts, scx.scratch)
	if werr != nil {
		if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
			return false, aerr
		}
		return false, nil
	}
	defer delete(body_bytes, scx.scratch)
	if len(child_indent) > 0 && contains_heredoc_opener(body_bytes) {
		return false, nil
	}
	for lbl in extra_labels {
		if !utf8.valid_string(lbl) {
			return false, edit.refuse(.Bad_Name, "HCL block label must be valid UTF-8")
		}
	}

	if leading_blank {
		append(out, eol) or_return
	}
	append(out, ..block_indent) or_return
	append(out, ..src[prefix_spans[0].lo:prefix_spans[0].hi]) or_return
	for sp in prefix_spans[1:] {
		append(out, ' ') or_return
		append(out, ..src[sp.lo:sp.hi]) or_return
	}
	for lbl in extra_labels {
		append(out, ' ') or_return
		config.append_double_quoted(out, lbl, false, escape_hcl_templates = true) or_return
	}
	if len(body_bytes) == 0 {
		append(out, " {}") or_return
		append(out, eol) or_return
		return true, nil
	}
	append(out, " {") or_return
	append(out, eol) or_return
	line_start := 0
	for i := 0; i < len(body_bytes); i += 1 {
		if body_bytes[i] == '\n' {
			line := body_bytes[line_start:i]
			if len(line) > 0 {
				append(out, ..child_indent) or_return
				append(out, ..line) or_return
			}
			append(out, eol) or_return
			line_start = i + 1
		}
	}
	if line_start < len(body_bytes) {
		append(out, ..child_indent) or_return
		append(out, ..body_bytes[line_start:]) or_return
		append(out, eol) or_return
	}
	append(out, ..block_indent) or_return
	append(out, '}') or_return
	append(out, eol) or_return
	return true, nil
}

// Peels `rem_labels` nested label-map `.Object` layers from an inserted handle and emits formatted HCL block(s).
@(private = "file")
append_inserted_label_tree :: proc(
	out: ^[dynamic]u8,
	scx: ^Splice_Ctx,
	h: Handle,
	rem_labels: int,
	src: []u8,
	prefix_spans: []edit.Byte_Range,
	extra_labels: ^[dynamic]string,
	block_indent: []u8,
	child_indent: []u8,
	wopts: Write_Options,
	eol: string,
	leading_blank: bool,
) -> (can_splice: bool, err: Edit_Error) {
	if rem_labels == 0 {
		return append_formatted_block(out, scx, h, src, prefix_spans, extra_labels[:], block_indent, child_indent, wopts, eol, leading_blank)
	}
	n, ok := edit.get_node(scx.ov, h)
	if !ok || len(n.facts) > 0 || n.state != .Replaced || n.val.kind != .Object {
		return false, nil
	}
	sub_members, sub_owned := edit.effective_members(scx.ov, h, scx.scratch) or_return
	defer edit.destroy_effective_members(sub_members, sub_owned, scx.scratch)
	if len(sub_members) == 0 {
		return false, nil
	}
	check_duplicate_member_keys(scx.ov.base, sub_members, scx.scratch) or_return
	for sm in sub_members {
		append(extra_labels, sm.key) or_return
		sub_ok, serr := append_inserted_label_tree(out, scx, sm.handle, rem_labels - 1, src, prefix_spans, extra_labels, block_indent, child_indent, wopts, eol, leading_blank)
		pop(extra_labels)
		if serr != nil {
			return false, serr
		}
		if !sub_ok {
			return false, nil
		}
	}
	return true, nil
}

// Emits deletion splice(s) for a `STYLE_BLOCK` or `STYLE_IMPLICIT` block subtree rooted at `node` inside `parent_body`.
@(private = "file")
collect_delete_block_tree :: proc(scx: ^Splice_Ctx, node: tape.Node_Index, parent_body: tape.Node_Index) -> (can_splice: bool, err: Edit_Error) {
	doc := scx.ov.base
	nd := doc.nodes[node]
	st := nd.spelling & tape.CONTAINER_STYLE
	if nd.kind == .Object && st == STYLE_BLOCK {
		bom_len := u64(spell.bom_length(doc.src))
		block_line_lo := max(edit.line_start(doc.src, nd.lo), bom_len)
		if parent_body != tape.ROOT && block_line_lo <= doc.nodes[parent_body].lo {
			return false, nil
		}
		// Reject single-line nested blocks sharing a line with an enclosing `{`, preceding `}`, or closing `*/` of a multi-line comment.
		for p := block_line_lo; p < nd.lo; {
			c := doc.src[p]
			if c == '"' {
				p = u64(skip_quoted_raw(doc.src, int(p)))
				continue
			}
			if c == '{' || c == '}' {
				return false, nil
			}
			if c == '*' && p + 1 < nd.lo && doc.src[p + 1] == '/' {
				return false, nil
			}
			p += 1
		}
		close_hi, cok := close_end(doc, node)
		if !cok || close_hi <= nd.lo || !line_tail_clean(doc.src, close_hi) {
			return false, nil
		}
		del_lo := edit.leading_comment_line_lo(doc, node, block_line_lo, body_min_bound(doc, parent_body, bom_len))
		del_hi := edit.next_line(doc.src, close_hi)
		edit.push_splice(&scx.splices, del_lo, del_hi, base_node = node, full_rewalk = true) or_return
		return true, nil
	}
	if st == STYLE_IMPLICIT && (nd.kind == .Object || nd.kind == .Array) {
		reader := tape.Reader{doc = doc}
		c, p, cerr := tape.children(reader, node, scx.scratch, .All)
		if cerr != nil {
			return false, cerr
		}
		if p != .Found {
			return false, nil
		}
		defer tape.destroy_children(&c)
		found_any := false
		for {
			_, vn, np := tape.next_child(reader, &c, .All)
			if np != .Found {
				break
			}
			found_any = true
			ok := collect_delete_block_tree(scx, vn, parent_body) or_return
			if !ok {
				return false, nil
			}
		}
		return found_any, nil
	}
	return false, nil
}

@(private = "file")
HCL_COMMENT_SPEC :: edit.Line_Comment_Spec{
	prefix             = "#",
	indent_head        = true,
	check_inline_tail  = true,
	allow_block_inline = true,
}

@(private = "file")
emit_hcl_comment_splices :: proc(
	scx: ^Splice_Ctx,
	node: tape.Node_Index,
	facts: []edit.Fact_Override,
	is_root: bool,
) -> (ok: bool, err: Edit_Error) {
	doc := scx.ov.base
	src := doc.src
	head_anchor: u64 = 0
	inline_anchor: u64 = u64(len(src))
	if !is_root {
		bt := doc.nodes[node]
		head_anchor = bt.lo
		if node > 0 && doc.nodes[node - 1].role == .Key {
			head_anchor = doc.nodes[node - 1].lo
		}
		if bt.kind <= .Plain {
			_, inline_anchor = hcl_value_span(src, bt)
		} else if end, cok := close_end(doc, node); cok && end >= bt.lo {
			inline_anchor = end
		} else {
			return false, nil
		}
	}
	edit.emit_line_comment_splices(doc, node, facts, head_anchor, inline_anchor, is_root, edit.detect_eol(src), HCL_COMMENT_SPEC, &scx.splices, &scx.owned_bufs, scx.scratch) or_return
	return true, nil
}

@(private = "file")
hcl_node_facts_supported :: proc "contextless" (n: ^edit.Edit_Node, allow_inline: bool) -> bool {
	is_replaced := n.state == .Replaced
	for f in n.facts {
		if f.kind == .Comment || f.kind == .Comment_Foot {
			continue
		}
		if f.kind == .Comment_Inline && allow_inline {
			continue
		}
		if is_replaced && f.kind == .Template_Syntax {
			continue
		}
		if is_replaced && f.kind == .Style && (f.deleted || f.style == .None || f.style == .Plain || f.style == .Double || f.style == .Flow) {
			continue
		}
		return false
	}
	return true
}

// Recursively collects minimal byte splices over edited overlay nodes.
// Returns `can_splice = false` (with `err = nil`) when an edit requires full-document spelling.
@(private = "file")
collect_splices :: proc(
	scx: ^Splice_Ctx,
	h: Handle,
	is_root: bool,
	parent_body: tape.Node_Index,
	label_depth: int,
) -> (can_splice: bool, err: Edit_Error) {
	ov := scx.ov
	n, ok := edit.get_node(ov, h)
	if !ok {
		return true, nil
	}
	doc := ov.base
	if len(n.facts) > 0 {
		if n.base == tape.NO_NODE || !hcl_node_facts_supported(n, !is_root) {
			return false, nil
		}
		if cok := emit_hcl_comment_splices(scx, n.base, n.facts[:], is_root) or_return; !cok {
			return false, nil
		}
	}

	if n.state == .Replaced {
		if n.base == tape.NO_NODE || u64(n.base) >= u64(len(doc.nodes)) {
			return false, nil
		}
		bt := doc.nodes[n.base]
		lo, hi: u64
		if bt.kind <= .Plain {
			lo, hi = hcl_value_span(doc.src, bt)
		} else if (bt.spelling & tape.CONTAINER_STYLE) == STYLE_LITERAL {
			end, cok := close_end(doc, n.base)
			if !cok || end < bt.lo {
				return false, nil
			}
			lo, hi = bt.lo, end
		} else {
			return false, nil
		}
		vbuf := make([dynamic]u8, scx.scratch)
		same_line_tail := has_same_line_tail(doc.src, hi)
		sp_ok, verr := hcl_spell_value(scx.spec, ov, h, &vbuf, scx.scratch, n.base, same_line_tail)
		if verr != nil {
			delete(vbuf)
			return false, verr
		}
		if !sp_ok {
			delete(vbuf)
			return false, nil
		}
		// Indent continuation lines of multi-line container replacements inside indented blocks.
		if n.val.kind != .Raw && edit.node_kind(ov, h) >= .Array {
			line_lo := max(edit.line_start(doc.src, lo), u64(spell.bom_length(doc.src)))
			p_ind := line_lo
			for p_ind < lo && config.is_hws(doc.src[p_ind]) {
				p_ind += 1
			}
			attr_indent := doc.src[line_lo:p_ind]
			if len(attr_indent) > 0 {
				has_nl := false
				for b in vbuf {
					if b == '\n' {
						has_nl = true
						break
					}
				}
				if has_nl {
					indented := make([dynamic]u8, scx.scratch)
					ierr: runtime.Allocator_Error
					for b in vbuf {
						if _, ierr = append(&indented, b); ierr != nil {
							break
						}
						if b == '\n' {
							if _, ierr = append(&indented, ..attr_indent); ierr != nil {
								break
							}
						}
					}
					if ierr != nil {
						delete(indented)
						delete(vbuf)
						return false, ierr
					}
					delete(vbuf)
					vbuf = indented
				}
			}
		}
		is_raw := n.val.kind == .Raw
		push_owned_splice(scx, lo, hi, &vbuf, n.base, subtree_only = !is_raw, full_rewalk = is_raw) or_return
		return true, nil
	}

	if n.state == .Ancestor {
		if !n.has_edits || n.base == tape.NO_NODE {
			return true, nil
		}
		next_parent_body := parent_body
		next_label_depth := label_depth
		if is_root {
			next_parent_body = tape.ROOT
			next_label_depth = 0
		} else if u64(n.base) < u64(len(doc.nodes)) {
			bt := doc.nodes[n.base]
			st := bt.spelling & tape.CONTAINER_STYLE
			if bt.kind == .Object && st == STYLE_BLOCK {
				next_parent_body = n.base
				next_label_depth = 0
			} else if bt.kind == .Object && st == STYLE_IMPLICIT {
				next_label_depth = label_depth + 1
			}
		}
		reader := tape.Reader{doc = doc}
		c, p, cerr := tape.children(reader, n.base, scx.scratch, .All)
		if cerr != nil {
			return false, cerr
		}
		if p != .Found {
			return true, nil
		}
		defer tape.destroy_children(&c)
		for {
			_, vn, np := tape.next_child(reader, &c, .All)
			if np != .Found {
				break
			}
			if ch, found := ov.by_base[vn]; found {
				sub_ok := collect_splices(scx, ch, false, next_parent_body, next_label_depth) or_return
				if !sub_ok {
					return false, nil
				}
			}
		}
		return true, nil
	}

	// `n.state == .Container_Delta`:
	if is_root {
		return collect_body_delta_splices(scx, h, tape.ROOT, true)
	}
	if n.base == tape.NO_NODE || u64(n.base) >= u64(len(doc.nodes)) {
		return false, nil
	}
	bt := doc.nodes[n.base]
	st := bt.spelling & tape.CONTAINER_STYLE
	if bt.kind == .Object && st == STYLE_BLOCK {
		return collect_body_delta_splices(scx, h, n.base, false)
	}
	if bt.kind == .Object && st == STYLE_LITERAL {
		return collect_literal_obj_delta_splices(scx, h, n.base, parent_body)
	}
	if bt.kind == .Array && st == STYLE_LITERAL {
		return collect_literal_arr_delta_splices(scx, h, n.base, parent_body)
	}
	if bt.kind == .Object && st == STYLE_IMPLICIT {
		return collect_implicit_obj_delta_splices(scx, h, n.base, parent_body, label_depth)
	}
	if bt.kind == .Array && st == STYLE_IMPLICIT {
		return collect_implicit_arr_delta_splices(scx, h, n.base, parent_body, label_depth)
	}
	return false, nil
}

@(private = "file")
Hcl_Literal_Item :: struct {
	kn, vn:     tape.Node_Index,
	lo, hi:     u64,
	k_lo, k_hi: u64,
	head_lo:    u64,
	line_hi:    u64,
	comma_pos:  u64,
	has_comma:  bool,
	line_owned: bool,
	deleted:    bool,
	renamed:    bool,
	new_key:    string,
	handle:     Handle,
}

@(private = "file")
range_has_line_break :: proc "contextless" (src: []u8, lo, hi: u64) -> bool #no_bounds_check {
	a := min(lo, u64(len(src)))
	b := min(hi, u64(len(src)))
	for i := a; i < b; i += 1 {
		if src[i] == '\n' || src[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "file")
range_has_comment_token :: proc "contextless" (src: []u8, lo, hi: u64) -> bool #no_bounds_check {
	a := min(lo, u64(len(src)))
	b := min(hi, u64(len(src)))
	for i := a; i < b; i += 1 {
		c := src[i]
		if c == '#' || (c == '/' && i + 1 < b && (src[i + 1] == '/' || src[i + 1] == '*')) {
			return true
		}
	}
	return false
}

// Scans `[from, next_bound)` for optional comma, inline comments (`#`, `//`, single-line `/* ... */`),
// and clean line ending (or EOF when `eof_clean` is true).
@(private = "file")
scan_literal_tail :: proc "contextless" (
	src: []u8,
	from, next_bound: u64,
	allow_comma, eof_clean: bool,
) -> (
	has_comma: bool,
	comma_pos: u64,
	line_clean: bool,
	line_hi: u64,
) #no_bounds_check {
	p := min(from, next_bound)
	for p < next_bound {
		for p < next_bound && config.is_hws(src[p]) {
			p += 1
		}
		if p >= next_bound {
			return has_comma, comma_pos, eof_clean, next_bound
		}
		c := src[p]
		if allow_comma && c == ',' && !has_comma {
			has_comma = true
			comma_pos = p
			p += 1
			continue
		}
		if c == '\n' {
			return has_comma, comma_pos, true, p + 1
		}
		if c == '\r' && p + 1 < next_bound && src[p + 1] == '\n' {
			return has_comma, comma_pos, true, p + 2
		}
		if c == '#' || (c == '/' && p + 1 < next_bound && src[p + 1] == '/') {
			if eof_clean {
				return has_comma, comma_pos, true, next_bound
			}
			q := p
			for q < next_bound && src[q] != '\n' && !(src[q] == '\r' && q + 1 < next_bound && src[q + 1] == '\n') {
				q += 1
			}
			if q < next_bound {
				return has_comma, comma_pos, true, edit.next_line(src, q)
			}
			return has_comma, comma_pos, false, next_bound
		}
		if c == '/' && p + 1 < next_bound && src[p + 1] == '*' {
			p += 2
			closed := false
			for p + 1 < next_bound {
				if src[p] == '\n' || src[p] == '\r' {
					return has_comma, comma_pos, false, next_bound
				}
				if src[p] == '*' && src[p + 1] == '/' {
					p += 2
					closed = true
					break
				}
				p += 1
			}
			if !closed {
				return has_comma, comma_pos, false, next_bound
			}
			continue
		}
		return has_comma, comma_pos, false, next_bound
	}
	return has_comma, comma_pos, eof_clean, next_bound
}

@(private = "file")
append_hcl_literal_key :: proc(out: ^[dynamic]u8, key: string, ref_node: tape.Node_Index) -> Edit_Error {
	if !utf8.valid_string(key) {
		return edit.refuse(.Bad_Name, "HCL object key must be valid UTF-8", ref_node)
	}
	if is_hcl_ident(key) {
		append(out, key) or_return
	} else {
		config.append_double_quoted(out, key, false, escape_hcl_templates = true) or_return
	}
	return nil
}

@(private = "file")
collect_literal_items :: proc(
	doc: ^tape.Document,
	base_node: tape.Node_Index,
	is_obj: bool,
	open_lo, close_delim: u64,
	scratch: runtime.Allocator,
) -> (items: [dynamic]Hcl_Literal_Item, multiline: bool, gap_comments: bool, ok: bool, err: Edit_Error) {
	items.allocator = scratch
	reader := tape.Reader{doc = doc}
	c, p, cerr := tape.children(reader, base_node, scratch, .All)
	if cerr != nil {
		return nil, false, false, false, cerr
	}
	defer tape.destroy_children(&c)
	if p == .Found {
		prev_hi := open_lo + 1
		for {
			kn, vn, np := tape.next_child(reader, &c, .All)
			if np != .Found {
				break
			}
			v_lo, v_hi: u64
			vt := doc.nodes[vn]
			if vt.kind <= .Plain {
				v_lo, v_hi = hcl_value_span(doc.src, vt)
			} else {
				v_end, vcok := close_end(doc, vn)
				if !vcok || v_end < vt.lo {
					delete(items)
					return nil, false, false, false, nil
				}
				v_lo, v_hi = vt.lo, v_end
			}
			k_lo, k_hi, item_lo := u64(0), u64(0), v_lo
			if is_obj {
				if kn == tape.NO_NODE {
					delete(items)
					return nil, false, false, false, nil
				}
				k_lo, k_hi = hcl_value_span(doc.src, doc.nodes[kn])
				item_lo = k_lo
			}
			if item_lo < prev_hi || v_hi > close_delim {
				delete(items)
				return nil, false, false, false, nil
			}
			if _, aerr := append(&items, Hcl_Literal_Item{
				kn   = kn,
				vn   = vn,
				lo   = item_lo,
				hi   = v_hi,
				k_lo = k_lo,
				k_hi = k_hi,
			}); aerr != nil {
				delete(items)
				return nil, false, false, false, aerr
			}
			prev_hi = v_hi
		}
	}

	if len(items) == 0 {
		multiline = range_has_line_break(doc.src, open_lo + 1, close_delim)
		gap_comments = range_has_comment_token(doc.src, open_lo + 1, close_delim)
		return items, multiline, gap_comments, true, nil
	}

	if range_has_line_break(doc.src, open_lo + 1, items[0].lo) {
		multiline = true
	}
	if range_has_comment_token(doc.src, open_lo + 1, items[0].lo) {
		gap_comments = true
	}
	for i := 1; i < len(items); i += 1 {
		if range_has_line_break(doc.src, items[i - 1].hi, items[i].lo) {
			multiline = true
		}
		if range_has_comment_token(doc.src, items[i - 1].hi, items[i].lo) {
			gap_comments = true
		}
	}
	if range_has_line_break(doc.src, items[len(items) - 1].hi, close_delim) {
		multiline = true
	}
	if range_has_comment_token(doc.src, items[len(items) - 1].hi, close_delim) {
		gap_comments = true
	}

	bom_len := u64(spell.bom_length(doc.src))
	open_next := edit.next_line(doc.src, open_lo)
	for &it, i in items {
		next_bound := items[i + 1].lo if i + 1 < len(items) else close_delim
		has_comma, comma_pos, tail_clean, tail_hi := scan_literal_tail(doc.src, it.hi, next_bound, allow_comma = true, eof_clean = false)
		it.has_comma = has_comma
		it.comma_pos = comma_pos
		item_ls := max(edit.line_start(doc.src, it.lo), bom_len)
		starts_own := item_ls > open_lo && only_hws(doc.src, item_ls, it.lo)
		if multiline && starts_own && tail_clean {
			it.line_owned = true
			it.line_hi = tail_hi
			min_bound := items[i - 1].line_hi if i > 0 else open_next
			it.head_lo = edit.leading_comment_line_lo(doc, it.vn, item_ls, body_min_bound(doc, base_node, max(bom_len, min_bound)))
		} else {
			it.head_lo = it.lo
			it.line_hi = it.hi
		}
	}
	return items, multiline, gap_comments, true, nil
}

@(private = "file")
spell_literal_inserted_item :: proc(
	scx: ^Splice_Ctx,
	is_obj: bool,
	key: string,
	ins_h: Handle,
	item_indent: []u8,
	same_line_tail: bool,
	out: ^[dynamic]u8,
) -> (ok: bool, err: Edit_Error) {
	if ins_node, iok := edit.get_node(scx.ov, ins_h); iok && len(ins_node.facts) > 0 {
		return false, nil
	}
	vbuf := make([dynamic]u8, scx.scratch)
	defer delete(vbuf)
	sp_ok, verr := hcl_spell_value(scx.spec, scx.ov, ins_h, &vbuf, scx.scratch, tape.NO_NODE, same_line_tail)
	if verr != nil {
		return false, verr
	}
	if !sp_ok {
		return false, nil
	}
	if is_obj {
		append_hcl_literal_key(out, key, tape.NO_NODE) or_return
		append(out, " = ") or_return
	}
	ind_ok := append_indented_lines(out, vbuf[:], item_indent) or_return
	if !ind_ok {
		return false, nil
	}
	return true, nil
}

@(private = "file")
push_owned_moves_splice :: proc(
	scx: ^Splice_Ctx,
	lo, hi: u64,
	moves: ^[dynamic]edit.Move,
	base_node: tape.Node_Index,
) -> Edit_Error {
	mv_slice := moves[:]
	if err := edit.push_splice(&scx.splices, lo, hi, base_node = base_node, full_rewalk = true, moves = mv_slice); err != nil {
		delete(moves^)
		moves^ = {}
		return err
	}
	if _, aerr := append(&scx.owned_moves, mv_slice); aerr != nil {
		pop(&scx.splices)
		delete(moves^)
		moves^ = {}
		return aerr
	}
	moves^ = {}
	return nil
}

@(private = "file")
collect_literal_obj_delta_splices :: proc(
	scx: ^Splice_Ctx,
	obj_h: Handle,
	base_node: tape.Node_Index,
	parent_body: tape.Node_Index,
) -> (can_splice: bool, err: Edit_Error) {
	return collect_literal_delta_splices(scx, obj_h, base_node, parent_body, true)
}

@(private = "file")
collect_literal_arr_delta_splices :: proc(
	scx: ^Splice_Ctx,
	arr_h: Handle,
	base_node: tape.Node_Index,
	parent_body: tape.Node_Index,
) -> (can_splice: bool, err: Edit_Error) {
	return collect_literal_delta_splices(scx, arr_h, base_node, parent_body, false)
}

// Surgical delta splicing for `STYLE_LITERAL` `.Object` (`{ ... }`) and `.Array` (`[ ... ]`) expressions:
// preserves surrounding formatting, blank lines, `=` alignment, commas, and computed expression keys, and
// supports surgical `edit.Move` reordering / positional inserts when gaps are clean.
@(private = "file")
collect_literal_delta_splices :: proc(
	scx: ^Splice_Ctx,
	container_h: Handle,
	base_node: tape.Node_Index,
	parent_body: tape.Node_Index,
	is_obj: bool,
) -> (can_splice: bool, err: Edit_Error) {
	ov := scx.ov
	doc := ov.base
	scratch := scx.scratch

	bt := doc.nodes[base_node]
	close_hi, cok := close_end(doc, base_node)
	if !cok || close_hi < bt.lo + 2 {
		return false, nil
	}
	close_delim := close_hi - 1
	want_close := u8('}') if is_obj else u8(']')
	if doc.src[close_delim] != want_close {
		return false, nil
	}

	items, multiline, gap_comments, items_ok := collect_literal_items(doc, base_node, is_obj, bt.lo, close_delim, scratch) or_return
	defer delete(items)
	if !items_ok {
		return false, nil
	}

	members: []edit.Effective_Member
	owned_keys: []string
	elems: []edit.Effective_Element
	if is_obj {
		members, owned_keys = edit.effective_members(ov, container_h, scratch) or_return
		check_duplicate_member_keys(doc, members, scratch) or_return
	} else {
		elems = edit.effective_elements(ov, container_h, scratch) or_return
	}
	defer {
		if is_obj {
			edit.destroy_effective_members(members, owned_keys, scratch)
		} else {
			delete(elems, scratch)
		}
	}

	// Build unified effective slot order (`< len(items)` = base item, `>= len(items)` = inserted item).
	eff_count := len(members) if is_obj else len(elems)
	slots := make([dynamic]int, 0, eff_count, scratch)
	defer delete(slots)
	ins_keys := make([dynamic]string, scratch)
	defer delete(ins_keys)
	ins_handles := make([dynamic]Handle, scratch)
	defer delete(ins_handles)

	prev_base_idx := -1
	saw_insert := false
	has_reorder_or_pos_ins := false
	for i in 0 ..< eff_count {
		is_ins: bool
		b_idx: int
		h: Handle
		if is_obj {
			m := members[i]
			is_ins, b_idx, h = m.is_inserted, m.base_idx, m.handle
		} else {
			e := elems[i]
			is_ins, b_idx, h = e.is_inserted, e.base_idx, e.handle
		}
		if is_ins {
			if b_idx >= 0 {
				return false, nil
			}
			saw_insert = true
			ins_idx := len(ins_handles)
			append(&ins_keys, members[i].key if is_obj else "") or_return
			append(&ins_handles, h) or_return
			append(&slots, len(items) + ins_idx) or_return
			continue
		}
		if b_idx < 0 || b_idx >= len(items) {
			return false, nil
		}
		if saw_insert || b_idx < prev_base_idx {
			has_reorder_or_pos_ins = true
		}
		prev_base_idx = b_idx
		it := &items[b_idx]
		it.handle = h
		if is_obj && members[i].renamed {
			it.renamed = true
			it.new_key = members[i].key
		}
		append(&slots, b_idx) or_return
	}

	// Mark deleted items (those never reached by surviving slots).
	for &it in items {
		it.deleted = true
	}
	surviving_count := 0
	for s in slots {
		if s < len(items) {
			items[s].deleted = false
			surviving_count += 1
		}
	}

	// Determine indentation for multiline containers.
	eol := edit.detect_eol(doc.src)
	block_indent := line_indent_bytes(doc.src, bt.lo)
	close_ls := edit.line_start(doc.src, close_delim)
	close_line_clean := multiline && close_ls > bt.lo && only_hws(doc.src, close_ls, close_delim)
	close_indent := doc.src[close_ls:close_delim] if close_line_clean else block_indent
	item_indent: []u8
	synth_indent_buf: [64]u8
	if multiline {
		if len(items) > 0 && items[0].line_owned {
			item_indent = line_indent_bytes(doc.src, items[0].lo)
		} else {
			step := "\t" if (len(close_indent) > 0 && close_indent[0] == '\t') else "  "
			if len(close_indent) + len(step) > len(synth_indent_buf) {
				return false, nil
			}
			copy(synth_indent_buf[:len(close_indent)], close_indent)
			copy(synth_indent_buf[len(close_indent):], step)
			item_indent = synth_indent_buf[:len(close_indent) + len(step)]
		}
	} else {
		item_indent = block_indent
	}

	// Verify cleanliness before emitting any splices so we never leave partial mutations on `false, nil`.
	if !multiline && gap_comments && (surviving_count < len(items) || len(ins_handles) > 0 || has_reorder_or_pos_ins) {
		return false, nil
	}
	if multiline && surviving_count < len(items) {
		for it in items {
			if it.deleted && !it.line_owned {
				return false, nil
			}
		}
	}
	if multiline && len(ins_handles) > 0 && !close_line_clean {
		return false, nil
	}

	// Check reorder / positional-insert cleanliness.
	if has_reorder_or_pos_ins {
		if multiline {
			if !close_line_clean {
				return false, nil
			}
			open_next := edit.next_line(doc.src, bt.lo)
			for it in items {
				if !it.line_owned {
					return false, nil
				}
			}
			if len(items) > 0 {
				if !edit.range_only_ws(doc.src, open_next, items[0].head_lo) {
					return false, nil
				}
				for i := 1; i < len(items); i += 1 {
					if !edit.range_only_ws(doc.src, items[i - 1].line_hi, items[i].head_lo) {
						return false, nil
					}
				}
				if !edit.range_only_ws(doc.src, items[len(items) - 1].line_hi, close_ls) {
					return false, nil
				}
			}
		} else if gap_comments {
			return false, nil
		}
	}

	// Pre-spell all inserted entries/elements (if any) so unspellable/heredoc checks run before mutating `scx.splices`.
	ins_texts := make([][]u8, len(ins_handles), scratch)
	defer {
		for t in ins_texts {
			delete(t, scratch)
		}
		delete(ins_texts, scratch)
	}
	trailing_comma_style := len(items) > 0 && items[len(items) - 1].has_comma
	for ins_i in 0 ..< len(ins_handles) {
		ibuf := make([dynamic]u8, scratch)
		same_tail := !multiline || (!is_obj && (ins_i + 1 < len(ins_handles) || trailing_comma_style)) || (is_obj && trailing_comma_style)
		sp_ok, serr := spell_literal_inserted_item(scx, is_obj, ins_keys[ins_i], ins_handles[ins_i], item_indent, same_tail, &ibuf)
		if serr != nil {
			delete(ibuf)
			return false, serr
		}
		if !sp_ok {
			delete(ibuf)
			return false, nil
		}
		ins_texts[ins_i] = ibuf[:]
	}

	// Recurse into surviving edited children and emit key-rename splices.
	for it in items {
		if it.deleted {
			continue
		}
		if it.renamed {
			kbuf := make([dynamic]u8, scratch)
			if kerr := append_hcl_literal_key(&kbuf, it.new_key, it.kn); kerr != nil {
				delete(kbuf)
				return false, kerr
			}
			push_owned_splice(scx, it.k_lo, it.k_hi, &kbuf, it.kn, full_rewalk = true) or_return
		}
		if it.handle != edit.NO_HANDLE {
			sub_ok := collect_splices(scx, it.handle, false, parent_body, 0) or_return
			if !sub_ok {
				return false, nil
			}
		}
	}

	// Fast/clean reorder or positional insert path via `edit.Move`.
	if has_reorder_or_pos_ins {
		moves := make([dynamic]edit.Move, 0, len(slots) * 3 + 2, scratch)
		defer delete(moves)
		if !multiline {
			span_lo := items[0].lo if len(items) > 0 else bt.lo + 1
			span_hi := items[len(items) - 1].hi if len(items) > 0 else close_delim
			if len(items) == 0 && is_obj && len(slots) > 0 {
				append(&moves, edit.Move{text = transmute([]u8)string(" "), written = true}) or_return
			}
			for s, pos in slots {
				if pos > 0 {
					append(&moves, edit.Move{text = transmute([]u8)string(", "), written = true}) or_return
				}
				if s < len(items) {
					append(&moves, edit.Move{lo = items[s].lo, hi = items[s].hi}) or_return
				} else {
					append(&moves, edit.Move{text = ins_texts[s - len(items)], written = true}) or_return
				}
			}
			if len(items) == 0 && is_obj && len(slots) > 0 {
				append(&moves, edit.Move{text = transmute([]u8)string(" "), written = true}) or_return
			}
			push_owned_moves_splice(scx, span_lo, span_hi, &moves, base_node) or_return
			return true, nil
		}

		// Multiline `edit.Move` preserving each item's exact bytes, comments, and `=` alignment.
		span_lo := items[0].head_lo if len(items) > 0 else close_ls
		span_hi := items[len(items) - 1].line_hi if len(items) > 0 else close_ls
		for s, pos in slots {
			is_last_slot := pos + 1 >= len(slots)
			if s < len(items) {
				it := items[s]
				need_comma := !is_obj && !is_last_slot && !it.has_comma
				if need_comma {
					append(&moves, edit.Move{lo = it.head_lo, hi = it.hi}) or_return
					append(&moves, edit.Move{text = transmute([]u8)string(","), written = true}) or_return
					append(&moves, edit.Move{lo = it.hi, hi = it.line_hi}) or_return
				} else {
					append(&moves, edit.Move{lo = it.head_lo, hi = it.line_hi}) or_return
				}
			} else {
				lbuf := make([dynamic]u8, scratch)
				pushed_l := false
				defer if !pushed_l { delete(lbuf) }
				append(&lbuf, ..item_indent) or_return
				append(&lbuf, ..ins_texts[s - len(items)]) or_return
				if !is_obj && (!is_last_slot || trailing_comma_style) {
					append(&lbuf, ',') or_return
				} else if is_obj && trailing_comma_style && len(items) > 0 {
					append(&lbuf, ',') or_return
				}
				append(&lbuf, eol) or_return
				append(&moves, edit.Move{text = lbuf[:], written = true}) or_return
				append(&scx.owned_bufs, lbuf) or_return
				pushed_l = true
			}
		}
		push_owned_moves_splice(scx, span_lo, span_hi, &moves, base_node) or_return
		return true, nil
	}

	// Non-reordered path (modifications, deletions, tail appends).
	if !multiline {
		if surviving_count == 0 {
			if len(items) > 0 || len(ins_handles) > 0 {
				rbuf := make([dynamic]u8, scratch)
				if is_obj && len(ins_texts) > 0 {
					append(&rbuf, ' ') or_return
				}
				for t, ti in ins_texts {
					if ti > 0 {
						append(&rbuf, ", ") or_return
					}
					append(&rbuf, ..t) or_return
				}
				if is_obj && len(ins_texts) > 0 {
					append(&rbuf, ' ') or_return
				}
				push_owned_splice(scx, bt.lo + 1, close_delim, &rbuf, base_node, full_rewalk = true) or_return
			}
			return true, nil
		}

		// Delete removed items while keeping comma spacing clean.
		last_surv := -1
		for it, idx in items {
			if !it.deleted {
				last_surv = idx
			}
		}
		i := 0
		for i < len(items) {
			if !items[i].deleted {
				i += 1
				continue
			}
			if i > last_surv {
				del_lo := items[last_surv].hi
				del_hi := items[len(items) - 1].hi
				edit.push_splice(&scx.splices, del_lo, del_hi, base_node = items[i].vn, full_rewalk = true) or_return
				break
			}
			next_surv := i + 1
			for next_surv < len(items) && items[next_surv].deleted {
				next_surv += 1
			}
			edit.push_splice(&scx.splices, items[i].lo, items[next_surv].lo, base_node = items[i].vn, full_rewalk = true) or_return
			i = next_surv
		}

		if len(ins_texts) > 0 {
			ibuf := make([dynamic]u8, scratch)
			for t in ins_texts {
				append(&ibuf, ", ") or_return
				append(&ibuf, ..t) or_return
			}
			ins_pos := items[len(items) - 1].hi
			push_owned_splice(scx, ins_pos, ins_pos, &ibuf, base_node, full_rewalk = true) or_return
		}
		return true, nil
	}

	// Multiline non-reordered deletions and tail appends.
	last_surv := -1
	for it, idx in items {
		if it.deleted {
			edit.push_splice(&scx.splices, it.head_lo, it.line_hi, base_node = it.vn, full_rewalk = true) or_return
		} else {
			last_surv = idx
		}
	}
	if len(ins_texts) > 0 {
		if !is_obj && last_surv >= 0 && !items[last_surv].has_comma {
			cbuf := make([dynamic]u8, scratch)
			append(&cbuf, ',') or_return
			push_owned_splice(scx, items[last_surv].hi, items[last_surv].hi, &cbuf, items[last_surv].vn, full_rewalk = true) or_return
		}
		ibuf := make([dynamic]u8, scratch)
		for t, ti in ins_texts {
			is_last_ins := ti + 1 >= len(ins_texts)
			append(&ibuf, ..item_indent) or_return
			append(&ibuf, ..t) or_return
			if !is_obj && (!is_last_ins || trailing_comma_style) {
				append(&ibuf, ',') or_return
			} else if is_obj && trailing_comma_style && len(items) > 0 {
				append(&ibuf, ',') or_return
			}
			append(&ibuf, eol) or_return
		}
		push_owned_splice(scx, close_ls, close_ls, &ibuf, base_node, full_rewalk = true) or_return
	}
	return true, nil
}

// Surgical body-level delta splicing for root (`is_root == true`) and any `STYLE_BLOCK` object (`is_root == false`):
// supports in-place attribute insert (before closing `}` / EOF), attribute rename, attribute delete, and block delete.
@(private = "file")
collect_body_delta_splices :: proc(
	scx: ^Splice_Ctx,
	body_h: Handle,
	body_node: tape.Node_Index,
	is_root: bool,
) -> (can_splice: bool, err: Edit_Error) {
	ov := scx.ov
	doc := ov.base
	scratch := scx.scratch

	members, owned_keys := edit.effective_members(ov, body_h, scratch) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)
	check_duplicate_member_keys(doc, members, scratch) or_return

	reader := tape.Reader{doc = doc}
	n_base, _, lerr := tape.length(reader, body_node, scratch)
	if lerr != nil {
		return false, lerr
	}
	survived := make([]bool, n_base, scratch)
	defer delete(survived, scratch)

	eol := edit.detect_eol(doc.src)
	insert_buf := make([dynamic]u8, scratch)
	defer delete(insert_buf)

	// Determine insertion target and indentation for a `STYLE_BLOCK` body if any new members are appended.
	child_indent: []u8
	block_indent: []u8
	synth_indent_buf: [64]u8
	ins_at: u64 = u64(len(doc.src))
	single_line_empty_block := false
	has_inserts := false
	for m in members {
		if m.is_inserted {
			has_inserts = true
			break
		}
	}
	if has_inserts && !is_root {
		bn := doc.nodes[body_node]
		close_hi, cok := close_end(doc, body_node)
		if !cok || close_hi <= bn.lo + 1 {
			return false, nil
		}
		close_brace := close_hi - 1
		if doc.src[close_brace] != '}' {
			return false, nil
		}
		close_ls := edit.line_start(doc.src, close_brace)
		if only_hws(doc.src, close_ls, close_brace) {
			block_indent = doc.src[close_ls:close_brace]
			ins_at = close_ls
		} else if only_hws(doc.src, bn.lo + 1, close_brace) {
			// Single-line empty block like `locals {}` -> expand cleanly to multi-line.
			block_indent = line_indent_bytes(doc.src, bn.lo)
			ins_at = close_brace
			single_line_empty_block = true
		} else {
			// Non-empty single-line block like `block { a = 1 }` -> full rewrite.
			return false, nil
		}
		// Match indentation of existing first child if present; otherwise `block_indent + "  "` (or `\t`).
		found_child_ind := false
		if n_base > 0 {
			fc, fp, fcerr := tape.children(reader, body_node, scratch, .All)
			if fcerr != nil {
				return false, fcerr
			}
			if fp == .Found {
				defer tape.destroy_children(&fc)
				kn, vn, fnp := tape.next_child(reader, &fc, .All)
				if fnp == .Found {
					ref_lo := doc.nodes[kn].lo if kn != tape.NO_NODE else doc.nodes[vn].lo
					if edit.line_start(doc.src, ref_lo) > bn.lo {
						child_indent = line_indent_bytes(doc.src, ref_lo)
						found_child_ind = true
					}
				}
			}
		}
		if !found_child_ind {
			var_ind, ind_ok := make_child_indent(block_indent, synth_indent_buf[:])
			if !ind_ok {
				return false, nil
			}
			child_indent = var_ind
		}
	}

	prev_base_idx := -1
	saw_insert := false
	for m in members {
		if m.is_inserted {
			if m.base_idx >= 0 {
				return false, nil
			}
			if !is_hcl_ident(m.key) {
				return false, edit.refuse(.Bad_Name, "HCL attribute key must be a valid identifier")
			}
			ins_node, has_ins := edit.get_node(ov, m.handle)
			is_ins_block := false
			has_ins_comments := false
			if has_ins && len(ins_node.facts) > 0 {
				for f in ins_node.facts {
					if f.deleted {
						continue
					}
					if f.kind == .Comment {
						edit.validate_comment_lines(f.values, false) or_return
						has_ins_comments = true
						continue
					}
					if f.kind == .Style && f.style == .Block && edit.node_kind(ov, m.handle) == .Object {
						is_ins_block = true
						continue
					}
					if f.kind == .Template_Syntax || (f.kind == .Style && (f.style == .None || f.style == .Plain || f.style == .Double || f.style == .Flow)) {
						continue
					}
					return false, nil
				}
			}
			saw_insert = true
			if has_ins_comments {
				edit.append_line_comments(&insert_buf, ins_node.facts[:], "#", child_indent, eol) or_return
			}
			if is_ins_block && !has_ins_comments {
				blk_child_buf: [64]u8
				blk_child_ind, blk_ok := make_child_indent(child_indent, blk_child_buf[:])
				if !blk_ok {
					return false, nil
				}
				blk_wopts := Write_Options{tab = blk_child_ind[len(child_indent)] == '\t', indent = 0 if blk_child_ind[len(child_indent)] == '\t' else u8(len(blk_child_ind) - len(child_indent))}
				prefix_sp := [1]edit.Byte_Range{{lo = 0, hi = u64(len(m.key))}}
				bok, berr := append_formatted_block(&insert_buf, scx, m.handle, transmute([]u8)m.key, prefix_sp[:], nil, child_indent, blk_child_ind, blk_wopts, eol, false, allow_block_style = true)
				if berr != nil {
					return false, berr
				}
				if !bok {
					return false, nil
				}
				continue
			} else if is_ins_block {
				return false, nil
			}
			vbuf := make([dynamic]u8, scratch)
			defer delete(vbuf)
			sp_ok, verr := hcl_spell_value(scx.spec, ov, m.handle, &vbuf, scratch, tape.NO_NODE, false)
			if verr != nil {
				return false, verr
			}
			if !sp_ok {
				return false, nil
			}
			append(&insert_buf, ..child_indent) or_return
			append(&insert_buf, m.key) or_return
			append(&insert_buf, " = ") or_return
			ind_ok := append_indented_lines(&insert_buf, vbuf[:], child_indent) or_return
			if !ind_ok {
				return false, nil
			}
			append(&insert_buf, eol) or_return
			continue
		}
		// Positional insert before an existing base member or reordered members -> full document spell.
		if saw_insert || m.base_idx < prev_base_idx {
			return false, nil
		}
		prev_base_idx = m.base_idx
		if m.base_idx >= 0 && m.base_idx < len(survived) {
			survived[m.base_idx] = true
		}

		if m.renamed {
			vt := doc.nodes[m.base_val]
			if vt.kind > .Plain && (vt.spelling & tape.CONTAINER_STYLE) != STYLE_LITERAL {
				return false, nil
			}
			if !is_hcl_ident(m.key) {
				return false, edit.refuse(.Bad_Name, "HCL attribute key must be a valid identifier", m.base_key)
			}
			kt := doc.nodes[m.base_key]
			k_lo, k_hi := hcl_value_span(doc.src, kt)
			kbuf := make([dynamic]u8, scratch)
			if _, aerr := append(&kbuf, m.key); aerr != nil {
				delete(kbuf)
				return false, aerr
			}
			push_owned_splice(scx, k_lo, k_hi, &kbuf, m.base_key, full_rewalk = true) or_return
		}

		if m.handle != edit.NO_HANDLE {
			sub_ok := collect_splices(scx, m.handle, false, body_node, 0) or_return
			if !sub_ok {
				return false, nil
			}
		}
	}

	// Emit deletions for removed attributes or blocks inside this body.
	if n_base > 0 {
		c, _, cerr := tape.children(reader, body_node, scratch, .All)
		if cerr != nil {
			return false, cerr
		}
		defer tape.destroy_children(&c)
		idx := 0
		for {
			kn, vn, np := tape.next_child(reader, &c, .All)
			if np != .Found {
				break
			}
			if idx < len(survived) && !survived[idx] {
				vt := doc.nodes[vn]
				if vt.kind > .Plain && (vt.spelling & tape.CONTAINER_STYLE) != STYLE_LITERAL {
					bok := collect_delete_block_tree(scx, vn, body_node) or_return
					if !bok {
						return false, nil
					}
				} else {
					kt := doc.nodes[kn]
					val_hi: u64
					if vt.kind <= .Plain {
						_, val_hi = hcl_value_span(doc.src, vt)
					} else {
						end, cok := close_end(doc, vn)
						if !cok {
							return false, nil
						}
						val_hi = end
					}
					bom_len := u64(spell.bom_length(doc.src))
					line_lo := max(edit.line_start(doc.src, kt.lo), bom_len)
					if !only_hws(doc.src, line_lo, kt.lo) || !line_tail_clean(doc.src, val_hi) {
						return false, nil
					}
					if !is_root && line_lo <= doc.nodes[body_node].lo {
						return false, nil
					}
					line_hi := edit.next_line(doc.src, val_hi)
					del_lo := edit.leading_comment_line_lo(doc, vn, line_lo, body_min_bound(doc, body_node, bom_len))
					edit.push_splice(&scx.splices, del_lo, line_hi, base_node = vn, full_rewalk = true) or_return
				}
			}
			idx += 1
		}
	}

	if len(insert_buf) > 0 {
		full_ins := make([dynamic]u8, scratch)
		if is_root {
			bom_len := u64(spell.bom_length(doc.src))
			if edit.need_leading_eol(doc.src, scx.splices[:], ins_at, bom_len) {
				if _, aerr := append(&full_ins, eol); aerr != nil {
					delete(full_ins)
					return false, aerr
				}
			}
			if _, aerr := append(&full_ins, ..insert_buf[:]); aerr != nil {
				delete(full_ins)
				return false, aerr
			}
			push_owned_splice(scx, ins_at, ins_at, &full_ins, tape.ROOT, full_rewalk = true, end_insert = true) or_return
		} else {
			if single_line_empty_block {
				if _, aerr := append(&full_ins, eol); aerr != nil {
					delete(full_ins)
					return false, aerr
				}
			}
			if _, aerr := append(&full_ins, ..insert_buf[:]); aerr != nil {
				delete(full_ins)
				return false, aerr
			}
			if single_line_empty_block && len(block_indent) > 0 {
				if _, aerr := append(&full_ins, ..block_indent); aerr != nil {
					delete(full_ins)
					return false, aerr
				}
			}
			push_owned_splice(scx, ins_at, ins_at, &full_ins, body_node, full_rewalk = true) or_return
		}
	}

	return true, nil
}

// Surgical block deletion, in-place block label rename, and sibling labeled-block insertion on `STYLE_IMPLICIT`
// label-map objects (e.g. `del(.resource.aws_instance.web)`, renaming `"web"` -> `"api"`, or inserting
// `.resource.aws_instance.db = {ami: "ami-999"}`).
@(private = "file")
collect_implicit_obj_delta_splices :: proc(
	scx: ^Splice_Ctx,
	obj_h: Handle,
	base_node: tape.Node_Index,
	parent_body: tape.Node_Index,
	label_depth: int,
) -> (can_splice: bool, err: Edit_Error) {
	ov := scx.ov
	doc := ov.base
	scratch := scx.scratch

	members, owned_keys := edit.effective_members(ov, obj_h, scratch) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)
	check_duplicate_member_keys(doc, members, scratch) or_return

	// Must have at least one surviving sibling so the implicit label wrapper itself stays alive.
	if len(members) == 0 {
		return false, nil
	}

	reader := tape.Reader{doc = doc}
	n_base, _, lerr := tape.length(reader, base_node, scratch)
	if lerr != nil {
		return false, lerr
	}
	survived := make([]bool, n_base, scratch)
	defer delete(survived, scratch)

	prev_base_idx := -1
	saw_insert := false
	has_inserts := false
	any_survived := false
	for m in members {
		if m.is_inserted {
			if m.base_idx >= 0 {
				return false, nil
			}
			saw_insert = true
			has_inserts = true
			continue
		}
		if saw_insert || m.base_idx < prev_base_idx {
			return false, nil
		}
		prev_base_idx = m.base_idx
		if m.base_idx >= 0 && m.base_idx < len(survived) {
			survived[m.base_idx] = true
			any_survived = true
		}
		if m.renamed {
			if !utf8.valid_string(m.key) {
				return false, edit.refuse(.Bad_Name, "HCL block label must be valid UTF-8", m.base_key)
			}
			vt := doc.nodes[m.base_val]
			if (vt.spelling & tape.CONTAINER_STYLE) == STYLE_IMPLICIT && m.handle != edit.NO_HANDLE {
				return false, nil
			}
			lbuf := make([dynamic]u8, scratch)
			defer delete(lbuf)
			config.append_double_quoted(&lbuf, m.key, false, escape_hcl_templates = true) or_return
			rok := collect_rename_label_splices(scx, m.base_val, label_depth + 1, lbuf[:]) or_return
			if !rok {
				return false, nil
			}
		}
		if m.handle != edit.NO_HANDLE {
			sub_ok := collect_splices(scx, m.handle, false, parent_body, label_depth + 1) or_return
			if !sub_ok {
				return false, nil
			}
		}
	}

	last_blk := tape.NO_NODE
	last_hi: u64
	c, _, cerr := tape.children(reader, base_node, scratch, .All)
	if cerr != nil {
		return false, cerr
	}
	defer tape.destroy_children(&c)
	idx := 0
	for {
		_, vn, np := tape.next_child(reader, &c, .All)
		if np != .Found {
			break
		}
		if idx < len(survived) && !survived[idx] {
			bok := collect_delete_block_tree(scx, vn, parent_body) or_return
			if !bok {
				return false, nil
			}
		} else if has_inserts {
			sub_blk, sub_hi, sub_ok := find_last_block_in_subtree(doc, vn, scratch) or_return
			if !sub_ok {
				return false, nil
			}
			if last_blk == tape.NO_NODE || sub_hi > last_hi {
				last_blk = sub_blk
				last_hi = sub_hi
			}
		}
		idx += 1
	}

	if has_inserts {
		if !any_survived || last_blk == tape.NO_NODE || !line_tail_clean(doc.src, last_hi) {
			return false, nil
		}
		hdr_spans := make([dynamic]edit.Byte_Range, scratch)
		defer delete(hdr_spans)
		block_indent, hok := parse_block_header_spans(doc.src, doc.nodes[last_blk].lo, &hdr_spans) or_return
		if !hok || len(hdr_spans) < label_depth + 2 {
			return false, nil
		}
		synth_buf: [64]u8
		child_indent, wopts, dok := detect_block_indents(doc, last_blk, block_indent, synth_buf[:], scratch) or_return
		if !dok {
			return false, nil
		}
		prefix_spans := hdr_spans[:label_depth + 1]
		rem_labels := len(hdr_spans) - 1 - (label_depth + 1)
		eol := edit.detect_eol(doc.src)
		ins_at := edit.next_line(doc.src, last_hi)
		leading_blank := parent_body == tape.ROOT

		ins_buf := make([dynamic]u8, scratch)
		if ins_at > 0 && doc.src[ins_at - 1] != '\n' {
			if _, aerr := append(&ins_buf, eol); aerr != nil {
				delete(ins_buf)
				return false, aerr
			}
		}
		extra_labels := make([dynamic]string, scratch)
		defer delete(extra_labels)
		for m in members {
			if !m.is_inserted {
				continue
			}
			if _, aerr := append(&extra_labels, m.key); aerr != nil {
				delete(ins_buf)
				return false, aerr
			}
			fok, ferr := append_inserted_label_tree(&ins_buf, scx, m.handle, rem_labels, doc.src, prefix_spans, &extra_labels, block_indent, child_indent, wopts, eol, leading_blank)
			pop(&extra_labels)
			if ferr != nil {
				delete(ins_buf)
				return false, ferr
			}
			if !fok {
				delete(ins_buf)
				return false, nil
			}
		}
		push_owned_splice(scx, ins_at, ins_at, &ins_buf, base_node, full_rewalk = true) or_return
	}
	return true, nil
}

// Surgical block deletion and tail append on `STYLE_IMPLICIT` promoted block arrays
// (e.g. `del(.ingress[0])` when >= 2 blocks survive, or `.ingress += [{from_port: 443}]`).
@(private = "file")
collect_implicit_arr_delta_splices :: proc(
	scx: ^Splice_Ctx,
	arr_h: Handle,
	base_node: tape.Node_Index,
	parent_body: tape.Node_Index,
	label_depth: int,
) -> (can_splice: bool, err: Edit_Error) {
	ov := scx.ov
	doc := ov.base
	scratch := scx.scratch

	elems := edit.effective_elements(ov, arr_h, scratch) or_return
	defer delete(elems, scratch)

	// Require at least 2 effective blocks so HCL re-parsing keeps the promoted `.Array` shape.
	if len(elems) < 2 {
		return false, nil
	}

	reader := tape.Reader{doc = doc}
	n_base, _, lerr := tape.length(reader, base_node, scratch)
	if lerr != nil {
		return false, lerr
	}
	survived := make([]bool, n_base, scratch)
	defer delete(survived, scratch)

	prev_base_idx := -1
	saw_insert := false
	has_inserts := false
	any_survived := false
	for e in elems {
		if e.is_inserted {
			saw_insert = true
			has_inserts = true
			continue
		}
		if saw_insert || e.base_idx < prev_base_idx {
			return false, nil
		}
		prev_base_idx = e.base_idx
		if e.base_idx >= 0 && e.base_idx < len(survived) {
			survived[e.base_idx] = true
			any_survived = true
		}
		if e.handle != edit.NO_HANDLE {
			sub_ok := collect_splices(scx, e.handle, false, parent_body, 0) or_return
			if !sub_ok {
				return false, nil
			}
		}
	}

	last_blk := tape.NO_NODE
	last_hi: u64
	c, _, cerr := tape.children(reader, base_node, scratch, .All)
	if cerr != nil {
		return false, cerr
	}
	defer tape.destroy_children(&c)
	idx := 0
	for {
		_, vn, np := tape.next_child(reader, &c, .All)
		if np != .Found {
			break
		}
		if idx < len(survived) && !survived[idx] {
			bok := collect_delete_block_tree(scx, vn, parent_body) or_return
			if !bok {
				return false, nil
			}
		} else if has_inserts {
			sub_blk, sub_hi, sub_ok := find_last_block_in_subtree(doc, vn, scratch) or_return
			if !sub_ok {
				return false, nil
			}
			if last_blk == tape.NO_NODE || sub_hi > last_hi {
				last_blk = sub_blk
				last_hi = sub_hi
			}
		}
		idx += 1
	}

	if has_inserts {
		if !any_survived || last_blk == tape.NO_NODE || !line_tail_clean(doc.src, last_hi) {
			return false, nil
		}
		hdr_spans := make([dynamic]edit.Byte_Range, scratch)
		defer delete(hdr_spans)
		block_indent, hok := parse_block_header_spans(doc.src, doc.nodes[last_blk].lo, &hdr_spans) or_return
		if !hok || len(hdr_spans) != label_depth + 1 {
			return false, nil
		}
		synth_buf: [64]u8
		child_indent, wopts, dok := detect_block_indents(doc, last_blk, block_indent, synth_buf[:], scratch) or_return
		if !dok {
			return false, nil
		}
		eol := edit.detect_eol(doc.src)
		ins_at := edit.next_line(doc.src, last_hi)
		leading_blank := parent_body == tape.ROOT && preceded_by_blank_line(doc.src, edit.line_start(doc.src, doc.nodes[last_blk].lo))

		ins_buf := make([dynamic]u8, scratch)
		if ins_at > 0 && doc.src[ins_at - 1] != '\n' {
			if _, aerr := append(&ins_buf, eol); aerr != nil {
				delete(ins_buf)
				return false, aerr
			}
		}
		for e in elems {
			if !e.is_inserted {
				continue
			}
			fok, ferr := append_formatted_block(&ins_buf, scx, e.handle, doc.src, hdr_spans[:], nil, block_indent, child_indent, wopts, eol, leading_blank)
			if ferr != nil {
				delete(ins_buf)
				return false, ferr
			}
			if !fok {
				delete(ins_buf)
				return false, nil
			}
		}
		push_owned_splice(scx, ins_at, ins_at, &ins_buf, base_node, full_rewalk = true) or_return
	}
	return true, nil
}

@(private = "file")
hcl_spell_document :: proc(spec: Spec, ov: ^Overlay, out: ^[dynamic]u8, opts: Edit_Options, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: Edit_Error) {
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {
		target_format     = as(spec),
		flags             = {.Include_Root_Comments},
		key_spelling_mask = SPELLING_EXPR_KEY,
	}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)

	wopts := Write_Options{
		indent = opts.indent,
		tab    = opts.tab,
	}
	encoded, w_dropped, werr := write(&tmp_doc, spec, wopts, scratch)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in HCL", "HCL write failed")
	}
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return w_dropped, nil
}

@(private = "file")
validate_hcl_raw_value :: proc(
	raw: string,
	spec: Spec,
	scratch: runtime.Allocator,
	base_node: tape.Node_Index,
	same_line_tail: bool,
) -> (can_splice: bool, err: Edit_Error) {
	if len(raw) == 0 || raw[0] == '\n' || raw[0] == '\r' || raw[len(raw) - 1] == '\n' || raw[len(raw) - 1] == '\r' {
		return false, edit.refuse(.Unspellable_Value, "raw HCL fragment must be a single expression", base_node)
	}
	wrapped, aerr := make([]u8, 4 + len(raw), scratch)
	if aerr != nil {
		return false, aerr
	}
	defer delete(wrapped, scratch)
	wrapped[0], wrapped[1], wrapped[2], wrapped[3] = 'v', ' ', '=', ' '
	copy(wrapped[4:], raw)
	doc, berr := build(wrapped, spec, {}, scratch)
	if berr != nil {
		return false, edit.convert_tape_error(berr)
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) < 3 || doc.nodes[0].kind != .Object || len(doc.facts) > 0 {
		return false, edit.refuse(.Unspellable_Value, "raw HCL fragment must be a single expression", base_node)
	}
	r := tape.Reader{doc = &doc}
	n, _, lerr := tape.length(r, tape.ROOT, scratch)
	if lerr != nil {
		return false, lerr
	}
	if n != 1 {
		return false, edit.refuse(.Unspellable_Value, "raw HCL fragment must be a single expression", base_node)
	}
	vtok := doc.nodes[2]
	vlo, vhi: u64
	if vtok.kind <= .Plain {
		vlo, vhi = hcl_value_span(wrapped, vtok)
	} else {
		ce, cok := close_end(&doc, 2)
		if !cok {
			return false, edit.refuse(.Unspellable_Value, "raw HCL fragment must be a single expression", base_node)
		}
		vlo, vhi = vtok.lo, ce
	}
	if vlo != 4 || vhi != u64(len(wrapped)) {
		return false, edit.refuse(.Unspellable_Value, "raw HCL fragment must be a single expression", base_node)
	}
	// If splicing before tokens on the same line (`,`, `]`, `}`, or inline comment), fall back to full rewrite
	// when the raw value is or ends with a heredoc marker.
	if same_line_tail {
		if (vtok.spelling & SPELLING_HEREDOC_MASK) != 0 {
			return false, nil
		}
		if vtok.kind == .Plain && plain_ends_with_heredoc(string(doc.src[vtok.lo:][:vtok.n])) {
			return false, nil
		}
	}
	return true, nil
}

@(private = "file")
hcl_spell_value :: proc(
	spec: Spec,
	ov: ^Overlay,
	h: Handle,
	out: ^[dynamic]u8,
	scratch: runtime.Allocator,
	base_node: tape.Node_Index,
	same_line_tail: bool,
) -> (can_splice: bool, err: Edit_Error) {
	n, ok := edit.get_node(ov, h)
	if !ok {
		return false, edit.refuse(.Bad_Handle, "invalid handle in hcl_spell_value")
	}
	ref_base := n.base if n.base != tape.NO_NODE else base_node

	if n.state == .Replaced {
		nbuf: [72]u8 = ---
		#partial switch n.val.kind {
		case .Null:
			append(out, "null") or_return
			return true, nil
		case .False:
			append(out, "false") or_return
			return true, nil
		case .True:
			append(out, "true") or_return
			return true, nil
		case .Int:
			ln := spell.put_i64(&nbuf[0], n.val.i)
			append(out, ..nbuf[:ln]) or_return
			return true, nil
		case .Uint:
			ln := spell.put_u64(&nbuf[0], n.val.u)
			append(out, ..nbuf[:ln]) or_return
			return true, nil
		case .Float:
			ln, fok := spell.put_f64(&nbuf[0], n.val.f)
			if !fok {
				return false, edit.refuse(.Unspellable_Value, "non-finite number cannot be represented in HCL", ref_base)
			}
			append(out, ..nbuf[:ln]) or_return
			return true, nil
		case .Number_Text:
			if !tape.is_json_number(transmute([]u8)n.val.text) {
				return false, edit.refuse(.Unspellable_Value, "invalid number text for HCL", ref_base)
			}
			append(out, n.val.text) or_return
			return true, nil
		case .String:
			if !utf8.valid_string(n.val.text) {
				return false, edit.refuse(.Unspellable_Value, "HCL string must be valid UTF-8", ref_base)
			}
			if st, has_st := edit.explicit_style(n); has_st && st == .Plain && is_valid_plain_expr(n.val.text, scratch) {
				if same_line_tail && plain_ends_with_heredoc(n.val.text) {
					return false, nil
				}
				append(out, n.val.text) or_return
				return true, nil
			}
			template := false
			if on, explicit := edit.explicit_template_syntax(n); explicit {
				template = on
			} else if ref_base != tape.NO_NODE && uint(ref_base) < uint(len(ov.base.nodes)) {
				template = tape.template_syntax(ov.base, ref_base)
			}
			append_hcl_quoted(out, n.val.text, false, template) or_return
			return true, nil
		case .Raw:
			raw_ok := validate_hcl_raw_value(n.val.text, spec, scratch, ref_base, same_line_tail) or_return
			if !raw_ok {
				return false, nil
			}
			append(out, n.val.text) or_return
			return true, nil
		}
	}

	// Container or `.Base_Ref` / `.Bytes`: materialize wrapped as `{ v = <val> }` with `target_format = as(spec)`.
	tmp_doc := edit.materialize_subtree(ov, h, ref_base, {
		wrap_key          = "v",
		root_style        = .Flow,
		target_format     = as(spec),
		key_spelling_mask = SPELLING_EXPR_KEY,
	}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)

	// If the materialized root value carries leading or inline comments, fall back to full document rewrite
	// so comments are never spliced inside a value span.
	if len(tmp_doc.nodes) >= 3 && (tmp_doc.present & tape.COMMENTS) != {} {
		for f in tape.facts_of(&tmp_doc, 2) {
			if f.kind == .Comment || f.kind == .Comment_Inline {
				return false, nil
			}
		}
	}

	encoded, _, werr := write(&tmp_doc, spec, {}, scratch)
	if werr != nil {
		return false, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in HCL", "HCL write failed")
	}
	defer delete(encoded, scratch)

	if len(encoded) < 4 || string(encoded[:4]) != "v = " {
		return false, nil
	}
	val_bytes := encoded[4:]
	if len(val_bytes) > 0 && val_bytes[len(val_bytes) - 1] == '\n' {
		val_bytes = val_bytes[:len(val_bytes) - 1]
	}
	append(out, ..val_bytes) or_return
	return true, nil
}
