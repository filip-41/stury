package bstury

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Demand-driven document block scanner for `.bstury`:
// - Dispatches flat tabular demands to `scan_tabular_stream` (column & row-range pruning).
// - Dispatches non-deep tree demands to `scan_tree_streams` (zero-alloc subtree skipping + `stop_early`).
// - Falls back cleanly to `decode_doc_block_parsed_cold` + `populate_full_partial` for complex demands
//   (`Descend`, overlapping prefix+child paths, `.All`/`.Group` dups, `facts = true` with facts,
//   or tabular cases where explicit key nodes would exceed full `Tabular_Ext` node count).
// - Enforces Goal 1: without `read.stop_early`, every unkept column, subtree, and side stream is
//   still validated identically to `validate`.

// Validates all optional side streams (`Facts`, `Markup_Ns`, `Tabular_Meta`, `Sheet`, `Origin`) with
// zero retained allocations so Goal 1 holds even when those streams are not demanded.
@(private)
validate_side_streams :: proc(
	slots: ^[STREAM_KIND_MAX + 1]Stream_Slot,
	present_mask: u16,
	is_tabular: bool,
	has_facts: bool,
	fact_count: u32,
	node_count: u32,
	lim: Load_Limits,
	allocator: runtime.Allocator,
) -> (err: Error) {
	if has_facts {
		if present_mask & (u16(1) << u8(Stream_Kind.Facts)) == 0 {
			return ierr(.Bad_Stream, "missing facts stream")
		}
		fs := slots[u8(Stream_Kind.Facts)]
		_, ferr := decode_facts_stream(fs.raw, fact_count, node_count, nil, 0, true, fs.file_off, lim, allocator, validate_only = true)
		if ferr.kind != .None { return ferr }
	} else if fact_count != 0 {
		return ierr(.Bad_Stream, "fact_count without facts stream")
	}
	if present_mask & (u16(1) << u8(Stream_Kind.Markup_Ns)) != 0 {
		if is_tabular { return ierr(.Bad_Stream, "markup ns with tabular") }
		m, merr := decode_markup_ns_stream(slots[u8(Stream_Kind.Markup_Ns)].raw, node_count, lim, allocator)
		if merr.kind != .None { return merr }
		if len(m.scopes) > 0 { delete(m.scopes, allocator) }
	}
	if present_mask & (u16(1) << u8(Stream_Kind.Tabular_Meta)) != 0 {
		if is_tabular || present_mask & (u16(1) << u8(Stream_Kind.Markup_Ns)) != 0 {
			return ierr(.Bad_Stream, "tabular meta conflict")
		}
		_, tmerr := decode_tabular_meta_stream(slots[u8(Stream_Kind.Tabular_Meta)].raw)
		if tmerr.kind != .None { return tmerr }
	}
	if present_mask & (u16(1) << u8(Stream_Kind.Sheet)) != 0 {
		_, _, smerr := decode_sheet_stream(slots[u8(Stream_Kind.Sheet)].raw, lim, allocator, validate_only = true, borrow = true)
		if smerr.kind != .None { return smerr }
	}
	if present_mask & (u16(1) << u8(Stream_Kind.Origin)) != 0 {
		_, oerr := decode_origin_stream(slots[u8(Stream_Kind.Origin)].raw)
		if oerr.kind != .None { return oerr }
	}
	return {}
}

// Decodes a document block guided by `demand`, falling back to `decode_doc_block_parsed` + `populate_full_partial`
// whenever the demand shape is not handled by a specialized pruning scanner (reusing header parse and any zstd buffers).
@(private)
scan_doc_block :: proc(
	file_data: []u8,
	base_off: u64,
	blk_len: u64,
	zdec: ^zstd.Decoder,
	demand: ^tape.Demand,
	read: tape.Read_Options,
	opts: Load_Options,
	lim: Load_Limits,
	allocator: runtime.Allocator,
	opts_dups := tape.Duplicates.Default,
	body_shift: u64 = 0,
) -> (loaded: Loaded_Document, used_nodes, used_facts: u32, used_arena, used_decomp: u64, err: Error) #no_bounds_check {
	if demand == nil {
		return {}, 0, 0, 0, 0, ierr(.Bad_Option, "demand")
	}
	if demand.deep_back {
		return {}, 0, 0, 0, 0, ierr(.Bad_Option, "path")
	}
	eff_opts := opts
	if body_shift != 0 {
		eff_opts.borrow = false
	}
	p: Parsed_Doc_Block = ---
	herr := parse_doc_block_header(&p, file_data, base_off, blk_len, eff_opts, lim, false, body_shift)
	if herr.kind != .None {
		return {}, 0, 0, 0, 0, herr
	}
	defer if p.zstd_mask != 0 {
		free_zstd_slots(&p.slots, &p.zmeta, p.zstd_mask, allocator)
	}

	doc_fmt := format_for(p.doc_dups, p.doc_flags & DOC_FLAG_FOLD_CSS != 0, p.doc_flags & DOC_FLAG_EXT_TAGS != 0, p.doc_flags & DOC_FLAG_PLAIN_EXPRS != 0)
	eff_dups := tape.read_dups(doc_fmt, opts_dups)

	can_try_tab := p.is_tabular && tape.is_flat_table_demand(demand, eff_dups, 0, false, allow_facts = !p.has_facts, whole_only = false)
	can_try_tree := !p.is_tabular && can_scan_tree_fast(demand, eff_dups, p.has_facts, p.present_mask & (u16(1) << u8(Stream_Kind.Markup_Ns)) != 0)

	if !can_try_tab && !can_try_tree {
		return scan_fallback_full(file_data, &p, zdec, demand, eff_opts, lim, allocator, opts_dups)
	}

	need_zstd_mask := p.zstd_mask & (u16(1) << u8(Stream_Kind.Tabular)) if p.is_tabular else p.zstd_mask & (
		(u16(1) << u8(Stream_Kind.Dict)) |
		(u16(1) << u8(Stream_Kind.Strings)) |
		(u16(1) << u8(Stream_Kind.Bytes)) |
		(u16(1) << u8(Stream_Kind.Nums)) |
		(u16(1) << u8(Stream_Kind.Tree))
	)
	if need_zstd_mask != 0 {
		if derr := decompress_stream_slots(&p.slots, &p.zmeta, need_zstd_mask, zdec, allocator); derr.kind != .None {
			return {}, 0, 0, 0, 0, derr
		}
	}

	doc: tape.Document
	handled, stopped: bool
	used_n: u32
	used_a: u64
	terr: Error
	if can_try_tab {
		ts := &p.slots[u8(Stream_Kind.Tabular)]
		borrow_tab := eff_opts.borrow && !ts.owned
		adopt_tab := !borrow_tab && ts.owned && p.zmeta[u8(Stream_Kind.Tabular)].owned_cap == len(ts.raw)
		doc, handled, stopped, used_n, used_a, terr = scan_tabular_stream(
			file_data, ts, &p.zmeta[u8(Stream_Kind.Tabular)],
			p.node_count, p.count_overflow, p.doc_flags, p.doc_dups, opts_dups,
			demand, read, borrow_tab, adopt_tab, lim, allocator,
		)
	} else {
		if p.present_mask & (u16(1) << u8(Stream_Kind.Tree)) == 0 {
			return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "missing tree stream")
		}
		TREE_ARENA_MASK :: (u16(1) << u8(Stream_Kind.Dict)) |
			(u16(1) << u8(Stream_Kind.Strings)) |
			(u16(1) << u8(Stream_Kind.Bytes)) |
			(u16(1) << u8(Stream_Kind.Nums))
		borrow_tree := eff_opts.borrow && (p.zstd_mask & TREE_ARENA_MASK == 0)
		tree_st := Tree_Streams {
			dict_raw    = slot_raw(&p.slots, p.present_mask, .Dict),
			strings_raw = slot_raw(&p.slots, p.present_mask, .Strings),
			bytes_raw   = slot_raw(&p.slots, p.present_mask, .Bytes),
			nums_raw    = slot_raw(&p.slots, p.present_mask, .Nums),
			tree_raw    = p.slots[u8(Stream_Kind.Tree)].raw,
			dict_off    = slot_off(&p.slots, p.present_mask, .Dict),
			strings_off = slot_off(&p.slots, p.present_mask, .Strings),
			bytes_off   = slot_off(&p.slots, p.present_mask, .Bytes),
			nums_off    = slot_off(&p.slots, p.present_mask, .Nums),
		}
		doc, handled, stopped, used_n, used_a, terr = scan_tree_streams(
			file_data, tree_st,
			p.node_count, p.count_overflow, p.doc_flags, eff_dups,
			demand, read, borrow_tree, lim, allocator,
		)
	}
	if terr.kind != .None {
		return {}, 0, 0, 0, 0, terr
	}
	if handled {
		if !stopped {
			rem_zstd := p.zstd_mask & ~need_zstd_mask
			if rem_zstd != 0 {
				if derr := decompress_stream_slots(&p.slots, &p.zmeta, rem_zstd, zdec, allocator); derr.kind != .None {
					tape.destroy_document(&doc)
					return {}, 0, 0, 0, 0, derr
				}
			}
			if serr := validate_side_streams(&p.slots, p.present_mask, p.is_tabular, p.has_facts, p.fact_count, p.node_count, lim, allocator); serr.kind != .None {
				tape.destroy_document(&doc)
				return {}, 0, 0, 0, 0, serr
			}
		}
		return Loaded_Document {
			document  = doc,
			meta      = Doc_Meta{origin_format_id = p.origin_fid, is_tabular = p.is_tabular, has_archive = false},
			allocator = allocator,
		}, used_n, 0, used_a, p.total_decomp, {}
	}

	// Fallback reuses the already-parsed header and already-decompressed zstd buffers (no second CRC or zstd pass).
	return scan_fallback_full(file_data, &p, zdec, demand, eff_opts, lim, allocator, opts_dups)
}

@(private = "file")
scan_fallback_full :: proc(
	file_data: []u8,
	p: ^Parsed_Doc_Block,
	zdec: ^zstd.Decoder,
	demand: ^tape.Demand,
	opts: Load_Options,
	lim: Load_Limits,
	allocator: runtime.Allocator,
	opts_dups := tape.Duplicates.Default,
) -> (loaded: Loaded_Document, used_nodes, used_facts: u32, used_arena, used_decomp: u64, err: Error) {
	ld, un, uf, ua, ud, lerr := decode_doc_block_parsed_cold(file_data, p, zdec, opts, lim, allocator)
	if lerr.kind != .None {
		return {}, 0, 0, 0, 0, lerr
	}
	if perr := populate_full_partial(&ld.document, demand, allocator, opts_dups); perr.kind != .None {
		destroy_loaded(&ld)
		return {}, 0, 0, 0, 0, perr
	}
	return ld, un, uf, ua, ud, {}
}

// --- Full-document `Demand` evaluator (`populate_full_partial`) -----------------------------------------
// Produces the exact same `tape.Partial` (`answers` + `starts`) as `ops/build.query` on a non-partial
// document without importing Layer 2 (`lib/ops/build`).

@(private = "file")
Full_Answer :: struct {
	node:    tape.Node_Index,
	path:    u32,
	place:   tape.Node_Index,
	outcome: tape.Presence,
	before:  bool,
}

@(private = "file")
Full_Pair :: struct {
	child: tape.Node_Index,
	to:    u32,
}

@(private = "file")
Full_Frame :: struct {
	walk:       tape.Children,
	count:      int,
	at:         tape.Node_Index,
	live:       u32,
	n_live:     u32,
	pairs:      u32,
	n_pairs:    u32,
	pair_at:    u32,
	next:       u32,
	walks:      bool,
	deep_names: bool,
	object:     bool,
}

@(private = "file")
Full_Query :: struct {
	r:        tape.Reader,
	demand:   ^tape.Demand,
	dups:     tape.Duplicates,
	answers:  [dynamic]Full_Answer,
	frames:   [dynamic]Full_Frame,
	live:     [dynamic]u32,
	picks:    [dynamic]u32,
	pairs:    [dynamic]Full_Pair,
	made:     [dynamic]u32,
	last_pos: u64,
	pending:  int,
	unsorted: bool,
	alloc:    runtime.Allocator,
}

@(private = "file")
full_query_answer :: proc(q: ^Full_Query, node: tape.Node_Index, path: u32, outcome: tape.Presence, pos: u64) -> Error {
	if len(q.made) > 0 {
		if limit := q.demand.paths[path].limit; limit > 0 {
			if q.made[path] >= limit {
				return {}
			}
			q.made[path] += 1
			if q.made[path] == limit && q.pending > 0 {
				q.pending -= 1
			}
		}
	}
	if q.demand.deep {
		if pos < q.last_pos {
			q.unsorted = true
		}
		q.last_pos = pos
	}
	if _, err := append(&q.answers, Full_Answer{
		node    = node,
		path    = path,
		place   = tape.Node_Index((pos + 1) / 2),
		outcome = outcome,
		before  = (pos & 1) != 0,
	}); err != nil {
		return ierr(.Out_Of_Memory, "scan answer")
	}
	return {}
}

@(private = "file")
full_query_ends :: proc(q: ^Full_Query, at: tape.Node_Index, n: u32) -> Error {
	dm := q.demand
	dn := &dm.nodes[n]
	for p in dm.ends[dn.ends:][:dn.n_ends] {
		if err := full_query_answer(q, at, p, .Found, 2 * u64(at)); err.kind != .None {
			return err
		}
	}
	return {}
}

@(private = "file")
full_query_fail :: proc(q: ^Full_Query, to: u32, outcome: tape.Presence, depth: u64, at, owner: tape.Node_Index, pos: u64) -> Error {
	dm := q.demand
	if (outcome == .Missing || outcome == .Wrong_Kind) && .Deep in dm.nodes[to].flags {
		return {}
	}
	last := dm.nodes[to].last
	fallback := owner if owner != tape.NO_NODE else at
	for m in to ..= last {
		node := dm.nodes[m]
		for p in dm.ends[node.ends:][:node.n_ends] {
			miss := outcome == .Missing && depth >= u64(dm.paths[p].alls_end)
			who := fallback if miss else at
			res := outcome if outcome != .Missing || miss else .Wrong_Kind
			if err := full_query_answer(q, who, p, res, pos); err.kind != .None {
				return err
			}
		}
	}
	return {}
}

@(private = "file")
full_query_missed :: proc(q: ^Full_Query, at: tape.Node_Index, to: u32, p: tape.Presence, depth: u64) -> Error {
	if p == .Missing {
		return full_query_fail(q, to, .Missing, depth, at, at, 2 * u64(at + tape.Node_Index(q.r.doc.nodes[at].n)) - 1)
	}
	return full_query_fail(q, to, p, 0, at, at, 2 * u64(at))
}

@(private = "file")
full_query_pick :: proc(q: ^Full_Query, n: u32) -> Error {
	for p in q.picks {
		if p == n { return {} }
	}
	if _, err := append(&q.picks, n); err != nil {
		return ierr(.Out_Of_Memory, "scan pick")
	}
	return {}
}

@(private = "file")
full_query_open :: proc(q: ^Full_Query, at: tape.Node_Index) -> Error {
	depth := u64(len(q.frames)) + 1
	dm := q.demand
	r := q.r
	doc := r.doc
	node := doc.nodes[at]
	live := u32(len(q.live))
	first_pair := u32(len(q.pairs))
	walks := false
	deep_names := false
	if dm.deep && node.kind == .Object && node.spelling & tape.CONTAINER_PARTIAL == 0 && doc.ext == nil && .Namespace not_in doc.present {
		for n in q.picks {
			if .Alls in dm.nodes[n].flags {
				walks, deep_names = true, true
				break
			}
		}
	}
	for n in q.picks {
		dn := &dm.nodes[n]
		if .Deep in dn.flags && (deep_names || node.kind == .Array && dn.indexes == 0) {
			if .Alls in dn.flags || node.kind == .Array && .Sliced in dn.flags {
				walks = true
				if _, err := append(&q.live, n); err != nil { return ierr(.Out_Of_Memory, "scan live") }
			} else if deep_names && dn.names > 0 {
				if _, err := append(&q.live, n); err != nil { return ierr(.Out_Of_Memory, "scan live") }
			}
			continue
		}
		walked := false
		for &e in dm.edges[dn.edges:][:dn.n_edges] {
			if !tape.step_enters(e.step, node.kind) {
				continue
			}
			#partial switch s in e.step {
			case tape.Name:
				if .Deep not_in dn.flags && q.dups != .Group {
					child, p := tape.member(r, at, string(s), q.dups)
					if p != .Found {
						if err := full_query_missed(q, at, e.to, p, depth); err.kind != .None { return err }
					} else {
						if _, err := append(&q.pairs, Full_Pair{child, e.to}); err != nil { return ierr(.Out_Of_Memory, "scan pair") }
					}
					continue
				}
				c, p := tape.named(r, at, string(s))
				for p == .Found {
					_, member, mp := tape.next_child(r, &c, .Group)
					if mp != .Found {
						if mp == .Not_Loaded {
							if err := full_query_missed(q, at, e.to, .Not_Loaded, depth); err.kind != .None { return err }
						}
						break
					}
					if _, err := append(&q.pairs, Full_Pair{member, e.to}); err != nil { return ierr(.Out_Of_Memory, "scan pair") }
				}
				if p != .Found {
					if err := full_query_missed(q, at, e.to, p, depth); err.kind != .None { return err }
				}
			case tape.Index:
				child, p := tape.element(r, at, int(s))
				if p != .Found {
					if err := full_query_missed(q, at, e.to, p, depth); err.kind != .None { return err }
				} else {
					if _, err := append(&q.pairs, Full_Pair{child, e.to}); err != nil { return ierr(.Out_Of_Memory, "scan pair") }
				}
			case tape.All, tape.Slice:
				walks, walked = true, true
			}
		}
		if walked {
			if _, err := append(&q.live, n); err != nil { return ierr(.Out_Of_Memory, "scan live") }
		}
	}
	f := Full_Frame {
		at         = at,
		live       = live,
		n_live     = u32(len(q.live)) - live,
		pairs      = first_pair,
		n_pairs    = u32(len(q.pairs)) - first_pair,
		count      = -1,
		walks      = walks,
		deep_names = deep_names,
		object     = node.kind == .Object,
	}
	if node.kind == .Array {
		f.count = tape.child_count(doc, at, node)
	}
	if f.walks {
		c, p, cerr := tape.children(r, at, q.alloc, .Group)
		if cerr != nil {
			return ierr(.Out_Of_Memory, "scan children")
		}
		if p != .Found {
			f.walks = false
			for n in q.live[f.live:] {
				dn := &dm.nodes[n]
				for &e in dm.edges[dn.edges:][:dn.n_edges] {
					if !tape.step_enters(e.step, node.kind) { continue }
					#partial switch _ in e.step {
					case tape.All, tape.Slice:
						if err := full_query_fail(q, e.to, .Not_Loaded, 0, at, at, 2 * u64(at)); err.kind != .None { return err }
					}
				}
			}
		} else {
			f.walk = c
		}
	}
	pairs := q.pairs[f.pairs:]
	for i in 1 ..< len(pairs) {
		if pairs[i].child < pairs[i - 1].child {
			base_sort.stable_by(pairs, proc(a, b: Full_Pair) -> bool { return a.child < b.child })
			break
		}
	}
	if _, err := append(&q.frames, f); err != nil {
		if f.walks { tape.destroy_children(&f.walk) }
		return ierr(.Out_Of_Memory, "scan frame")
	}
	return {}
}

@(private = "file")
full_query_visit :: proc(q: ^Full_Query, at, owner: tape.Node_Index) -> Error {
	dm := q.demand
	node := q.r.doc.nodes[at]
	enters := false
	depth := u64(len(q.frames))
	for i := 0; i < len(q.picks); i += 1 {
		n := q.picks[i]
		dn := &dm.nodes[n]
		if dm.deep {
			if to := dn.descend; to != 0 {
				if err := full_query_pick(q, to); err.kind != .None { return err }
			}
		}
		if err := full_query_ends(q, at, n); err.kind != .None { return err }
		if .Deep in dn.flags {
			enters ||= (dn.names > 0 || .Alls in dn.flags) if node.kind == .Object else (dn.indexes > 0 || .Alls in dn.flags || .Sliced in dn.flags) if node.kind == .Array else false
			continue
		}
		for &e in dm.edges[dn.edges:][:dn.n_edges] {
			if _, descends := e.step.(tape.Descend); descends {
				continue
			}
			if tape.step_enters(e.step, node.kind) {
				enters = true
			} else {
				if err := full_query_fail(q, e.to, tape.step_refused(node.kind), depth, at, owner, 2 * u64(at)); err.kind != .None { return err }
			}
		}
	}
	if enters && q.pending != 0 {
		return full_query_open(q, at)
	}
	return {}
}

@(private = "file")
full_query_close :: proc(q: ^Full_Query) {
	n := len(q.frames) - 1
	f := &q.frames[n]
	if f.walks {
		tape.destroy_children(&f.walk)
	}
	resize(&q.live, int(f.live))
	resize(&q.pairs, int(f.pairs))
	resize(&q.frames, n)
}

@(private = "file")
populate_full_partial :: proc(doc: ^tape.Document, demand: ^tape.Demand, allocator: runtime.Allocator, opts_dups := tape.Duplicates.Default) -> Error {
	if doc == nil || demand == nil {
		return ierr(.Bad_Option, "demand")
	}
	dups := tape.read_dups(doc.format, opts_dups)
	if len(demand.paths) == 0 {
		p, perr := tape.partial_block(0, 0, 0, 0, 0, dups, allocator)
		if perr != nil { return ierr(.Out_Of_Memory, "scan partial") }
		p.facts = demand.facts
		doc.partial = p
		return {}
	}
	q := Full_Query {
		r       = tape.Reader{doc = doc},
		demand  = demand,
		dups    = dups,
		pending = -1,
		alloc   = allocator,
	}
	q.answers.allocator = allocator
	q.frames.allocator = allocator
	q.live.allocator = allocator
	q.picks.allocator = allocator
	q.pairs.allocator = allocator
	q.made.allocator = allocator
	defer {
		for &f in q.frames {
			if f.walks { tape.destroy_children(&f.walk) }
		}
		delete(q.answers)
		delete(q.frames)
		delete(q.live)
		delete(q.picks)
		delete(q.pairs)
		delete(q.made)
	}

	if demand.limited {
		if rerr := resize(&q.made, len(demand.paths)); rerr != nil {
			return ierr(.Out_Of_Memory, "scan limits")
		}
		all_lim := true
		for p in demand.paths {
			if p.limit == 0 { all_lim = false; break }
		}
		q.pending = len(demand.paths) if all_lim else -1
	}

	at, rp := tape.root(q.r)
	if rp != .Found {
		for x in 0 ..< len(demand.paths) {
			if err := full_query_answer(&q, tape.NO_NODE, u32(x), rp, 0); err.kind != .None {
				return err
			}
		}
	} else {
		if err := full_query_pick(&q, 0); err.kind != .None { return err }
		if err := full_query_visit(&q, at, tape.NO_NODE); err.kind != .None { return err }
		for len(q.frames) > 0 && q.pending != 0 {
			f := &q.frames[len(q.frames) - 1]
			fat := f.at
			if !f.walks {
				if f.next == f.n_pairs {
					full_query_close(&q)
					continue
				}
				pairs := q.pairs[f.pairs:][:f.n_pairs]
				child := pairs[f.next].child
				clear(&q.picks)
				for f.next < f.n_pairs && pairs[f.next].child == child {
					if err := full_query_pick(&q, pairs[f.next].to); err.kind != .None { return err }
					f.next += 1
				}
				if err := full_query_visit(&q, child, fat); err.kind != .None { return err }
				continue
			}
			key, child, mp := tape.next_child(q.r, &f.walk, .Group)
			if mp == .Missing {
				if f.pair_at == f.n_pairs {
					full_query_close(&q)
				} else {
					tape.destroy_children(&f.walk)
					f.walks, f.next = false, f.pair_at
				}
				continue
			}
			idx := u64(f.next)
			f.next += 1
			object := f.object
			clear(&q.picks)
			pairs := q.pairs[f.pairs:][:f.n_pairs]
			for mp == .Found && f.pair_at < f.n_pairs && pairs[f.pair_at].child == child {
				if err := full_query_pick(&q, pairs[f.pair_at].to); err.kind != .None { return err }
				f.pair_at += 1
			}
			for n in q.live[f.live:][:f.n_live] {
				dn := &demand.nodes[n]
				match_names := f.deep_names && .Deep in dn.flags && dn.names > 0 && mp == .Found
				if !match_names && .Alls not_in dn.flags && (object || .Sliced not_in dn.flags) {
					continue
				}
				for &e in demand.edges[dn.edges:][:dn.n_edges] {
					#partial switch s in e.step {
					case tape.Name:
						if !match_names { continue }
						kt := doc.nodes[key]
						if !tape.key_names(doc.format, doc.src, kt, string(s)) {
							continue
						}
					case tape.All:
						if !tape.all_takes(s.limit, idx, object, q.dups) {
							continue
						}
					case tape.Slice:
						if object || f.count == 0 || !tape.slice_takes(s, idx, u64(f.count)) {
							continue
						}
					case:
						continue
					}
					if mp != .Found {
						if err := full_query_fail(&q, e.to, .Not_Loaded, 0, fat, fat, 2 * u64(f.walk.next) - 1); err.kind != .None { return err }
					} else {
						if err := full_query_pick(&q, e.to); err.kind != .None { return err }
					}
				}
			}
			if mp == .Found && len(q.picks) > 0 {
				if err := full_query_visit(&q, child, fat); err.kind != .None { return err }
			}
		}
	}

	if q.unsorted {
		base_sort.stable_by(q.answers[:], proc(a, b: Full_Answer) -> bool {
			return a.place < b.place || (a.place == b.place && a.before && !b.before)
		})
	}
	n_paths := len(demand.paths)
	counts, cerr := make([]u32, n_paths, allocator)
	if cerr != nil {
		return ierr(.Out_Of_Memory, "scan counts")
	}
	defer delete(counts, allocator)
	for a in q.answers {
		counts[a.path] += 1
	}
	p, perr := tape.partial_block(n_paths, len(q.answers), 0, 0, 0, dups, allocator)
	if perr != nil {
		return ierr(.Out_Of_Memory, "scan partial")
	}
	for i in 0 ..< n_paths {
		p.starts[i + 1] = p.starts[i] + counts[i]
	}
	copy(counts, p.starts[:n_paths])
	for a in q.answers {
		p.answers[counts[a.path]] = {node = a.node, outcome = a.outcome}
		counts[a.path] += 1
	}
	p.facts = demand.facts
	doc.partial = p
	return {}
}
