package hcl

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Lossless byte-preserving HCL2 editing (`hcledit`-grade) over `edit.Overlay`:
// - Clean overlay -> verbatim pass-through via `edit.commit_guard` (including under `--reflow`).
// - Scalar or literal-container value replacement anywhere in the tree -> minimal `subtree_only` byte splice
//   keeping untouched bytes, blocks, labels, alignment, and comments verbatim.
// - Surgical body-level splices at root AND inside any existing `STYLE_BLOCK` body:
//   in-place attribute insert (before block's closing `}` with matched indentation), attribute delete,
//   attribute rename, and block/labeled-block deletion (`del(.resource.aws_instance.web)`, `del(.locals)`, etc.).
// - Complex structural edits, reorders, non-local comment/fact overrides, or `opts.reflow` -> full-document
//   spell via `edit.materialize_subtree(target_format = as(spec))` + `hcl.write` (refusing unplaceable
//   comments on same-format reflow with `.Fact_No_Place`).

Overlay :: edit.Overlay

edit_init :: edit.init
edit_destroy :: edit.destroy

@(private = "file")
WRAP_KEY :: "v"
@(private = "file")
WRAP_PREFIX :: "v = "

@(require_results)
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (
	res: edit.Commit_Result,
	err: edit.Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Hcl) or_return
	return commit_hcl(ov, resolved, opts, allocator)
}

@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (
	doc: tape.Document,
	res: edit.Commit_Result,
	err: edit.Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Hcl) or_return
	res = commit_hcl(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(
		ov.base, &res, as(resolved), opts, resolved, build, allocator,
		full_opts = {budget = opts.budget},
		wrap_prefix = WRAP_PREFIX,
		strip_nodes = 2,
	) or_return
	return doc, res, nil
}

@(private)
Splice_Ctx :: struct {
	spec:        Spec,
	opts:        edit.Options,
	ov:          ^Overlay,
	splices:     ^[dynamic]edit.Splice,
	scratch:     runtime.Allocator,
	eol:         string,
	bom_len:     u64,
	dropped:     tape.Facts,
	same_format: bool,
}

@(private = "file")
hcl_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	scx := (^Splice_Ctx)(data)
	return validate(src, scx.spec, {budget = scx.opts.budget}, allocator)
}

@(private = "file")
hcl_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, edit.Error) {
	_ = scratch
	scx := (^Splice_Ctx)(user)
	if scx.opts.budget != {} {
		return true, nil
	}
	for r in recs {
		if r.dst_hi <= r.dst_lo || r.dst_hi > u64(len(out)) {
			continue
		}
		seg := out[r.dst_lo:r.dst_hi]
		if kernel.ascii_prefix(seg) < len(seg) {
			return true, nil
		}
		for i := 0; i + 1 < len(seg); i += 1 {
			c := seg[i]
			if (c == '$' || c == '%') && seg[i + 1] == '{' {
				return true, nil
			}
		}
	}
	return false, nil
}

@(private = "file")
hcl_spell_cb :: proc(user: rawptr, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: edit.Error) {
	scx := (^Splice_Ctx)(user)
	w_dropped := hcl_spell_document(scx.spec, ov, out, scx.opts, scratch) or_return
	if scx.same_format && (w_dropped & tape.COMMENTS) != {} {
		return {}, edit.refuse(.Fact_No_Place, "HCL comment cannot be placed on this node")
	}
	return w_dropped, nil
}

@(private = "file", require_results)
hcl_reflow_or_refuse :: #force_inline proc(
	scx: ^Splice_Ctx,
	ov: ^Overlay,
	doc: ^tape.Document,
	same_format: bool,
	msg: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> edit.Error {
	return edit.reflow_or_refuse(scx.opts.reflow, ov, doc, same_format, msg, splices, dropped, scratch, scx, hcl_spell_cb)
}

@(private = "file")
hcl_struct_emit :: proc(
	user: rawptr,
	ov: ^Overlay,
	doc: ^tape.Document,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> edit.Error {
	scx := (^Splice_Ctx)(user)
	scx.ov, scx.splices, scx.scratch = ov, splices, scratch
	scx.eol = eol
	scx.bom_len = u64(spell.bom_length(doc.src))
	scx.dropped = {}

	same_format, need_reflow := edit.struct_root_needs_reflow(ov, doc, as(scx.spec), scx.opts.reflow, check_dropped = false)
	scx.same_format = same_format
	if need_reflow {
		return hcl_reflow_or_refuse(scx, ov, doc, same_format, "HCL edit requires --reflow", splices, dropped, scratch)
	}

	ok_splice := collect_splices(scx, ov.root, true, tape.ROOT, 0) or_return
	if !ok_splice {
		return hcl_reflow_or_refuse(scx, ov, doc, same_format, "HCL structural edit requires --reflow", splices, dropped, scratch)
	}

	has_subtree_only := false
	for sp in splices^ {
		if .Subtree_Only in sp.flags {
			has_subtree_only = true
			break
		}
	}
	if has_subtree_only && edit.doc_has_nonmonotonic_lo(doc, skip_container_style = STYLE_IMPLICIT) {
		for &sp in splices^ {
			sp.flags -= {.Subtree_Only}
			sp.flags += {.Full_Rewalk}
		}
	}
	if dropped != nil {
		dropped^ = scx.dropped
	}
	return nil
}

@(private = "file")
commit_hcl :: proc(
	ov: ^Overlay,
	spec: Spec,
	opts: edit.Options,
	allocator: runtime.Allocator,
) -> (
	res: edit.Commit_Result,
	err: edit.Error,
) {
	scx := Splice_Ctx{spec = spec, opts = opts}
	tc := edit.Text_Composer{
		target        = as(spec),
		extra_clean   = true,
		req_root      = .End,
		validate      = hcl_edit_validate,
		validate_data = &scx,
		struct_emit   = hcl_struct_emit,
		frag_check    = hcl_frag_check,
		user          = &scx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private)
hcl_write_opts :: proc "contextless" (opts: edit.Options, fallback_indent: u8 = 2, fallback_tab := false) -> Write_Options {
	if opts.tab {
		return {tab = true}
	}
	if opts.indent > 0 && opts.indent <= 8 {
		return {indent = opts.indent}
	}
	return {tab = fallback_tab, indent = 0 if fallback_tab else fallback_indent}
}

@(private)
hcl_style_ok :: proc "contextless" (s: tape.Style) -> bool {
	return s == .None || s == .Plain || s == .Double || s == .Flow
}

// Reports whether `src[pos:]` up to the next line break or EOF contains only optional horizontal whitespace
// and at most inline comments (`#`, `//`, `/* ... */`), with no trailing code tokens (such as `}` on a single-line block).
@(private)
line_tail_clean :: proc "contextless" (src: []u8, pos: u64) -> bool #no_bounds_check {
	_, clean, _ := scan_literal_tail(src, pos, u64(len(src)), allow_comma = false, eof_clean = true)
	return clean
}

// Appends one indentation step (`\t` if `parent_indent` starts with `\t`, else `"  "`) into `buf`.
@(private)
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
@(private)
body_min_bound :: proc "contextless" (doc: ^tape.Document, parent_body: tape.Node_Index, bom_len: u64) -> u64 #no_bounds_check {
	if parent_body != tape.ROOT {
		return max(bom_len, doc.nodes[parent_body].lo + 1)
	}
	return bom_len
}

// Reports whether `b` contains a `<<` heredoc opener outside double-quoted strings and comments.
@(private)
contains_heredoc_opener :: proc "contextless" (b: []u8) -> bool #no_bounds_check {
	n := len(b)
	for i := 0; i + 1 < n; {
		c := b[i]
		if c == '"' {
			i = skip_quoted_raw(b, i)
			continue
		}
		if c == '#' || (c == '/' && b[i + 1] == '/') {
			i += 1
			for i < n && b[i] != '\n' {
				i += 1
			}
			continue
		}
		if c == '/' && b[i + 1] == '*' {
			i += 2
			for i + 1 < n && !(b[i] == '*' && b[i + 1] == '/') {
				i += 1
			}
			i = min(i + 2, n)
			continue
		}
		if c == '<' && b[i + 1] == '<' {
			return true
		}
		i += 1
	}
	return false
}

// Appends `text` to `out`, normalizing `\n` (and `\r\n`) to `eol` and inserting `indent` on each line.
// Returns `ok = false` when `len(indent) > 0` and `text` contains a `<<` heredoc opener outside literals/comments.
@(private)
append_indented_lines :: proc(
	out: ^[dynamic]u8,
	text: []u8,
	indent: []u8,
	eol: string,
	skip_blank := false,
	indent_first := false,
) -> (ok: bool, err: runtime.Allocator_Error) {
	if len(indent) > 0 && contains_heredoc_opener(text) {
		return false, nil
	}
	if len(indent) == 0 && eol == "\n" {
		append(out, ..text) or_return
		return true, nil
	}
	start := 0
	first := true
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\n' {
			line := text[start:i]
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			if (len(line) > 0 || !skip_blank) && (!first || indent_first) {
				append(out, ..indent) or_return
			}
			append(out, ..line) or_return
			append(out, eol) or_return
			start = i + 1
			first = false
		}
	}
	if start < len(text) {
		line := text[start:]
		if (!first || indent_first) && (len(line) > 0 || !skip_blank) {
			append(out, ..indent) or_return
		}
		append(out, ..line) or_return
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
@(private)
check_duplicate_member_keys :: proc(doc: ^tape.Document, members: []edit.Effective_Member, scratch: runtime.Allocator) -> edit.Error {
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
	for n > size - (size >> 2) {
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

// Unified view over effective object members or array elements for delta splicing.
@(private)
Effective_Slot :: struct {
	key:         string,
	handle:      edit.Handle,
	base_idx:    int,
	base_val:    tape.Node_Index,
	is_inserted: bool,
	renamed:     bool,
}

@(private)
Effective_Slots :: struct {
	members:    []edit.Effective_Member,
	elems:      []edit.Effective_Element,
	owned_keys: string,
	is_obj:     bool,
}

@(private)
load_effective_slots :: proc(
	ov: ^Overlay,
	container_h: edit.Handle,
	is_obj: bool,
	scratch: runtime.Allocator,
) -> (es: Effective_Slots, err: edit.Error) {
	es.is_obj = is_obj
	order_err: edit.Error
	if is_obj {
		es.members, es.owned_keys = edit.effective_members(ov, container_h, scratch, &order_err) or_return
		if order_err != nil {
			edit.destroy_effective_members(es.members, es.owned_keys, scratch)
			return {}, order_err
		}
		if derr := check_duplicate_member_keys(ov.base, es.members, scratch); derr != nil {
			edit.destroy_effective_members(es.members, es.owned_keys, scratch)
			return {}, derr
		}
	} else {
		es.elems = edit.effective_elements(ov, container_h, scratch, &order_err) or_return
		if order_err != nil {
			delete(es.elems, scratch)
			return {}, order_err
		}
	}
	return es, nil
}

@(private)
destroy_effective_slots :: proc(es: ^Effective_Slots, scratch: runtime.Allocator) {
	if es.is_obj {
		edit.destroy_effective_members(es.members, es.owned_keys, scratch)
	} else {
		delete(es.elems, scratch)
	}
}

@(private)
effective_slots_len :: proc "contextless" (es: ^Effective_Slots) -> int {
	return len(es.members) if es.is_obj else len(es.elems)
}

@(private)
effective_slot_at :: proc "contextless" (es: ^Effective_Slots, i: int) -> Effective_Slot {
	if es.is_obj {
		m := es.members[i]
		return {
			key         = m.key,
			handle      = m.handle,
			base_idx    = m.base_idx,
			base_val    = m.base_val,
			is_inserted = m.is_inserted,
			renamed     = m.renamed,
		}
	}
	e := es.elems[i]
	return {
		handle      = e.handle,
		base_idx    = e.base_idx,
		is_inserted = e.is_inserted,
	}
}

@(private)
hcl_child_count :: proc(doc: ^tape.Document, node: tape.Node_Index, scratch: runtime.Allocator) -> (n: int, err: edit.Error) {
	if cnt := tape.child_count(doc, node, doc.nodes[node]); cnt >= 0 {
		return cnt, nil
	}
	cnt, _, terr := tape.length(tape.Reader{doc = doc}, node, scratch)
	if terr != nil {
		return 0, edit.convert_tape_error(terr)
	}
	return cnt, nil
}

@(private)
hcl_node_byte_span :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index) -> (lo, hi: u64, ok: bool) {
	lo, hi, ok = edit.node_byte_span(doc, node)
	if !ok || hi < lo {
		return 0, 0, false
	}
	return lo, hi, true
}

// Parses a clean single-line block header `[line_start(brace_lo), brace_lo)` into its leading `indent`
// and ordered token byte ranges (`spans[0]` = block type identifier, `spans[1..]` = quoted or bare labels).
// Returns `ok = false` on single-line nested blocks, inline comments, or closing `*/` before `{`.
@(private)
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

// Detects child indentation and `Write_Options` for a block matching `blk_node`'s existing children
// (falling back to `scx_opts` or `block_indent + "  "` / `\t`).
@(private)
detect_block_indents :: proc(
	doc: ^tape.Document,
	blk_node: tape.Node_Index,
	block_indent: []u8,
	synth_buf: []u8,
	opts: edit.Options,
	scratch: runtime.Allocator,
) -> (child_indent: []u8, wopts: Write_Options, ok: bool, err: edit.Error) {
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
				ci := transmute([]u8)edit.line_indent(doc.src, ref_lo)
				if len(ci) > len(block_indent) && string(ci[:len(block_indent)]) == string(block_indent) {
					step := ci[len(block_indent):]
					if step[0] == '\t' {
						return ci, {tab = true}, true, nil
					}
					if len(step) <= 8 {
						return ci, {indent = u8(len(step))}, true, nil
					}
				}
				return ci, hcl_write_opts(opts), true, nil
			}
		}
	}
	ci, iok := make_child_indent(block_indent, synth_buf)
	if !iok {
		return nil, {}, false, nil
	}
	use_tab := len(block_indent) > 0 && block_indent[0] == '\t'
	return ci, hcl_write_opts(opts, fallback_tab = use_tab), true, nil
}

// Collects every leaf `STYLE_BLOCK` node inside a `STYLE_BLOCK` or `STYLE_IMPLICIT` subtree.
@(private)
collect_block_leaves :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	out: ^[dynamic]tape.Node_Index,
	scratch: runtime.Allocator,
) -> (ok: bool, err: edit.Error) {
	nd := doc.nodes[node]
	st := nd.spelling & tape.CONTAINER_STYLE
	if nd.kind == .Object && st == STYLE_BLOCK {
		append(out, node) or_return
		return true, nil
	}
	if st == STYLE_IMPLICIT && (nd.kind == .Object || nd.kind == .Array) {
		reader := tape.Reader{doc = doc}
		c, p, cerr := tape.children(reader, node, scratch, .All)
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
			if sub_ok := collect_block_leaves(doc, vn, out, scratch) or_return; !sub_ok {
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
) -> (ok: bool, err: edit.Error) {
	doc := scx.ov.base
	src := doc.src
	head_anchor: u64 = 0
	inline_anchor: u64 = u64(len(src))
	if !is_root {
		bt := doc.nodes[node]
		if bt.kind >= .Array && (bt.spelling & tape.CONTAINER_STYLE) == STYLE_IMPLICIT {
			for f in facts {
				if !f.deleted && (f.kind == .Comment_Inline || f.kind == .Comment_Foot) {
					return false, nil
				}
			}
		}
		head_anchor = bt.lo
		if node > 0 && doc.nodes[node - 1].role == .Key {
			head_anchor = doc.nodes[node - 1].lo
		}
		has_new_comment := false
		for f in facts {
			if !f.deleted && f.kind == .Comment {
				has_new_comment = true
				break
			}
		}
		if has_new_comment {
			has_base_comment := false
			if .Comment in doc.present {
				for bf in tape.facts_of(doc, node) {
					if bf.kind == .Comment {
						has_base_comment = true
						break
					}
				}
			}
			if !has_base_comment && edit.skip_hws(src, max(edit.line_start(src, head_anchor), scx.bom_len), head_anchor) != head_anchor {
				return false, nil
			}
		}
		if bt.kind <= .Plain {
			_, inline_anchor = hcl_value_span(src, bt)
		} else if end, cok := close_end(doc, node); cok && end >= bt.lo {
			inline_anchor = end
		} else {
			return false, nil
		}
	}
	edit.emit_line_comment_splices(doc, node, facts, head_anchor, inline_anchor, is_root, scx.eol, HCL_COMMENT_SPEC, scx.splices, scx.scratch) or_return
	return true, nil
}

@(private = "file")
hcl_node_facts_supported :: proc "contextless" (n: ^edit.Edit_Node, is_root: bool) -> bool {
	is_replaced := n.state == .Replaced
	for f in n.facts {
		if f.kind == .Comment {
			continue
		}
		if f.kind == .Comment_Foot && is_root {
			continue
		}
		if f.kind == .Comment_Inline && !is_root {
			continue
		}
		if is_replaced && f.kind == .Template_Syntax {
			continue
		}
		if is_replaced && f.kind == .Style && (f.deleted || hcl_style_ok(f.style)) {
			continue
		}
		return false
	}
	return true
}

// Recursively collects minimal byte splices over edited overlay nodes.
// Returns `can_splice = false` (with `err = nil`) when an edit requires full-document spelling.
@(private)
collect_splices :: proc(
	scx: ^Splice_Ctx,
	h: edit.Handle,
	is_root: bool,
	parent_body: tape.Node_Index,
	label_depth: int,
) -> (can_splice: bool, err: edit.Error) {
	ov := scx.ov
	n, ok := edit.get_node(ov, h)
	if !ok {
		return true, nil
	}
	doc := ov.base
	if len(n.facts) > 0 {
		if n.base == tape.NO_NODE || !hcl_node_facts_supported(n, is_root) {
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
		if bt.kind >= .Array && (bt.spelling & tape.CONTAINER_STYLE) != STYLE_LITERAL {
			return false, nil
		}
		lo, hi, sok := hcl_node_byte_span(doc, n.base)
		if !sok {
			return false, nil
		}
		vbuf := make([dynamic]u8, scx.scratch)
		tail_p := edit.skip_hws(doc.src, hi, u64(len(doc.src)))
		same_line_tail := tail_p < u64(len(doc.src)) && doc.src[tail_p] != '\n' && doc.src[tail_p] != '\r'
		if !same_line_tail {
			for f in n.facts {
				if !f.deleted && f.kind == .Comment_Inline {
					same_line_tail = true
					break
				}
			}
		}
		sp_ok := hcl_spell_value(scx, h, &vbuf, n.base, same_line_tail) or_return
		if !sp_ok {
			return false, nil
		}
		// Indent continuation lines of multi-line container replacements inside indented blocks.
		if n.val.kind != .Raw && edit.node_kind(ov, h) >= .Array {
			line_lo := max(edit.line_start(doc.src, lo), scx.bom_len)
			attr_indent := doc.src[line_lo:edit.skip_hws(doc.src, line_lo, lo)]
			if len(attr_indent) > 0 && kernel.index_byte(vbuf[:], '\n') >= 0 {
				indented := make([dynamic]u8, 0, len(vbuf) + 32, scx.scratch) or_return
				ind_ok := append_indented_lines(&indented, vbuf[:], attr_indent, scx.eol) or_return
				if !ind_ok {
					return false, nil
				}
				vbuf = indented
			}
		}
		is_raw := n.val.kind == .Raw
		edit.push_splice(scx.splices, lo, hi, vbuf[:], n.base, subtree_only = !is_raw, full_rewalk = is_raw) or_return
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
	if (bt.kind == .Object || bt.kind == .Array) && st == STYLE_LITERAL {
		return collect_literal_delta_splices(scx, h, n.base, parent_body, bt.kind == .Object)
	}
	if (bt.kind == .Object || bt.kind == .Array) && st == STYLE_IMPLICIT {
		return collect_implicit_delta_splices(scx, h, n.base, parent_body, label_depth, bt.kind == .Object)
	}
	return false, nil
}

@(private = "file")
hcl_spell_document :: proc(spec: Spec, ov: ^Overlay, out: ^[dynamic]u8, opts: edit.Options, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: edit.Error) {
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {
		target_format     = as(spec),
		flags             = {.Include_Root_Comments},
		key_spelling_mask = SPELLING_EXPR_KEY,
	}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)

	encoded, w_dropped, werr := write(&tmp_doc, spec, hcl_write_opts(opts), scratch)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in HCL", "HCL write failed")
	}
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return w_dropped, nil
}

@(private)
hcl_spell_value :: proc(
	scx: ^Splice_Ctx,
	h: edit.Handle,
	out: ^[dynamic]u8,
	base_node: tape.Node_Index,
	same_line_tail: bool,
) -> (can_splice: bool, err: edit.Error) {
	ov := scx.ov
	scratch := scx.scratch
	n, ok := edit.get_node(ov, h)
	if !ok {
		return false, edit.refuse(.Bad_Handle, "invalid handle in hcl_spell_value")
	}
	ref_base := n.base if n.base != tape.NO_NODE else base_node

	if n.state == .Replaced {
		if edit.append_replaced_primitive(n.val, out, ref_base, "non-finite number cannot be represented in HCL", allow_number_text = true, bad_num_msg = "invalid number text for HCL") or_return {
			return true, nil
		}
		#partial switch n.val.kind {
		case .Null:
			append(out, "null") or_return
			return true, nil
		case .String:
			if !utf8.valid_string(n.val.text) {
				return false, edit.refuse(.Unspellable_Value, "HCL string must be valid UTF-8")
			}
			if st, has_st := edit.explicit_style(n); has_st && st == .Plain {
				valid, ends_hd, perr := validate_hcl_expr(n.val.text, scratch)
				if _, is_alloc := perr.(runtime.Allocator_Error); is_alloc {
					return false, edit.convert_tape_error(perr)
				}
				if valid {
					if same_line_tail && ends_hd {
						return false, nil
					}
					append(out, n.val.text) or_return
					return true, nil
				}
			}
			template := false
			explicit := false
			for f in n.facts {
				if f.kind == .Template_Syntax {
					explicit = true
					template = !f.deleted && len(f.values) > 0 && f.values[0] == "true"
				}
			}
			if !explicit && ref_base != tape.NO_NODE && uint(ref_base) < uint(len(ov.base.nodes)) {
				template = tape.template_syntax(ov.base, ref_base)
			}
			if !template {
				config.append_double_quoted(out, n.val.text, false, escape_hcl_templates = true) or_return
			} else {
				config.emit_hcl_quoted_template(out, n.val.text, false) or_return
			}
			return true, nil
		case .Raw:
			valid, ends_hd, perr := validate_hcl_expr(n.val.text, scratch, allow_any_expr = true)
			if perr != nil {
				return false, edit.convert_tape_error(perr)
			}
			if !valid {
				return false, edit.refuse(.Unspellable_Value, "raw HCL fragment must be a single expression")
			}
			if same_line_tail && ends_hd {
				return false, nil
			}
			append(out, n.val.text) or_return
			return true, nil
		}
	}

	// Container or `.Base_Ref` / `.Bytes`: materialize wrapped as `{ v = <val> }` with `target_format = as(spec)`.
	tmp_doc := edit.materialize_subtree(ov, h, ref_base, {
		wrap_key          = WRAP_KEY,
		root_style        = .Flow,
		target_format     = as(scx.spec),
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

	encoded, w_dropped, werr := write(&tmp_doc, scx.spec, hcl_write_opts(scx.opts), scratch)
	if werr != nil {
		return false, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in HCL", "HCL write failed")
	}
	defer delete(encoded, scratch)
	scx.dropped += w_dropped

	val_bytes, vok := edit.strip_wrapped_kv(encoded)
	if !vok {
		return false, nil
	}
	append(out, ..val_bytes) or_return
	return true, nil
}
