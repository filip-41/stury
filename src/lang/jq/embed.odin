package jq

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/query"

// Embedded `~<lang>(...)` compile-time resolution and trampoline execution (`Embed_Frame`).

// ---- Compile-time resolution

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
				"%s(...) is a data format, not a query language; supported embedded query languages are ~sql, ~jq, ~jsonpath, ~css, ~xpath",
				n.name,
			)
		} else {
			compile_error(
				r,
				n,
				"unknown embedded query language %s; supported: ~sql, ~jq, ~jsonpath, ~css, ~xpath",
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
		has_dynamic_aux = has_arg2 && !arg2_is_static_obj,
		embed_depth     = r.opts.embed_depth,
		max_embed_depth = r.opts.max_embed_depth,
		registry        = r.opts.embed,
		allocator       = r.backing,
	})
	if eerr.kind != .None {
		defer query.destroy_embed_compile_error(&eerr)
		loc := arg0.loc
		if eerr.offset >= 0 {
			base := loc.start if .Raw_Embed in arg0.flags else min(loc.start + 1, loc.end)
			off := base + eerr.offset
			if off <= loc.end {
				loc = {off, min(off + 1, len(r.src))}
			}
		}
		compile_error_at(r, loc, "%s: %s", n.name, eerr.message)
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

// ---- Runtime trampoline (`Embed_Frame`)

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
