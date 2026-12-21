package sq

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/peg"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Public entry point for the sq frontend and static checker.

@(private)
error_msg_clone :: proc(allocator: runtime.Allocator, msg: string) -> (string, bool) {
	if len(msg) == 0 { return "", false }
	out, err := strings.clone(msg, allocator)
	if err != nil { return "", false }
	return out, true
}

@(private)
make_error :: proc(allocator: runtime.Allocator, src: string, kind: Compile_Error_Kind, offset: int, msg: string) -> Compile_Error {
	line, col := peg.offset_to_line_col(src, offset)
	cloned, owned := error_msg_clone(allocator, msg)
	if !owned {
		return {kind = kind, offset = offset, line = line, col = col, message = "compile error", message_owned = false}
	}
	return {kind = kind, offset = offset, line = line, col = col, message = cloned, message_owned = true}
}

@(rodata)
@(private = "file")
OOM_ERROR := [1]Compile_Error{{kind = .Memory, message = "out of memory", message_owned = false}}

@(private = "file")
oom_error_slice :: proc(allocator: runtime.Allocator, src: string) -> []Compile_Error {
	out := make([]Compile_Error, 1, allocator)
	if out == nil { return OOM_ERROR[:] }
	out[0] = make_error(allocator, src, .Memory, 0, "out of memory")
	return out
}

@(private)
build_errors :: proc(allocator: runtime.Allocator, src: string, raw: []Raw_Error) -> []Compile_Error {
	n := len(raw)
	if n == 0 { return nil }
	out := make([]Compile_Error, n, allocator)
	if out == nil {
		return oom_error_slice(allocator, src)
	}
	for r, i in raw {
		out[i] = make_error(allocator, src, r.kind, r.offset, r.message)
	}
	return out
}

// Compiles sq source into an immutable Program. Static lexical, scope, category, pattern,
// and shape errors are returned as a caller-owned slice freed with destroy_errors (using
// the same allocator passed here). On any error the returned Program is nil and errs is non-empty.
@(require_results)
compile :: proc(src: string, opts := Compile_Options{}, allocator := context.allocator) -> (prog: ^Program, errs: []Compile_Error) {
	max_depth := opts.max_depth
	if max_depth <= 0 { max_depth = DEFAULT_MAX_DEPTH }

	p_obj, aerr := new(Program, allocator)
	if aerr != nil || p_obj == nil {
		return nil, oom_error_slice(allocator, src)
	}
	prog = p_obj
	prog.backing = allocator
	mem.dynamic_arena_init(&prog.arena, allocator, allocator, block_size = 8192, out_band_size = 2048)
	prog.arena_ready = true
	prog.allocator = mem.dynamic_arena_allocator(&prog.arena)
	if len(src) > 0 {
		sc, serr := strings.clone(src, prog.allocator)
		if serr != nil {
			destroy_program(prog)
			return nil, oom_error_slice(allocator, src)
		}
		prog.source = sc
	}

	parser: Parser
	parser.src = transmute([]u8)src
	parser.alloc = prog.allocator
	parser.max_depth = max_depth
	parser.implicit_mode = opts.implicit_mode
	lexer_init(&parser.lex, parser.src)
	parser.cur = lexer_next(&parser.lex)
	if parser.cur.kind == .Error {
		msg := parser.lex.err_msg if parser.lex.err_msg != "" else "lexical error"
		p_fail(&parser, .Lexical, msg, parser.cur)
	}

	var_decls, body_kind, body, update, check_blk := parse_program(&parser)
	if parser.has_err {
		p_raw := [1]Raw_Error{{kind = parser.err_kind, offset = parser.err_offset, message = parser.err_msg}}
		out := build_errors(allocator, src, p_raw[:])
		destroy_program(prog)
		return nil, out
	}
	prog.decls = var_decls
	prog.body_kind = body_kind
	prog.body = body
	prog.update = update
	prog.check = check_blk

	checker: Checker
	checker.prog = prog
	checker.alloc = prog.allocator
	checker.max_depth = max_depth
	checker.shadow_policy = opts.shadow_policy
	checker.source = src
	checker.scopes.allocator = prog.allocator
	checker.defs.allocator = prog.allocator
	checker.errors.allocator = prog.allocator
	checker.warnings.allocator = prog.allocator
	checker.patterns.allocator = prog.allocator
	checker.struct_patterns.allocator = prog.allocator
	checker.pegs.allocator = prog.allocator
	checker.shapes.allocator = prog.allocator
	checker.shape_asts.allocator = prog.allocator
	checker.shape_names.allocator = prog.allocator
	push_scope(&checker, .Global, -1)

	for i in 0 ..< len(prog.decls) {
		check_decl(&checker, &prog.decls[i])
	}
	switch prog.body_kind {
	case .Expr:
		check_expr(&checker, prog.body)
	case .Update:
		check_update_block(&checker, prog.update)
	case .Check:
		check_check_block(&checker, prog.check)
	}

	prog.patterns = checker.patterns[:]
	prog.struct_patterns = checker.struct_patterns[:]
	prog.pegs = checker.pegs[:]
	prog.shapes = checker.shapes[:]
	prog.warnings = checker.warnings[:]
	prog.slot_count = checker.next_slot
	prog.max_depth = max_depth
	prog.args_whole_used = checker.args_uses > checker.args_static_uses
	prog.sources_whole_used = checker.sources_uses > checker.sources_static_uses

	if len(checker.errors) > 0 || checker.had_error {
		out := build_errors(allocator, src, checker.errors[:])
		if len(out) == 0 {
			out = oom_error_slice(allocator, src)
		}
		destroy_program(prog)
		return nil, out
	}
	return prog, nil
}

// Frees a compiled Program and every AST, compiled pattern, and compiled shape it owns.
destroy_program :: proc(prog: ^Program) {
	if prog == nil { return }
	for &p in prog.pegs {
		peg.destroy_program(p.prog)
		p.prog = nil
	}
	for &s in prog.shapes {
		check.plan_destroy(&s.plan)
		rules.description_destroy(&s.description)
	}
	backing := prog.backing
	if prog.arena_ready {
		mem.dynamic_arena_destroy(&prog.arena)
	}
	free(prog, backing)
}

// Frees an error slice returned by compile. Must receive the same allocator passed to
// compile (matching destroy_program's backing allocator). Safe on nil and static OOM slices.
destroy_errors :: proc(errs: []Compile_Error, allocator := context.allocator) {
	if len(errs) == 0 || raw_data(errs) == raw_data(OOM_ERROR[:]) { return }
	for e in errs {
		if e.message_owned && len(e.message) > 0 {
			delete(e.message, allocator)
		}
	}
	if raw_data(errs) != nil {
		delete(errs, allocator)
	}
}
