package jsonpath

import "base:runtime"
import "core:mem"
import "core:slice"

// Explicit-stack RFC 9535 parser (zero native recursion) for queries and bracketed segments.

// Stack-first bump scratch allocator with lazy `Dynamic_Arena` spill for large/deep queries.
@(private)
Compile_Scratch :: struct {
	buf:      []u8,
	used:     int,
	backing:  runtime.Allocator,
	fallback: mem.Dynamic_Arena,
	spilled:  bool,
}

@(private)
compile_scratch_allocator :: proc(s: ^Compile_Scratch) -> runtime.Allocator {
	return {procedure = compile_scratch_proc, data = s}
}

@(private)
compile_scratch_destroy :: proc(s: ^Compile_Scratch) {
	if s.spilled {
		mem.dynamic_arena_destroy(&s.fallback)
		s.spilled = false
	}
}

@(private = "file")
compile_scratch_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	s := (^Compile_Scratch)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size == 0 {
			return nil, nil
		}
		align := max(alignment, 1)
		base := uintptr(raw_data(s.buf))
		off := int(mem.align_forward_uintptr(base + uintptr(s.used), uintptr(align)) - base)
		if off + size <= len(s.buf) {
			out := s.buf[off : off + size]
			if mode == .Alloc {
				mem.zero_slice(out)
			}
			s.used = off + size
			return out, nil
		}
		if !s.spilled {
			mem.dynamic_arena_init(&s.fallback, s.backing, s.backing, block_size = 4096, out_band_size = 1024)
			s.spilled = true
		}
		return mem.dynamic_arena_allocator_proc(&s.fallback, mode, size, alignment, old_memory, old_size, location)
	case .Resize, .Resize_Non_Zeroed:
		if size == 0 {
			return nil, nil
		}
		new_mode: runtime.Allocator_Mode = .Alloc if mode == .Resize else .Alloc_Non_Zeroed
		out, err := compile_scratch_proc(allocator_data, new_mode, size, alignment, nil, 0, location)
		if err != nil {
			return nil, err
		}
		if old_memory != nil && old_size > 0 {
			mem.copy_non_overlapping(raw_data(out), old_memory, min(old_size, size))
		}
		return out, nil
	case .Free:
		return nil, nil
	case .Free_All:
		s.used = 0
		if s.spilled {
			mem.dynamic_arena_reset(&s.fallback)
		}
		return nil, nil
	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Free_All, .Query_Features}
		}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

// Compiles RFC 9535 JSONPath `src` into an immutable `^Program` with precompiled literal I-Regexps and `query.Plan`.
compile :: proc(src: string, opts := Compile_Options{}, allocator := context.allocator) -> (prog: ^Program, err: Compile_Error) {
	alloc_err: runtime.Allocator_Error
	prog, alloc_err = new(Program, allocator)
	if alloc_err != nil {
		return nil, {.Memory, 0, "out of memory allocating program"}
	}
	prog.backing = allocator
	mem.dynamic_arena_init(&prog.arena, allocator, allocator, block_size = 1024, out_band_size = 512)
	prog.allocator = mem.dynamic_arena_allocator(&prog.arena)

	scratch_buf: [4096]u8 = ---
	scratch_state := Compile_Scratch{buf = scratch_buf[:], backing = allocator}
	defer compile_scratch_destroy(&scratch_state)
	scratch := compile_scratch_allocator(&scratch_state)

	p := Parser{src = src, prog = prog, arena = prog.allocator, scratch = scratch, max_depth = compile_depth_limit(opts)}
	if len(src) == 0 || src[0] != '$' {
		destroy_program(prog)
		return nil, {.Syntax, 0, "expected '$' at start of JSONPath query"}
	}
	root_q, perr := parse_root(&p)
	if perr.kind != .None {
		destroy_program(prog)
		return nil, perr
	}
	if p.i != len(src) {
		off := p.i
		destroy_program(prog)
		return nil, {.Syntax, off, "unexpected trailing characters after JSONPath query"}
	}
	prog.root = root_q
	scratch_state.used = 0
	if scratch_state.spilled {
		mem.dynamic_arena_reset(&scratch_state.fallback)
	}
	if build_plan(prog, scratch) != nil {
		destroy_program(prog)
		return nil, {.Memory, 0, "out of memory building query plan"}
	}
	return prog, {}
}

@(private)
Frame_Kind :: enum u8 {
	Query,
	Bracket,
	Or_Expr,
	And_Expr,
	Basic_Expr,
	Comparable,
	Func_Call,
}

@(private)
Parse_Frame :: struct {
	kind:             Frame_Kind,
	stage:            u8,
	allow_bare_value: bool,
	negated:          bool,
	has_space:        bool,
	seg_kind:         Segment_Kind,
	query_kind:       Query_Kind,
	cmp_op:           Compare_Op,
	func_kind:        Func_Kind,
	func_offset:      int,
	lhs:              ^Expr,
	segs:             [dynamic]Segment,
	sels:             [dynamic]Selector,
	args:             [dynamic]^Expr,
}

@(private)
Parser :: struct {
	src:          string,
	i:            int,
	prog:         ^Program,
	arena:        runtime.Allocator,
	scratch:      runtime.Allocator,
	max_depth:    int,
	frames:       [dynamic]Parse_Frame,
	result_query: Query,
	result_seg:   Segment,
	result_expr:  ^Expr,
	err:          Compile_Error,
}

@(private)
fail :: proc(p: ^Parser, kind: Error_Kind, offset: int, msg: string) -> bool {
	if p.err.kind == .None {
		p.err = {kind = kind, offset = offset, message = msg}
	}
	return false
}

@(private)
push_frame :: proc(p: ^Parser, f: Parse_Frame) -> bool {
	if len(p.frames) >= p.max_depth {
		return fail(p, .Depth, p.i, "JSONPath expression exceeds maximum nesting depth")
	}
	frame := f
	frame.segs.allocator = p.scratch
	frame.sels.allocator = p.scratch
	frame.args.allocator = p.scratch
	if _, err := append(&p.frames, frame); err != nil {
		return fail(p, .Memory, p.i, "out of memory growing parser stack")
	}
	return true
}

@(private)
pop_frame :: proc(p: ^Parser) {
	pop(&p.frames)
}

@(private)
alloc_expr :: proc(p: ^Parser, e: Expr) -> ^Expr {
	ptr, err := new_clone(e, p.arena)
	if err != nil {
		fail(p, .Memory, p.i, "out of memory allocating AST expression")
		return nil
	}
	return ptr
}

@(private = "file")
parse_root :: proc(p: ^Parser) -> (Query, Compile_Error) {
	frames, ferr := make([dynamic]Parse_Frame, 0, 8, p.scratch)
	if ferr != nil {
		return {}, {.Memory, 0, "out of memory allocating parser stack"}
	}
	p.frames = frames
	if !push_frame(p, {kind = .Query, query_kind = .Root}) {
		return {}, p.err
	}
	p.i += 1
	for len(p.frames) > 0 && p.err.kind == .None {
		f := &p.frames[len(p.frames) - 1]
		switch f.kind {
		case .Query:      step_query(p, f)
		case .Bracket:    step_bracket(p, f)
		case .Or_Expr:    step_logical_expr(p, f, .And_Expr, '|', .Or, "ValueType expression cannot be operand of '||'")
		case .And_Expr:   step_logical_expr(p, f, .Basic_Expr, '&', .And, "ValueType expression cannot be operand of '&&'")
		case .Basic_Expr: step_basic_expr(p, f)
		case .Comparable: step_comparable(p, f)
		case .Func_Call:  step_func_call(p, f)
		}
	}
	if p.err.kind != .None {
		return {}, p.err
	}
	return p.result_query, {}
}

// ---- Query & Segment Parsing ----

@(private = "file")
append_single_seg :: proc(p: ^Parser, f: ^Parse_Frame, seg_kind: Segment_Kind, sel: Selector, shorthand: bool) -> bool {
	sels, err := make([]Selector, 1, p.arena)
	if err != nil {
		return fail(p, .Memory, p.i, "out of memory allocating selector")
	}
	sels[0] = sel
	if _, aerr := append(&f.segs, Segment{kind = seg_kind, selectors = sels, shorthand = shorthand}); aerr != nil {
		return fail(p, .Memory, p.i, "out of memory appending segment")
	}
	return true
}

@(private = "file")
step_query :: proc(p: ^Parser, f: ^Parse_Frame) {
	if f.stage == 1 {
		if _, err := append(&f.segs, p.result_seg); err != nil {
			fail(p, .Memory, p.i, "out of memory appending segment")
			return
		}
		f.stage = 0
	}
	for {
		saved := p.i
		skip_s(p)
		if p.i >= len(p.src) {
			p.i = saved
			break
		}
		c := p.src[p.i]
		if c == '[' {
			p.i += 1
			f.stage = 1
			push_frame(p, {kind = .Bracket, seg_kind = .Child})
			return
		}
		if c != '.' {
			p.i = saved
			break
		}
		is_desc := p.i + 1 < len(p.src) && p.src[p.i + 1] == '.'
		p.i += 2 if is_desc else 1
		if p.i >= len(p.src) {
			fail(p, .Syntax, p.i, "unexpected end of query after '..'" if is_desc else "unexpected end of query after '.'")
			return
		}
		seg_kind := Segment_Kind.Descendant if is_desc else .Child
		if is_desc && p.src[p.i] == '[' {
			p.i += 1
			f.stage = 1
			push_frame(p, {kind = .Bracket, seg_kind = .Descendant})
			return
		}
		if p.src[p.i] == '*' {
			p.i += 1
			if !append_single_seg(p, f, seg_kind, {kind = .Wildcard}, false) {
				return
			}
			continue
		}
		name, ok := parse_member_shorthand(p)
		if !ok || !append_single_seg(p, f, seg_kind, {kind = .Name, name = name}, true) {
			return
		}
	}

	segs_out, cerr := slice.clone(f.segs[:], p.arena)
	if cerr != nil {
		fail(p, .Memory, p.i, "out of memory cloning segments")
		return
	}
	is_sing := true
	for seg in segs_out {
		if seg.kind != .Child || len(seg.selectors) != 1 || seg.has_bracket_space ||
		   (seg.selectors[0].kind != .Name && seg.selectors[0].kind != .Index) {
			is_sing = false
			break
		}
	}
	p.result_query = {kind = f.query_kind, segments = segs_out, is_singular = is_sing}
	pop_frame(p)
}

@(private = "file")
append_sel :: proc(p: ^Parser, f: ^Parse_Frame, sel: Selector) -> bool {
	if _, err := append(&f.sels, sel); err != nil {
		return fail(p, .Memory, p.i, "out of memory appending selector")
	}
	f.stage = 2
	return true
}

@(private = "file")
step_bracket :: proc(p: ^Parser, f: ^Parse_Frame) {
	if f.stage == 1 && !append_sel(p, f, {kind = .Filter, filter = p.result_expr}) {
		return
	}
	for {
		if f.stage == 0 {
			f.has_space = skip_s(p) || f.has_space
			if p.i >= len(p.src) {
				fail(p, .Syntax, p.i, "unclosed '[' in bracketed selection")
				return
			}
			switch p.src[p.i] {
			case ']':
				fail(p, .Syntax, p.i, "empty bracketed selection '[]' is not allowed" if len(f.sels) == 0 else "trailing comma before ']' in bracketed selection")
				return
			case '\'', '"':
				s, ok := parse_string_literal(p)
				if !ok || !append_sel(p, f, {kind = .Name, name = s}) {
					return
				}
			case '*':
				p.i += 1
				if !append_sel(p, f, {kind = .Wildcard}) {
					return
				}
			case '?':
				p.i += 1
				skip_s(p)
				f.stage = 1
				push_frame(p, {kind = .Or_Expr, allow_bare_value = false})
				return
			case ':', '-', '0' ..= '9':
				sel, ok := parse_index_or_slice(p)
				if !ok || !append_sel(p, f, sel) {
					return
				}
			case:
				fail(p, .Syntax, p.i, "expected selector inside '['")
				return
			}
		}
		f.has_space = skip_s(p) || f.has_space
		if p.i >= len(p.src) {
			fail(p, .Syntax, p.i, "unclosed '[' in bracketed selection")
			return
		}
		if p.src[p.i] == ',' {
			p.i += 1
			f.stage = 0
			continue
		}
		if p.src[p.i] == ']' {
			p.i += 1
			sels_out, cerr := slice.clone(f.sels[:], p.arena)
			if cerr != nil {
				fail(p, .Memory, p.i, "out of memory cloning selectors")
				return
			}
			p.result_seg = {kind = f.seg_kind, selectors = sels_out, has_bracket_space = f.has_space}
			pop_frame(p)
			return
		}
		fail(p, .Syntax, p.i, "expected ',' or ']' after selector")
		return
	}
}
