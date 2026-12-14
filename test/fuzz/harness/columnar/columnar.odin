package fuzz_columnar

import "base:runtime"
import "core:c"
import "core:strings"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/arrow"
import "stury:formats/json"
import "stury:formats/parquet"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/write"

// Engine-free harness: Apache Parquet & Apache Arrow IPC File/Stream —
// validate/build/inspect/count_rows parity, column-pruned `scan` & `scan_filtered` / `find`,
// framed `records_open`/`records_validate`/`records_scan`, and semantic write round-trip diff.

@(private = "file")
doc_root_len :: proc(doc: ^tape.Document, alloc: runtime.Allocator) -> (n: int, ok: bool) {
	r := tape.Reader{doc = doc}
	root_idx, rpres := tape.root(r)
	if rpres != .Found {
		return 0, false
	}
	cnt, pres, lerr := tape.length(r, root_idx, alloc)
	return cnt, lerr == nil && pres == .Found
}

// Extracts the first column name from row 0 of a tabular array-of-objects document.
@(private = "file")
first_col_name :: proc(doc: ^tape.Document, alloc: runtime.Allocator) -> (name: string, ok: bool) {
	r := tape.Reader{doc = doc}
	root_idx, rpres := tape.root(r)
	if rpres != .Found || int(root_idx) >= len(doc.nodes) || doc.nodes[root_idx].kind != .Array {
		return "", false
	}
	row0, epres := tape.element(r, root_idx, 0)
	if epres != .Found || row0 == tape.NO_NODE || int(row0) >= len(doc.nodes) || doc.nodes[row0].kind != .Object {
		return "", false
	}
	ch, cpres, cerr := tape.children(r, row0, alloc)
	if cerr != nil || cpres != .Found {
		return "", false
	}
	defer tape.destroy_children(&ch)
	kn, _, np := tape.next_child(r, &ch)
	if np != .Found {
		return "", false
	}
	ktok := tape.cell_key(r, ch) if kn == tape.NO_NODE else doc.nodes[kn]
	ks, kbuf, st := tape.decode_text(doc, ktok, nil, alloc)
	if st != .Ok {
		return "", false
	}
	cloned, kerr := strings.clone(ks, alloc)
	if kbuf != nil {
		delete(kbuf, alloc)
	}
	if kerr != nil {
		return "", false
	}
	return cloned, true
}

@(private = "file")
check_scan_vs_query :: proc(sdoc, doc: ^tape.Document, dem: ^tape.Demand, label: string, alloc: runtime.Allocator) {
	qdoc, qerr := build.query(tape.Reader{doc = doc}, dem, {}, alloc)
	if qerr != nil {
		return
	}
	defer tape.destroy(&qdoc)
	a1, p1, ok1 := tape.answer(tape.Reader{doc = sdoc}, 0, 0)
	a2, p2, ok2 := tape.answer(tape.Reader{doc = &qdoc}, 0, 0)
	if ok1 == ok2 && p1 == .Found && p2 == .Found && int(a1) < len(sdoc.nodes) && int(a2) < len(qdoc.nodes) {
		if sdoc.nodes[a1].kind != qdoc.nodes[a2].kind {
			fc.fuzz_abort("%s: scan vs build.query kind mismatch (%v vs %v)", label, sdoc.nodes[a1].kind, qdoc.nodes[a2].kind)
		}
	}
}

@(private = "file")
check_parquet_deep :: proc(src: []u8, doc: ^tape.Document, flags: u8, opts: tape.Options, alloc: runtime.Allocator) {
	col, has_col := first_col_name(doc, alloc)
	defer if has_col {
		delete(col, alloc)
	}
	if has_col {
		steps := [2]tape.Step{tape.All{}, tape.Name(col)}
		paths := [1][]tape.Step{steps[:]}
		dem, derr := tape.demand_of(paths[:], allocator = alloc)
		if derr == nil {
			defer tape.destroy_demand(&dem)
			if sdoc, serr := parquet.scan(src, &dem, .Parquet, {}, opts, alloc); serr == nil {
				defer tape.destroy(&sdoc)
				check_scan_vs_query(&sdoc, doc, &dem, "parquet", alloc)
			}

			// RowGroup statistics pushdown (`scan_filtered`).
			ops := [3]parquet.Stat_Op{.Ge, .Eq, .Lt}
			preds := [1]parquet.Stat_Pred{{column = col, op = ops[(flags >> 2) % 3], value = i64(i8(flags))}}
			flt := parquet.Stat_Filter{preds = preds[:], filter_rows = (flags & 0x20) != 0}
			stats: parquet.Scan_Stats
			if fdoc, ferr := parquet.scan_filtered(src, &dem, &flt, .Parquet, {}, opts, &stats, alloc); ferr == nil {
				tape.destroy(&fdoc)
			}
		}
	}

	// Framed records validation & scan.
	rec := parquet.records_open(src, .Elements, .Parquet, opts)
	defer tape.destroy_records(&rec)
	if (flags & 0x08) != 0 {
		out_r: [8]tape.Record
		_ = parquet.records_validate(&rec, out_r[:], alloc)
	} else {
		out_r: [4]tape.Record
		out_d: [4]tape.Document
		_ = parquet.records_scan(&rec, nil, out_r[:], out_d[:], {}, alloc)
	}
}

@(private = "file")
check_arrow_deep :: proc(src: []u8, spec: arrow.Spec, doc: ^tape.Document, flags: u8, opts: tape.Options, alloc: runtime.Allocator) {
	col, has_col := first_col_name(doc, alloc)
	defer if has_col {
		delete(col, alloc)
	}
	if has_col {
		// Column-pruned `scan`.
		steps := [2]tape.Step{tape.All{}, tape.Name(col)}
		paths := [1][]tape.Step{steps[:]}
		if dem, derr := tape.demand_of(paths[:], allocator = alloc); derr == nil {
			defer tape.destroy_demand(&dem)
			if sdoc, serr := arrow.scan(src, &dem, spec, {}, opts, alloc); serr == nil {
				defer tape.destroy(&sdoc)
				check_scan_vs_query(&sdoc, doc, &dem, "arrow", alloc)
			}
		}
		// Random-access zero-copy `find`.
		fsteps := [2]tape.Step{tape.Index(0), tape.Name(col)}
		if ans, ferr := arrow.find(src, fsteps[:], spec, {}, opts, alloc); ferr == nil {
			if ans.outcome == .Found {
				r := tape.Reader{doc = doc}
				if root_idx, rp := tape.root(r); rp == .Found {
					if row0, ep := tape.element(r, root_idx, 0); ep == .Found && row0 != tape.NO_NODE {
						if val_idx, mp := tape.member(r, row0, col); mp == .Found {
							if int(val_idx) < len(doc.nodes) && ans.kind != doc.nodes[val_idx].kind {
								fc.fuzz_abort("arrow.find kind=%v != build kind=%v", ans.kind, doc.nodes[val_idx].kind)
							}
						}
					}
				}
			}
		}
	}

	// Framed records.
	rec := arrow.records_open(src, .Elements, spec, opts)
	defer tape.destroy_records(&rec)
	if (flags & 0x08) != 0 {
		out_r: [8]tape.Record
		_ = arrow.records_validate(&rec, out_r[:], alloc)
	} else {
		out_r: [4]tape.Record
		out_d: [4]tape.Document
		_ = arrow.records_scan(&rec, nil, out_r[:], out_d[:], {}, alloc)
	}
}

@(private = "file")
Columnar_Hooks :: struct {
	validate:   proc(src: []u8, spec_id: u8, opts: tape.Options, alloc: runtime.Allocator) -> tape.Error,
	build:      proc(src: []u8, spec_id: u8, opts: tape.Options, alloc: runtime.Allocator) -> (tape.Document, tape.Error),
	inspect:    proc(src: []u8, opts: tape.Options, alloc: runtime.Allocator),
	count_rows: proc(src: []u8, spec_id: u8, opts: tape.Options, alloc: runtime.Allocator) -> (u64, tape.Error),
	write_enc:  proc(doc: ^tape.Document, spec_id: u8, wflags: u8, alloc: runtime.Allocator) -> ([]u8, write.Error),
	deep:       proc(src: []u8, spec_id: u8, doc: ^tape.Document, flags: u8, opts: tape.Options, alloc: runtime.Allocator),
}

@(private = "file")
fuzz_columnar_common :: proc(
	cur: ^fc.Cursor,
	spec_id: u8,
	hooks: Columnar_Hooks,
	label: string,
	alloc: runtime.Allocator,
) {
	if fc.cursor_remaining(cur) < 2 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	wflags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	if len(src) > 65536 {
		return
	}

	opts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}
	reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}

	if (flags & 0x01) == 1 {
		// Tabular JSON -> columnar encode -> validate + build + count_rows + deep scan/records + idempotent value-diff.
		jdoc, jerr := json.build(src, .Json, opts, alloc)
		if jerr != nil {
			return
		}
		defer tape.destroy(&jdoc)

		out, werr := hooks.write_enc(&jdoc, spec_id, wflags, alloc)
		if werr != nil {
			return
		}
		defer delete(out, alloc)

		if rv := hooks.validate(out, spec_id, reopts, alloc); fc.is_syntax_err(rv) {
			fc.fuzz_abort("%s: encoded output failed validate: %v", label, rv)
		}
		cdoc, cerr := hooks.build(out, spec_id, reopts, alloc)
		if cerr != nil {
			if fc.is_syntax_err(cerr) {
				fc.fuzz_abort("%s: encoded output failed build: %v", label, cerr)
			}
			return
		}
		defer tape.destroy(&cdoc)
		if cnt, rerr := hooks.count_rows(out, spec_id, reopts, alloc); rerr == nil {
			if n_rows, lok := doc_root_len(&cdoc, alloc); lok && int(cnt) != n_rows {
				fc.fuzz_abort("%s: count_rows=%d != build len=%d", label, cnt, n_rows)
			}
		}
		hooks.deep(out, spec_id, &cdoc, flags, reopts, alloc)

		// Canonical columnar write -> build semantic value-diff oracle (catches silent cell corruption).
		if out2, werr2 := hooks.write_enc(&cdoc, spec_id, wflags, alloc); werr2 == nil {
			defer delete(out2, alloc)
			if cdoc2, cerr2 := hooks.build(out2, spec_id, reopts, alloc); cerr2 == nil {
				defer tape.destroy(&cdoc2)
				chk.check_roundtrip_diff(&cdoc, &cdoc2, label, alloc)
			} else if fc.is_syntax_err(cerr2) {
				fc.fuzz_abort("%s: re-encoded output failed build: %v", label, cerr2)
			}
		}
		return
	}

	// Raw binary columnar bytes.
	verr := hooks.validate(src, spec_id, opts, alloc)
	if verr == nil || (flags & 0x04) != 0 {
		hooks.inspect(src, opts, alloc)
	}

	doc, berr := hooks.build(src, spec_id, opts, alloc)
	defer if berr == nil {
		tape.destroy(&doc)
	}
	if fc.syntax_mismatch(verr, berr) {
		fc.fuzz_abort("%s: validate=%v vs build=%v parity mismatch", label, verr, berr)
	}
	if berr != nil {
		return
	}
	if cnt, cerr := hooks.count_rows(src, spec_id, opts, alloc); cerr == nil {
		if n_rows, lok := doc_root_len(&doc, alloc); lok && int(cnt) != n_rows {
			fc.fuzz_abort("%s: count_rows=%d != root len=%d", label, cnt, n_rows)
		}
	}
	hooks.deep(src, spec_id, &doc, flags, opts, alloc)

	if out, werr := hooks.write_enc(&doc, spec_id, wflags, alloc); werr == nil {
		defer delete(out, alloc)
		if rv := hooks.validate(out, spec_id, reopts, alloc); fc.is_syntax_err(rv) {
			fc.fuzz_abort("%s: written output failed validate: %v", label, rv)
		}
	}
}

// ---- Parquet ----

@(export)
stury_fuzz_parquet :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "parquet", run_parquet)
}

@(private = "file")
run_parquet :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	hooks := Columnar_Hooks{
		validate = proc(src: []u8, _: u8, opts: tape.Options, alloc: runtime.Allocator) -> tape.Error {
			return parquet.validate(src, .Parquet, opts, alloc)
		},
		build = proc(src: []u8, _: u8, opts: tape.Options, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
			return parquet.build(src, .Parquet, opts, alloc)
		},
		inspect = proc(src: []u8, opts: tape.Options, alloc: runtime.Allocator) {
			if info, ierr := parquet.inspect(src, opts, alloc); ierr == nil {
				parquet.inspect_destroy(&info)
			}
		},
		count_rows = proc(src: []u8, _: u8, opts: tape.Options, alloc: runtime.Allocator) -> (u64, tape.Error) {
			return parquet.count_rows(src, .Parquet, opts, alloc)
		},
		write_enc = proc(doc: ^tape.Document, _: u8, wflags: u8, alloc: runtime.Allocator) -> ([]u8, write.Error) {
			codecs := [5]parquet.Compression_Codec{.Uncompressed, .Snappy, .Gzip, .Lz4_Raw, .Zstd}
			rg_sizes := [4]int{0, 1, 2, 4}
			enc := parquet.Encode_Options{
				codec          = codecs[wflags % 5],
				use_dictionary = (wflags & 0x08) != 0,
				use_delta      = (wflags & 0x10) != 0,
				row_group_rows = rg_sizes[(wflags >> 5) & 0x03],
			}
			wopts := write.Options{sort_keys = (wflags & 0x80) != 0}
			out, _, err := parquet.write(doc, .Parquet, wopts, enc, alloc)
			return out, err
		},
		deep = proc(src: []u8, _: u8, doc: ^tape.Document, flags: u8, opts: tape.Options, alloc: runtime.Allocator) {
			check_parquet_deep(src, doc, flags, opts, alloc)
		},
	}
	fuzz_columnar_common(cur, 0, hooks, "parquet", alloc)
}

// ---- Arrow IPC File & Stream ----

@(export)
stury_fuzz_arrow :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "arrow", run_arrow)
}

@(private = "file")
run_arrow :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	spec_id := u8((cur.data[cur.pos] >> 1) & 1)
	hooks := Columnar_Hooks{
		validate = proc(src: []u8, sid: u8, opts: tape.Options, alloc: runtime.Allocator) -> tape.Error {
			return arrow.validate(src, arrow.Spec.Stream if sid != 0 else arrow.Spec.File, opts, alloc)
		},
		build = proc(src: []u8, sid: u8, opts: tape.Options, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
			return arrow.build(src, arrow.Spec.Stream if sid != 0 else arrow.Spec.File, opts, alloc)
		},
		inspect = proc(src: []u8, opts: tape.Options, alloc: runtime.Allocator) {
			if info, ierr := arrow.inspect(src, opts, alloc); ierr == nil {
				arrow.inspect_destroy(&info)
			}
		},
		count_rows = proc(src: []u8, sid: u8, opts: tape.Options, alloc: runtime.Allocator) -> (u64, tape.Error) {
			return arrow.count_rows(src, arrow.Spec.Stream if sid != 0 else arrow.Spec.File, opts, alloc)
		},
		write_enc = proc(doc: ^tape.Document, sid: u8, wflags: u8, alloc: runtime.Allocator) -> ([]u8, write.Error) {
			codecs := [3]arrow.Compression_Codec{.None, .LZ4_Frame, .Zstd}
			batch_sizes := [4]int{0, 1, 2, 4}
			enc := arrow.Encode_Options{
				compression = codecs[wflags % 3],
				batch_rows  = batch_sizes[(wflags >> 3) & 0x03],
			}
			wopts := write.Options{sort_keys = (wflags & 0x80) != 0}
			spec := arrow.Spec.Stream if sid != 0 else arrow.Spec.File
			out, _, err := arrow.write(doc, spec, wopts, enc, alloc)
			return out, err
		},
		deep = proc(src: []u8, sid: u8, doc: ^tape.Document, flags: u8, opts: tape.Options, alloc: runtime.Allocator) {
			check_arrow_deep(src, arrow.Spec.Stream if sid != 0 else arrow.Spec.File, doc, flags, opts, alloc)
		},
	}
	fuzz_columnar_common(cur, spec_id, hooks, "arrow", alloc)
}
