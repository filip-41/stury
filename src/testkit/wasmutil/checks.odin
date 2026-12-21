// Shared freestanding WebAssembly format-probe check helpers covering `validate`, `build`,
// `find`, `scan`, `write`, `edit`/`commit`, and `records` across all format families.
package wasmutil

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

Validate_Case :: struct($Spec: typeid) {
	src:  []u8,
	spec: Spec,
	ok:   bool,
	opts: tape.Options,
}

// Runs a table of `validate` cases, returning `base_code + i32(i)` for the first failure, or 0.
check_validate :: proc(
	validate_fn: proc([]u8, $Spec, tape.Options, runtime.Allocator) -> tape.Error,
	cases: []Validate_Case(Spec),
	base_code: i32 = 10,
) -> i32 {
	for c, i in cases {
		if (validate_fn(c.src, c.spec, c.opts, context.allocator) == nil) != c.ok {
			return base_code + i32(i)
		}
	}
	return 0
}

// Builds `src` under `spec` and optionally asserts `steps` resolves to `want_int` or `want_text`.
// Error codes: `base_code` (build), `base_code + 1` (path / value).
check_build :: proc(
	build_fn: proc([]u8, $Spec, tape.Options, runtime.Allocator) -> (tape.Document, tape.Error),
	src: []u8, spec: Spec, base_code: i32,
	steps: []tape.Step = nil, want_int: Maybe(u64) = nil, want_text: Maybe(string) = nil,
	opts := tape.Options{},
) -> i32 {
	doc, err := build_fn(src, spec, opts, context.allocator)
	if err != nil {
		return base_code
	}
	defer tape.destroy(&doc)
	if v, ok := want_int.?; ok && !path_int_eq(&doc, v, ..steps) {
		return base_code + 1
	}
	if s, ok := want_text.?; ok && !path_text_eq(&doc, s, ..steps) {
		return base_code + 1
	}
	return 0
}

// Scans a single path and asserts answer `(0, hit)` matches `want_int`, `want_text`, or `.Found`.
// Error codes: `base_code` (demand), `base_code + 1` (scan), `base_code + 2` (answer).
check_scan :: proc(
	scan_fn: proc([]u8, ^tape.Demand, $Spec, tape.Read_Options, tape.Options, runtime.Allocator) -> (tape.Document, tape.Error),
	src: []u8, spec: Spec, steps: []tape.Step, base_code: i32,
	hit := 0, want_int: Maybe(u64) = nil, want_text: Maybe(string) = nil,
	opts := tape.Options{},
) -> i32 {
	dem, derr := demand_for(..steps)
	if derr != nil {
		return base_code
	}
	defer tape.destroy(&dem)
	doc, err := scan_fn(src, &dem, spec, {}, opts, context.allocator)
	if err != nil {
		return base_code + 1
	}
	defer tape.destroy(&doc)
	if v, ok := want_int.?; ok {
		return 0 if answer_int_eq(&doc, 0, hit, v) else base_code + 2
	}
	if s, ok := want_text.?; ok {
		return 0 if answer_text_eq(&doc, 0, hit, s) else base_code + 2
	}
	_, pres, _ := tape.answer(tape.Reader{doc = &doc}, 0, hit)
	return 0 if pres == .Found else base_code + 2
}

Scan_Int_Case :: struct($Spec: typeid) {
	src:  []u8,
	spec: Spec,
	want: u64,
	opts: tape.Options,
}

// Scans a shared path across multiple `(src, spec)` cases, asserting answer `(0, 0)` equals `want`.
// Error codes: `base_code` (demand), `base_code + 1 + i` (scan), `base_code + 1 + len(cases) + i` (answer).
check_scan_ints :: proc(
	scan_fn: proc([]u8, ^tape.Demand, $Spec, tape.Read_Options, tape.Options, runtime.Allocator) -> (tape.Document, tape.Error),
	steps: []tape.Step, cases: []Scan_Int_Case(Spec), base_code: i32,
) -> i32 {
	dem, derr := demand_for(..steps)
	if derr != nil {
		return base_code
	}
	defer tape.destroy(&dem)
	n := i32(len(cases))
	for c, i in cases {
		doc, err := scan_fn(c.src, &dem, c.spec, {}, c.opts, context.allocator)
		if err != nil {
			return base_code + 1 + i32(i)
		}
		defer tape.destroy(&doc)
		if !answer_int_eq(&doc, 0, 0, c.want) {
			return base_code + 1 + n + i32(i)
		}
	}
	return 0
}

// Builds `src` under `in_spec`, writes under `out_spec`, and asserts `want_eq` (default `src` when
// `needles` and `validate_fn` are both unset), every `needles` substring, and optional `validate_fn`.
// Error codes: `base_code` (build), `base_code + 1` (write / drop / match / validate).
check_write :: proc(
	build_fn: proc([]u8, $Spec, tape.Options, runtime.Allocator) -> (tape.Document, tape.Error),
	write_fn: proc(^tape.Document, Spec, ops_write.Options, runtime.Allocator) -> ([]u8, tape.Facts, ops_write.Error),
	src: []u8, in_spec, out_spec: Spec, base_code: i32,
	want_eq: []u8 = nil, needles: []string = nil,
	in_opts := tape.Options{}, wopts := ops_write.Options{},
	no_drop := true,
	validate_fn: proc([]u8, Spec, tape.Options, runtime.Allocator) -> tape.Error = nil,
	val_opts := tape.Options{},
) -> i32 {
	doc, err := build_fn(src, in_spec, in_opts, context.allocator)
	if err != nil {
		return base_code
	}
	defer tape.destroy(&doc)
	out, dropped, werr := write_fn(&doc, out_spec, wopts, context.allocator)
	if werr != nil || (no_drop && dropped != {}) {
		return base_code + 1
	}
	eq_want := want_eq if want_eq != nil else (src if needles == nil && validate_fn == nil else nil)
	if !matches_bytes(out, eq_want, needles) {
		return base_code + 1
	}
	if validate_fn != nil && validate_fn(out, out_spec, val_opts, context.allocator) != nil {
		return base_code + 1
	}
	return 0
}

Edit_Op :: struct {
	path: []tape.Step,
	val:  edit.Edit_Value,
}

Edit_Expect :: struct {
	want_bytes:    []u8,
	want_contains: []string,
	check_path:    []tape.Step,
	want_int:      Maybe(u64),
	want_text:     Maybe(string),
}

@(private = "file")
apply_edit_ops :: proc(ov: ^edit.Overlay, doc: ^tape.Document, ops: []Edit_Op, base_code: i32) -> i32 {
	if edit.init(ov, doc) != nil {
		return base_code + 1
	}
	for op, i in ops {
		if _, e := edit.set_path(ov, op.path, op.val); e != nil {
			edit.destroy(ov)
			return base_code + 2 + i32(i)
		}
	}
	return 0
}

@(private = "file")
prepare_edit :: proc(
	doc: ^tape.Document, ov: ^edit.Overlay,
	build_fn: proc([]u8, $Spec, tape.Options, runtime.Allocator) -> (tape.Document, tape.Error),
	src: []u8, in_spec: Spec, ops: []Edit_Op, base_code: i32, in_opts: tape.Options,
) -> i32 {
	err: tape.Error
	doc^, err = build_fn(src, in_spec, in_opts, context.allocator)
	if err != nil {
		return base_code
	}
	if rc := apply_edit_ops(ov, doc, ops, base_code); rc != 0 {
		tape.destroy(doc)
		return rc
	}
	return 0
}

@(private = "file")
matches_bytes :: proc "contextless" (got, want: []u8, needles: []string) -> bool {
	if want != nil && !bytes_eq(got, want) {
		return false
	}
	for needle in needles {
		if !bytes_contains_str(got, needle) {
			return false
		}
	}
	return true
}

@(private = "file")
verify_edit_splice :: proc(spliced: ^tape.Document, res_bytes: []u8, exp: Edit_Expect, base_code: i32) -> i32 {
	if !matches_bytes(res_bytes, exp.want_bytes, exp.want_contains) {
		return base_code
	}
	if exp.check_path == nil {
		if exp.want_int != nil || exp.want_text != nil {
			return base_code + 1
		}
		return 0
	}
	if v, ok := exp.want_int.?; ok && !path_int_eq(spliced, v, ..exp.check_path) {
		return base_code + 1
	}
	if s, ok := exp.want_text.?; ok && !path_text_eq(spliced, s, ..exp.check_path) {
		return base_code + 1
	}
	return 0
}

// Builds `src`, applies `ops` via `edit.set_path`, calls `commit_document`, and checks bytes + spliced doc.
// Error codes: `base` (build), `base+1` (init), `base+2+i` (op), `base+2+N` (commit), `base+3+N` (bytes), `base+4+N` (path).
check_edit_splice :: proc(
	build_fn: proc([]u8, $Spec, tape.Options, runtime.Allocator) -> (tape.Document, tape.Error),
	commit_doc_fn: proc(^edit.Overlay, Maybe(Spec), edit.Options, runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error),
	src: []u8, in_spec: Spec, out_spec: Maybe(Spec), ops: []Edit_Op, exp: Edit_Expect, base_code: i32,
	in_opts := tape.Options{}, eopts := edit.Options{},
) -> i32 {
	doc: tape.Document
	ov: edit.Overlay
	if rc := prepare_edit(&doc, &ov, build_fn, src, in_spec, ops, base_code, in_opts); rc != 0 {
		return rc
	}
	defer tape.destroy(&doc)
	defer edit.destroy(&ov)
	n := i32(len(ops))
	spliced, res, derr := commit_doc_fn(&ov, out_spec, eopts, context.allocator)
	if derr != nil {
		return base_code + 2 + n
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	return verify_edit_splice(&spliced, res.bytes, exp, base_code + 3 + n)
}

// Builds `src`, applies `ops`, calls `commit`, checks bytes, and optionally re-validates.
// Error codes: `base` (build), `base+1` (init), `base+2+i` (op), `base+2+N` (commit), `base+3+N` (bytes), `base+4+N` (validate).
check_edit_commit :: proc(
	build_fn: proc([]u8, $Spec, tape.Options, runtime.Allocator) -> (tape.Document, tape.Error),
	commit_fn: proc(^edit.Overlay, Maybe(Spec), edit.Options, runtime.Allocator) -> (edit.Commit_Result, edit.Error),
	src: []u8, in_spec, out_spec: Spec, ops: []Edit_Op, exp: Edit_Expect, base_code: i32,
	in_opts := tape.Options{}, eopts := edit.Options{},
	validate_fn: proc([]u8, Spec, tape.Options, runtime.Allocator) -> tape.Error = nil,
) -> i32 {
	doc: tape.Document
	ov: edit.Overlay
	if rc := prepare_edit(&doc, &ov, build_fn, src, in_spec, ops, base_code, in_opts); rc != 0 {
		return rc
	}
	defer tape.destroy(&doc)
	defer edit.destroy(&ov)
	n := i32(len(ops))
	res, cerr := commit_fn(&ov, out_spec, eopts, context.allocator)
	if cerr != nil {
		return base_code + 2 + n
	}
	defer edit.destroy_commit_result(&res)
	if exp.want_int != nil || exp.want_text != nil || !matches_bytes(res.bytes, exp.want_bytes, exp.want_contains) {
		return base_code + 3 + n
	}
	if validate_fn != nil && validate_fn(res.bytes, out_spec, {}, context.allocator) != nil {
		return base_code + 4 + n
	}
	return 0
}

// Opens a records reader, validates into a fixed buffer, and asserts 0 bad records, `r.index == want_count`, and `r.err == nil`.
check_records_count :: proc(
	open_fn: proc([]u8, tape.Framing, $Spec, tape.Options, []tape.Step) -> $Rec,
	validate_fn: proc(^Rec, []tape.Record, runtime.Allocator) -> int,
	src: []u8, framing: tape.Framing, spec: Spec, want_count: u64, code: i32,
	path: []tape.Step = nil,
) -> i32 {
	r := open_fn(src, framing, spec, {}, path)
	defer tape.destroy(&r)
	recs: [8]tape.Record
	n := validate_fn(&r, recs[:], context.allocator)
	return 0 if (n == 0 && r.index == want_count && r.err == nil) else code
}

// Scans 3 records in two batches of size 2 and 1, asserting `field` equals `want_b1` on batch 1 row 1 and `want_b2` on batch 2 row 0.
check_records_scan_batches :: proc(
	open_fn: proc([]u8, tape.Framing, $Spec, tape.Options, []tape.Step) -> $Rec,
	scan_fn: proc(^Rec, ^tape.Demand, []tape.Record, []tape.Document, tape.Read_Options, runtime.Allocator) -> int,
	src: []u8, framing: tape.Framing, spec: Spec, field: string, want_b1, want_b2: u64, base_code: i32,
) -> i32 {
	rec := open_fn(src, framing, spec, {}, nil)
	defer tape.destroy_records(&rec)
	out_r: [2]tape.Record
	out_d: [2]tape.Document
	if scan_fn(&rec, nil, out_r[:], out_d[:], {}, context.allocator) != 2 || !path_int_eq(&out_d[1], want_b1, tape.Name(field)) {
		return base_code
	}
	if scan_fn(&rec, nil, out_r[:], out_d[:], {}, context.allocator) != 1 || !path_int_eq(&out_d[0], want_b2, tape.Name(field)) {
		return base_code + 1
	}
	return 0
}
