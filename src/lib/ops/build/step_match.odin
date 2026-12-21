package build

import "base:runtime"
import "stury:lib/core/tape"

// Path-step matching and failure emission shared by `find`, `scan`, `query`, and `framing`.

// Result when a path stops on null or a missing child after `taken` steps. Past the path's last `All`, jq propagates
// null so the outcome is `.Missing`; before an `All`, iterating null fails with `.Wrong_Kind`.
@(private = "file", require_results)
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

// Inline equality check for an undecoded key token `t` of at most 16 bytes against `name`.
// Caller guarantees `!tape.text_decodes(t) && t.n <= 16 && t.lo + u64(t.n) <= u64(len(src))`.
@(private, require_results)
raw_key_short_eq :: #force_inline proc "contextless" (src: []u8, t: tape.Token, name: string) -> bool #no_bounds_check {
	n := len(name)
	return int(t.n) == n && tape.raw_key_eq_short(raw_data(src)[t.lo:], raw_data(name), n)
}

// Bitmask pre-filter for an undecoded key token `t`: returns false when no demanded key shares its length, first, or last byte.
// Caller guarantees `!tape.text_decodes(t)` and `t.lo + u64(t.n) <= u64(len(src))`.
@(private, require_results)
raw_key_maybe :: #force_inline proc "contextless" (src: []u8, t: tape.Token, lengths, heads, tails: u64) -> bool #no_bounds_check {
	return lengths & (u64(1) << (t.n & 63)) != 0 && (t.n == 0 || heads & (u64(1) << (src[t.lo] & 63)) != 0 && tails & (u64(1) << (src[t.lo + u64(t.n) - 1] & 63)) != 0)
}

// Clamps slice `s` against a known `count`-element range, returning `[from, to)`.
@(private, require_results)
slice_bounds :: proc "contextless" (s: tape.Slice, count: i64) -> (from, to: i64) {
	from = max(i64(s.lo) + count if s.lo < 0 else i64(s.lo), 0)
	to = count
	if hi, bounded := s.hi.?; bounded {
		to = max(i64(hi) + count, 0) if hi < 0 else min(i64(hi), count)
	}
	if s.limit > 0 && to > from && to - from > i64(s.limit) {
		to = from + i64(s.limit)
	}
	return
}

// Reports whether slice `s` selects element `e` of a `count`-element array. When `count == 0` (length not yet known),
// returns true for any element that a negative bound might still include.
@(private, require_results)
slice_takes :: proc "contextless" (s: tape.Slice, e, count: u64) -> bool {
	if count == 0 {
		hi, bounded := s.hi.?
		if s.lo >= 0 && (e < u64(s.lo) || s.limit > 0 && e - u64(s.lo) >= u64(s.limit)) {
			return false
		}
		return !bounded || hi < 0 || e < u64(hi)
	}
	from, to := slice_bounds(s, i64(count))
	return i64(e) >= from && i64(e) < to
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
