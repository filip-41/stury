package config

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Shared flat-KV `.Members` record-stream helpers for line-oriented config formats (dotenv, properties).

Flat_Path_Probe :: struct {
	protocol:  hook.Protocol(hook.NO_HOOKS_CAPS, hook.Unused, hook.Unused, hook.Unused),
	src:       []u8,
	want:      string,
	has_want:  bool,
	matched:   bool,
	same_text: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool,
}

flat_path_probe_key :: #force_inline proc "contextless" (h: ^Flat_Path_Probe, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if h.has_want && t.role == .Key && !h.matched {
		if h.same_text != nil {
			wt := tape.Token{lo = 0, n = u32(len(h.want)), kind = .String, role = .Key}
			if h.same_text(h.src, t, transmute([]u8)h.want, wt) {
				h.matched = true
			}
		} else if string(h.src[t.lo:][:t.n]) == h.want {
			h.matched = true
		}
	}
	return s, .Next
}

// Handles non-empty `r.path` for flat scalar-only `.Members` streams: validates syntax and dups,
// reporting `Bad_Option{"framing"}` if the single-name path matches a member (never an object).
flat_members_path_check :: proc(
	r: ^tape.Records,
	fmt_desc: ^tape.Format,
	same_text: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool,
	allocator: runtime.Allocator,
	walk_probe: proc "contextless" (src: []u8, opts: tape.Options, h: ^Flat_Path_Probe, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
) {
	if !tape.validate_dups(fmt_desc, r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return
	}
	want := ""
	has_want := false
	if len(r.path) == 1 {
		if nm, is_name := r.path[0].(tape.Name); is_name {
			want = string(nm)
			has_want = true
		}
	}
	probe := Flat_Path_Probe{src = r.src, want = want, has_want = has_want, same_text = same_text}
	regs: hook.Regs
	ctx := context
	_, err, _ := walk_probe(r.src, r.opts, &probe, &regs, allocator, &ctx)
	if err != nil {
		r.err = err
	} else if probe.matched {
		r.err = tape.Bad_Option{"framing"}
	}
	r.at = .Done
}

// Delivers a single flat `.Members` scalar token into hook `h`, growing rooms as needed.
flat_member_walk :: proc(
	r: ^tape.Records,
	cur_val: tape.Token,
	cur_end: u64,
	cur_tolerated: bool,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (walked: build.Record_Walk) {
	P :: intrinsics.type_field_type(H, hook.PROTOCOL_FIELD)
	C :: intrinsics.type_polymorphic_record_parameter_value(P, 0)
	s := regs^
	defer regs^ = s
	oom :: #force_inline proc "contextless" (rec: ^tape.Records, at: u64) -> build.Record_Walk {
		hi := u64(len(rec.src))
		rec.pos, rec.at = hi, .Done
		return {res = hook.walk_result(at, hook.WALK_NO_MEMORY), hi = hi, ok = true}
	}
	when .Rooms in C {
		if uintptr(s.a) >= hook.rooms_end(h) {
			if !hook.rooms_grow(h, &s, cur_val.lo) {
				return oom(r, cur_val.lo)
			}
		}
	}
	a: hook.Action
	s, a = on(h, s, cur_val)
	if a == .Grow {
		when .Rooms in C {
			if !hook.rooms_grow(h, &s, cur_val.lo) {
				return oom(r, cur_val.lo)
			}
			s, a = on(h, s, cur_val)
		}
	}
	walked.res = hook.walk_result(cur_end, hook.WALK_STOPPED if a == .Stop else 0)
	walked.hi = cur_end
	walked.tolerated = cur_tolerated
	walked.ok = true
	r.pos, r.at = walked.hi, .After
	return
}
