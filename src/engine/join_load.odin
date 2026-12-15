package engine

import "base:runtime"
import "core:strings"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Auxiliary source loading, demand narrowing, and hash-index extraction helpers.

@(private)
destroy_aux_binding :: proc(b: ^Aux_Binding) {
	if b == nil {
		return
	}
	alloc := b.allocator if b.allocator.procedure != nil else context.allocator
	delete(b.name, alloc)
	delete(b.index_key, alloc)
	switch b.kind {
	case .None:
	case .Single_Doc:
		tape.destroy(&b.doc)
	case .Record_Array:
		if b.docs_in_blocks {
			for &blk in b.blocks {
				tape.record_block_free(&blk.block)
			}
			delete(b.blocks, alloc)
		} else {
			for &d in b.docs {
				tape.destroy(&d)
			}
		}
		delete(b.docs, alloc)
	case .Record_Members:
		for &m in b.members {
			delete(m.key, alloc)
			tape.destroy(&m.doc)
		}
		delete(b.members, alloc)
	}
	b^ = {}
}

@(private)
hash_index_add_doc :: proc(idx: ^query.Hash_Index, h: ^query.Heap, d: tape.Document, field: string) -> query.Status {
	if len(d.nodes) == 0 {
		return .Ok
	}
	row := query.document_value(h, d, owned = false) or_return
	defer query.release(h, row)
	key, has_key, ks := extract_aux_row_key(h, row, field)
	defer query.release(h, key)
	if ks != .Ok {
		return ks
	}
	if has_key && key.kind != .Absent {
		return query.hash_index_add(idx, key, row)
	}
	return .Ok
}

@(private = "file")
extract_aux_row_key :: proc(h: ^query.Heap, row: query.Value, field: string) -> (key: query.Value, ok: bool, status: query.Status) {
	if field == "" {
		return query.retain(row), true, .Ok
	}
	if query.type_of(row) != .Object {
		return query.ABSENT, false, .Ok
	}
	v, s := query.member(h, row, field)
	if s != .Ok || v.kind == .Absent {
		return query.ABSENT, false, s
	}
	return v, true, .Ok
}

@(private)
load_one_aux_source :: proc(plan: ^query.Plan, s: Aux_Source, alloc: runtime.Allocator) -> (Aux_Binding, Aux_Load_Result) {
	entry, spec_ok := entry_of_spec(s.spec)
	if !spec_ok {
		return {}, {err = .Unsupported, read_err = tape.Bad_Option{"spec"}}
	}
	name_copy, nerr := strings.clone(s.name, alloc)
	if nerr != nil {
		return {}, {err = .No_Memory, read_err = nerr}
	}
	key_copy: string
	if s.index_by_key != "" {
		kerr: runtime.Allocator_Error
		key_copy, kerr = strings.clone(s.index_by_key, alloc)
		if kerr != nil {
			delete(name_copy, alloc)
			return {}, {err = .No_Memory, read_err = kerr}
		}
	}
	b := Aux_Binding{name = name_copy, spec = entry.spec, framing = s.framing, index_key = key_copy, group_dups = s.group_dups, allocator = alloc}
	cleanup := true
	defer if cleanup {
		destroy_aux_binding(&b)
	}

	aux_named, has_named := query.aux_named_for(plan, s.name)
	aux_dem := &aux_named.demand if has_named else nil
	has_dem := has_named
	eff_mode := aux_dem.mode if (plan != nil && has_dem) else query.Demand_Mode.Whole
	b.demand_mode = eff_mode
	if plan != nil && has_dem && eff_mode == .None {
		b.kind = .None
		cleanup = false
		return b, {}
	}

	has_cap := false
	max_recs := u64(0)
	if has_named && aux_named.has_max_records {
		has_cap = true
		max_recs = aux_named.max_records
	}
	if s.has_max_records {
		if !has_cap || s.max_records < max_recs {
			has_cap = true
			max_recs = s.max_records
		}
	}

	is_tabular := .Tabular_Header in entry.caps
	is_columnar := .Columnar_Buffered_Write in entry.caps
	use_framed := s.framing != .Single && !is_columnar && (!is_tabular || (has_cap && !dups_needs_build(entry, s.opts.dups)))
	lres := load_aux_framed(&b, entry, s, aux_dem, has_cap, max_recs, alloc) if use_framed else load_aux_single_doc(&b, entry, s, aux_dem, alloc)
	if lres.err != .None {
		return {}, lres
	}
	cleanup = false
	return b, {}
}

@(private = "file")
load_aux_single_doc :: proc(b: ^Aux_Binding, entry: Format_Entry, s: Aux_Source, aux_dem: ^query.Source_Demand, alloc: runtime.Allocator) -> Aux_Load_Result {
	if aux_dem != nil && aux_dem.mode == .Partial && entry.supports_scan && !dups_needs_build(entry, s.opts.dups) {
		ro := s.opts
		ro.runner = nil
		dem, dem_owned, derr := prepare_single_aux_demand(aux_dem, s.index_by_key, alloc)
		if derr != nil {
			return {err = .No_Memory, read_err = derr}
		}
		defer if dem_owned {
			tape.destroy_demand(&dem)
		}
		doc, ser := scan(s.src, &dem, entry.spec, {}, ro, alloc)
		if ser != nil {
			return {err = .No_Memory if is_alloc_err(ser) else .Read_Error, read_err = ser}
		}
		if aux_all_mismatched(&doc, aux_dem.paths) {
			tape.destroy(&doc)
		} else {
			b.kind, b.doc, b.partial, b.records = .Single_Doc, doc, true, 1
			return {}
		}
	}
	doc, ber := build(s.src, entry.spec, s.opts, alloc)
	if ber != nil {
		return {err = .No_Memory if is_alloc_err(ber) else .Read_Error, read_err = ber}
	}
	b.kind, b.doc, b.partial, b.records = .Single_Doc, doc, false, 1
	return {}
}

// Reports whether any `All{}` wildcard step in `paths` landed on a non-`.Array` container in `doc`
// (e.g. SQL planned `[].metadata.name` assuming a table array, while the loaded file is a single object).
@(private = "file")
aux_all_mismatched :: proc(doc: ^tape.Document, paths: []query.Demand_Path) -> bool {
	if len(doc.nodes) == 0 {
		return false
	}
	r := tape.Reader{doc = doc}
	for p in paths {
		cur := tape.ROOT
		steps: for step in p.steps {
			#partial switch st in step {
			case tape.All:
				if doc.nodes[cur].kind != .Array {
					return true
				}
				break steps
			case tape.Name:
				if doc.nodes[cur].kind != .Object {
					break steps
				}
				nxt, pres := tape.member(r, cur, string(st))
				if pres != .Found {
					break steps
				}
				cur = nxt
			case tape.Index:
				if doc.nodes[cur].kind != .Array {
					break steps
				}
				nxt, pres := tape.element(r, cur, int(st))
				if pres != .Found {
					break steps
				}
				cur = nxt
			}
		}
	}
	return false
}

@(private = "file")
prepare_single_aux_demand :: proc(aux_dem: ^query.Source_Demand, index_by_key: string, alloc: runtime.Allocator) -> (dem: tape.Demand, owned: bool, err: runtime.Allocator_Error) {
	if index_by_key == "" {
		return aux_dem.demand, false, nil
	}
	prefix_end, matched_pi := 0, -1
	outer: for p, pi in aux_dem.paths {
		for step, si in p.steps {
			if _, is_all := step.(tape.All); is_all {
				prefix_end, matched_pi = si, pi
				break outer
			}
		}
	}
	prefix := aux_dem.paths[matched_pi].steps[:prefix_end] if matched_pi >= 0 else nil
	if matched_pi >= 0 && prefix_end > 0 {
		for p in aux_dem.paths {
			for step in p.steps {
				if _, is_all := step.(tape.All); is_all {
					if !tape.steps_prefix(prefix, p.steps) {
						prefix = nil
					}
					break
				}
			}
			if prefix == nil {
				break
			}
		}
	}

	key_steps := make([]tape.Step, len(prefix) + 2, alloc) or_return
	defer delete(key_steps, alloc)
	copy(key_steps[:len(prefix)], prefix)
	key_steps[len(prefix)] = tape.All{}
	key_steps[len(prefix) + 1] = tape.Name(index_by_key)

	for p in aux_dem.paths {
		if tape.steps_equal(p.steps, key_steps) && p.grain == .Whole && p.limit == 0 {
			return aux_dem.demand, false, nil
		}
	}

	n := len(aux_dem.paths)
	raw_steps := make([][]tape.Step, n + 1, alloc) or_return
	defer delete(raw_steps, alloc)
	grains := make([]tape.Grain, n + 1, alloc) or_return
	defer delete(grains, alloc)
	limits := make([]int, n + 1, alloc) or_return
	defer delete(limits, alloc)
	for p, i in aux_dem.paths {
		raw_steps[i], grains[i], limits[i] = p.steps, p.grain, p.limit
	}
	raw_steps[n], grains[n], limits[n] = key_steps, .Whole, 0
	d := tape.demand_of(raw_steps, grains, limits, aux_dem.facts, alloc) or_return
	return d, true, nil
}

@(private = "file")
push_aux_record :: proc(
	docs_dyn: ^[dynamic]tape.Document,
	members_dyn: ^[dynamic]Aux_Member,
	is_members: bool,
	fmt_ptr: ^tape.Format,
	src: []u8,
	r_info: tape.Record,
	doc: tape.Document,
	alloc: runtime.Allocator,
) -> Aux_Load_Result {
	d := doc
	if is_members {
		key_str, kok := tape.node_text_read(fmt_ptr, src, r_info.key, alloc)
		if !kok {
			tape.destroy(&d)
			return {err = .No_Memory}
		}
		if _, aerr := append(members_dyn, Aux_Member{key = key_str, doc = d}); aerr != nil {
			delete(key_str, alloc)
			tape.destroy(&d)
			return {err = .No_Memory, read_err = aerr}
		}
	} else if _, aerr := append(docs_dyn, d); aerr != nil {
		tape.destroy(&d)
		return {err = .No_Memory, read_err = aerr}
	}
	return {}
}

@(private = "file")
load_aux_json_lines_parallel :: proc(
	b: ^Aux_Binding,
	s: Aux_Source,
	jspec: json.Spec,
	use_scan: bool,
	rec_dem: ^tape.Demand,
	alloc: runtime.Allocator,
) -> (res: Aux_Load_Result, handled: bool) {
	if jspec != .Json || s.opts.runner == nil || s.opts.runner.threads <= 0 || s.opts.pieces != nil {
		return {}, false
	}
	if len(s.src) < tape.PARALLEL_RECORDS_FROM || s.opts.budget.memory > 0 || s.opts.budget.steps > 0 {
		return {}, false
	}
	pos := u64(spell.bom_length(s.src))
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc := tape.cut_delim_chunks(s.src, pos, '\n', s.opts.runner, chunks[:])
	if nc < 2 {
		return {}, false
	}

	Chunk_Out :: struct #align(tape.CACHE_LINE) {
		docs:     [dynamic]tape.Document,
		err:      Exec_Error,
		read_err: tape.Error,
	}
	Par_Aux_Job :: struct {
		src:       []u8,
		jspec:     json.Spec,
		ro:        tape.Options,
		use_scan:  bool,
		rec_dem:   ^tape.Demand,
		chunks:    []tape.Record_Chunk,
		outs:      []Chunk_Out,
		blocks:    []tape.Worker_Record_Block,
		alloc_w:   hook.Locked_Allocator,
		scratch_w: hook.Locked_Allocator,
		lscratch:  runtime.Allocator,
	}

	outs, oerr := make([]Chunk_Out, nc, alloc)
	if oerr != nil {
		return {err = .No_Memory, read_err = oerr}, true
	}
	blocks, berr := make([]tape.Worker_Record_Block, nc, alloc)
	if berr != nil {
		delete(outs, alloc)
		return {err = .No_Memory, read_err = berr}, true
	}
	job := Par_Aux_Job{
		src      = s.src,
		jspec    = jspec,
		ro       = s.opts,
		use_scan = use_scan,
		rec_dem  = rec_dem,
		chunks   = chunks[:nc],
		outs     = outs,
		blocks   = blocks,
	}
	job.ro.runner = nil
	hook.locked_allocator_init(&job.alloc_w, alloc)
	job.lscratch = locked_scratch_init(&job.alloc_w, &job.scratch_w, s.opts.scratch)
	moved_blocks := false
	defer {
		for &co in outs {
			delete(co.docs)
		}
		delete(outs, alloc)
		if !moved_blocks {
			for &blk in blocks {
				tape.record_block_free(&blk.block)
			}
			delete(blocks, alloc)
		}
	}

	run_chunk :: proc(arg: rawptr, k: int) {
		j := (^Par_Aux_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_w)
		co := &j.outs[k]
		blk := &j.blocks[k].block
		co.docs.allocator = lalloc
		blk.backing = lalloc
		blk.outgrown.allocator = lalloc
		slab_alloc := tape.record_block_allocator(blk)

		c := j.chunks[k]
		chunk_ro := j.ro
		if j.lscratch.procedure != nil {
			chunk_ro.scratch = j.lscratch
		}
		frame_ro := chunk_ro
		if !j.use_scan {
			frame_ro.dups = .Last
		}
		lr := json.records_open(j.src[:c.hi], .Lines, j.jspec, frame_ro)
		if k > 0 {
			lr.pos = c.lo
			lr.at = .Open
		}
		defer tape.destroy_records(&lr)
		if lr.err != nil {
			co.err = .No_Memory if is_alloc_err(lr.err) else .Read_Error
			co.read_err = lr.err
			return
		}

		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		batch_docs: [RECORD_BATCH_SIZE]tape.Document = ---
		answers: [RECORD_BATCH_SIZE]tape.Span_Answer = ---
		for {
			n := json.records_scan(&lr, j.rec_dem, out_recs[:], batch_docs[:], {}, lalloc) if j.use_scan else json.records_find(&lr, nil, out_recs[:], answers[:], {}, lalloc)
			if n == 0 {
				break
			}
			for i in 0 ..< n {
				r_info := out_recs[i]
				if r_info.err != nil {
					co.err = .No_Memory if is_alloc_err(r_info.err) else .Read_Error
					co.read_err = r_info.err
					return
				}
				rec_doc: tape.Document
				if j.use_scan {
					cerr: runtime.Allocator_Error
					rec_doc, cerr = tape.clone_document(&batch_docs[i], slab_alloc)
					if cerr != nil {
						co.err, co.read_err = .No_Memory, cerr
						return
					}
				} else {
					berr: tape.Error
					rec_doc, berr = json.build(record_slice(j.src, r_info), j.jspec, chunk_ro, slab_alloc)
					if berr != nil {
						co.err = .No_Memory if is_alloc_err(berr) else .Read_Error
						co.read_err = berr
						return
					}
				}
				if _, aerr := append(&co.docs, rec_doc); aerr != nil {
					co.err, co.read_err = .No_Memory, aerr
					return
				}
			}
		}
		if lr.err != nil {
			co.err = .No_Memory if is_alloc_err(lr.err) else .Read_Error
			co.read_err = lr.err
		}
	}

	tape.fan_each(s.opts.runner, nc, run_chunk, &job)

	// Rebind backing allocators from stack-local `job.alloc_w` to caller `alloc` immediately so
	// both error cleanup and transferred ownership never reference `job.alloc_w` after return.
	for &blk in blocks {
		if blk.backing.procedure != nil {
			blk.backing = alloc
			blk.outgrown.allocator = alloc
		}
	}

	total := 0
	for &co in outs {
		if co.err != .None {
			return {err = co.err, read_err = co.read_err}, true
		}
		total += len(co.docs)
	}
	all_docs, derr := make([]tape.Document, total, alloc)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}, true
	}
	at := 0
	for &co in outs {
		if len(co.docs) > 0 {
			copy(all_docs[at:], co.docs[:])
			at += len(co.docs)
		}
	}
	moved_blocks = true
	b.partial = use_scan
	b.kind = .Record_Array
	b.docs = all_docs
	b.blocks = blocks
	b.docs_in_blocks = true
	b.records = u64(total)
	return {}, true
}

@(private = "file")
load_aux_framed :: proc(b: ^Aux_Binding, entry: Format_Entry, s: Aux_Source, aux_dem: ^query.Source_Demand, has_cap: bool, max_recs: u64, alloc: runtime.Allocator) -> Aux_Load_Result {
	tf, framed := to_tape_framing(s.framing)
	if !framed {
		return {err = .Unsupported, read_err = tape.Bad_Option{"framing"}}
	}
	ro := s.opts
	ro.runner = nil
	use_scan, rec_dem, dem_owned, dem_err := prepare_framed_aux_demand(aux_dem, s.framing, s.index_by_key, entry, ro.dups, alloc)
	if dem_err != nil {
		return {err = .No_Memory, read_err = dem_err}
	}
	defer if dem_owned {
		tape.destroy_demand(&rec_dem)
	}

	if !has_cap && s.framing == .Lines {
		if jspec, is_json := entry.spec.(json.Spec); is_json {
			if pres, handled := load_aux_json_lines_parallel(b, s, jspec, use_scan, &rec_dem, alloc); handled {
				return pres
			}
		}
	}

	is_tabular := .Tabular_Header in entry.caps
	scan_records := use_scan || is_tabular
	whole_dem: tape.Demand
	whole_dem_owned := false
	if is_tabular && !use_scan {
		wd_err: runtime.Allocator_Error
		whole_dem, whole_dem_owned, wd_err = prepare_demand(nil, aux_dem != nil && aux_dem.facts, alloc)
		if wd_err != nil {
			return {err = .No_Memory, read_err = wd_err}
		}
	}
	defer if whole_dem_owned {
		tape.destroy_demand(&whole_dem)
	}
	frame_ro := ro
	if !scan_records {
		frame_ro.dups = .Last
	}
	recs, oerr := records_open(s.src, entry.spec, tf, frame_ro, nil, alloc)
	if oerr != nil {
		return {err = .No_Memory if is_alloc_err(oerr) else .Read_Error, read_err = oerr}
	}
	if recs == nil {
		return {err = .Unsupported}
	}
	defer tape.destroy_records(recs)
	if recs.err != nil {
		return {err = .No_Memory if is_alloc_err(recs.err) else .Read_Error, read_err = recs.err}
	}

	is_members := s.framing == .Members
	if has_cap && max_recs == 0 {
		b.kind = .Record_Members if is_members else .Record_Array
		return {}
	}
	use_slab := !is_members && s.opts.budget.memory == 0
	docs_dyn: [dynamic]tape.Document
	members_dyn: [dynamic]Aux_Member
	docs_dyn.allocator, members_dyn.allocator = alloc, alloc
	slab_blocks: []tape.Worker_Record_Block
	doc_alloc := alloc
	if use_slab {
		sb, sberr := make([]tape.Worker_Record_Block, 1, alloc)
		if sberr != nil {
			return {err = .No_Memory, read_err = sberr}
		}
		sb[0].backing = alloc
		sb[0].outgrown.allocator = alloc
		slab_blocks = sb
		doc_alloc = tape.record_block_allocator(&slab_blocks[0].block)
	}
	clean_partial := true
	defer if clean_partial {
		if use_slab {
			for &blk in slab_blocks { tape.record_block_free(&blk.block) }
			delete(slab_blocks, alloc)
		} else {
			for &d in docs_dyn { tape.destroy(&d) }
		}
		delete(docs_dyn)
		for &m in members_dyn { delete(m.key, alloc); tape.destroy(&m.doc) }
		delete(members_dyn)
	}

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	batch_docs: [RECORD_BATCH_SIZE]tape.Document
	answers: [RECORD_BATCH_SIZE]tape.Span_Answer
	scan_dem_ptr := &rec_dem if use_scan else &whole_dem
	for {
		want := RECORD_BATCH_SIZE
		if has_cap {
			if b.records >= max_recs {
				break
			}
			rem := max_recs - b.records
			if rem < u64(want) {
				want = int(rem)
			}
		}
		n := tape.records_scan(recs, scan_dem_ptr, out_recs[:want], batch_docs[:want], {}, alloc) if scan_records else tape.records_find(recs, nil, out_recs[:want], answers[:want], {}, alloc)
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				return {err = .No_Memory if is_alloc_err(r_info.err) else .Read_Error, read_err = r_info.err}
			}
			rec_doc: tape.Document
			if scan_records {
				cerr: runtime.Allocator_Error
				rec_doc, cerr = tape.clone_document(&batch_docs[i], doc_alloc)
				if cerr != nil {
					return {err = .No_Memory, read_err = cerr}
				}
				if !use_scan {
					// Whole-row tabular scan used a synthetic root demand; drop `partial` metadata.
					if !use_slab && rec_doc.partial != nil {
						free(rec_doc.partial, doc_alloc)
					}
					rec_doc.partial = nil
				}
			} else {
				berr: tape.Error
				rec_doc, berr = build(record_slice(s.src, r_info), entry.spec, ro, doc_alloc)
				if berr != nil {
					return {err = .No_Memory if is_alloc_err(berr) else .Read_Error, read_err = berr}
				}
			}
			if pres := push_aux_record(&docs_dyn, &members_dyn, is_members, entry.format, s.src, r_info, rec_doc, alloc); pres.err != .None {
				return pres
			}
			b.records += 1
			if has_cap && b.records >= max_recs {
				break
			}
		}
	}
	if recs.err != nil && !(has_cap && b.records >= max_recs) {
		return {err = .No_Memory if is_alloc_err(recs.err) else .Read_Error, read_err = recs.err}
	}

	b.partial = use_scan
	if is_members {
		b.kind, b.members = .Record_Members, members_dyn[:]
	} else {
		b.kind, b.docs = .Record_Array, docs_dyn[:]
		if use_slab {
			b.blocks = slab_blocks
			b.docs_in_blocks = true
		}
	}
	clean_partial = false
	return {}
}

@(private = "file")
prepare_framed_aux_demand :: proc(
	aux_dem: ^query.Source_Demand,
	framing: Framing,
	index_by_key: string,
	entry: Format_Entry,
	dups: tape.Duplicates,
	alloc: runtime.Allocator,
) -> (use_scan: bool, rec_dem: tape.Demand, dem_owned: bool, err: runtime.Allocator_Error) {
	if !entry.supports_scan || dups_needs_build(entry, dups) || aux_dem == nil || aux_dem.mode != .Partial {
		return false, {}, false, nil
	}
	steps_list := make([dynamic][]tape.Step, 0, len(aux_dem.paths) + 1, alloc) or_return
	defer delete(steps_list)
	grains := make([dynamic]tape.Grain, 0, len(aux_dem.paths) + 1, alloc) or_return
	defer delete(grains)

	is_members := framing == .Members
	key_step := [1]tape.Step{tape.Name(index_by_key)}

	for p in aux_dem.paths {
		if len(p.steps) == 0 {
			if p.grain == .Whole {
				return false, {}, false, nil
			}
			append(&steps_list, []tape.Step{}) or_return
			append(&grains, tape.Grain.Exists) or_return
			continue
		}
		head, rest := p.steps[0], p.steps[1:]
		unwrap: bool
		#partial switch _ in head {
		case tape.All:               unwrap = true
		case tape.Name:              unwrap = is_members
		case tape.Index, tape.Slice: unwrap = !is_members
		case tape.Descend:           return false, {}, false, nil
		}
		if !unwrap {
			append(&steps_list, []tape.Step{}) or_return
			append(&grains, tape.Grain.Exists) or_return
			continue
		}
		if len(rest) == 0 && p.grain == .Whole {
			return false, {}, false, nil
		}
		append(&steps_list, rest) or_return
		append(&grains, p.grain) or_return
	}
	if index_by_key != "" {
		append(&steps_list, key_step[:]) or_return
		append(&grains, tape.Grain.Whole) or_return
	}
	if len(steps_list) == 0 {
		append(&steps_list, []tape.Step{}) or_return
		append(&grains, tape.Grain.Exists) or_return
	}
	if len(steps_list) > query.MAX_DEMAND_PATHS {
		return false, {}, false, nil
	}
	d := tape.demand_of(steps_list[:], grains[:], nil, aux_dem.facts, alloc) or_return
	if len(d.nodes) > query.MAX_DEMAND_NODES {
		tape.destroy_demand(&d)
		return false, {}, false, nil
	}
	return true, d, true, nil
}
