package ini

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Framed record iteration over INI texts:
// - `.Concatenated`: the whole text is one record (0 records when empty).
// - `.Members`: each member of root (global keys and `[section]` objects), or of the section reached by `path`.

Records :: struct {
	using records:  tape.Records,
	spec:           Spec,
	held:           ^Ini_Tree,
	tree_allocator: runtime.Allocator,
	tree_budget:    hook.Memory_Budget,
	target_sec:     u32, // `NIL` = root members, else section index whose entries are yielded
	next_entry:     u32, // next global or section entry index (`NIL` when exhausted)
	next_sec:       u32, // next root section index (only when `target_sec == NIL`)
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
		tree_destroy(r.held)
		free(r.held, r.tree_allocator)
		r.held = nil
	}
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if r.spec > max(Spec) {
		return 0
	}
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"))
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate(r, out, &FORMATS[r.spec], &RULES, allocator, frame, walk_fn)
}

@(require_results)
records_find :: proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	if r.spec > max(Spec) {
		return 0
	}
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"))
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), h, regs, a, ctx, build.finder_key_skip_hook)
	}
	return build.records_find(r, path, out, answers, &FORMATS[r.spec], &RULES, read, allocator, tape.number_respell, nil, frame, walk_fn)
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	if r.spec > max(Spec) {
		return 0
	}
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"))
	}
	walk_fn :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		h.scattered = true
		return record_walk(container_of(r, Records, "records"), h, regs, a, ctx, build.scanner_key_skip_hook)
	}
	n := build.records_scan(r, demand, out, docs, &FORMATS[r.spec], &RULES, read, allocator, nil, node_bound, frame, walk_fn)
	for &doc in docs[:n] {
		doc, _ = spelled_present(doc, nil)
	}
	return n
}

@(private = "file")
record_frame :: proc(r: ^Records) -> (lo, cut: u64, ok: bool) {
	n := u64(len(r.src))
	if r.at == .Done {
		return 0, 0, false
	}
	if r.framing == .Concatenated {
		if p := r.opts.pieces; p != nil && !p.last {
			r.at, r.pos = .Open, 0
			return 0, 0, false
		}
		if r.pos >= n {
			r.at = .Done
			return 0, 0, false
		}
		lo = u64(spell.bom_length(r.src)) if r.pos == 0 else r.pos
		return lo, n, true
	}
	if r.at == .Start && !members_open(r) {
		return 0, 0, false
	}
	t := r.held
	if r.next_entry != NIL {
		ent := &t.entries[r.next_entry]
		r.key = ent.key
		head, _ := bounds(r.src, ent.val)
		return ent.val.lo - u64(head), n, true
	}
	if r.target_sec == NIL && int(r.next_sec) < len(t.sections) {
		sec := &t.sections[r.next_sec]
		r.key = sec.key
		return sec.open_lo, n, true
	}
	r.at = .Done
	return 0, 0, false
}

@(private = "file")
probe_entry_slot :: #force_inline proc "contextless" (t: ^Ini_Tree, slots: []u32, mask: u32, kbytes: []u8) -> (slot: u32, found: bool) #no_bounds_check {
	s := tape.text_hash(kbytes) & mask
	for slots[s] != 0 {
		if token_eq_bytes(t.src, t.entries[slots[s] - 1].key, kbytes) {
			return s, true
		}
		s = (s + 1) & mask
	}
	return s, false
}

@(private = "file")
dedup_entry_list :: proc(t: ^Ini_Tree, head: ^u32, keep_last: bool, allocator: runtime.Allocator) -> bool #no_bounds_check {
	count := 0
	for e := head^; e != NIL; e = t.entries[e].next {
		count += 1
	}
	if count <= 1 {
		return true
	}
	if count < 32 {
		prev := NIL
		for cur := head^; cur != NIL; {
			next := t.entries[cur].next
			kt := t.entries[cur].key
			kbytes := t.src[kt.lo:][:kt.n]
			drop := false
			if !keep_last {
				for scan := head^; scan != cur; scan = t.entries[scan].next {
					if token_eq_bytes(t.src, t.entries[scan].key, kbytes) {
						drop = true
						break
					}
				}
			} else {
				for scan := next; scan != NIL; scan = t.entries[scan].next {
					if token_eq_bytes(t.src, t.entries[scan].key, kbytes) {
						drop = true
						break
					}
				}
			}
			if drop {
				if prev == NIL {
					head^ = next
				} else {
					t.entries[prev].next = next
				}
			} else {
				prev = cur
			}
			cur = next
		}
		return true
	}

	if count > max(int) / 4 {
		return false
	}
	size := 64
	for size < count * 2 {
		size *= 2
	}
	slots, aerr := make([]u32, size, allocator)
	if aerr != nil || len(slots) < size {
		delete(slots, allocator)
		return false
	}
	defer delete(slots, allocator)
	mask := u32(size - 1)

	if !keep_last {
		prev := NIL
		for cur := head^; cur != NIL; {
			next := t.entries[cur].next
			kt := t.entries[cur].key
			s, found := probe_entry_slot(t, slots, mask, t.src[kt.lo:][:kt.n])
			if found {
				t.entries[prev].next = next
			} else {
				slots[s] = cur + 1
				prev = cur
			}
			cur = next
		}
		return true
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
		} else {
			prev = cur
		}
		cur = next
	}
	return true
}

@(private = "file")
members_open :: proc(r: ^Records) -> bool {
	when size_of(int) > size_of(u32) {
		if len(r.src) > int(max(u32)) {
			r.err, r.at = runtime.Allocator_Error.Out_Of_Memory, .Done
			return false
		}
	}
	tree_alloc := hook.scratch(r.opts, r.allocator, &r.tree_budget)
	r.tree_allocator = tree_alloc
	r.at = .Open
	t, aerr := new(Ini_Tree, tree_alloc)
	if aerr != nil || t == nil {
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, aerr if aerr != nil else .Out_Of_Memory), .Done
		return false
	}
	tree_init(t, r.src, tree_alloc, pre_size = (r.opts.budget.memory == 0))
	r.held = t
	parse_opts := r.opts
	parse_opts.budget.nodes = 0
	if v := parse_ini(t, r.src, parse_opts, false); v != 0 {
		_, walk_err, _ := hook.walk_error(v, &RULES)
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, walk_err), .Done
		return false
	}

	eff_dups := r.opts.dups if r.opts.dups != .Default else .Last

	if len(r.path) == 0 {
		r.target_sec = NIL
		if eff_dups == .First || eff_dups == .Last {
			if !dedup_entry_list(t, &t.root_first, eff_dups == .Last, tree_alloc) {
				r.err, r.at = hook.memory_budget_error(&r.tree_budget, .Out_Of_Memory), .Done
				return false
			}
		}
		r.next_entry = t.root_first
		r.next_sec = 0
		return true
	}

	// Resolve `r.path` inside the 2-level INI tree.
	s0, ok0 := r.path[0].(tape.Name)
	if !ok0 {
		r.at = .Done
		return false
	}
	name0 := transmute([]u8)string(s0)
	idx, kind, found := root_lookup(t, name0, tape.text_hash(name0))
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
		if eff_dups == .First || eff_dups == .Last {
			if !dedup_entry_list(t, &sec.first, eff_dups == .Last, tree_alloc) {
				r.err, r.at = hook.memory_budget_error(&r.tree_budget, .Out_Of_Memory), .Done
				return false
			}
		}
		r.next_entry = sec.first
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
	_, err, _ := walk_text(r.src, r.opts, h, regs, allocator, ctx, on)
	if err == nil {
		walked.res = hook.walk_result(u64(len(r.src)), 0)
	} else if fault, is_fault := err.(tape.Fault); is_fault {
		r.err, r.at = fault, .Done
		return
	} else {
		none: hook.No_Hooks
		none_regs: hook.Regs
		if _, e, _ := walk_text(r.src, r.opts, &none, &none_regs, allocator, ctx, hook.no_hook); e != nil {
			r.err, r.at = e, .Done
			return
		}
		walked.res = record_refusal(err)
	}
	walked.hi, walked.ok = u64(len(r.src)), true
	r.pos, r.at = walked.hi, .After
	return
}

@(private = "file")
record_refusal :: proc "contextless" (err: tape.Error) -> hook.Walk_Result {
	#partial switch e in err {
	case tape.Exceeded:
		#partial switch e.kind {
		case .Depth: return hook.walk_result(e.at, hook.WALK_TOO_DEEP)
		case .Steps: return hook.walk_result(e.at, hook.WALK_STEPS)
		case .Nodes: return hook.walk_result(e.at, hook.WALK_NODES)
		}
	}
	return hook.walk_result(0, hook.WALK_NO_MEMORY)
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
		_, tail := bounds(r.src, ent.val)
		end := ent.val.lo + u64(ent.val.n) + u64(tail)
		res := hook.walk_result(end, 0)
		when H != hook.No_Hooks {
			w := Walk(H, C){tree = t, hooks = h}
			when .Rooms in C {
				w.rooms = hook.rooms_end(h)
			}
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
	// Non-`.Rooms` hooks enforce `budget.nodes` per record here (`.Rooms` hooks enforce via `Builder.most`).
	nodes_exceeded := false
	when .Rooms not_in C {
		if max_nodes := u64(r.opts.budget.nodes); max_nodes != 0 && 1 + 2 * u64(sec.count) > max_nodes {
			used := u64(1)
			exceed_at := sec.open_lo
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
	}
	if !nodes_exceeded {
		when H == hook.No_Hooks {
			res = hook.walk_result(sec.close_hi, 0)
		} else {
			w := Walk(H, C){tree = t, hooks = h}
			when .Rooms in C {
				w.rooms = hook.rooms_end(h)
			}
			sec_tok := tape.Token{lo = sec.open_lo, kind = .Object, role = .Value}
			a := give(&w, &hs, sec_tok, on)
			if a == .Next {
				stop: bool
				res, stop = emit_section_body(&w, &hs, sec_idx, on)
				if !stop {
					res = hook.walk_result(sec.close_hi, 0)
				}
			} else {
				when .Skips in C {
					#partial switch a {
					case .Skip:
						end_tok := tape.Token{lo = sec.close_hi, kind = .End}
						if give(&w, &hs, end_tok, on) == .Stop {
							res = hook.walk_result(end_tok.lo, hook.WALK_STOPPED)
						} else {
							res = hook.walk_result(sec.close_hi, 0)
						}
					case .Rest:
						res = hook.walk_result(sec.close_hi, 0)
					case .Keep:
						when .Keeps in C {
							kr, _ := keep_section(&w, &hs, sec_idx, sec_tok, false, on)
							res = kr if u8(kr) != 0 else hook.walk_result(sec.close_hi, 0)
						} else {
							res = hook.walk_result(sec.open_lo, hook.WALK_STOPPED)
						}
					case .Keep_Stubs:
						when .Keeps in C {
							kr, _ := keep_section(&w, &hs, sec_idx, sec_tok, true, on)
							res = kr if u8(kr) != 0 else hook.walk_result(sec.close_hi, 0)
						} else {
							res = hook.walk_result(sec.open_lo, hook.WALK_STOPPED)
						}
					case:
						res = hook.walk_result(sec.open_lo, hook.WALK_STOPPED)
					}
				} else {
					res = hook.walk_result(sec.open_lo, hook.WALK_STOPPED)
				}
			}
			if u8(res) == hook.WALK_STOPPED && w.failed {
				res = hook.walk_result(u64(res) >> 16, hook.WALK_NO_MEMORY)
			}
		}
	}
	hi := sec.close_hi if u8(res) == 0 else u64(len(r.src))
	walked.res, walked.hi, walked.ok = res, hi, true
	r.pos, r.at = hi, .After
	return
}
