package ini

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Token walk over `Ini_Tree` supporting all hook protocols (`.Rooms`, `.Levels`, `.Skips`, `.Keeps`),
// with a dedicated pre-sized fast path for `build.Builder` and zero-walk validation for `hook.No_Hooks`.

@(private)
Walk :: struct($H: typeid, $C: hook.Capabilities) {
	tree:   ^Ini_Tree,
	hooks:  ^H,
	rooms:  uintptr,
	failed: bool,
}

@(private)
walk_text :: proc "contextless" (
	src: []u8,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	return walk_text_impl(src, opts, h, regs, allocator, ctx, on, false)
}

@(private)
walk_build_text :: proc "contextless" (
	src: []u8,
	opts: Options,
	h: ^build.Builder,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	return walk_text_impl(src, opts, h, regs, allocator, ctx, on, true)
}

@(private = "file")
walk_text_impl :: proc "contextless" (
	src: []u8,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	$MARK_MAYBE_DUPS: bool,
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	hook.check(H)
	context = ctx^
	context.allocator = allocator
	local: hook.Memory_Budget
	tree_alloc := hook.scratch(opts, allocator, &local)
	r := walk_tree(src, opts, h, regs, tree_alloc, on, MARK_MAYBE_DUPS)
	if u8(r) == 0 {
		return u64(len(src)), nil, false
	}
	at: u64
	at, err, _ = hook.walk_error(r, &RULES)
	return at, hook.memory_budget_error(&local, err), false
}

@(private = "file")
walk_tree :: proc(
	src: []u8,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	tree_alloc: runtime.Allocator,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	$MARK_MAYBE_DUPS: bool,
) -> hook.Walk_Result {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when H == build.Builder {
		if regs.c == 0 && opts.budget.nodes == 0 && opts.budget.memory == 0 && opts.dups != .Refuse && len(src) < 0x3FFF_FFFF {
			v: Verdict
			mdups, fb: bool
			if opts.dups == .Last || opts.dups == .First {
				v, mdups, fb = parse_ini_direct(h, regs, src, opts, tree_alloc, true)
			} else {
				v, mdups, fb = parse_ini_direct(h, regs, src, opts, tree_alloc, false)
			}
			if !fb {
				if v != 0 {
					return v
				}
				h.doc.flags += {.Styles}
				if len(h.doc.nodes) > 0 {
					h.doc.present += {.Style}
				}
				when MARK_MAYBE_DUPS {
					if mdups {
						h.doc.flags += {.Dropped}
					}
				}
				return 0
			}
			clear(&h.counts)
			regs.a = u64(uintptr(raw_data(h.doc.nodes)))
		}
	}

	t: Ini_Tree
	tree_init(&t, src, tree_alloc, pre_size = (H != hook.No_Hooks && opts.budget.memory == 0))
	defer tree_destroy(&t)

	// Partial `.Rooms` hooks (e.g. `Scanner`) enforce `Budget.nodes` on kept nodes themselves;
	// `validate`, `build`, and non-`.Rooms` hooks enforce it during parse after `.Refuse` duplicate checks.
	parse_opts := opts
	when .Rooms in C && H != build.Builder {
		parse_opts.budget.nodes = 0
	}
	when H == hook.No_Hooks {
		return parse_ini(&t, src, parse_opts, true)
	}
	if v := parse_ini(&t, src, parse_opts, false); v != 0 {
		return v
	}

	w := Walk(H, C){
		tree  = &t,
		hooks = h,
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	hs := regs^
	defer regs^ = hs

	r := emit_root(&w, &hs, on)
	when H == build.Builder {
		h.doc.flags += {.Styles}
		if len(h.doc.nodes) > 0 {
			h.doc.present += {.Style}
		}
		when MARK_MAYBE_DUPS {
			if t.maybe_dups {
				h.doc.flags += {.Dropped}
			}
		}
	}
	if u8(r) == hook.WALK_STOPPED && w.failed {
		return hook.walk_result(u64(r) >> 16, hook.WALK_NO_MEMORY)
	}
	return r
}

@(private = "file")
stopped :: #force_inline proc "contextless" (at: u64) -> hook.Walk_Result {
	return hook.walk_result(at, hook.WALK_STOPPED)
}

@(private = "file")
comment_token :: #force_inline proc "contextless" (c: Comment, role: tape.Role) -> tape.Token {
	return {lo = c.lo, n = c.n, kind = .Plain, role = role, spelling = tape.fact_spelling(1, 0)}
}

@(private)
give :: #force_inline proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Action {
	when .Rooms in C {
		if t.kind != .End && t.role <= .Key && uintptr(hs.a) == w.rooms && !grow_room(w, hs, t.lo) {
			return .Stop
		}
	}
	if t.kind > .Plain && t.kind != .End {
		when .Levels in C {
			if hook.levels_held(w.hooks) <= int(hs.c) && !deepen(w, hs, t.lo) {
				return .Stop
			}
		}
	}
	a: hook.Action
	hs^, a = on(w.hooks, hs^, t)
	return a
}

@(private = "file", cold)
grow_room :: #force_no_inline proc "contextless" (w: ^Walk($H, $C), hs: ^hook.Regs, at: u64) -> bool {
	when .Rooms in C {
		if !hook.rooms_grow(w.hooks, hs, at) {
			return false
		}
		w.rooms = hook.rooms_end(w.hooks)
	}
	return true
}

@(private = "file", cold)
deepen :: #force_no_inline proc "contextless" (w: ^Walk($H, $C), hs: ^hook.Regs, at: u64) -> bool {
	want := max(2 * hook.levels_held(w.hooks), int(hs.c) + 2)
	if !hook.levels_need(w, want, hs, at) {
		w.failed = true
		return false
	}
	return true
}

@(private = "file")
give_comments :: #force_inline proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	from, count: u32,
	role: tape.Role,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Walk_Result, bool) #no_bounds_check {
	for k in 0 ..< count {
		c := w.tree.comments[from + k]
		if give(w, hs, comment_token(c, role), on) == .Stop {
			return stopped(c.lo + u64(c.n)), true
		}
	}
	return 0, false
}

@(private = "file")
give_inline :: #force_inline proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	c: Comment,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Walk_Result, bool) {
	if c.n != 0 && give(w, hs, comment_token(c, .Comment_Inline), on) == .Stop {
		return stopped(c.lo + u64(c.n)), true
	}
	return 0, false
}

@(private = "file")
emit_root :: proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result #no_bounds_check {
	t := w.tree
	when H == build.Builder {
		total_nodes := 1 + 2 * len(t.entries) + 2 * len(t.sections)
		hs^ = build.builder_room(w.hooks, hs^, total_nodes)
		w.rooms = hook.rooms_end(w.hooks)
		need_levels := int(hs.c) + (2 if len(t.sections) > 0 else 1)
		if len(w.hooks.stack) < need_levels {
			_ = deepen(w, hs, 0)
		}
		have_nodes := int((uintptr(w.hooks.end) - uintptr(hs.a)) / size_of(tape.Node))
		if have_nodes >= total_nodes && len(w.hooks.stack) >= need_levels && w.hooks.err == nil {
			if len(t.notes) == 0 && t.root_foot_n == 0 {
				if hs.c == 0 && !t.wide_sec && int(t.root_count) + len(t.sections) < int(tape.MAX_CHILDREN) && u64(total_nodes) < u64(tape.NO_NODE) {
					return emit_builder_direct(t, hs, total_nodes)
				}
				return emit_builder_fast(w, hs, false, build.builder_hook)
			}
			return emit_builder_fast(w, hs, true, on)
		}
	}

	if t.root_notes != 0 {
		rn := t.notes[t.root_notes - 1]
		if r, stop := give_comments(w, hs, rn.head, rn.heads, .Comment, on); stop {
			return r
		}
	}
	root_tok := tape.Token{lo = 0, kind = .Object, role = .Value}
	a := give(w, hs, root_tok, on)
	if a != .Next {
		return handle_root_action(w, hs, a, root_tok, on)
	}
	return emit_root_body(w, hs, on)
}

@(private = "file")
handle_root_action :: proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	a: hook.Action,
	root_tok: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result {
	when .Skips in C {
		#partial switch a {
		case .Skip:
			end_tok := tape.Token{lo = u64(len(w.tree.src)), kind = .End}
			if give(w, hs, end_tok, on) == .Stop {
				return stopped(end_tok.lo)
			}
			return 0
		case .Rest:
			return 0
		case .Keep:
			when .Keeps in C {
				r, _ := keep_container(w, hs, 0, root_tok, true, false, on)
				return r
			}
		case .Keep_Stubs:
			when .Keeps in C {
				r, _ := keep_container(w, hs, 0, root_tok, true, true, on)
				return r
			}
		}
	}
	return stopped(root_tok.lo)
}

@(private = "file")
emit_root_body :: proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result #no_bounds_check {
	t := w.tree
	// 1. Global entries
	for e := t.root_first; e != NIL; e = t.entries[e].next {
		if r, stop := emit_entry(w, hs, e, on); stop {
			return r
		}
	}
	// 2. Sections
	for sec_i in 0 ..< len(t.sections) {
		sec := &t.sections[sec_i]
		if sec.notes != 0 {
			sn := t.notes[sec.notes - 1]
			if r, stop := give_comments(w, hs, sn.head, sn.heads, .Comment, on); stop {
				return r
			}
		}
		ka := give(w, hs, sec.key, on)
		if ka == .Stop {
			return stopped(sec.key.lo + u64(sec.key.n))
		}
		if ka == .Skip {
			if sec.notes != 0 {
				if r, stop := give_inline(w, hs, t.notes[sec.notes - 1].inline, on); stop {
					return r
				}
			}
			continue
		}
		sec_tok := tape.Token{lo = sec.open_lo, kind = .Object, role = .Value}
		sa := give(w, hs, sec_tok, on)
		if sa != .Next {
			r, done := handle_section_action(w, hs, sa, u32(sec_i), sec_tok, on)
			if done {
				return r
			}
		} else {
			if r, stop := emit_section_body(w, hs, u32(sec_i), on); stop {
				return r
			}
		}
		if sec.notes != 0 {
			if r, stop := give_inline(w, hs, t.notes[sec.notes - 1].inline, on); stop {
				return r
			}
		}
	}
	// 3. Root foot comments and close
	if t.root_foot_n > 0 {
		if r, stop := give_comments(w, hs, t.root_foot_lo, t.root_foot_n, .Comment_Foot, on); stop {
			return r
		}
	}
	end_tok := tape.Token{lo = u64(len(t.src)), kind = .End}
	if give(w, hs, end_tok, on) == .Stop {
		return stopped(end_tok.lo)
	}
	return 0
}

@(private = "file")
handle_section_action :: proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	a: hook.Action,
	sec_idx: u32,
	sec_tok: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (r: hook.Walk_Result, done: bool) #no_bounds_check {
	when .Skips in C {
		#partial switch a {
		case .Skip:
			end_tok := tape.Token{lo = w.tree.sections[sec_idx].close_hi, kind = .End}
			if give(w, hs, end_tok, on) == .Stop {
				return stopped(end_tok.lo), true
			}
			return 0, false
		case .Rest:
			return 0, true
		case .Keep:
			when .Keeps in C {
				return keep_section(w, hs, sec_idx, sec_tok, false, on)
			}
		case .Keep_Stubs:
			when .Keeps in C {
				return keep_section(w, hs, sec_idx, sec_tok, true, on)
			}
		}
	}
	return stopped(sec_tok.lo), true
}

@(private)
emit_section_body :: proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	sec_idx: u32,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Walk_Result, bool) #no_bounds_check {
	t := w.tree
	sec := &t.sections[sec_idx]
	for e := sec.first; e != NIL; e = t.entries[e].next {
		if r, stop := emit_entry(w, hs, e, on); stop {
			return r, true
		}
	}
	end_tok := tape.Token{lo = sec.close_hi, kind = .End}
	if give(w, hs, end_tok, on) == .Stop {
		return stopped(end_tok.lo), true
	}
	return 0, false
}

@(private = "file")
emit_entry :: #force_inline proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	e_idx: u32,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Walk_Result, bool) #no_bounds_check {
	t := w.tree
	ent := &t.entries[e_idx]
	if ent.notes != 0 {
		en := t.notes[ent.notes - 1]
		if r, stop := give_comments(w, hs, en.head, en.heads, .Comment, on); stop {
			return r, true
		}
	}
	ka := give(w, hs, ent.key, on)
	if ka == .Stop {
		return stopped(ent.key.lo + u64(ent.key.n)), true
	}
	if ka != .Skip {
		if give(w, hs, ent.val, on) == .Stop {
			return stopped(ent.val.lo + u64(ent.val.n)), true
		}
	}
	if ent.notes != 0 {
		if r, stop := give_inline(w, hs, t.notes[ent.notes - 1].inline, on); stop {
			return r, true
		}
	}
	return 0, false
}

// Handles `.Keep` / `.Keep_Stubs` on the root or a section object.
@(private = "file")
keep_container :: #force_inline proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	sec_idx: u32,
	open_tok: tape.Token,
	$IS_ROOT: bool,
	$STUBS: bool,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (r: hook.Walk_Result, done: bool) {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	when STUBS {
		return keep_container_walk(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 3), w, hs, sec_idx, open_tok, IS_ROOT, on)
	} else {
		return keep_container_walk(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 2), w, hs, sec_idx, open_tok, IS_ROOT, on)
	}
}

@(private)
keep_section :: #force_inline proc(
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	sec_idx: u32,
	sec_tok: tape.Token,
	$STUBS: bool,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (r: hook.Walk_Result, done: bool) {
	return keep_container(w, hs, sec_idx, sec_tok, false, STUBS, on)
}

@(private = "file")
keep_container_walk :: proc(
	$Inner: typeid,
	$of: proc "contextless" (h: rawptr) -> rawptr,
	$keep_fn: proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	w: ^Walk($H, $C),
	hs: ^hook.Regs,
	sec_idx: u32,
	open_tok: tape.Token,
	$IS_ROOT: bool,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (r: hook.Walk_Result, done: bool) {
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	inner_on :: #force_inline proc "contextless" (ih: ^Inner, s: hook.Regs, tok: tape.Token) -> (hook.Regs, hook.Action) {
		return keep_fn(ih, s, tok)
	}
	iw := Walk(Inner, IC){
		tree  = w.tree,
		hooks = (^Inner)(of(w.hooks)),
	}
	when .Rooms in IC {
		iw.rooms = hook.rooms_end(iw.hooks)
	}
	stop := false
	if give(&iw, hs, open_tok, inner_on) == .Stop {
		r, stop = stopped(open_tok.lo), true
	} else {
		when IS_ROOT {
			r = emit_root_body(&iw, hs, inner_on)
			stop = u8(r) != 0
		} else {
			r, stop = emit_section_body(&iw, hs, sec_idx, inner_on)
		}
	}
	if iw.failed {
		w.failed = true
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(w.hooks)
	}
	if stop {
		return r, true
	}
	end_lo := u64(len(w.tree.src)) when IS_ROOT else w.tree.sections[sec_idx].close_hi
	end_tok := tape.Token{lo = end_lo, kind = .End}
	if give(w, hs, end_tok, on) == .Stop {
		return stopped(end_tok.lo), true
	}
	return 0, false
}

// Direct flat-tape emitter for comment-free, non-saturated `build.Builder` documents (zero hook dispatch overhead).
@(private = "file")
emit_builder_direct :: proc(t: ^Ini_Tree, hs: ^hook.Regs, total_nodes: int) -> hook.Walk_Result #no_bounds_check {
	entries := raw_data(t.entries)
	sections := raw_data(t.sections)
	dst := ([^]tape.Node)(uintptr(hs.a))
	dst[0] = tape.Node{
		lo       = 0,
		n        = u32(total_nodes),
		kind     = .Object,
		role     = .Value,
		spelling = u16(int(t.root_count) + len(t.sections)),
	}
	di := 1
	for e := t.root_first; e != NIL; e = entries[e].next {
		ent := &entries[e]
		dst[di] = ent.key
		dst[di + 1] = ent.val
		di += 2
	}
	for sec_i in 0 ..< len(t.sections) {
		sec := &sections[sec_i]
		dst[di] = sec.key
		dst[di + 1] = tape.Node{
			lo       = sec.open_lo,
			n        = 1 + 2 * sec.count,
			kind     = .Object,
			role     = .Value,
			spelling = u16(sec.count),
		}
		di += 2
		for e := sec.first; e != NIL; e = entries[e].next {
			ent := &entries[e]
			dst[di] = ent.key
			dst[di + 1] = ent.val
			di += 2
		}
	}
	hs.a = u64(uintptr(dst[di:]))
	return 0
}

@(private = "file")
fast_give_comments :: #force_inline proc "contextless" (
	h: ^build.Builder,
	s: ^hook.Regs,
	comments: [^]Comment,
	from, count: u32,
	role: tape.Role,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Walk_Result, bool) #no_bounds_check {
	for k in 0 ..< count {
		c := comments[from + k]
		a: hook.Action
		s^, a = on(h, s^, comment_token(c, role))
		if a == .Stop {
			return stopped(c.lo + u64(c.n)), true
		}
	}
	return 0, false
}

@(private = "file")
fast_give_inline :: #force_inline proc "contextless" (
	h: ^build.Builder,
	s: ^hook.Regs,
	ic: Comment,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Walk_Result, bool) {
	if ic.n != 0 {
		a: hook.Action
		s^, a = on(h, s^, comment_token(ic, .Comment_Inline))
		if a == .Stop {
			return stopped(ic.lo + u64(ic.n)), true
		}
	}
	return 0, false
}

// Pre-sized fast emitter for `build.Builder` (no per-token room or level checks).
@(private = "file")
emit_builder_fast :: proc(
	w: ^Walk(build.Builder, build.BUILDER_CAPS),
	hs: ^hook.Regs,
	$HAS_NOTES: bool,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result #no_bounds_check {
	t := w.tree
	h := w.hooks
	entries := raw_data(t.entries)
	sections := raw_data(t.sections)
	when HAS_NOTES {
		notes := raw_data(t.notes)
		comments := raw_data(t.comments)
	}
	s := hs^
	defer hs^ = s

	when HAS_NOTES {
		if t.root_notes != 0 {
			rn := notes[t.root_notes - 1]
			if r, stop := fast_give_comments(h, &s, comments, rn.head, rn.heads, .Comment, on); stop {
				return r
			}
		}
	}
	s, _ = on(h, s, tape.Token{lo = 0, kind = .Object, role = .Value})

	for e := t.root_first; e != NIL; e = entries[e].next {
		ent := &entries[e]
		when HAS_NOTES {
			if ent.notes != 0 {
				en := notes[ent.notes - 1]
				if r, stop := fast_give_comments(h, &s, comments, en.head, en.heads, .Comment, on); stop {
					return r
				}
			}
		}
		s, _ = on(h, s, ent.key)
		s, _ = on(h, s, ent.val)
		when HAS_NOTES {
			if ent.notes != 0 {
				if r, stop := fast_give_inline(h, &s, notes[ent.notes - 1].inline, on); stop {
					return r
				}
			}
		}
	}

	for sec_i in 0 ..< len(t.sections) {
		sec := &sections[sec_i]
		when HAS_NOTES {
			if sec.notes != 0 {
				sn := notes[sec.notes - 1]
				if r, stop := fast_give_comments(h, &s, comments, sn.head, sn.heads, .Comment, on); stop {
					return r
				}
			}
		}
		s, _ = on(h, s, sec.key)
		s, _ = on(h, s, tape.Token{lo = sec.open_lo, kind = .Object, role = .Value})
		for e := sec.first; e != NIL; e = entries[e].next {
			ent := &entries[e]
			when HAS_NOTES {
				if ent.notes != 0 {
					en := notes[ent.notes - 1]
					if r, stop := fast_give_comments(h, &s, comments, en.head, en.heads, .Comment, on); stop {
						return r
					}
				}
			}
			s, _ = on(h, s, ent.key)
			s, _ = on(h, s, ent.val)
			when HAS_NOTES {
				if ent.notes != 0 {
					if r, stop := fast_give_inline(h, &s, notes[ent.notes - 1].inline, on); stop {
						return r
					}
				}
			}
		}
		s, _ = on(h, s, tape.Token{lo = sec.close_hi, kind = .End})
		when HAS_NOTES {
			if sec.notes != 0 {
				if r, stop := fast_give_inline(h, &s, notes[sec.notes - 1].inline, on); stop {
					return r
				}
			}
		}
	}

	when HAS_NOTES {
		if t.root_foot_n > 0 {
			if r, stop := fast_give_comments(h, &s, comments, t.root_foot_lo, t.root_foot_n, .Comment_Foot, on); stop {
				return r
			}
		}
	}
	s, _ = on(h, s, tape.Token{lo = u64(len(t.src)), kind = .End})
	return 0
}
