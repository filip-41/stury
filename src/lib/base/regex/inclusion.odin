package regex

// Bounded product-DFA language inclusion (`L(A_conj) ⊆ L(B)` via `L(A_1 ∩ ... ∩ A_k ∩ ¬B) == ∅`).
// Reuses `compile(..., .Ecma, ..., automaton = true)` and searches the finite product automaton
// by BFS under strict state and conjunct caps, returning the shortest counterexample witness on
// `.Not_Included` and falling back cleanly to `.Unknown` on backreferences, lookarounds,
// word/search boundaries, unsupported ops, syntax/OOM failures, or state/conjunct cap overflow.

import "core:mem"
import "core:slice"
import "core:unicode/utf8"
import base_sort "stury:lib/base/sort"

@(private = "file")
DFA_INCLUSION_MAX_STATES :: 4096
@(private = "file")
DFA_INCLUSION_MAX_CONJUNCTS :: 16
@(private = "file")
DFA_INCLUSION_MAX_EDGES :: 1024
@(private = "file")
DFA_INCLUSION_MAX_WORK :: 1 << 20
@(private = "file")
EDGE_HASH_BUCKETS :: 256
@(private = "file")
STATE_HASH_BUCKETS :: 1024

Inclusion :: enum u8 {
	Unknown,
	Included,
	Not_Included,
}

@(private = "file", require_results)
dfa_inclusion_supported :: proc "contextless" (re: ^Regex) -> bool {
	if re.dfa == nil || re.calls_or_limits {
		return false
	}
	for ins in re.insts {
		#partial switch ins.op {
		case .Match, .Str, .Class, .Any, .Split, .Split_Head, .Jmp, .Save, .Set, .Unset, .Check:
		case .Rep, .Rep_Lazy:
			if ins.a > 512 || ins.b > 512 {
				return false
			}
		case .Assert:
			a := Assert_Kind(ins.a)
			if a != .Begin_Buf && a != .End_Buf {
				return false
			}
		case:
			return false
		}
	}
	return true
}

@(private = "file")
append_unique_edge :: proc(
	edge_rep: ^[dynamic]rune,
	edge_syms: ^[dynamic]u8,
	heads: []i32,
	next_idx: ^[dynamic]i32,
	tup: []u8,
	rep: rune,
	k: int,
) -> bool {
	bucket := int(fnv1a_slice(tup[:k]) & u64(len(heads) - 1))
	for cur := heads[bucket]; cur >= 0; cur = next_idx[cur] {
		c := int(cur)
		if slice.equal(edge_syms[c * k : (c + 1) * k], tup[:k]) {
			return true
		}
	}
	if len(edge_rep^) >= DFA_INCLUSION_MAX_EDGES {
		return false
	}
	idx := i32(len(edge_rep^))
	if _, rerr := append(edge_rep, rep); rerr != nil {
		return false
	}
	if _, serr := append(edge_syms, ..tup[:k]); serr != nil {
		pop(edge_rep)
		return false
	}
	if _, nerr := append(next_idx, heads[bucket]); nerr != nil {
		pop(edge_rep)
		_ = resize(edge_syms, len(edge_syms^) - k)
		return false
	}
	heads[bucket] = idx
	return true
}

// Try printable ASCII characters before control bytes so counterexample witnesses read cleanly.
@(private = "file", rodata)
ASCII_EDGE_ORDER := [?][2]u8{
	{'a', 'z'}, {'0', '9'}, {'A', 'Z'}, {' ', '/'}, {':', '@'}, {'[', '`'}, {'{', '~'}, {0, 31}, {127, 127},
}

@(private = "file", require_results)
build_product_edges :: proc(dfas: []^Dfa, k: int) -> (edge_rep: []rune, edge_syms: []u8, ok: bool) {
	reps, reps_err := make([dynamic]rune, 0, 64)
	if reps_err != nil { return nil, nil, false }
	syms, syms_err := make([dynamic]u8, 0, 64 * k)
	if syms_err != nil { return nil, nil, false }
	heads, heads_err := make([]i32, EDGE_HASH_BUCKETS)
	if heads_err != nil { return nil, nil, false }
	slice.fill(heads, i32(-1))
	next_idx, next_err := make([dynamic]i32, 0, 64)
	if next_err != nil { return nil, nil, false }

	tup: [DFA_INCLUSION_MAX_CONJUNCTS + 1]u8 = ---
	for r in ASCII_EDGE_ORDER {
		for b := int(r[0]); b <= int(r[1]); b += 1 {
			for i in 0 ..< k {
				tup[i] = dfas[i].ascii[b]
			}
			if !append_unique_edge(&reps, &syms, heads, &next_idx, tup[:], rune(b), k) {
				return nil, nil, false
			}
		}
	}

	// Refine non-ASCII rune partitions from `Dfa.bounds`.
	cuts, cuts_err := make([dynamic]rune, 0, 32)
	if cuts_err != nil { return nil, nil, false }
	for d in dfas {
		for b in d.bounds {
			if _, berr := append(&cuts, b); berr != nil {
				return nil, nil, false
			}
		}
	}
	base_sort.ordered(cuts[:])
	uniq_n := 0
	for c in cuts {
		if c < 0x80 || c > utf8.MAX_RUNE { continue }
		if uniq_n == 0 || cuts[uniq_n - 1] != c {
			cuts[uniq_n] = c
			uniq_n += 1
		}
	}
	if resize(&cuts, uniq_n) != nil { return nil, nil, false }

	for i in 0 ..< len(cuts) {
		lo := cuts[i]
		hi := (cuts[i + 1] - 1) if i + 1 < len(cuts) else utf8.MAX_RUNE
		if hi < lo { continue }
		rep: rune
		if lo <= 0x00E9 && 0x00E9 <= hi {
			rep = 0x00E9 // readable Latin-1 witness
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
		if !append_unique_edge(&reps, &syms, heads, &next_idx, tup[:], rep, k) {
			return nil, nil, false
		}
	}

	return reps[:], syms[:], true
}

// Answers whether every string matching all `a_patterns` also matches `b_pattern` (`Syntax.Ecma`).
// Clones any counterexample witness with `witness_alloc`; temporary DFAs and BFS tables live in
// a local `Scratch_Arena` backed by `scratch` and are freed before returning.
@(require_results)
conjunction_included :: proc(
	a_patterns: []string,
	b_pattern: string,
	witness_alloc, scratch: mem.Allocator,
) -> (
	res: Inclusion,
	witness: string,
	has_witness: bool,
) {
	if len(a_patterns) == 0 || len(a_patterns) > DFA_INCLUSION_MAX_CONJUNCTS || scratch.procedure == nil {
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

	for i in 0 ..< k {
		pat := a_patterns[i] if i < n_a else b_pattern
		re, cerr := compile(pat, .Ecma, {}, tmp, tmp, automaton = true)
		if cerr.kind != .None || !dfa_inclusion_supported(&re) {
			return .Unknown, "", false
		}
		dfas[i] = re.dfa
	}

	context.allocator = tmp
	edge_rep, edge_syms, edges_ok := build_product_edges(dfas, k)
	if !edges_ok {
		return .Unknown, "", false
	}

	states, st_err := make([dynamic]uintptr, 0, 64 * k)
	parent, pr_err := make([dynamic]i32, 0, 64)
	edge_r, er_err := make([dynamic]rune, 0, 64)
	next_in_bucket, nb_err := make([dynamic]i32, 0, 64)
	heads, hd_err := make([]i32, STATE_HASH_BUCKETS)
	if st_err != nil || pr_err != nil || er_err != nil || nb_err != nil || hd_err != nil {
		return .Unknown, "", false
	}
	slice.fill(heads, i32(-1))

	// Seed root product state `q0` at `EDGE` before index 0.
	root: [DFA_INCLUSION_MAX_CONJUNCTS + 1]uintptr = ---
	for i in 0 ..< k {
		st := dfas[i].starts[EDGE]
		if i < n_a && st == dead_row(dfas[i].table) {
			return .Included, "", false
		}
		root[i] = st
	}
	if _, err := append(&states, ..root[:k]); err != nil { return .Unknown, "", false }
	if _, err := append(&parent, i32(-1)); err != nil { return .Unknown, "", false }
	if _, err := append(&edge_r, rune(0)); err != nil { return .Unknown, "", false }
	rb := int(fnv1a_slice(root[:k]) & u64(STATE_HASH_BUCKETS - 1))
	if _, err := append(&next_in_bucket, heads[rb]); err != nil { return .Unknown, "", false }
	heads[rb] = 0

	build_witness :: proc(
		parent: []i32,
		edge_r: []rune,
		qid: i32,
		witness_alloc, scratch: mem.Allocator,
	) -> (string, bool) {
		if witness_alloc.procedure == nil {
			return "", false
		}
		if qid <= 0 {
			return "", true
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
		tmp_buf, terr := make([]u8, len(runes) * utf8.UTF_MAX, scratch)
		if terr != nil {
			return "", false
		}
		pos := 0
		for i := len(runes) - 1; i >= 0; i -= 1 {
			enc, w := utf8.encode_rune(runes[i])
			copy(tmp_buf[pos:], enc[:w])
			pos += w
		}
		buf, berr := mem.alloc_bytes(pos, 1, witness_alloc)
		if berr != nil {
			return "", false
		}
		copy(buf, tmp_buf[:pos])
		return string(buf), true
	}

	cur_q: [DFA_INCLUSION_MAX_CONJUNCTS + 1]uintptr = ---
	cand: [DFA_INCLUSION_MAX_CONJUNCTS + 1]uintptr = ---
	work := 0
	for head_q := 0; head_q < len(parent); head_q += 1 {
		copy(cur_q[:k], states[head_q * k : (head_q + 1) * k])

		// Check witness at EOI. Under `.Ecma, {}`, trailing `\n` shares the regular `\n` edge.
		all_a := true
		for i in 0 ..< n_a {
			if dfa_step(cur_q[i], dfas[i].stride - 1) != matched_row(dfas[i].table, dfas[i].stride) {
				all_a = false
				break
			}
		}
		if all_a && dfa_step(cur_q[n_a], dfas[n_a].stride - 1) != matched_row(dfas[n_a].table, dfas[n_a].stride) {
			w, ok := build_witness(parent[:], edge_r[:], i32(head_q), witness_alloc, tmp)
			return .Not_Included, w, ok
		}

		// Expand character transitions.
		for rep, e in edge_rep {
			work += k
			if work > DFA_INCLUSION_MAX_WORK {
				return .Unknown, "", false
			}
			es := edge_syms[e * k : (e + 1) * k]
			pruned := false
			for i in 0 ..< k {
				nxt := dfa_step(cur_q[i], u32(es[i]))
				if (i < n_a && nxt == dead_row(dfas[i].table)) || (i == n_a && nxt == matched_row(dfas[i].table, dfas[i].stride)) {
					pruned = true
					break
				}
				cand[i] = nxt
			}
			if pruned { continue }

			cslice := cand[:k]
			b := int(fnv1a_slice(cslice) & u64(STATE_HASH_BUCKETS - 1))
			seen := false
			for cur := heads[b]; cur >= 0; cur = next_in_bucket[cur] {
				if slice.equal(states[int(cur) * k : (int(cur) + 1) * k], cslice) {
					seen = true
					break
				}
			}
			if seen { continue }

			nid := len(parent)
			if nid >= DFA_INCLUSION_MAX_STATES {
				return .Unknown, "", false
			}
			if _, err := append(&states, ..cslice); err != nil { return .Unknown, "", false }
			if _, err := append(&parent, i32(head_q)); err != nil { return .Unknown, "", false }
			if _, err := append(&edge_r, rep); err != nil { return .Unknown, "", false }
			if _, err := append(&next_in_bucket, heads[b]); err != nil { return .Unknown, "", false }
			heads[b] = i32(nid)
		}
	}

	return .Included, "", false
}
