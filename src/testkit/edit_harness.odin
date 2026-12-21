// Generic build + overlay-commit harness for format `edit.odin` test suites.
package testkit

import "base:runtime"
import "core:bytes"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Format callbacks for the edit-commit test harness.
// `ctx` is an optional caller context pointer forwarded to every callback (for spec, options, etc.).
Edit_Ops :: struct {
	ctx:             rawptr,
	build:           proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error),
	commit:          proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error),
	commit_document: proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error),
}

Edit_Mutate_Proc :: #type proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document)
Edit_Mutate_Data_Proc :: #type proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr)

@(private = "file")
edit_run_impl :: proc(
	t: ^testing.T,
	ops: Edit_Ops,
	src: []u8,
	mutate: Edit_Mutate_Proc,
	mutate_data: Edit_Mutate_Data_Proc,
	user: rawptr,
	opts: edit.Options,
	want_doc: bool,
	allocator: runtime.Allocator,
	loc: runtime.Source_Code_Location,
) -> (spliced: tape.Document, res: edit.Commit_Result, cerr: edit.Error, built_ok: bool) {
	doc, err := ops.build(ops.ctx, src, allocator)
	if !testing.expectf(t, err == nil, "edit harness build failed: %v", err, loc = loc) {
		return {}, {}, nil, false
	}
	defer tape.destroy_document(&doc)
	ov: edit.Overlay
	if ierr := edit.init(&ov, &doc, allocator); !testing.expectf(t, ierr == nil, "edit harness init failed: %v", ierr, loc = loc) {
		return {}, {}, nil, false
	}
	defer edit.destroy(&ov)
	if mutate != nil {
		mutate(t, &ov, &doc)
	} else if mutate_data != nil {
		mutate_data(t, &ov, &doc, user)
	}
	if want_doc {
		spliced, res, cerr = ops.commit_document(ops.ctx, &ov, opts, allocator)
	} else {
		res, cerr = ops.commit(ops.ctx, &ov, opts, allocator)
	}
	return spliced, res, cerr, true
}

@(private = "file")
edit_commit_tail :: proc(t: ^testing.T, r: ^edit.Commit_Result, cerr: edit.Error, built_ok: bool, label: string, loc: runtime.Source_Code_Location) -> bool {
	if !built_ok {
		return false
	}
	if !testing.expectf(t, cerr == nil, "edit harness %s failed: %v", label, cerr, loc = loc) {
		edit.destroy_commit_result(r)
		return false
	}
	return true
}

// Builds `src`, initializes an `edit.Overlay`, invokes `mutate`, and commits via `ops.commit`.
// On success returns `(res, true)` and the caller owns `res` (`defer edit.destroy_commit_result(&res)`).
run_edit_bytes :: proc(
	t: ^testing.T, ops: Edit_Ops, src: []u8, mutate: Edit_Mutate_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (res: edit.Commit_Result, ok: bool) {
	_, r, cerr, built_ok := edit_run_impl(t, ops, src, mutate, nil, nil, opts, false, allocator, loc)
	if !edit_commit_tail(t, &r, cerr, built_ok, "commit", loc) {
		return {}, false
	}
	return r, true
}

run_edit_str :: proc(
	t: ^testing.T, ops: Edit_Ops, src: string, mutate: Edit_Mutate_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (edit.Commit_Result, bool) {
	return run_edit_bytes(t, ops, transmute([]u8)src, mutate, opts, allocator, loc)
}

run_edit_bytes_with :: proc(
	t: ^testing.T, ops: Edit_Ops, src: []u8, user: rawptr, mutate: Edit_Mutate_Data_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (res: edit.Commit_Result, ok: bool) {
	_, r, cerr, built_ok := edit_run_impl(t, ops, src, nil, mutate, user, opts, false, allocator, loc)
	if !edit_commit_tail(t, &r, cerr, built_ok, "commit", loc) {
		return {}, false
	}
	return r, true
}

run_edit_str_with :: proc(
	t: ^testing.T, ops: Edit_Ops, src: string, user: rawptr, mutate: Edit_Mutate_Data_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (edit.Commit_Result, bool) {
	return run_edit_bytes_with(t, ops, transmute([]u8)src, user, mutate, opts, allocator, loc)
}

run_edit :: proc {run_edit_bytes, run_edit_str, run_edit_bytes_with, run_edit_str_with}

// Builds `src`, initializes an `edit.Overlay`, invokes `mutate`, and commits via `ops.commit_document`.
// On success returns `(spliced, res, true)` and the caller owns both `spliced` and `res`.
run_edit_doc_bytes :: proc(
	t: ^testing.T, ops: Edit_Ops, src: []u8, mutate: Edit_Mutate_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (spliced: tape.Document, res: edit.Commit_Result, ok: bool) {
	s, r, cerr, built_ok := edit_run_impl(t, ops, src, mutate, nil, nil, opts, true, allocator, loc)
	if !edit_commit_tail(t, &r, cerr, built_ok, "commit_document", loc) {
		tape.destroy_document(&s)
		return {}, {}, false
	}
	return s, r, true
}

run_edit_doc_str :: proc(
	t: ^testing.T, ops: Edit_Ops, src: string, mutate: Edit_Mutate_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (tape.Document, edit.Commit_Result, bool) {
	return run_edit_doc_bytes(t, ops, transmute([]u8)src, mutate, opts, allocator, loc)
}

run_edit_doc_bytes_with :: proc(
	t: ^testing.T, ops: Edit_Ops, src: []u8, user: rawptr, mutate: Edit_Mutate_Data_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (spliced: tape.Document, res: edit.Commit_Result, ok: bool) {
	s, r, cerr, built_ok := edit_run_impl(t, ops, src, nil, mutate, user, opts, true, allocator, loc)
	if !edit_commit_tail(t, &r, cerr, built_ok, "commit_document", loc) {
		tape.destroy_document(&s)
		return {}, {}, false
	}
	return s, r, true
}

run_edit_doc_str_with :: proc(
	t: ^testing.T, ops: Edit_Ops, src: string, user: rawptr, mutate: Edit_Mutate_Data_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (tape.Document, edit.Commit_Result, bool) {
	return run_edit_doc_bytes_with(t, ops, transmute([]u8)src, user, mutate, opts, allocator, loc)
}

run_edit_doc :: proc {run_edit_doc_bytes, run_edit_doc_str, run_edit_doc_bytes_with, run_edit_doc_str_with}

@(private = "file")
expect_edit_check :: proc(t: ^testing.T, res: ^edit.Commit_Result, ok: bool, want: []u8, as_str: bool, loc: runtime.Source_Code_Location) -> bool {
	if !ok {
		return false
	}
	defer edit.destroy_commit_result(res)
	if as_str {
		return testing.expectf(t, bytes.equal(res.bytes, want), "edit bytes mismatch:\ngot:  %q\nwant: %q", string(res.bytes), string(want), loc = loc)
	}
	return testing.expectf(t, bytes.equal(res.bytes, want), "edit bytes mismatch:\ngot:  %x\nwant: %x", res.bytes, want, loc = loc)
}

// Runs `run_edit` and asserts exact byte equality with `want`, destroying the commit result automatically.
expect_edit_bytes :: proc(
	t: ^testing.T, ops: Edit_Ops, src, want: []u8, mutate: Edit_Mutate_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> bool {
	res, ok := run_edit_bytes(t, ops, src, mutate, opts, allocator, loc)
	return expect_edit_check(t, &res, ok, want, false, loc)
}

expect_edit_str :: proc(
	t: ^testing.T, ops: Edit_Ops, src, want: string, mutate: Edit_Mutate_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> bool {
	res, ok := run_edit_str(t, ops, src, mutate, opts, allocator, loc)
	return expect_edit_check(t, &res, ok, transmute([]u8)want, true, loc)
}

expect_edit_bytes_with :: proc(
	t: ^testing.T, ops: Edit_Ops, src, want: []u8, user: rawptr, mutate: Edit_Mutate_Data_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> bool {
	res, ok := run_edit_bytes_with(t, ops, src, user, mutate, opts, allocator, loc)
	return expect_edit_check(t, &res, ok, want, false, loc)
}

expect_edit_str_with :: proc(
	t: ^testing.T, ops: Edit_Ops, src, want: string, user: rawptr, mutate: Edit_Mutate_Data_Proc,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> bool {
	res, ok := run_edit_str_with(t, ops, src, user, mutate, opts, allocator, loc)
	return expect_edit_check(t, &res, ok, transmute([]u8)want, true, loc)
}

expect_edit :: proc {expect_edit_bytes, expect_edit_str, expect_edit_bytes_with, expect_edit_str_with}

@(private = "file")
expect_refusal_check :: proc(
	t: ^testing.T, res: ^edit.Commit_Result, cerr: edit.Error, built_ok: bool,
	want_group: edit.Refusal_Group, want_kind: edit.Refusal_Kind, loc: runtime.Source_Code_Location,
) -> (edit.Refusal, bool) {
	if !built_ok {
		return {}, false
	}
	defer edit.destroy_commit_result(res)
	r, is_ref := cerr.(edit.Refusal)
	if !testing.expectf(t, is_ref, "expected edit.Refusal (group=%v kind=%v), got %v", want_group, want_kind, cerr, loc = loc) {
		return {}, false
	}
	match := testing.expect_value(t, r.group, want_group, loc = loc)
	if want_kind != .None {
		match &&= testing.expect_value(t, r.kind, want_kind, loc = loc)
	}
	return r, match
}

// Builds `src`, applies `mutate`, and asserts that `ops.commit` fails with `edit.Refusal` matching `want_group`
// and (when non-`.None`) `want_kind`.
expect_edit_refusal_bytes :: proc(
	t: ^testing.T, ops: Edit_Ops, src: []u8, mutate: Edit_Mutate_Proc,
	want_group: edit.Refusal_Group, want_kind := edit.Refusal_Kind.None,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (edit.Refusal, bool) {
	_, r, cerr, built_ok := edit_run_impl(t, ops, src, mutate, nil, nil, opts, false, allocator, loc)
	return expect_refusal_check(t, &r, cerr, built_ok, want_group, want_kind, loc)
}

expect_edit_refusal_str :: proc(
	t: ^testing.T, ops: Edit_Ops, src: string, mutate: Edit_Mutate_Proc,
	want_group: edit.Refusal_Group, want_kind := edit.Refusal_Kind.None,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (edit.Refusal, bool) {
	return expect_edit_refusal_bytes(t, ops, transmute([]u8)src, mutate, want_group, want_kind, opts, allocator, loc)
}

expect_edit_refusal_bytes_with :: proc(
	t: ^testing.T, ops: Edit_Ops, src: []u8, user: rawptr, mutate: Edit_Mutate_Data_Proc,
	want_group: edit.Refusal_Group, want_kind := edit.Refusal_Kind.None,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (edit.Refusal, bool) {
	_, r, cerr, built_ok := edit_run_impl(t, ops, src, nil, mutate, user, opts, false, allocator, loc)
	return expect_refusal_check(t, &r, cerr, built_ok, want_group, want_kind, loc)
}

expect_edit_refusal_str_with :: proc(
	t: ^testing.T, ops: Edit_Ops, src: string, user: rawptr, mutate: Edit_Mutate_Data_Proc,
	want_group: edit.Refusal_Group, want_kind := edit.Refusal_Kind.None,
	opts := edit.Options{}, allocator := context.allocator, loc := #caller_location,
) -> (edit.Refusal, bool) {
	return expect_edit_refusal_bytes_with(t, ops, transmute([]u8)src, user, mutate, want_group, want_kind, opts, allocator, loc)
}

expect_edit_refusal :: proc {expect_edit_refusal_bytes, expect_edit_refusal_str, expect_edit_refusal_bytes_with, expect_edit_refusal_str_with}
