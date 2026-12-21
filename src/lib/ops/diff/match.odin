package ops_diff

import "stury:lib/core/tape"

// Keyed (`Key_Rule`) and unordered multiset (`Arrays.Set`) array matching, plus key-rule path probing.

@(private)
Index_Pair :: struct {
	i, j: int,
}

@(private, require_results)
match_key_rule :: proc(d: ^Differ) -> (rule: Key_Rule, rule_idx: int, ok: bool) {
	next: for r, n in d.opts.keys {
		if len(r.at) != len(d.new) {
			continue
		}
		for s, i in r.at {
			_, all := s.(tape.All)
			_, indexed := d.new[i].(tape.Index)
			if !(all && indexed) && s != d.new[i] {
				continue next
			}
		}
		return r, n, true
	}
	return {}, -1, false
}

// Iteratively checks whether `at` reaches an `.Array` on `side` within `d.opts.max_depth` and (when `check_member`
// is set) whether at least one element of such an array contains object member `member`. Used after `walk_diff`
// so `--key` rules inside equal subtrees skipped by `vals_equal` still validate `member` presence.
@(private, require_results)
probe_key_side :: proc(d: ^Differ, side: int, root: tape.Node_Index, at: []tape.Step, member: string, check_member: bool) -> (found_array: bool, found_member: bool, err: Error) {
	if len(at) >= d.opts.max_depth {
		return false, false, nil
	}
	Frame :: struct {
		val: Val,
		idx: int,
	}
	stack := make([dynamic]Frame, 0, len(at) + 1, d.scratch) or_return
	append(&stack, Frame{val = val_node(root)}) or_return
	for len(stack) > 0 {
		if d.scratch_gate.refused {
			return false, false, .Out_Of_Memory
		}
		if d.work <= 0 {
			d.truncated = true
			return found_array, found_member, nil
		}
		d.work -= 1
		f := pop(&stack)
		if f.idx == len(at) {
			if val_class(d.docs[side], f.val) == .Array {
				found_array = true
				if !check_member {
					return true, false, nil
				}
				elems := val_elements(d, side, f.val) or_return
				for elem in elems {
					if d.scratch_gate.refused {
						return false, false, .Out_Of_Memory
					}
					if d.work <= 0 {
						d.truncated = true
						return found_array, found_member, nil
					}
					d.work -= 1
					if member == "" {
						return true, true, nil
					}
					_, has_m := member_val(d, side, elem, member, match_kind = true) or_return
					if has_m {
						return true, true, nil
					}
				}
			}
			continue
		}
		cls := val_class(d.docs[side], f.val)
		#partial switch step in at[f.idx] {
		case tape.Name:
			if cls != .Object {
				continue
			}
			mv, ok := member_val(d, side, f.val.node, string(step)) or_return
			if ok {
				append(&stack, Frame{val = mv, idx = f.idx + 1}) or_return
			}
		case tape.Index:
			if cls != .Array || int(step) < 0 {
				continue
			}
			if len(f.val.group) > 0 {
				if int(step) < len(f.val.group) {
					append(&stack, Frame{val = val_node(f.val.group[int(step)]), idx = f.idx + 1}) or_return
				}
			} else {
				elem, ep := tape.element(d.readers[side], f.val.node, int(step))
				if ep == .Found {
					append(&stack, Frame{val = val_node(elem), idx = f.idx + 1}) or_return
				}
			}
		case tape.All:
			if cls != .Array {
				continue
			}
			elems := val_elements(d, side, f.val) or_return
			#reverse for elem in elems {
				if d.work <= 0 {
					d.truncated = true
					return found_array, found_member, nil
				}
				d.work -= 1
				append(&stack, Frame{val = val_node(elem), idx = f.idx + 1}) or_return
			}
		}
	}
	return found_array, found_member, .Out_Of_Memory if d.scratch_gate.refused else nil
}

// Matches `xs` against `ys` by decoded `member` value (or whole element when `member == ""`).
// `first[0]` chains unkeyed elements by whole-element hash and `first[1]` chains keyed elements by key hash; after
// hash matching, any remaining unkeyed elements under `member != ""` pair positionally.
// Returns `ok = false` when collision probes exhaust `d.work`.
@(private, require_results)
collect_matched :: #force_no_inline proc(d: ^Differ, xs, ys: []tape.Node_Index, member: string, rule_idx: int, depth: int, pairs: ^[dynamic]Index_Pair) -> (ok: bool, err: Error) {
	if len(xs) == 0 || len(ys) == 0 {
		xs_empty := len(xs) == 0
		side := 1 if xs_empty else 0
		elems := ys if xs_empty else xs
		for e, k in elems {
			if rule_idx >= 0 && !d.named[rule_idx] {
				if member == "" {
					d.named[rule_idx] = true
				} else {
					_, has_m := member_val(d, side, e, member, match_kind = true) or_return
					if has_m {
						d.named[rule_idx] = true
					}
				}
			}
			append(pairs, Index_Pair{-1, k} if xs_empty else Index_Pair{k, -1}) or_return
		}
		return true, nil
	}
	key_of :: proc(d: ^Differ, side: int, e: tape.Node_Index, member: string) -> (key: Val, keyed: bool, err: Error) {
		if member == "" {
			return val_node(e), false, nil
		}
		v, found := member_val(d, side, e, member, match_kind = true) or_return
		return v if found else val_node(e), found, nil
	}
	has_member := member != ""
	kx: []Val
	hx, hy: []bool
	if has_member {
		kx = make([]Val, len(xs), d.scratch) or_return
		hx = make([]bool, len(xs), d.scratch) or_return
		hy = make([]bool, len(ys), d.scratch) or_return
	}
	cap0 := 0 if has_member else len(xs)
	cap1 := len(xs) if has_member else 0
	f0 := make(map[u64]int, cap0, d.scratch) or_return
	f1 := make(map[u64]int, cap1, d.scratch) or_return
	first := [2]map[u64]int{f0, f1}
	next := make([]int, len(xs), d.scratch) or_return
	#reverse for x, i in xs {
		kxi, hxi := key_of(d, 0, x, member) or_return
		if has_member {
			kx[i], hx[i] = kxi, hxi
		}
		if rule_idx >= 0 && hxi {
			d.named[rule_idx] = true
		}
		chain := &first[int(hxi)]
		h := hash_val(d, 0, kxi, depth + (2 if hxi else 1))
		if d.scratch_gate.refused {
			return false, .Out_Of_Memory
		}
		if d.too_deep {
			return false, nil
		}
		next[i] = chain[h] if h in chain else -1
		chain[h] = i
		if d.scratch_gate.refused {
			return false, .Out_Of_Memory
		}
	}
	taken := make([]bool, len(xs), d.scratch) or_return
	partner := make([]int, len(ys), d.scratch) or_return
	exact := make([]bool, len(ys), d.scratch) or_return
	for y, j in ys {
		ky, hyj := key_of(d, 1, y, member) or_return
		if has_member {
			hy[j] = hyj
		}
		if rule_idx >= 0 && hyj {
			d.named[rule_idx] = true
		}
		kdepth := depth + (2 if hyj else 1)
		h := hash_val(d, 1, ky, kdepth)
		if d.scratch_gate.refused {
			return false, .Out_Of_Memory
		}
		if d.too_deep {
			return false, nil
		}
		chain := &first[int(hyj)]
		partner[j] = -1
		prev := -1
		head, listed := chain[h]
		for i := head if listed else -1; i >= 0; i = next[i] {
			if prev >= 0 {
				if d.work <= 0 {
					return false, nil
				}
				d.work -= 1
			}
			kxi := kx[i] if has_member else val_node(xs[i])
			if vals_equal_exact(d, kxi, ky, kdepth, 0, 1) {
				partner[j], exact[j], taken[i] = i, !hyj, true
				if prev < 0 {
					chain[h] = next[i]
				} else {
					next[prev] = next[i]
				}
				break
			}
			if d.scratch_gate.refused {
				return false, .Out_Of_Memory
			}
			if d.too_deep {
				return false, nil
			}
			prev = i
		}
	}
	if has_member {
		left := 0
		for j in 0 ..< len(ys) {
			if partner[j] >= 0 || hy[j] {
				continue
			}
			for left < len(xs) && (taken[left] || hx[left]) {
				left += 1
			}
			if left == len(xs) {
				break
			}
			partner[j], taken[left] = left, true
		}
	}
	for y, j in ys {
		if partner[j] >= 0 && exact[j] && (d.active_facts == {} || quiet(d, val_node(xs[partner[j]]), val_node(y))) {
			continue
		}
		append(pairs, Index_Pair{partner[j], j}) or_return
	}
	for _, i in xs {
		if !taken[i] {
			append(pairs, Index_Pair{i, -1}) or_return
		}
	}
	return true, nil
}
