package xsd

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
TEXT_SLAB_SIZE :: 4096

// Shared session state managing optional `hook.Memory_Budget` and scratch arena for XSD and DTD compiles.
@(private)
Compile_Session :: struct {
	backing:   runtime.Allocator,
	out_alloc: runtime.Allocator,
	scratch:   runtime.Allocator,
	budget_at: ^hook.Memory_Budget,
	arena:     mem.Dynamic_Arena,
}

@(private)
session_begin :: proc(s: ^Compile_Session, budget: tape.Budget, allocator: runtime.Allocator) -> Error {
	s^ = {backing = allocator, out_alloc = allocator}
	if budget.memory > 0 {
		b, berr := new(hook.Memory_Budget, allocator)
		if berr != nil { return make_error(.No_Memory, "out of memory", allocator) }
		b^ = {backing = allocator, limit = budget.memory}
		s.budget_at = b
		s.out_alloc = hook.memory_budget(b)
		blk := int(min(u64(64 * 1024), max(budget.memory / 2, 256)))
		mem.dynamic_arena_init(&s.arena, s.out_alloc, s.out_alloc, block_size = blk, out_band_size = max(blk / 4, 64))
	} else {
		mem.dynamic_arena_init(&s.arena, s.out_alloc, s.out_alloc, block_size = 32 * 1024, out_band_size = 8 * 1024)
	}
	s.scratch = mem.dynamic_arena_allocator(&s.arena)
	return {}
}

@(private)
session_destroy :: proc(s: ^Compile_Session) {
	mem.dynamic_arena_destroy(&s.arena)
	if s.budget_at != nil { free(s.budget_at, s.backing) }
	s^ = {}
}

@(private)
budget_max_depth :: proc "contextless" (budget: tape.Budget) -> int {
	if budget.depth == 0 { return DEFAULT_MAX_DEPTH }
	return int(min(u64(budget.depth), u64(max(int))))
}

@(private = "file")
reserve_capped :: proc(s: ^Compile_Session, arr: ^[dynamic]$T, est, max_cap, budget_div: int) -> bool {
	if est <= 0 { return true }
	cap_n := min(est, max_cap)
	if s.budget_at != nil && s.budget_at.limit > 0 {
		lim_n := s.budget_at.limit / u64(budget_div * size_of(T))
		if lim_n < u64(cap_n) { cap_n = int(lim_n) }
	}
	return cap_n <= 0 || reserve(arr, cap_n) == nil
}

@(private)
session_init_desc :: proc(s: ^Compile_Session, est_nodes: int, est_objects := 0) -> (d: rules.Description, err: Error) {
	d = rules.description_init(s.out_alloc)
	ok := reserve_capped(s, &d.nodes, est_nodes, 4096, 2) && reserve_capped(s, &d.objects, est_objects, 2048, 4)
	if !ok || (s.budget_at != nil && s.budget_at.refused) {
		rules.description_destroy(&d)
		if s.budget_at != nil && s.budget_at.refused {
			return {}, make_error(.Budget_Exceeded, "memory budget exceeded", s.backing)
		}
		return {}, make_error(.No_Memory, "out of memory", s.backing)
	}
	return d, {}
}

@(private)
Db_Singleton :: enum u8 {
	False,
	Any,
	Null,
	Non_Empty_Array,
}

@(private)
Desc_Builder :: struct {
	d:             ^rules.Description,
	allocator:     runtime.Allocator,
	err_alloc:     runtime.Allocator,
	scratch:       runtime.Allocator,
	budget:        tape.Budget,
	mem_budget:    ^hook.Memory_Budget,
	text_intern:   map[string]string,
	text_slab:     []u8,
	text_used:     int,
	max_depth:     int,
	steps:         u64,
	err:           Error,
	builtin_nodes:      [Builtin_Type]rules.Node_Index,
	singletons:         [Db_Singleton]rules.Node_Index,
	text_node:          rules.Node_Index,
	closed_empty_attrs: i32,
	cm_buf:             []rules.Xml_Content_Model,
	cm_len:             int,
	attr_wc_buf:        []rules.Xml_Attr_Wildcard,
	attr_wc_len:        int,
	global_elem_buf:    []rules.Xml_Global_Decl,
	global_elem_len:    int,
	global_attr_buf:    []rules.Xml_Global_Decl,
	global_attr_len:    int,
	type_buf:           []rules.Xml_Type_Decl,
	type_len:           int,
	oom:                bool,
}

@(private)
db_init :: proc(
	b: ^Desc_Builder,
	d: ^rules.Description,
	out_alloc, err_alloc, scratch: runtime.Allocator,
	budget: tape.Budget,
	mem_budget: ^hook.Memory_Budget,
	intern_cap := 32,
) {
	b^ = {
		d                  = d,
		allocator          = out_alloc,
		err_alloc          = err_alloc,
		scratch            = scratch,
		budget             = budget,
		mem_budget         = mem_budget,
		text_intern        = make(map[string]string, clamp(intern_cap, 32, 2048), scratch),
		max_depth          = budget_max_depth(budget),
		text_node          = rules.NONE,
		closed_empty_attrs = -1,
	}
	for &slot in b.builtin_nodes { slot = rules.NONE }
	for &slot in b.singletons { slot = rules.NONE }
}

@(private)
db_push_slice :: proc(b: ^Desc_Builder, buf: ^[]$T, count: ^int, item: T) -> bool {
	if db_failed(b) { return false }
	if count^ == len(buf^) {
		new_cap := max(len(buf^) * 2, 4)
		grown, err := make([]T, new_cap, b.scratch)
		if err != nil { db_note_alloc_fail(b); return false }
		if count^ > 0 { copy(grown, buf^[:count^]) }
		buf^ = grown
	}
	buf^[count^] = item
	count^ += 1
	return true
}

@(private)
db_push_cm :: proc(b: ^Desc_Builder, cm: rules.Xml_Content_Model) -> bool {
	return db_push_slice(b, &b.cm_buf, &b.cm_len, cm)
}

@(private = "file")
db_clone_wildcard :: proc(b: ^Desc_Builder, wc: rules.Xml_Wildcard) -> (out: rules.Xml_Wildcard, ok: bool) {
	out = wc
	out.ns_list = nil
	if len(wc.ns_list) == 0 { return out, true }
	sl, err := make([]string, len(wc.ns_list), b.allocator)
	if err != nil { db_note_alloc_fail(b); return {}, false }
	for ns, i in wc.ns_list {
		sl[i] = db_keep(b, ns)
		if db_failed(b) { delete(sl, b.allocator); return {}, false }
	}
	out.ns_list = sl
	return out, true
}

@(private)
db_finish_xml_ext :: proc(b: ^Desc_Builder, target_ns: string) {
	if db_failed(b) { return }
	if b.cm_len == 0 && b.attr_wc_len == 0 && b.global_elem_len == 0 && b.global_attr_len == 0 && b.type_len == 0 {
		if target_ns != "" {
			b.d.ext = rules.Xml_Schema_Ext{target_namespace = target_ns}
		}
		return
	}
	ext := rules.Xml_Schema_Ext{target_namespace = target_ns}
	if b.cm_len > 0 {
		cms, cerr := make([]rules.Xml_Content_Model, b.cm_len, b.allocator)
		if cerr != nil { db_note_alloc_fail(b); return }
		ext.content_models = cms
		b.d.ext = ext
		for cm, i in b.cm_buf[:b.cm_len] {
			dst := cm
			dst.particles = nil
			if len(cm.particles) > 0 {
				ps, perr := make([]rules.Xml_Particle, len(cm.particles), b.allocator)
				if perr != nil { db_note_alloc_fail(b); return }
				dst.particles = ps
				cms[i] = dst
				for pt, j in cm.particles {
					ps[j] = pt
					ps[j].wildcard.ns_list = nil
					if pt.is_any {
						wc, wok := db_clone_wildcard(b, pt.wildcard)
						if !wok { return }
						ps[j].wildcard = wc
					}
				}
			} else {
				cms[i] = dst
			}
		}
	}
	if b.attr_wc_len > 0 {
		awcs, aerr := make([]rules.Xml_Attr_Wildcard, b.attr_wc_len, b.allocator)
		if aerr != nil { db_note_alloc_fail(b); return }
		ext.attr_wildcards = awcs
		b.d.ext = ext
		for aw, i in b.attr_wc_buf[:b.attr_wc_len] {
			wc, wok := db_clone_wildcard(b, aw.wildcard)
			if !wok { return }
			awcs[i] = {object = aw.object, wildcard = wc}
		}
	}
	if b.global_elem_len > 0 {
		gels, gerr := make([]rules.Xml_Global_Decl, b.global_elem_len, b.allocator)
		if gerr != nil { db_note_alloc_fail(b); return }
		copy(gels, b.global_elem_buf[:b.global_elem_len])
		ext.global_elements = gels
		b.d.ext = ext
	}
	if b.global_attr_len > 0 {
		gats, gaerr := make([]rules.Xml_Global_Decl, b.global_attr_len, b.allocator)
		if gaerr != nil { db_note_alloc_fail(b); return }
		copy(gats, b.global_attr_buf[:b.global_attr_len])
		ext.global_attrs = gats
		b.d.ext = ext
	}
	if b.type_len > 0 {
		tds, terr := make([]rules.Xml_Type_Decl, b.type_len, b.allocator)
		if terr != nil { db_note_alloc_fail(b); return }
		copy(tds, b.type_buf[:b.type_len])
		ext.types = tds
		b.d.ext = ext
	}
	b.d.ext = ext
}

@(private)
db_failed :: proc "contextless" (b: ^Desc_Builder) -> bool { return b.oom || b.err.kind != .None }

@(private)
db_note_alloc_fail :: proc(b: ^Desc_Builder) {
	if b.mem_budget != nil && b.mem_budget.refused {
		if b.err.kind == .None { b.err = make_error(.Budget_Exceeded, "memory budget exceeded", b.err_alloc) }
	} else {
		b.oom = true
	}
}

@(private)
db_charge_step :: proc(b: ^Desc_Builder) -> bool {
	if db_failed(b) { return false }
	b.steps += 1
	if b.budget.steps > 0 && b.steps > b.budget.steps {
		b.err = make_error(.Budget_Exceeded, "step budget exceeded", b.err_alloc)
		return false
	}
	return true
}

@(private)
db_check_depth :: proc(b: ^Desc_Builder, depth: int) -> bool {
	if db_failed(b) { return false }
	if depth > b.max_depth {
		b.err = make_error(.Budget_Exceeded, "schema nesting depth limit exceeded", b.err_alloc)
		return false
	}
	return true
}

@(private)
db_push :: proc(b: ^Desc_Builder, arr: ^[dynamic]$T, vals: ..T) -> bool {
	if db_failed(b) { return false }
	if _, err := append(arr, ..vals); err != nil { db_note_alloc_fail(b); return false }
	return true
}

// Interns and slab-packs strings into 4 KiB slabs owned by `b.d.texts`, freed whole by `rules.description_destroy`.
@(private)
db_keep :: proc(b: ^Desc_Builder, s: string) -> string {
	if db_failed(b) || s == "" { return "" }
	key_ptr, val_ptr, just_inserted, merr := map_entry(&b.text_intern, s)
	if merr != nil { db_note_alloc_fail(b); return "" }
	if !just_inserted { return val_ptr^ }
	kept: string
	if len(s) > TEXT_SLAB_SIZE / 2 {
		cp, err := strings.clone(s, b.allocator)
		if err != nil { db_note_alloc_fail(b); return "" }
		if !db_push(b, &b.d.texts, cp) { delete(cp, b.allocator); return "" }
		kept = cp
	} else {
		if b.text_used + len(s) > len(b.text_slab) {
			slab_sz := TEXT_SLAB_SIZE
			if b.budget.memory > 0 {
				slab_sz = int(min(u64(TEXT_SLAB_SIZE), max(u64(len(s)), b.budget.memory / 4)))
			}
			slab, err := make([]u8, slab_sz, b.allocator)
			if err != nil { db_note_alloc_fail(b); return "" }
			if !db_push(b, &b.d.texts, string(slab)) { delete(slab, b.allocator); return "" }
			b.text_slab, b.text_used = slab, 0
		}
		dst := b.text_slab[b.text_used : b.text_used + len(s)]
		copy(dst, s)
		b.text_used += len(s)
		kept = string(dst)
	}
	key_ptr^ = kept
	val_ptr^ = kept
	return kept
}

@(private)
db_add_node :: proc(b: ^Desc_Builder, n: rules.Node) -> rules.Node_Index {
	n := n
	if db_failed(b) { rules.node_destroy_slices(&n, b.allocator); return rules.NONE }
	max_n := u64(b.budget.nodes) if b.budget.nodes > 0 else u64(DEFAULT_MAX_NODES)
	if u64(len(b.d.nodes)) >= max_n {
		rules.node_destroy_slices(&n, b.allocator)
		b.err = make_error(.Budget_Exceeded, "schema node budget exceeded", b.err_alloc)
		return rules.NONE
	}
	if !db_push(b, &b.d.nodes, n) { rules.node_destroy_slices(&n, b.allocator); return rules.NONE }
	return rules.Node_Index(len(b.d.nodes) - 1)
}

@(private)
db_scalar :: proc(b: ^Desc_Builder, n: rules.Node) -> rules.Node_Index {
	n := n
	n.array, n.object = -1, -1
	return db_add_node(b, n)
}

@(private)
db_add_object :: proc(b: ^Desc_Builder, o: rules.Object) -> i32 {
	if db_failed(b) || !db_push(b, &b.d.objects, o) {
		delete(o.members, b.allocator)
		return -1
	}
	return i32(len(b.d.objects) - 1)
}

@(private = "file")
db_add_array :: proc(b: ^Desc_Builder, arr: rules.Array) -> i32 {
	if db_failed(b) || !db_push(b, &b.d.arrays, arr) { return -1 }
	return i32(len(b.d.arrays) - 1)
}

@(private = "file", rodata)
SINGLETON_NODES := [Db_Singleton]rules.Node{
	.False           = {kinds = {}},
	.Any             = {kinds = rules.EVERY_KIND},
	.Null            = {kinds = {.Null}},
	.Non_Empty_Array = {kinds = {.Array}, rules = {min_items = 1}},
}

@(private)
db_singleton :: proc(b: ^Desc_Builder, kind: Db_Singleton) -> rules.Node_Index {
	if b.singletons[kind] == rules.NONE {
		b.singletons[kind] = db_scalar(b, SINGLETON_NODES[kind])
	}
	return b.singletons[kind]
}

@(private)
db_builtin_node :: proc(b: ^Desc_Builder, bt: Builtin_Type, assert_format: bool) -> rules.Node_Index {
	if cached := b.builtin_nodes[bt]; cached != rules.NONE { return cached }
	idx := db_add_node(b, build_builtin_node(bt, assert_format))
	b.builtin_nodes[bt] = idx
	return idx
}

@(private)
db_ref_node :: proc(b: ^Desc_Builder, target: rules.Node_Index) -> rules.Node_Index {
	return db_scalar(b, rules.Node{kinds = rules.EVERY_KIND, ref = target})
}

@(private)
db_mixed_text_node :: proc(b: ^Desc_Builder) -> rules.Node_Index {
	if b.text_node != rules.NONE { return b.text_node }
	str_item := db_scalar(b, rules.Node{kinds = {.String}})
	if db_failed(b) { return rules.NONE }
	arr_idx := db_add_array(b, rules.Array{items = str_item})
	if db_failed(b) { return rules.NONE }
	b.text_node = db_add_node(b, rules.Node{kinds = {.String, .Array}, array = arr_idx, object = -1})
	return b.text_node
}

@(private)
db_name_node :: proc(b: ^Desc_Builder, idx: rules.Node_Index, name: string) {
	if db_failed(b) || idx == rules.NONE || name == "" || idx in b.d.names { return }
	kept := db_keep(b, name)
	if db_failed(b) { return }
	if _, err := map_insert(&b.d.names, idx, kept); err != nil { db_note_alloc_fail(b) }
}

@(private)
db_add_root :: proc(b: ^Desc_Builder, name: string, idx: rules.Node_Index) {
	if db_failed(b) || idx == rules.NONE || name == "" { return }
	for r in b.d.roots {
		if r.name == name { return }
	}
	kept := db_keep(b, name)
	if !db_failed(b) { _ = db_push(b, &b.d.roots, rules.Named_Root{name = kept, node = idx}) }
}

@(private)
db_wrap_array :: proc(b: ^Desc_Builder, item_node: rules.Node_Index, min_occurs, max_occurs: u64) -> rules.Node_Index {
	if db_failed(b) { return rules.NONE }
	arr_idx := db_add_array(b, rules.Array{items = item_node})
	if db_failed(b) { return rules.NONE }
	node := rules.Node{kinds = {.Array}, array = arr_idx, object = -1}
	if min_occurs > 0 { node.rules.min_items = min_occurs }
	if max_occurs != UNBOUNDED { node.rules.max_items = max_occurs }
	return db_add_node(b, node)
}

// Wraps an element type node in `{"<root_name>": <inner>}` matching stury's XML tape model.
@(private)
db_wrap_root :: proc(b: ^Desc_Builder, root_name: string, inner: rules.Node_Index) -> rules.Node_Index {
	false_n := db_singleton(b, .False)
	if db_failed(b) { return rules.NONE }
	members, merr := make([]rules.Member, 1, b.allocator)
	if merr != nil { db_note_alloc_fail(b); return rules.NONE }
	members[0] = {name = db_keep(b, root_name), node = inner, required = true}
	if db_failed(b) { delete(members, b.allocator); return rules.NONE }
	oidx := db_add_object(b, rules.Object{members = members, additional = false_n, keys = rules.NONE})
	if db_failed(b) { return rules.NONE }
	return db_add_node(b, rules.Node{kinds = {.Object}, array = -1, object = oidx, title = db_keep(b, root_name)})
}

// Wraps text content (`#text`) with projected attribute members into `target_slot`.
@(private)
db_wrap_text_with_attrs :: proc(
	b: ^Desc_Builder,
	text_node: rules.Node_Index,
	text_required: bool,
	extra_members: []rules.Member,
	any_attr, nillable: bool,
	title, doc_text: string,
	target_slot: rules.Node_Index,
) {
	if db_failed(b) { return }
	members, merr := make([]rules.Member, 1 + len(extra_members), b.allocator)
	if merr != nil { db_note_alloc_fail(b); return }
	members[0] = {name = db_keep(b, "#text"), node = text_node, required = text_required}
	copy(members[1:], extra_members)
	if db_failed(b) { delete(members, b.allocator); return }
	add_node := rules.NONE if any_attr else db_singleton(b, .False)
	oidx := db_add_object(b, rules.Object{members = members, additional = add_node, keys = rules.NONE})
	if db_failed(b) { return }
	kinds := rules.Kinds{.Object}
	if nillable { kinds += {.Null} }
	b.d.nodes[target_slot] = rules.Node{
		kinds = kinds, array = -1, object = oidx,
		title = db_keep(b, title), description = db_keep(b, doc_text),
	}
}

@(private)
db_closed_empty_attrs :: proc(b: ^Desc_Builder) -> i32 {
	if b.closed_empty_attrs >= 0 { return b.closed_empty_attrs }
	false_n := db_singleton(b, .False)
	if db_failed(b) { return -1 }
	b.closed_empty_attrs = db_add_object(b, rules.Object{additional = false_n, keys = rules.NONE})
	return b.closed_empty_attrs
}

// Builds the 1-based `rules.Node.attributes` index for an XML element under `.Xml_Facts`.
// Returns `0` only when no attributes are declared and `any_attr` is true with an unconstrained (`##any`, `skip`) wildcard.
@(private)
db_attr_object_ref :: proc(b: ^Desc_Builder, members: []rules.Member, any_attr: bool, wc := Xsd_Wildcard{}) -> i32 {
	if db_failed(b) { return 0 }
	constrained_wc := any_attr && (wc.ns_rule != .Any || wc.process != .Skip)
	if len(members) == 0 && !constrained_wc {
		if any_attr { return 0 }
		oidx := db_closed_empty_attrs(b)
		return oidx + 1 if oidx >= 0 else 0
	}
	out: []rules.Member
	if len(members) > 0 {
		sl, merr := make([]rules.Member, len(members), b.allocator)
		if merr != nil { db_note_alloc_fail(b); return 0 }
		copy(sl, members)
		out = sl
	}
	add_node := rules.NONE if any_attr else db_singleton(b, .False)
	if db_failed(b) { delete(out, b.allocator); return 0 }
	oidx := db_add_object(b, rules.Object{members = out, additional = add_node, keys = rules.NONE})
	if oidx < 0 { return 0 }
	if constrained_wc {
		_ = db_push_slice(b, &b.attr_wc_buf, &b.attr_wc_len, rules.Xml_Attr_Wildcard{
			object   = oidx,
			wildcard = {ns_rule = wc.ns_rule, process = wc.process, ns_list = wc.ns_list},
		})
	}
	return oidx + 1
}

@(private)
db_attr_prop_name :: proc(b: ^Desc_Builder, mode: Attribute_Mode, name: string) -> string {
	if mode == .At_Prefix {
		joined, jerr := strings.concatenate({"@", name}, b.scratch)
		if jerr != nil { db_note_alloc_fail(b); return "" }
		return db_keep(b, joined)
	}
	return db_keep(b, name)
}

@(private)
db_final_error :: proc(b: ^Desc_Builder) -> Error {
	if b.err.kind != .None { return b.err }
	if b.mem_budget != nil && b.mem_budget.refused { return make_error(.Budget_Exceeded, "memory budget exceeded", b.err_alloc) }
	return make_error(.No_Memory, "out of memory", b.err_alloc)
}

@(private)
populate_schema_meta :: proc(
	target_ns, root_name: string,
	root_candidates: int,
	attrs: []Attr_Meta,
	allocator: runtime.Allocator,
	meta: ^Schema_Meta,
) -> bool {
	meta^ = {}
	mem.dynamic_arena_init(&meta.arena, allocator, allocator)
	a := mem.dynamic_arena_allocator(&meta.arena)
	clone_opt :: proc(s: string, a: runtime.Allocator, ok: ^bool) -> string {
		if !ok^ || s == "" { return "" }
		cp, err := strings.clone(s, a)
		if err != nil { ok^ = false; return "" }
		return cp
	}
	ok := true
	meta.target_namespace = clone_opt(target_ns, a, &ok)
	meta.root_element = clone_opt(root_name, a, &ok)
	meta.root_candidates = root_candidates
	if !ok { schema_meta_destroy(meta); return false }
	if len(attrs) == 0 { return true }
	out, aerr := make([]Attr_Meta, len(attrs), a)
	if aerr != nil { schema_meta_destroy(meta); return false }
	for m, i in attrs {
		out[i] = {
			element = clone_opt(m.element, a, &ok), name = clone_opt(m.name, a, &ok),
			type_name = clone_opt(m.type_name, a, &ok), default_val = clone_opt(m.default_val, a, &ok),
			fixed_val = clone_opt(m.fixed_val, a, &ok),
			use = m.use, has_default = m.has_default, has_fixed = m.has_fixed,
		}
		if !ok { schema_meta_destroy(meta); return false }
	}
	meta.attributes = out
	return true
}
