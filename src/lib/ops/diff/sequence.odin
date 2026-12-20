package ops_diff

import "base:intrinsics"
import "core:mem"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Array element alignment for structural diffs and RFC 6902 patch generation.
// Small spans (`F <= 64`) and sparse high-fanout diffs (`D <= 128`) use linear-space Myers LCS.
// Dense/reordered high-fanout spans (`F > 64`) use O(F) hash-bucketed Patience/Histogram anchoring +
// O(M log M) LIS + out-of-order exact move pairing + GumTree 3 Simple Recovery (`lcse`, `lcss`, `uniqueType`).

@(private)
HIGH_FANOUT_CUTOFF :: 64

@(private = "file")
SPARSE_MYERS_CAP :: 128

@(private = "file")
HISTOGRAM_CAP :: 64

@(private = "file")
MAX_HIST_SPLITS :: 16

@(private = "file")
HIST_PROBE_LIMIT :: 8

@(private = "file")
LCSE_CHILD_CAP :: 32

@(private = "file")
LCSE_BUCKET_CAP :: 64

@(private)
Sequence_Align :: struct {
	pair_y:   []int,  // len(xs): -1 if unmatched/moved, else matched anchor index j in ys
	pair_x:   []int,  // len(ys): -1 if unmatched/moved, else matched anchor index i in xs
	exact:    []bool, // len(ys): true iff pair_x[j] >= 0 && xs[pair_x[j]] == ys[j]
	move_src: []int,  // len(xs): -1 unless exact out-of-order move to ys[j] (`for_patch` only)
	move_dst: []int,  // len(ys): -1 unless exact out-of-order move from xs[i] (`for_patch` only)
}

@(private = "file")
Span_Task :: struct {
	x0, x1, y0, y1: int,
	hist_depth:     int,
}

@(private = "file")
Sequence :: struct {
	d:                 ^Differ,
	xs, ys:            []tape.Node_Index,
	hx, hy:            []u64,
	forward, backward: []int,
	from:              int,
	edit_cap, found:   int,
	depth:             int,
}

@(private)
Hash_Bucket :: struct {
	hash:    u64,
	first_x: i32,
	first_y: i32,
	count_x: i32,
	count_y: i32,
}

#assert(size_of(Hash_Bucket) == 24)

@(private = "file")
Hist_Scratch :: struct {
	spans:      [dynamic]Span_Task,
	next_x:     [dynamic]int,
	next_y:     [dynamic]int,
	buckets:    [dynamic]Hash_Bucket,
	used_slots: [dynamic]int,
	y_slot:     [dynamic]int,
	cand_p:     [dynamic]int,
	cand_q:     [dynamic]int,
	tails:      [dynamic]int,
	prev_k:     [dynamic]int,
	out_k:      [dynamic]int,
}

@(private = "file")
Inv_Bucket :: struct {
	hash:   u64,
	head:   int,
	count:  int,
	capped: bool,
}

@(private = "file")
Inv_Node :: struct {
	elem_p: int,
	next:   int,
}

@(private = "file")
Best_Match :: struct {
	partner: int,
	shared:  int,
	deg_sum: int,
	pos_err: i64,
}

@(private = "file")
Sig_Pair :: struct {
	elem_p: int,
	hash:   u64,
}

@(private = "file")
Gumtree_Scratch :: struct {
	rem_x:       [dynamic]int,
	rem_y:       [dynamic]int,
	sh_x:        [dynamic]u64,
	sh_y:        [dynamic]u64,
	sigs:        [dynamic]u64,
	all_sigs:    [dynamic]Sig_Pair,
	deg_x:       [dynamic]int,
	inv_buckets: [dynamic]Inv_Bucket,
	inv_nodes:   [dynamic]Inv_Node,
	best_y:      [dynamic]Best_Match,
	best_x:      [dynamic]Best_Match,
	stamp:       [dynamic]int,
	counts:      [dynamic]int,
	touched:     [dynamic]int,
	hist:        Hist_Scratch,
}

@(private = "file")
seq_can_align :: #force_inline proc "contextless" (d: ^Differ, nx, ny: int, is_large: bool) -> (go, empty_ok: bool) {
	if d.work <= 0 || ((!is_large || d.explicit_max_edits) && abs(nx - ny) > d.opts.max_edits) {
		return false, false
	}
	if nx == 0 || ny == 0 {
		return false, true
	}
	return true, false
}

@(private = "file")
sparse_cap_of :: #force_inline proc "contextless" (d: ^Differ) -> int {
	return min(d.opts.max_edits, SPARSE_MYERS_CAP) if d.explicit_max_edits else SPARSE_MYERS_CAP
}

@(private = "file")
sparse_bail :: #force_inline proc "contextless" (d: ^Differ) -> (stop: bool, err: Error) {
	if d.scratch_gate.refused {
		return true, .Out_Of_Memory
	}
	if d.too_deep || d.work <= 0 || (d.explicit_max_edits && d.opts.max_edits <= SPARSE_MYERS_CAP) {
		return true, nil
	}
	return false, nil
}

// Fast structural array edit mask for `diff_documents` (`for_patch == false`).
// Runs direct Myers over `rem`/`add` (zero allocations for `F <= 64`, 2 bool slices for sparse `F > 64`),
// falling back to `sequence_align` with Patience/Histogram + GumTree 3 recovery only on dense `F > 64`.
@(private, require_results)
sequence_edits :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	depth: int,
	rem_buf, add_buf: []bool,
) -> (removed, added: []bool, seq: Sequence_Align, has_seq, ok: bool, err: Error) #no_bounds_check {
	is_large := len(xs) > HIGH_FANOUT_CUTOFF || len(ys) > HIGH_FANOUT_CUTOFF
	if go, empty_ok := seq_can_align(d, len(xs), len(ys), is_large); !go {
		return nil, nil, {}, false, empty_ok, nil
	}

	if !is_large {
		rem := rem_buf[:len(xs)]
		add := add_buf[:len(ys)]
		if myers_edits(d, xs, ys, nil, nil, rem, add, d.opts.max_edits, depth + 1) {
			return rem, add, {}, false, true, nil
		}
		if d.scratch_gate.refused {
			return nil, nil, {}, false, false, .Out_Of_Memory
		}
		return nil, nil, {}, false, false, nil
	}

	skip_sparse := false
	sparse_cap := sparse_cap_of(d)
	if abs(len(xs) - len(ys)) <= sparse_cap {
		rem := make([]bool, len(xs), d.scratch) or_return
		add := make([]bool, len(ys), d.scratch) or_return
		if myers_edits(d, xs, ys, nil, nil, rem, add, sparse_cap, depth + 1) {
			return rem, add, {}, false, true, nil
		}
		if stop, berr := sparse_bail(d); stop {
			return nil, nil, {}, false, false, berr
		}
		skip_sparse = true
	}

	seq, ok = sequence_align(d, xs, ys, depth, for_patch = false, skip_sparse = skip_sparse) or_return
	return nil, nil, seq, true, ok, nil
}

// Computes exact and recovered alignments between `xs` and `ys` (all slices live in `d.scratch`).
@(private, require_results)
sequence_align :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	depth: int,
	for_patch: bool,
	skip_sparse := false,
) -> (res: Sequence_Align, ok: bool, err: Error) {
	is_large := len(xs) > HIGH_FANOUT_CUTOFF || len(ys) > HIGH_FANOUT_CUTOFF
	if go, empty_ok := seq_can_align(d, len(xs), len(ys), is_large); !go {
		return {}, empty_ok, nil
	}

	res.pair_y = make([]int, len(xs), d.scratch) or_return
	res.pair_x = make([]int, len(ys), d.scratch) or_return
	res.exact = make([]bool, len(ys), d.scratch) or_return
	slice.fill(res.pair_y, -1)
	slice.fill(res.pair_x, -1)
	if for_patch {
		res.move_src = make([]int, len(xs), d.scratch) or_return
		res.move_dst = make([]int, len(ys), d.scratch) or_return
		slice.fill(res.move_src, -1)
		slice.fill(res.move_dst, -1)
	}

	hx := make([]u64, len(xs), d.scratch) or_return
	hy := make([]u64, len(ys), d.scratch) or_return
	h0, h1 := d.hashes[0], d.hashes[1]
	#no_bounds_check {
		for x, i in xs {
			if d.too_deep || d.scratch_gate.refused {
				break
			}
			h := h0[x]
			hx[i] = h if h != 0 else hash_node(d, 0, x, depth + 1)
		}
		for y, j in ys {
			if d.too_deep || d.scratch_gate.refused {
				break
			}
			h := h1[y]
			hy[j] = h if h != 0 else hash_node(d, 1, y, depth + 1)
		}
	}
	if d.scratch_gate.refused {
		return {}, false, .Out_Of_Memory
	}
	if d.too_deep {
		return {}, false, nil
	}

	if !is_large {
		if !myers_subspan(d, xs, ys, hx, hy, &res, 0, len(xs), 0, len(ys), d.opts.max_edits, depth + 1) {
			if d.scratch_gate.refused {
				return {}, false, .Out_Of_Memory
			}
			return {}, false, nil
		}
		if for_patch {
			match_exact_moves(d, xs, ys, hx, hy, depth + 1, &res) or_return
			if d.too_deep || d.work <= 0 {
				return {}, false, nil
			}
		}
		return res, true, nil
	}

	// Trim equal prefix/suffix first; sparse high-fanout arrays then try bounded Myers before Patience/Histogram.
	x0, x1, y0, y1 := 0, len(xs), 0, len(ys)
	for x0 < x1 && y0 < y1 && elem_same(d, xs, ys, hx, hy, x0, y0, depth + 1) {
		res.pair_y[x0] = y0
		res.pair_x[y0] = x0
		res.exact[y0] = true
		x0, y0 = x0 + 1, y0 + 1
	}
	for x0 < x1 && y0 < y1 && elem_same(d, xs, ys, hx, hy, x1 - 1, y1 - 1, depth + 1) {
		x1, y1 = x1 - 1, y1 - 1
		res.pair_y[x1] = y1
		res.pair_x[y1] = x1
		res.exact[y1] = true
	}
	if d.scratch_gate.refused {
		return {}, false, .Out_Of_Memory
	}
	if d.work <= 0 || d.too_deep {
		return {}, false, nil
	}

	ran_sparse := false
	if x0 == x1 || y0 == y1 {
		ran_sparse = true
	} else if !skip_sparse {
		nx, ny := x1 - x0, y1 - y0
		sparse_cap := sparse_cap_of(d)
		if abs(nx - ny) <= sparse_cap {
			if myers_subspan(d, xs, ys, hx, hy, &res, x0, x1, y0, y1, sparse_cap, depth + 1) {
				ran_sparse = true
			} else if stop, berr := sparse_bail(d); stop {
				return {}, false, berr
			}
		}
	}

	gt: Gumtree_Scratch
	init_hist_scratch(d, &gt.hist)

	if !ran_sparse {
		anc_ok := histogram_align(d, xs, ys, hx, hy, nil, nil, x0, x1, y0, y1, depth + 1, true, &res, &gt.hist) or_return
		if d.scratch_gate.refused {
			return {}, false, .Out_Of_Memory
		}
		if !anc_ok || d.too_deep {
			return {}, false, nil
		}
	}

	if d.explicit_max_edits {
		kept_exact := 0
		for is_ex in res.exact {
			if is_ex {
				kept_exact += 1
			}
		}
		if (len(xs) - kept_exact) + (len(ys) - kept_exact) > d.opts.max_edits {
			return {}, false, nil
		}
	}

	if for_patch {
		match_exact_moves(d, xs, ys, hx, hy, depth + 1, &res) or_return
		if d.too_deep || d.work <= 0 {
			return {}, false, nil
		}
	}

	gumtree_recover(d, xs, ys, depth + 1, for_patch, &res, &gt) or_return
	if d.scratch_gate.refused {
		return {}, false, .Out_Of_Memory
	}
	if d.too_deep || d.work <= 0 {
		return {}, false, nil
	}
	return res, true, nil
}

@(private)
next_pow2 :: proc "contextless" (n: int) -> int {
	p := 16
	for p < n {
		if p > max(int) / 2 {
			return p
		}
		p <<= 1
	}
	return p
}

// Invariant: `0 <= i < len(xs) == len(hx)` and `0 <= j < len(ys) == len(hy)`.
@(private = "file")
elem_same :: #force_inline proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	hx, hy: []u64,
	i, j, depth: int,
) -> bool #no_bounds_check {
	w := d.work
	if intrinsics.expect(w <= 0, false) || d.too_deep {
		return false
	}
	d.work = w - 1
	return hx[i] == hy[j] && vals_equal_exact(d, val_node(xs[i]), val_node(ys[j]), depth, 0, 1)
}

// Invariant: `0 <= i < len(s.xs) == len(s.hx)` and `0 <= j < len(s.ys) == len(s.hy)`.
@(private = "file")
seq_same :: #force_inline proc(s: ^Sequence, i, j: int) -> bool #no_bounds_check {
	if s.hx != nil {
		return elem_same(s.d, s.xs, s.ys, s.hx, s.hy, i, j, s.depth)
	}
	d := s.d
	w := d.work
	if intrinsics.expect(w <= 0, false) || d.too_deep {
		return false
	}
	d.work = w - 1
	x, y := s.xs[i], s.ys[j]
	h0, h1 := d.hashes[0][x], d.hashes[1][y]
	if h0 == 0 {
		h0 = hash_node(d, 0, x, s.depth)
	}
	if h1 == 0 {
		h1 = hash_node(d, 1, y, s.depth)
	}
	if intrinsics.expect(d.too_deep, false) {
		return false
	}
	return h0 == h1 && vals_equal_exact(d, val_node(x), val_node(y), s.depth, 0, 1)
}

// Linear-space Myers LCS into pre-zeroed `rem`/`add` masks over `xs`/`ys` bounded by `edit_cap`.
// When `hx == nil`, reads/memoizes `d.hashes` lazily without allocating hash slices.
@(private = "file", require_results)
myers_edits :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	hx, hy: []u64,
	rem, add: []bool,
	edit_cap, depth: int,
) -> bool #no_bounds_check {
	nx, ny := len(xs), len(ys)
	if d.work <= 0 || abs(nx - ny) > edit_cap {
		return false
	}
	if nx == 0 || ny == 0 {
		return true
	}

	eff_cap := min(edit_cap, SPARSE_MYERS_CAP)
	room := (min(nx + ny, eff_cap) + 1) / 2 + 1
	stride := 2 * room + 1
	f_buf, b_buf: [SPARSE_MYERS_CAP + 4]int = ---, ---
	s := Sequence {
		d        = d,
		xs       = xs,
		ys       = ys,
		hx       = hx,
		hy       = hy,
		forward  = f_buf[:stride],
		backward = b_buf[:stride],
		from     = room,
		edit_cap = eff_cap,
		depth    = depth,
	}

	stack: [16]Span_Task = ---
	sp := 1
	stack[0] = {x0 = 0, x1 = nx, y0 = 0, y1 = ny}
	for sp > 0 {
		sp -= 1
		t := stack[sp]
		x0, x1, y0, y1 := t.x0, t.x1, t.y0, t.y1
		for x0 < x1 && y0 < y1 && seq_same(&s, x0, y0) {
			x0, y0 = x0 + 1, y0 + 1
		}
		for x0 < x1 && y0 < y1 && seq_same(&s, x1 - 1, y1 - 1) {
			x1, y1 = x1 - 1, y1 - 1
		}
		if d.scratch_gate.refused || d.work <= 0 || d.too_deep {
			return false
		}
		switch {
		case x0 == x1:
			for j in y0 ..< y1 {
				add[j] = true
			}
			s.found += y1 - y0
			if s.found > s.edit_cap {
				return false
			}
		case y0 == y1:
			for i in x0 ..< x1 {
				rem[i] = true
			}
			s.found += x1 - x0
			if s.found > s.edit_cap {
				return false
			}
		case:
			if s.edit_cap - s.found < 2 {
				return false
			}
			mx, my, mid_ok := seq_middle(&s, x0, x1, y0, y1)
			if d.scratch_gate.refused || d.too_deep || !mid_ok {
				return false
			}
			stack[sp] = {x0 = mx, x1 = x1, y0 = my, y1 = y1}
			stack[sp + 1] = {x0 = x0, x1 = mx, y0 = y0, y1 = my}
			sp += 2
		}
	}
	return true
}

// Linear-space Myers LCS over `(sx0..<sx1, sy0..<sy1)` bounded by `edit_cap <= SPARSE_MYERS_CAP` (stack `f_buf`/`b_buf`).
@(private = "file", require_results)
myers_subspan :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	hx, hy: []u64,
	res: ^Sequence_Align,
	sx0, sx1, sy0, sy1: int,
	edit_cap, depth: int,
) -> bool #no_bounds_check {
	nx, ny := sx1 - sx0, sy1 - sy0
	if d.work <= 0 || abs(nx - ny) > edit_cap {
		return false
	}
	if nx == 0 || ny == 0 {
		return true
	}

	rem_stack: [HIGH_FANOUT_CUTOFF]bool
	add_stack: [HIGH_FANOUT_CUTOFF]bool
	rem := rem_stack[:nx] if nx <= HIGH_FANOUT_CUTOFF else make([]bool, nx, d.scratch) or_else nil
	add := add_stack[:ny] if ny <= HIGH_FANOUT_CUTOFF else make([]bool, ny, d.scratch) or_else nil
	if rem == nil || add == nil {
		return false
	}
	if !myers_edits(d, xs[sx0:sx1], ys[sy0:sy1], hx[sx0:sx1], hy[sy0:sy1], rem, add, edit_cap, depth) {
		return false
	}

	i, j := 0, 0
	for i < nx && j < ny {
		if !rem[i] && !add[j] {
			xi, yj := sx0 + i, sy0 + j
			res.pair_y[xi] = yj
			res.pair_x[yj] = xi
			res.exact[yj] = true
			i, j = i + 1, j + 1
		} else if rem[i] {
			i += 1
		} else {
			j += 1
		}
	}
	return true
}

// Invariant: `0 <= x0 < x1 <= len(s.xs)`, `0 <= y0 < y1 <= len(s.ys)`, trimmed ends (`xs[x0] != ys[y0]` and
// `xs[x1 - 1] != ys[y1 - 1]`), `s.from >= most + 1`, and `len(s.forward) == len(s.backward) >= 2 * s.from + 1`.
@(private = "file", require_results)
seq_middle :: proc(s: ^Sequence, x0, x1, y0, y1: int) -> (x, y: int, ok: bool) #no_bounds_check {
	n, m := x1 - x0, y1 - y0
	delta := n - m
	budget := min(s.edit_cap - s.found, n + m)
	if abs(delta) > budget || budget < 2 {
		return 0, 0, false
	}
	odd := delta & 1 != 0
	most := (budget + int(odd)) / 2
	f, b, at := s.forward, s.backward, s.from
	f[at + 1], b[at + 1] = 0, 0
	for d in 0 ..= most {
		if s.d.work <= 0 || s.d.scratch_gate.refused || s.d.too_deep {
			return 0, 0, false
		}
		for k := -d; k <= d; k += 2 {
			u := f[at + k + 1] if k == -d || (k != d && f[at + k - 1] < f[at + k + 1]) else f[at + k - 1] + 1
			v := u - k
			start_u, start_v := u, v
			for u < n && v < m && seq_same(s, x0 + u, y0 + v) {
				u, v = u + 1, v + 1
			}
			if s.d.work <= 0 || s.d.too_deep {
				return 0, 0, false
			}
			f[at + k] = u
			if odd && k >= delta - (d - 1) && k <= delta + (d - 1) && u + b[at + delta - k] >= n {
				return x0 + start_u, y0 + start_v, true
			}
		}
		for k := -d; k <= d; k += 2 {
			u := b[at + k + 1] if k == -d || (k != d && b[at + k - 1] < b[at + k + 1]) else b[at + k - 1] + 1
			v := u - k
			for u < n && v < m && seq_same(s, x1 - 1 - u, y1 - 1 - v) {
				u, v = u + 1, v + 1
			}
			if s.d.work <= 0 || s.d.too_deep {
				return 0, 0, false
			}
			b[at + k] = u
			if !odd && k >= delta - d && k <= delta + d && u + f[at + delta - k] >= n {
				return x1 - u, y1 - v, true
			}
		}
	}
	return 0, 0, false
}

// O(M log M) Patience LIS over `cand_i` (corresponding to sorted `j` positions).
@(private = "file", require_results)
lis_indices :: proc(cand_i: []int, tails, prev_k, out_k: ^[dynamic]int) -> Error #no_bounds_check {
	clear(tails)
	clear(prev_k)
	clear(out_k)
	if len(cand_i) == 0 {
		return nil
	}
	for v, k in cand_i {
		lo, hi := 0, len(tails)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if cand_i[tails[mid]] < v {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		append(prev_k, tails[lo - 1] if lo > 0 else -1) or_return
		if lo == len(tails) {
			append(tails, k) or_return
		} else {
			tails[lo] = k
		}
	}
	for cur := tails[len(tails) - 1]; cur >= 0; cur = prev_k[cur] {
		append(out_k, cur) or_return
	}
	slice.reverse(out_k[:])
	return nil
}

@(private = "file")
init_hist_scratch :: proc(d: ^Differ, hs: ^Hist_Scratch) {
	hs.spans.allocator = d.scratch
	hs.next_x.allocator = d.scratch
	hs.next_y.allocator = d.scratch
	hs.buckets.allocator = d.scratch
	hs.used_slots.allocator = d.scratch
	hs.y_slot.allocator = d.scratch
	hs.cand_p.allocator = d.scratch
	hs.cand_q.allocator = d.scratch
	hs.tails.allocator = d.scratch
	hs.prev_k.allocator = d.scratch
	hs.out_k.allocator = d.scratch
}

// Unified O(F) hash-bucketed Patience/Histogram + O(M log M) LIS alignment.
// When `exact_eq` is true (`ix == nil, iy == nil`), verifies `vals_equal_exact` and delegates <= 64 gaps to Myers;
// when `exact_eq` is false (`lcss`), compares `hx[p] == hy[q]` structure-hashes directly.
@(private = "file", require_results)
histogram_align :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	hx, hy: []u64,
	ix, iy: []int,
	init_x0, init_x1, init_y0, init_y1, depth: int,
	exact_eq: bool,
	res: ^Sequence_Align,
	hs: ^Hist_Scratch,
) -> (ok: bool, err: Error) #no_bounds_check {
	nx_tot := len(xs) if ix == nil else len(ix)
	ny_tot := len(ys) if iy == nil else len(iy)
	if nx_tot > int(max(i32)) || ny_tot > int(max(i32)) {
		return false, nil
	}
	if nx_tot > len(hs.next_x) {
		resize(&hs.next_x, nx_tot) or_return
	}
	if ny_tot > len(hs.next_y) {
		resize(&hs.next_y, ny_tot) or_return
	}
	if ny_tot > len(hs.y_slot) {
		resize(&hs.y_slot, ny_tot) or_return
	}
	clear(&hs.spans)
	append(&hs.spans, Span_Task{x0 = init_x0, x1 = init_x1, y0 = init_y0, y1 = init_y1}) or_return

	map_idx :: #force_inline proc "contextless" (idx_map: []int, p: int) -> int #no_bounds_check {
		return idx_map[p] if idx_map != nil else p
	}
	pair_same :: #force_inline proc(
		d: ^Differ,
		xs, ys: []tape.Node_Index,
		hx, hy: []u64,
		ix, iy: []int,
		p, q, depth: int,
		exact_eq: bool,
	) -> bool #no_bounds_check {
		if exact_eq {
			return elem_same(d, xs, ys, hx, hy, map_idx(ix, p), map_idx(iy, q), depth)
		}
		if d.work <= 0 {
			return false
		}
		d.work -= 1
		return hx[p] == hy[q]
	}
	mark_anchor :: #force_inline proc "contextless" (
		res: ^Sequence_Align,
		ix, iy: []int,
		p, q: int,
		exact_eq: bool,
	) #no_bounds_check {
		xi, yj := map_idx(ix, p), map_idx(iy, q)
		res.pair_y[xi] = yj
		res.pair_x[yj] = xi
		res.exact[yj] = exact_eq
	}

	for len(hs.spans) > 0 {
		if d.scratch_gate.refused {
			return false, .Out_Of_Memory
		}
		if d.work <= 0 || d.too_deep {
			return false, nil
		}
		sp := pop(&hs.spans)
		sx0, sx1, sy0, sy1 := sp.x0, sp.x1, sp.y0, sp.y1
		for sx0 < sx1 && sy0 < sy1 && pair_same(d, xs, ys, hx, hy, ix, iy, sx0, sy0, depth, exact_eq) {
			mark_anchor(res, ix, iy, sx0, sy0, exact_eq)
			sx0, sy0 = sx0 + 1, sy0 + 1
		}
		for sx0 < sx1 && sy0 < sy1 && pair_same(d, xs, ys, hx, hy, ix, iy, sx1 - 1, sy1 - 1, depth, exact_eq) {
			sx1, sy1 = sx1 - 1, sy1 - 1
			mark_anchor(res, ix, iy, sx1, sy1, exact_eq)
		}
		if d.scratch_gate.refused {
			return false, .Out_Of_Memory
		}
		if d.work <= 0 || d.too_deep {
			return false, nil
		}
		nx, ny := sx1 - sx0, sy1 - sy0
		if nx == 0 || ny == 0 {
			continue
		}
		if exact_eq && nx <= HIGH_FANOUT_CUTOFF && ny <= HIGH_FANOUT_CUTOFF {
			if !myers_subspan(d, xs, ys, hx, hy, res, sx0, sx1, sy0, sy1, nx + ny, depth) {
				if d.scratch_gate.refused {
					return false, .Out_Of_Memory
				}
				return false, nil
			}
			continue
		}

		cap_b := next_pow2(2 * nx)
		if cap_b > len(hs.buckets) {
			resize(&hs.buckets, cap_b) or_return
		}
		mem.zero_slice(hs.buckets[:cap_b])
		mask := u64(cap_b - 1)
		clear(&hs.used_slots)

		xs_ptr := rawptr(raw_data(xs))

		for p := sx1 - 1; p >= sx0; p -= 1 {
			h := hx[p]
			node_a := val_node(xs[map_idx(ix, p)]) if exact_eq else Val{}
			slot, found := hash_bucket_probe(d, hs.buckets[:cap_b], mask, h, exact_eq, 0, node_a, depth, get_node_val, xs_ptr) or_return
			if slot < 0 {
				if d.too_deep || d.work <= 0 {
					return false, nil
				}
				continue
			}
			hash_bucket_insert(hs.buckets[:cap_b], hs.next_x[:], slot, found, h, p)
			if !found {
				append(&hs.used_slots, slot) or_return
			}
		}

		for q := sy1 - 1; q >= sy0; q -= 1 {
			hs.y_slot[q] = -1
			h := hy[q]
			node_b := val_node(ys[map_idx(iy, q)]) if exact_eq else Val{}
			slot, found := hash_bucket_probe(d, hs.buckets[:cap_b], mask, h, exact_eq, 1, node_b, depth, get_node_val, xs_ptr) or_return
			if d.too_deep || d.work <= 0 {
				return false, nil
			}
			if found {
				b := &hs.buckets[slot]
				hs.next_y[q] = int(b.first_y)
				b.first_y = i32(q)
				b.count_y += 1
				hs.y_slot[q] = slot
			}
		}

		clear(&hs.cand_p)
		clear(&hs.cand_q)
		for q in sy0 ..< sy1 {
			sl := hs.y_slot[q]
			if sl < 0 {
				continue
			}
			b := &hs.buckets[sl]
			if b.count_x == 1 && b.count_y == 1 {
				append(&hs.cand_p, int(b.first_x)) or_return
				append(&hs.cand_q, q) or_return
			}
		}

		if len(hs.cand_p) > 0 {
			lis_indices(hs.cand_p[:], &hs.tails, &hs.prev_k, &hs.out_k) or_return
			prev_p, prev_q := sx0, sy0
			base := len(hs.spans)
			for k in hs.out_k {
				ap, aq := hs.cand_p[k], hs.cand_q[k]
				mark_anchor(res, ix, iy, ap, aq, exact_eq)
				if prev_p < ap && prev_q < aq {
					append(&hs.spans, Span_Task{x0 = prev_p, x1 = ap, y0 = prev_q, y1 = aq}) or_return
				}
				prev_p, prev_q = ap + 1, aq + 1
			}
			if prev_p < sx1 && prev_q < sy1 {
				append(&hs.spans, Span_Task{x0 = prev_p, x1 = sx1, y0 = prev_q, y1 = sy1}) or_return
			}
			slice.reverse(hs.spans[base:])
			continue
		}

		// Histogram fallback: pick lowest-frequency common bucket (capped recursion depth to prevent O(F^2) splits).
		best_slot := -1
		best_score := max(int)
		best_under_cap := false
		for sl in hs.used_slots {
			b := &hs.buckets[sl]
			if b.count_y == 0 {
				continue
			}
			under := max(b.count_x, b.count_y) <= HISTOGRAM_CAP
			score := int(b.count_x) + int(b.count_y)
			if (under && !best_under_cap) || (under == best_under_cap && score < best_score) {
				best_slot = sl
				best_score = score
				best_under_cap = under
			}
		}
		if best_slot < 0 {
			continue
		}

		bb := &hs.buckets[best_slot]
		best_p0, best_p1, best_q0, best_q1 := 0, 0, 0, 0
		best_len := 0
		extend_hist_run :: #force_inline proc(
			d: ^Differ,
			xs, ys: []tape.Node_Index,
			hx, hy: []u64,
			ix, iy: []int,
			ip, jq, sx0, sx1, sy0, sy1, depth: int,
			exact_eq: bool,
			best_len, best_p0, best_p1, best_q0, best_q1: ^int,
		) #no_bounds_check {
			lp, rp, lq, rq := ip, ip + 1, jq, jq + 1
			for lp > sx0 && lq > sy0 && pair_same(d, xs, ys, hx, hy, ix, iy, lp - 1, lq - 1, depth, exact_eq) {
				lp, lq = lp - 1, lq - 1
			}
			for rp < sx1 && rq < sy1 && pair_same(d, xs, ys, hx, hy, ix, iy, rp, rq, depth, exact_eq) {
				rp, rq = rp + 1, rq + 1
			}
			if rp - lp > best_len^ {
				best_len^ = rp - lp
				best_p0^, best_p1^, best_q0^, best_q1^ = lp, rp, lq, rq
			}
		}
		if i64(bb.count_x) * i64(bb.count_y) <= 256 {
			for ip := int(bb.first_x); ip >= 0; ip = hs.next_x[ip] {
				for jq := int(bb.first_y); jq >= 0; jq = hs.next_y[jq] {
					extend_hist_run(d, xs, ys, hx, hy, ix, iy, ip, jq, sx0, sx1, sy0, sy1, depth, exact_eq, &best_len, &best_p0, &best_p1, &best_q0, &best_q1)
				}
			}
		} else {
			px_arr, py_arr: [16]int
			nx_samp := sample_chain(hs.next_x[:], int(bb.first_x), int(bb.count_x), px_arr[:])
			ny_samp := sample_chain(hs.next_y[:], int(bb.first_y), int(bb.count_y), py_arr[:])
			for a in 0 ..< nx_samp {
				for b in 0 ..< ny_samp {
					extend_hist_run(d, xs, ys, hx, hy, ix, iy, px_arr[a], py_arr[b], sx0, sx1, sy0, sy1, depth, exact_eq, &best_len, &best_p0, &best_p1, &best_q0, &best_q1)
				}
			}
		}
		if d.scratch_gate.refused {
			return false, .Out_Of_Memory
		}
		if d.work <= 0 || d.too_deep {
			return false, nil
		}
		if best_len > 0 {
			for k in 0 ..< best_len {
				mark_anchor(res, ix, iy, best_p0 + k, best_q0 + k, exact_eq)
			}
			if best_len > 2 || sp.hist_depth < MAX_HIST_SPLITS {
				next_hd := 0 if best_len > 2 else sp.hist_depth + 1
				if best_p1 < sx1 && best_q1 < sy1 {
					append(&hs.spans, Span_Task{x0 = best_p1, x1 = sx1, y0 = best_q1, y1 = sy1, hist_depth = next_hd}) or_return
				}
				if sx0 < best_p0 && sy0 < best_q0 {
					append(&hs.spans, Span_Task{x0 = sx0, x1 = best_p0, y0 = sy0, y1 = best_q0, hist_depth = next_hd}) or_return
				}
			}
		}
	}
	return true, nil
}

@(private = "file")
sample_chain :: proc "contextless" (next: []int, first, count: int, out: []int) -> int #no_bounds_check {
	if count <= 0 || len(out) == 0 {
		return 0
	}
	if count <= len(out) {
		n := 0
		for p := first; p >= 0 && n < len(out); p = next[p] {
			out[n] = p
			n += 1
		}
		return n
	}
	step := count / len(out)
	n, idx, target := 0, 0, 0
	for p := first; p >= 0 && n < len(out); p = next[p] {
		if idx == target {
			out[n] = p
			n += 1
			target += step
		}
		idx += 1
	}
	return n
}

@(private = "file")
get_node_val :: proc(ctx: rawptr, i: int) -> Val #no_bounds_check {
	return val_node(([^]tape.Node_Index)(ctx)[i])
}

// Shared open-addressed hash table lookup helper.
// When `exact_eq` is true, verifies `vals_equal_exact`; when false, matches by hash alone.
@(private)
hash_bucket_probe :: proc(
	d: ^Differ,
	buckets: []Hash_Bucket,
	mask: u64,
	h: u64,
	exact_eq: bool,
	$SB: int,
	node_b: Val,
	depth: int,
	get_a: proc(ctx: rawptr, head_idx: int) -> Val,
	ctx: rawptr,
) -> (slot: int, found: bool, err: Error) #no_bounds_check {
	slot = int(h & mask)
	collisions := 0
	for {
		if d.work <= 0 {
			return -1, false, nil
		}
		d.work -= 1
		b := &buckets[slot]
		if b.count_x == 0 {
			return slot, false, nil
		}
		if b.hash == h && b.first_x >= 0 {
			if !exact_eq || vals_equal_exact(d, get_a(ctx, int(b.first_x)), node_b, depth, 0, SB) {
				return slot, true, nil
			}
			if d.scratch_gate.refused {
				return -1, false, .Out_Of_Memory
			}
			if d.too_deep {
				return -1, false, nil
			}
			collisions += 1
			if collisions >= HIST_PROBE_LIMIT {
				return -1, false, nil
			}
		}
		slot = (slot + 1) & int(mask)
	}
}

@(private)
hash_bucket_insert :: #force_inline proc "contextless" (
	buckets: []Hash_Bucket,
	next_x: []int,
	slot: int,
	found: bool,
	h: u64,
	idx: int,
) #no_bounds_check {
	b := &buckets[slot]
	if !found {
		b^ = {hash = h, first_x = i32(idx), first_y = -1, count_x = 1}
		next_x[idx] = -1
	} else {
		next_x[idx] = int(b.first_x)
		b.first_x = i32(idx)
		b.count_x += 1
	}
}

// Pairs non-anchored exact-equal elements (`xs[i] == ys[j]`) across hunks for `.Move` emission.
@(private = "file", require_results)
match_exact_moves :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	hx, hy: []u64,
	depth: int,
	res: ^Sequence_Align,
) -> Error #no_bounds_check {
	unmatched_x, unmatched_y := 0, 0
	for p in res.pair_y {
		if p < 0 {
			unmatched_x += 1
		}
	}
	for p in res.pair_x {
		if p < 0 {
			unmatched_y += 1
		}
	}
	if unmatched_x == 0 || unmatched_y == 0 || len(xs) > int(max(i32)) || len(ys) > int(max(i32)) {
		return nil
	}

	cap_b := next_pow2(2 * unmatched_x)
	buckets := make([]Hash_Bucket, cap_b, d.scratch) or_return
	next_x := make([]int, len(xs), d.scratch) or_return
	mask := u64(cap_b - 1)
	xs_ptr := rawptr(raw_data(xs))

	for i := len(xs) - 1; i >= 0; i -= 1 {
		if res.pair_y[i] >= 0 {
			continue
		}
		slot, found := hash_bucket_probe(d, buckets, mask, hx[i], true, 0, val_node(xs[i]), depth, get_node_val, xs_ptr) or_return
		if slot < 0 || d.too_deep || d.work <= 0 {
			continue
		}
		hash_bucket_insert(buckets, next_x, slot, found, hx[i], i)
	}

	for j in 0 ..< len(ys) {
		if res.pair_x[j] >= 0 {
			continue
		}
		slot, found := hash_bucket_probe(d, buckets, mask, hy[j], true, 1, val_node(ys[j]), depth, get_node_val, xs_ptr) or_return
		if d.too_deep || d.work <= 0 {
			return nil
		}
		if found {
			b := &buckets[slot]
			if b.first_x >= 0 {
				i := int(b.first_x)
				b.first_x = i32(next_x[i])
				res.move_src[i] = j
				res.move_dst[j] = i
			}
		}
	}
	return nil
}

// GumTree 3 Simple Recovery across gaps between exact anchors (`lcse`, `lcss`, `uniqueType`),
// reusing pre-allocated `Gumtree_Scratch` buffers across all gaps.
@(private = "file", require_results)
gumtree_recover :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	depth: int,
	for_patch: bool,
	res: ^Sequence_Align,
	gt: ^Gumtree_Scratch,
) -> Error #no_bounds_check {
	gt.rem_x.allocator = d.scratch
	gt.rem_y.allocator = d.scratch
	gt.sh_x.allocator = d.scratch
	gt.sh_y.allocator = d.scratch
	gt.sigs.allocator = d.scratch
	gt.all_sigs.allocator = d.scratch
	gt.deg_x.allocator = d.scratch
	gt.inv_buckets.allocator = d.scratch
	gt.inv_nodes.allocator = d.scratch
	gt.best_y.allocator = d.scratch
	gt.best_x.allocator = d.scratch
	gt.stamp.allocator = d.scratch
	gt.counts.allocator = d.scratch
	gt.touched.allocator = d.scratch

	i, j := 0, 0
	for i < len(xs) || j < len(ys) {
		if i < len(xs) && j < len(ys) && res.pair_y[i] == j && res.pair_x[j] == i {
			i, j = i + 1, j + 1
			continue
		}
		lo_i, lo_j := i, j
		for i < len(xs) && res.pair_y[i] < 0 {
			i += 1
		}
		for j < len(ys) && res.pair_x[j] < 0 {
			j += 1
		}
		clear(&gt.rem_x)
		clear(&gt.rem_y)
		for xi in lo_i ..< i {
			if !for_patch || res.move_src[xi] < 0 {
				append(&gt.rem_x, xi) or_return
			}
		}
		for yj in lo_j ..< j {
			if !for_patch || res.move_dst[yj] < 0 {
				append(&gt.rem_y, yj) or_return
			}
		}
		if len(gt.rem_x) > 0 && len(gt.rem_y) > 0 {
			recover_gap(d, xs, ys, gt.rem_x[:], gt.rem_y[:], depth, res, gt) or_return
			if d.scratch_gate.refused || d.too_deep || d.work <= 0 {
				return nil
			}
		}
	}
	return nil
}

@(private = "file", require_results)
recover_gap :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	rem_x, rem_y: []int,
	depth: int,
	res: ^Sequence_Align,
	gt: ^Gumtree_Scratch,
) -> Error #no_bounds_check {
	nx_c, ny_c := 0, 0
	for xi in rem_x {
		k := d.docs[0].nodes[xs[xi]].kind
		if k == .Object || k == .Array {
			nx_c += 1
		}
	}
	for yj in rem_y {
		k := d.docs[1].nodes[ys[yj]].kind
		if k == .Object || k == .Array {
			ny_c += 1
		}
	}

	if nx_c >= 1 && ny_c >= 1 && (nx_c >= 2 || ny_c >= 2) && depth + 1 < d.opts.max_depth {
		recover_lcse(d, xs, ys, rem_x, rem_y, depth, res, gt) or_return
		if d.scratch_gate.refused || d.too_deep || d.work <= 0 {
			return nil
		}
	}

	// Run `lcss` only when containers are present; scalar-only gaps fall straight to `uniqueType`.
	for pass in 0 ..< 2 {
		if pass == 0 && nx_c == 0 && ny_c == 0 {
			continue
		}
		p, q := 0, 0
		for p < len(rem_x) || q < len(rem_y) {
			if p < len(rem_x) && q < len(rem_y) && res.pair_y[rem_x[p]] == rem_y[q] && res.pair_x[rem_y[q]] == rem_x[p] {
				p, q = p + 1, q + 1
				continue
			}
			lo_p, lo_q := p, q
			for p < len(rem_x) && res.pair_y[rem_x[p]] < 0 {
				p += 1
			}
			for q < len(rem_y) && res.pair_x[rem_y[q]] < 0 {
				q += 1
			}
			if p > lo_p && q > lo_q {
				if pass == 0 {
					recover_lcss(d, xs, ys, rem_x[lo_p:p], rem_y[lo_q:q], depth, res, gt) or_return
				} else {
					recover_unique_type(d, xs, ys, rem_x[lo_p:p], rem_y[lo_q:q], res, &gt.hist) or_return
				}
				if d.scratch_gate.refused || d.too_deep || d.work <= 0 {
					return nil
				}
			}
		}
	}
	return nil
}

// Collects up to `LCSE_CHILD_CAP` unique child signature hashes for a container node
// (mixing per-node occurrence count so multiset overlap never inflates Dice past 1.0).
@(private = "file", require_results)
collect_child_sigs :: proc(
	d: ^Differ,
	side: int,
	node: tape.Node_Index,
	depth: int,
	out: ^[dynamic]u64,
) -> Error #no_bounds_check {
	clear(out)
	doc := d.docs[side]
	k := doc.nodes[node].kind
	if k != .Object && k != .Array {
		return nil
	}
	c, p := tape.children(d.readers[side], node, d.scratch) or_return
	if p != .Found {
		return nil
	}
	defer tape.destroy_children(&c)

	grouped := is_grouped(doc)
	plain_doc := .Held not_in doc.flags
	is_obj := k == .Object
	dups := tape.Duplicates.First if (is_obj && grouped) else tape.Duplicates.Default
	raw_sigs: [LCSE_CHILD_CAP]u64 = ---
	raw_n := 0

	for raw_n < LCSE_CHILD_CAP {
		kn, vn, np := tape.next_child(d.readers[side], &c, dups)
		if np != .Found {
			break
		}
		if d.work <= 0 {
			break
		}
		d.work -= 1

		kh := u64(0x517CC1B727220A95) ~ d.opts.seed
		if is_obj {
			mk, mok := member_key_hash(d, side, c, kn, grouped, plain_doc)
			if d.scratch_gate.refused {
				return .Out_Of_Memory
			}
			if mok {
				kh = mk
			}
		}

		vh := d.hashes[side][vn]
		if vh == 0 {
			vh = hash_node(d, side, vn, depth + 1)
			if d.scratch_gate.refused {
				return .Out_Of_Memory
			}
			if d.too_deep {
				return nil
			}
		}
		base := spell.mix64(kh ~ vh)
		occ := u64(0)
		for prev_i in 0 ..< raw_n {
			if raw_sigs[prev_i] == base {
				occ += 1
			}
		}
		raw_sigs[raw_n] = base
		raw_n += 1
		sig := base if occ == 0 else spell.mix64(base ~ occ)
		if sig == 0 {
			sig = 1
		}
		append(out, sig) or_return
	}
	return nil
}

@(private = "file")
better_candidate :: proc "contextless" (shared, deg_sum: int, pos_err: i64, cur: Best_Match) -> bool {
	if cur.partner < 0 {
		return true
	}
	lhs := u64(shared) * u64(cur.deg_sum)
	rhs := u64(cur.shared) * u64(deg_sum)
	if lhs != rhs {
		return lhs > rhs
	}
	return pos_err < cur.pos_err
}

// `lcse`: inverted child-hash index + Dice score + stable mutual-best symmetry + O(M log M) LIS.
@(private = "file", require_results)
recover_lcse :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	rem_x, rem_y: []int,
	depth: int,
	res: ^Sequence_Align,
	gt: ^Gumtree_Scratch,
) -> Error #no_bounds_check {
	nx, ny := len(rem_x), len(rem_y)
	if nx > len(gt.deg_x) {
		resize(&gt.deg_x, nx) or_return
	}
	mem.zero_slice(gt.deg_x[:nx])
	clear(&gt.all_sigs)

	for xi, p in rem_x {
		x := xs[xi]
		k := d.docs[0].nodes[x].kind
		if k != .Object && k != .Array {
			continue
		}
		collect_child_sigs(d, 0, x, depth, &gt.sigs) or_return
		if d.too_deep || d.work <= 0 {
			return nil
		}
		gt.deg_x[p] = len(gt.sigs)
		for sig in gt.sigs {
			append(&gt.all_sigs, Sig_Pair{elem_p = p, hash = sig}) or_return
		}
	}
	if len(gt.all_sigs) == 0 {
		return nil
	}

	inv_cap := next_pow2(max(32, 2 * len(gt.all_sigs)))
	if inv_cap > len(gt.inv_buckets) {
		resize(&gt.inv_buckets, inv_cap) or_return
	}
	mem.zero_slice(gt.inv_buckets[:inv_cap])
	clear(&gt.inv_nodes)
	inv_mask := u64(inv_cap - 1)

	for sp in gt.all_sigs {
		slot := int(sp.hash & inv_mask)
		for {
			b := &gt.inv_buckets[slot]
			if b.hash == 0 {
				b.hash = sp.hash
				b.head = len(gt.inv_nodes)
				b.count = 1
				append(&gt.inv_nodes, Inv_Node{elem_p = sp.elem_p, next = -1}) or_return
				break
			}
			if b.hash == sp.hash {
				if !b.capped {
					if b.count >= LCSE_BUCKET_CAP {
						b.capped = true
					} else if gt.inv_nodes[b.head].elem_p != sp.elem_p {
						idx := len(gt.inv_nodes)
						append(&gt.inv_nodes, Inv_Node{elem_p = sp.elem_p, next = b.head}) or_return
						b.head = idx
						b.count += 1
					}
				}
				break
			}
			slot = (slot + 1) & int(inv_mask)
		}
	}

	if nx > len(gt.best_y) {
		resize(&gt.best_y, nx) or_return
	}
	if ny > len(gt.best_x) {
		resize(&gt.best_x, ny) or_return
	}
	if nx > len(gt.stamp) {
		resize(&gt.stamp, nx) or_return
		resize(&gt.counts, nx) or_return
	}
	mem.zero_slice(gt.stamp[:nx])
	for p in 0 ..< nx {
		gt.best_y[p] = {partner = -1}
	}
	for q in 0 ..< ny {
		gt.best_x[q] = {partner = -1}
	}

	for yj, q in rem_y {
		y := ys[yj]
		k := d.docs[1].nodes[y].kind
		if k != .Object && k != .Array {
			continue
		}
		collect_child_sigs(d, 1, y, depth, &gt.sigs) or_return
		if d.too_deep || d.work <= 0 {
			return nil
		}
		deg_y := len(gt.sigs)
		if deg_y == 0 {
			continue
		}
		clear(&gt.touched)
		mark := q + 1
		for sig in gt.sigs {
			slot := int(sig & inv_mask)
			for {
				if d.work <= 0 {
					return nil
				}
				d.work -= 1
				b := &gt.inv_buckets[slot]
				if b.hash == 0 {
					break
				}
				if b.hash == sig {
					if !b.capped {
						for ni := b.head; ni >= 0; ni = gt.inv_nodes[ni].next {
							p := gt.inv_nodes[ni].elem_p
							if gt.stamp[p] != mark {
								gt.stamp[p] = mark
								gt.counts[p] = 1
								append(&gt.touched, p) or_return
							} else {
								gt.counts[p] += 1
							}
						}
					}
					break
				}
				slot = (slot + 1) & int(inv_mask)
			}
		}
		for p in gt.touched {
			sh := gt.counts[p]
			dsum := gt.deg_x[p] + deg_y
			if 6 * sh < dsum {
				continue
			}
			perr := abs(i64(p) * i64(ny) - i64(q) * i64(nx))
			if better_candidate(sh, dsum, perr, gt.best_x[q]) {
				gt.best_x[q] = {partner = p, shared = sh, deg_sum = dsum, pos_err = perr}
			}
			if better_candidate(sh, dsum, perr, gt.best_y[p]) {
				gt.best_y[p] = {partner = q, shared = sh, deg_sum = dsum, pos_err = perr}
			}
		}
	}

	hs := &gt.hist
	clear(&hs.cand_p)
	clear(&hs.cand_q)
	for q in 0 ..< ny {
		p := gt.best_x[q].partner
		if p >= 0 && gt.best_y[p].partner == q {
			append(&hs.cand_p, p) or_return
			append(&hs.cand_q, q) or_return
		}
	}
	if len(hs.cand_p) == 0 {
		return nil
	}

	lis_indices(hs.cand_p[:], &hs.tails, &hs.prev_k, &hs.out_k) or_return
	for k in hs.out_k {
		xi, yj := rem_x[hs.cand_p[k]], rem_y[hs.cand_q[k]]
		res.pair_y[xi] = yj
		res.pair_x[yj] = xi
		res.exact[yj] = false
	}
	return nil
}

// Shallow structure-hash for GumTree `lcss` (container kind + member keys / element classes).
@(private = "file", require_results)
struct_hash :: proc(d: ^Differ, side: int, node: tape.Node_Index) -> u64 #no_bounds_check {
	doc := d.docs[side]
	cls := class_of(doc, node)
	if cls != .Object && cls != .Array {
		h := spell.mix64(u64(cls) ~ d.opts.seed ~ 0x9E3779B97F4A7C15)
		return h if h != 0 else 1
	}
	c, p, err := tape.children(d.readers[side], node, d.scratch)
	if err != nil || p != .Found {
		h := spell.mix64(u64(cls) ~ d.opts.seed)
		return h if h != 0 else 1
	}
	defer tape.destroy_children(&c)

	is_obj := cls == .Object
	acc := (HASH_SEED_OBJ if is_obj else HASH_SEED_ARR) ~ d.opts.seed
	grouped := is_grouped(doc)
	plain_doc := .Held not_in doc.flags
	dups := tape.Duplicates.First if (is_obj && grouped) else tape.Duplicates.Default
	count := 0
	for count < LCSE_CHILD_CAP {
		if d.work <= 0 {
			break
		}
		d.work -= 1
		kn, vn, np := tape.next_child(d.readers[side], &c, dups)
		if np != .Found {
			break
		}
		if is_obj {
			kh, mok := member_key_hash(d, side, c, kn, grouped, plain_doc)
			if d.scratch_gate.refused {
				return 1
			}
			if !mok {
				kh = 1
			}
			acc += spell.mix64(kh ~ u64(class_of(doc, vn)))
		} else {
			acc = spell.mix64(acc ~ u64(class_of(doc, vn)))
		}
		count += 1
	}
	h := spell.mix64(acc ~ u64(min(count, 4)))
	return h if h != 0 else 1
}

@(private = "file", require_results)
recover_lcss :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	rem_x, rem_y: []int,
	depth: int,
	res: ^Sequence_Align,
	gt: ^Gumtree_Scratch,
) -> Error #no_bounds_check {
	nx, ny := len(rem_x), len(rem_y)
	if nx > len(gt.sh_x) {
		resize(&gt.sh_x, nx) or_return
	}
	if ny > len(gt.sh_y) {
		resize(&gt.sh_y, ny) or_return
	}
	for xi, p in rem_x {
		if d.work <= 0 {
			return nil
		}
		gt.sh_x[p] = struct_hash(d, 0, xs[xi])
		if d.scratch_gate.refused {
			return .Out_Of_Memory
		}
	}
	for yj, q in rem_y {
		if d.work <= 0 {
			return nil
		}
		gt.sh_y[q] = struct_hash(d, 1, ys[yj])
		if d.scratch_gate.refused {
			return .Out_Of_Memory
		}
	}
	_ = histogram_align(d, xs, ys, gt.sh_x[:nx], gt.sh_y[:ny], rem_x, rem_y, 0, nx, 0, ny, depth, false, res, &gt.hist) or_return
	return nil
}

// `uniqueType`: matches elements whose `Class` occurs once in `rem_x` and once in `rem_y`, preserving order via `lis_indices`.
@(private = "file", require_results)
recover_unique_type :: proc(
	d: ^Differ,
	xs, ys: []tape.Node_Index,
	rem_x, rem_y: []int,
	res: ^Sequence_Align,
	hs: ^Hist_Scratch,
) -> Error #no_bounds_check {
	cnt_x, cnt_y: [Class]int
	idx_x: [Class]int
	for xi, p in rem_x {
		cls := class_of(d.docs[0], xs[xi])
		cnt_x[cls] += 1
		idx_x[cls] = p
	}
	for yj in rem_y {
		cls := class_of(d.docs[1], ys[yj])
		cnt_y[cls] += 1
	}

	clear(&hs.cand_p)
	clear(&hs.cand_q)
	for yj, q in rem_y {
		cls := class_of(d.docs[1], ys[yj])
		if cnt_x[cls] == 1 && cnt_y[cls] == 1 {
			append(&hs.cand_p, idx_x[cls]) or_return
			append(&hs.cand_q, q) or_return
		}
	}
	if len(hs.cand_p) == 0 {
		return nil
	}
	lis_indices(hs.cand_p[:], &hs.tails, &hs.prev_k, &hs.out_k) or_return
	for k in hs.out_k {
		xi, yj := rem_x[hs.cand_p[k]], rem_y[hs.cand_q[k]]
		res.pair_y[xi] = yj
		res.pair_x[yj] = xi
		res.exact[yj] = false
	}
	return nil
}

// Aligns elements of array `arr_a` in `a` with array `arr_b` in `b`.
// Returns newly allocated `pair_b` (len of `arr_a`: paired index in `arr_b` or `-1`) and
// `pair_a` (len of `arr_b`: paired index in `arr_a` or `-1`), allocated with `allocator`.
// When `key_member` is non-empty, pairs elements by matching decoded `key_member` values.
@(require_results)
// Aligns array `arr_a` in `p.d.docs[0]` with array `arr_b` in `p.d.docs[1]`, reusing `p`'s memoized
// node hashes and document indexes. Returns `ok = false` when alignment hits work/edit/depth limits.
pair_align_arrays :: proc(
	p: ^Pair,
	arr_a, arr_b: tape.Node_Index,
	allocator := context.allocator,
) -> (pair_b: []int, pair_a: []int, ok: bool, err: Error) #no_bounds_check {
	if p == nil || !p.ready {
		return nil, nil, false, nil
	}
	a, b := p.d.docs[0], p.d.docs[1]
	if uint(arr_a) >= uint(len(a.nodes)) || uint(arr_b) >= uint(len(b.nodes)) {
		return nil, nil, false, nil
	}
	p.d.work = MAX_WORK
	p.d.too_deep = false
	pair_ensure_hashes(p) or_return

	xs := val_elements(&p.d, 0, val_node(arr_a)) or_return
	ys := val_elements(&p.d, 1, val_node(arr_b)) or_return
	na, nb := len(xs), len(ys)
	pair_b = make([]int, na, allocator) or_return
	pair_a, err = make([]int, nb, allocator)
	if err != nil {
		delete(pair_b, allocator)
		return nil, nil, false, err
	}
	for i in 0 ..< na {
		pair_b[i] = -1
	}
	for j in 0 ..< nb {
		pair_a[j] = -1
	}
	defer if err != nil || !ok {
		delete(pair_b, allocator)
		delete(pair_a, allocator)
		pair_b, pair_a = nil, nil
	}
	if na == 0 || nb == 0 {
		return pair_b, pair_a, true, nil
	}
	rem_buf: [HIGH_FANOUT_CUTOFF]bool
	add_buf: [HIGH_FANOUT_CUTOFF]bool
	removed, added, seq, has_seq, seq_ok := sequence_edits(&p.d, xs, ys, 0, rem_buf[:], add_buf[:]) or_return
	if !seq_ok || p.d.too_deep {
		return nil, nil, false, nil
	}
	if has_seq {
		for i in 0 ..< na {
			j := seq.pair_y[i]
			if j >= 0 && j < nb && seq.pair_x[j] == i {
				pair_b[i] = j
				pair_a[j] = i
			}
		}
	} else {
		i, j := 0, 0
		for i < na && j < nb {
			for i < na && removed[i] {
				i += 1
			}
			for j < nb && added[j] {
				j += 1
			}
			if i < na && j < nb {
				pair_b[i] = j
				pair_a[j] = i
				i += 1
				j += 1
			}
		}
	}
	return pair_b, pair_a, true, nil
}

@(require_results)
align_arrays :: proc(
	a, b: ^tape.Document,
	arr_a, arr_b: tape.Node_Index,
	opts := Options{},
	allocator := context.allocator,
) -> (pair_b: []int, pair_a: []int, ok: bool, err: Error) {
	if a == nil || b == nil || uint(arr_a) >= uint(len(a.nodes)) || uint(arr_b) >= uint(len(b.nodes)) {
		return nil, nil, false, nil
	}
	p: Pair
	pair_init(&p, a, b, opts, allocator) or_return
	defer pair_destroy(&p)
	return pair_align_arrays(&p, arr_a, arr_b, allocator)
}
