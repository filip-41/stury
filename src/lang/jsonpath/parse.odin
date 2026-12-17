package jsonpath

import "base:runtime"
import "core:mem"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Explicit-stack RFC 9535 parser for queries and bracketed segments.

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
compile_scratch_init :: #force_inline proc(s: ^Compile_Scratch, buf: []u8, backing: runtime.Allocator) -> runtime.Allocator {
	s.buf = buf
	s.used = 0
	s.backing = backing
	s.spilled = false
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
		if size < 0 {
			return nil, .Invalid_Argument
		}
		if size == 0 {
			return nil, nil
		}
		align := max(alignment, 1)
		base := uintptr(raw_data(s.buf))
		aligned := int(((base + uintptr(s.used) + uintptr(align - 1)) &~ uintptr(align - 1)) - base)
		if aligned <= len(s.buf) && size <= len(s.buf) - aligned {
			out := s.buf[aligned : aligned + size]
			if mode == .Alloc {
				mem.zero_slice(out)
			}
			s.used = aligned + size
			return out, nil
		}
		if !s.spilled {
			mem.dynamic_arena_init(&s.fallback, s.backing, s.backing, block_size = 4096, out_band_size = 1024)
			s.spilled = true
		}
		return mem.dynamic_arena_allocator_proc(&s.fallback, mode, size, alignment, old_memory, old_size, location)
	case .Resize, .Resize_Non_Zeroed:
		if size < 0 {
			return nil, .Invalid_Argument
		}
		if size == 0 {
			return nil, nil
		}
		if old_memory != nil && old_size > 0 {
			base := uintptr(raw_data(s.buf))
			ptr := uintptr(old_memory)
			if ptr >= base && ptr < base + uintptr(len(s.buf)) {
				off := int(ptr - base)
				if size <= old_size {
					if off + old_size == s.used {
						s.used = off + size
					}
					return s.buf[off : off + size], nil
				}
				if off + old_size == s.used && size <= len(s.buf) - off {
					if mode == .Resize {
						mem.zero_slice(s.buf[off + old_size : off + size])
					}
					s.used = off + size
					return s.buf[off : off + size], nil
				}
			}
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
compile :: proc(src: string, opts := Compile_Options{}, allocator := context.allocator) -> (prog: ^Program, err: query.Compile_Error) {
	if len(src) == 0 || src[0] != '$' {
		return nil, {kind = .Syntax, offset = 0, message = "expected '$' at start of JSONPath query"}
	}
	alloc_err: runtime.Allocator_Error
	prog, alloc_err = new(Program, allocator)
	if alloc_err != nil {
		return nil, {kind = .Memory, offset = 0, message = "out of memory allocating program"}
	}
	prog.plan.allocator = allocator
	mem.dynamic_arena_init(&prog.arena, allocator, allocator, block_size = 1024, out_band_size = 512)
	arena := mem.dynamic_arena_allocator(&prog.arena)

	scratch_buf: [4096]u8 = ---
	scratch_state: Compile_Scratch = ---
	scratch := compile_scratch_init(&scratch_state, scratch_buf[:], allocator)
	defer compile_scratch_destroy(&scratch_state)

	max_depth := opts.max_depth if opts.max_depth > 0 else tape.DEFAULT_DEPTH
	p := Parser{src = src, prog = prog, arena = arena, scratch = scratch, max_depth = max_depth}
	root_q, perr := parse_root(&p)
	if perr.kind != .None {
		destroy_program(prog)
		return nil, perr
	}
	if p.i != len(src) {
		off := p.i
		destroy_program(prog)
		return nil, {kind = .Syntax, offset = off, message = "unexpected trailing characters after JSONPath query"}
	}
	prog.root = root_q
	scratch_state.used = 0
	if scratch_state.spilled {
		mem.dynamic_arena_reset(&scratch_state.fallback)
	}
	if build_plan(prog, scratch) != nil {
		destroy_program(prog)
		return nil, {kind = .Memory, offset = 0, message = "out of memory building query plan"}
	}
	prog.fast_shape, prog.split_idx = classify_fast_shape(prog.root.segments)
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
	mark:             int, // start offset into `p.segs`, `p.sels`, or `p.args`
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
	segs:         [dynamic]Segment,
	sels:         [dynamic]Selector,
	args:         [dynamic]^Expr,
	result_query: Query,
	result_seg:   Segment,
	result_expr:  ^Expr,
	err:          query.Compile_Error,
}

@(private)
fail :: proc(p: ^Parser, kind: query.Compile_Error_Kind, offset: int, msg: string) -> bool {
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
	#partial switch frame.kind {
	case .Query:     frame.mark = len(p.segs)
	case .Bracket:   frame.mark = len(p.sels)
	case .Func_Call: frame.mark = len(p.args)
	}
	if _, err := append(&p.frames, frame); err != nil {
		return fail(p, .Memory, p.i, "out of memory growing parser stack")
	}
	return true
}

@(private)
pop_frame :: proc(p: ^Parser) {
	f := pop(&p.frames)
	#partial switch f.kind {
	case .Query:     non_zero_resize(&p.segs, f.mark)
	case .Bracket:   non_zero_resize(&p.sels, f.mark)
	case .Func_Call: non_zero_resize(&p.args, f.mark)
	}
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
parse_root :: proc(p: ^Parser) -> (Query, query.Compile_Error) {
	frames, ferr := make([dynamic]Parse_Frame, 0, 8, p.scratch)
	if ferr != nil {
		return {}, {kind = .Memory, offset = 0, message = "out of memory allocating parser stack"}
	}
	p.frames = frames
	p.segs.allocator = p.scratch
	p.sels.allocator = p.scratch
	p.args.allocator = p.scratch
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

// ---- Query and segment parsing

@(private = "file")
append_single_seg :: proc(p: ^Parser, seg_kind: Segment_Kind, sel: Selector) -> bool {
	sels, err := make([]Selector, 1, p.arena)
	if err != nil {
		return fail(p, .Memory, p.i, "out of memory allocating selector")
	}
	sels[0] = sel
	if _, aerr := append(&p.segs, Segment{kind = seg_kind, selectors = sels}); aerr != nil {
		return fail(p, .Memory, p.i, "out of memory appending segment")
	}
	return true
}

@(private = "file")
step_query :: proc(p: ^Parser, f: ^Parse_Frame) {
	if f.stage == 1 {
		if _, err := append(&p.segs, p.result_seg); err != nil {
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
			if !append_single_seg(p, seg_kind, {kind = .Wildcard}) {
				return
			}
			continue
		}
		name, ok := parse_member_shorthand(p)
		if !ok || !append_single_seg(p, seg_kind, {kind = .Name, name = name}) {
			return
		}
	}

	segs_out, cerr := slice.clone(p.segs[f.mark:], p.arena)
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
	if _, err := append(&p.sels, sel); err != nil {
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
				fail(p, .Syntax, p.i, "empty bracketed selection '[]' is not allowed" if len(p.sels) == f.mark else "trailing comma before ']' in bracketed selection")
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
			sels_out, cerr := slice.clone(p.sels[f.mark:], p.arena)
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
