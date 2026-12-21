package ini

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Framed record iteration over INI texts:
// - `.Concatenated`: the whole text is one record (0 records when empty).
// - `.Members`: each member of root (global keys and `[section]` objects), or of the section reached by `path`.

Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	held:          ^Ini_Tree,
	target_sec:    u32, // `NIL` = root members, else section index whose entries are yielded
	next_entry:    u32, // next global or section entry index (`NIL` when exhausted)
	next_sec:      u32, // next root section index (only when `target_sec == NIL`)
}

records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Ini, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec = spec
	r.target_sec = NIL
	r.next_entry = NIL
	r.allocator = context.allocator
	allowed := build.Framings{.Concatenated, .Members}
	_ = build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, allowed, {.Concatenated}, records_close)
	return
}

@(private = "file")
records_close :: proc(records: ^tape.Records) {
	r := (^Records)(records)
	if r.held != nil {
		backing := r.held.budget.backing
		tree_destroy(r.held)
		free(r.held, backing)
		r.held = nil
	}
}

@(private = "file")
ini_held_bytes :: proc "contextless" (records: ^tape.Records) -> u64 {
	r := (^Records)(records)
	return r.held.budget.held if r.held != nil else 0
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	walk_fn :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate_tree(r, out, &FORMATS[r.spec], &RULES, allocator, record_frame, walk_fn)
}

@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	walk_fn :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_next_tree(r, out, &FORMATS[r.spec], &RULES, allocator, record_frame, walk_fn)
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	walk_fn :: #force_inline proc(r: ^Records, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, h, regs, a, ctx, build.scanner_key_skip_hook)
	}
	return build.records_scan_tree(r, demand, out, docs, &FORMATS[r.spec], &RULES, read, allocator, true, build.default_node_bound, record_frame, walk_fn, build.spelled_present, held_bytes = ini_held_bytes)
}

@(private = "file")
record_frame :: proc(r: ^Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	if r.framing == .Concatenated {
		return build.record_frame_concat(&r.records)
	}
	if r.at == .Done || (r.at == .Start && !members_open(r)) {
		return 0, 0, false
	}
	n := u64(len(r.src))
	t := r.held
	if r.next_entry != NIL {
		ent := &t.entries[r.next_entry]
		r.key = ent.key
		head, _ := tape.bounds_string_quoted(r.src, ent.val)
		return ent.val.lo - u64(head), n, true
	}
	if r.target_sec == NIL && int(r.next_sec) < len(t.sections) {
		sec := &t.sections[r.next_sec]
		r.key = sec.key
		return u64(sec.open_lo), n, true
	}
	r.at = .Done
	return 0, 0, false
}

@(private = "file")
probe_entry_slot :: #force_inline proc "contextless" (t: ^Ini_Tree, slots: []u32, mask: u32, kbytes: []u8) -> (slot: u32, found: bool) #no_bounds_check {
	s := tape.text_hash(kbytes, t.seed) & mask
	for slots[s] != 0 {
		if token_eq_bytes(t.src, t.entries[slots[s] - 1].key, kbytes) {
			return s, true
		}
		s = (s + 1) & mask
	}
	return s, false
}

@(private = "file")
dedup_entry_list :: proc(t: ^Ini_Tree, head: ^u32, keep_last: bool, allocator: runtime.Allocator) -> (kept: u32, ok: bool) #no_bounds_check {
	count := 0
	for e := head^; e != NIL; e = t.entries[e].next {
		count += 1
	}
	kept = u32(count)
	if count <= 1 {
		return kept, true
	}
	if count > max(int) / 4 {
		return 0, false
	}
	small_slots: [64]u32
	slots: []u32
	if count <= 32 {
		slots = small_slots[:]
	} else {
		size := 64
		for size < count * 2 {
			size *= 2
		}
		aerr: runtime.Allocator_Error
		slots, aerr = make([]u32, size, allocator)
		if aerr != nil || len(slots) < size {
			delete(slots, allocator)
			return 0, false
		}
	}
	defer if count > 32 {
		delete(slots, allocator)
	}
	mask := u32(len(slots) - 1)

	if !keep_last {
		prev := NIL
		for cur := head^; cur != NIL; {
			next := t.entries[cur].next
			kt := t.entries[cur].key
			s, found := probe_entry_slot(t, slots, mask, t.src[kt.lo:][:kt.n])
			if found {
				t.entries[prev].next = next
				kept -= 1
			} else {
				slots[s] = cur + 1
				prev = cur
			}
			cur = next
		}
		return kept, true
	}

	// Pass 1: record the latest entry index for every key.
	for cur := head^; cur != NIL; cur = t.entries[cur].next {
		kt := t.entries[cur].key
		s, _ := probe_entry_slot(t, slots, mask, t.src[kt.lo:][:kt.n])
		slots[s] = cur + 1
	}
	// Pass 2: unlink any entry that is not the latest for its key.
	prev := NIL
	for cur := head^; cur != NIL; {
		next := t.entries[cur].next
		kt := t.entries[cur].key
		s, _ := probe_entry_slot(t, slots, mask, t.src[kt.lo:][:kt.n])
		if slots[s] != cur + 1 {
			if prev == NIL {
				head^ = next
			} else {
				t.entries[prev].next = next
			}
			kept -= 1
		} else {
			prev = cur
		}
		cur = next
	}
	return kept, true
}

@(private = "file")
members_open :: proc(r: ^Records) -> bool {
	when size_of(int) > size_of(u32) {
		if len(r.src) > int(max(u32)) {
			r.err, r.at = runtime.Allocator_Error.Out_Of_Memory, .Done
			return false
		}
	}
	backing := r.opts.scratch if r.opts.scratch.procedure != nil else r.allocator
	if r.opts.budget.memory > 0 && u64(size_of(Ini_Tree)) > r.opts.budget.memory {
		r.err, r.at = tape.Exceeded{kind = .Memory}, .Done
		return false
	}
	r.at = .Open
	t, aerr := new(Ini_Tree, backing)
	if aerr != nil || t == nil {
		r.err, r.at = aerr if aerr != nil else .Out_Of_Memory, .Done
		return false
	}
	tree_alloc := hook.memory_budget(&t.budget) if r.opts.budget.memory > 0 else backing
	tree_init(t, r.src, tree_alloc, pre_size = (r.opts.budget.memory == 0))
	t.budget = {backing = backing, limit = r.opts.budget.memory, held = u64(size_of(Ini_Tree))} if r.opts.budget.memory > 0 else {backing = backing}
	r.held = t
	ok := false
	defer if !ok {
		records_close(&r.records)
	}
	eff_dups := r.opts.dups if r.opts.dups != .Default else .Last
	parse_opts := r.opts
	parse_opts.dups = eff_dups
	parse_opts.budget.nodes = 0
	if v := parse_ini(t, r.src, parse_opts, false); v != 0 {
		_, walk_err, _ := hook.walk_error(v, &RULES)
		r.err, r.at = hook.memory_budget_error(&t.budget, walk_err), .Done
		return false
	}

	if len(r.path) == 0 {
		r.target_sec = NIL
		if t.maybe_dups && (eff_dups == .First || eff_dups == .Last) {
			if _, dok := dedup_entry_list(t, &t.root_first, eff_dups == .Last, tree_alloc); !dok {
				r.err, r.at = hook.memory_budget_error(&t.budget, .Out_Of_Memory), .Done
				return false
			}
			for &sec in t.sections {
				kept, sok := dedup_entry_list(t, &sec.first, eff_dups == .Last, tree_alloc)
				if !sok {
					r.err, r.at = hook.memory_budget_error(&t.budget, .Out_Of_Memory), .Done
					return false
				}
				sec.count = kept
			}
		}
		r.next_entry = t.root_first
		r.next_sec = 0
		ok = true
		return true
	}

	// Resolve `r.path` inside the 2-level INI tree.
	s0, ok0 := r.path[0].(tape.Name)
	if !ok0 {
		r.at = .Done
		return false
	}
	name0 := transmute([]u8)string(s0)
	idx, kind, found := root_lookup(t, name0, tape.text_hash(name0, t.seed))
	if !found {
		r.at = .Done
		return false
	}
	if kind == .Global {
		if len(r.path) == 1 {
			r.err = tape.Bad_Option{"framing"}
		}
		r.at = .Done
		return false
	}
	sec := &t.sections[idx]
	if len(r.path) == 1 {
		r.target_sec = idx
		if t.maybe_dups && (eff_dups == .First || eff_dups == .Last) {
			kept, sok := dedup_entry_list(t, &sec.first, eff_dups == .Last, tree_alloc)
			if !sok {
				r.err, r.at = hook.memory_budget_error(&t.budget, .Out_Of_Memory), .Done
				return false
			}
			sec.count = kept
		}
		r.next_entry = sec.first
		ok = true
		return true
	}
	if len(r.path) == 2 {
		if s1, ok1 := r.path[1].(tape.Name); ok1 {
			name1 := transmute([]u8)string(s1)
			for e := sec.first; e != NIL; e = t.entries[e].next {
				if token_eq_bytes(r.src, t.entries[e].key, name1) {
					r.err = tape.Bad_Option{"framing"}
					break
				}
			}
		}
	}
	r.at = .Done
	return false
}

@(private = "file")
record_walk :: proc(
	r: ^Records,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (walked: build.Record_Walk) {
	if r.framing != .Concatenated {
		return member_walk(r, h, regs, on)
	}
	walk_one :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^H, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, rec.opts, hh, rg, a, c, on)
	}
	walk_none :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^hook.No_Hooks, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, rec.opts, hh, rg, a, c, hook.no_hook)
	}
	return build.record_walk_concat(&r.records, h, regs, allocator, ctx, walk_one, walk_none)
}

@(private = "file")
member_walk :: proc(
	r: ^Records,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (walked: build.Record_Walk) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	t := r.held
	hs := regs^
	defer regs^ = hs

	if r.next_entry != NIL {
		ent := &t.entries[r.next_entry]
		r.next_entry = ent.next
		_, tail := tape.bounds_string_quoted(r.src, ent.val)
		end := ent.val.lo + u64(ent.val.n) + u64(tail)
		res := hook.walk_result(end, 0)
		when H != hook.No_Hooks {
			w := Walk(H, C){tree = t, hooks = h}
			if give(&w, &hs, ent.val, on) == .Stop {
				res = hook.walk_result(end, hook.WALK_NO_MEMORY if w.failed else hook.WALK_STOPPED)
			}
		}
		walked.res, walked.hi, walked.ok = res, end, true
		r.pos, r.at = end, .After
		return
	}

	sec_idx := r.next_sec
	r.next_sec += 1
	sec := &t.sections[sec_idx]
	res: hook.Walk_Result
	nodes_exceeded := false
	if max_nodes := u64(r.opts.budget.nodes); max_nodes != 0 && 1 + 2 * u64(sec.count) > max_nodes {
		used := u64(1)
		exceed_at := u64(sec.open_lo)
		for e := sec.first; e != NIL; e = t.entries[e].next {
			used += 2
			if used > max_nodes {
				exceed_at = t.entries[e].key.lo
				break
			}
		}
		res = hook.walk_result(exceed_at, hook.WALK_NODES)
		nodes_exceeded = true
	}
	if !nodes_exceeded {
		when H == hook.No_Hooks {
			res = hook.walk_result(u64(sec.close_hi), 0)
		} else {
			w := Walk(H, C){tree = t, hooks = h}
			sec_tok := tape.Token{lo = u64(sec.open_lo), kind = .Object, role = .Value}
			a := give(&w, &hs, sec_tok, on)
			if a == .Next {
				stop: bool
				res, stop = emit_section_body(&w, &hs, sec_idx, on)
				if !stop {
					res = hook.walk_result(u64(sec.close_hi), 0)
				}
			} else {
				kr, _ := handle_section_action(&w, &hs, a, sec_idx, sec_tok, on)
				res = kr if u8(kr) != 0 else hook.walk_result(u64(sec.close_hi), 0)
			}
			if u8(res) == hook.WALK_STOPPED && w.failed {
				res = hook.walk_result(u64(res) >> 16, hook.WALK_NO_MEMORY)
			}
		}
	}
	hi := u64(sec.close_hi)
	walked.res, walked.hi, walked.ok = res, hi, true
	r.pos, r.at = hi, .After
	return
}
