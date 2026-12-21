package sq

import "stury:lib/base/spell"

// Compile-time static types for field checks on closed shapes. A static type is the annotation
// of a typed root (`input: T`, `let x: T`, `source s: T`, `def f(x: T)`) carried through bindings and access
// chains; for a Sequence-category expression it is the element type. nil is unknown and never
// errors. A named shape references only earlier shapes, so resolution cannot cycle, and each
// step consumes one expression node.

@(private)
static_type :: proc(c: ^Checker, e: ^Expr, depth := 0) -> ^Type_Expr {
	if e == nil { return nil }
	max_d := c.max_depth if c.max_depth > 0 else DEFAULT_MAX_DEPTH
	if depth >= max_d {
		if !c.had_error { c_error(c, .Depth, e.offset, "type check nesting too deep") }
		return nil
	}

	// Unwind postfix access chains iteratively to prevent stack overflow on deep chains.
	stack_steps: [64]^Expr
	heap_steps: [dynamic]^Expr
	use_heap := false
	step_count := 0
	defer if use_heap { delete(heap_steps) }

	cur := e
	t: ^Type_Expr
	has_root := false
	walk: for cur != nil {
		#partial switch cur.kind {
		case .Member, .Opt_Member:
			if sq_is_host_ident(cur.base, .Sources) {
				t = source_type(c, cur.name)
				has_root = true
				break walk
			}
		case .Index, .Opt_Index:
			if sq_is_host_ident(cur.base, .Sources) && cur.lo != nil && cur.lo.kind == .String {
				t = source_type(c, cur.lo.text)
				has_root = true
				break walk
			}
		case .Slice, .Opt_Slice, .Projection:
		case:
			break walk
		}
		if depth + step_count >= max_d {
			if !c.had_error { c_error(c, .Depth, cur.offset, "type check nesting too deep") }
			return nil
		}
		if step_count < len(stack_steps) && !use_heap {
			stack_steps[step_count] = cur
		} else {
			if !use_heap {
				heap_steps.allocator = c.alloc
				if _, aerr := append(&heap_steps, ..stack_steps[:step_count]); aerr != nil {
					c_error(c, .Memory, cur.offset, "out of memory")
					return nil
				}
				use_heap = true
			}
			if _, aerr := append(&heap_steps, cur); aerr != nil {
				c_error(c, .Memory, cur.offset, "out of memory")
				return nil
			}
		}
		step_count += 1
		cur = cur.base
	}

	if !has_root {
		t = static_type_leaf(c, cur, depth + step_count, max_d)
	}
	steps := heap_steps[:] if use_heap else stack_steps[:step_count]
	for i := len(steps) - 1; i >= 0 && t != nil; i -= 1 {
		s := steps[i]
		#partial switch s.kind {
		case .Member, .Opt_Member:
			t = member_type(c, t, s.name)
		case .Index, .Opt_Index:
			if s.lo != nil && s.lo.kind == .String {
				t = member_type(c, t, s.lo.text)
			} else if t.kind == .Array || t.kind == .Map {
				t = t.element
			} else {
				t = nil
			}
		case .Slice, .Opt_Slice:
			t = t if t.kind == .Array else nil
		case .Projection:
			if s.base != nil && s.base.kind == .Ident && s.base.cat == .Sequence {
				if b, ok := lookup_binding(c, s.base.name); ok && b.is_rows {
					continue
				}
			}
			t = t.element if (t.kind == .Array || t.kind == .Map) else nil
		}
	}
	return t
}

@(private = "file")
static_type_leaf :: proc(c: ^Checker, e: ^Expr, depth, max_d: int) -> ^Type_Expr {
	if e == nil { return nil }
	if depth >= max_d {
		if !c.had_error { c_error(c, .Depth, e.offset, "type check nesting too deep") }
		return nil
	}
	#partial switch e.kind {
	case .Ident:
		if e.is_builtin { return c.prog.input_type if e.host == .Input else nil }
		if b, ok := lookup_binding(c, e.name); ok { return b.stype }
	case .Call:
		if !e.call_is_builtin && e.call_def >= 0 && e.call_def < len(c.defs) {
			return c.defs[e.call_def].return_type
		}
	case .Binary:
		if e.op == .Coalesce {
			ta := static_type(c, e.a, depth + 1)
			if ta == nil || e.b == nil { return ta }
			#partial switch e.b.kind {
			case .Null, .Absent:
				return ta
			case .Array:
				if len(e.b.items) == 0 { return ta }
			case .Object:
				if len(e.b.fields) == 0 { return ta }
			}
			return ta if same_static_type(ta, static_type(c, e.b, depth + 1), max_d) else nil
		}
	case .If:
		if !e.has_else || e.else_expr == nil { return nil }
		tt := static_type(c, e.then_expr, depth + 1)
		if tt == nil { return nil }
		et := static_type(c, e.else_expr, depth + 1)
		return tt if same_static_type(tt, et, max_d) else nil
	case .Match:
		if len(e.arms) == 0 { return nil }
		first := e.arms[0].body_type
		if first == nil { return nil }
		for i in 1 ..< len(e.arms) {
			if !same_static_type(first, e.arms[i].body_type, max_d) { return nil }
		}
		return first
	}
	return nil
}

@(private = "file")
source_type :: proc(c: ^Checker, name: string) -> ^Type_Expr {
	for &d in c.prog.decls {
		if d.kind == .Source && d.name == name { return d.type_expr }
	}
	return nil
}

@(private = "file")
same_static_type :: proc(a, b: ^Type_Expr, max_depth := DEFAULT_MAX_DEPTH, depth := 0) -> bool {
	if a == b { return true }
	if a == nil || b == nil || a.kind != b.kind || depth >= max_depth { return false }
	#partial switch a.kind {
	case .Array:
		return same_static_type(a.element, b.element, max_depth, depth + 1)
	case .Map:
		return same_static_type(a.key, b.key, max_depth, depth + 1) && same_static_type(a.element, b.element, max_depth, depth + 1)
	case .Named:
		if a.is_inline != b.is_inline { return false }
		if !a.is_inline { return a.name == b.name }
		if a.open != b.open || len(a.fields) != len(b.fields) { return false }
		for fa in a.fields {
			matched := false
			for fb in b.fields {
				if fb.name == fa.name {
					if !same_static_type(fa.type_expr, fb.type_expr, max_depth, depth + 1) { return false }
					matched = true
					break
				}
			}
			if !matched { return false }
		}
		return true
	}
	return true
}

// Static type of the elements a `for`/`group` binds from `src`.
@(private)
elem_type :: proc(c: ^Checker, src: ^Expr) -> ^Type_Expr {
	t := static_type(c, src)
	if t == nil || src.cat == .Sequence { return t }
	return t.element if t.kind == .Array else nil
}

@(private = "file")
shape_fields :: proc(c: ^Checker, t: ^Type_Expr) -> (fields: []Shape_Field, open: bool, name: string, ok: bool) {
	if t == nil || t.kind != .Named { return }
	if t.is_inline { return t.fields, t.open, "", true }
	sd := shape_ast_find(c, t.name)
	if sd == nil { return }
	return sd.fields, sd.open, sd.name, true
}

@(private = "file")
member_type :: proc(c: ^Checker, t: ^Type_Expr, name: string) -> ^Type_Expr {
	if t != nil && t.kind == .Map { return t.element }
	fields, _, _, _ := shape_fields(c, t)
	for f in fields {
		if f.name == name { return f.type_expr }
	}
	return nil
}

// Types the bindings of an identifier, record, or array pattern bound in the current scope.
@(private)
type_pattern :: proc(c: ^Checker, pat: ^Pattern, t: ^Type_Expr) {
	if pat == nil || t == nil { return }
	#partial switch pat.kind {
	case .Bind:
		if b := bind_find_ptr_in(c, c.cur_scope, pat.name); b != nil { b.stype = t }
	case .Record:
		for f in pat.fields { type_pattern(c, f.pattern, member_type(c, t, f.key)) }
	case .Array:
		if t.kind == .Array {
			for item in pat.items { type_pattern(c, item, t.element) }
		}
	case .Structural:
		type_pattern(c, pat.inner, t)
	}
}

// Reports a read of `name` from `base` when its static type is a closed shape without that field.
@(private)
check_field :: proc(c: ^Checker, base: ^Expr, name: string, offset: int) {
	fields, open, shape, ok := shape_fields(c, static_type(c, base))
	if !ok || open { return }
	for f in fields {
		if f.name == name { return }
	}
	names := make([]string, len(fields), c.alloc)
	for f, i in fields {
		if i < len(names) { names[i] = f.name }
	}
	hint := spell.did_you_mean(name, names)
	p := [?]string{"shape '", shape, "' has no field '", name, "'; did you mean '", hint, "'?"}
	if shape == "" { p[0], p[1], p[2] = "type", "", " has no field '" }
	msg := p[:]
	if hint == "" {
		p[4] = "'"
		msg = p[:5]
	}
	c_error_parts(c, .Type, offset, "unknown field", ..msg)
}
