package sq

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/peg"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Public entry point for the sq frontend and static checker.

@(private)
MAX_INCLUDES :: 64
@(private)
MAX_INCLUDE_DEPTH :: 16

@(private)
error_msg_clone :: proc(allocator: runtime.Allocator, msg: string) -> (string, bool) {
	if len(msg) == 0 { return "", false }
	out, err := strings.clone(msg, allocator)
	if err != nil { return "", false }
	return out, true
}

@(private)
source_for_slice :: proc "contextless" (sources: []Source_File, file_id: u32) -> Source_File {
	if int(file_id) < len(sources) {
		return sources[file_id]
	}
	if len(sources) > 0 {
		return sources[0]
	}
	return {}
}

@(private)
make_error :: proc(allocator: runtime.Allocator, sources: []Source_File, kind: Compile_Error_Kind, offset: int, msg: string, span := Span{}, clone_source := false) -> Compile_Error {
	eff_span := span if span.hi > span.lo || span.lo != 0 || span.file_id != 0 else Span{lo = offset, hi = offset}
	sf := source_for_slice(sources, eff_span.file_id)
	line, col := peg.offset_to_line_col(sf.text, eff_span.lo if eff_span.lo >= 0 else offset)
	file_str, file_owned := error_msg_clone(allocator, sf.name)
	src_str, src_owned := "", false
	if clone_source && eff_span.file_id > 0 && len(sf.text) > 0 {
		src_str, src_owned = error_msg_clone(allocator, sf.text)
	}
	cloned, owned := error_msg_clone(allocator, msg)
	if !owned {
		return {kind = kind, offset = offset, line = line, col = col, span = eff_span, file = file_str, file_owned = file_owned, source = src_str, source_owned = src_owned, message = "compile error", message_owned = false}
	}
	return {kind = kind, offset = offset, line = line, col = col, span = eff_span, file = file_str, file_owned = file_owned, source = src_str, source_owned = src_owned, message = cloned, message_owned = true}
}

@(rodata)
@(private = "file")
OOM_ERROR := [1]Compile_Error{{kind = .Memory, message = "out of memory", message_owned = false}}

@(private = "file")
oom_error_slice :: proc(allocator: runtime.Allocator, src: string) -> []Compile_Error {
	out := make([]Compile_Error, 1, allocator)
	if out == nil { return OOM_ERROR[:] }
	sfs := [1]Source_File{{text = src}}
	out[0] = make_error(allocator, sfs[:], .Memory, 0, "out of memory")
	return out
}

@(private)
build_errors :: proc(allocator: runtime.Allocator, sources: []Source_File, raw: []Raw_Error) -> []Compile_Error {
	n := len(raw)
	if n == 0 { return nil }
	out := make([]Compile_Error, n, allocator)
	if out == nil {
		src0 := sources[0].text if len(sources) > 0 else ""
		return oom_error_slice(allocator, src0)
	}
	for r, i in raw {
		out[i] = make_error(allocator, sources, r.kind, r.offset, r.message, r.span, clone_source = i == 0)
	}
	return out
}

@(private = "file")
Include_Stack_Entry :: struct {
	canon_id:  string,
	disp_name: string,
}

@(private = "file")
Include_State :: struct {
	prog_alloc:  runtime.Allocator,
	scratch:     runtime.Allocator,
	max_depth:   int,
	resolver:    Module_Resolver,
	sources:     [dynamic]Source_File,
	seen_canon:  map[string]struct{},
	owned_keys:  [dynamic]string,
	stack:       [dynamic]Include_Stack_Entry,
	count:       int,
	err:         Raw_Error,
	has_err:     bool,
}

@(private = "file")
include_fail :: proc(st: ^Include_State, kind: Compile_Error_Kind, span: Span, msg: string) {
	if st.has_err { return }
	st.has_err = true
	st.err = Raw_Error{kind = kind, offset = span.lo, span = span, message = msg}
}

@(private = "file")
include_fail_clone :: proc(st: ^Include_State, kind: Compile_Error_Kind, span: Span, msg: string, fallback: string) {
	if st.has_err { return }
	cloned, cerr := strings.clone(msg, st.prog_alloc)
	if cerr != nil || len(cloned) == 0 {
		include_fail(st, kind, span, fallback)
		return
	}
	include_fail(st, kind, span, cloned)
}

@(private = "file")
include_expand_list :: proc(st: ^Include_State, decls: []Decl, out: ^[dynamic]Decl, from_file: string, depth: int) -> bool {
	for d in decls {
		if d.kind != .Include {
			if _, aerr := append(out, d); aerr != nil {
				include_fail(st, .Memory, d.span, "out of memory")
				return false
			}
			continue
		}
		if st.resolver.resolve == nil {
			include_fail(st, .Scope, d.span, "cannot resolve include: no module resolver configured")
			return false
		}
		if len(d.name) == 0 {
			include_fail(st, .Syntax, d.span, "include path cannot be empty")
			return false
		}
		if strings.index_byte(d.name, 0) >= 0 {
			include_fail(st, .Syntax, d.span, "include path contains NUL byte")
			return false
		}
		canon_id, disp_name, source_text, err_msg, ok := st.resolver.resolve(st.resolver.user, from_file, d.name, st.scratch)
		defer {
			if len(canon_id) > 0 { delete(canon_id, st.scratch) }
			if len(disp_name) > 0 { delete(disp_name, st.scratch) }
			if len(source_text) > 0 { delete(source_text, st.scratch) }
			if len(err_msg) > 0 { delete(err_msg, st.scratch) }
		}
		if !ok {
			if len(err_msg) > 0 {
				include_fail_clone(st, .Scope, d.span, err_msg, "failed to resolve include")
			} else {
				msg, merr := strings.concatenate({"cannot resolve include '", d.name, "'"}, st.prog_alloc)
				include_fail(st, .Scope, d.span, msg if merr == nil else "cannot resolve include")
			}
			return false
		}
		eff_canon := canon_id if len(canon_id) > 0 else d.name
		eff_disp := disp_name if len(disp_name) > 0 else d.name

		for entry, idx in st.stack {
			if len(entry.canon_id) > 0 && entry.canon_id == eff_canon {
				sb := strings.builder_make(st.prog_alloc)
				strings.write_string(&sb, "cyclic include: ")
				for k in idx ..< len(st.stack) {
					strings.write_string(&sb, st.stack[k].disp_name)
					strings.write_string(&sb, " -> ")
				}
				strings.write_string(&sb, eff_disp)
				include_fail(st, .Scope, d.span, strings.to_string(sb))
				return false
			}
		}
		if eff_canon in st.seen_canon {
			continue
		}
		if depth >= MAX_INCLUDE_DEPTH {
			include_fail(st, .Depth, d.span, "include nesting too deep (max 16)")
			return false
		}
		if st.count >= MAX_INCLUDES {
			include_fail(st, .Depth, d.span, "too many included files (max 64)")
			return false
		}

		cloned_disp, derr := strings.clone(eff_disp, st.prog_alloc)
		if derr != nil {
			include_fail(st, .Memory, d.span, "out of memory")
			return false
		}
		cloned_text := ""
		if len(source_text) > 0 {
			ct, terr := strings.clone(source_text, st.prog_alloc)
			if terr != nil {
				include_fail(st, .Memory, d.span, "out of memory")
				return false
			}
			cloned_text = ct
		}
		owned_canon, cerr := strings.clone(eff_canon, st.scratch)
		if cerr != nil {
			include_fail(st, .Memory, d.span, "out of memory")
			return false
		}
		if _, aerr := append(&st.owned_keys, owned_canon); aerr != nil {
			delete(owned_canon, st.scratch)
			include_fail(st, .Memory, d.span, "out of memory")
			return false
		}

		new_file_id := u32(len(st.sources))
		if _, aerr := append(&st.sources, Source_File{name = cloned_disp, text = cloned_text}); aerr != nil {
			include_fail(st, .Memory, d.span, "out of memory")
			return false
		}

		sub_parser: Parser
		sub_parser.src = transmute([]u8)cloned_text
		sub_parser.file_id = new_file_id
		sub_parser.alloc = st.prog_alloc
		sub_parser.max_depth = st.max_depth
		sub_parser.library_only = true
		lexer_init(&sub_parser.lex, sub_parser.src)
		sub_parser.cur = lexer_next(&sub_parser.lex)
		if sub_parser.cur.kind == .Error {
			msg := sub_parser.lex.err_msg if sub_parser.lex.err_msg != "" else "lexical error"
			p_fail(&sub_parser, .Lexical, msg, sub_parser.cur)
		}
		sub_decls, _, _, _, _ := parse_program(&sub_parser)
		if sub_parser.has_err {
			include_fail(st, sub_parser.err_kind, sub_parser.err_span, sub_parser.err_msg)
			return false
		}

		st.count += 1
		if _, aerr := append(&st.stack, Include_Stack_Entry{canon_id = owned_canon, disp_name = cloned_disp}); aerr != nil {
			include_fail(st, .Memory, d.span, "out of memory")
			return false
		}
		exp_ok := include_expand_list(st, sub_decls, out, cloned_disp, depth + 1)
		_ = pop(&st.stack)
		if !exp_ok { return false }
		st.seen_canon[owned_canon] = {}
	}
	return true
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
	src_name := ""
	if len(opts.source_name) > 0 {
		nc, nerr := strings.clone(opts.source_name, prog.allocator)
		if nerr != nil {
			destroy_program(prog)
			return nil, oom_error_slice(allocator, src)
		}
		src_name = nc
	}
	init_sources := [1]Source_File{{name = src_name, text = prog.source}}

	parser: Parser
	parser.src = transmute([]u8)src
	parser.file_id = 0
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
		p_raw := [1]Raw_Error{{kind = parser.err_kind, offset = parser.err_offset, span = parser.err_span, message = parser.err_msg}}
		out := build_errors(allocator, init_sources[:], p_raw[:])
		destroy_program(prog)
		return nil, out
	}

	has_include := false
	for d in var_decls {
		if d.kind == .Include { has_include = true; break }
	}
	if has_include {
		inc: Include_State
		inc.prog_alloc = prog.allocator
		inc.scratch = allocator
		inc.max_depth = max_depth
		inc.resolver = opts.resolver
		inc.sources.allocator = allocator
		inc.seen_canon.allocator = allocator
		inc.owned_keys.allocator = allocator
		inc.stack.allocator = allocator
		defer {
			for k in inc.owned_keys { delete(k, allocator) }
			delete(inc.owned_keys)
			delete(inc.seen_canon)
			delete(inc.stack)
			delete(inc.sources)
		}
		if _, serr := append(&inc.sources, init_sources[0]); serr != nil {
			destroy_program(prog)
			return nil, oom_error_slice(allocator, src)
		}
		root_disp := src_name if len(src_name) > 0 else "<sq>"
		_, _ = append(&inc.stack, Include_Stack_Entry{canon_id = src_name, disp_name = root_disp})
		expanded: [dynamic]Decl
		expanded.allocator = prog.allocator
		if !include_expand_list(&inc, var_decls, &expanded, src_name, 0) {
			p_raw := [1]Raw_Error{inc.err}
			out := build_errors(allocator, inc.sources[:], p_raw[:])
			destroy_program(prog)
			return nil, out
		}
		sources, sarr_err := make([]Source_File, len(inc.sources), prog.allocator)
		if sarr_err != nil {
			destroy_program(prog)
			return nil, oom_error_slice(allocator, src)
		}
		copy(sources, inc.sources[:])
		prog.sources = sources
		prog.decls = expanded[:]
	} else {
		sources, sarr_err := make([]Source_File, 1, prog.allocator)
		if sarr_err != nil {
			destroy_program(prog)
			return nil, oom_error_slice(allocator, src)
		}
		sources[0] = init_sources[0]
		prog.sources = sources
		prog.decls = var_decls
	}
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
		checker.cur_file_id = prog.decls[i].span.file_id
		check_decl(&checker, &prog.decls[i])
	}
	checker.cur_file_id = 0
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
		out := build_errors(allocator, prog.sources, checker.errors[:])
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
		if e.file_owned && len(e.file) > 0 {
			delete(e.file, allocator)
		}
		if e.source_owned && len(e.source) > 0 {
			delete(e.source, allocator)
		}
		if e.message_owned && len(e.message) > 0 {
			delete(e.message, allocator)
		}
	}
	if raw_data(errs) != nil {
		delete(errs, allocator)
	}
}
