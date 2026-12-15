package edit

import "base:runtime"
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
	head, tail: u8
	if doc.format != nil && doc.format.bounds != nil {
		head, tail = doc.format.bounds(doc.src, t)
	}
	return t.lo - u64(head), t.lo + u64(t.n) + u64(tail), true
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
		if len(seen) < total {
			return .Out_Of_Memory
		}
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

@(require_results)
alloc_exact_uninit :: proc($T: typeid, count: int, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if count <= 0 {
		return nil, nil
	}
	when size_of(T) > 0 {
		if count > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	raw := tape.alloc_exact(count * size_of(T), align_of(T), allocator) or_return
	return ([^]T)(raw_data(raw))[:count], nil
}

@(private)
@(require_results)
alloc_exact_slice :: proc(items: []$T, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if len(items) == 0 {
		return nil, nil
	}
	out = alloc_exact_uninit(T, len(items), allocator) or_return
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
	if !is_obj {
		return slice.contains(d.deleted_indices[:], idx), "", false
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
comment_delete_span :: proc "contextless" (src: []u8, lo, hi: u64, inline: bool) -> (u64, u64) {
	if inline {
		return trim_left_hws(src, lo), hi
	}
	if first_on_line(src, lo) {
		q := hi
		for q < u64(len(src)) && (src[q] == ' ' || src[q] == '\t' || src[q] == '\r') {
			q += 1
		}
		if q < u64(len(src)) && src[q] == '\n' {
			return line_start(src, lo), q + 1
		}
	}
	return lo, hi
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
		return {}, refuse(.Root_Shape, tc.root_msg, tape.ROOT)
	}

	if allocator.procedure == nil || allocator.procedure == mem.nil_allocator_proc {
		return {}, .Out_Of_Memory
	}
	block_size := tc.scratch_block_size if tc.scratch_block_size > 0 else 4096
	arena := runtime.Arena{backing_allocator = allocator, minimum_block_size = block_size}
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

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
	if len(flags) < len(items) {
		return nil, .Out_Of_Memory
	}
	for it, i in items {
		flags[i] = it.deleted
	}
	return flags, nil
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

@(private, rodata)
HEX_DIGITS := "0123456789abcdef"

@(private, rodata)
HEX_DIGITS_UPPER := "0123456789ABCDEF"

// Appends a quoted escaped string (JSON or TOML basic string) to `out`.
append_quoted_escaped :: proc(out: ^[dynamic]u8, s: string, quote: u8, escape_del := true) -> runtime.Allocator_Error {
	if len(s) > max(int) - len(out) - 2 {
		return .Out_Of_Memory
	}
	non_zero_reserve(out, len(out) + len(s) + 2) or_return
	append(out, quote) or_return
	bytes := transmute([]u8)s
	run := 0
	for c, i in bytes {
		esc: string
		switch c {
		case '\\': esc = `\\`
		case '\b': esc = `\b`
		case '\f': esc = `\f`
		case '\n': esc = `\n`
		case '\r': esc = `\r`
		case '\t': esc = `\t`
		case:
			if c != quote && c >= 0x20 && !(escape_del && c == 0x7F) {
				continue
			}
		}
		if i > run {
			append(out, ..bytes[run:i]) or_return
		}
		if len(esc) > 0 {
			append(out, esc) or_return
		} else if c == quote {
			append(out, '\\', quote) or_return
		} else {
			append(out, `\u00`) or_return
			append(out, HEX_DIGITS[c >> 4], HEX_DIGITS[c & 0xF]) or_return
		}
		run = i + 1
	}
	if run < len(bytes) {
		append(out, ..bytes[run:]) or_return
	}
	append(out, quote) or_return
	return nil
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
	for i := a; i < b; i += 1 {
		c := src[i]
		if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
			return false
		}
	}
	return true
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

// Validates comment text lines for inserted nodes (rejecting disallowed control bytes, multi-line inline
// comments, and invalid UTF-8).
@(require_results)
validate_comment_lines :: proc "contextless" (lines: []string, inline: bool) -> Error {
	if inline && len(lines) > 1 {
		return refuse(.Fact_No_Place, "inline comment cannot span multiple lines")
	}
	for fl in lines {
		for c in transmute([]u8)fl {
			if (c < 0x20 && c != '\t') || c == 0x7f {
				return refuse(.Fact_No_Place, "comment contains disallowed control byte")
			}
		}
		if valid, _ := kernel.utf8_valid(transmute([]u8)fl); !valid {
			return refuse(.Fact_No_Place, "comment must be valid UTF-8")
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
		for fl in f.values {
			if len(indent) > 0 {
				append(out, ..indent) or_return
			}
			append(out, prefix) or_return
			if f.padded && len(fl) > 0 {
				append(out, ' ') or_return
			}
			append(out, fl) or_return
			append(out, eol) or_return
		}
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
		if sp.lo == at && sp.hi == at && len(sp.moves) == 0 && len(sp.text) > 0 {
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
