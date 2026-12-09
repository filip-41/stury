// Partial-document and scan reader agreement laws: a scan's partial document answers every path and surrounding read
// as the full build does (or `.Not_Loaded` where unread).
package testkit

import "base:runtime"
import "core:log"
import "core:slice"
import "core:testing"
import "stury:lib/core/tape"

// The answers of the partial reads in the agreement test.
Agreement :: struct {
	texts, refused, scans, on_path, reads: int,
	// The queries over builds, and the paths a query over a scan's partial document read as the build, or not loaded.
	queries, query_reads, query_unread:    int,
	outcomes:                              [tape.Presence]int,
	shapes:                                map[u64]struct{}, // the kinds of steps of each path a scan read, `shape_of`
}

// The least a run of the agreement test must have read. A change that stops it reading fails the test.
Agreement_Floor :: struct {
	texts, refused, scans, on_path, shapes: int,
}

expect_agreement :: proc(t: ^testing.T, a: ^Agreement, floor: Agreement_Floor) {
	log.infof("agreement: %d texts, %d refused, %d scans, %d path steps, %d other reads, %d path shapes, partial outcomes %v", a.texts, a.refused, a.scans, a.on_path, a.reads, len(a.shapes), a.outcomes)
	testing.expectf(t, a.texts >= floor.texts && a.refused >= floor.refused && a.scans >= floor.scans && a.on_path >= floor.on_path && len(a.shapes) >= floor.shapes, "%d texts, %d refused, %d scans, %d path steps, %d path shapes", a.texts, a.refused, a.scans, a.on_path, len(a.shapes))
	testing.expect(t, a.outcomes[.Not_Loaded] > 0 && a.outcomes[.Missing] > 0 && a.outcomes[.Wrong_Kind] > 0 && a.outcomes[.Found] > 0)
	log.infof("queries: %d of builds, over partial documents %d paths read as the build and %d not loaded", a.queries, a.query_reads, a.query_unread)
	testing.expectf(t, a.queries >= floor.scans / 6 && a.query_reads > 0 && a.query_unread > 0, "%d queries, %d paths read, %d not loaded", a.queries, a.query_reads, a.query_unread)
}

// The query of every path over a partial document costs a read of every path for each set of paths, so a run reads it
// over the scans of a path and its pair in each `WIDE_EVERY` of them and of the whole set of paths, and over every set at `ROUNDS` of `WIDE_EVERY`.
@(private = "file")
WIDE_EVERY :: 4

// The readers law over `src`: each path of scans by paths of its own keys and indexes reads over the partial document
// as over the build, and every other read the partial document answers is the build's, or `.Not_Loaded` where the build
// has a value or lacks it. A text the build refuses is refused alike by every read. `a` counts what was read.
readers_agree :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, name: string, a: ^Agreement) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	doc, err := reads.build(f, src, opts, context.allocator)
	defer tape.destroy(&doc)
	if err != nil {
		a.refused += 1
		reads_refuse(t, reads, f, src, opts, err, name)
		return
	}
	a.texts += 1
	full_index := tape.Doc_Index{allocator = context.allocator}
	defer tape.destroy(&full_index)
	obj_keys := object_keys_of(&doc, &full_index)
	paths := paths_of(&doc)
	cache := ref_cache_init(&doc, paths)
	defer ref_cache_destroy(&cache)
	scanned := make([dynamic][]tape.Step, context.temp_allocator)
	scanned_idx := make([dynamic]int, context.temp_allocator)
	for path, pi in paths {
		if deep_back(path) {
			deep_back_agree(t, reads, f, src, opts, &doc, path, pi, &cache, name)
		} else {
			append(&scanned, path)
			append(&scanned_idx, pi)
		}
	}
	Set :: struct {
		paths: [][]tape.Step,
		idxs:  []int,
	}
	sets := make([dynamic]Set, context.temp_allocator)
	for i in 0 ..< len(scanned) {
		append(&sets, Set{scanned[i:][:1], scanned_idx[i:][:1]})
		if i + 1 < len(scanned) {
			append(&sets, Set{scanned[i:][:2], scanned_idx[i:][:2]})
		}
	}
	append(&sets, Set{scanned[:], scanned_idx[:]})
	Grained :: struct {
		paths:  [][]tape.Step,
		idxs:   []int,
		grains: []tape.Grain,
		limits: []int,
		facts:  bool,
		wide:   bool, // the query of every path is read over each of its scans, `wide_query_agrees`
	}
	runs := make([dynamic]Grained, context.temp_allocator)
	for set, i in sets {
		append(&runs, Grained{set.paths, set.idxs, nil, nil, false, ROUNDS >= WIDE_EVERY || i % (2 * WIDE_EVERY) < 2 || i + 1 == len(sets)})
		if len(set.paths) == 1 || i + 1 == len(sets) {
			for grain in ([]tape.Grain{.Keys, .Exists}) {
				grains := make([]tape.Grain, len(set.paths), context.temp_allocator)
				for &g, j in grains {
					g = grain if j % 3 != 2 else .Whole
				}
				append(&runs, Grained{set.paths, set.idxs, grains, nil, false, false})
			}
			// Each path's first answer, or its first two, and every third path's every answer.
			for limit in 1 ..= 2 {
				limits := make([]int, len(set.paths), context.temp_allocator)
				for &l, j in limits {
					l = limit if j % 3 != 2 else 0
				}
				append(&runs, Grained{set.paths, set.idxs, nil, limits, false, false})
			}
		}
	}
	if f.facts != {} {
		last := sets[len(sets) - 1]
		append(&runs, Grained{last.paths, last.idxs, nil, nil, true, true})
	}
	all, aerr := tape.demand_of(paths)
	if aerr != nil {
		testing.expect(t, false)
	}
	defer tape.destroy(&all)
	policies := [3]tape.Duplicates{.Last, .First, .Group}
	for run in runs {
		set := run.paths
		d, derr := tape.demand_of(set, run.grains, run.limits, run.facts)
		if derr != nil {
			testing.expect(t, false)
		}
		defer tape.destroy(&d)
		for dups, di in policies {
			for stop in ([]bool{false, true}) {
				runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
				scan_opts := opts
				scan_opts.dups = dups
				r, serr := reads.scan(f, src, &d, {stop_early = stop}, scan_opts, context.allocator)
				defer tape.destroy(&r)
				if serr != nil {
					testing.expectf(t, false, "%s %v: scan %v", name, f.name, serr)
					continue
				}
				a.scans += 1
				// The whole document's readers go through its index on a scan that ran to the end, and the partial one's
				// on a stopped scan, so each path is checked against the other.
				w := Agree_Walk{t, {&doc, nil}, {&r, nil}, dups, name, set, stop, a, &obj_keys}
				partial_index := tape.Doc_Index{allocator = context.temp_allocator}
				defer tape.destroy(&partial_index)
				if stop {
					w.r.index = &partial_index
				} else {
					w.doc.index = &full_index
				}
				for path, i in set {
					a.shapes[shape_of(path)] = {}
					limit := run.limits[i] if i < len(run.limits) else 0
					// A path past its limit keeps no more, so only its answers are checked.
					if run.limits == nil {
						agree_on_path(&w, tape.ROOT, tape.ROOT, path, run.grains[i] if i < len(run.grains) else .Whole)
					}

					// A stopped scan's answers are the reference's once its paths are settled, which a stop leaves them.
					if !answers_match(&doc, &r, i, ref_for(&cache, di, run.idxs[i]), limit) {
						testing.expectf(t, false, "%s %v: answers of %v under %v limit %d stop %v: %s", name, f.name, path, dups, limit, stop, render_answers(&r))
					}
				}
				if run.facts {
					agree_facts(t, &doc, &r, name)
				}
				plain := run.grains == nil && run.limits == nil
				// `build.query` does not inspect `demand.grains` or `demand.facts`, so runs that differ only in those
				// fields repeat the plain run's query over `doc`.
				if !stop && run.grains == nil && !run.facts {
					build_query_agrees(t, reads, f, src, scan_opts, &doc, &d, set, run.idxs, &cache, di, run.limits, plain && len(set) == 1, name, a)
				}
				scan_query_agrees(t, f, &doc, &r, &d, set, run.idxs, &cache, di, run.limits, dups, stop, name)
				// The query of every path over the scan is checked on the scans that keep each path whole.
				if run.wide && plain && len(paths) > 0 {
					wide_query_agrees(t, f, &doc, &r, &all, paths, &cache, di, dups, stop, name, a)
				}

				if root, p := tape.root(w.r); p == .Found {
					agree_past(&w, tape.ROOT, root, 0)
				}
			}
		}
	}
}

// Distinct decoded key names of every `.Object` node in `doc`, indexed by `Node_Index`: `starts[f]..starts[f+1]`
// slices `names`. Computed once per document in `temp_allocator` so `agree_past` neither re-decodes keys nor recurses
// redundantly on repeated keys.
@(private = "file")
Object_Keys :: struct {
	names:  []string,
	starts: []int,
}

@(private = "file")
object_keys_of :: proc(doc: ^tape.Document, index: ^tape.Doc_Index) -> Object_Keys {
	starts := make([]int, len(doc.nodes) + 1, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	r := tape.Reader{doc, index}
	for node, i in doc.nodes {
		starts[i] = len(names)
		if node.kind != .Object {
			continue
		}
		from := len(names)
		c, p, _ := tape.children(r, tape.Node_Index(i), context.temp_allocator)
		if p != .Found {
			continue
		}
		for {
			k, _, q := tape.next_child(r, &c, .Group)
			if q != .Found {
				break
			}
			key, _ := member_key(doc, c, k)
			text := token_text(doc, key)
			if !slice.contains(names[from:], text) {
				append(&names, text)
			}
		}
	}
	starts[len(doc.nodes)] = len(names)
	return {names[:], starts}
}

@(private = "file")
Agree_Walk :: struct {
	t:        ^testing.T,
	doc:      tape.Reader,
	r:        tape.Reader,
	dups:     tape.Duplicates,
	name:     string,
	paths:    [][]tape.Step,
	stop:     bool,
	a:        ^Agreement,
	obj_keys: ^Object_Keys,
}

// The paths of a scan: the whole text, indexes from either end, every element, the first ones, slices, up to twelve
// of its keys in steps around them, with names it lacks, and the paths down to its first and its last leaf.
@(private = "file")
paths_of :: proc(doc: ^tape.Document) -> [][]tape.Step {
	N :: proc(s: string) -> tape.Step {return tape.Name(s)}
	I :: proc(i: int) -> tape.Step {return tape.Index(i)}
	A :: tape.All{}
	out := make([dynamic][]tape.Step, context.temp_allocator)
	add :: proc(out: ^[dynamic][]tape.Step, steps: ..tape.Step) {
		for prev in out^ {
			if slice.equal(prev, steps) {
				return
			}
		}
		path := make([]tape.Step, len(steps), context.temp_allocator)
		copy(path, steps)
		append(out, path)
	}
	add(&out)
	add(&out, I(0))
	add(&out, I(2))
	add(&out, I(1))
	add(&out, I(-1))
	add(&out, I(-2))
	add(&out, A)
	add(&out, A, A)
	add(&out, I(0), I(0))
	add(&out, I(-1), I(-1))
	add(&out, A, I(0))
	add(&out, N(""))
	add(&out, tape.All{1})
	add(&out, tape.All{2}, A)
	add(&out, A, tape.All{1})
	add(&out, tape.Slice{1, nil, 0})
	add(&out, tape.Slice{-2, nil, 0})
	add(&out, tape.Slice{0, -1, 0})
	add(&out, tape.Slice{1, 3, 1})
	add(&out, tape.Slice{-3, -1, 0}, A)
	D :: tape.Descend{}
	add(&out, D)
	add(&out, D, I(0))
	add(&out, D, A)
	add(&out, D, I(-1))
	add(&out, I(0), D)
	add(&out, D, D)
	add(&out, D, tape.Slice{-2, nil, 0})
	keys := make([dynamic]string, context.temp_allocator)
	for node, i in doc.nodes {
		if node.role != .Key || node.kind > .Plain || len(keys) == 12 {
			continue
		}
		key := scalar_text(doc, tape.Node_Index(i))
		seen := false
		for k in keys {
			seen ||= k == key
		}
		if !seen {
			append(&keys, key)
		}
	}
	for k, n in keys {
		k2 := keys[(n + 1) % len(keys)]
		add(&out, N(k))
		add(&out, A, N(k))
		add(&out, I(0), N(k))
		add(&out, I(-1), N(k))
		add(&out, N(k), I(0))
		add(&out, N(k), I(-1))
		add(&out, N(k), A)
		add(&out, N(k), N(k2))
		add(&out, A, N(k), A)
		add(&out, N(k), N("zz_missing"))
		add(&out, N(k), A, N(k2))
		add(&out, tape.All{1}, N(k))
		add(&out, tape.Slice{-2, nil, 0}, N(k))
		add(&out, N(k), tape.Slice{1, nil, 1})
		if n < 4 {
			add(&out, D, N(k))
			add(&out, N(k), D)
			add(&out, D, N(k), A)
			add(&out, A, D, N(k2))
			add(&out, D, N(k), D, N(k2))
		}
	}
	for last in ([]bool{false, true}) {
		down := make([dynamic]tape.Step, context.temp_allocator)
		for at := tape.ROOT; len(down) < 7; {
			node := doc.nodes[at]
			if node.kind < .Array || node.n == 1 {
				break
			}
			r := tape.Reader{doc, nil}
			c, _, _ := tape.children(r, at, context.temp_allocator)
			key, member, _ := tape.next_child(r, &c, .Group)
			named, _ := member_key(doc, c, key)
			for last {
				k, v, p := tape.next_child(r, &c, .Group)
				if p != .Found {
					break
				}
				key, member = k, v
				named, _ = member_key(doc, c, k)
			}
			if node.kind == .Object {
				append(&down, tape.Step(tape.Name(token_text(doc, named))))
			} else {
				append(&down, tape.Step(tape.Index(-1 if last else 0)))
			}
			at = member
			if len(down) >= 3 {
				add(&out, ..down[:])
				add(&out, ..slice.concatenate([][]tape.Step{{A}, down[1:]}, context.temp_allocator))
			}
		}
	}
	return out[:]
}

// Whether node `f` of the whole document and node `p` of the partial one are the same value of the text.
@(private = "file")
same_node :: proc(w: ^Agree_Walk, f, p: tape.Node_Index) -> bool {
	if f == tape.NO_NODE || p == tape.NO_NODE {
		return f == p
	}
	return same_token(w.doc.doc.nodes[f], w.r.doc.nodes[p])
}

@(private = "file")
same_token :: proc(x, y: tape.Token) -> bool {
	return x.lo == y.lo && x.kind == y.kind && x.role == y.role && (x.kind > .Plain || x.n == y.n && x.spelling == y.spelling)
}

// Whether the keys `fk` of the whole document's member that cursor `fc` gave and `pk` of the partial one's that `pc`
// gave are the same key of the text, whether nodes or a table's keys.
@(private = "file")
same_member :: proc(w: ^Agree_Walk, fc: tape.Children, fk: tape.Node_Index, pc: tape.Children, pk: tape.Node_Index) -> bool {
	x, keyed := member_key(w.doc.doc, fc, fk)
	y, other := member_key(w.r.doc, pc, pk)
	return keyed == other && (!keyed || same_token(x, y))
}

// Checks a step of a path the scan read, which the partial document answers as the whole one does.
@(private = "file")
agree_step :: proc(w: ^Agree_Walk, what: any, f, p: tape.Node_Index, fp, pp: tape.Presence, loc := #caller_location) -> bool {
	w.a.on_path += 1
	if fp == pp && (fp != .Found || same_node(w, f, p)) {
		return true
	}
	return testing.expectf(w.t, false, "%s scan %v %v stop %v: %v gives %v %v, whole %v %v; %s", w.name, w.paths, w.dups, w.stop, what, pp, p, fp, f, render_doc(w.r.doc), loc = loc)
}

// Checks a read past the scan's paths: the whole document's answer, or `.Not_Loaded` where the whole one has a value
// or lacks it.
@(private = "file")
agree_read :: proc(w: ^Agree_Walk, what: any, f, p: tape.Node_Index, fp, pp: tape.Presence, loc := #caller_location) -> bool {
	w.a.reads += 1
	w.a.outcomes[pp] += 1
	if pp == fp && (fp != .Found || same_node(w, f, p)) || pp == .Not_Loaded && fp != .Wrong_Kind {
		return true
	}
	return testing.expectf(w.t, false, "%s scan %v %v stop %v: %v gives %v %v, whole %v %v; %s", w.name, w.paths, w.dups, w.stop, what, pp, p, fp, f, render_doc(w.r.doc), loc = loc)
}

// Checks the steps of a path the scan read, and at their end what `grain` keeps.
@(private = "file")
agree_on_path :: proc(w: ^Agree_Walk, f, p: tape.Node_Index, steps: []tape.Step, grain: tape.Grain) {
	if len(steps) == 0 {
		agree_grain(w, f, p, grain)
		return
	}
	switch step in steps[0] {
	case tape.Descend:
		agree_on_path(w, f, p, steps[1:], grain)
		if kind := w.doc.doc.nodes[f].kind; kind == .Array || kind == .Object {
			fc, fp, _ := tape.children(w.doc, f, context.temp_allocator)
			pc, pp, _ := tape.children(w.r, p, context.temp_allocator)
			if !agree_step(w, "children", tape.NO_NODE, tape.NO_NODE, fp, pp) || fp != .Found {
				return
			}
			for {
				fk, fv, fnp := tape.next_child(w.doc, &fc, .Group)
				pk, pv, pnp := tape.next_child(w.r, &pc, .Group)
				if !agree_step(w, "descendant", fv, pv, fnp, pnp) || !same_member(w, fc, fk, pc, pk) || fnp != .Found {
					break
				}
				agree_on_path(w, fv, pv, steps, grain)
			}
		}
	case tape.Name:
		if w.dups == .Group {
			fc, fp := tape.named(w.doc, f, string(step))
			pc, pp := tape.named(w.r, p, string(step))
			if !agree_step(w, step, tape.NO_NODE, tape.NO_NODE, fp, pp) || fp != .Found {
				return
			}
			for {
				fk, fv, fnp := tape.next_child(w.doc, &fc)
				pk, pv, pnp := tape.next_child(w.r, &pc)
				if !agree_step(w, "group member", fv, pv, fnp, pnp) || !same_member(w, fc, fk, pc, pk) || fnp != .Found {
					return
				}
				agree_on_path(w, fv, pv, steps[1:], grain)
			}
		}
		fv, fp := tape.member(w.doc, f, string(step), w.dups)
		pv, pp := tape.member(w.r, p, string(step), w.dups)
		if agree_step(w, step, fv, pv, fp, pp) && fp == .Found {
			agree_on_path(w, fv, pv, steps[1:], grain)
		}
	case tape.Index:
		fv, fp := tape.element(w.doc, f, int(step))
		pv, pp := tape.element(w.r, p, int(step))
		if agree_step(w, step, fv, pv, fp, pp) && fp == .Found {
			agree_on_path(w, fv, pv, steps[1:], grain)
		}
	case tape.All:
		node := w.doc.doc.nodes[f]
		if step.limit > 0 && node.kind == .Object && w.dups == .First {
			// Members past the limit are not kept, so the partial object is read by the keys of those before it.
			c, _, _ := tape.children(w.doc, f, context.temp_allocator)
			for i := i32(0); i < step.limit; i += 1 {
				k, _, kp := tape.next_child(w.doc, &c, .Group)
				if kp != .Found {
					break
				}
				named, _ := member_key(w.doc.doc, c, k)
				key := token_text(w.doc.doc, named)
				fv, fp := tape.member(w.doc, f, key, .First)
				pv, pp := tape.member(w.r, p, key, .First)
				if agree_step(w, key, fv, pv, fp, pp) {
					agree_on_path(w, fv, pv, steps[1:], grain)
				}
			}
			return
		}
		fc, fp, _ := tape.children(w.doc, f, context.temp_allocator)
		pc, pp, _ := tape.children(w.r, p, context.temp_allocator)
		if !agree_step(w, "children", tape.NO_NODE, tape.NO_NODE, fp, pp) || fp != .Found {
			return
		}
		for i := i32(0); step.limit <= 0 || node.kind == .Object || i < step.limit; i += 1 {
			fk, fv, fnp := tape.next_child(w.doc, &fc, w.dups)
			pk, pv, pnp := tape.next_child(w.r, &pc, w.dups)
			if !agree_step(w, "next child", fv, pv, fnp, pnp) || !same_member(w, fc, fk, pc, pk) || fnp != .Found {
				break
			}
			agree_on_path(w, fv, pv, steps[1:], grain)
		}
	case tape.Slice:
		count, lp, _ := tape.length(w.doc, f, context.temp_allocator)
		if w.doc.doc.nodes[f].kind != .Array || lp != .Found {
			_, pp := tape.element(w.r, p, 0)
			agree_step(w, step, tape.NO_NODE, tape.NO_NODE, .Wrong_Kind if w.doc.doc.nodes[f].kind != .Null else .Missing, pp)
			return
		}
		lo := int(step.lo)
		from := max(lo + count if lo < 0 else lo, 0)
		hi := int(step.hi.? or_else i32(count))
		to := hi + count if hi < 0 else min(hi, count)
		if step.limit > 0 {
			to = min(to, from + int(step.limit))
		}
		for i in from ..< to {
			fv, fp := tape.element(w.doc, f, i)
			pv, pp := tape.element(w.r, p, i)
			if agree_step(w, step, fv, pv, fp, pp) {
				agree_on_path(w, fv, pv, steps[1:], grain)
			}
		}
	}
}

// Checks what `grain` keeps of the value `f` of the whole document and `p` of the partial one: its kind, and for a
// `.Keys` grain an array's length and an object's keys.
@(private = "file")
agree_grain :: proc(w: ^Agree_Walk, f, p: tape.Node_Index, grain: tape.Grain) {
	if !agree_step(w, grain, f, p, .Found, .Found) || grain != .Keys || w.doc.doc.nodes[f].kind < .Array {
		return
	}
	fn, fl, _ := tape.length(w.doc, f, context.temp_allocator)
	pn, pl, _ := tape.length(w.r, p, context.temp_allocator)
	if fl != pl || fn != pn {
		testing.expectf(w.t, false, "%s scan %v: keys length %v %d, whole %d; %s", w.name, w.paths, pl, pn, fn, render_doc(w.r.doc))
	}
	if w.doc.doc.nodes[f].kind != .Object {
		return
	}
	fc, _, _ := tape.children(w.doc, f, context.temp_allocator)
	pc, pcp, _ := tape.children(w.r, p, context.temp_allocator)
	if !agree_step(w, "keys", tape.NO_NODE, tape.NO_NODE, .Found, pcp) {
		return
	}
	for {
		fk, fv, fnp := tape.next_child(w.doc, &fc, w.dups)
		pk, pv, pnp := tape.next_child(w.r, &pc, w.dups)
		if fnp != .Found {
			agree_step(w, "last key", tape.NO_NODE, tape.NO_NODE, fnp, pnp)
			break
		}
		if !same_member(w, fc, fk, pc, pk) || pnp != .Not_Loaded && !(pnp == .Found && same_node(w, fv, pv)) {
			testing.expectf(w.t, false, "%s scan %v: key %v %v, whole %v; %s", w.name, w.paths, pk, pnp, fk, render_doc(w.r.doc))
			break
		}
	}
}

// Reads around the value `f` of the whole document and `p` of the partial one, and goes on into what both hold.
@(private = "file")
agree_past :: proc(w: ^Agree_Walk, f, p: tape.Node_Index, depth: int) {
	if !agree_read(w, "value", f, p, .Found, .Found) || depth > 64 {
		return
	}
	fn, fl, _ := tape.length(w.doc, f, context.temp_allocator)
	pn, pl, _ := tape.length(w.r, p, context.temp_allocator)
	agree_read(w, "length", tape.NO_NODE, tape.NO_NODE, fl, pl)
	if pl == .Found && fl == .Found {
		if fn != pn {
			testing.expectf(w.t, false, "%s scan %v: length %d, whole %d; %s", w.name, w.paths, pn, fn, render_doc(w.r.doc))
		}
	}
	kind := w.doc.doc.nodes[f].kind
	is_obj := kind == .Object
	// `tape.children` / `tape.next_child` ignore `dups` on non-objects, and `tape.member` / `tape.element` reject
	// mismatched container kinds before inspecting `dups` or `index`.
	dups_arr := [2]tape.Duplicates{.Last, .First}
	for dups in dups_arr[:2 if is_obj else 1] {
		fc, fcp, _ := tape.children(w.doc, f, context.temp_allocator)
		pc, pcp, _ := tape.children(w.r, p, context.temp_allocator)
		if !agree_read(w, "children", tape.NO_NODE, tape.NO_NODE, fcp, pcp) || pcp != .Found {
			continue
		}
		for {
			fk, fv, fnp := tape.next_child(w.doc, &fc, dups)
			pk, pv, pnp := tape.next_child(w.r, &pc, dups)
			// A child the scan did not keep reads as not loaded, and the children past it go on.
			if !agree_read(w, "next child", fv, pv, fnp, pnp) || fnp != .Found {
				break
			}
			if pnp == .Found && !same_member(w, fc, fk, pc, pk) {
				testing.expect(w.t, false)
			}
		}
	}
	other := tape.Duplicates.First if w.dups == .Last else .Last
	for name in ([2]string{"zz_missing", ""}) {
		fv, fp := tape.member(w.doc, f, name, w.dups)
		pv, pp := tape.member(w.r, p, name, w.dups)
		agree_read(w, name, fv, pv, fp, pp)
		if is_obj {
			fv, fp = tape.member(w.doc, f, name, other)
			pv, pp = tape.member(w.r, p, name, other)
			agree_read(w, name, fv, pv, fp, pp)
		}
	}
	if is_obj {
		keys := w.obj_keys.names[w.obj_keys.starts[f]:w.obj_keys.starts[f + 1]]
		for name in keys {
			fv, fp := tape.member(w.doc, f, name, w.dups)
			pv, pp := tape.member(w.r, p, name, w.dups)
			if agree_read(w, name, fv, pv, fp, pp) && pp == .Found {
				agree_past(w, fv, pv, depth + 1)
			}
			// A read under the policy the scan did not take.
			fv, fp = tape.member(w.doc, f, name, other)
			pv, pp = tape.member(w.r, p, name, other)
			agree_read(w, name, fv, pv, fp, pp)
		}
	}
	count := fn if fl == .Found && kind == .Array else 0
	for i in -count - 2 ..= count + 1 {
		if i >= 64 && i < count - 2 || i <= -64 && i > -count + 2 {
			continue
		}
		fv, fp := tape.element(w.doc, f, i)
		pv, pp := tape.element(w.r, p, i)
		if agree_read(w, tape.Index(i), fv, pv, fp, pp) && pp == .Found && i >= 0 && kind == .Array {
			agree_past(w, fv, pv, depth + 1)
		}
	}
}
