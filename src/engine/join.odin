package engine

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// Multi-source loading and streaming join execution (`--with name=file`) over any format spec.

Aux_Source :: struct {
	name:            string,
	src:             []u8,
	spec:            Spec,
	opts:            tape.Options,
	framing:         Framing,
	index_by_key:    string,
	has_max_records: bool,
	max_records:     u64,
}

Aux_Kind :: enum u8 {
	None,
	Single_Doc,
	Record_Array,
	Record_Members,
}

Aux_Member :: struct {
	key: string,
	doc: tape.Document,
}

Aux_Binding :: struct {
	name:           string,
	spec:           Spec,
	kind:           Aux_Kind,
	index_key:      string,
	doc:            tape.Document,
	docs:           []tape.Document,
	blocks:     []tape.Worker_Record_Block, // backing bump slabs for `docs` when non-empty
	members:    []Aux_Member,
	partial:        bool,
	records:        u64,
	allocator:      runtime.Allocator,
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

Join_Eval_Doc_Proc :: #type proc(ctx: rawptr, aux: ^Aux_Set, doc: ^tape.Document, meta: Record_Meta, emit: Emitter) -> Exec_Error

Join_Exec_Options :: struct {
	exec:     Exec_Options,
	route:    Route_Options,
	aux_eval: Join_Eval_Doc_Proc,
	aux_ctx:  rawptr,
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
	raw_val := query.NULL
	#partial switch b.kind {
	case .Single_Doc:
		raw_val = query.make_array(h, 0) or_return if len(b.doc.nodes) == 0 else query.document_value(h, b.doc, owned = false) or_return
	case .Record_Array:
		raw_val = query.make_array(h, len(b.docs)) or_return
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
	case .Record_Members:
		raw_val = query.make_object(h, len(b.members)) or_return
		for m in b.members {
			kstr, ks := query.text_value(h, m.key)
			if ks != .Ok {
				query.release(h, raw_val)
				return query.NULL, ks
			}
			mv := query.NULL
			if len(m.doc.nodes) > 0 {
				ms: query.Status
				mv, ms = query.document_value(h, m.doc, owned = false)
				if ms != .Ok {
					query.release(h, kstr)
					query.release(h, raw_val)
					return query.NULL, ms
				}
			}
			if ps := query.object_put(h, &raw_val, kstr, mv); ps != .Ok {
				query.release(h, raw_val)
				return query.NULL, ps
			}
		}
	}
	if b.index_key == "" || (query.type_of(raw_val) != .Array && query.type_of(raw_val) != .Object) {
		return raw_val, .Ok
	}
	defer query.release(h, raw_val)
	return query.index_by_field(h, raw_val, b.index_key)
}

@(require_results)
aux_binding_hash_index :: proc(b: ^Aux_Binding, h: ^query.Heap, key_field := "") -> (res: query.Hash_Index, status: query.Status) {
	if b == nil || h == nil {
		return {}, .Error
	}
	field := key_field if key_field != "" else b.index_key
	if b.kind == .Single_Doc && len(b.doc.nodes) > 0 {
		coll := query.document_value(h, b.doc, owned = false) or_return
		defer query.release(h, coll)
		if field == "" {
			return query.hash_index_build(h, coll, nil)
		}
		return query.hash_index_build_field(h, coll, field)
	}
	idx: query.Hash_Index
	query.hash_index_init(&idx, h)
	ok := false
	defer if !ok {
		query.hash_index_destroy(&idx)
	}
	for d in b.docs {
		hash_index_add_doc(&idx, h, d, field) or_return
	}
	for m in b.members {
		hash_index_add_doc(&idx, h, m.doc, field) or_return
	}
	query.hash_index_seal(&idx) or_return
	ok = true
	return idx, .Ok
}

execute_with_sources :: proc(
	plan: ^query.Plan,
	src: []u8,
	spec: Spec,
	framing := Framing.Single,
	aux_sources: []Aux_Source = nil,
	opts := Join_Exec_Options{},
) -> (res: Exec_Result, load_res: Aux_Load_Result) {
	alloc := opts.exec.allocator if opts.exec.allocator.procedure != nil else context.allocator
	aux_set, lres := load_aux_sources(plan, aux_sources, alloc)
	if lres.err != .None {
		return {err = lres.err, read_err = lres.read_err}, lres
	}
	defer destroy_aux_set(&aux_set)

	r_opts := opts.route
	if r_opts.runner == nil {
		r_opts.runner = opts.exec.runner if opts.exec.runner != nil else opts.exec.read.runner
	}
	r_opts.input_bytes = len(src)

	eff := opts.exec
	eff.allocator = alloc
	adapter: Join_Exec_Adapter

	if opts.aux_eval != nil {
		has_workers := opts.exec.workers.init != nil
		eval_parent := opts.exec.eval_ctx if opts.exec.eval_ctx != nil else opts.aux_ctx

		adapter = {
			user_workers       = opts.exec.workers,
			user_spine_collect = opts.exec.spine_collect,
			alloc              = alloc,
			eval_slot          = {hdr = {aux = &aux_set, user_ctx = eval_parent, aux_eval = opts.aux_eval}, adapter = &adapter},
		}
		thread_safe_user := opts.exec.eval_ctx_thread_safe || eval_parent == nil || has_workers
		r_opts.serial_eval_ctx = r_opts.serial_eval_ctx || !thread_safe_user

		if has_workers {
			eff.workers = {
				init        = join_worker_init,
				fini        = join_worker_fini,
				merge       = join_worker_merge if opts.exec.workers.merge != nil else nil,
				on_fallback = join_worker_on_fallback if opts.exec.workers.on_fallback != nil else nil,
			}
			// `join_worker_init` expects `^Bridge_Slot`; prevent raw `eval_each` from receiving wrapped workers.
			eff.eval_each = nil
		} else {
			eff.eval_ctx_thread_safe = thread_safe_user
			if opts.exec.workers.on_fallback != nil {
				eff.workers.on_fallback = join_worker_on_fallback
			}
		}
		eff.eval, eff.eval_ctx = join_eval_bridge, &adapter.eval_slot
		if opts.exec.spine_collect != nil {
			eff.spine_collect = join_spine_collect_bridge
		}
	}
	defer destroy_slot_serial_ctx(&adapter.eval_slot, adapter.user_workers.fini)

	dec := decide(plan, spec, framing, r_opts)
	exec_res := execute(plan, &dec, src, eff)
	if exec_res.err == .None && adapter.eval_slot.serial_ready && adapter.user_workers.merge != nil {
		if merr := adapter.user_workers.merge(adapter.eval_slot.hdr.user_ctx, 0, adapter.eval_slot.serial_ctx); merr != .None {
			exec_res.err = merr
		}
	}
	return exec_res, {}
}

// ---- Adapter hooks for `execute_with_sources`

@(private = "file")
Bridge_Header :: struct {
	aux:       ^Aux_Set,
	user_ctx:  rawptr,
	aux_eval:  Join_Eval_Doc_Proc,
	is_worker: bool,
}

@(private = "file")
Bridge_Slot :: struct {
	using hdr:    Bridge_Header,
	adapter:      ^Join_Exec_Adapter,
	serial_ctx:   rawptr,
	serial_ready: bool,
}

@(private = "file")
Join_Exec_Adapter :: struct {
	eval_slot:          Bridge_Slot,
	user_workers:       Worker_Hooks,
	user_spine_collect: Spine_Collect_Proc,
	alloc:              runtime.Allocator,
}

@(private = "file")
Join_Worker_Ctx :: struct {
	using hdr: Bridge_Header,
	slot:      ^Bridge_Slot,
	alloc:     runtime.Allocator,
}

@(private = "file")
slot_effective_user_ctx :: proc(h: ^Bridge_Header) -> rawptr {
	if h.is_worker {
		return h.user_ctx
	}
	slot := (^Bridge_Slot)(h)
	if slot.adapter == nil || slot.adapter.user_workers.init == nil {
		return slot.hdr.user_ctx
	}
	if !slot.serial_ready {
		slot.serial_ctx = slot.adapter.user_workers.init(slot.hdr.user_ctx, 0, slot.adapter.alloc)
		slot.serial_ready = true
	}
	return slot.serial_ctx
}

@(private = "file")
destroy_slot_serial_ctx :: proc(slot: ^Bridge_Slot, fini: proc(parent_ctx: rawptr, worker_idx: int, worker_ctx: rawptr)) {
	if slot.serial_ready {
		if fini != nil {
			fini(slot.hdr.user_ctx, 0, slot.serial_ctx)
		}
		slot.serial_ctx, slot.serial_ready = nil, false
	}
}

@(private = "file")
join_worker_init :: proc(parent_ctx: rawptr, worker_idx: int, alloc: runtime.Allocator) -> rawptr {
	slot := (^Bridge_Slot)(parent_ctx)
	ws, err := new(Join_Worker_Ctx, alloc)
	if err != nil {
		return nil
	}
	ws^ = {hdr = slot.hdr, slot = slot, alloc = alloc}
	ws.hdr.is_worker = true
	ws.hdr.user_ctx = slot.adapter.user_workers.init(slot.hdr.user_ctx, worker_idx, alloc)
	return ws
}

@(private = "file")
join_worker_fini :: proc(_: rawptr, worker_idx: int, worker_ctx: rawptr) {
	ws := (^Join_Worker_Ctx)(worker_ctx)
	if ws == nil {
		return
	}
	if fini := ws.slot.adapter.user_workers.fini; fini != nil {
		fini(ws.slot.hdr.user_ctx, worker_idx, ws.hdr.user_ctx)
	}
	free(ws, ws.alloc)
}

@(private = "file")
join_worker_merge :: proc(_: rawptr, worker_idx: int, worker_ctx: rawptr) -> Exec_Error {
	ws := (^Join_Worker_Ctx)(worker_ctx)
	if ws == nil || ws.slot == nil || ws.slot.adapter == nil {
		return .No_Memory
	}
	if merge := ws.slot.adapter.user_workers.merge; merge != nil {
		return merge(ws.slot.hdr.user_ctx, worker_idx, ws.hdr.user_ctx)
	}
	return .None
}

@(private = "file")
join_worker_on_fallback :: proc(parent_ctx: rawptr, discard_file_idx: int, discard_from_lo: u64) {
	slot := (^Bridge_Slot)(parent_ctx)
	if slot == nil || slot.adapter == nil {
		return
	}
	if on_fb := slot.adapter.user_workers.on_fallback; on_fb != nil {
		on_fb(slot.hdr.user_ctx, discard_file_idx, discard_from_lo)
	}
}

@(private = "file")
join_eval_bridge :: proc(ctx: rawptr, doc: ^tape.Document, meta: Record_Meta, emit: Emitter) -> Exec_Error {
	if ctx == nil {
		return .No_Memory
	}
	h := (^Bridge_Header)(ctx)
	return h.aux_eval(slot_effective_user_ctx(h), h.aux, doc, meta, emit) if h.aux_eval != nil else .Unsupported
}

@(private = "file")
join_spine_collect_bridge :: proc(ctx: rawptr, doc: ^tape.Document, item_outputs: [][]u8, emit: Emitter) -> Exec_Error {
	if ctx == nil {
		return .Unsupported
	}
	slot := (^Bridge_Slot)(ctx)
	if slot.adapter == nil || slot.adapter.user_spine_collect == nil {
		return .Unsupported
	}
	return slot.adapter.user_spine_collect(slot.hdr.user_ctx, doc, item_outputs, emit)
}
