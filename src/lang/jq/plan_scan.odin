package jq

import "base:runtime"
import "core:slice"
import "stury:lib/query"

// Reachable AST scans for query planning: serial flags, referenced globals, and fact usage.

@(private = "file")
walk_reachable :: proc(prog: ^Program, alloc: runtime.Allocator, ctx: rawptr, visit: proc(ctx: rawptr, n: ^Node) -> bool) {
	if prog == nil || prog.body == nil {
		return
	}
	seen := make([dynamic]^Func, 0, 16, alloc)
	defer delete(seen)
	stack := make([dynamic]^Node, 0, 64, alloc)
	defer delete(stack)
	append(&stack, prog.body)
	for len(stack) > 0 {
		n := pop(&stack)
		if !visit(ctx, n) {
			return
		}
		if n.kind == .Call && n.ref.kind == .Def && n.callee != nil && !slice.contains(seen[:], n.callee) {
			append(&seen, n.callee)
			if n.callee.body != nil {
				append(&stack, n.callee.body)
			}
		}
		for i in 0 ..< child_count(n) {
			if c := child(n, i); c != nil {
				append(&stack, c)
			}
		}
	}
}

@(private)
collect_serial :: proc(prog: ^Program, alloc: runtime.Allocator) -> (why: Serial_Flags) {
	if prog == nil || prog.body == nil {
		return
	}
	Frame :: struct { n: ^Node, exit_fn: ^Func }
	on := make([dynamic]^Func, 0, 16, alloc)
	done := make([dynamic]^Func, 0, 16, alloc)
	stack := make([dynamic]Frame, 0, 64, alloc)
	append(&stack, Frame{n = prog.body})
	for len(stack) > 0 {
		fr := pop(&stack)
		if fr.exit_fn != nil {
			pop(&on)
			append(&done, fr.exit_fn)
			continue
		}
		n := fr.n
		if n == nil {
			continue
		}
		for i := child_count(n) - 1; i >= 0; i -= 1 {
			if c := child(n, i); c != nil {
				append(&stack, Frame{n = c})
			}
		}
		if n.kind != .Call {
			continue
		}
		if n.builtin != nil {
			#partial switch n.builtin.op {
			case .Input, .Inputs:    why += {.Inputs}
			case .Debug, .Stderr:    why += {.Messages}
			case .Halt, .Halt_Error: why += {.Halts}
			case .None:
				if n.builtin.name == "input_filename" || n.builtin.name == "input_line_number" ||
				   n.builtin.name == "$DOCINDEX" || n.builtin.name == "$FILEINDEX" || n.builtin.name == "$FILENAME" {
					why += {.Position}
				}
			}
		}
		if n.ref.kind == .Def && n.callee != nil {
			f := n.callee
			if (f.prelude && f.name == "recurse" && len(n.args) > 0) || slice.contains(on[:], f) {
				why += {.Recurses}
			} else if !slice.contains(done[:], f) {
				append(&on, f)
				append(&stack, Frame{exit_fn = f})
				if f.body != nil {
					append(&stack, Frame{n = f.body})
				}
			}
		}
	}
	return
}

@(private = "file")
walk_global_slots :: proc(prog: ^Program, alloc: runtime.Allocator, ctx: rawptr, on_slot: proc(ctx: rawptr, slot: u16)) {
	Ctx :: struct {
		prog:    ^Program,
		ctx:     rawptr,
		on_slot: proc(ctx: rawptr, slot: u16),
	}
	visit :: proc(raw: rawptr, n: ^Node) -> bool {
		c := (^Ctx)(raw)
		if n.kind == .Var && n.ref.kind == .Global {
			c.on_slot(c.ctx, n.ref.slot)
		} else if n.kind == .Call && n.builtin != nil && n.builtin.op == .Embed && int(n.slots) < len(c.prog.embeds) {
			for b in c.prog.embeds[n.slots].bindings {
				if b.ref.kind == .Global {
					c.on_slot(c.ctx, b.ref.slot)
				}
			}
		}
		return true
	}
	vctx := Ctx{prog = prog, ctx = ctx, on_slot = on_slot}
	walk_reachable(prog, alloc, &vctx, visit)
}

used_globals_of :: proc(prog: ^Program, allocator := context.allocator) -> []bool {
	if prog == nil || len(prog.globals) == 0 {
		return nil
	}
	used := make([]bool, len(prog.globals), allocator)
	mark_slot :: proc(raw: rawptr, slot: u16) {
		u := (^[]bool)(raw)^
		if int(slot) < len(u) {
			u[slot] = true
		}
	}
	walk_global_slots(prog, allocator, &used, mark_slot)
	return used
}

@(private)
collect_ext_reachable :: proc(a: ^Analyzer) {
	mark_ext :: proc(raw: rawptr, slot: u16) {
		an := (^Analyzer)(raw)
		if int(slot) < len(an.global_to_ext) {
			if ext_i := an.global_to_ext[slot]; ext_i >= 0 {
				an.ext_reachable[ext_i], an.has_reachable_ext = true, true
			}
		}
	}
	walk_global_slots(a.prog, a.scratch, a, mark_ext)
}

@(private)
needs_facts :: proc(prog: ^Program, alloc: runtime.Allocator) -> bool {
	Ctx :: struct { prog: ^Program, found: bool }
	vctx := Ctx{prog = prog}
	visit :: proc(ctx: rawptr, n: ^Node) -> bool {
		c := (^Ctx)(ctx)
		if n.kind == .Index && n.b.kind == .Literal {
			if _, _, is_fact := query.fact_step_literal(n.b.value); is_fact {
				c.found = true
				return false
			}
		}
		if n.kind == .Call && n.builtin != nil && (n.builtin.op == .Css || n.builtin.fn == v_fact_step || n.builtin.fn == v_attribute_step) {
			c.found = true
			return false
		}
		if n.kind == .Call && n.builtin != nil && n.builtin.op == .Embed && int(n.slots) < len(c.prog.embeds) && c.prog.embeds[n.slots].prog.uses_facts {
			c.found = true
			return false
		}
		return true
	}
	walk_reachable(prog, alloc, &vctx, visit)
	return vctx.found
}
