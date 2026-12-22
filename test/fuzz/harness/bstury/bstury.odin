package fuzz_bstury

import "base:runtime"
import "core:c"
import "core:strings"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/bstury"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Layer 1 harness: native `.bstury` binary container —
// hostile wire bytes (`peek`, `validate`, `build`, `load_document`, `load_documents`, `scan`, `records_*`)
// plus valid JSON/CSV -> `save_document`/`save_documents` -> `validate`/`load_document`/`scan`/`records_*` round-trips.

@(private = "file")
first_path_step :: proc(doc: ^tape.Document, alloc: runtime.Allocator) -> (step: tape.Step, owned: string, ok: bool) {
	r := tape.Reader{doc = doc}
	root_idx, rpres := tape.root(r)
	if rpres != .Found || uint(root_idx) >= uint(len(doc.nodes)) {
		return {}, "", false
	}
	kind := doc.nodes[root_idx].kind
	if kind == .Array {
		if el, ep := tape.element(r, root_idx, 0); ep == .Found && el != tape.NO_NODE {
			return tape.Index(0), "", true
		}
		return {}, "", false
	}
	if kind != .Object {
		return {}, "", false
	}
	ch, cpres, cerr := tape.children(r, root_idx, alloc)
	if cerr != nil || cpres != .Found {
		return {}, "", false
	}
	defer tape.destroy_children(&ch)
	kn, _, np := tape.next_child(r, &ch)
	if np != .Found {
		return {}, "", false
	}
	ktok := tape.cell_key(r, ch) if kn == tape.NO_NODE else doc.nodes[kn]
	ks, kbuf, st := tape.decode_text(doc, ktok, nil, alloc)
	if st != .Ok {
		return {}, "", false
	}
	cloned, kerr := strings.clone(ks, alloc)
	if kbuf != nil {
		delete(kbuf, alloc)
	}
	if kerr != nil {
		return {}, "", false
	}
	return tape.Name(cloned), cloned, true
}

@(private = "file")
check_scan_parity :: proc(src: []u8, doc: ^tape.Document, opts: tape.Options, label: string, alloc: runtime.Allocator) {
	step, owned, ok := first_path_step(doc, alloc)
	if !ok {
		return
	}
	defer if len(owned) > 0 {
		delete(owned, alloc)
	}

	p1 := [1]tape.Step{step}
	paths := [1][]tape.Step{p1[:]}
	dem, derr := tape.demand_of(paths[:], allocator = alloc)
	if derr != nil {
		return
	}
	defer tape.destroy_demand(&dem)

	sdoc, serr := bstury.scan(src, &dem, .Bstury, {}, opts, alloc)
	if serr != nil {
		if fc.is_syntax_err(serr) {
			fc.fuzz_abort("%s: scan syntax error on valid build: %v", label, serr)
		}
		return
	}
	defer tape.destroy(&sdoc)

	qdoc, qerr := build.query(tape.Reader{doc = doc}, &dem, {}, alloc)
	if qerr != nil {
		return
	}
	defer tape.destroy(&qdoc)

	a1, p1_res, ok1 := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
	a2, p2_res, ok2 := tape.answer(tape.Reader{doc = &qdoc}, 0, 0)
	if ok1 != ok2 || p1_res != p2_res {
		fc.fuzz_abort("%s: scan vs build.query answer presence mismatch (%v/%v vs %v/%v)", label, ok1, p1_res, ok2, p2_res)
	}
	if ok1 && p1_res == .Found && uint(a1) < uint(len(sdoc.nodes)) && uint(a2) < uint(len(qdoc.nodes)) {
		if sdoc.nodes[a1].kind != qdoc.nodes[a2].kind {
			fc.fuzz_abort("%s: scan vs build.query kind mismatch (%v vs %v)", label, sdoc.nodes[a1].kind, qdoc.nodes[a2].kind)
		}
	}
}

@(private = "file")
run_records_sweep :: proc(src: []u8, framing: tape.Framing, opts: tape.Options, mode: u8, alloc: runtime.Allocator) {
	rt := bstury.reads(.Bstury)
	rec, rerr := rt.records(bstury.as(.Bstury), src, framing, opts, nil, alloc)
	if rerr != nil || rec == nil {
		return
	}
	defer tape.destroy_records(rec)
	if mode == 0 {
		out_r: [8]tape.Record
		for _ in 0 ..< 8 {
			got := tape.records_validate(rec, out_r[:], alloc)
			if got == 0 {
				break
			}
		}
	} else if mode == 1 {
		out_r: [4]tape.Record
		for _ in 0 ..< 4 {
			got := tape.records_next(rec, out_r[:], alloc)
			if got == 0 {
				break
			}
		}
	} else {
		out_r: [4]tape.Record
		out_d: [4]tape.Document
		for _ in 0 ..< 4 {
			got := tape.records_scan(rec, nil, out_r[:], out_d[:], {}, alloc)
			if got == 0 {
				break
			}
		}
	}
}

@(private = "file")
is_bstr_magic :: proc "contextless" (b: []u8) -> bool {
	return len(b) >= 4 && b[0] == 'B' && b[1] == 'S' && b[2] == 'T' && b[3] == 'R'
}

@(private = "file")
run_roundtrip :: proc(payload: []u8, flags: u8, alloc: runtime.Allocator) {
	if len(payload) == 0 {
		return
	}
	is_csv := (flags & 0x02) != 0
	bopts := tape.Options{budget = {nodes = 4096, depth = 32, memory = 4 * 1024 * 1024}}
	doc: tape.Document
	berr: tape.Error
	if is_csv {
		bopts.format = tape.Dsv_Options{infer = (flags & 0x04) != 0}
		doc, berr = dsv.build(payload, .Csv, bopts, alloc)
	} else {
		doc, berr = json.build(payload, .Json, bopts, alloc)
	}
	if berr != nil {
		return
	}
	defer tape.destroy(&doc)

	save_opts := bstury.Save_Options{
		compression     = .Zstd if (flags & 0x08) != 0 else .None,
		preserve_styles = (flags & 0x10) != 0,
	}
	blob, serr := bstury.save_document(&doc, save_opts, alloc)
	if serr.kind != .None {
		return
	}
	defer delete(blob, alloc)

	if verr := bstury.validate(blob, .Bstury, {}, alloc); verr != nil {
		fc.fuzz_abort("bstury roundtrip: validate failed on freshly saved blob: %v", verr)
	}
	for borrow in ([2]bool{false, true}) {
		ld, lerr := bstury.load_document(blob, {borrow = borrow}, alloc)
		if lerr.kind != .None {
			fc.fuzz_abort("bstury roundtrip: load_document(borrow=%v) failed: %v", borrow, lerr)
		}
		defer bstury.destroy(&ld)
		chk.check_roundtrip_diff(&doc, &ld.document, "bstury-roundtrip", alloc)
	}
	check_scan_parity(blob, &doc, {}, "bstury-roundtrip", alloc)

	docs := [2]tape.Document{doc, doc}
	mblob, mserr := bstury.save_documents(docs[:], save_opts, alloc)
	if mserr.kind != .None {
		return
	}
	defer delete(mblob, alloc)
	if mverr := bstury.validate(mblob, .Bstury, {}, alloc); mverr != nil {
		fc.fuzz_abort("bstury roundtrip: validate failed on multi-doc blob: %v", mverr)
	}
	rec := bstury.records_open(mblob, .Lines, .Bstury)
	defer tape.destroy_records(&rec)
	out_r: [4]tape.Record
	out_d: [4]tape.Document
	got := bstury.records_scan(&rec, nil, out_r[:], out_d[:], {}, alloc)
	if got != 2 || rec.err != nil {
		fc.fuzz_abort("bstury roundtrip: records_scan expected 2 records, got %d err=%v", got, rec.err)
	}
	for i in 0 ..< got {
		chk.check_roundtrip_diff(&doc, &out_d[i], "bstury-records", alloc)
	}
}

@(export)
stury_fuzz_bstury :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "bstury", run_bstury)
}

@(private = "file")
run_bstury :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	flags, fok := fc.cursor_u8(cur)
	if !fok {
		return
	}
	src := fc.cursor_rest(cur)
	if len(src) == 0 {
		return
	}

	if (flags & 0x01) != 0 || !is_bstr_magic(src) {
		run_roundtrip(src, flags, alloc)
		return
	}

	tight := (flags & 0x20) != 0
	opts := tape.Options{
		budget = {
			nodes  = 64 if tight else 8192,
			depth  = 8 if tight else 64,
			memory = 64 * 1024 if tight else 8 * 1024 * 1024,
		},
	}
	lim := bstury.limits_from_budget(opts.budget)

	info, perr := bstury.peek(src, lim)
	verr := bstury.validate(src, .Bstury, opts, alloc)

	if ld, lerr := bstury.load_document(src, {limits = lim, borrow = (flags & 0x02) != 0}, alloc); lerr.kind == .None {
		bstury.destroy(&ld)
	}
	if ldb, lberr := bstury.load_document(src, {limits = lim, borrow = (flags & 0x02) == 0}, alloc); lberr.kind == .None {
		bstury.destroy(&ldb)
	}
	if all, aerr := bstury.load_documents(src, {limits = lim, borrow = (flags & 0x04) != 0}, alloc); aerr.kind == .None {
		bstury.destroy(&all)
	}

	doc, berr := bstury.build(src, .Bstury, opts, alloc)
	if berr == nil {
		defer tape.destroy(&doc)
		if !tight && verr != nil {
			fc.fuzz_abort("bstury: build succeeded but validate failed: %v", verr)
		}
		check_scan_parity(src, &doc, opts, "bstury-raw", alloc)
	} else if !tight && perr.kind == .None && info.doc_count == 1 && verr == nil && fc.is_syntax_err(berr) {
		fc.fuzz_abort("bstury: single-doc validate succeeded but build failed: %v", berr)
	}

	framing := tape.Framing.Elements if (flags & 0x08) != 0 else tape.Framing.Lines
	run_records_sweep(src, framing, opts, (flags >> 4) % 3, alloc)
}
