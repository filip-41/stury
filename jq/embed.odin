package jq

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// Cross-language `~<lang>(...)` compilation, trampoline execution (`Embed_Frame`),
// backward demand & static-path composition, and `jq.embed_provider()`.
// Zero cross-imports of `sql/`, `jsonpath/`, or `engine/`.

// ---- Compile-time resolution of `~<lang>(...)` inside `jq` ----

@(private)
resolve_embed_call :: proc(r: ^Resolver, n: ^Node, w: Work) {
	if len(n.args) < 1 || len(n.args) > 2 {
		compile_error(r, n, "%s/%d: embedded query takes 1 or 2 arguments", n.name, len(n.args))
		return
	}
	lang, is_format, tag_ok := query.embed_lang_from_tag(n.name[1:])
	if !tag_ok {
		if is_format {
			compile_error(
				r,
				n,
				"%s(...) is a data format, not a query language; supported embedded query languages are ~sql, ~jq, ~jsonpath, ~css",
				n.name,
			)
		} else {
			compile_error(
				r,
				n,
				"unknown embedded query language %s; supported: ~sql, ~jq, ~jsonpath, ~css",
				n.name,
			)
		}
		return
	}
	if r.opts.embed == nil {
		compile_error(r, n, "%s(...) requires an Embed_Registry", n.name)
		return
	}
	arg0 := n.args[0]
	if arg0 == nil || arg0.kind != .Literal || arg0.value.kind != .String {
		compile_error(r, n, "%s(...) query string must be a compile-time constant string literal", n.name)
		return
	}
	src_str := query.text_of(arg0.value)

	// Gather visible lexical variables + globals (for `$var` / `--with` resolution) and static arg-2 binding keys.
	visible := make([dynamic]string, 0, 16)
	defer delete(visible)
	for e := w.scope; e != nil; e = e.parent {
		if (e.kind == .Var || e.kind == .Global) && e.name != "" && !slice.contains(visible[:], e.name) {
			append(&visible, e.name)
		}
	}
	for i := 2; i < len(r.prog.globals); i += 1 {
		g := r.prog.globals[i]
		if g != "" && !slice.contains(visible[:], g) {
			append(&visible, g)
		}
	}

	aux_names := make([dynamic]string, 0, 8)
	defer delete(aux_names)
	arg2_static_keys := make([dynamic]string, 0, 8)
	defer delete(arg2_static_keys)
	has_arg2 := len(n.args) == 2
	arg2_is_static_obj := false
	if has_arg2 && n.args[1] != nil && n.args[1].kind == .Object {
		arg2_is_static_obj = true
		for i := 0; i < len(n.args[1].args); i += 2 {
			k := n.args[1].args[i]
			if k != nil && k.kind == .Literal && k.value.kind == .String {
				ks := query.text_of(k.value)
				if ks != "" {
					if !slice.contains(arg2_static_keys[:], ks) {
						append(&arg2_static_keys, ks)
					}
					if !slice.contains(aux_names[:], ks) {
						append(&aux_names, ks)
					}
					if !slice.contains(visible[:], ks) {
						append(&visible, ks)
					}
				}
			} else {
				arg2_is_static_obj = false
			}
		}
	}

	ep, eerr := query.compile_embed(r.opts.embed, lang, {
		mode            = .Stream,
		src             = src_str,
		max_depth       = r.opts.max_depth,
		aux_names       = aux_names[:],
		visible_vars    = visible[:],
		embed_depth     = r.opts.embed_depth,
		max_embed_depth = r.opts.max_embed_depth,
		registry        = r.opts.embed,
		allocator       = r.backing,
	})
	if eerr.kind != .None {
		defer query.destroy_embed_compile_error(&eerr)
		compile_error(r, arg0, "%s: %s", n.name, eerr.message)
		return
	}

	// Resolve every `referenced_var` of the embedded query against outer lexical scope & globals (catching typos at compile time).
	binds := make([dynamic]Embed_Var_Binding, 0, len(ep.referenced_vars))
	ok_binds := true
	for rv in ep.referenced_vars {
		// If provided by static arg-2 bindings object, arg 2 supplies it at runtime.
		if has_arg2 && slice.contains(arg2_static_keys[:], rv) {
			continue
		}
		if e := lookup(w.scope, .Var, rv, 0); e != nil {
			if e.kind == .Global {
				append(&binds, Embed_Var_Binding{name = strings.clone(rv), ref = {kind = .None}, value = e.value})
			} else {
				append(&binds, Embed_Var_Binding{name = strings.clone(rv), ref = {hops = w.depth - e.depth, slot = e.slot, kind = .Var}})
			}
			continue
		}
		found_g := false
		for g, gi in r.prog.globals {
			if g == rv {
				append(&binds, Embed_Var_Binding{name = strings.clone(rv), ref = {slot = u16(gi), kind = .Global}})
				found_g = true
				break
			}
		}
		if found_g {
			continue
		}
		// If a dynamic 2nd-arg bindings expression was given, allow runtime resolution from that object.
		if has_arg2 && !arg2_is_static_obj {
			continue
		}
		compile_error(r, n, "$%s referenced in %s(...) is not defined", rv, n.name)
		ok_binds = false
	}
	if !ok_binds {
		query.destroy_embed_program(&ep)
		return
	}
	if len(r.embeds) >= int(max(u16)) {
		query.destroy_embed_program(&ep)
		compile_error(r, n, "too many embedded queries in program")
		return
	}
	idx := len(r.embeds)
	append(&r.embeds, Embed_Slot{
		prog     = ep,
		bindings = binds[:],
		has_arg2 = has_arg2,
	})
	n.slots = u16(idx)
	n.builtin = &EMBED_BUILTIN_2 if has_arg2 else &EMBED_BUILTIN_1
}

// ---- Runtime trampoline (`Embed_Frame`) ----

@(private)
Embed_Frame :: struct {
	using frame: Frame,
	results:     []query.Value,
	i:           int,
	alloc:       runtime.Allocator,
}

@(private)
start_embed :: proc(m: ^Machine, r: ^Regs, n: ^Node, bindings_val: query.Value) {
	h := m.h
	if int(n.slots) >= len(m.prog.embeds) {
		raise_text(m, "invalid embedded query slot")
		finish(m, r, .Fail)
		return
	}
	cap_d := query.effective_embed_depth(m.max_embed_depth)
	if m.embed_depth >= cap_d {
		over_budget(m, r)
		return
	}
	slot := &m.prog.embeds[n.slots]
	if r.track {
		_ = raise_taken(h, path_error(m, "Invalid path expression with result ", r.path))
		finish(m, r, .Fail)
		return
	}

	alloc := query.heap_allocator(h)
	// Assemble runtime variable bindings (host/parent URI & aux vars + captured lexical/global vars + optional arg-2 object members).
	vars, verr := make([dynamic]query.Embed_Var, 0, len(m.embed_vars) + len(slot.bindings) + 4, alloc)
	if verr != nil {
		_ = query.fail(h, .Memory, .None)
		finish(m, r, .Fail)
		return
	}
	owned_vals, ov_err := make([dynamic]query.Value, 0, 4, alloc)
	if ov_err != nil {
		delete(vars)
		_ = query.fail(h, .Memory, .None)
		finish(m, r, .Fail)
		return
	}
	owned_names, on_err := make([dynamic]string, 0, 4, alloc)
	if on_err != nil {
		delete(owned_vals)
		delete(vars)
		_ = query.fail(h, .Memory, .None)
		finish(m, r, .Fail)
		return
	}
	defer {
		for ov in owned_vals {
			query.release(h, ov)
		}
		for on in owned_names {
			delete(on, alloc)
		}
		delete(owned_vals)
		delete(owned_names)
		delete(vars)
	}

	for ev in m.embed_vars {
		if _, aerr := append(&vars, ev); aerr != nil {
			_ = query.fail(h, .Memory, .None)
			finish(m, r, .Fail)
			return
		}
	}

	for b in slot.bindings {
		val := query.NULL
		#partial switch b.ref.kind {
		case .Var:
			val = env_slots(env_up(r.env, b.ref.hops))[b.ref.slot].value
		case .Global:
			if int(b.ref.slot) < len(m.globals) {
				val = m.globals[b.ref.slot]
			}
		case .None:
			val = b.value
		}
		// Keep lexical/global `$var` bindings distinct from `--with` / URI aux tables (`ev.is_aux`).
		replaced := false
		for &ev in vars {
			if !ev.is_aux && ev.name == b.name {
				ev.value = val
				replaced = true
				break
			}
		}
		if !replaced {
			if _, aerr := append(&vars, query.Embed_Var{name = b.name, value = val}); aerr != nil {
				_ = query.fail(h, .Memory, .None)
				finish(m, r, .Fail)
				return
			}
		}
	}

	if slot.has_arg2 && bindings_val.kind != .Absent {
		if query.type_of(bindings_val) != .Object {
			_ = raise_typed(m, bindings_val, " cannot be used as bindings for embedded query (expected object)")
			finish(m, r, .Fail)
			return
		}
		cur, cst := query.cursor_open(h, bindings_val)
		if h.tainted {
			query.cursor_close(&cur)
			finish(m, r, .Taint)
			return
		}
		if cst != .Ok {
			query.cursor_close(&cur)
			finish(m, r, .Fail)
			return
		}
		defer query.cursor_close(&cur)
		for {
			k, v, more, nst := query.cursor_next(h, &cur)
			if h.tainted {
				query.release(h, k)
				query.release(h, v)
				finish(m, r, .Taint)
				return
			}
			if nst != .Ok {
				query.release(h, k)
				query.release(h, v)
				finish(m, r, .Fail)
				return
			}
			if !more {
				break
			}
			kstr, kerr := strings.clone(query.text_of(k), alloc)
			query.release(h, k)
			if kerr != nil {
				query.release(h, v)
				_ = query.fail(h, .Memory, .None)
				finish(m, r, .Fail)
				return
			}
			if _, aerr := append(&owned_names, kstr); aerr != nil {
				delete(kstr, alloc)
				query.release(h, v)
				_ = query.fail(h, .Memory, .None)
				finish(m, r, .Fail)
				return
			}
			if _, aerr := append(&owned_vals, v); aerr != nil {
				query.release(h, v)
				_ = query.fail(h, .Memory, .None)
				finish(m, r, .Fail)
				return
			}
			// Override any earlier non-aux param binding with the same name.
			replaced := false
			for &ev in vars {
				if !ev.is_aux && ev.name == kstr {
					ev.value = v
					replaced = true
					break
				}
			}
			if !replaced {
				if _, aerr := append(&vars, query.Embed_Var{name = kstr, value = v}); aerr != nil {
					_ = query.fail(h, .Memory, .None)
					finish(m, r, .Fail)
					return
				}
			}
		}
	}

	// Derive early-stop `max_outputs` when directly wrapped in `first(...)`/`isempty(...)` or `limit(N; ...)`.
	max_out := u64(0)
	if r.k != nil {
		#partial switch r.k.kind {
		case .Cut:
			max_out = 1
		case .Limit:
			cf := (^Count_Frame)(r.k)
			if cf.left <= 0 {
				finish(m, r, .Go)
				return
			}
			max_out = u64(cf.left)
		}
	}

	// Flush active step budget into `steps_rem` for the child language, then restore remaining steps.
	has_steps := m.steps >= 0 && (m.cancel == nil || m.steps_rem >= 0)
	steps_rem: u64
	if has_steps {
		steps_rem = u64(m.steps)
		if m.steps_rem > 0 {
			steps_rem += u64(m.steps_rem)
		}
	}

	// Build `Embed_Host` forwarding host callbacks when available.
	host_val: query.Embed_Host
	host_ptr: ^query.Embed_Host
	if m.hooks != nil {
		if m.hooks.embed_host != nil {
			host_ptr = m.hooks.embed_host
		} else {
			host_val = {
				data       = m.hooks.data,
				debug      = m.hooks.debug,
				stderr     = m.hooks.stderr,
				now        = m.hooks.now,
				random     = m.hooks.random,
				parse_json = m.hooks.parse_json,
			}
			host_ptr = &host_val
		}
	}

	Collect :: struct {
		h:   ^query.Heap,
		out: [dynamic]query.Value,
		oom: bool,
	}
	col := Collect{h = h}
	col.out.allocator = alloc
	moved := false
	defer if !moved {
		for v in col.out {
			query.release(h, v)
		}
		delete(col.out)
	}
	cb :: proc(raw: rawptr, v: query.Value) -> bool {
		c := (^Collect)(raw)
		if _, err := append(&c.out, v); err != nil {
			query.release(c.h, v)
			c.oom = true
			return false
		}
		return true
	}

	err_msg := ""
	err_msg_owned := false
	defer if err_msg_owned && len(err_msg) > 0 {
		delete(err_msg, alloc)
	}

	max_d := cap_d
	req := query.Embed_Run_Request{
		handle          = slot.prog.handle,
		h               = h,
		input           = r.input,
		vars            = vars[:],
		host            = host_ptr,
		steps_remaining = &steps_rem if has_steps else nil,
		cancel          = m.cancel,
		max_outputs     = max_out,
		embed_depth          = m.embed_depth + 1,
		max_embed_depth      = max_d,
		keep_origins         = m.keep_origins,
		allow_partial_output = m.allow_partial_output,
		err_msg              = &err_msg,
		err_msg_owned   = &err_msg_owned,
	}

	end := slot.prog.provider.run(slot.prog.provider.ctx, req, cb, &col)

	if has_steps {
		if m.cancel != nil {
			chunk := int(min(steps_rem, u64(CANCEL_CHECK_CHUNK)))
			m.steps = chunk
			m.steps_rem = int(min(steps_rem - u64(chunk), u64(max(int))))
		} else {
			m.steps = int(min(steps_rem, u64(max(int))))
			m.steps_rem = 0
		}
	}

	if col.oom {
		_ = query.fail(h, .Memory, .None)
		finish(m, r, .Fail)
		return
	}
	if h.tainted || end == .Tainted {
		h.tainted = true
		finish(m, r, .Taint)
		return
	}
	#partial switch end {
	case .Done, .Stopped:
	case .Exceeded:
		over_budget(m, r)
		return
	case .Failed:
		if len(err_msg) > 0 {
			_ = raise_owned_text(m, err_msg)
		} else if h.err.kind == .None {
			raise_text(m, "embedded query failed")
		}
		finish(m, r, .Fail)
		return
	}

	if len(col.out) == 0 {
		finish(m, r, .Go)
		return
	}
	f := push_or_fail(m, r, Embed_Frame, .Embed)
	if f == nil {
		return
	}
	f.results = col.out[:]
	f.i = 0
	f.alloc = alloc
	moved = true
	query.release(h, r.input)
	query.release(h, r.path)
	r.input, r.path = query.ABSENT, query.ABSENT
	env_release(m, r.env)
	r.env = nil
	r.sig = .Go
	resume_embed(m, r, f)
}

@(private)
resume_embed :: proc(m: ^Machine, r: ^Regs, f: ^Embed_Frame) {
	if r.sig != .Go || f.i >= len(f.results) {
		drop_embed(m, f)
		pop_frame(m)
		return
	}
	v := f.results[f.i]
	f.results[f.i] = query.ABSENT
	f.i += 1
	r.v, r.vpath, r.k, r.mode = v, query.ABSENT, f.k, .Emit
}

@(private)
drop_embed :: proc(m: ^Machine, f: ^Embed_Frame) {
	for i := f.i; i < len(f.results); i += 1 {
		query.release(m.h, f.results[i])
	}
	delete(f.results, f.alloc)
	f.results = nil
}

// ---- Backward Demand & Static Path Composition for `~<lang>(...)` inside `jq` ----

@(private)
need_from_source_demand :: proc(a: ^Analyzer, sd: query.Source_Demand) -> Need {
	switch sd.mode {
	case .None:
		return {facts = sd.facts}
	case .Whole:
		return whole_need(sd.reason if sd.reason != .None else .Whole_Op, sd.facts)
	case .Partial:
		if len(sd.paths) == 0 {
			return {facts = sd.facts}
		}
		ps := make([]query.Demand_Path, len(sd.paths), a.scratch)
		for p, i in sd.paths {
			st, _ := slice.clone(p.steps, a.scratch)
			ps[i] = {steps = st, grain = p.grain, limit = p.limit}
		}
		return {facts = sd.facts, paths = ps}
	}
	return whole_need(.Whole_Op, sd.facts)
}

@(private)
demand_embed :: proc(a: ^Analyzer, n: ^Node, out: Need, env: ^Var_Frame) -> Need {
	if int(n.slots) >= len(a.prog.embeds) {
		return whole_need(.Whole_Op, out.facts)
	}
	slot := &a.prog.embeds[n.slots]
	ep := &slot.prog
	if ep.provider.compose_plan == nil {
		arg2_need := demand_node(a, n.args[1], whole_need(.Whole_Op), env) if slot.has_arg2 else Need{}
		return need_join(a, arg2_need, whole_need(.Whole_Op, out.facts || ep.uses_facts))
	}

	out_sd := finalize_need(a, out, a.scratch)
	child_plan, ok := ep.provider.compose_plan(ep.provider.ctx, ep.handle, out_sd, a.ext_names, a.scratch)
	if !ok {
		arg2_need := demand_node(a, n.args[1], whole_need(.Whole_Op), env) if slot.has_arg2 else Need{}
		return need_join(a, arg2_need, whole_need(.Whole_Op, out.facts || ep.uses_facts))
	}

	// Propagate cross-record serial flags from child plan (e.g., `inputs`, `messages`, `halts`, `position`, `recurses`).
	for why in child_plan.serial_why {
		switch why {
		case "inputs":   a.serial += {.Inputs}
		case "position": a.serial += {.Position}
		case "messages": a.serial += {.Messages}
		case "halts":    a.serial += {.Halts}
		case "recurses": a.serial += {.Recurses}
		}
	}

	// Propagate child `aux` demands to arg-2 bindings object, lexical `$var`s, `--with` globals, or URI aux list.
	arg2_need: Need
	arg2_static_obj := slot.has_arg2 && n.args[1] != nil && n.args[1].kind == .Object
	if slot.has_arg2 && !arg2_static_obj {
		arg2_need = demand_node(a, n.args[1], whole_need(.Whole_Op), env)
	}

	for &au in child_plan.aux {
		if au.is_uri {
			if a.extra_aux.allocator.procedure == nil {
				a.extra_aux.allocator = a.scratch
			}
			append(&a.extra_aux, au)
			continue
		}
		au_need := need_from_source_demand(a, au.demand)
		matched_arg2 := false
		if arg2_static_obj {
			obj := n.args[1]
			for i := 0; i < len(obj.args); i += 2 {
				k, v := obj.args[i], obj.args[i + 1]
				if k != nil && k.kind == .Literal && k.value.kind == .String && query.text_of(k.value) == au.name {
					if v != nil {
						arg2_need = need_join(a, arg2_need, demand_node(a, v, au_need, env))
					}
					matched_arg2 = true
				}
			}
		}
		if matched_arg2 {
			continue
		}
		// Prefer `--with` external aux source matching `au.name` even when a lexical `$var` shares the name.
		matched_ext := false
		for ext_name, ext_i in a.ext_names {
			if ext_name == au.name {
				a.ext_needs[ext_i] = need_join(a, a.ext_needs[ext_i], au_need)
				matched_ext = true
				break
			}
		}
		if matched_ext {
			continue
		}
		// Fall back to matching captured lexical `$var` or global slot (e.g. `[{...}] as $t | ~sql("FROM t")`).
		for b in slot.bindings {
			if b.name != au.name {
				continue
			}
			#partial switch b.ref.kind {
			case .Var:
				if f := var_frame_up(env, b.ref.hops); f != nil && int(b.ref.slot) < len(f.slots) {
					f.slots[b.ref.slot] = need_join(a, f.slots[b.ref.slot], au_need)
				}
			case .Global:
				if int(b.ref.slot) < len(a.global_to_ext) {
					if ext_i := a.global_to_ext[b.ref.slot]; ext_i >= 0 {
						a.ext_needs[ext_i] = need_join(a, a.ext_needs[ext_i], au_need)
					}
				}
			}
		}
	}

	// Any scalar `$var` binding not satisfied exclusively as a lexical aux table needs its whole scalar value.
	for b in slot.bindings {
		in_lex_aux := false
		for au in child_plan.aux {
			if au.name == b.name && !au.is_uri {
				is_ext := false
				for ext_name in a.ext_names {
					if ext_name == au.name {
						is_ext = true
						break
					}
				}
				if !is_ext {
					in_lex_aux = true
					break
				}
			}
		}
		if in_lex_aux {
			continue
		}
		#partial switch b.ref.kind {
		case .Var:
			if f := var_frame_up(env, b.ref.hops); f != nil && int(b.ref.slot) < len(f.slots) {
				f.slots[b.ref.slot] = need_join(a, f.slots[b.ref.slot], whole_need(.Whole_Op))
			}
		case .Global:
			if int(b.ref.slot) < len(a.global_to_ext) {
				if ext_i := a.global_to_ext[b.ref.slot]; ext_i >= 0 {
					a.ext_needs[ext_i] = need_join(a, a.ext_needs[ext_i], whole_need(.Whole_Op))
				}
			}
		}
	}
	if arg2_static_obj {
		obj := n.args[1]
		for i := 0; i < len(obj.args); i += 2 {
			k, v := obj.args[i], obj.args[i + 1]
			if k == nil || k.kind != .Literal || k.value.kind != .String {
				arg2_need = need_join(a, arg2_need, demand_node(a, k, whole_need(.Dynamic_Step), env))
				if v != nil {
					arg2_need = need_join(a, arg2_need, demand_node(a, v, whole_need(.Whole_Op), env))
				}
				continue
			}
			ks := query.text_of(k.value)
			in_aux := false
			for au in child_plan.aux {
				if au.name == ks {
					in_aux = true
					break
				}
			}
			if !in_aux && v != nil {
				arg2_need = need_join(a, arg2_need, demand_node(a, v, whole_need(.Whole_Op), env))
			}
		}
	}

	// Record deduplicated summary for `--explain`.
	if a.embeds.allocator.procedure == nil {
		a.embeds.allocator = a.scratch
	}
	dup_embed := false
	for &ex in a.embeds {
		if ex.lang == ep.lang && ex.role == .Transform && ex.target == "" && ex.src_brief == ep.src_brief {
			dup_embed = true
			break
		}
	}
	if !dup_embed {
		append(&a.embeds, query.Embed_Plan_Summary{
			lang      = ep.lang,
			role      = .Transform,
			target    = "",
			src_brief = ep.src_brief,
			demand    = child_plan.main,
			children  = child_plan.embeds,
		})
	}

	main_need := need_from_source_demand(a, child_plan.main)
	if ep.uses_facts {
		main_need.facts = true
	}
	return need_join(a, arg2_need, main_need)
}

@(private)
walk_embed_static :: proc(c: ^Static_Collector, n: ^Node, cur: Path_State, env: ^Static_Frame) -> Path_State {
	if c.prog == nil || int(n.slots) >= len(c.prog.embeds) {
		return {}
	}
	slot := &c.prog.embeds[n.slots]
	ep := &slot.prog
	if slot.has_arg2 && len(n.args) >= 2 {
		_ = walk_node(c, n.args[1], cur, env)
	}
	if !cur.known {
		return {}
	}
	if ep.provider.static_paths != nil {
		if cpaths, err := ep.provider.static_paths(ep.provider.ctx, ep.handle, c.scratch); err == nil {
			for cp in cpaths {
				if len(cur.steps) + len(cp.steps) > MAX_STATIC_DEPTH {
					c.truncated = true
					continue
				}
				comb, aerr := make([]tape.Step, len(cur.steps) + len(cp.steps), c.scratch)
				if aerr != nil {
					c.err = aerr
					return {}
				}
				copy(comb, cur.steps)
				copy(comb[len(cur.steps):], cp.steps)
				record_path(c, comb, cp.attr)
			}
		}
	}
	if ep.provider.output_prefix != nil {
		if pref, exact, err := ep.provider.output_prefix(ep.provider.ctx, ep.handle, c.scratch); err == nil && exact {
			if len(cur.steps) + len(pref) <= MAX_STATIC_DEPTH {
				comb, aerr := make([]tape.Step, len(cur.steps) + len(pref), c.scratch)
				if aerr != nil {
					c.err = aerr
					return {}
				}
				copy(comb, cur.steps)
				copy(comb[len(cur.steps):], pref)
				return {known = true, steps = comb}
			}
		}
	}
	return {}
}

// ---- `jq.embed_provider()` for invoking `~jq(...)` from `sql/` or nested `jq` ----

embed_provider :: proc "contextless" () -> query.Embed_Provider {
	return {
		compile       = jq_embed_compile,
		destroy       = jq_embed_destroy,
		compose_plan  = jq_embed_compose_plan,
		static_paths  = jq_embed_static_paths,
		output_prefix = jq_embed_output_prefix,
		run           = jq_embed_run,
	}
}

@(private = "file")
jq_embed_compile :: proc(_: rawptr, req: query.Embed_Compile_Request) -> (res: query.Embed_Compile_Result, err: query.Embed_Compile_Error) {
	prog, errs := compile(req.src, {
		max_depth       = req.max_depth,
		variables       = req.visible_vars,
		embed           = req.registry,
		embed_depth     = req.embed_depth,
		max_embed_depth = req.max_embed_depth,
	}, req.allocator)
	if len(errs) > 0 {
		msg, merr := strings.clone(errs[0].msg, req.allocator)
		off := errs[0].loc.start
		destroy_program(prog)
		if merr != nil {
			return {}, {kind = .Memory, offset = off, message = "out of memory"}
		}
		return {}, {
			kind          = .Syntax,
			offset        = off,
			message       = msg,
			message_owned = true,
			allocator     = req.allocator,
		}
	}
	// Report only globals actually referenced by this embedded jq filter!
	used := used_globals_of(prog, req.allocator)
	defer delete(used, req.allocator)
	rv_list := make([dynamic]string, 0, 4, req.allocator)
	ok_rv := false
	defer if !ok_rv {
		for s in rv_list { delete(s, req.allocator) }
		delete(rv_list)
	}
	for i := 2; i < len(prog.globals); i += 1 {
		if i < len(used) && used[i] {
			cl, clerr := strings.clone(prog.globals[i], req.allocator)
			if clerr != nil {
				destroy_program(prog)
				return {}, {kind = .Memory, message = "out of memory"}
			}
			if _, aerr := append(&rv_list, cl); aerr != nil {
				delete(cl, req.allocator)
				destroy_program(prog)
				return {}, {kind = .Memory, message = "out of memory"}
			}
		}
	}
	ok_rv = true
	return {
		handle          = prog,
		referenced_vars = rv_list[:],
		uses_where      = prog.uses_where,
		uses_facts      = prog.uses_facts,
	}, {}
}

@(private = "file")
jq_embed_destroy :: proc(_: rawptr, handle: rawptr, _: runtime.Allocator) {
	destroy_program((^Program)(handle))
}

@(private = "file")
jq_embed_compose_plan :: proc(_: rawptr, handle: rawptr, out_need: query.Source_Demand, ext_vars: []string, allocator: runtime.Allocator) -> (plan: query.Plan, ok: bool) {
	prog := (^Program)(handle)
	if prog == nil {
		return {}, false
	}
	a: Analyzer
	mem.dynamic_arena_init(&a.arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&a.arena)
	a.prog, a.scratch = prog, mem.dynamic_arena_allocator(&a.arena)
	a.active_fns = make([dynamic]^Func, 0, 16, a.scratch)
	a.memo = make([dynamic]Memo_Entry, 0, 32, a.scratch)

	init_ext_vars(&a, ext_vars)
	a.serial = collect_serial(prog, a.scratch)
	if len(a.ext_names) > 0 {
		collect_ext_reachable(&a)
	}

	init_out := need_from_source_demand(&a, out_need)
	root_need := demand_node(&a, prog.body, init_out, nil)

	plan = query.Plan{allocator = allocator}
	done := false
	defer if !done {
		query.destroy_plan(&plan)
	}
	plan.main = finalize_need(&a, root_need, allocator)
	finalize_ext_aux(&a, &plan, allocator)
	finalize_embed_summaries(&a, &plan, allocator)

	if card(a.serial) > 0 {
		why, werr := make([]string, card(a.serial), allocator)
		if werr != nil {
			return {}, false
		}
		wi := 0
		for flag in a.serial {
			why[wi] = SERIAL_NAMES[flag]
			wi += 1
		}
		plan.serial_why = why
	}

	// Inherit Hint 1 `Per_Element_Split` ONLY for pure prefix iterations (`.items[]`) with NO post-iteration
	// filter or transform (`each == nil`) so outer `Spine_Parallel` never bypasses inner jq transforms!
	root := prog.body
	for root != nil && root.kind == .Def {
		root = root.a
	}
	if root != nil {
		steps := make([dynamic]tape.Step, 0, 4, a.scratch)
		if each, _, sok := split_iterate_prefix(&a, root, &steps, nil, allocator); sok && each == nil {
			if prefix, perr := slice.clone(steps[:], allocator); perr == nil {
				plan.hints.split = {
					kind        = .Stream,
					prefix      = prefix,
					each_demand = finalize_need(&a, init_out, allocator),
					has_each    = true,
				}
			}
		}
	}

	done = true
	return plan, true
}

@(private = "file")
jq_embed_static_paths :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) -> ([]query.Demand_Path, runtime.Allocator_Error) {
	return static_paths((^Program)(handle), allocator)
}

// Extracts an exact deterministic output path prefix for chains like `.items[]`, `.a.b`, `.a | .b[0]`
// so `check --filter` validates downstream SQL/jq accesses against the schema!
@(private = "file")
jq_embed_output_prefix :: proc(_: rawptr, handle: rawptr, allocator: runtime.Allocator) -> (steps: []tape.Step, exact: bool, err: runtime.Allocator_Error) {
	prog := (^Program)(handle)
	if prog == nil || prog.body == nil {
		return nil, false, nil
	}
	root := prog.body
	for root != nil && root.kind == .Def {
		root = root.a
	}
	out := make([dynamic]tape.Step, 0, 8, allocator)
	ok := false
	defer if !ok {
		delete(out)
	}
	collect_prefix :: proc(n: ^Node, dst: ^[dynamic]tape.Step) -> bool {
		if n == nil {
			return false
		}
		#partial switch n.kind {
		case .Identity:
			return true
		case .Pipe:
			return collect_prefix(n.a, dst) && collect_prefix(n.b, dst)
		case .Field:
			if .Opt in n.flags { return false }
			if !collect_prefix(n.a, dst) { return false }
			_, err := append(dst, tape.Name(n.name))
			return err == nil
		case .Iterate:
			if .Opt in n.flags { return false }
			if !collect_prefix(n.a, dst) { return false }
			_, err := append(dst, tape.All{})
			return err == nil
		case .Index:
			if .Opt in n.flags || n.b == nil { return false }
			if !collect_prefix(n.a, dst) { return false }
			if n.b.kind == .Literal && n.b.value.kind == .String {
				_, err := append(dst, tape.Name(query.text_of(n.b.value)))
				return err == nil
			}
			if idx, iok := literal_int(n.b); iok && idx >= -(1 << 30) && idx <= (1 << 30) {
				_, err := append(dst, tape.Index(int(idx)))
				return err == nil
			}
			return false
		case .Call:
			// `select(...)` preserves the exact element path prefix!
			if n.builtin != nil && n.builtin.op == .Select {
				return true
			}
		}
		return false
	}
	if !collect_prefix(root, &out) {
		return nil, false, nil
	}
	ok = true
	return out[:], true, nil
}

@(private = "file")
jq_embed_run :: proc(_: rawptr, req: query.Embed_Run_Request, emit: query.Embed_Emit_Proc, emit_data: rawptr) -> query.Embed_End {
	prog := (^Program)(req.handle)
	if prog == nil || req.h == nil {
		return .Failed
	}
	h := req.h
	alloc := query.heap_allocator(h)

	// Map `req.vars` into `prog.globals` slots.
	globals, gerr := make([]query.Value, len(prog.globals), alloc)
	if gerr != nil {
		return .Exceeded
	}
	defer delete(globals, alloc)
	for g, i in prog.globals {
		globals[i] = query.NULL
		found_param := false
		for pv in req.vars {
			if !pv.is_aux && pv.name == g {
				globals[i] = pv.value
				found_param = true
				break
			}
		}
		if !found_param {
			for pv in req.vars {
				if pv.is_aux && pv.name == g {
					globals[i] = pv.value
					break
				}
			}
		}
	}

	// Bridge `Embed_Host` into `jq.Hooks`.
	hooks_val: Hooks
	hooks_ptr: ^Hooks
	if req.host != nil {
		hooks_val = {
			data       = req.host.data,
			debug      = req.host.debug,
			stderr     = req.host.stderr,
			now        = req.host.now,
			random     = req.host.random,
			parse_json = req.host.parse_json,
			embed_host = req.host,
		}
		hooks_ptr = &hooks_val
	}

	steps := 0
	if req.steps_remaining != nil {
		if req.steps_remaining^ == 0 {
			return .Exceeded
		}
		steps = int(min(req.steps_remaining^, u64(max(int))))
	}

	run: Run
	run_init(&run, prog, h, globals, Run_Options{
		hooks           = hooks_ptr,
		steps           = steps,
		cancel          = req.cancel,
		keep_origins    = req.keep_origins,
		embed_vars      = req.vars,
		embed_depth     = req.embed_depth,
		max_embed_depth = req.max_embed_depth,
	})
	run.m.allow_partial_output = req.allow_partial_output
	defer {
		if req.steps_remaining != nil {
			rem := u64(0)
			if run.m.steps > 0 {
				rem += u64(run.m.steps)
			}
			if run.m.steps_rem > 0 {
				rem += u64(run.m.steps_rem)
			}
			req.steps_remaining^ = rem
		}
		run_destroy(&run)
	}

	Wrap :: struct {
		emit:        query.Embed_Emit_Proc,
		emit_data:   rawptr,
		max_outputs: u64,
		emitted:     u64,
	}
	wrap := Wrap{emit = emit, emit_data = emit_data, max_outputs = req.max_outputs}
	out_cb :: proc(raw: rawptr, v: query.Value, _: ^query.Heap) -> bool {
		w := (^Wrap)(raw)
		if !w.emit(w.emit_data, v) {
			return false
		}
		w.emitted += 1
		if w.max_outputs > 0 && w.emitted >= w.max_outputs {
			return false
		}
		return true
	}

	end := run_value(&run, query.retain(req.input), out_cb, &wrap)
	switch end {
	case .Done:    return .Done
	case .Stopped: return .Stopped
	case .Tainted: return .Tainted
	case .Halted:
		if run.m.halt.code != 0 {
			if req.err_msg != nil {
				if run.m.halt.value.kind != .Absent && query.is_text(run.m.halt.value) && req.err_msg_owned != nil {
					if cl, cerr := strings.clone(query.text_of(run.m.halt.value), alloc); cerr == nil {
						req.err_msg^ = cl
						req.err_msg_owned^ = true
					}
				} else {
					req.err_msg^ = "embedded jq halted with non-zero error"
				}
			}
			return .Failed
		}
		return .Stopped
	case .Failed:
		if run.m.over || run.m.cancelled || h.err.kind == .Memory || h.err.kind == .Budget {
			query.clear_error(h)
			return .Exceeded
		}
		if req.err_msg != nil && req.err_msg_owned != nil {
			if h.err.a.kind != .Absent && query.is_text(h.err.a) {
				if cl, cerr := strings.clone(query.text_of(h.err.a), alloc); cerr == nil {
					req.err_msg^ = cl
					req.err_msg_owned^ = true
				}
			} else if len(h.err.detail) > 0 {
				if cl, cerr := strings.clone(h.err.detail, alloc); cerr == nil {
					req.err_msg^ = cl
					req.err_msg_owned^ = true
				}
			}
		}
		query.clear_error(h)
		return .Failed
	}
	return .Done
}
