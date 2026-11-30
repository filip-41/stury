// Record-stream laws: binary records agreement, piece-by-piece record framing, records at a path, and standalone record parity.
package testkit

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"

// The records of a binary text under `framing`, read with every record operation: their spans, decoded keys, and error.
Binary_Records_Read :: struct {
	spans: [][2]u64,
	keys:  []string,
	err:   tape.Error,
}

// Reads records of `src` under `framing` (optionally at container path `at`), verifying agreement across
// `records_validate`, `records_find`, and `records_scan` against `reads.build`.
read_binary_records :: proc(
	t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, framing: tape.Framing,
	opts := tape.Options{}, at: []tape.Step = nil, loc := #caller_location,
) -> (got: Binary_Records_Read) {
	spans := make([dynamic][2]u64, context.temp_allocator)
	keys := make([dynamic]string, context.temp_allocator)
	r, rerr := reads.records(f, src, framing, opts, at, context.allocator)
	if rerr != nil {
		return {nil, nil, rerr}
	}
	defer tape.destroy_records(r)
	out: [2]tape.Record
	every: [2]tape.Span_Answer
	for {
		n := tape.records_find(r, nil, out[:], every[:])
		for rec in out[:n] {
			testing.expectf(t, rec.err == nil, "record at %d: %v", rec.lo, rec.err, loc = loc)
			append(&spans, [2]u64{rec.lo, rec.hi})
			if framing == .Members {
				buf: [64]u8
				key, _ := tape.node_text(f, src, rec.key, buf[:])
				append(&keys, strings.clone(key, context.temp_allocator))
			}
		}
		if n < len(out) {
			break
		}
	}
	got = {spans[:], keys[:], r.err}
	v, verr := reads.records(f, src, framing, opts, at, context.allocator)
	if testing.expect(t, verr == nil, loc = loc) {
		defer tape.destroy_records(v)
		testing.expectf(t, tape.records_validate(v, out[:]) == 0 && v.err == r.err && v.index == u64(len(spans)), "validate: %v records, %v", v.index, v.err, loc = loc)
	}
	fr, ferr := reads.records(f, src, framing, opts, at, context.allocator)
	if testing.expect(t, ferr == nil, loc = loc) {
		defer tape.destroy_records(fr)
		answers: [1]tape.Span_Answer
		fout: [1]tape.Record
		k := 0
		for tape.records_find(fr, {}, fout[:], answers[:]) == 1 {
			testing.expectf(t, k < len(spans) && fout[0].lo == spans[k][0] && fout[0].hi == spans[k][1], "find record %d: %v", k, fout[0], loc = loc)
			testing.expectf(t, answers[0].lo == fout[0].lo && answers[0].hi == fout[0].hi, "find answer %d: %v", k, answers[0], loc = loc)
			k += 1
		}
		testing.expectf(t, k == len(spans) && same_refusal(fr.err, r.err), "find: %d records, %v", k, fr.err, loc = loc)
	}
	demand, _ := tape.demand_of([][]tape.Step{{}}, allocator = context.temp_allocator)
	sr, serr := reads.records(f, src, framing, opts, at, context.allocator)
	if testing.expect(t, serr == nil, loc = loc) {
		defer tape.destroy_records(sr)
		fout: [1]tape.Record
		docs: [1]tape.Document
		k := 0
		for tape.records_scan(sr, &demand, fout[:], docs[:], {}, context.temp_allocator) == 1 {
			whole, _ := reads.build(f, src[fout[0].lo:fout[0].hi], opts, context.temp_allocator)
			testing.expectf(t, len(docs[0].nodes) == len(whole.nodes), "scan record %d: %d nodes, %d", k, len(docs[0].nodes), len(whole.nodes), loc = loc)
			k += 1
		}
		testing.expectf(t, k == len(spans) && same_refusal(sr.err, r.err), "scan: %d records, %v", k, sr.err, loc = loc)
	}
	return
}

// How a records law reads each record: judged, with the answer of `path`, or with the document of `demand`.
@(private = "file")
Records_Read :: struct {
	how:    enum u8 {
		Validate,
		Find,
		Scan,
	},
	path:   []tape.Step,
	demand: ^tape.Demand,
	read:   tape.Read_Options,
}

// What a read of a text's records gave: each record, the answer or document of each, and why the records ended.
@(private = "file")
Records_Got :: struct {
	records: [dynamic]tape.Record,
	answers: [dynamic]tape.Span_Answer,
	docs:    [dynamic]tape.Document,
	err:     tape.Error,
}

@(private = "file")
records_got_reset :: proc(g: ^Records_Got) {
	for &d in g.docs {
		tape.destroy(&d)
	}
	clear(&g.records)
	clear(&g.answers)
	clear(&g.docs)
	g.err = nil
}

@(private = "file")
records_got_free :: proc(g: ^Records_Got) {
	for &d in g.docs {
		tape.destroy(&d)
	}
	delete(g.records)
	delete(g.answers)
	delete(g.docs)
}

// The records of a batch, fewer than a text holds so that a window ends between batches.
@(private = "file")
RECORDS_BATCH :: 3

// Reads the next batch of records of `r` as `how` says into `got`, and returns how many it read.
@(private = "file")
records_batch :: proc(r: ^tape.Records, how: Records_Read, got: ^Records_Got) -> int {
	out: [RECORDS_BATCH]tape.Record
	n: int
	switch how.how {
	case .Validate:
		n = tape.records_validate(r, out[:])
	case .Find:
		answers: [RECORDS_BATCH]tape.Span_Answer
		n = tape.records_find(r, how.path, out[:], answers[:], how.read)
		append(&got.answers, ..answers[:n])
	case .Scan:
		docs: [RECORDS_BATCH]tape.Document
		n = tape.records_scan(r, how.demand, out[:], docs[:], how.read)
		// A batch's documents last until the next, so those kept are cloned.
		for &d in docs[:n] {
			c, err := tape.clone_document(&d)
			assert(err == nil, "a clone of a record's document was refused")
			append(&got.docs, c)
		}
	}
	append(&got.records, ..out[:n])
	return n
}

// Reads the records of `run.src` framed as `framing` as `how` says, the whole text at once, or with `pieces` a window
// at a time, each from the last batch's `keep` to the next cut, of a copy whose bytes before `keep` are overwritten as
// `feed` overwrites them.
@(private = "file")
records_read_into :: proc(run: Piece_Run, framing: tape.Framing, how: Records_Read, pieces: bool, got: ^Records_Got, at: []tape.Step = nil) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	win_alloc := window_allocator()
	opts := run.opts
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	text := run.src
	end := len(text)
	if pieces {
		opts.pieces = &p
		if len(run.cuts) > 0 {
			end = run.cuts[0]
		}
		text = slice.clone(run.src[:end], win_alloc)
		p.last = len(run.cuts) == 0
	}
	defer if pieces {
		delete(text, win_alloc)
	}
	r, e := run.reads.records(run.f, text[:end], framing, opts, at, context.allocator)
	if e != nil {
		got.err = e
		return
	}
	defer tape.destroy_records(r)
	dropped: u64
	for i := 1; ; i += 1 {
		for records_batch(r, how, got) == RECORDS_BATCH {
		}
		if !pieces || !p.more || p.last {
			break
		}
		end = run.cuts[i] if i < len(run.cuts) else len(run.src)
		p.from, p.last = p.keep, i >= len(run.cuts)
		assert(p.keep >= dropped, "a read needs bytes its last read let go")
		dropped = p.keep
		// Each window is a copy of its own, as `feed` gives them, the one before overwritten and freed once it is made.
		window := slice.clone(run.src[p.keep:end], win_alloc)
		slice.fill(text, 0xFF)
		delete(text, win_alloc)
		text = window
		if err := tape.records_window(r, text); err != nil {
			got.err = err
			return
		}
	}
	got.err = r.err
}

@(private = "file")
records_read :: proc(run: Piece_Run, framing: tape.Framing, how: Records_Read, pieces: bool, at: []tape.Step = nil) -> (got: Records_Got) {
	records_read_into(run, framing, how, pieces, &got, at)
	return
}

// `records_pieces_agree_cuts` under `framing`, and with `containers` under `.Elements` and `.Members` of the root and
// of each of `paths` of at most two steps, each a member's name or a place from the start.
@(private)
records_pieces_agree_cuts_at :: proc(t: ^testing.T, run: Piece_Run, cuts_list: [][]int, framing: tape.Framing, paths: [][]tape.Step, demand: ^tape.Demand, name: string, containers: bool) -> bool {
	records_pieces_agree_cuts(t, run, cuts_list, framing, paths, demand, name) or_return
	if !containers {
		return true
	}
	for nested in ([]tape.Framing{.Elements, .Members}) {
		records_pieces_agree_cuts(t, run, cuts_list, nested, paths, demand, name) or_return
	}
	outer: for at in paths {
		if len(at) == 0 || len(at) > 2 {
			continue
		}
		for step in at {
			#partial switch s in step {
			case tape.Name:
			case tape.Index:
				if s < 0 {
					continue outer
				}
			case:
				continue outer
			}
		}
		for nested in ([]tape.Framing{.Elements, .Members}) {
			records_pieces_agree_cuts(t, run, cuts_list, nested, paths, demand, name, at) or_return
		}
	}
	return true
}

// Whether the records of a text framed as `framing`, those of the container `at` reaches, read a window at a time are
// the whole text's, with the same answers and documents: judged, with each path's answer and with the documents of
// `demand`, nil when the paths make none. The framing of the windows reads no byte twice.
records_pieces_agree :: proc(t: ^testing.T, run: Piece_Run, framing: tape.Framing, paths: [][]tape.Step, demand: ^tape.Demand, name: string, at: []tape.Step = nil) -> bool {
	one := [1][]int{run.cuts}
	return records_pieces_agree_cuts(t, run, one[:], framing, paths, demand, name, at)
}

// `records_pieces_agree` across every cut schedule in `cuts_list`, reading the whole-text baseline and checking
// `validate_keeps_faults` once per `(framing, at, how)` instead of once per cut.
records_pieces_agree_cuts :: proc(t: ^testing.T, base: Piece_Run, cuts_list: [][]int, framing: tape.Framing, paths: [][]tape.Step, demand: ^tape.Demand, name: string, at: []tape.Step = nil) -> bool {
	if len(cuts_list) == 0 {
		return true
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	reads := make([dynamic]Records_Read, context.temp_allocator)
	append(&reads, Records_Read{})
	for path in paths {
		append(&reads, Records_Read{how = .Find, path = path}, Records_Read{how = .Find, path = path, read = {stop_early = true}})
	}
	if demand != nil {
		append(&reads, Records_Read{how = .Scan, demand = demand}, Records_Read{how = .Scan, demand = demand, read = {stop_early = true}})
	}
	got: Records_Got
	defer records_got_free(&got)
	for how in reads {
		whole := records_read(base, framing, how, false, at)
		defer records_got_free(&whole)
		if how.how == .Validate && base.opts.dups != .All {
			validate_keeps_faults(t, base, framing, &whole, at, name) or_return
		}
		for cuts in cuts_list {
			records_got_reset(&got)
			run := base
			run.cuts = cuts
			records_read_into(run, framing, how, true, &got, at)
			ok := got.err == whole.err && len(got.records) == len(whole.records) && slice.equal(got.answers[:], whole.answers[:])
			for k := 0; ok && k < len(got.records); k += 1 {
				a, b := got.records[k], whole.records[k]
				ok = a.lo == b.lo && a.hi == b.hi && a.err == b.err && a.key == b.key
				ok = ok && (how.how != .Scan || same_documents(got.docs[k], whole.docs[k]))
			}
			if !testing.expectf(t, ok, "%s %v cut %v: records %v at %v %v %v: %v records, %v, whole %v records, %v", name, run.f.name, run.cuts, framing, at, how.how, how.path, len(got.records), got.err, len(whole.records), whole.err) {
				return false
			}
		}
	}
	return true
}

// Whether the records a validate kept, those that do not read, are the records of a find with no path whose error is
// set, in order and ending alike. A find refuses `.All`, which a validate takes.
@(private = "file")
validate_keeps_faults :: proc(t: ^testing.T, run: Piece_Run, framing: tape.Framing, kept: ^Records_Got, at: []tape.Step, name: string) -> bool {
	every := records_read(run, framing, {how = .Find}, false, at)
	defer records_got_free(&every)
	bad := make([dynamic]tape.Record, context.temp_allocator)
	for rec in every.records {
		if rec.err != nil {
			append(&bad, rec)
		}
	}
	ok := every.err == kept.err && len(bad) == len(kept.records)
	for k := 0; ok && k < len(bad); k += 1 {
		a, b := bad[k], kept.records[k]
		ok = a.lo == b.lo && a.hi == b.hi && a.err == b.err && a.key == b.key
	}
	return testing.expectf(t, ok, "%s %v: validate under %v at %v keeps %v records ending %v, a find's faulting records are %v ending %v", name, run.f.name, framing, at, len(kept.records), kept.err, len(bad), every.err)
}

// The law of records at a path over `src`, under each policy for repeated keys: for each value a path of names and
// places from the start reaches in the build that keeps every member, the records under `.Elements` or `.Members`
// are the children of the containers of the framing's kind the path takes, as written, each from its first byte, a
// tag's where it has one, to its end with its key, and each record's scan document is the build's subtree of the
// child. A `Name` step takes the first member of its key under `.First`, every one in document order under `.Group`,
// and under `.Last` each in turn, until one is met once a record was given, which ends the records with
// `.Duplicate_Key` at its key. A value the path reaches last of another kind ends the records with
// `tape.Bad_Option{"framing"}`, under `.Last` once no later member may take its place, and a path the text has no
// value for holds no records. The records end with the verdict `validate` gives for the text, or a refusal before it.
// Returns the containers whose records it read.
records_at_agree :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, name: string) -> (read: int) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	every := opts
	every.dups = .All
	doc, err := reads.build(f, src, every, context.allocator)
	defer tape.destroy(&doc)
	whole := tape.Demand{}
	derr: runtime.Allocator_Error
	if whole, derr = tape.demand_of({{}}); derr != nil {
		return
	}
	defer tape.destroy(&whole)
	Got :: struct {
		lo, hi: u64,
		key:    tape.Token,
		doc:    tape.Document,
	}
	records_of :: proc(reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, framing: tape.Framing, path: []tape.Step, demand: ^tape.Demand) -> (got: [dynamic]Got, end: tape.Error) {
		got = make([dynamic]Got, context.temp_allocator)
		r, e := reads.records(f, src, framing, opts, path, context.allocator)
		if e != nil {
			return got, e
		}
		defer tape.destroy_records(r)
		out: [2]tape.Record
		docs: [2]tape.Document
		for {
			n := tape.records_scan(r, demand, out[:], docs[:])
			for k in 0 ..< n {
				c, err := tape.clone_document(&docs[k])
				assert(err == nil, "a clone of a record's document was refused")
				append(&got, Got{out[k].lo, out[k].hi, out[k].key, c})
			}
			if n < len(out) {
				break
			}
		}
		return got, r.err
	}
	free_got :: proc(got: [dynamic]Got) {
		for &g in got {
			tape.destroy(&g.doc)
		}
	}
	refusal :: proc(e: tape.Error) -> bool {
		x, fault := e.(tape.Fault)
		return e == tape.Error(tape.Bad_Option{"framing"}) || fault && x.kind == .Duplicate_Key
	}
	for dups in ([]tape.Duplicates{.Default, .First, .Last, .Group, .All}) {
		o := opts
		o.dups = dups
		verdict := reads.validate(f, src, o, context.allocator)
		if !tape.path_dups(f, o) {
			for path in ([][]tape.Step{{tape.Name("a")}, {tape.Index(0)}}) {
				got, end := records_of(reads, f, src, o, .Elements, path, &whole)
				free_got(got)
				testing.expectf(t, len(got) == 0 && end == tape.Error(tape.Bad_Option{"dups"}), "%s %v: records at %v under %v: %d records, %v", name, f.name, path, dups, len(got), end)
			}
			continue
		}
		if err != nil {
			for path in ([][]tape.Step{{tape.Name("a")}, {tape.Index(0)}, {tape.Index(0), tape.Index(0)}}) {
				for framing in ([]tape.Framing{.Elements, .Members}) {
					got, end := records_of(reads, f, src, o, framing, path, &whole)
					free_got(got)
					testing.expectf(t, same_refusal(end, verdict) || refusal(end), "%s %v: records at %v %v under %v: %v, validate %v", name, f.name, path, framing, dups, end, verdict)
				}
			}
			continue
		}
		read += records_at_policy(t, reads, f, src, o, &doc, &whole, name, records_of, free_got)
	}
	return
}

// `records_at_agree` under the policy of `opts` over a valid `src`, whose build keeps every member in `doc`.
@(private = "file")
records_at_policy :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, doc: ^tape.Document, whole: ^tape.Demand, name: string, records_of: proc(reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, framing: tape.Framing, path: []tape.Step, demand: ^tape.Demand) -> (got: [dynamic]$G, end: tape.Error), free_got: proc(got: [dynamic]G)) -> (read: int) {
	dups := f.dups if opts.dups == .Default else opts.dups
	r := tape.Reader{doc, nil}
	reached := make([dynamic][]tape.Step, context.temp_allocator)
	Reach :: struct {
		path: []tape.Step,
		at:   tape.Node_Index,
	}
	todo := make([dynamic]Reach, context.temp_allocator)
	append(&todo, Reach{nil, tape.ROOT})
	for i := 0; i < len(todo) && len(todo) < 40; i += 1 {
		from := todo[i]
		if len(from.path) == 3 {
			continue
		}
		c, p, _ := tape.children(r, from.at, context.temp_allocator)
		if p != .Found {
			continue
		}
		seen := make([dynamic]string, context.temp_allocator)
		for place := 0; ; place += 1 {
			key, value, vp := tape.next_child(r, &c, .Group)
			if vp != .Found {
				break
			}
			step: tape.Step = tape.Index(place)
			if named, keyed := member_key(doc, c, key); keyed {
				text := token_text(doc, named)
				if slice.contains(seen[:], text) {
					continue
				}
				append(&seen, text)
				step = tape.Name(text)
			}
			path := slice.concatenate([][]tape.Step{from.path, {step}}, context.temp_allocator)
			append(&todo, Reach{path, value})
		}
	}
	for x in todo[1:] {
		append(&reached, x.path)
	}
	append(&reached, []tape.Step{tape.Name("zz_missing")}, []tape.Step{tape.Index(1 << 20)})
	if doc.nodes[tape.ROOT].kind <= .Plain {
		append(&reached, []tape.Step{})
	}
	// The records the policy gives at `path`, in order, and how they end.
	Want :: struct {
		children: [dynamic][2]tape.Node_Index, // each record's key, `NO_NODE` in an array, and value
		end:      tape.Error,
		given:    bool,
		pending:  bool,
		done:     bool,
	}
	visit :: proc(r: tape.Reader, f: ^tape.Format, src: []u8, at: tape.Node_Index, path: []tape.Step, framing: tape.Framing, dups: tape.Duplicates, w: ^Want) {
		doc := r.doc
		kind := doc.nodes[at].kind
		if len(path) == 0 {
			if kind != (.Array if framing == .Elements else .Object) {
				if dups == .Last {
					w.pending = true
				} else {
					w.end, w.done = tape.Bad_Option{"framing"}, true
				}
				return
			}
			c, _, _ := tape.children(r, at, context.temp_allocator)
			for {
				key, value, vp := tape.next_child(r, &c, .Group)
				if vp != .Found {
					break
				}
				append(&w.children, [2]tape.Node_Index{key, value})
				w.given = true
			}
			return
		}
		#partial switch s in path[0] {
		case tape.Index:
			if kind != .Array {
				return
			}
			c, _, _ := tape.children(r, at, context.temp_allocator)
			for place := 0; ; place += 1 {
				_, value, vp := tape.next_child(r, &c, .Group)
				if vp != .Found {
					return
				}
				if place == int(s) {
					w.pending = false
					visit(r, f, src, value, path[1:], framing, dups, w)
					return
				}
			}
		case tape.Name:
			if kind != .Object {
				return
			}
			c, _, _ := tape.children(r, at, context.temp_allocator)
			for {
				key, value, vp := tape.next_child(r, &c, .Group)
				if vp != .Found || w.done {
					return
				}
				named, _ := member_key(doc, c, key)
				if !tape.key_names(f, src, named, string(s)) {
					continue
				}
				if dups == .Last && w.given {
					head := u8(0)
					if f.bounds != nil {
						head, _ = f.bounds(src, named)
					}
					w.end, w.done = tape.Fault{at = named.lo - u64(head), kind = .Duplicate_Key}, true
					return
				}
				w.pending = false
				visit(r, f, src, value, path[1:], framing, dups, w)
				if dups == .First {
					return
				}
			}
		}
	}
	for path in reached {
		for framing in ([]tape.Framing{.Elements, .Members}) {
			got, end := records_of(reads, f, src, opts, framing, path, whole)
			defer free_got(got)
			want := Want{children = make([dynamic][2]tape.Node_Index, context.temp_allocator)}
			visit(r, f, src, tape.ROOT, path, framing, dups, &want)
			if !want.done && want.pending {
				want.end = tape.Bad_Option{"framing"}
			}
			ok := len(got) == len(want.children) && same_refusal(end, want.end)
			if !testing.expectf(t, ok, "%s %v: records at %v %v under %v: %d records ending %v, want %d ending %v", name, f.name, path, framing, dups, len(got), end, len(want.children), want.end) {
				continue
			}
			read += int(len(want.children) > 0)
			for kv, k in want.children {
				g := got[k]
				key, value := kv[0], kv[1]
				node := doc.nodes[value]
				lo, hi := node.lo, node.lo + u64(node.n)
				if node.kind > .Plain {
					if f.close_end != nil {
						hi, _ = f.close_end(doc, value)
					}
				} else if f.bounds != nil {
					head, tail := f.bounds(src, node)
					lo, hi = lo - u64(head), hi + u64(tail)
				}
				for fact in tape.facts_of(doc, value) {
					if fact.kind == .Tag || fact.kind == .Tag_Number {
						lo = min(lo, fact.lo)
					}
				}
				want_doc := strings.builder_make(context.temp_allocator)
				render_node(&want_doc, doc, int(value))
				ok = g.lo == lo && g.hi == hi && render_doc(&g.doc) == strings.to_string(want_doc)
				ok &&= key == tape.NO_NODE || g.key.lo == doc.nodes[key].lo && g.key.n == doc.nodes[key].n
				testing.expectf(t, ok, "%s %v: records at %v %v under %v: record %d %v..%v %s, child %v..%v %s", name, f.name, path, framing, dups, k, g.lo, g.hi, render_doc(&g.doc), lo, hi, strings.to_string(want_doc))
			}
		}
	}
	return
}

// What precedes a record in its own text, in a text whose records take their shape from bytes before them.
Alone_Head :: enum u8 {
	Nothing, // the record's bytes alone
	Text_Before_First, // the bytes before the first record, which hold a table's header
	First_Record, // the first record's line, whose width the others take, for every record past the first
}

// How a record's own text is made from the text its records are read from: its bytes after `head`. With `rows` the own
// text is a list of rows and a read of it reaches the record through its index, so that a read of a record at a path
// answers as the own text at that index and the path does.
Alone :: struct {
	head:    Alone_Head,
	rows:    bool,
	framing: tape.Framing, // the framing the records are read as, `.Lines` for a zero value
}

// `err` with the offset it names moved by `by`, as a record read in place in a text names what the read of its own text
// names in that text.
@(private = "file")
moved_error :: proc(err: tape.Error, by: i64) -> tape.Error {
	#partial switch e in err {
	case tape.Fault:
		f := e
		f.at = u64(i64(f.at) + by)
		return f
	case tape.Exceeded:
		x := e
		if x.kind != .Memory {
			x.at = u64(i64(x.at) + by)
		}
		return x
	}
	return err
}

// Whether the records of `run.src`, read as `how` says whole or in pieces, answer as the reads of each record's own
// text do: the record's verdict is the verdict of its own text, with the fault's offset moved to the record's place, its
// find answer is the own text's answer at `alone.lead` and the path, and its scan document answers the paths as the
// own text's scan does. A text with no record has nothing to compare.
@(private = "file")
records_alone_check :: proc(t: ^testing.T, run: Piece_Run, alone: Alone, how: Records_Read, own_demands: ^[2]tape.Demand, pieces: bool, name: string) -> bool {
	// A validate keeps only the records that do not read, so every record's verdict is a find's with no path, of which
	// the validate's must be those that do not read.
	read := how
	if how.how == .Validate {
		read = {how = .Find}
		if run.opts.dups != .All {
			kept := records_read(run, alone.framing, how, pieces)
			defer records_got_free(&kept)
			validate_keeps_faults(t, run, alone.framing, &kept, nil, name) or_return
		}
	}
	got := records_read(run, alone.framing, read, pieces)
	defer records_got_free(&got)
	if len(got.records) == 0 {
		return true
	}
	for rec, k in got.records {
		head: []u8
		switch alone.head {
		case .Nothing:
		case .Text_Before_First:
			head = run.src[:got.records[0].lo]
		case .First_Record:
			if k > 0 {
				head = slice.concatenate([][]u8{run.src[got.records[0].lo:got.records[0].hi], {'\n'}}, context.temp_allocator)
			}
		}
		text := slice.concatenate([][]u8{head, run.src[rec.lo:rec.hi]}, context.temp_allocator)
		// The own text holds the first record's line before a later record, which is then its row 1.
		row := 1 if alone.head == .First_Record && k > 0 else 0
		own_path := how.path
		if alone.rows {
			own_path = slice.concatenate([][]tape.Step{{tape.Index(row)}, how.path}, context.temp_allocator)
		}
		by := i64(rec.lo) - i64(len(head))
		want: tape.Error
		same := true
		detail: string
		switch how.how {
		case .Validate:
			want = run.reads.validate(run.f, text, run.opts, context.allocator)
		case .Find:
			a, err := run.reads.find(run.f, text, own_path, how.read, run.opts, context.allocator)
			want = err
			if err == nil && rec.err == nil {
				got_answer := got.answers[k]
				same = a.outcome == got_answer.outcome && a.kind == got_answer.kind
				same &&= a.outcome != .Found || string(text[a.lo:a.hi]) == string(run.src[got_answer.lo:got_answer.hi])
				if !same {
					got_span := run.src[got_answer.lo:got_answer.hi] if got_answer.outcome == .Found else nil
					want_span := text[a.lo:a.hi] if a.outcome == .Found else nil
					detail = fmt.tprintf("answer %v %q, own text's %v %q", got_answer, got_span, a, want_span)
				}
			}
		case .Scan:
			d, err := run.reads.scan(run.f, text, &own_demands[row], how.read, run.opts, context.allocator)
			defer tape.destroy(&d)
			want = err
			if err == nil && rec.err == nil {
				got_ans, want_ans := render_answers(&got.docs[k]), render_answers(&d)
				same = want_ans == got_ans
				if !same {
					detail = fmt.tprintf("answers %s, own text's %s", got_ans, want_ans)
				}
			}
		}
		// A read that stops at its answer judges the bytes it reads, so it may stop before a fault that the read of the
		// own text finds in the rest of the record.
		if how.read.stop_early && rec.err == nil && want != nil {
			continue
		}
		if !testing.expectf(t, same_refusal(rec.err, moved_error(want, by)) && same, "%s %v cut %v pieces %v: %v %v %v record %d %q: reads as %v, its own text as %v, %s", name, run.f.name, run.cuts, pieces, how.how, how.path, how.read, k, string(text), rec.err, want, detail) {
			return false
		}
	}
	return true
}

// Whether every record's answers equal the whole-text answers of that record's own text, for the verdict, each of
// `paths` found with and without `stop_early`, and the scan of all of them, whole and read in the windows `run.cuts`
// cut. Returns false after reporting the first record that differs.
records_alone_agree :: proc(t: ^testing.T, run: Piece_Run, alone: Alone, paths: [][]tape.Step, name: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	reads := make([dynamic]Records_Read, context.temp_allocator)
	append(&reads, Records_Read{})
	for path in paths {
		append(&reads, Records_Read{how = .Find, path = path}, Records_Read{how = .Find, path = path, read = {stop_early = true}})
	}
	demand, derr := tape.demand_of(paths, nil, nil, run.f.facts != {})
	defer tape.destroy(&demand)
	own_demands: [2]tape.Demand
	defer for &d in own_demands {
		tape.destroy(&d)
	}
	oerr: runtime.Allocator_Error
	for &d, row in own_demands {
		own_paths := make([][]tape.Step, len(paths), context.temp_allocator)
		for path, i in paths {
			own_paths[i] = path
			if alone.rows {
				own_paths[i] = slice.concatenate([][]tape.Step{{tape.Index(row)}, path}, context.temp_allocator)
			}
		}
		err: runtime.Allocator_Error
		d, err = tape.demand_of(own_paths, nil, nil, run.f.facts != {})
		if err != nil && oerr == nil {
			oerr = err
		}
	}
	if derr == nil && oerr == nil {
		append(&reads, Records_Read{how = .Scan, demand = &demand}, Records_Read{how = .Scan, demand = &demand, read = {stop_early = true}})
	}
	cut := run
	cut.cuts = slice.clone(run.cuts, context.temp_allocator)
	for &at in cut.cuts {
		at = min(at, len(run.src))
	}
	for how in reads {
		for pieces in ([]bool{false, true}) {
			if !records_alone_check(t, cut, alone, how, &own_demands, pieces, name) {
				return false
			}
		}
	}
	return true
}
