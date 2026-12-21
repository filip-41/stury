// Record-stream laws: binary records agreement, piece-by-piece record framing, and standalone record parity.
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
// `records_validate`, `records_next`, and `records_scan` against `reads.build`.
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
	for {
		n := tape.records_next(r, out[:])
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
		fout: [1]tape.Record
		k := 0
		for tape.records_next(fr, fout[:]) == 1 {
			testing.expectf(t, k < len(spans) && fout[0].lo == spans[k][0] && fout[0].hi == spans[k][1], "next record %d: %v", k, fout[0], loc = loc)
			k += 1
		}
		testing.expectf(t, k == len(spans) && same_refusal(fr.err, r.err), "next: %d records, %v", k, fr.err, loc = loc)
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

// How a records law reads each record: judged, framed, or with the document of `demand`.
@(private)
Records_Read :: struct {
	how:    enum u8 {
		Validate,
		Next,
		Scan,
	},
	demand: ^tape.Demand,
	read:   tape.Read_Options,
}

// What a read of a text's records gave: each record, the document of each, and why the records ended.
@(private)
Records_Got :: struct {
	records: [dynamic]tape.Record,
	docs:    [dynamic]tape.Document,
	err:     tape.Error,
}

@(private = "file")
records_got_reset :: proc(g: ^Records_Got) {
	records_got_free(g)
	g^ = {}
}

@(private)
records_got_free :: proc(g: ^Records_Got) {
	for &d in g.docs {
		tape.destroy(&d)
	}
	delete(g.records)
	delete(g.docs)
}

// The records of a batch, fewer than a text holds so that a window ends between batches.
@(private = "file")
RECORDS_BATCH :: 3

// Reads the next batch of records of `r` as `how` says into `got`, and returns how many it read.
@(private)
records_batch :: proc(r: ^tape.Records, how: Records_Read, got: ^Records_Got) -> int {
	out: [RECORDS_BATCH]tape.Record
	n: int
	switch how.how {
	case .Validate:
		n = tape.records_validate(r, out[:])
	case .Next:
		n = tape.records_next(r, out[:])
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
// at a time via `feed`.
@(private = "file")
records_read_into :: proc(run: Piece_Run, framing: tape.Framing, how: Records_Read, pieces: bool, got: ^Records_Got, at: []tape.Step = nil) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if !pieces {
		r, e := run.reads.records(run.f, run.src, framing, run.opts, at, context.allocator)
		if e != nil {
			got.err = e
			return
		}
		defer tape.destroy_records(r)
		for records_batch(r, how, got) == RECORDS_BATCH {}
		got.err = r.err
		return
	}
	State :: struct {
		r:       ^tape.Records,
		framing: tape.Framing,
		how:     Records_Read,
		got:     ^Records_Got,
		at:      []tape.Step,
		err:     tape.Error,
	}
	state := State{framing = framing, how = how, got = got, at = at}
	saved_user := context.user_ptr
	context.user_ptr = &state
	defer context.user_ptr = saved_user
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	win_alloc := window_allocator()
	last := feed(run, &p, proc(window: []u8, r: Piece_Run, opts: tape.Options) -> bool {
		st := (^State)(context.user_ptr)
		if st.r == nil {
			rec, e := r.reads.records(r.f, window, st.framing, opts, st.at, context.allocator)
			if e != nil {
				st.err = e
				return false
			}
			st.r = rec
		} else if err := tape.records_window(st.r, window); err != nil {
			st.err = err
			return false
		}
		for records_batch(st.r, st.how, st.got) == RECORDS_BATCH {}
		return true
	}, win_alloc)
	defer delete(last, win_alloc)
	if state.r != nil {
		got.err = state.err if state.err != nil else state.r.err
		tape.destroy_records(state.r)
	} else {
		got.err = state.err
	}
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

// Whether the records of `base.src` framed as `framing`, those of the container `at` reaches, read a window at a time
// across every cut schedule in `cuts_list` are the whole text's, with the same answers and documents: judged, with
// each path's answer and with the documents of `demand`, nil when the paths make none. The framing of the windows reads
// no byte twice, and the whole-text baseline and `validate_keeps_faults` run once per `(framing, at, how)`.
records_pieces_agree_cuts :: proc(t: ^testing.T, base: Piece_Run, cuts_list: [][]int, framing: tape.Framing, paths: [][]tape.Step, demand: ^tape.Demand, name: string, at: []tape.Step = nil) -> bool {
	if len(cuts_list) == 0 {
		return true
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	unique_cuts := dedup_cuts(cuts_list)
	_ = paths
	reads := make([dynamic]Records_Read, context.temp_allocator)
	append(&reads, Records_Read{how = .Validate}, Records_Read{how = .Next})
	if demand != nil {
		append(&reads, Records_Read{how = .Scan, demand = demand}, Records_Read{how = .Scan, demand = demand, read = {stop_early = true}})
	}
	got: Records_Got
	defer records_got_free(&got)
	val_kept: Records_Got
	defer records_got_free(&val_kept)
	for how in reads {
		whole := records_read(base, framing, how, false, at)
		defer records_got_free(&whole)
		if how.how == .Validate {
			val_kept.err = whole.err
			resize(&val_kept.records, len(whole.records))
			copy(val_kept.records[:], whole.records[:])
		} else if how.how == .Next {
			validate_keeps_faults_against(t, base, framing, &val_kept, &whole, at, name) or_return
		}
		for cuts in unique_cuts {
			records_got_reset(&got)
			run := base
			run.cuts = cuts
			records_read_into(run, framing, how, true, &got, at)
			ok := got.err == whole.err && len(got.records) == len(whole.records)
			for k := 0; ok && k < len(got.records); k += 1 {
				a, b := got.records[k], whole.records[k]
				ok = a.lo == b.lo && a.hi == b.hi && a.err == b.err && a.key == b.key
				ok = ok && (how.how != .Scan || same_documents(got.docs[k], whole.docs[k]))
			}
			if !ok {
				testing.expectf(t, false, "%s %v cut %v: records %v at %v %v: %v records, %v, whole %v records, %v", name, run.f.name, run.cuts, framing, at, how.how, len(got.records), got.err, len(whole.records), whole.err)
				return false
			}
		}
	}
	return true
}

// Whether the records a validate kept, those that do not read, are the records of `records_next` whose error is
// set, in order and ending alike.
@(private = "file")
validate_keeps_faults :: proc(t: ^testing.T, run: Piece_Run, framing: tape.Framing, kept: ^Records_Got, at: []tape.Step, name: string) -> bool {
	every := records_read(run, framing, {how = .Next}, false, at)
	defer records_got_free(&every)
	return validate_keeps_faults_against(t, run, framing, kept, &every, at, name)
}

@(private = "file")
validate_keeps_faults_against :: proc(t: ^testing.T, run: Piece_Run, framing: tape.Framing, kept, every: ^Records_Got, at: []tape.Step, name: string) -> bool {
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
	if !ok {
		testing.expectf(t, false, "%s %v: validate under %v at %v keeps %v records ending %v, a find's faulting records are %v ending %v", name, run.f.name, framing, at, len(kept.records), kept.err, len(bad), every.err)
		return false
	}
	return true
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
	// A validate keeps only the records that do not read, so every record's verdict is `records_next`'s, of which
	// the validate's must be those that do not read.
	read := how
	if how.how == .Validate {
		read = {how = .Next}
		kept := records_read(run, alone.framing, how, pieces)
		defer records_got_free(&kept)
		validate_keeps_faults(t, run, alone.framing, &kept, nil, name) or_return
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
		by := i64(rec.lo) - i64(len(head))
		want: tape.Error
		same := true
		detail: string
		switch how.how {
		case .Validate, .Next:
			want = run.reads.validate(run.f, text, run.opts, context.allocator)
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
		if alone.head == .First_Record && k > 0 && got.records[0].err != nil {
			continue
		}
		if !testing.expectf(t, same_refusal(rec.err, moved_error(want, by)) && same, "%s %v cut %v pieces %v: %v %v record %d %q: reads as %v, its own text as %v, %s", name, run.f.name, run.cuts, pieces, how.how, how.read, k, string(text), rec.err, want, detail) {
			return false
		}
	}
	return true
}

// Whether every record's answers equal the whole-text answers of that record's own text, for the verdict and the scan
// of all of `paths`, whole and read in the windows `run.cuts` cut. Returns false after reporting the first record that
// differs.
records_alone_agree :: proc(t: ^testing.T, run: Piece_Run, alone: Alone, paths: [][]tape.Step, name: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	reads := make([dynamic]Records_Read, context.temp_allocator)
	append(&reads, Records_Read{how = .Validate})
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

@(private = "file")
records_parallel_open :: proc(
	t: ^testing.T,
	reads: ^tape.Reads,
	f: ^tape.Format,
	src: []u8,
	framing: tape.Framing,
	runner: ^tape.Runner,
	opts: tape.Options,
	label: string,
	loc: runtime.Source_Code_Location,
) -> (rs, rp: ^tape.Records, err: tape.Error, ok: bool) {
	par_opts := opts
	par_opts.runner = runner
	ser, per: runtime.Allocator_Error
	rs, ser = reads.records(f, src, framing, opts, nil, context.allocator)
	rp, per = reads.records(f, src, framing, par_opts, nil, context.allocator)
	if !testing.expectf(t, ser == nil && per == nil, "%s open: s=%v p=%v", label, ser, per, loc = loc) {
		if rs != nil { tape.destroy_records(rs) }
		if rp != nil { tape.destroy_records(rp) }
		return nil, nil, ser if ser != nil else per, false
	}
	return rs, rp, nil, true
}

// Serial-vs-parallel parity check for `records_validate` across batches (including `index`, `pos`, `err`, `at`, and `max_bytes`).
records_parallel_validate_agree :: proc(
	t: ^testing.T,
	reads: ^tape.Reads,
	f: ^tape.Format,
	src: []u8,
	framing: tape.Framing,
	runner: ^tape.Runner,
	opts := tape.Options{},
	max_bytes := u64(0),
	batch_size := 64,
	label := "",
	loc := #caller_location,
) -> (index: u64, err: tape.Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	rs, rp, oerr, ok := records_parallel_open(t, reads, f, src, framing, runner, opts, label, loc)
	if !ok {
		return 0, oerr
	}
	defer tape.destroy_records(rs)
	defer tape.destroy_records(rp)
	rs.max_bytes, rp.max_bytes = max_bytes, max_bytes
	out_s := make([]tape.Record, batch_size, context.temp_allocator)
	out_p := make([]tape.Record, batch_size, context.temp_allocator)
	for {
		ns := tape.records_validate(rs, out_s)
		np := tape.records_validate(rp, out_p)
		testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err && rs.at == rp.at,
			"%s validate: serial=(%d idx=%d pos=%d err=%v) par=(%d idx=%d pos=%d err=%v)",
			label, ns, rs.index, rs.pos, rs.err, np, rp.index, rp.pos, rp.err, loc = loc)
		if ns != np {
			break
		}
		for i in 0 ..< ns {
			testing.expectf(t, out_s[i] == out_p[i], "%s validate[%d] mismatch", label, i, loc = loc)
		}
		if ns < batch_size {
			break
		}
	}
	return rs.index, rs.err
}

// Serial-vs-parallel parity check for `records_next` across batched calls.
records_parallel_next_agree :: proc(
	t: ^testing.T,
	reads: ^tape.Reads,
	f: ^tape.Format,
	src: []u8,
	framing: tape.Framing,
	runner: ^tape.Runner,
	batch_size := 256,
	label := "",
	opts := tape.Options{},
	loc := #caller_location,
) -> (total: int) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	rs, rp, _, ok := records_parallel_open(t, reads, f, src, framing, runner, opts, label, loc)
	if !ok {
		return 0
	}
	defer tape.destroy_records(rs)
	defer tape.destroy_records(rp)
	out_s := make([]tape.Record, batch_size, context.temp_allocator)
	out_p := make([]tape.Record, batch_size, context.temp_allocator)
	for {
		ns := tape.records_next(rs, out_s)
		np := tape.records_next(rp, out_p)
		testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err,
			"%s next: serial=(%d idx=%d pos=%d err=%v) par=(%d idx=%d pos=%d err=%v)",
			label, ns, rs.index, rs.pos, rs.err, np, rp.index, rp.pos, rp.err, loc = loc)
		if ns != np {
			break
		}
		for i in 0 ..< ns {
			testing.expectf(t, out_s[i] == out_p[i], "%s next[%d] mismatch", label, i, loc = loc)
		}
		total += ns
		if ns < batch_size {
			break
		}
	}
	return total
}

// Serial-vs-parallel parity check for `records_scan` across batched calls.
records_parallel_scan_agree :: proc(
	t: ^testing.T,
	reads: ^tape.Reads,
	f: ^tape.Format,
	src: []u8,
	framing: tape.Framing,
	demand: ^tape.Demand,
	runner: ^tape.Runner,
	batch_size := 256,
	label := "",
	opts := tape.Options{},
	read := tape.Read_Options{},
	loc := #caller_location,
) -> (total: int) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	rs, rp, _, ok := records_parallel_open(t, reads, f, src, framing, runner, opts, label, loc)
	if !ok {
		return 0
	}
	defer tape.destroy_records(rs)
	defer tape.destroy_records(rp)
	out_s := make([]tape.Record, batch_size, context.temp_allocator)
	out_p := make([]tape.Record, batch_size, context.temp_allocator)
	doc_s := make([]tape.Document, batch_size, context.temp_allocator)
	doc_p := make([]tape.Document, batch_size, context.temp_allocator)
	for {
		ns := tape.records_scan(rs, demand, out_s, doc_s, read)
		np := tape.records_scan(rp, demand, out_p, doc_p, read)
		testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err,
			"%s scan: serial=(%d idx=%d pos=%d err=%v) par=(%d idx=%d pos=%d err=%v)",
			label, ns, rs.index, rs.pos, rs.err, np, rp.index, rp.pos, rp.err, loc = loc)
		if ns != np {
			break
		}
		for i in 0 ..< ns {
			testing.expectf(t, out_s[i] == out_p[i] && same_documents(doc_s[i], doc_p[i]),
				"%s scan[%d] mismatch: s=(%d close=%d) p=(%d close=%d)",
				label, i, len(doc_s[i].nodes), doc_s[i].root_close, len(doc_p[i].nodes), doc_p[i].root_close, loc = loc)
		}
		total += ns
		if ns < batch_size {
			break
		}
	}
	return total
}
