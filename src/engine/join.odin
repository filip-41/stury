package engine

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// Multi-source auxiliary loading (`--with name=file`) over any format spec.

Aux_Source :: struct {
	name:      string,
	file_path: string,
	src:       []u8,
	spec:      Spec,
	opts:      tape.Options,
	framing:   Framing,
}

Aux_Kind :: enum u8 {
	None,
	Single_Doc,
	Record_Array,
}

Aux_Binding :: struct {
	name:      string,
	file_path: string,
	spec:      Spec,
	kind:      Aux_Kind,
	doc:       tape.Document,
	docs:      []tape.Document,
	blocks:    []tape.Worker_Record_Block, // backing bump slabs for `docs` when non-empty
	partial:   bool,
	records:   u64,
	allocator: runtime.Allocator,
}

Aux_Set :: struct {
	bindings:  []Aux_Binding,
	allocator: runtime.Allocator,
}

Aux_Load_Result :: struct {
	err:      Exec_Error,
	read_err: tape.Error,
	failed:   string,
}

@(require_results)
load_aux_sources :: proc(
	plan: ^query.Plan,
	sources: []Aux_Source,
	allocator := context.allocator,
) -> (set: Aux_Set, res: Aux_Load_Result) {
	alloc := allocator if allocator.procedure != nil else context.allocator
	if len(sources) == 0 {
		return {allocator = alloc}, {}
	}
	bindings, berr := make([]Aux_Binding, len(sources), alloc)
	if berr != nil {
		return {}, {err = .No_Memory, read_err = berr}
	}
	set = {bindings = bindings, allocator = alloc}
	for s, idx in sources {
		b, lres := load_one_aux_source(plan, s, alloc)
		if lres.err != .None {
			destroy_aux_set(&set)
			lres.failed = s.name
			return {}, lres
		}
		set.bindings[idx] = b
	}
	return set, {}
}

destroy_aux_set :: proc(set: ^Aux_Set) {
	if set == nil {
		return
	}
	alloc := set.allocator if set.allocator.procedure != nil else context.allocator
	for &b in set.bindings {
		destroy_aux_binding(&b)
	}
	delete(set.bindings, alloc)
	set^ = {}
}

aux_binding_for :: proc "contextless" (set: ^Aux_Set, name: string) -> (^Aux_Binding, bool) {
	if set == nil || name == "" {
		return nil, false
	}
	for &b in set.bindings {
		if b.name == name {
			return &b, true
		}
	}
	return nil, false
}

@(require_results)
aux_binding_to_value :: proc(b: ^Aux_Binding, h: ^query.Heap) -> (val: query.Value, status: query.Status) {
	if b == nil || h == nil || b.kind == .None {
		return query.NULL, .Ok
	}
	#partial switch b.kind {
	case .Single_Doc:
		if len(b.doc.nodes) == 0 {
			return query.make_array(h, 0)
		}
		return query.document_value(h, b.doc, owned = false)
	case .Record_Array:
		raw_val := query.make_array(h, len(b.docs)) or_return
		for d in b.docs {
			if len(d.nodes) == 0 {
				continue
			}
			elem, es := query.document_value(h, d, owned = false)
			if es != .Ok || query.append_owned(h, &raw_val, elem) != .Ok {
				query.release(h, raw_val)
				return query.NULL, es if es != .Ok else .Error
			}
		}
		return raw_val, .Ok
	}
	return query.NULL, .Ok
}
