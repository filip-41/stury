package json

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The most objects deep `spine` looks for an array, and the most members and bytes of each it passes before one in an
// object.
@(private)
SPINE_LEVELS, SIDE_MEMBERS, SIDE_BYTES :: 4, 16, 4096

// Finds the array that holds the bulk of `src`, read as `spec`: its root array, or the array a root object holds up to
// `SPINE_LEVELS` objects deep, past at most `SIDE_MEMBERS` members in each object whose values end within `SIDE_BYTES`.
// A key on the way must be quoted with `"` (or `'...'` / identifier in `.Json5`). `at` is the array's `[` and `levels`
// the objects around it. False when there is none. Allocates nothing.
spine :: proc(src: []u8, spec := Spec.Json, opts := Options{}) -> (at: u64, levels: int, ok: bool) {
	hook.probe_stack(hook.READ_STACK)
	switch spec {
	case .Json:  return spine_of(src, opts, .Json)
	case .Jsonc: return spine_of(src, opts, .Jsonc)
	case .Json5: return spine_of(src, opts, .Json5)
	}
	return
}

@(private)
spine_of :: proc(src: []u8, opts: Options, $S: Spec) -> (at: u64, levels: int, ok: bool) {
	p := raw_data(src)
	end := p[len(src):]
	q := element_gap(p[spell.bom_length(src):], end, S)
	limit := tape.read_depth(opts)
	for q != nil && q < end && u64(levels) < limit {
		if q[0] == '[' {
			return u64(intrinsics.ptr_sub(q, p)), levels, true
		}
		if q[0] != '{' || levels == SPINE_LEVELS {
			return
		}
		levels += 1
		for n := 0; ; n += 1 {
			q = element_gap(q[1:], end, S)
			if n == SIDE_MEMBERS || q == nil || q == end {
				return
			}
			hi: u64
			err: tape.Error
			when S == .Json5 {
				if q[0] == '"' || q[0] == '\'' {
					hi, err = spine_walk(src, q, end, S, opts)
					if err != nil {
						return
					}
				} else {
					id_end, _, kind := ident5(q, end)
					if kind != .None || id_end == q {
						return
					}
					hi = u64(intrinsics.ptr_sub(id_end, p))
				}
			} else {
				if q[0] != '"' {
					return
				}
				hi, err = spine_walk(src, q, end, S, opts)
				if err != nil {
					return
				}
			}
			q = element_gap(p[hi:], end, S)
			if q == nil || q == end || q[0] != ':' {
				return
			}
			q = element_gap(q[1:], end, S)
			if q == nil || q == end {
				return
			}
			// A value that does not end within `SIDE_BYTES` is the one the spine runs through.
			pos := intrinsics.ptr_sub(q, p)
			bound := p[min(len(src), pos + SIDE_BYTES):]
			if hi, err = spine_walk(src, q, bound, S, opts); err != nil {
				break
			}
			q = element_gap(p[hi:], end, S)
			if q == nil || q == end || q[0] != ',' {
				return
			}
		}
	}
	return
}

@(private)
spine_walk :: proc "contextless" (src: []u8, q, end: [^]u8, $S: Spec, opts: Options) -> (hi: u64, err: tape.Error) {
	stack: [WALK_LEVELS]u32 = ---
	none: hook.No_Hooks
	regs: hook.Regs
	w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS) = ---
	walk_init(&w, src, raw_data(stack[:]), &none, &regs, {}, nil, tape.read_depth(opts), opts.tolerate, 0)
	w.depth = min(w.limit, WALK_LEVELS)
	res := enter(q, end, indent_start(&w), &w, regs.a, regs.b, regs.c, GAP_OFF, hook.no_hook)
	hi, err, _ = hook.walk_error(res, &RULES)
	return
}
