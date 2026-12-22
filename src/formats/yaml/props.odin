package yaml

import "stury:lib/core/hook"
import "stury:lib/core/tape"

// YAML properties: tags, anchors, and alias replay.

@(private)
Prop :: struct {
	lo: u64,
	n:  u32,
}

@(private)
Props :: struct {
	tag:    Prop,
	anchor: Prop,
}

@(private)
props_empty :: #force_inline proc "contextless" (pr: ^Props) -> bool {
	return pr.tag.n == 0 && pr.anchor.n == 0
}

@(private)
props_merge :: proc "contextless" (p: ^Parser, to, from: ^Props) -> bool {
	if from.tag.n != 0 {
		if to.tag.n != 0 {
			return fault(p, from.tag.lo, .Bad_Char, .Duplicate_Property)
		}
		to.tag = from.tag
	}
	if from.anchor.n != 0 {
		if to.anchor.n != 0 {
			return fault(p, from.anchor.lo, .Bad_Char, .Duplicate_Property)
		}
		to.anchor = from.anchor
	}
	return true
}

@(private)
parse_props :: #force_inline proc(p: ^Parser, pr: ^Props, flow: bool) -> bool {
	if c := at(p, p.pos); c != '!' && c != '&' {
		return true
	}
	return read_props(p, pr, flow)
}

@(private = "file")
read_props :: proc(p: ^Parser, pr: ^Props, flow: bool) -> bool {
	for {
		det: Detail
		switch at(p, p.pos) {
		case '!':
			if pr.tag.n != 0 {
				return fault(p, p.pos, .Bad_Char, .Duplicate_Property)
			}
			lo := p.pos
			read_tag(p, flow) or_return
			pr.tag = Prop{lo, u32(p.pos - lo)}
			det = .Bad_Tag
		case '&':
			if pr.anchor.n != 0 {
				return fault(p, p.pos, .Bad_Char, .Duplicate_Property)
			}
			lo := p.pos
			read_name(p) or_return
			pr.anchor = Prop{lo, u32(p.pos - lo)}
			det = .Bad_Anchor
		case:
			return true
		}
		if !is_space_at(p, p.pos) && !(flow && is_flow_indicator(at(p, p.pos))) {
			return fault(p, p.pos, .Bad_Char, det)
		}
		skip_ws(p)
	}
}

@(private = "file")
read_name :: proc "contextless" (p: ^Parser) -> bool #no_bounds_check {
	lo := p.pos
	i := lo + 1
	for i < u64(len(p.src)) && !is_space_at(p, i) && !is_flow_indicator(p.src[i]) {
		i = step(p, i) or_return
	}
	if i == lo + 1 {
		return fault(p, lo, .Bad_Char, .Bad_Anchor)
	}
	p.pos = i
	return true
}

// Scans a YAML tag starting at `b[0] == '!'`, returning its end offset, secondary `!` offset (0 if none),
// and the error offset relative to `b` when `bad` is true. Does not check handle declarations.
@(private)
scan_tag_span :: proc "contextless" (b: []u8, flow: bool) -> (end, bang, err_at: u64, bad: bool) #no_bounds_check {
	n := u64(len(b))
	if n >= 2 && b[1] == '<' {
		i := u64(2)
		for i < n && b[i] != '>' {
			adv, ok := uri_char_step(b, i)
			if !ok {
				return 0, 0, i, true
			}
			i += adv
		}
		if i >= n || i == 2 {
			return 0, 0, 0, true
		}
		return i + 1, 0, 0, false
	}
	i := u64(1)
	for i < n && !is_white(b[i]) && !is_break(b[i]) && !(flow && is_flow_indicator(b[i])) {
		if b[i] == '!' {
			if bang != 0 {
				return 0, 0, i, true
			}
			bang = i
			i += 1
		} else if is_flow_indicator(b[i]) {
			return 0, 0, i, true
		} else {
			adv, ok := uri_char_step(b, i)
			if !ok {
				return 0, 0, i, true
			}
			i += adv
		}
	}
	if bang != 0 {
		if i == bang + 1 {
			return 0, 0, 0, true
		}
		for k in u64(1) ..< bang {
			if !is_word(b[k]) {
				return 0, 0, k, true
			}
		}
	}
	return i, bang, 0, false
}

@(private = "file")
read_tag :: proc "contextless" (p: ^Parser, flow: bool) -> bool #no_bounds_check {
	lo := p.pos
	end, bang, err_at, bad := scan_tag_span(p.src[lo:], flow)
	if bad {
		return fault(p, lo + err_at, .Bad_Char, .Bad_Tag)
	}
	if bang > 1 && !handle_declared(p, lo, lo + bang + 1) {
		return fault(p, lo, .Bad_Char, .Undeclared_Handle)
	}
	p.pos = lo + end
	return true
}

@(private)
handle_declared :: proc "contextless" (p: ^Parser, lo, hi: u64) -> bool {
	target := string(p.src[lo:hi])
	for h in p.handles {
		if h.handle == target {
			return true
		}
	}
	return false
}

@(private)
emit_props :: proc(p: ^Parser, pr: ^Props) -> bool {
	if pr.anchor.n != 0 {
		emit(p, tape.Token{pr.anchor.lo, pr.anchor.n, .Plain, .Anchor, tape.fact_spelling(1, 0)}) or_return
	}
	if pr.tag.n != 0 {
		emit(p, tape.Token{pr.tag.lo, pr.tag.n, .Plain, .Tag, 0}) or_return
	}
	return true
}

@(private = "file")
ANCHORS_SCANNED :: 32

@(private = "file")
find_anchor :: proc(p: ^Parser, name: string) -> (int, bool) {
	if len(p.anchors) <= ANCHORS_SCANNED {
		for k := len(p.anchors) - 1; k >= 0; k -= 1 {
			if anchor_name(p, p.anchors[k]) == name {
				return k, true
			}
		}
		return -1, true
	}
	if p.indexed < len(p.anchors) {
		if err := reserve(&p.names, len(p.anchors)); err != nil {
			return -1, false
		}
		for ; p.indexed < len(p.anchors); p.indexed += 1 {
			p.names[anchor_name(p, p.anchors[p.indexed])] = p.indexed
		}
	}
	return p.names[name] or_else -1, true
}

@(private)
parse_alias :: proc(p: ^Parser, role: tape.Role) -> bool {
	lo := p.pos
	read_name(p) or_return
	name := p.src[lo + 1:p.pos]
	found, lookup_ok := find_anchor(p, string(name))
	if !lookup_ok {
		return oom_fault(p, lo)
	}
	if found < 0 {
		return fault(p, lo, .Bad_Char, .Undefined_Alias)
	}
	a := p.anchors[found]
	if a.open {
		return fault(p, lo, .Bad_Char, .Alias_Cycle)
	}
	p.expanded = max(u64) if a.size > max(u64) - p.expanded else p.expanded + a.size
	if p.expanded > p.limit {
		p.fail = hook.walk_result(lo, hook.WALK_EXPANSION)
		return false
	}
	if p.needs_log && p.mem_limit > 0 && p.expanded > p.mem_limit / 2 {
		p.fail = hook.walk_result(lo, hook.WALK_EXPANSION)
		return false
	}
	if a.rel_depth > 0 {
		if a.rel_depth > p.max_depth - p.tdepth {
			return depth_fault(p, lo)
		}
		peak := p.tdepth + a.rel_depth
		if len(p.open) > 0 && peak > p.open[len(p.open) - 1].peak {
			p.open[len(p.open) - 1].peak = peak
		}
	}
	if p.staging {
		p.stage_alias = true
	}
	emit(p, tape.Token{lo, u32(p.pos - lo), .Plain, .Alias, tape.fact_spelling(1, 0)}) or_return
	if !p.needs_log {
		if !p.allow_complex_keys && a.rel_depth > 0 {
			if p.staging {
				emit(p, tape.Token{a.lo, 0, .Array, role, 0}) or_return
				emit(p, tape.Token{a.lo, 0, .End, .Value, 0}) or_return
			} else if role == .Key {
				return fault(p, a.lo, .Bad_Char, .Complex_Key)
			}
		}
		return true
	}
	patched := false
	p.replaying = true
	p.emit_slow = true
	defer { p.replaying = false; sync_emit_slow(p) }
	for k in a.log_lo ..< a.log_hi {
		t := p.log[k]
		if !patched && t.role <= .Key {
			t.role = role
			if t.kind <= .True {
				if role == .Key {
					t.spelling |= tape.SPELLING_DECODE
				} else {
					t.spelling &~= tape.SPELLING_DECODE
				}
			} else if role == .Key && t.kind == .String && t.spelling & tape.TEXT_STYLE == tape.STYLE_DATED {
				t.spelling &~= tape.TEXT_STYLE | (u16(3) << tape.DATE_SHIFT)
			}
			patched = true
		}
		emit(p, t) or_return
	}
	return true
}
