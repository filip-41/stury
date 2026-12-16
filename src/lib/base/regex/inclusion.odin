package regex

// Bounded product-DFA language inclusion (`L(A_conj) ⊆ L(B)` via `L(A_1 ∩ ... ∩ A_k ∩ ¬B) == ∅`).
// Reuses `compile(..., .Ecma, ..., automaton = true)` and searches the finite product automaton
// by BFS under strict state and conjunct caps, returning the shortest counterexample witness on
// `.Not_Included` and falling back cleanly to `.Unknown` on backreferences, lookarounds,
// word/search boundaries, unsupported ops, syntax/OOM failures, or state/conjunct cap overflow.

import "core:mem"
import "core:slice"
import "core:unicode/utf8"

DFA_INCLUSION_MAX_STATES :: 4096
DFA_INCLUSION_MAX_CONJUNCTS :: 16
@(private = "file")
DFA_INCLUSION_HASH_BUCKETS :: 8192

Inclusion :: enum u8 {
	Unknown,
	Included,
	Not_Included,
}

@(private = "file", require_results)
dfa_inclusion_supported :: proc "contextless" (re: ^Regex) -> bool {
	if re.dfa == nil || re.dfa.lazy != nil || re.counting != nil || re.calls_or_limits {
		return false
	}
	for ins in re.insts {
		#partial switch ins.op {
		case .Look, .Backref, .Cond, .Linebreak, .Grapheme, .Call, .Return,
		     .Mem_Start, .Mem_End, .Limit_Save, .Limit_Cut, .Limit_Restore, .Limit_Clear, .Char_Fold:
			return false
		case .Assert:
			#partial switch Assert_Kind(ins.a) {
			case .Begin_Buf, .End_Buf, .Semi_End_Buf, .Begin_Line, .End_Line:
			case:
				return false
			}
		}
	}
	return true
}

@(private = "file", require_results)
dfa_dead_row :: #force_inline proc "contextless" (d: ^Dfa) -> uintptr {
	return uintptr(d.table)
}

@(private = "file", require_results)
dfa_matched_row :: #force_inline proc "contextless" (d: ^Dfa) -> uintptr {
	return uintptr(d.table) + uintptr(MATCHED * d.stride) * size_of(uintptr)
}

@(private = "file", require_results)
dfa_step_sym :: #force_inline proc "contextless" (d: ^Dfa, st: uintptr, sym: u8) -> uintptr {
	if st <= dfa_matched_row(d) {
		return st
	}
	return (^uintptr)(st + uintptr(sym) * size_of(uintptr))^
}

@(private = "file", require_results)
dfa_step_final_nl :: #force_inline proc "contextless" (d: ^Dfa, st: uintptr) -> uintptr {
	if st <= dfa_matched_row(d) {
		return st
	}
	return (^uintptr)(st + uintptr(d.stride - 2) * size_of(uintptr))^
}

@(private = "file", require_results)
dfa_accepts_eoi :: #force_inline proc "contextless" (d: ^Dfa, st: uintptr) -> bool {
	matched := dfa_matched_row(d)
	if st == matched {
		return true
	}
	if st < matched {
		return false
	}
	return (^uintptr)(st + uintptr(d.stride - 1) * size_of(uintptr))^ == matched
}

@(private = "file")
Inc_Edge :: struct {
	rep:  rune,
	syms: [DFA_INCLUSION_MAX_CONJUNCTS + 1]u8,
}

@(private = "file", require_results)
tuple_hash :: proc "contextless" (tup: []u8) -> u64 {
	h := u64(14695981039346656037)
	for b in tup {
		h = (h ~ u64(b)) * 1099511628211
	}
	return h
}

@(private = "file", require_results)
state_hash :: proc "contextless" (st: []uintptr) -> u64 {
	h := u64(14695981039346656037)
	for v in st {
		h = (h ~ u64(v)) * 1099511628211
	}
	return h
}

@(private = "file")
append_unique_edge :: proc(
	edges: ^[dynamic]Inc_Edge,
	heads: []i32,
	next_idx: ^[dynamic]i32,
	tup: []u8,
	rep: rune,
	k: int,
) -> bool {
	if len(heads) == 0 { return false }
	bucket := int(tuple_hash(tup[:k]) & u64(len(heads) - 1))
	for cur := heads[bucket]; cur >= 0; cur = next_idx[cur] {
		if slice.equal(edges[cur].syms[:k], tup[:k]) {
			return true
		}
	}
	idx := i32(len(edges))
	edge := Inc_Edge{rep = rep}
	copy(edge.syms[:k], tup[:k])
	if _, eerr := append(edges, edge); eerr != nil {
		return false
	}
	if _, nerr := append(next_idx, heads[bucket]); nerr != nil {
		pop(edges)
		return false
	}
	heads[bucket] = idx
	return len(edges) == int(idx) + 1
}

@(private = "file", require_results)
build_product_edges :: proc(dfas: []^Dfa, k: int) -> ([]Inc_Edge, bool) {
	edges, edges_err := make([dynamic]Inc_Edge, 0, 64)
	if edges_err != nil { return nil, false }
	heads, heads_err := make([]i32, DFA_INCLUSION_HASH_BUCKETS)
	if heads_err != nil || len(heads) != DFA_INCLUSION_HASH_BUCKETS { return nil, false }
	slice.fill(heads, i32(-1))
	next_idx, next_err := make([dynamic]i32, 0, 64)
	if next_err != nil { return nil, false }

	tup: [DFA_INCLUSION_MAX_CONJUNCTS + 1]u8 = ---

	// Try printable ASCII characters before control bytes so counterexample witnesses read cleanly.
	try_ascii_range :: proc(
		edges: ^[dynamic]Inc_Edge,
		heads: []i32,
		next_idx: ^[dynamic]i32,
		dfas: []^Dfa,
		tup: []u8,
		k: int,
		lo, hi: u8,
	) -> bool {
		for b := lo; b <= hi; b += 1 {
			for i in 0 ..< k {
				tup[i] = dfas[i].ascii[b]
			}
			if !append_unique_edge(edges, heads, next_idx, tup, rune(b), k) {
				return false
			}
			if b == hi { break }
		}
		return true
	}

	if !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, 'a', 'z') ||
	   !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, '0', '9') ||
	   !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, 'A', 'Z') ||
	   !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, ' ', '/') ||
	   !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, ':', '@') ||
	   !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, '[', '`') ||
	   !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, '{', '~') ||
	   !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, 0, 31) ||
	   !try_ascii_range(&edges, heads, &next_idx, dfas, tup[:], k, 127, 127) {
		return nil, false
	}

	// Refine non-ASCII rune partitions from `Dfa.bounds`.
	cuts, cuts_err := make([dynamic]rune, 0, 32)
	if cuts_err != nil { return nil, false }
	for d in dfas {
		if len(d.bounds) == 0 {
			return nil, false
		}
		for b in d.bounds {
			if _, berr := append(&cuts, b); berr != nil {
				return nil, false
			}
		}
	}
	slice.sort(cuts[:])
	uniq_n := 0
	for c in cuts {
		if c < 0x80 || c > utf8.MAX_RUNE { continue }
		if uniq_n == 0 || cuts[uniq_n - 1] != c {
			cuts[uniq_n] = c
			uniq_n += 1
		}
	}
	if resize(&cuts, uniq_n) != nil { return nil, false }
	if len(cuts) == 0 || cuts[0] > 0x80 {
		if _, ierr := inject_at(&cuts, 0, rune(0x80)); ierr != nil {
			return nil, false
		}
	}

	for i in 0 ..< len(cuts) {
		lo := cuts[i]
		hi := (cuts[i + 1] - 1) if i + 1 < len(cuts) else utf8.MAX_RUNE
		if hi < lo { continue }
		rep: rune
		if lo <= 0x00E9 && 0x00E9 <= hi {
			rep = 0x00E9
		} else if lo < 0xD800 || lo > 0xDFFF {
			rep = lo
		} else if 0xE000 <= hi {
			rep = 0xE000
		} else {
			continue
		}
		for idx in 0 ..< k {
			tup[idx] = rune_symbol(dfas[idx], rep)
		}
		if !append_unique_edge(&edges, heads, &next_idx, tup[:], rep, k) {
			return nil, false
		}
	}

	return edges[:], true
}

// Answers whether every string matching all `a_patterns` also matches `b_pattern` (`Syntax.Ecma`).
// Clones any counterexample witness with `witness_alloc`; temporary DFAs and BFS tables live in
// a local `Scratch_Arena` backed by `scratch` and are freed before returning.
@(require_results)
conjunction_included :: proc(
	a_patterns: []string,
	b_pattern: string,
	witness_alloc, scratch: mem.Allocator,
	max_product_states := DFA_INCLUSION_MAX_STATES,
) -> (
	res: Inclusion,
	witness: string,
	has_witness: bool,
) {
	if len(a_patterns) == 0 || len(a_patterns) > DFA_INCLUSION_MAX_CONJUNCTS || max_product_states <= 0 || scratch.procedure == nil {
		return .Unknown, "", false
	}
	if len(a_patterns) == 1 && a_patterns[0] == b_pattern {
		return .Included, "", false
	}

	initial: [4096]byte = ---
	arena: Scratch_Arena
	scratch_arena_init(&arena, scratch, block_size = 8192, initial = initial[:])
	defer scratch_arena_destroy(&arena)
	tmp := scratch_arena_allocator(&arena)

	n_a := len(a_patterns)
	k := n_a + 1
	dfas, derr := make([]^Dfa, k, tmp)
	if derr != nil {
		return .Unknown, "", false
	}

	compile_supported :: proc(pat: string, a: mem.Allocator) -> (^Dfa, bool) {
		re, cerr := compile(pat, .Ecma, {}, a, a, automaton = true)
		if cerr.kind != .None || !dfa_inclusion_supported(&re) {
			return nil, false
		}
		return re.dfa, true
	}

	for pat, i in a_patterns {
		d, ok := compile_supported(pat, tmp)
		if !ok { return .Unknown, "", false }
		dfas[i] = d
	}
	db, bok := compile_supported(b_pattern, tmp)
	if !bok {
		return .Unknown, "", false
	}
	dfas[n_a] = db

	context.allocator = tmp
	edges, edges_ok := build_product_edges(dfas, k)
	if !edges_ok {
		return .Unknown, "", false
	}

	cap_states := min(max_product_states, DFA_INCLUSION_MAX_STATES)
	states, st_err := make([]uintptr, cap_states * k)
	parent, pr_err := make([]i32, cap_states)
	edge_r, er_err := make([]rune, cap_states)
	next_in_bucket, nb_err := make([]i32, cap_states)
	heads, hd_err := make([]i32, DFA_INCLUSION_HASH_BUCKETS)
	if st_err != nil || pr_err != nil || er_err != nil || nb_err != nil || hd_err != nil ||
	   len(states) == 0 || len(parent) == 0 || len(edge_r) == 0 || len(next_in_bucket) == 0 || len(heads) == 0 {
		return .Unknown, "", false
	}
	slice.fill(heads, i32(-1))

	// Seed root product state `q0` at `EDGE` before index 0.
	root := states[0:k]
	for i in 0 ..< k {
		st := dfas[i].starts[EDGE]
		if i < n_a && st == dfa_dead_row(dfas[i]) {
			return .Included, "", false
		}
		if i == n_a && st == dfa_matched_row(dfas[i]) {
			return .Included, "", false
		}
		root[i] = st
	}
	parent[0] = -1
	edge_r[0] = 0
	rb := int(state_hash(root) & u64(DFA_INCLUSION_HASH_BUCKETS - 1))
	next_in_bucket[0] = heads[rb]
	heads[rb] = 0
	n_states := 1

	build_witness :: proc(
		parent: []i32,
		edge_r: []rune,
		qid: i32,
		trailing_nl: bool,
		witness_alloc, scratch: mem.Allocator,
	) -> (string, bool) {
		if witness_alloc.procedure == nil || scratch.procedure == nil {
			return "", false
		}
		runes, rerr := make([dynamic]rune, 0, 16, scratch)
		if rerr != nil {
			return "", false
		}
		for cur := qid; cur > 0 && parent[cur] >= 0; cur = parent[cur] {
			if _, aerr := append(&runes, edge_r[cur]); aerr != nil {
				return "", false
			}
		}
		total := 1 if trailing_nl else 0
		for i := len(runes) - 1; i >= 0; i -= 1 {
			_, w := utf8.encode_rune(runes[i])
			total += w
		}
		if total == 0 {
			return "", true
		}
		buf, berr := mem.alloc_bytes(total, 1, witness_alloc)
		if berr != nil || len(buf) != total {
			if len(buf) > 0 { mem.free_bytes(buf, witness_alloc) }
			return "", false
		}
		pos := 0
		for i := len(runes) - 1; i >= 0; i -= 1 {
			enc, w := utf8.encode_rune(runes[i])
			copy(buf[pos:], enc[:w])
			pos += w
		}
		if trailing_nl {
			buf[pos] = '\n'
		}
		return string(buf), true
	}

	cand: [DFA_INCLUSION_MAX_CONJUNCTS + 1]uintptr = ---
	for head_q := 0; head_q < n_states; head_q += 1 {
		q := states[head_q * k : (head_q + 1) * k]

		// 1. Check witness at EOI without trailing newline.
		all_a := true
		for i in 0 ..< n_a {
			if !dfa_accepts_eoi(dfas[i], q[i]) {
				all_a = false
				break
			}
		}
		if all_a && !dfa_accepts_eoi(dfas[n_a], q[n_a]) {
			w, ok := build_witness(parent, edge_r, i32(head_q), false, witness_alloc, tmp)
			return .Not_Included, w, ok
		}

		// 2. Check witness with trailing `\n` (`FINAL` column at `stride - 2`).
		nl_a := true
		for i in 0 ..< n_a {
			if !dfa_accepts_eoi(dfas[i], dfa_step_final_nl(dfas[i], q[i])) {
				nl_a = false
				break
			}
		}
		if nl_a && !dfa_accepts_eoi(dfas[n_a], dfa_step_final_nl(dfas[n_a], q[n_a])) {
			w, ok := build_witness(parent, edge_r, i32(head_q), true, witness_alloc, tmp)
			return .Not_Included, w, ok
		}

		// 3. Expand interior character transitions.
		for edge in edges {
			pruned := false
			for i in 0 ..< k {
				nxt := dfa_step_sym(dfas[i], q[i], edge.syms[i])
				if (i < n_a && nxt == dfa_dead_row(dfas[i])) || (i == n_a && nxt == dfa_matched_row(dfas[i])) {
					pruned = true
					break
				}
				cand[i] = nxt
			}
			if pruned { continue }

			cslice := cand[:k]
			b := int(state_hash(cslice) & u64(DFA_INCLUSION_HASH_BUCKETS - 1))
			seen := false
			for cur := heads[b]; cur >= 0; cur = next_in_bucket[cur] {
				if slice.equal(states[int(cur) * k : (int(cur) + 1) * k], cslice) {
					seen = true
					break
				}
			}
			if seen { continue }

			if n_states >= cap_states {
				return .Unknown, "", false
			}
			copy(states[n_states * k : (n_states + 1) * k], cslice)
			parent[n_states] = i32(head_q)
			edge_r[n_states] = edge.rep
			next_in_bucket[n_states] = heads[b]
			heads[b] = i32(n_states)
			n_states += 1
		}
	}

	return .Included, "", false
}
