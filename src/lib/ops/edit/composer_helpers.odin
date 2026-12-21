package edit

import "base:runtime"
import "core:container/handle_map"
import "core:mem"
import "core:slice"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Shared format-agnostic composer primitives: commit guards, text-composer runner,
// line/whitespace utilities, temporary text decoding, order validation, and exact allocation.

// Common commit entry guard shared across composers.
@(require_results)
commit_guard :: proc(
	ov: ^Overlay,
	spec_target: ^tape.Format,
	opts: Options,
	extra_clean: bool,
	validate: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error,
	validate_data: rawptr,
	allocator: runtime.Allocator,
) -> (done: bool, target: ^tape.Format, res: Commit_Result, err: Error) {
	if ov == nil || ov.base == nil {
		return false, nil, {}, refuse(.No_Document, "overlay has no document")
	}
	if ov.base.partial != nil {
		return false, nil, {}, refuse(.Partial_Document, "cannot commit a partial document")
	}
	doc := ov.base
	target = opts.target if opts.target != nil else (spec_target if spec_target != nil else doc.format)
	if !ov.dirty && extra_clean {
		if target != doc.format && validate != nil {
			if verr := validate(validate_data, doc.src, allocator); verr != nil {
				return false, target, {}, convert_tape_error(verr)
			}
		}
		cloned := alloc_exact_slice(doc.src, allocator) or_return
		return true, target, Commit_Result{bytes = cloned, allocator = allocator}, nil
	}
	return false, target, {}, nil
}

@(require_results)
convert_tape_error :: proc "contextless" (err: tape.Error) -> Error {
	switch e in err {
	case tape.Fault:
		return e
	case tape.Exceeded:
		return e
	case tape.Bad_Option:
		return e
	case runtime.Allocator_Error:
		return e
	case tape.Piece_Gap:
		return refuse(.Invalid_Result, "unexpected piece gap")
	}
	return nil
}

// Common line/whitespace/text utilities shared across composers.

line_start :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := min(p, u64(len(src)))
	n := u64(len(src))
	for i > 0 && src[i - 1] != '\n' {
		if src[i - 1] == '\r' && (i >= n || src[i] != '\n') {
			break
		}
		i -= 1
	}
	return i
}

next_line :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := min(p, u64(len(src)))
	n := u64(len(src))
	for i < n && src[i] != '\n' && src[i] != '\r' {
		i += 1
	}
	if i < n {
		if src[i] == '\r' && i + 1 < n && src[i + 1] == '\n' {
			return i + 2
		}
		return i + 1
	}
	return n
}

skip_hws :: proc "contextless" (src: []u8, p, hi: u64) -> u64 {
	end := min(hi, u64(len(src)))
	q := min(p, end)
	for q < end && (src[q] == ' ' || src[q] == '\t') {
		q += 1
	}
	return q
}

trim_left_hws :: proc "contextless" (src: []u8, p: u64) -> u64 {
	q := min(p, u64(len(src)))
	for q > 0 && (src[q - 1] == ' ' || src[q - 1] == '\t') {
		q -= 1
	}
	return q
}

first_on_line :: proc "contextless" (src: []u8, p: u64) -> bool {
	return skip_hws(src, line_start(src, p), p) == p
}

line_indent :: proc "contextless" (src: []u8, pos: u64) -> string {
	ls := line_start(src, pos)
	return string(src[ls:skip_hws(src, ls, u64(len(src)))])
}

// Returns the raw source byte span `[lo, hi)` of `tok`, including delimiter bytes reported by `bounds_fn`.
token_raw_span :: #force_inline proc "contextless" (src: []u8, tok: tape.Token, bounds_fn: proc "contextless" ([]u8, tape.Token) -> (u8, u8)) -> (lo, hi: u64) {
	head, tail := bounds_fn(src, tok)
	return tok.lo - u64(head), tok.lo + u64(tok.n) + u64(tail)
}

// If `src[floor:lo]` ends with a line-terminated blank line, returns its start offset and `true`.
// When `strict_floor` is true, requires the blank line to begin strictly after `floor`.
preceded_by_blank_line :: proc "contextless" (src: []u8, lo: u64, floor: u64 = 0, strict_floor := false) -> (line_lo: u64, ok: bool) #no_bounds_check {
	p := min(lo, u64(len(src)))
	if p <= floor || (src[p - 1] != '\n' && src[p - 1] != '\r') {
		return lo, false
	}
	ls := line_start(src, p - 1)
	if (ls <= floor) if strict_floor else (ls < floor) {
		return lo, false
	}
	if !range_only_ws(src, ls, p) {
		return lo, false
	}
	return ls, true
}

// Trims trailing blank lines inside `[lo, hi)`.
trim_trailing_blank_lines :: proc "contextless" (src: []u8, lo, hi: u64) -> u64 #no_bounds_check {
	p := min(hi, u64(len(src)))
	for p > lo {
		ls := line_start(src, p - 1)
		if ls < lo || !range_only_ws(src, ls, p) {
			break
		}
		p = ls
	}
	return p
}

detect_eol :: proc "contextless" (src: []u8) -> string {
	if i := kernel.index_byte(src[:min(len(src), 65536)], '\n'); i > 0 && src[i - 1] == '\r' {
		return "\r\n"
	}
	return "\n"
}

@(private = "file", rodata)
INDENT_SPACES := "        "

default_indent_unit :: proc "contextless" (opts: Options) -> string {
	if opts.tab {
		return "\t"
	}
	if opts.indent >= 1 && opts.indent <= 8 {
		return INDENT_SPACES[:opts.indent]
	}
	return INDENT_SPACES[:2]
}

// Temporary decoded text of a base tape node or token.
// Borrows directly from `doc.src` when `buf == nil`; otherwise owns `buf` on the caller's allocator.
Tmp_Text :: struct {
	text: string,
	buf:  []u8,
}

@(require_results)
decode_token_text_tmp :: proc(doc: ^tape.Document, t: tape.Token, allocator: runtime.Allocator) -> (res: Tmp_Text, err: runtime.Allocator_Error) {
	s, owned, st := tape.decode_text(doc, t, nil, allocator)
	if st == .Out_Of_Memory {
		return {}, .Out_Of_Memory
	}
	if st != .Ok {
		return {}, nil
	}
	return {text = s, buf = owned}, nil
}

@(require_results)
decode_node_text_tmp :: proc(doc: ^tape.Document, at: tape.Node_Index, allocator: runtime.Allocator) -> (Tmp_Text, runtime.Allocator_Error) {
	if doc == nil || at == tape.NO_NODE || u64(at) >= u64(len(doc.nodes)) {
		return {}, nil
	}
	return decode_token_text_tmp(doc, doc.nodes[at], allocator)
}

free_tmp_text :: proc(k: Tmp_Text, allocator: runtime.Allocator) {
	if k.buf != nil {
		delete(k.buf, allocator)
	}
}

// Returns the authored byte range `[lo, hi)` of a base node in `doc.src`.
@(require_results)
node_byte_span :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (lo, hi: u64, ok: bool) {
	if doc == nil || at == tape.NO_NODE || u64(at) >= u64(len(doc.nodes)) {
		return 0, 0, false
	}
	t := doc.nodes[at]
	if t.kind >= .Array {
		if doc.format == nil || doc.format.close_end == nil {
			return 0, 0, false
		}
		end, cok := doc.format.close_end(doc, at)
		return t.lo, end, cok
	}
	if at != tape.ROOT {
		return tape.node_raw_span(doc, at)
	}
	if .Held in doc.flags {
		return 0, 0, false
	}
	head, tail: u8
	if doc.format != nil && doc.format.bounds != nil {
		head, tail = doc.format.bounds(doc.src, t)
	}
	if t.lo < u64(head) {
		return 0, 0, false
	}
	return t.lo - u64(head), min(t.lo + u64(t.n) + u64(tail), u64(len(doc.src))), true
}

// Validates a reorder permutation `order` over `len(deleted)` original items plus `insert_count` inserts.
@(require_results)
validate_order :: proc(order: []u32, deleted: []bool, insert_count: int, allocator: runtime.Allocator) -> Error {
	n := len(deleted)
	if insert_count < 0 || n > max(int) - insert_count {
		return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member")
	}
	total := n + insert_count
	seen: []bool
	if total > 0 {
		seen = make([]bool, total, allocator) or_return
	}
	defer delete(seen, allocator)
	for raw in order {
		if u64(raw) >= u64(total) {
			return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member")
		}
		k := int(raw)
		if seen[k] || (k < n && deleted[k]) {
			return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member")
		}
		seen[k] = true
	}
	expected := insert_count
	for d in deleted {
		if !d {
			expected += 1
		}
	}
	if len(order) != expected {
		return refuse(.Bad_Order, "reorder does not name every surviving member and insert exactly once")
	}
	return nil
}

@(private)
@(require_results)
alloc_exact_slice :: proc(items: []$T, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if len(items) == 0 {
		return nil, nil
	}
	out = tape.alloc_slice(T, len(items), allocator, zero = false) or_return
	copy(out, items)
	return out, nil
}

@(require_results)
find_edited_child :: proc "contextless" (ov: ^Overlay, base_node: tape.Node_Index) -> (Handle, ^Edit_Node, bool) {
	if ch, has := ov.by_base[base_node]; has {
		if cn, ok := get_node(ov, ch); ok && cn.has_edits {
			return ch, cn, true
		}
	}
	return NO_HANDLE, nil, false
}

@(require_results)
base_item_comment_bounds :: proc "contextless" (doc: ^tape.Document, vn: tape.Node_Index, lo, hi: u64) -> (head_lo, inline_hi: u64) {
	head_lo, inline_hi = lo, hi
	for f in tape.facts_of(doc, vn) {
		if f.kind == .Comment && f.lo < head_lo {
			head_lo = f.lo
		} else if f.kind == .Comment_Inline && f.lo + u64(f.n) > inline_hi {
			inline_hi = f.lo + u64(f.n)
		}
	}
	return head_lo, inline_hi
}

@(require_results)
base_delta_status :: proc "contextless" (d: ^Container_Delta, key: string, idx: u32, is_obj: bool) -> (deleted: bool, renamed_to: string, renamed: bool) {
	if d == nil {
		return false, "", false
	}
	if slice.contains(d.deleted_indices[:], idx) {
		return true, "", false
	}
	if !is_obj {
		return false, "", false
	}
	if slice.contains(d.deleted_keys[:], key) {
		return true, "", false
	}
	for r in d.renamed_members {
		if r.old_key == key {
			return false, r.new_key, true
		}
	}
	return false, "", false
}

@(require_results)
comment_delete_span :: proc "contextless" (src: []u8, lo, hi: u64, inline: bool, min_lo: u64 = 0, max_hi: u64 = 0) -> (u64, u64) {
	if inline {
		return trim_left_hws(src, lo), hi
	}
	line_lo := max(line_start(src, lo), min_lo)
	if skip_hws(src, line_lo, lo) == lo {
		q := hi
		n := max_hi if max_hi > 0 && max_hi < u64(len(src)) else u64(len(src))
		for q < n && (src[q] == ' ' || src[q] == '\t') {
			q += 1
		}
		if q < n && (src[q] == '\n' || src[q] == '\r') {
			if src[q] == '\r' && q + 1 < n && src[q + 1] == '\n' {
				return line_lo, q + 2
			}
			return line_lo, q + 1
		}
	}
	return lo, hi
}

// Emits delete splices for all comment facts in `facts` (skipping `skip_span` when non-empty).
// `inline_mode`: `0` = false, `1` = true, `-1` = `!first_on_line(src, f.lo)`.
strip_comments :: proc(splices: ^[dynamic]Splice, src: []u8, facts: []tape.Fact, inline_mode: int, base_node: tape.Node_Index, skip_span := Byte_Range{}) -> (stripped: bool, err: Error) {
	for f in facts {
		if f.kind not_in tape.COMMENTS {
			continue
		}
		if skip_span.hi > skip_span.lo && f.lo >= skip_span.lo && f.lo < skip_span.hi {
			continue
		}
		inline := inline_mode > 0 || (inline_mode < 0 && !first_on_line(src, f.lo))
		lo, hi := comment_delete_span(src, f.lo, f.lo + u64(f.n), inline)
		push_splice(splices, lo, hi, base_node = f.node if base_node == tape.NO_NODE else base_node, full_rewalk = true) or_return
		stripped = true
	}
	return stripped, nil
}

// Appends `text` to `out`, replacing `\n` with `eol` and inserting `indent` after each line break
// (and after a trailing `\n` when `indent_trailing` is true).
append_reflow_lines :: proc(out: ^[dynamic]u8, text: []u8, eol: string, indent: []u8, indent_trailing := true) -> runtime.Allocator_Error {
	if len(indent) == 0 && eol == "\n" {
		append(out, ..text) or_return
		return nil
	}
	start := 0
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\n' {
			append(out, ..text[start:i]) or_return
			append(out, eol) or_return
			if len(indent) > 0 && (indent_trailing || i + 1 < len(text)) {
				append(out, ..indent) or_return
			}
			start = i + 1
		}
	}
	append(out, ..text[start:]) or_return
	return nil
}

// Callbacks and configuration for `run_text_commit`.
Text_Composer :: struct {
	target:             ^tape.Format,
	extra_clean:        bool,
	req_root:           tape.Kind, // `.End` to accept any root kind
	root_msg:           string,
	scratch_block_size: uint, // defaults to 4096 when 0
	validate:           proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error,
	validate_data:      rawptr,
	fast_emit:          proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, splices: ^[dynamic]Splice, scratch: runtime.Allocator) -> (ok: bool, err: Error),
	struct_emit:        proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Error,
	on_splice_error:    proc(user: rawptr, serr: Error, allocator: runtime.Allocator) -> (Commit_Result, Error),
	frag_check:         proc(user: rawptr, out: []u8, recs: []Splice_Record, scratch: runtime.Allocator) -> (need_full: bool, err: Error),
	collect_unshared:   proc(user: rawptr) -> []Unshare_Event,
	user:               rawptr,
}

Saved_Node_Facts :: struct {
	h:         Handle,
	old_facts: [dynamic]Fact_Override,
}

@(private = "file")
hide_preserved_comments :: proc(ov: ^Overlay, saved: ^[dynamic]Saved_Node_Facts, scratch: runtime.Allocator) -> runtime.Allocator_Error {
	if !ov.has_preserved_facts {
		return nil
	}
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if !n.has_edits || len(n.facts) == 0 || !is_live_base_node(n) {
			continue
		}
		keep_n := 0
		for f in n.facts {
			if !(f.preserved && (f.kind == .Comment || f.kind == .Comment_Inline)) {
				keep_n += 1
			}
		}
		if keep_n == len(n.facts) {
			continue
		}
		kept: [dynamic]Fact_Override
		if keep_n > 0 {
			kept = make([dynamic]Fact_Override, 0, keep_n, scratch) or_return
			for f in n.facts {
				if !(f.preserved && (f.kind == .Comment || f.kind == .Comment_Inline)) {
					append(&kept, f) or_return
				}
			}
		}
		append(saved, Saved_Node_Facts{h = n.handle, old_facts = n.facts}) or_return
		n.facts = kept
	}
	return nil
}

restore_node_facts :: proc(ov: ^Overlay, saved: []Saved_Node_Facts) {
	for sf in saved {
		if n, ok := get_node(ov, sf.h); ok {
			n.facts = sf.old_facts
		}
	}
}

// Shared text-composer commit runner: guards clean overlays, runs fast/structural emitters on a
// scratch arena, applies splices, and validates modified fragments or the full output.
@(require_results)
run_text_commit :: proc(ov: ^Overlay, tc: ^Text_Composer, opts: Options, allocator: runtime.Allocator) -> (res: Commit_Result, err: Error) {
	fast, target, fast_res, gerr := commit_guard(ov, tc.target, opts, tc.extra_clean, tc.validate, tc.validate_data, allocator)
	if gerr != nil {
		return {}, gerr
	}
	if fast {
		return fast_res, nil
	}
	doc := ov.base
	if tc.req_root != .End && ov.root != NO_HANDLE && node_kind(ov, ov.root) != tc.req_root {
		return {}, refuse(.Root_Shape, tc.root_msg)
	}

	if allocator.procedure == nil || allocator.procedure == mem.nil_allocator_proc {
		return {}, .Out_Of_Memory
	}
	block_size := tc.scratch_block_size if tc.scratch_block_size > 0 else 4096
	arena := runtime.Arena{backing_allocator = allocator, minimum_block_size = block_size}
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	saved_preserved: [dynamic]Saved_Node_Facts
	saved_preserved.allocator = scratch
	defer restore_node_facts(ov, saved_preserved[:])
	hide_preserved_comments(ov, &saved_preserved, scratch) or_return

	splices := make([dynamic]Splice, 0, max(8, overlay_node_count(ov)), scratch) or_return
	dropped: tape.Facts
	used_fast := false
	if tc.fast_emit != nil && !ov.has_structural {
		used_fast = tc.fast_emit(tc.user, ov, doc, &splices, scratch) or_return
	}
	if !used_fast {
		if ov.unlinked_parents {
			ensure_linked(ov) or_return
		}
		if tc.struct_emit != nil {
			tc.struct_emit(tc.user, ov, doc, detect_eol(doc.src), &splices, &dropped, scratch) or_return
		}
	}

	out, recs, rew, serr := apply_splices(doc.src, splices[:], allocator)
	if serr != nil {
		delete(out, allocator)
		delete(recs, allocator)
		delete(rew, allocator)
		if tc.on_splice_error != nil {
			return tc.on_splice_error(tc.user, serr, allocator)
		}
		return {}, serr
	}
	defer if err != nil {
		delete(out, allocator)
		delete(recs, allocator)
		delete(rew, allocator)
	}
	if tc.validate != nil {
		need_full := target != doc.format || len(recs) == 0 || tc.frag_check == nil
		if !need_full {
			for rec in recs {
				if !rec.subtree_only || rec.full_rewalk {
					need_full = true
					break
				}
			}
		}
		if !need_full {
			need_full = tc.frag_check(tc.user, out, recs, scratch) or_return
		}
		if need_full {
			if verr := tc.validate(tc.validate_data, out, scratch); verr != nil {
				return {}, convert_tape_error(verr)
			}
		}
	}
	unshared: []Unshare_Event
	if tc.collect_unshared != nil {
		unshared = clone_unshare_events(tc.collect_unshared(tc.user), allocator) or_return
	}
	return Commit_Result{bytes = out, dropped = dropped, rewritten = rew, splices = recs, unshared = unshared, allocator = allocator}, nil
}

@(require_results)
make_deleted_flags :: proc(items: []$T, allocator: runtime.Allocator) -> (flags: []bool, err: runtime.Allocator_Error) {
	if len(items) == 0 {
		return nil, nil
	}
	flags = make([]bool, len(items), allocator) or_return
	for it, i in items {
		flags[i] = it.deleted
	}
	return flags, nil
}

// Validates a container reorder permutation against `items` (reading each item's `.deleted` flag).
@(require_results)
validate_delta_order :: proc(order: []u32, items: []$T, insert_count: int, allocator: runtime.Allocator) -> Error {
	deleted_flags := make_deleted_flags(items, allocator) or_return
	defer delete(deleted_flags, allocator)
	return validate_order(order, deleted_flags, insert_count, allocator)
}

@(require_results)
collect_base_facts :: proc(doc: ^tape.Document, node: tape.Node_Index, kind: tape.Fact_Kind, allocator: runtime.Allocator) -> (existing: [dynamic]tape.Fact, err: runtime.Allocator_Error) {
	existing = make([dynamic]tape.Fact, 0, 4, allocator) or_return
	defer if err != nil {
		delete(existing)
	}
	for bf in tape.facts_of(doc, node) {
		if bf.kind == kind {
			append(&existing, bf) or_return
		}
	}
	return existing, nil
}

// Reorder/insert slot reference used by flat/sectioned surgical `edit.Move` composers.
Move_Slot :: struct {
	is_ins:   bool,
	base_idx: int,
	ins_idx:  int,
}

range_only_ws :: proc "contextless" (src: []u8, lo, hi: u64) -> bool #no_bounds_check {
	a := min(lo, u64(len(src)))
	b := min(hi, u64(len(src)))
	if a >= b {
		return true
	}
	p := raw_data(src)
	return kernel.skip_ws(p[a:], p[b:]) == p[b:]
}

// Walks backwards through leading `.Comment` facts attached to `target`, stopping at any blank line,
// non-indent prefix content on the comment's line, or `min_bound`.
leading_comment_line_lo :: proc "contextless" (
	doc: ^tape.Document,
	target: tape.Node_Index,
	item_line_lo, min_bound: u64,
) -> u64 #no_bounds_check {
	if .Comment not_in doc.present {
		return item_line_lo
	}
	del_lo := item_line_lo
	#reverse for f in tape.facts_of(doc, target) {
		if f.kind != .Comment {
			continue
		}
		f_end := f.lo + u64(f.n)
		if f_end > del_lo {
			continue
		}
		breaks := 0
		non_ws := false
		for p := f_end; p < del_lo; p += 1 {
			b := doc.src[p]
			if b == '\n' || (b == '\r' && (p + 1 >= del_lo || doc.src[p + 1] != '\n')) {
				breaks += 1
				if breaks > 1 {
					break
				}
			} else if b != ' ' && b != '\t' && b != '\r' {
				non_ws = true
				break
			}
		}
		if breaks > 1 || non_ws {
			break
		}
		cl := line_start(doc.src, f.lo)
		if cl < min_bound || skip_hws(doc.src, cl, f.lo) != f.lo {
			break
		}
		del_lo = cl
	}
	return del_lo
}

// Validates comment text lines (rejecting disallowed control bytes, multi-line inline comments, and invalid UTF-8).
@(require_results)
validate_comment_lines :: proc "contextless" (lines: []string, inline: bool, node := tape.NO_NODE, at := tape.NO_BYTE) -> Error {
	if inline && len(lines) > 1 {
		return refuse(.Fact_No_Place, "inline comment cannot span multiple lines", at)
	}
	for fl in lines {
		for c in transmute([]u8)fl {
			if (c < 0x20 && c != '\t') || c == 0x7f {
				return refuse(.Fact_No_Place, "comment contains disallowed control byte", at)
			}
		}
		if valid, _ := kernel.utf8_valid(transmute([]u8)fl); !valid {
			return refuse(.Fact_No_Place, "comment must be valid UTF-8", at)
		}
	}
	return nil
}

// Walks backward from `item_ls` through contiguous `#`-comment lines staying `>= bound`.
comment_head :: proc "contextless" (src: []u8, item_ls, bound: u64) -> (head_lo, head_hash: u64) #no_bounds_check {
	head_lo, head_hash = item_ls, item_ls
	for head_lo > bound {
		prev_ls := line_start(src, head_lo - 1)
		if prev_ls < bound {
			break
		}
		if pq := skip_hws(src, prev_ls, head_lo); pq < head_lo && src[pq] == '#' {
			head_lo, head_hash = prev_ls, pq
		} else {
			break
		}
	}
	return head_lo, head_hash
}

// Appends `lines` as prefixed comment lines using `indent`, `prefix`, optional `padded` space, and `eol`.
append_comment_lines :: proc(
	out: ^[dynamic]u8,
	lines: []string,
	padded: bool,
	prefix: string,
	indent: []u8,
	eol: string,
	ended := true,
	indent_first := true,
	pad_trim_space := false,
) -> runtime.Allocator_Error {
	for fl, k in lines {
		if k > 0 && !ended {
			append(out, eol) or_return
		}
		if (indent_first || k > 0) && len(indent) > 0 {
			append(out, ..indent) or_return
		}
		append(out, prefix) or_return
		if padded && len(fl) > 0 && (!pad_trim_space || fl[0] != ' ') {
			append(out, ' ') or_return
		}
		append(out, fl) or_return
		if ended {
			append(out, eol) or_return
		}
	}
	return nil
}

// Appends all active `.Comment` lines from `facts` using `indent`, `prefix`, optional padding, and `eol`.
append_line_comments :: proc(
	out: ^[dynamic]u8,
	facts: []Fact_Override,
	prefix: string,
	indent: []u8,
	eol: string,
) -> runtime.Allocator_Error {
	for f in facts {
		if f.deleted || f.kind != .Comment {
			continue
		}
		append_comment_lines(out, f.values, f.padded, prefix, indent, eol) or_return
	}
	return nil
}

// Reports whether an insertion at `pos` needs a leading line break because `src[:pos]` ends mid-line
// and no preceding deletion splice already removed the entire unterminated line ending at `pos`.
need_leading_eol :: proc "contextless" (src: []u8, splices: []Splice, pos, bom_len: u64) -> bool #no_bounds_check {
	if pos <= bom_len || pos > u64(len(src)) || src[pos - 1] == '\n' || src[pos - 1] == '\r' {
		return false
	}
	for sp in splices {
		if sp.hi == pos && len(sp.text) == 0 && len(sp.moves) == 0 && sp.lo < sp.hi {
			if sp.lo <= bom_len || src[sp.lo - 1] == '\n' || src[sp.lo - 1] == '\r' {
				return false
			}
		}
	}
	return true
}

// Extracts zero-length non-move splices at exact offset `at` into `out` (in pushed order) and removes them
// from `splices` so an enclosing `edit.Move` block ending at `at` retains trailing edits on the EOF item.
extract_point_splices_suffix :: proc(
	splices: ^[dynamic]Splice,
	at: u64,
	out: ^[dynamic]u8,
) -> (has_suffix: bool, err: runtime.Allocator_Error) {
	dst := 0
	for sp in splices^ {
		if sp.lo == at && sp.hi == at && len(sp.moves) == 0 && len(sp.text) > 0 && .End_Insert not_in sp.flags {
			append(out, ..sp.text) or_return
			has_suffix = true
		} else {
			splices[dst] = sp
			dst += 1
		}
	}
	resize(splices, dst)
	return has_suffix, nil
}

// Emits one `edit.Move` splice reordering line-owned `items` and inserted `ins_texts` according to `slots`.
// When `last_survived` is true, any point splices at the end of the last item (e.g. EOF inline edits)
// are extracted and carried alongside the last item in its new position. Buffers live in `scratch`.
Base_Member :: struct {
	kn, vn: tape.Node_Index,
	is_obj: bool,
}

// Collects direct object members of `container`.
// Note: `has_dups` is meaningful only when `dups != .Group` (`tape.children(..., .Group)` always sets `c.once = true`).
@(require_results)
collect_base_members :: proc(
	doc: ^tape.Document,
	container: tape.Node_Index,
	scratch: runtime.Allocator,
	dups := tape.Duplicates.Default,
	bail_on_dups := false,
) -> (list: [dynamic]Base_Member, has_dups: bool, err: Error) {
	list.allocator = scratch
	r := tape.Reader{doc = doc}
	c, p, cerr := tape.children(r, container, scratch, dups)
	if cerr != nil {
		return nil, false, cerr
	}
	if p != .Found {
		return list, false, nil
	}
	defer tape.destroy_children(&c)
	has_dups = !c.once
	if bail_on_dups && has_dups {
		return list, true, nil
	}
	for {
		kn, vn, np := tape.next_child(r, &c, dups)
		if np != .Found {
			break
		}
		append(&list, Base_Member{kn = kn, vn = vn, is_obj = doc.nodes[vn].kind == .Object}) or_return
	}
	return list, has_dups, nil
}

@(require_results)
emit_line_reorder_moves :: proc(
	src: []u8,
	items: []Byte_Range,
	slots: []Move_Slot,
	ins_texts: [][]u8,
	eol: string,
	base_node: tape.Node_Index,
	last_survived: bool,
	splices: ^[dynamic]Splice,
	scratch: runtime.Allocator,
	base_to_item: []int = nil,
	leading_text: []u8 = nil,
) -> Error {
	if len(items) == 0 {
		return nil
	}
	move_hi := items[len(items) - 1].hi
	eof_buf := make([dynamic]u8, scratch)
	has_eof := false
	if last_survived {
		has_eof = extract_point_splices_suffix(splices, move_hi, &eof_buf) or_return
	}

	moves := make([dynamic]Move, 0, len(slots) * 2 + 3, scratch) or_return
	if len(leading_text) > 0 {
		append(&moves, Move{text = leading_text, written = true}) or_return
	}
	prev_no_nl := false
	for sr in slots {
		if prev_no_nl {
			append(&moves, Move{text = transmute([]u8)eol, written = true}) or_return
			prev_no_nl = false
		}
		if sr.is_ins {
			append(&moves, Move{text = ins_texts[sr.ins_idx], written = true}) or_return
		} else {
			idx := base_to_item[sr.base_idx] if base_to_item != nil else sr.base_idx
			it := items[idx]
			append(&moves, Move{lo = it.lo, hi = it.hi}) or_return
			if idx == len(items) - 1 && has_eof {
				append(&moves, Move{text = eof_buf[:], written = true}) or_return
				last_b := eof_buf[len(eof_buf) - 1]
				prev_no_nl = last_b != '\n' && last_b != '\r'
			} else {
				prev_no_nl = it.hi > it.lo && src[it.hi - 1] != '\n' && src[it.hi - 1] != '\r'
			}
		}
	}
	push_splice(splices, items[0].lo, move_hi, base_node = base_node, full_rewalk = true, moves = moves[:]) or_return
	return nil
}
