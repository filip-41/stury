package build

import "base:runtime"
import "stury:lib/core/tape"

// Build-internal path-step matching and failure emission helpers shared by `find`, `scan`, `query`, and `framing`.

// Result when a path stops on null or a missing child after `taken` steps. Past the path's last `All`, jq propagates
// null so the outcome is `.Missing`; before an `All`, iterating null fails with `.Wrong_Kind`.
@(private, require_results)
path_refused :: #force_inline proc "contextless" (taken, alls_end: u64) -> tape.Presence {
	return .Missing if taken >= alls_end else .Wrong_Kind
}

// Reports whether `step` can descend into a container of `kind`.
@(private, require_results)
step_enters :: #force_inline proc "contextless" (step: tape.Step, kind: tape.Kind) -> bool {
	switch _ in step {
	case tape.Name:
		return kind == .Object
	case tape.Index, tape.Slice:
		return kind == .Array
	case tape.All, tape.Descend:
		return kind == .Array || kind == .Object
	}
	return false
}

// Reports whether an `All` step with `limit` accepts child `index`. Under `.Last` (or any policy other than `.First`),
// an object member is not final until the object closes, so `limit` only truncates objects under `.First`.
@(private, require_results)
all_takes :: #force_inline proc "contextless" (limit: i32, index: u64, object: bool, dups: tape.Duplicates) -> bool {
	return limit <= 0 || index < u64(limit) || object && dups != .First
}

// Reports whether positional `step` selects child `e` of a `count`-child container (`object` distinguishes objects from
// arrays). `Name` and `Descend` are handled by key matching / descent in the caller.
@(private, require_results)
child_takes :: proc "contextless" (step: tape.Step, e, count: u64, object: bool, dups: tape.Duplicates) -> bool {
	#partial switch s in step {
	case tape.Index:
		at, in_array := tape.index_in(i64(s), count)
		return !object && in_array && at == e
	case tape.All:
		return all_takes(s.limit, e, object, dups)
	case tape.Slice:
		return !object && count > 0 && slice_takes(s, e, count)
	}
	return false
}

// Action for a `Name` step encountering a matching key when `met` indicates an earlier match in the same object:
// first matches are always taken; later matches are skipped (`.First`), replace the prior match (`.Last`), or kept.
@(private)
Name_Take :: enum u8 {
	Take,
	Pass,
	Replace,
}

@(private, require_results)
name_take :: #force_inline proc "contextless" (dups: tape.Duplicates, met: bool) -> Name_Take {
	if met {
		#partial switch dups {
		case .First:
			return .Pass
		case .Last:
			return .Replace
		}
	}
	return .Take
}

// Reports whether slice `s` selects element `e` of a `count`-element array. When `count == 0` (length not yet known),
// returns true for any element that a negative bound might still include.
@(private, require_results)
slice_takes :: proc "contextless" (s: tape.Slice, e, count: u64) -> bool {
	hi, bounded := s.hi.?
	if count == 0 {
		if s.lo >= 0 && (e < u64(s.lo) || s.limit > 0 && e - u64(s.lo) >= u64(s.limit)) {
			return false
		}
		return !bounded || hi < 0 || e < u64(hi)
	}
	n := i64(count)
	from := max(i64(s.lo) + n if s.lo < 0 else i64(s.lo), 0)
	to := n
	if bounded {
		to = i64(hi) + n if hi < 0 else min(i64(hi), n)
	}
	if s.limit > 0 && to - from > i64(s.limit) {
		to = from + i64(s.limit)
	}
	return i64(e) >= from && i64(e) < to
}

// Furthest distance from the end of an array that `step` can reach (0 for from-start steps).
// Document-free reads buffer a ring of this many trailing elements.
@(private, require_results)
step_reach :: #force_inline proc "contextless" (step: tape.Step) -> u64 {
	#partial switch s in step {
	case tape.Index:
		return u64(-i64(s)) if s < 0 else 0
	case tape.Slice:
		reach := u64(0) if s.lo >= 0 else u64(-i64(s.lo))
		if hi, bounded := s.hi.?; bounded && hi < 0 {
			reach = max(reach, u64(-i64(hi)))
		}
		return reach
	}
	return 0
}

// Reports whether a later child at `step` can supersede an earlier child's answer (repeated key under `.Last`, or a
// from-end array step).
@(private, require_results)
step_replaces :: #force_inline proc "contextless" (step: tape.Step, dups: tape.Duplicates) -> bool {
	if _, named := step.(tape.Name); named {
		return name_take(dups, true) == .Replace
	}
	return step_reach(step) > 0
}

// Reports whether `step` matches at most one child (`Name` under `.First`, or non-negative `Index`), so the path can
// stop searching its container once matched.
@(private, require_results)
step_takes_one :: #force_inline proc "contextless" (step: tape.Step, dups: tape.Duplicates) -> bool {
	#partial switch s in step {
	case tape.Name:
		return name_take(dups, true) == .Pass
	case tape.Index:
		return s >= 0
	}
	return false
}

// Reports whether `find` should skip elements on the first pass and replay the selected trailing elements once array
// length is known. Worthwhile when `rewalks` is true, `steps[at]` starts from the end, and `steps[at + 1]` is a `Name`
// (skipping whole elements beats comparing keys inside every element).
@(private, require_results)
step_replays :: #force_inline proc "contextless" (steps: []tape.Step, at: int, rewalks: bool) -> bool {
	if !rewalks || at < 0 || at + 1 >= len(steps) {
		return false
	}
	#partial switch s in steps[at] {
	case tape.Index:
		if s >= 0 {
			return false
		}
	case tape.Slice:
		if s.lo >= 0 {
			return false
		}
	case:
		return false
	}
	_, named := steps[at + 1].(tape.Name)
	return named
}

// Emits `outcome` for every path terminating under demand node `to` of `dm`. `.Missing` resolves to `.Missing` past
// a path's last `All` (attributed to `owner` when present) and `.Wrong_Kind` before it. Under `Descend`, missing or
// wrong-kind values emit no answer.
// Caller guarantees `dm != nil`, `to < u32(len(dm.nodes))`, and `dm` was built by `demand_of`.
@(private)
paths_fail :: #force_inline proc "contextless" (sink: ^$S, dm: ^tape.Demand, to: u32, outcome: tape.Presence, d: u64, at, owner: tape.Node_Index, pos: u64, $answer: proc "contextless" (sink: ^S, node: tape.Node_Index, path: u32, outcome: tape.Presence, pos: u64, leaf: u32) -> runtime.Allocator_Error) -> runtime.Allocator_Error #no_bounds_check {
	if (outcome == .Missing || outcome == .Wrong_Kind) && .Deep in dm.nodes[to].flags {
		return nil
	}
	return paths_answer_fail(sink, dm, to, outcome, d, at, owner, pos, answer)
}

// Caller guarantees `dm != nil`, `to <= dm.nodes[to].last < u32(len(dm.nodes))`, and valid `ends`/`paths` ranges.
@(private = "file", cold)
paths_answer_fail :: #force_no_inline proc "contextless" (sink: ^$S, dm: ^tape.Demand, to: u32, outcome: tape.Presence, d: u64, at, owner: tape.Node_Index, pos: u64, $answer: proc "contextless" (sink: ^S, node: tape.Node_Index, path: u32, outcome: tape.Presence, pos: u64, leaf: u32) -> runtime.Allocator_Error) -> runtime.Allocator_Error #no_bounds_check {
	last := dm.nodes[to].last
	fallback := owner if owner != tape.NO_NODE else at
	for m in to ..= last {
		node := dm.nodes[m]
		for p in dm.ends[node.ends:][:node.n_ends] {
			miss := outcome == .Missing && path_refused(d, u64(dm.paths[p].alls_end)) == .Missing
			who := fallback if miss else at
			res := outcome if outcome != .Missing || miss else .Wrong_Kind
			answer(sink, who, p, res, pos, m) or_return
		}
	}
	return nil
}

// Validates `opts` and `opts.dups` for a path read on `format` (nil `format` skips format/tolerance checks and has no `.Names_Ahead`).
@(private, require_results)
path_read_refused :: #force_inline proc "contextless" (format: ^tape.Format, opts: tape.Options) -> tape.Error {
	if format != nil {
		tape.options_refused(format, opts) or_return
	}
	return nil if tape.path_dups(format, opts) else tape.Bad_Option{"dups"}
}
