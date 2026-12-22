package engine

import "base:runtime"
import "core:bytes"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Freestanding line-based 3-way merge (`merge_lines_diff3`) and pinpoint conflict marker splicer
// (`splice_pinpoint_conflicts`). Zero `core:os` and zero `core:diff` dependency (Wasm-clean).

@(private = "file")
Raw_Line :: struct {
	text: string, // slice including line ending (`\n` / `\r\n`) if present
	body: string, // slice without line ending for comparison
}

@(private = "file")
split_merge_lines :: proc(data: []u8, alloc: runtime.Allocator) -> (lines: [dynamic]Raw_Line, err: runtime.Allocator_Error) {
	lines, err = make([dynamic]Raw_Line, 0, 16, alloc)
	if err != nil { return nil, err }
	defer if err != nil { delete(lines) }
	pos := 0
	for pos < len(data) {
		nl := bytes.index_byte(data[pos:], '\n')
		if nl >= 0 {
			end := pos + nl + 1
			body_end := pos + nl
			if body_end > pos && data[body_end - 1] == '\r' {
				body_end -= 1
			}
			append(&lines, Raw_Line{text = string(data[pos:end]), body = string(data[pos:body_end])}) or_return
			pos = end
		} else {
			append(&lines, Raw_Line{text = string(data[pos:]), body = string(data[pos:])}) or_return
			break
		}
	}
	return lines, nil
}

// Aligns `base_lines` to `side_lines` returning `match_side[i]` (index in `side` or -1) and
// `match_base[j]` (index in `base` or -1). Uses common prefix/suffix trim + overflow-safe bounded DP LCS
// (with O(M log M) Patience LIS over unique lines on huge divergent blocks).
@(private = "file")
align_lines_lcs :: proc(base_lines, side_lines: []Raw_Line, alloc: runtime.Allocator) -> (match_side, match_base: []int, err: runtime.Allocator_Error) {
	nb, ns := len(base_lines), len(side_lines)
	match_side = make([]int, nb, alloc) or_return
	match_base, err = make([]int, ns, alloc)
	if err != nil {
		delete(match_side, alloc)
		return nil, nil, err
	}
	defer if err != nil {
		delete(match_side, alloc)
		delete(match_base, alloc)
		match_side, match_base = nil, nil
	}
	for i in 0 ..< nb { match_side[i] = -1 }
	for j in 0 ..< ns { match_base[j] = -1 }

	pre := 0
	for pre < nb && pre < ns && base_lines[pre].body == side_lines[pre].body {
		match_side[pre] = pre
		match_base[pre] = pre
		pre += 1
	}
	suf := 0
	for pre + suf < nb && pre + suf < ns && base_lines[nb - 1 - suf].body == side_lines[ns - 1 - suf].body {
		bi := nb - 1 - suf
		si := ns - 1 - suf
		match_side[bi] = si
		match_base[si] = bi
		suf += 1
	}
	mb := nb - pre - suf
	ms := ns - pre - suf
	if mb <= 0 || ms <= 0 {
		return match_side, match_base, nil
	}
	// Cap full DP matrix to 4M cells (~16 MiB) using division to avoid 32-bit int overflow on Wasm.
	MAX_DP_CELLS :: u64(4 * 1024 * 1024)
	if u64(mb) <= MAX_DP_CELLS / u64(ms) {
		w := ms + 1
		dp := make([]u32, (mb + 1) * w, alloc) or_return
		defer delete(dp, alloc)
		for i := mb - 1; i >= 0; i -= 1 {
			b_body := base_lines[pre + i].body
			row := i * w
			next_row := (i + 1) * w
			for j := ms - 1; j >= 0; j -= 1 {
				if b_body == side_lines[pre + j].body {
					dp[row + j] = dp[next_row + j + 1] + 1
				} else {
					a := dp[next_row + j]
					b := dp[row + j + 1]
					dp[row + j] = a if a >= b else b
				}
			}
		}
		i, j := 0, 0
		for i < mb && j < ms {
			if base_lines[pre + i].body == side_lines[pre + j].body {
				match_side[pre + i] = pre + j
				match_base[pre + j] = pre + i
				i += 1
				j += 1
			} else if dp[(i + 1) * w + j] >= dp[i * w + j + 1] {
				i += 1
			} else {
				j += 1
			}
		}
		return match_side, match_base, nil
	}

	// Large-file fallback: O(M log M) Patience LIS over lines unique to both sides.
	counts_b := make(map[string]int, mb, alloc) or_return
	defer delete(counts_b)
	idx_b := make(map[string]int, mb, alloc) or_return
	defer delete(idx_b)
	for i in 0 ..< mb {
		s := base_lines[pre + i].body
		counts_b[s] = (counts_b[s] or_else 0) + 1
		idx_b[s] = pre + i
	}
	counts_s := make(map[string]int, ms, alloc) or_return
	defer delete(counts_s)
	for j in 0 ..< ms {
		s := side_lines[pre + j].body
		counts_s[s] = (counts_s[s] or_else 0) + 1
	}

	Pair_Idx :: struct { bi, si: int }
	cands := make([dynamic]Pair_Idx, 0, min(mb, ms), alloc) or_return
	defer delete(cands)
	for j in 0 ..< ms {
		s := side_lines[pre + j].body
		if (counts_b[s] or_else 0) == 1 && (counts_s[s] or_else 0) == 1 {
			append(&cands, Pair_Idx{bi = idx_b[s], si = pre + j}) or_return
		}
	}
	if len(cands) == 0 {
		return match_side, match_base, nil
	}
	tails := make([dynamic]int, 0, len(cands), alloc) or_return
	defer delete(tails)
	prev := make([]int, len(cands), alloc) or_return
	defer delete(prev, alloc)
	for k in 0 ..< len(cands) {
		prev[k] = -1
		key := cands[k].bi
		lo, hi := 0, len(tails)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if cands[tails[mid]].bi < key {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo > 0 {
			prev[k] = tails[lo - 1]
		}
		if lo == len(tails) {
			append(&tails, k) or_return
		} else {
			tails[lo] = k
		}
	}
	for k := tails[len(tails) - 1]; k >= 0; k = prev[k] {
		p := cands[k]
		match_side[p.bi] = p.si
		match_base[p.si] = p.bi
	}
	return match_side, match_base, nil
}

@(private = "file")
lines_range_equal :: proc "contextless" (a: []Raw_Line, a0, a1: int, b: []Raw_Line, b0, b1: int) -> bool {
	if a1 - a0 != b1 - b0 {
		return false
	}
	for k in 0 ..< (a1 - a0) {
		if a[a0 + k].body != b[b0 + k].body {
			return false
		}
	}
	return true
}

@(private)
write_marker_line :: proc(sb: ^[dynamic]u8, ch: u8, size: int, label: string, eol: string) -> runtime.Allocator_Error {
	n := size if size > 0 else 7
	for _ in 0 ..< n {
		append(sb, ch) or_return
	}
	if len(label) > 0 {
		append(sb, ' ') or_return
		append(sb, label) or_return
	}
	append(sb, eol) or_return
	return nil
}

@(private = "file")
write_lines_slice :: proc(sb: ^[dynamic]u8, lines: []Raw_Line, lo, hi: int, eol: string, force_eol: bool) -> runtime.Allocator_Error {
	for i in lo ..< hi {
		append(sb, lines[i].text) or_return
	}
	if force_eol && hi > lo {
		last := lines[hi - 1].text
		if len(last) == 0 || last[len(last) - 1] != '\n' {
			append(sb, eol) or_return
		}
	}
	return nil
}

@(private)
effective_marker_size :: proc "contextless" (opts: Merge_Options) -> int {
	return opts.marker_size if opts.marker_size > 0 else 7
}

@(private)
detect_merge_eol :: proc "contextless" (src: []u8) -> string {
	return edit.detect_eol(src)
}

// Freestanding 3-way line-based merge (equivalent to `diff3 -m`).
@(require_results)
merge_lines_diff3 :: proc(
	base, ours, theirs: []u8,
	opts := Merge_Options{},
	alloc := context.allocator,
) -> (out: []u8, has_conflicts: bool, err: runtime.Allocator_Error) {
	eol := detect_merge_eol(ours if len(ours) > 0 else (theirs if len(theirs) > 0 else base))
	bl, berr := split_merge_lines(base, alloc)
	if berr != nil { return nil, false, berr }
	defer delete(bl)
	ol, oerr := split_merge_lines(ours, alloc)
	if oerr != nil { return nil, false, oerr }
	defer delete(ol)
	tl, terr := split_merge_lines(theirs, alloc)
	if terr != nil { return nil, false, terr }
	defer delete(tl)

	b2o, o2b := align_lines_lcs(bl[:], ol[:], alloc) or_return
	defer delete(b2o, alloc)
	defer delete(o2b, alloc)
	b2t, t2b := align_lines_lcs(bl[:], tl[:], alloc) or_return
	defer delete(b2t, alloc)
	defer delete(t2b, alloc)

	Anchor :: struct { b, o, t: int }
	anchors := make([dynamic]Anchor, 0, min(len(bl), min(len(ol), len(tl))) + 1, alloc) or_return
	defer delete(anchors)
	for i in 0 ..< len(bl) {
		if b2o[i] >= 0 && b2t[i] >= 0 {
			append(&anchors, Anchor{b = i, o = b2o[i], t = b2t[i]}) or_return
		}
	}
	append(&anchors, Anchor{b = len(bl), o = len(ol), t = len(tl)}) or_return

	sb := make([dynamic]u8, 0, max(len(ours), len(theirs)) + 64, alloc) or_return
	defer if err != nil { delete(sb) }

	ms := effective_marker_size(opts)
	olbl := opts.ours_label if len(opts.ours_label) > 0 else "ours"
	blbl := opts.base_label if len(opts.base_label) > 0 else "base"
	tlbl := opts.theirs_label if len(opts.theirs_label) > 0 else "theirs"

	cb, co, ct := 0, 0, 0
	for a in anchors {
		has_anchor := a.b < len(bl)
		ours_same := lines_range_equal(bl[:], cb, a.b, ol[:], co, a.o)
		theirs_same := lines_range_equal(bl[:], cb, a.b, tl[:], ct, a.t)
		both_same := lines_range_equal(ol[:], co, a.o, tl[:], ct, a.t)

		switch {
		case ours_same && theirs_same:
			write_lines_slice(&sb, ol[:], co, a.o, eol, has_anchor) or_return
		case ours_same:
			write_lines_slice(&sb, tl[:], ct, a.t, eol, has_anchor) or_return
		case theirs_same || both_same:
			write_lines_slice(&sb, ol[:], co, a.o, eol, has_anchor) or_return
		case:
			switch opts.strategy {
			case .Ours:
				write_lines_slice(&sb, ol[:], co, a.o, eol, has_anchor) or_return
			case .Theirs:
				write_lines_slice(&sb, tl[:], ct, a.t, eol, has_anchor) or_return
			case .Marker:
				has_conflicts = true
				write_marker_line(&sb, '<', ms, olbl, eol) or_return
				write_lines_slice(&sb, ol[:], co, a.o, eol, true) or_return
				if opts.diff3_markers {
					write_marker_line(&sb, '|', ms, blbl, eol) or_return
					write_lines_slice(&sb, bl[:], cb, a.b, eol, true) or_return
				}
				write_marker_line(&sb, '=', ms, "", eol) or_return
				write_lines_slice(&sb, tl[:], ct, a.t, eol, true) or_return
				write_marker_line(&sb, '>', ms, tlbl, eol) or_return
			}
		}

		if has_anchor {
			anchor_text := ol[a.o].text
			append(&sb, anchor_text) or_return
			cb, co, ct = a.b + 1, a.o + 1, a.t + 1
			// If a non-final anchor lacked a trailing newline, terminate it before the next hunk or marker.
			more_coming := cb < len(bl) || co < len(ol) || ct < len(tl)
			if more_coming && (len(anchor_text) == 0 || anchor_text[len(anchor_text) - 1] != '\n') {
				append(&sb, eol) or_return
			}
		}
	}

	res := make([]u8, len(sb), alloc) or_return
	copy(res, sb[:])
	delete(sb)
	return res, has_conflicts, nil
}

// Finds the full line-aligned byte range `[lo, hi)` covering `node` (and its key on the same line, if object member).
// Returns `ok = false` if non-whitespace sibling tokens share the opening or closing line (e.g. minified single-line JSON).
@(private = "file")
isolated_line_span :: proc(src: []u8, doc: ^tape.Document, key_node, val_node: tape.Node_Index, has_key: bool) -> (lo, hi: u64, indent: string, ok: bool) #no_bounds_check {
	if doc == nil || uint(val_node) >= uint(len(doc.nodes)) {
		return 0, 0, "", false
	}
	vlo, vhi, vok := edit.node_byte_span(doc, val_node)
	if !vok || vhi > u64(len(src)) {
		return 0, 0, "", false
	}
	span_lo := vlo
	if has_key && key_node != tape.NO_NODE && uint(key_node) < uint(len(doc.nodes)) {
		if klo, _, kok := edit.node_byte_span(doc, key_node); kok && klo < span_lo {
			span_lo = klo
		}
	}
	ls := edit.line_start(src, span_lo)
	if edit.skip_hws(src, ls, span_lo) != span_lo {
		return 0, 0, "", false
	}
	indent = string(src[ls:span_lo])
	nl_end := edit.next_line(src, vhi)
	tail := edit.skip_hws(src, vhi, nl_end)
	if tail < nl_end && src[tail] == ',' {
		tail = edit.skip_hws(src, tail + 1, nl_end)
	}
	if tail < nl_end && src[tail] != '\n' && src[tail] != '\r' {
		if !(src[tail] == '#' || (tail + 1 < nl_end && src[tail] == '/' && src[tail + 1] == '/')) {
			return 0, 0, "", false
		}
	}
	return ls, nl_end, indent, true
}

@(private = "file")
append_reindented_lines :: proc(sb: ^[dynamic]u8, body: []u8, src_indent, dst_indent, eol: string, fix_comma, want_comma: bool) -> runtime.Allocator_Error {
	text := string(body)
	lines: [dynamic]string
	lines.allocator = sb.allocator
	defer delete(lines)
	pos := 0
	for pos < len(text) {
		nl := strings.index_byte(text[pos:], '\n')
		if nl < 0 {
			append(&lines, text[pos:]) or_return
			break
		}
		line := text[pos:pos + nl]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		append(&lines, line) or_return
		pos += nl + 1
	}
	for ln, i in lines {
		stripped := ln
		if len(src_indent) > 0 && strings.has_prefix(stripped, src_indent) {
			stripped = stripped[len(src_indent):]
		}
		if len(dst_indent) > 0 && len(stripped) > 0 {
			append(sb, dst_indent) or_return
		}
		if fix_comma && i == len(lines) - 1 {
			trimmed := strings.trim_right(stripped, " \t")
			has_c := len(trimmed) > 0 && trimmed[len(trimmed) - 1] == ','
			if want_comma && !has_c {
				append(sb, stripped) or_return
				append(sb, ',') or_return
			} else if !want_comma && has_c {
				append(sb, trimmed[:len(trimmed) - 1]) or_return
			} else {
				append(sb, stripped) or_return
			}
		} else {
			append(sb, stripped) or_return
		}
		append(sb, eol) or_return
	}
	return nil
}

@(private = "file")
render_node_snippet :: proc(
	doc: ^tape.Document,
	key_node, node: tape.Node_Index,
	spec: Spec,
	indent: string,
	eol: string,
	key_name: string,
	has_key: bool,
	has_trailing_comma: bool,
	alloc: runtime.Allocator,
) -> (out: []u8, err: runtime.Allocator_Error) {
	if doc == nil || node == tape.NO_NODE || uint(node) >= uint(len(doc.nodes)) {
		return nil, nil
	}
	sb := make([dynamic]u8, 0, 64, alloc) or_return
	defer if err != nil { delete(sb) }

	finish_sb :: proc(sb: ^[dynamic]u8, alloc: runtime.Allocator) -> (out: []u8, err: runtime.Allocator_Error) {
		res := make([]u8, len(sb^), alloc) or_return
		copy(res, sb[:])
		delete(sb^)
		return res, nil
	}

	// Fast path: if isolated on its own line(s) in `doc.src`, copy verbatim preserving quotes,
	// key escaping, XML tags, comments, and formatting; re-indent and normalize trailing comma.
	if doc.format != nil && .Binary not_in doc.format.caps && len(doc.src) > 0 {
		if dlo, dhi, dind, iso := isolated_line_span(doc.src, doc, key_node, node, has_key); iso {
			e, _ := entry_of_spec(spec)
			fix_comma := e.family == .Json
			append_reindented_lines(&sb, doc.src[dlo:dhi], dind, indent, eol, fix_comma, has_trailing_comma) or_return
			return finish_sb(&sb, alloc)
		}
	}

	// General path: materialize the subtree and write it in the target format.
	ov: edit.Overlay
	if ierr := edit.init(&ov, doc, alloc); ierr != nil {
		return nil, .Out_Of_Memory
	}
	defer edit.destroy(&ov)
	mopts := edit.Materialize_Options{flags = {.Attributes}}
	sub_h := edit.NO_HANDLE
	if nh, nerr := edit.new_node(&ov, edit.val_base_ref(node)); nerr == nil {
		sub_h = nh
	}
	if sub_h != edit.NO_HANDLE {
		if has_key {
			mopts.wrap_key = key_name
		}
		if sub_doc, merr := edit.materialize_subtree(&ov, sub_h, tape.NO_NODE, mopts, alloc); merr == nil {
			defer tape.destroy_document(&sub_doc)
			wopts := ops_write.Options{indent = 2}
			if wb, _, werr := write(&sub_doc, spec, wopts, alloc); werr == nil {
				defer delete(wb, alloc)
				body := wb
				src_indent := ""
				e, _ := entry_of_spec(spec)
				if has_key && e.family == .Json {
					s := strings.trim_space(string(body))
					if len(s) >= 2 && s[0] == '{' && s[len(s) - 1] == '}' {
						inner := s[1:len(s) - 1]
						if strings.has_prefix(inner, "\r\n") {
							inner = inner[2:]
						} else if strings.has_prefix(inner, "\n") {
							inner = inner[1:]
						}
						if strings.has_suffix(inner, "\r\n") {
							inner = inner[:len(inner) - 2]
						} else if strings.has_suffix(inner, "\n") {
							inner = inner[:len(inner) - 1]
						}
						body = transmute([]u8)inner
						src_indent = "  "
					}
				}
				append_reindented_lines(&sb, body, src_indent, indent, eol, e.family == .Json, has_trailing_comma) or_return
				return finish_sb(&sb, alloc)
			}
		}
	}

	// Safe last resort using `edit.node_byte_span` (never slices node count as bytes).
	if vlo, vhi, vok := edit.node_byte_span(doc, node); vok && vhi <= u64(len(doc.src)) {
		append_reindented_lines(&sb, doc.src[vlo:vhi], "", indent, eol, false, has_trailing_comma) or_return
	}
	return finish_sb(&sb, alloc)
}

// Attempts to splice pinpoint `<<<<<<< / ======= / >>>>>>>` markers at each conflicting node's
// isolated line span inside `committed_ours`. Returns `ok = false` if any conflict cannot be
// isolated cleanly (including comment/fact conflicts, deletions, minified lines, or overlapping spans),
// signaling the caller to fall back to `merge_lines_diff3`.
@(private, require_results)
splice_pinpoint_conflicts :: proc(
	committed_ours: []u8,
	committed_doc: ^tape.Document,
	base_doc, theirs_doc: ^tape.Document,
	spec: Spec,
	conflicts: []Tree_Conflict,
	opts: Merge_Options,
	alloc: runtime.Allocator,
) -> (out: []u8, ok: bool, err: runtime.Allocator_Error) {
	if len(conflicts) == 0 || committed_doc == nil {
		return nil, false, nil
	}
	e, eok := entry_of_spec(spec)
	if !eok || e.binary {
		return nil, false, nil
	}
	eol := detect_merge_eol(committed_ours)
	ms := effective_marker_size(opts)
	olbl := opts.ours_label if len(opts.ours_label) > 0 else "ours"
	blbl := opts.base_label if len(opts.base_label) > 0 else "base"
	tlbl := opts.theirs_label if len(opts.theirs_label) > 0 else "theirs"

	splices := make([dynamic]edit.Splice, 0, len(conflicts), alloc) or_return
	defer {
		for sp in splices {
			if len(sp.text) > 0 { delete(sp.text, alloc) }
		}
		delete(splices)
	}

	r_ours := tape.Reader{doc = committed_doc}
	for c, ci in conflicts {
		if c.kind == .Schema_Violation || c.kind == .Text_Conflict || c.kind == .Array_Insert || c.kind == .Fact_Conflict || c.kind == .Delete_Modify {
			return nil, false, nil
		}
		if c.path == "" {
			return nil, false, nil
		}
		target_node, key_node, has_key, found := resolve_ptr_in_doc(committed_doc, r_ours, c.path, alloc)
		if !found {
			return nil, false, nil
		}
		lo, hi, indent, iso := isolated_line_span(committed_ours, committed_doc, key_node, target_node, has_key)
		if !iso {
			return nil, false, nil
		}
		has_comma := false
		if target_node != tape.NO_NODE && uint(target_node) < uint(len(committed_doc.nodes)) {
			if _, vhi, ok_sp := edit.node_byte_span(committed_doc, target_node); ok_sp {
				p := edit.skip_hws(committed_ours, vhi, hi)
				has_comma = p < hi && committed_ours[p] == ','
			}
		}

		key_name := ""
		key_owned: []u8
		key_scratch: [128]u8 = ---
		if has_key && key_node != tape.NO_NODE && uint(key_node) < uint(len(committed_doc.nodes)) {
			s, own, st := tape.decode_text(committed_doc, committed_doc.nodes[key_node], key_scratch[:], alloc)
			if st == .Out_Of_Memory {
				return nil, false, .Out_Of_Memory
			}
			if st == .Ok {
				key_name = s
				key_owned = own
			}
		}
		defer if len(key_owned) > 0 { delete(key_owned, alloc) }

		theirs_snip: []u8
		if c.theirs_node != tape.NO_NODE && theirs_doc != nil {
			theirs_snip = render_node_snippet(theirs_doc, c.theirs_key_node, c.theirs_node, spec, indent, eol, key_name, has_key, has_comma, alloc) or_return
		}
		defer if len(theirs_snip) > 0 { delete(theirs_snip, alloc) }

		base_snip: []u8
		if opts.diff3_markers && c.base_node != tape.NO_NODE && base_doc != nil {
			base_snip = render_node_snippet(base_doc, c.base_key_node, c.base_node, spec, indent, eol, key_name, has_key, has_comma, alloc) or_return
		}
		defer if len(base_snip) > 0 { delete(base_snip, alloc) }

		blk := make([dynamic]u8, 0, int(hi - lo) + len(theirs_snip) + 64, alloc) or_return
		blk_moved := false
		defer if !blk_moved { delete(blk) }

		write_marker_line(&blk, '<', ms, olbl, eol) or_return
		append(&blk, ..committed_ours[lo:hi]) or_return
		if hi > lo && committed_ours[hi - 1] != '\n' {
			append(&blk, eol) or_return
		}
		if opts.diff3_markers {
			write_marker_line(&blk, '|', ms, blbl, eol) or_return
			if len(base_snip) > 0 {
				append(&blk, ..base_snip) or_return
			}
		}
		write_marker_line(&blk, '=', ms, "", eol) or_return
		if c.kind == .Modify_Delete {
			// Theirs deleted this entry; show empty theirs section.
		} else if len(theirs_snip) > 0 {
			append(&blk, ..theirs_snip) or_return
		}
		write_marker_line(&blk, '>', ms, tlbl, eol) or_return

		append(&splices, edit.Splice{
			lo   = lo,
			hi   = hi,
			text = blk[:],
			seq  = ci,
		}) or_return
		blk_moved = true
	}

	// Reject overlapping spans cleanly so caller falls back to line `diff3`.
	for i in 0 ..< len(splices) {
		for j in i + 1 ..< len(splices) {
			a, b := splices[i], splices[j]
			if a.lo < b.hi && b.lo < a.hi {
				return nil, false, nil
			}
		}
	}

	res, recs, rew, serr := edit.apply_splices(committed_ours, splices[:], alloc)
	if len(recs) > 0 { delete(recs, alloc) }
	if len(rew) > 0 { delete(rew, alloc) }
	if serr != nil {
		return nil, false, nil
	}
	return res, true, nil
}

// Resolves an RFC 6901 JSON Pointer `ptr` inside `doc`, returning the value node and enclosing object key node (if any).
@(private = "file")
resolve_ptr_in_doc :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	ptr: string,
	alloc: runtime.Allocator,
) -> (val_node, key_node: tape.Node_Index, has_key, found: bool) {
	if ptr == "" {
		return tape.ROOT, tape.NO_NODE, false, len(doc.nodes) > 0
	}
	if ptr[0] != '/' {
		return tape.NO_NODE, tape.NO_NODE, false, false
	}
	cur := tape.ROOT
	rest := ptr[1:]
	for {
		slash := strings.index_byte(rest, '/')
		seg_raw := rest if slash < 0 else rest[:slash]
		unesc, uok := unescape_ptr_seg(seg_raw, alloc)
		if !uok {
			return tape.NO_NODE, tape.NO_NODE, false, false
		}
		defer delete(unesc, alloc)

		if uint(cur) >= uint(len(doc.nodes)) {
			return tape.NO_NODE, tape.NO_NODE, false, false
		}
		kind := doc.nodes[cur].kind
		if kind == .Object {
			ch, p, cerr := tape.children(r, cur, alloc)
			if cerr != nil || p != .Found {
				return tape.NO_NODE, tape.NO_NODE, false, false
			}
			defer tape.destroy_children(&ch)
			hit := false
			found_k, found_v := tape.NO_NODE, tape.NO_NODE
			scratch: [128]u8 = ---
			for {
				kn, vn, np := tape.next_child(r, &ch)
				if np != .Found { break }
				key_tok := doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, ch)
				ks, kown, st := tape.decode_text(doc, key_tok, scratch[:], alloc)
				eq := st == .Ok && ks == unesc
				if len(kown) > 0 { delete(kown, alloc) }
				if eq {
					found_k, found_v, hit = kn, vn, true
					break
				}
			}
			if !hit {
				return tape.NO_NODE, tape.NO_NODE, false, false
			}
			key_node, has_key, cur = found_k, true, found_v
		} else if kind == .Array {
			idx, ok_i := parse_nonneg_int(unesc)
			if !ok_i {
				return tape.NO_NODE, tape.NO_NODE, false, false
			}
			vn, ep := tape.element(r, cur, idx)
			if ep != .Found {
				return tape.NO_NODE, tape.NO_NODE, false, false
			}
			key_node, has_key, cur = tape.NO_NODE, false, vn
		} else {
			return tape.NO_NODE, tape.NO_NODE, false, false
		}

		if slash < 0 {
			return cur, key_node, has_key, true
		}
		rest = rest[slash + 1:]
	}
}

@(private = "file")
unescape_ptr_seg :: proc(s: string, alloc: runtime.Allocator) -> (string, bool) {
	out, err := make([dynamic]u8, 0, len(s), alloc)
	if err != nil { return "", false }
	for i := 0; i < len(s); i += 1 {
		if s[i] == '~' {
			if i + 1 >= len(s) {
				delete(out)
				return "", false
			}
			switch s[i + 1] {
			case '0':
				if _, aerr := append(&out, '~'); aerr != nil { delete(out); return "", false }
			case '1':
				if _, aerr := append(&out, '/'); aerr != nil { delete(out); return "", false }
			case:
				delete(out)
				return "", false
			}
			i += 1
		} else {
			if _, aerr := append(&out, s[i]); aerr != nil { delete(out); return "", false }
		}
	}
	return string(out[:]), true
}

@(private = "file")
parse_nonneg_int :: proc "contextless" (s: string) -> (int, bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	v := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		if v > (max(int) - int(c - '0')) / 10 {
			return 0, false
		}
		v = v * 10 + int(c - '0')
	}
	return v, true
}
