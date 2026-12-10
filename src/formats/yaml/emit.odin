package yaml

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// YAML token emission, comment flushing, staging buffer, and anchor/merge sink dispatch.

@(private)
flush_pending :: proc(p: ^Parser, count: int) -> bool {
	for c in p.pending[:count] {
		emit_raw(p, tape.Token{c.lo, c.n, .Plain, .Comment, tape.HASH_COMMENT}) or_return
	}
	remove_range(&p.pending, 0, count)
	return true
}

@(private)
flush_foot :: proc(p: ^Parser, col: int) -> bool {
	kept := 0
	for c, i in p.pending {
		if int(c.col) >= col {
			if !emit_raw(p, tape.Token{c.lo, c.n, .Plain, .Comment_Foot, tape.HASH_COMMENT}) {
				return false
			}
		} else {
			p.pending[kept] = p.pending[i]
			kept += 1
		}
	}
	resize(&p.pending, kept)
	return true
}

@(private)
emit :: proc(p: ^Parser, t: tape.Token) -> bool {
	if p.staging {
		if _, err := append(&p.stage, t); err != nil {
			return oom_fault(p, t.lo)
		}
		return true
	}
	return emit_now(p, t)
}

@(private)
emit_now :: proc(p: ^Parser, t: tape.Token) -> bool {
	if len(p.pending) > 0 && t.role != .Comment_Inline && t.role != .Comment_Foot && t.kind != .End {
		flush_pending(p, len(p.pending)) or_return
	}
	return emit_raw(p, t)
}

@(private = "file")
scalar_tail :: #force_inline proc "contextless" (t: tape.Token) -> u64 {
	if t.kind > .Plain {
		return 0
	}
	if t.kind == .Number {
		return u64(number_is_quoted(Number_Spelling(t.spelling & tape.NUMBER_KIND)))
	}
	return u64(t.spelling & tape.SPELLING_QUOTED != 0)
}

@(private)
sync_emit_slow :: #force_inline proc "contextless" (p: ^Parser) {
	p.emit_slow = p.merge_keys || p.replaying || p.tag.n != 0 || p.pend_anch >= 0 || len(p.open) > 0
}

#assert(tape.SPELLING_QUOTED == 1 << 1)

@(private)
emit_raw :: proc(p: ^Parser, tok_in: tape.Token) -> bool #no_bounds_check {
	if tok_in.role <= .Key && tok_in.kind <= .Plain && !p.emit_slow {
		end := tok_in.lo + u64(tok_in.n) + u64((tok_in.spelling & tape.SPELLING_QUOTED) >> 1)
		p.last_end = end
		if p.open_roots == 0 {
			p.saw_node = true
			p.root_close = end
		}
		if p.sink == nil {
			return true
		}
		if p.skip_mode != 0 {
			if p.skip_mode == 1 {
				p.skip_mode = 0
			}
			return true
		}
		return emit_raw_deliver(p, tok_in)
	}
	return emit_raw_slow(p, tok_in)
}

@(private = "file", cold)
emit_raw_deliver_non_core :: #force_no_inline proc(p: ^Parser, tok_in: tape.Token) -> bool #no_bounds_check {
	t := tok_in
	switch p.dialect {
	case .Json:
		t.kind, t.spelling = resolve_plain_json(p.src[t.lo:][:t.n], t.spelling)
		if t.role == .Key && t.kind <= .True { t.spelling |= tape.SPELLING_DECODE }
	case .Yaml_1_1:
		t = resolve_plain_11(t, p.src[t.lo:][:t.n])
	case .Failsafe, .Core:
		t.kind = .String
	}
	return sink_give(p, t)
}

@(private = "file")
emit_raw_deliver :: #force_no_inline proc(p: ^Parser, tok_in: tape.Token) -> bool #no_bounds_check {
	t := tok_in
	if p.resolve_scalars && t.kind == .Plain {
		if t.spelling & tape.SPELLING_DECODE != 0 {
			return emit_raw_slow(p, tok_in)
		}
		if p.dialect != .Core {
			return emit_raw_deliver_non_core(p, t)
		}
		if t.n == 0 {
			t.kind = .Null
			if t.role == .Key { t.spelling |= tape.SPELLING_DECODE }
		} else {
			lead := RESOLVABLE_LEAD[p.src[t.lo]]
			if lead == 0 {
				t.kind = .String
			} else if lead == 1 {
				c := word_class_alpha(p.src[t.lo:][:t.n])
				if c == .Text {
					t.kind = .String
				} else {
					t.kind = .Null if c == .Null else (.True if c == .True else .False)
					if t.role == .Key { t.spelling |= tape.SPELLING_DECODE }
				}
			} else if lead == 2 {
				if t.n == 1 {
					t.kind = .Null
					if t.role == .Key { t.spelling |= tape.SPELLING_DECODE }
				} else {
					t.kind = .String
				}
			} else {
				t.kind, t.spelling = resolve_plain_number(p.src[t.lo:][:t.n], t.spelling)
			}
		}
	}
	return sink_give(p, t)
}

@(private = "file")
emit_raw_slow :: #force_no_inline proc(p: ^Parser, tok_in: tape.Token) -> bool #no_bounds_check {
	defer sync_emit_slow(p)
	t := tok_in
	#partial switch t.role {
	case .Comment, .Comment_Inline, .Comment_Foot, .Directive:
		return call_sink(p, t)
	case .Anchor:
		p.pend_anch = len(p.anchors)
		a := Anchor {
			name_lo  = t.lo + 1,
			name_n   = t.n - 1,
			lo       = t.lo + u64(t.n),
			base     = p.expanded,
			tok_base = p.tok_count,
			log_lo   = len(p.log),
			open     = true,
		}
		if _, err := append(&p.anchors, a); err != nil {
			return oom_fault(p, t.lo)
		}
		return call_sink(p, t)
	}
	if !p.allow_complex_keys && t.role == .Key && (t.kind == .Array || t.kind == .Object) {
		return fault(p, t.lo, .Bad_Char, .Complex_Key)
	}
	if !p.replaying && t.role <= .Key {
		if p.resolve_scalars {
			if p.tag.n == 0 && t.spelling & tape.SPELLING_DECODE == 0 {
				if t.kind == .Plain {
					if p.dialect == .Core {
						if t.n == 0 || RESOLVABLE_LEAD[p.src[t.lo]] != 0 {
							t = resolve_plain_fast(p, t)
						} else {
							t.kind = .String
						}
					} else if p.dialect == .Json {
						t = resolve_plain_json_fast(p, t)
					} else if p.dialect == .Yaml_1_1 {
						t = resolve_plain_11(t, p.src[t.lo:][:t.n])
					} else {
						t.kind = .String
					}
				}
			} else if t.kind == .Plain || t.kind == .String {
				if p.dialect == .Failsafe {
					p.tag.n = 0
					t.kind = .String
				} else {
					resolved, ok := resolve_emitted_scalar(p, t)
					if !ok {
						return false
					}
					t = resolved
				}
			}
		} else if p.tag.n != 0 && (t.kind == .Plain || t.kind == .String) {
			if p.dialect == .Failsafe {
				p.tag.n = 0
			} else {
				resolved, ok := resolve_emitted_scalar(p, t)
				if !ok {
					return false
				}
				t = resolved
			}
		}
	}
	if t.role == .Key && merge_starts(p, t) {
		if !p.replaying {
			p.last_end = t.lo + u64(t.n) + scalar_tail(t)
		}
		return merge_hold(p, t)
	}
	if !p.needs_log && (len(p.open) > 0 || p.pend_anch >= 0) {
		p.tok_count += 1
	}
	if p.needs_log && t.kind != .End {
		log_this := (p.pend_anch >= 0 || len(p.open) > 0) if !p.holding else (p.pend_anch >= p.hold_anch_lo || len(p.open) > p.hold_open_n)
		if log_this {
			if _, err := append(&p.log, t); err != nil {
				return oom_fault(p, t.lo)
			}
		}
	}
	if t.role == .Tag || t.role == .Alias {
		if t.role == .Tag {
			p.tag = Prop{t.lo, t.n}
		} else if !p.replaying {
			p.last_end = t.lo + u64(t.n)
		}
		return call_sink(p, t)
	}
	switch t.kind {
	case .Array, .Object:
		p.saw_node = true
		if !p.replaying && p.tag.n != 0 {
			check_container_tag(p, t.kind, t.lo) or_return
		} else {
			p.tag.n = 0
		}
		if p.tdepth >= p.max_depth {
			return depth_fault(p, t.lo)
		}
		p.open_roots += 1
		if p.merge_keys && !p.holding {
			if !keys_open(&p.keys, t.kind == .Object, u32(len(p.merge_runs))) {
				return oom_fault(p, t.lo)
			}
		}
		p.tdepth += 1
		if len(p.open) > 0 && p.tdepth > p.open[len(p.open) - 1].peak {
			p.open[len(p.open) - 1].peak = p.tdepth
		}
		if p.pend_anch >= 0 {
			if _, err := append(&p.open, Open_Anchor{p.pend_anch, p.tdepth, p.tdepth}); err != nil {
				return oom_fault(p, t.lo)
			}
			p.pend_anch = -1
		}
	case .End:
		if p.merge_keys && !p.holding {
			if f := p.keys.frames[len(p.keys.frames) - 1]; f.runs_hi > f.runs_lo {
				merge_apply(p, f) or_return
			}
			keys_close(&p.keys)
		}
		if p.needs_log {
			log_end := (len(p.open) > 0) if !p.holding else (len(p.open) > p.hold_open_n)
			if log_end {
				if _, err := append(&p.log, t); err != nil {
					return oom_fault(p, t.lo)
				}
			}
		}
		if len(p.open) > 0 && p.open[len(p.open) - 1].depth == p.tdepth {
			oa := pop(&p.open)
			if len(p.open) > 0 && oa.peak > p.open[len(p.open) - 1].peak {
				p.open[len(p.open) - 1].peak = oa.peak
			}
			p.anchors[oa.anchor].rel_depth = oa.peak - (oa.depth - 1)
			complete_anchor(p, oa.anchor)
		}
		p.tdepth -= 1
		p.open_roots -= 1
		if p.open_roots == 0 && !p.replaying {
			p.root_close = t.lo + u64(t.n)
		}
	case .Null, .False, .True, .Number, .Bytes, .String, .Plain:
		p.saw_node = true
		p.tag.n = 0
		if t.role == .Key && p.merge_keys && !p.holding {
			if _, ok := key_enter(&p.keys, t, p.src); !ok {
				return oom_fault(p, t.lo)
			}
		}
		if p.pend_anch >= 0 {
			complete_anchor(p, p.pend_anch)
			p.pend_anch = -1
		}
		if p.open_roots == 0 && !p.replaying {
			p.root_close = t.lo + u64(t.n) + scalar_tail(t)
		}
	}
	if !p.replaying {
		p.last_end = t.lo + u64(t.n) + scalar_tail(t)
	}
	return call_sink(p, t)
}

@(private)
sink_give :: #force_inline proc(p: ^Parser, t: tape.Token) -> bool {
	if p.sink != nil && !p.sink(p.sink_data, t) {
		if u8(p.fail) == 0 {
			p.fail = hook.walk_result(t.lo + u64(t.n), hook.WALK_STOPPED)
		}
		return false
	}
	return true
}

@(private = "file")
call_sink :: #force_inline proc(p: ^Parser, t: tape.Token) -> bool {
	if p.holding {
		return merge_take(p, t)
	}
	return sink_give(p, t)
}

@(private)
flush_stage :: #force_inline proc(p: ^Parser, key: int, role := tape.Role.Value) -> bool {
	if intrinsics.expect(p.stage_alias, false) {
		return flush_stage_alias(p, key, role)
	}
	p.staging = false
	patched := key < 0 && role == .Value
	for t, i in p.stage {
		x := t
		if !patched && i >= max(key, 0) && x.role <= .Key {
			x.role = .Key if key >= 0 else role
			patched = true
		}
		emit_now(p, x) or_return
	}
	clear(&p.stage)
	return true
}

@(private = "file", cold)
flush_stage_alias :: #force_no_inline proc(p: ^Parser, key: int, role: tape.Role) -> bool {
	p.staging = false
	p.stage_alias = false
	patched := key < 0 && role == .Value
	was_replaying := p.replaying
	defer {
		p.replaying = was_replaying
		sync_emit_slow(p)
	}
	for t, i in p.stage {
		x := t
		if !patched && i >= max(key, 0) && x.role <= .Key {
			x.role = .Key if key >= 0 else role
			patched = true
		}
		emit_now(p, x) or_return
		if x.role == .Alias {
			p.replaying = true
			p.emit_slow = true
		}
	}
	clear(&p.stage)
	return true
}
