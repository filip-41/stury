package sq

import "stury:lib/base/spell"

// Compile-time static types for field checks on closed shapes. A static type is the annotation
// of a typed root (`input: T`, `let x: T`, `source s: T`, `def f(x: T)`) carried through bindings and access
// chains; for a Sequence-category expression it is the element type. nil is unknown and never
// errors. A named shape references only earlier shapes, so resolution cannot cycle, and each
// step consumes one expression node.

@(private)
static_type :: proc(c: ^Checker, e: ^Expr) -> ^Type_Expr {
	if e == nil { return nil }
	#partial switch e.kind {
	case .Ident:
		if e.is_builtin { return c.prog.input_type if e.host == .Input else nil }
		if b, ok := lookup_binding(c, e.name); ok { return b.stype }
	case .Member, .Opt_Member:
		if sq_is_host_ident(e.base, .Sources) { return source_type(c, e.name) }
		return member_type(c, static_type(c, e.base), e.name)
	case .Index, .Opt_Index:
		if sq_is_host_ident(e.base, .Sources) && e.lo != nil && e.lo.kind == .String {
			return source_type(c, e.lo.text)
		}
		t := static_type(c, e.base)
		if e.lo != nil && e.lo.kind == .String { return member_type(c, t, e.lo.text) }
		if t != nil && (t.kind == .Array || t.kind == .Map) { return t.element }
	case .Slice, .Opt_Slice:
		if t := static_type(c, e.base); t != nil && t.kind == .Array { return t }
	case .Projection:
		t := static_type(c, e.base)
		if e.base.kind == .Ident && e.base.cat == .Sequence {
			if b, ok := lookup_binding(c, e.base.name); ok && b.is_rows { return t }
		}
		if t != nil && (t.kind == .Array || t.kind == .Map) { return t.element }
	case .Binary:
		if e.op == .Coalesce {
			ta := static_type(c, e.a)
			if ta == nil || e.b == nil { return ta }
			#partial switch e.b.kind {
			case .Null, .Absent:
				return ta
			case .Array:
				if len(e.b.items) == 0 { return ta }
			case .Object:
				if len(e.b.fields) == 0 { return ta }
			}
			return ta if same_static_type(ta, static_type(c, e.b)) else nil
		}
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
same_static_type :: proc(a, b: ^Type_Expr) -> bool {
	if a == b { return true }
	if a == nil || b == nil || a.kind != b.kind { return false }
	#partial switch a.kind {
	case .Array:
		return same_static_type(a.element, b.element)
	case .Map:
		return same_static_type(a.key, b.key) && same_static_type(a.element, b.element)
	case .Named:
		if a.is_inline != b.is_inline { return false }
		if !a.is_inline { return a.name == b.name }
		if a.open != b.open || len(a.fields) != len(b.fields) { return false }
		for fa in a.fields {
			matched := false
			for fb in b.fields {
				if fb.name == fa.name {
					if !same_static_type(fa.type_expr, fb.type_expr) { return false }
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
