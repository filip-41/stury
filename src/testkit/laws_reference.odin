// Reference path semantics, precomputed answer cache, and query/find agreement laws.
package testkit

import "core:slice"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// An answer of a path read: the value found, or the outcome, with the node the readers stopped at.
Ref_Answer :: struct {
	node:    tape.Node_Index,
	outcome: tape.Presence,
}

// The answers of `steps` over the whole document `doc` under `dups`, in document order, by its readers and the step
// rules: null and a child a container lacks read as missing past the last `All` and as the wrong kind before it, an
// `All` takes an object's members as written, and a `Name` under `.Group` each member of its key. A `Descend` takes the
// value and each value under it, its object members as written, past it a `Name` takes each member of its key, a value
// the steps cannot follow gives no answer, and each value answers once.
reference_answers :: proc(doc: ^tape.Document, steps: []tape.Step, dups: tape.Duplicates, out: ^[dynamic]Ref_Answer) {
	alls_end := u64(0)
	deep := false
	for step, i in steps {
		#partial switch _ in step {
		case tape.All:
			alls_end = u64(i + 1)
		case tape.Descend:
			deep = true
		}
	}
	from := len(out)
	reference_from(doc, tape.ROOT, steps, 0, alls_end, dups, false, out)
	if deep {
		// Answers by place in the document, the misses past a container's nodes, once each.
		got := out[from:]
		saved_user := context.user_ptr
		context.user_ptr = doc
		defer context.user_ptr = saved_user
		slice.stable_sort_by(got, proc(a, b: Ref_Answer) -> bool {
			doc := (^tape.Document)(context.user_ptr)
			return ref_answer_place(doc, a) < ref_answer_place(doc, b)
		})
		n := 0
		for a in got {
			if n == 0 || got[n - 1] != a {
				got[n] = a
				n += 1
			}
		}
		resize(out, from + n)
	}
}

@(private = "file")
ref_answer_place :: proc(doc: ^tape.Document, a: Ref_Answer) -> u64 {
	if a.outcome != .Missing || doc.nodes[a.node].kind <= .Plain {
		return 2 * u64(a.node)
	}
	return 2 * u64(a.node + tape.Node_Index(doc.nodes[a.node].n)) - 1
}

@(private = "file")
reference_from :: proc(doc: ^tape.Document, at: tape.Node_Index, steps: []tape.Step, taken, alls_end: u64, dups: tape.Duplicates, deep: bool, out: ^[dynamic]Ref_Answer) {
	if taken == u64(len(steps)) {
		append(out, Ref_Answer{at, .Found})
		return
	}
	r := tape.Reader{doc, nil}
	node := doc.nodes[at]
	step := steps[taken]
	if _, descends := step.(tape.Descend); descends {
		reference_from(doc, at, steps, taken + 1, alls_end, dups, true, out)
		if node.kind == .Array || node.kind == .Object {
			c, _, _ := tape.children(r, at, context.temp_allocator)
			for {
				_, value, p := tape.next_child(r, &c, .Group)
				if p != .Found {
					break
				}
				reference_from(doc, value, steps, taken, alls_end, dups, true, out)
			}
		}
		return
	}
	if !ref_step_enters(step, node.kind) {
		if !deep {
			append(out, Ref_Answer{at, ref_path_refused(taken, alls_end) if node.kind == .Null else .Wrong_Kind})
		}
		return
	}
	missing := Ref_Answer{at, ref_path_refused(taken + 1, alls_end)}
	switch s in step {
	case tape.Descend:
	case tape.Name:
		if dups == .Group || deep {
			c, p := tape.named(r, at, string(s))
			if p != .Found {
				if !deep {
					append(out, missing)
				}
				return
			}
			for {
				_, value, vp := tape.next_child(r, &c)
				if vp != .Found {
					return
				}
				reference_from(doc, value, steps, taken + 1, alls_end, dups, deep, out)
			}
		}
		value, p := tape.member(r, at, string(s), dups)
		if p != .Found {
			if !deep {
				append(out, missing)
			}
			return
		}
		reference_from(doc, value, steps, taken + 1, alls_end, dups, deep, out)
	case tape.Index:
		value, p := tape.element(r, at, int(s))
		if p != .Found {
			if !deep {
				append(out, missing)
			}
			return
		}
		reference_from(doc, value, steps, taken + 1, alls_end, dups, deep, out)
	case tape.All:
		c, _, _ := tape.children(r, at, context.temp_allocator)
		for i := u64(0); ; i += 1 {
			_, value, p := tape.next_child(r, &c, .Group)
			if p != .Found || !ref_all_takes(s.limit, i, node.kind == .Object, dups) {
				return
			}
			reference_from(doc, value, steps, taken + 1, alls_end, dups, deep, out)
		}
	case tape.Slice:
		count, _, _ := tape.length(r, at, context.temp_allocator)
		for e in 0 ..< u64(count) {
			if ref_slice_takes(s, e, u64(count)) {
				value, _ := tape.element(r, at, int(e))
				reference_from(doc, value, steps, taken + 1, alls_end, dups, deep, out)
			}
		}
	}
}

// Whether the answers of path `path` of the scan `r` match the precomputed reference answers `want`, its first `limit`
// for a limit past 0, their outcomes and found values in document order.
@(private)
answers_match :: proc(doc, r: ^tape.Document, path: int, want: []Ref_Answer, limit: int) -> bool {
	n := len(want)
	if limit > 0 && n > limit {
		n = limit
	}
	for w, k in want[:n] {
		node, p, ok := tape.answer({doc = r}, path, k)
		if !ok || p != w.outcome || p == .Found && !same_value(doc, w.node, r, node) {
			return false
		}
	}
	_, _, more := tape.answer({doc = r}, path, n)
	return !more
}

// Reference answers for every path of a document under each duplicates policy `{.Last, .First, .Group}`, computed once
// per document so every scan, build query, scan query and wide query reuses them instead of re-walking the document.
@(private)
Ref_Cache :: struct {
	answers: [3][dynamic]Ref_Answer,
	starts:  [3][]int,
}

@(private)
ref_cache_init :: proc(doc: ^tape.Document, paths: [][]tape.Step) -> (c: Ref_Cache) {
	policies := [3]tape.Duplicates{.Last, .First, .Group}
	for dups, di in policies {
		c.starts[di] = make([]int, len(paths) + 1)
		for path, pi in paths {
			c.starts[di][pi] = len(c.answers[di])
			reference_answers(doc, path, dups, &c.answers[di])
		}
		c.starts[di][len(paths)] = len(c.answers[di])
	}
	return
}

@(private)
ref_cache_destroy :: proc(c: ^Ref_Cache) {
	for di in 0 ..< 3 {
		delete(c.answers[di])
		delete(c.starts[di])
	}
}

@(private)
ref_for :: proc(c: ^Ref_Cache, di, pi: int) -> []Ref_Answer {
	return c.answers[di][c.starts[di][pi]:c.starts[di][pi + 1]]
}

// Whether a path of `set` has a step with a limit.
@(private = "file")
step_limited :: proc(set: [][]tape.Step) -> bool {
	for path in set {
		for step in path {
			#partial switch s in step {
			case tape.All:
				if s.limit > 0 {
					return true
				}
			case tape.Slice:
				if s.limit > 0 {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file")
ref_step_enters :: proc "contextless" (step: tape.Step, kind: tape.Kind) -> bool {
	switch _ in step {
	case tape.Name:
		return kind == .Object
	case tape.Index, tape.Slice:
		return kind == .Array
	case tape.All, tape.Descend:
		return kind == .Array || kind == .Object
	}
	return false
}

@(private = "file")
ref_path_refused :: proc "contextless" (taken, alls_end: u64) -> tape.Presence {
	return .Missing if taken >= alls_end else .Wrong_Kind
}

@(private = "file")
ref_all_takes :: proc "contextless" (limit: i32, index: u64, object: bool, dups: tape.Duplicates) -> bool {
	return limit <= 0 || index < u64(limit) || object && dups != .First
}

@(private = "file")
ref_slice_takes :: proc "contextless" (s: tape.Slice, e, count: u64) -> bool {
	n := i64(count)
	from := max(i64(s.lo) + n if s.lo < 0 else i64(s.lo), 0)
	to := n
	if hi, bounded := s.hi.?; bounded {
		to = i64(hi) + n if hi < 0 else min(i64(hi), n)
	}
	if s.limit > 0 && to - from > i64(s.limit) {
		to = from + i64(s.limit)
	}
	return i64(e) >= from && i64(e) < to
}

@(private = "file")
ref_step_reach :: proc "contextless" (step: tape.Step) -> u64 {
	#partial switch s in step {
	case tape.Index:
		return u64(-i64(s)) if s < 0 else 0
	case tape.Slice:
		reach := u64(0) if s.lo >= 0 else u64(-i64(s.lo))
		if hi, bounded := s.hi.?; bounded && hi < 0 {
			reach = max(reach, u64(-i64(hi)))
		}
		return reach
	}
	return 0
}

// Whether `path` has a step from the end past a `Descend`, which a scan refuses.
@(private)
deep_back :: proc(path: []tape.Step) -> bool {
	descends := false
	for step in path {
		if ref_step_reach(step) > 0 && descends {
			return true
		}
		_, d := step.(tape.Descend)
		descends ||= d
	}
	return false
}

// The law of a path a scan refuses: its scan ends with `tape.Bad_Option` for the path under every policy and limit, and
// a query of the build `doc` answers it as the reference does.
@(private)
deep_back_agree :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, doc: ^tape.Document, path: []tape.Step, path_idx: int, cache: ^Ref_Cache, name: string) {
	policies := [3]tape.Duplicates{.Last, .First, .Group}
	for limit in 0 ..= 2 {
		d, derr := tape.demand_of({path}, nil, {limit})
		if !testing.expect(t, derr == nil) {
			return
		}
		defer tape.destroy(&d)
		for dups, di in policies {
			o := opts
			o.dups = dups
			r, serr := reads.scan(f, src, &d, {}, o, context.allocator)
			tape.destroy(&r)
			bad, refused := serr.(tape.Bad_Option)
			if !(refused && bad.option == "path") {
				testing.expectf(t, false, "%s %v: scan of %v: %v", name, f.name, path, serr)
			}
			q, qerr := build.query({doc, nil}, &d, {dups = dups})
			defer tape.destroy(&q)
			if qerr != nil || !answers_match(doc, &q, 0, ref_for(cache, di, path_idx), limit) {
				testing.expectf(t, false, "%s %v: query of the build, answers of %v under %v limit %d: %v %s", name, f.name, path, dups, limit, qerr, render_answers(&q))
			}
		}
	}
}

// The query law over the build `doc` of `src`: a query of `d`, a demand of `set`, answers as the reference does. With
// `single`, a find of the one path under `opts` answers the first of the query's answers.
@(private)
build_query_agrees :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, doc: ^tape.Document, d: ^tape.Demand, set: [][]tape.Step, idxs: []int, cache: ^Ref_Cache, di: int, limits: []int, single: bool, name: string, a: ^Agreement) {
	dups := opts.dups
	q, err := build.query({doc, nil}, d, {dups = dups})
	defer tape.destroy(&q)
	if err != nil {
		testing.expectf(t, false, "%s %v: query of the build %v", name, f.name, err)
		return
	}
	a.queries += 1
	for path, i in set {
		limit := limits[i] if i < len(limits) else 0
		if !answers_match(doc, &q, i, ref_for(cache, di, idxs[i]), limit) {
			testing.expectf(t, false, "%s %v: query of the build, answers of %v under %v limit %d: %s", name, f.name, path, dups, limit, render_answers(&q))
		}
	}
	if !single {
		return
	}
	fa, ferr := reads.find(f, src, set[0], {}, opts, context.allocator)
	k, kp, any := tape.answer({doc = &q}, 0, 0)
	ok := true
	if bad, refused := ferr.(tape.Bad_Option); refused && bad.option == "path" {
	} else if ferr != nil {
		ok = false
	} else if !any {
		ok = fa.outcome == .Missing
	} else if kp == .Found {
		node := doc.nodes[k]
		got := tape.answer_node(fa)
		ok = fa.outcome == .Found && got.lo == node.lo && got.kind == node.kind && (node.kind > .Plain || got.n == node.n)
	} else {
		ok = fa.outcome == kp
	}
	if !ok {
		testing.expectf(t, false, "%s %v: find %v under %v: %v %v, query %v %v", name, f.name, set[0], dups, fa, ferr, kp, k)
	}
}

// The query law over the scan `r` by `d`, a demand of `set`, against the build `doc`: a query of `d` over `r` answers as
// the reference does, where a stopped scan, or one a limit on a path or a step cut short, may leave a path `.Not_Loaded`.
@(private)
scan_query_agrees :: proc(t: ^testing.T, f: ^tape.Format, doc, r: ^tape.Document, d: ^tape.Demand, set: [][]tape.Step, idxs: []int, cache: ^Ref_Cache, di: int, limits: []int, dups: tape.Duplicates, stop: bool, name: string) {
	q, err := build.query({r, nil}, d, {dups = dups})
	defer tape.destroy(&q)
	if err != nil {
		testing.expectf(t, false, "%s %v: query of the scan %v", name, f.name, err)
		return
	}
	cut := stop || limits != nil || step_limited(set)
	for path, i in set {
		limit := limits[i] if i < len(limits) else 0
		if !answers_match(doc, &q, i, ref_for(cache, di, idxs[i]), limit) && !(cut && not_loaded(&q, i)) {
			testing.expectf(t, false, "%s %v: query of the scan stop %v, answers of %v under %v limit %d: %s", name, f.name, stop, path, dups, limit, render_answers(&q))
		}
	}
}

// The query law of `all`, the demand of `every` path, over the scan `r` of fewer paths: each path answers as the
// reference, the build `doc`, does, or with a `.Not_Loaded` where the scan did not keep what it reads.
@(private)
wide_query_agrees :: proc(t: ^testing.T, f: ^tape.Format, doc, r: ^tape.Document, all: ^tape.Demand, every: [][]tape.Step, cache: ^Ref_Cache, di: int, dups: tape.Duplicates, stop: bool, name: string, a: ^Agreement) {
	wide, err := build.query({r, nil}, all, {dups = dups})
	defer tape.destroy(&wide)
	if err != nil {
		testing.expectf(t, false, "%s %v: query of every path over the scan %v", name, f.name, err)
		return
	}
	for path, i in every {
		if answers_match(doc, &wide, i, ref_for(cache, di, i), 0) {
			a.query_reads += 1
		} else if not_loaded(&wide, i) {
			a.query_unread += 1
		} else {
			testing.expectf(t, false, "%s %v: query of every path over the scan stop %v, answers of %v under %v: %s", name, f.name, stop, path, dups, render_answers(&wide))
		}
	}
}

// Whether some answer of path `path` of `q` is `.Not_Loaded`.
@(private = "file")
not_loaded :: proc(q: ^tape.Document, path: int) -> bool {
	for k := 0; ; k += 1 {
		_, p, ok := tape.answer({doc = q}, path, k)
		if !ok {
			return false
		}
		if p == .Not_Loaded {
			return true
		}
	}
}

// The kinds of the steps of a path, a name, an index from either end, an `All` with or without a limit, a slice from
// either end, and `Descend`, packed 4 bits per step.
@(private)
shape_of :: proc(path: []tape.Step) -> (shape: u64) {
	for step in path {
		code := u64(0)
		switch s in step {
		case tape.Name:
			code = 1
		case tape.Index:
			code = 2 if s >= 0 else 3
		case tape.All:
			code = 4 if s.limit <= 0 else 5
		case tape.Slice:
			code = 6 if s.lo >= 0 else 7
		case tape.Descend:
			code = 8
		}
		shape = shape << 4 | code
	}
	return shape << 4 | u64(len(path))
}

// Whether the value a find reaches by each of `names` from the root of `src`, an object, is the member the readers take
// from the build of `src`, under every policy for repeated keys a path reads by: the same member, or none in both. A
// format whose keys differ in kind reads a name that two kinds of key spell by the same policy in both.
find_agrees_with_member :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, names: []string, name: string) -> bool {
	for dups in ([]tape.Duplicates{.Default, .First, .Last}) {
		opts := tape.Options {
			dups = dups,
		}
		doc, err := reads.build(f, src, opts, context.allocator)
		defer tape.destroy(&doc)
		if err != nil {
			continue
		}
		index := tape.Doc_Index {
			allocator = context.allocator,
		}
		defer tape.destroy_index(&index)
		reader := tape.Reader{&doc, &index}
		// A length first, which has the index keep whether the object repeats a key.
		_, _, _ = tape.length(reader, tape.ROOT, context.allocator)
		for key in names {
			a, ferr := reads.find(f, src, []tape.Step{tape.Name(key)}, {}, opts, context.allocator)
			at, p := tape.member(reader, tape.ROOT, key, dups)
			ok := ferr == nil && a.outcome == p
			if ok && p == .Found {
				ok = a.lo + u64(a.head) == doc.nodes[at].lo
			}
			if !testing.expectf(t, ok, "%s %v %v name %q: find %v %v, member %v at %v", name, f.name, dups, key, a, ferr, p, at) {
				return false
			}
		}
	}
	return true
}
