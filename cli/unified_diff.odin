package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"

// ---- Unified Diff Emitter (`stury fmt --diff`) ----

@(private = "file")
UNIFIED_CONTEXT :: 3
@(private = "file")
UNIFIED_DEFAULT_TRACE_BYTES :: 2 << 20 // 2 MiB hard cap for packed Myers i32 trace

@(private = "file")
Diff_Line :: struct {
	text:   string,
	has_nl: bool,
}

@(private = "file")
Diff_Edit_Op :: enum u8 {
	Equal,
	Delete,
	Insert,
}

@(private = "file")
split_diff_lines :: proc(data: []u8, alloc: runtime.Allocator) -> ([dynamic]Diff_Line, runtime.Allocator_Error) {
	lines, err := make([dynamic]Diff_Line, 0, 16, alloc)
	if err != nil { return nil, err }
	pos := 0
	for pos < len(data) {
		nl := bytes.index_byte(data[pos:], '\n')
		if nl >= 0 {
			if _, aerr := append(&lines, Diff_Line{text = string(data[pos:pos + nl]), has_nl = true}); aerr != nil {
				delete(lines)
				return nil, aerr
			}
			pos += nl + 1
		} else {
			if _, aerr := append(&lines, Diff_Line{text = string(data[pos:]), has_nl = false}); aerr != nil {
				delete(lines)
				return nil, aerr
			}
			break
		}
	}
	return lines, nil
}

@(private = "file")
diff_line_equal :: proc "contextless" (a, b: Diff_Line) -> bool {
	return a.has_nl == b.has_nl && a.text == b.text
}

@(private = "file")
max_d_for_trace_bytes :: proc "contextless" (cap_bytes: u64) -> int {
	// Packed half-diagonal trace uses `(d+1)*(d+2)/2` `i32` entries (`2*(d+1)*(d+2)` bytes).
	// Solve `2*(d+1)*(d+2) <= cap_bytes` with simple integer loop (upper bounded ~1024).
	d := 0
	for {
		next := d + 1
		if u64(next + 1) * u64(next + 2) * 2 > cap_bytes {
			break
		}
		d = next
		if d >= 1024 { break }
	}
	return d
}

// Attempts Myers shortest edit script on middle slices `a`, `b` using a single flat packed `[]i32` trace
// (storing only parity-matching diagonals `k = -d, -d+2, ..., d` -> `d + 1` entries per step `d`).
// Returns `(solved = false, oom = false)` if edit distance exceeds `max_d` so the caller can stream the fallback
// directly without allocating an `ops` slice.
@(private = "file")
myers_diff_middle :: proc(
	a, b: []Diff_Line,
	max_d: int,
	ops: ^[dynamic]Diff_Edit_Op,
	alloc: runtime.Allocator,
) -> (solved: bool, oom: bool) {
	n, m := len(a), len(b)
	if n == 0 && m == 0 { return true, false }
	if max_d <= 0 || abs(n - m) > max_d { return false, false }
	if n == 0 {
		for _ in 0 ..< m {
			if _, err := append(ops, Diff_Edit_Op.Insert); err != nil { return false, true }
		}
		return true, false
	}
	if m == 0 {
		for _ in 0 ..< n {
			if _, err := append(ops, Diff_Edit_Op.Delete); err != nil { return false, true }
		}
		return true, false
	}

	if n > int(max(i32)) || m > int(max(i32)) {
		return false, false
	}
	eff_max_d := min(n + m, max_d)
	offset := eff_max_d
	v, verr := make([]i32, 2 * eff_max_d + 1, alloc)
	if verr != nil { return false, true }
	defer delete(v, alloc)

	trace, terr := make([dynamic]i32, 0, min(256, (eff_max_d + 1) * (eff_max_d + 2) / 2), alloc)
	if terr != nil { return false, true }
	defer delete(trace)

	found_d := -1
	outer: for d := 0; d <= eff_max_d; d += 1 {
		// Step `d` saves the `d` active diagonals from step `d - 1` at `base = d * (d - 1) / 2`.
		if d > 0 {
			base := len(trace)
			if rerr := non_zero_resize(&trace, base + d); rerr != nil { return false, true }
			for idx := 0; idx < d; idx += 1 {
				pk := -(d - 1) + 2 * idx
				trace[base + idx] = v[offset + pk]
			}
		}

		for k := -d; k <= d; k += 2 {
			x: int
			if k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1]) {
				x = int(v[offset + k + 1])
			} else {
				x = int(v[offset + k - 1]) + 1
			}
			y := x - k
			for x < n && y < m && diff_line_equal(a[x], b[y]) {
				x += 1
				y += 1
			}
			v[offset + k] = i32(x)
			if x >= n && y >= m {
				found_d = d
				break outer
			}
		}
	}

	if found_d < 0 {
		return false, false
	}

	// Backtrack directly into `ops` and reverse in place (avoids a second `rev` array).
	clear(ops)
	x, y := n, m
	for d := found_d; d > 0; d -= 1 {
		// Step `d`'s saved snapshot of step `d-1` starts at `d*(d-1)/2`, containing `d` entries
		// for diagonals `pk = -(d-1) + 2*idx` (`idx = (pk + d - 1) / 2`).
		base := d * (d - 1) / 2
		k := x - y
		prev_k: int
		if k == -d {
			prev_k = k + 1
		} else if k == d {
			prev_k = k - 1
		} else {
			left_x := trace[base + (k - 1 + d - 1) / 2]
			right_x := trace[base + (k + 1 + d - 1) / 2]
			prev_k = (k + 1) if left_x < right_x else (k - 1)
		}
		prev_x := int(trace[base + (prev_k + d - 1) / 2])
		prev_y := prev_x - prev_k
		for x > prev_x && y > prev_y {
			if _, err := append(ops, Diff_Edit_Op.Equal); err != nil { clear(ops); return false, true }
			x -= 1
			y -= 1
		}
		if x == prev_x {
			if _, err := append(ops, Diff_Edit_Op.Insert); err != nil { clear(ops); return false, true }
			y -= 1
		} else {
			if _, err := append(ops, Diff_Edit_Op.Delete); err != nil { clear(ops); return false, true }
			x -= 1
		}
	}
	for x > 0 && y > 0 {
		if _, err := append(ops, Diff_Edit_Op.Equal); err != nil { clear(ops); return false, true }
		x -= 1
		y -= 1
	}

	for lo, hi := 0, len(ops) - 1; lo < hi; lo, hi = lo + 1, hi - 1 {
		ops[lo], ops[hi] = ops[hi], ops[lo]
	}
	return true, false
}

@(private = "file")
write_hunk_header :: proc(osink: ^Out_Stream, old_start, old_cnt, new_start, new_cnt: int) -> bool {
	buf: [96]u8
	s: string
	if old_cnt == 1 && new_cnt == 1 {
		s = fmt.bprintf(buf[:], "@@ -%d +%d @@\n", old_start, new_start)
	} else if old_cnt == 1 {
		s = fmt.bprintf(buf[:], "@@ -%d +%d,%d @@\n", old_start, new_start, new_cnt)
	} else if new_cnt == 1 {
		s = fmt.bprintf(buf[:], "@@ -%d,%d +%d @@\n", old_start, old_cnt, new_start)
	} else {
		s = fmt.bprintf(buf[:], "@@ -%d,%d +%d,%d @@\n", old_start, old_cnt, new_start, new_cnt)
	}
	return out_stream_write(osink, transmute([]u8)s)
}

@(private = "file")
write_diff_line :: proc(osink: ^Out_Stream, tag: u8, ln: Diff_Line) -> bool {
	t := [1]u8{tag}
	nl := [1]u8{'\n'}
	if !out_stream_write(osink, t[:]) { return false }
	if len(ln.text) > 0 && !out_stream_write(osink, transmute([]u8)ln.text) { return false }
	if !out_stream_write(osink, nl[:]) { return false }
	if !ln.has_nl {
		if !out_stream_write(osink, transmute([]u8)string("\\ No newline at end of file\n")) { return false }
	}
	return true
}

// Writes a standard POSIX unified diff (`--- <display>\n+++ <display>\n@@ ... @@`) between `orig` and `data`.
// Honors `budget_bytes` (when > 0) by capping Myers trace memory and streaming directly to `osink` with zero extra line buffering.
write_unified_diff :: proc(
	osink: ^Out_Stream,
	display: string,
	orig, data: []u8,
	is_binary: bool,
	alloc: runtime.Allocator,
	budget_bytes: u64 = 0,
) -> bool {
	if bytes.equal(orig, data) {
		return true
	}
	if is_binary {
		return out_stream_write(osink, transmute([]u8)string("Binary files ")) &&
			out_stream_write(osink, transmute([]u8)display) &&
			out_stream_write(osink, transmute([]u8)string(" and ")) &&
			out_stream_write(osink, transmute([]u8)display) &&
			out_stream_write(osink, transmute([]u8)string(" differ\n"))
	}

	a, aerr := split_diff_lines(orig, alloc)
	if aerr != nil { return false }
	defer delete(a)
	b, berr := split_diff_lines(data, alloc)
	if berr != nil { return false }
	defer delete(b)

	prefix := 0
	for prefix < len(a) && prefix < len(b) && diff_line_equal(a[prefix], b[prefix]) {
		prefix += 1
	}
	suffix := 0
	for prefix + suffix < len(a) && prefix + suffix < len(b) && diff_line_equal(a[len(a) - 1 - suffix], b[len(b) - 1 - suffix]) {
		suffix += 1
	}

	a_mid := a[prefix:len(a) - suffix]
	b_mid := b[prefix:len(b) - suffix]
	if len(a_mid) == 0 && len(b_mid) == 0 {
		return true
	}

	trace_cap := u64(UNIFIED_DEFAULT_TRACE_BYTES)
	if budget_bytes > 0 {
		trace_cap = min(trace_cap, budget_bytes / 4)
	}
	max_d := max_d_for_trace_bytes(trace_cap)

	ops: [dynamic]Diff_Edit_Op
	ops.allocator = alloc
	defer delete(ops)

	// Run Myers before emitting headers; if Myers hits `max_d` or OOM, fall through to the
	// zero-allocation streaming single-hunk emitter so output is never partial or truncated.
	solved, oom := myers_diff_middle(a_mid, b_mid, max_d, &ops, alloc)
	if oom {
		clear(&ops)
		solved = false
	}

	if !out_stream_write(osink, transmute([]u8)string("--- ")) ||
		!out_stream_write(osink, transmute([]u8)display) ||
		!out_stream_write(osink, transmute([]u8)string("\n+++ ")) ||
		!out_stream_write(osink, transmute([]u8)display) ||
		!out_stream_write(osink, transmute([]u8)string("\n")) {
		return false
	}

	if !solved {
		// Streaming single-hunk fallback: zero `ops` allocation, O(1) extra memory.
		pre_ctx := min(prefix, UNIFIED_CONTEXT)
		suf_ctx := min(suffix, UNIFIED_CONTEXT)
		old_cnt := pre_ctx + len(a_mid) + suf_ctx
		new_cnt := pre_ctx + len(b_mid) + suf_ctx
		old_start := (prefix - pre_ctx) + 1 if old_cnt > 0 else (prefix - pre_ctx)
		new_start := (prefix - pre_ctx) + 1 if new_cnt > 0 else (prefix - pre_ctx)

		if !write_hunk_header(osink, old_start, old_cnt, new_start, new_cnt) { return false }
		for k in (prefix - pre_ctx) ..< prefix {
			if !write_diff_line(osink, ' ', a[k]) { return false }
		}
		for ln in a_mid {
			if !write_diff_line(osink, '-', ln) { return false }
		}
		for ln in b_mid {
			if !write_diff_line(osink, '+', ln) { return false }
		}
		suf_start := len(a) - suffix
		for k in 0 ..< suf_ctx {
			if !write_diff_line(osink, ' ', a[suf_start + k]) { return false }
		}
		return true
	}

	// Stream hunks directly from middle `ops` plus prefix/suffix context — zero `old_idx`/`new_idx`/`hunks` arrays.
	// Virtual ops space: `[0..prefix)` Equal, `[prefix..prefix+len(ops))` middle `ops`, `[prefix+len(ops)..total)` Equal.
	total_ops := prefix + len(ops) + suffix
	op_at :: proc "contextless" (idx, prefix: int, mid: []Diff_Edit_Op) -> Diff_Edit_Op {
		if idx < prefix || idx >= prefix + len(mid) { return .Equal }
		return mid[idx - prefix]
	}

	// Scan middle ops starting at `prefix` (prefix is all Equal).
	i := prefix
	oa, nb := prefix, prefix
	for i < prefix + len(ops) {
		if op_at(i, prefix, ops[:]) == .Equal {
			oa += 1
			nb += 1
			i += 1
			continue
		}
		pre_take := min(i, UNIFIED_CONTEXT)
		h_lo := i - pre_take
		h_oa := oa - pre_take
		h_nb := nb - pre_take

		// Extend hunk across adjacent changes separated by `<= 2 * UNIFIED_CONTEXT` Equal lines.
		j := i
		end_oa, end_nb := oa, nb
		last_chg := i
		last_oa, last_nb := oa, nb
		eq_run := 0
		for j < prefix + len(ops) {
			op := op_at(j, prefix, ops[:])
			if op == .Equal {
				eq_run += 1
				end_oa += 1
				end_nb += 1
				j += 1
				if eq_run > 2 * UNIFIED_CONTEXT { break }
			} else {
				eq_run = 0
				if op == .Delete { end_oa += 1 } else { end_nb += 1 }
				j += 1
				last_chg = j
				last_oa, last_nb = end_oa, end_nb
			}
		}
		suf_take := min(total_ops - last_chg, UNIFIED_CONTEXT)
		h_hi := last_chg + suf_take
		h_end_oa := last_oa + suf_take
		h_end_nb := last_nb + suf_take

		old_cnt := h_end_oa - h_oa
		new_cnt := h_end_nb - h_nb
		old_start := h_oa + 1 if old_cnt > 0 else h_oa
		new_start := h_nb + 1 if new_cnt > 0 else h_nb

		if !write_hunk_header(osink, old_start, old_cnt, new_start, new_cnt) { return false }

		cur_oa, cur_nb := h_oa, h_nb
		for k := h_lo; k < h_hi; k += 1 {
			switch op_at(k, prefix, ops[:]) {
			case .Equal:
				if !write_diff_line(osink, ' ', a[cur_oa]) { return false }
				cur_oa += 1
				cur_nb += 1
			case .Delete:
				if !write_diff_line(osink, '-', a[cur_oa]) { return false }
				cur_oa += 1
			case .Insert:
				if !write_diff_line(osink, '+', b[cur_nb]) { return false }
				cur_nb += 1
			}
		}

		i = h_hi
		oa, nb = h_end_oa, h_end_nb
	}
	return true
}
