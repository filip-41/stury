package sq

import "core:fmt"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Lowers `shape Name { ... }` declarations directly to rules.Description and a compiled
// schema_check.Plan owned by the Program.

@(private = "file")
MAX_SHAPE_NODES :: 65536

@(private)
Shape_Builder :: struct {
	c:            ^Checker,
	desc:         rules.Description,
	offset:       int,
	failed:       bool,
	named_memo:   map[string]rules.Node_Index,
	active_named: map[string]bool,
}

@(private)
sb_add_node :: proc(b: ^Shape_Builder, node: rules.Node) -> rules.Node_Index {
	if len(b.desc.nodes) >= MAX_SHAPE_NODES {
		c_error(b.c, .Shape, b.offset, "shape exceeds maximum node count")
		b.failed = true
		return rules.NONE
	}
	idx := rules.Node_Index(len(b.desc.nodes))
	_, err := append(&b.desc.nodes, node)
	if err != nil {
		c_error(b.c, .Memory, b.offset, "out of memory")
		b.failed = true
		return rules.NONE
	}
	return idx
}

@(private)
sb_scalar_node :: proc(b: ^Shape_Builder, kinds: rules.Kinds, format := "") -> rules.Node_Index {
	node := rules.Node{kinds = kinds, array = -1, object = -1}
	if format != "" {
		node.rules.format = format
		node.rules.assert_format = true
	}
	return sb_add_node(b, node)
}

@(private)
sb_build_type :: proc(b: ^Shape_Builder, te: ^Type_Expr, depth: int, ignore_nullable := false) -> rules.Node_Index {
	if te == nil { return rules.NONE }
	if depth >= b.c.max_depth {
		c_error(b.c, .Depth, te.offset, "type nesting too deep")
		b.failed = true
		return rules.NONE
	}
	idx: rules.Node_Index = rules.NONE
	switch te.kind {
	case .Bool:           idx = sb_scalar_node(b, {.Bool})
	case .Int:            idx = sb_scalar_node(b, {.Integer})
	case .Float, .Number: idx = sb_scalar_node(b, {.Number})
	case .String:         idx = sb_scalar_node(b, {.String})
	case .Bytes:          idx = sb_scalar_node(b, {.Bytes})
	case .Date:           idx = sb_scalar_node(b, {.String}, format = "date")
	case .Time:           idx = sb_scalar_node(b, {.String}, format = "local-time")
	case .Datetime:       idx = sb_scalar_node(b, {.String}, format = "local-date-time")
	case .Any:            idx = sb_scalar_node(b, rules.EVERY_KIND)
	case .Array:
		item := sb_build_type(b, te.element, depth + 1)
		if item == rules.NONE { item = sb_scalar_node(b, rules.EVERY_KIND) }
		arr_idx := i32(len(b.desc.arrays))
		if _, err := append(&b.desc.arrays, rules.Array{items = item}); err != nil {
			c_error(b.c, .Memory, te.offset, "out of memory")
			b.failed = true
			return rules.NONE
		}
		idx = sb_add_node(b, rules.Node{kinds = {.Array}, array = arr_idx, object = -1})
	case .Map:
		if te.key == nil || te.key.kind != .String || te.key.nullable {
			c_error(b.c, .Shape, te.offset, "map key type must be non-nullable string")
			b.failed = true
		}
		key_node := sb_build_type(b, te.key, depth + 1) if te.key != nil else rules.NONE
		val_node := sb_build_type(b, te.element, depth + 1)
		if val_node == rules.NONE { val_node = sb_scalar_node(b, rules.EVERY_KIND) }
		obj_idx := i32(len(b.desc.objects))
		if _, err := append(&b.desc.objects, rules.Object{additional = val_node, keys = key_node}); err != nil {
			c_error(b.c, .Memory, te.offset, "out of memory")
			b.failed = true
			return rules.NONE
		}
		idx = sb_add_node(b, rules.Node{kinds = {.Object}, array = -1, object = obj_idx})
	case .Named:
		if te.is_inline {
			idx = sb_build_object_fields(b, te.fields, te.open, te.offset, depth + 1)
		} else {
			if b.active_named[te.name] {
				c_error_parts(b.c, .Depth, te.offset, "recursive shape definition", "recursive shape '", te.name, "'")
				b.failed = true
				return rules.NONE
			}
			if cached, ok := b.named_memo[te.name]; ok {
				idx = cached
			} else {
				named := shape_ast_find(b.c, te.name)
				if named == nil {
					c_error_parts(b.c, .Scope, te.offset, "unknown shape", "unknown shape type '", te.name, "'")
					b.failed = true
					return rules.NONE
				}
				if b.active_named == nil { b.active_named = make(map[string]bool, 8, b.c.alloc) }
				b.active_named[te.name] = true
				idx = sb_build_object_fields(b, named.fields, named.open, named.offset, depth + 1)
				delete_key(&b.active_named, te.name)
				if idx != rules.NONE && !b.failed {
					if b.named_memo == nil { b.named_memo = make(map[string]rules.Node_Index, 8, b.c.alloc) }
					b.named_memo[te.name] = idx
				}
			}
		}
	}
	if idx == rules.NONE { return rules.NONE }
	if te.nullable && !ignore_nullable {
		if te.kind == .Named && !te.is_inline {
			node := b.desc.nodes[idx]
			node.kinds |= rules.Kinds{.Null}
			return sb_add_node(b, node)
		}
		b.desc.nodes[idx].kinds |= rules.Kinds{.Null}
	}
	return idx
}

@(private)
sb_build_object_fields :: proc(b: ^Shape_Builder, fields: []Shape_Field, open: bool, offset: int, depth: int) -> rules.Node_Index {
	if depth >= b.c.max_depth {
		c_error(b.c, .Depth, offset, "shape nesting too deep")
		b.failed = true
		return rules.NONE
	}
	members := make([]rules.Member, len(fields), b.c.alloc)
	if members == nil && len(fields) > 0 {
		c_error(b.c, .Memory, offset, "out of memory")
		b.failed = true
		return rules.NONE
	}
	seen_fields := make(map[string]bool, len(fields), b.c.alloc)
	defer delete(seen_fields)
	for field, i in fields {
		if seen_fields[field.name] {
			c_error_parts(b.c, .Shape, field.offset, "duplicate shape field", "duplicate shape field '", field.name, "'")
			b.failed = true
		} else if seen_fields != nil {
			seen_fields[field.name] = true
		}
		node := sb_build_type(b, field.type_expr, depth + 1)
		if node == rules.NONE {
			node = sb_scalar_node(b, rules.EVERY_KIND)
		}
		members[i] = rules.Member{
			name     = field.name,
			node     = node,
			required = !field.optional,
		}
	}
	additional := sb_scalar_node(b, {}) if !open else rules.NONE
	obj_idx := i32(len(b.desc.objects))
	if _, err := append(&b.desc.objects, rules.Object{
		members    = members,
		additional = additional,
		keys       = rules.NONE,
	}); err != nil {
		c_error(b.c, .Memory, offset, "out of memory")
		b.failed = true
		return rules.NONE
	}
	return sb_add_node(b, rules.Node{kinds = {.Object}, array = -1, object = obj_idx})
}

@(private = "file")
compile_desc_plan :: proc(c: ^Checker, b: ^Shape_Builder, root: rules.Node_Index, before_errs: int, offset: int, label: string) -> (plan: check.Plan, ok: bool) {
	defer {
		delete(b.named_memo)
		delete(b.active_named)
	}
	b.desc.root = root
	if b.failed || len(c.errors) > before_errs || root == rules.NONE {
		if len(c.errors) == before_errs {
			c_error(c, .Memory, offset, "out of memory")
		}
		rules.description_destroy(&b.desc)
		return {}, false
	}
	cerr: check.Compile_Error
	plan, cerr = check.compile(&b.desc, c.alloc)
	if cerr.kind != .None {
		c_error_parts(c, .Shape, offset, "type schema failed to compile", label, " failed to compile schema (", cerr.keyword, ")")
		check.plan_destroy(&plan)
		rules.description_destroy(&b.desc)
		return {}, false
	}
	return plan, true
}

@(private = "file")
append_compiled_shape :: proc(c: ^Checker, name: string, desc: rules.Description, plan: check.Plan, offset: int) -> (idx: int, ok: bool) {
	cs := Compiled_Shape{name = name, description = desc, plan = plan}
	if _, err := append(&c.shapes, cs); err != nil {
		check.plan_destroy(&cs.plan)
		rules.description_destroy(&cs.description)
		c_error(c, .Memory, offset, "out of memory")
		return -1, false
	}
	return len(c.shapes) - 1, true
}

// Validates and compiles a root type annotation `te` (from `input: T`, `source s: T`, `let x: T`).
// Reuses existing `Shape_Decl` plans for `.Named`, registers inline object shapes in `c.shapes`,
// and attaches arena-owned `check.Plan` for compound/temporal types. Simple scalars return `-1`.
@(private)
compile_type_expr :: proc(c: ^Checker, te: ^Type_Expr) -> (plan_idx: int, ok: bool) {
	if te == nil { return -1, true }
	#partial switch te.kind {
	case .Bool, .Int, .Float, .Number, .String, .Bytes, .Any:
		return -1, true
	case .Named:
		if !te.is_inline {
			for s, i in c.shapes {
				if s.name == te.name {
					te.plan_idx = i
					te.has_plan = true
					return i, true
				}
			}
			c_error_parts(c, .Scope, te.offset, "unknown shape", "unknown shape type '", te.name, "'")
			return -1, false
		}
		if te.has_plan { return te.plan_idx, true }
		before := len(c.errors)
		b := Shape_Builder{c = c, offset = te.offset, desc = rules.description_init(c.alloc)}
		root := sb_build_object_fields(&b, te.fields, te.open, te.offset, 0)
		plan, pok := compile_desc_plan(c, &b, root, before, te.offset, "inline object type")
		if !pok { return -1, false }
		synth_name := fmt.aprintf("object#%d", len(c.shapes) + 1, allocator = c.alloc)
		if len(synth_name) == 0 {
			check.plan_destroy(&plan)
			rules.description_destroy(&b.desc)
			c_error(c, .Memory, te.offset, "out of memory")
			return -1, false
		}
		idx, aok := append_compiled_shape(c, synth_name, b.desc, plan, te.offset)
		if !aok { return -1, false }
		te.name = synth_name
		te.plan_idx = idx
		te.has_plan = true
		return idx, true
	}
	if te.compiled_plan != nil { return -1, true }
	before := len(c.errors)
	b := Shape_Builder{c = c, offset = te.offset, desc = rules.description_init(c.alloc)}
	root := sb_build_type(&b, te, 0, ignore_nullable = true)
	plan, pok := compile_desc_plan(c, &b, root, before, te.offset, "type annotation")
	if !pok { return -1, false }
	rules.description_destroy(&b.desc)
	ptr, perr := new(check.Plan, c.alloc)
	if perr != nil || ptr == nil {
		check.plan_destroy(&plan)
		c_error(c, .Memory, te.offset, "out of memory")
		return -1, false
	}
	ptr^ = plan
	te.compiled_plan = ptr
	return -1, true
}

@(private)
compile_shape_decl :: proc(c: ^Checker, decl: ^Decl) -> bool {
	if decl == nil || decl.shape == nil { return false }
	sd := decl.shape
	for prev in c.shape_names {
		if prev == sd.name {
			c_error_parts(c, .Shape, sd.offset, "duplicate shape name", "duplicate shape name '", sd.name, "'")
			return false
		}
	}
	if _, err := append(&c.shape_names, sd.name); err != nil {
		c_error(c, .Memory, sd.offset, "out of memory")
		return false
	}

	before := len(c.errors)
	b := Shape_Builder{c = c, offset = sd.offset, desc = rules.description_init(c.alloc)}
	root := sb_build_object_fields(&b, sd.fields, sd.open, sd.offset, 0)
	plan, pok := compile_desc_plan(c, &b, root, before, sd.offset, "shape")
	if !pok { return false }
	if _, aok := append_compiled_shape(c, sd.name, b.desc, plan, sd.offset); !aok { return false }
	if _, err := append(&c.shape_asts, Shape_Ref{name = sd.name, decl = sd}); err != nil {
		c_error(c, .Memory, sd.offset, "out of memory")
		return false
	}
	return true
}
