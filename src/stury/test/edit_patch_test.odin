package stury_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(test)
edit_rename_member_and_reconcile_document :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `rename_member` via `edit.ensure_root` + `edit.rename_member` + `stury.commit`.
	doc, berr := stury.build(transmute([]u8)string(`{"old_key": 10, "keep": "ok"}`), json.Spec.Json)
	testing.expect_value(t, berr, stury.Error(nil))
	defer stury.destroy(&doc)

	ov: stury.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), stury.Edit_Error(nil))
	defer edit.destroy(&ov)

	root, rerr := edit.ensure_root(&ov)
	testing.expect_value(t, rerr, stury.Edit_Error(nil))
	testing.expect_value(t, edit.rename_member(&ov, root, "old_key", "new_key"), stury.Edit_Error(nil))

	cres, cerr := stury.commit(&ov)
	testing.expect_value(t, cerr, stury.Edit_Error(nil))
	defer stury.destroy(&cres)
	got := string(cres.bytes)
	testing.expectf(t, strings.contains(got, `"new_key": 10`) && !strings.contains(got, `"old_key"`), "renamed output: %q", got)

	// `reconcile_edit_document` reconciles a mutated `query.Value` back onto an overlay and returns the new `Document`.
	ov2: stury.Overlay
	testing.expect_value(t, edit.init(&ov2, &doc), stury.Edit_Error(nil))
	defer edit.destroy(&ov2)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	desired, ds := query.make_object(&h, 2)
	testing.expect_value(t, ds, query.Status.Ok)
	defer query.release(&h, desired)
	testing.expect_value(t, query.object_put(&h, &desired, query.text_borrowed("old_key"), query.int_value(99)), query.Status.Ok)
	testing.expect_value(t, query.object_put(&h, &desired, query.text_borrowed("keep"), query.text_borrowed("updated")), query.Status.Ok)

	rec_res, rec_err := engine.reconcile_edit(&h, &ov2, desired)
	testing.expect_value(t, rec_err, stury.Edit_Error(nil))
	defer stury.destroy(&rec_res)

	new_doc, nerr := stury.build(rec_res.bytes, json.Spec.Jsonc)
	testing.expect_value(t, nerr, stury.Error(nil))
	defer stury.destroy(&new_doc)

	node, pres := tape.member(tape.Reader{doc = &new_doc}, tape.ROOT, "old_key")
	testing.expect_value(t, pres, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&new_doc, new_doc.nodes[node].lo, new_doc.nodes[node].n)), "99")
	testing.expect(t, strings.contains(string(rec_res.bytes), `"updated"`))
}

@(test)
rfc6902_patch_and_rfc7396_merge_patch :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. RFC 6902 JSON Patch over bytes (including cross-format YAML -> JSON).
	src := transmute([]u8)string(`{"a":1,"b":[10,20],"old":"bye"}`)
	patch := transmute([]u8)string(`[
		{"op":"test","path":"/a","value":1},
		{"op":"replace","path":"/a","value":42},
		{"op":"add","path":"/b/-","value":30},
		{"op":"move","from":"/old","path":"/moved"}
	]`)
	out, err := stury.patch_apply(src, json.Spec.Json, patch)
	testing.expect_value(t, err, nil)
	defer delete(out)
	testing.expect_value(t, string(out), `{"a":42,"b":[10,20,30],"moved":"bye"}`)

	// Cross-format: apply JSON Patch to YAML document, write back as JSON.
	yml_src := transmute([]u8)string("name: ada\nrole: dev\n")
	yml_patch := transmute([]u8)string(`[{"op":"replace","path":"/role","value":"lead"}]`)
	yml_out, yml_err := stury.patch_apply(yml_src, yaml.Spec.Yaml_1_2, yml_patch, to = json.Spec.Json)
	testing.expect_value(t, yml_err, nil)
	defer delete(yml_out)
	testing.expect_value(t, string(yml_out), `{"name":"ada","role":"lead"}`)

	// Failing `test` op returns `Patch_Fault`.
	bad_patch := transmute([]u8)string(`[{"op":"test","path":"/a","value":999}]`)
	_, fail_err := stury.patch_apply(src, json.Spec.Json, bad_patch)
	fault, is_fault := fail_err.(stury.Patch_Fault)
	testing.expect(t, is_fault && fault.kind == .Raised)

	// `diff_to_patch` -> `patch_apply(&doc_a, p.ops)` round-trip.
	doc_a, ea := stury.build(transmute([]u8)string(`{"x":1,"y":[1,2]}`), json.Spec.Json)
	doc_b, eb := stury.build(transmute([]u8)string(`{"x":2,"y":[1,3],"z":true}`), json.Spec.Json)
	testing.expect(t, ea == nil && eb == nil)
	defer stury.destroy(&doc_a)
	defer stury.destroy(&doc_b)

	dp, dperr := stury.diff_to_patch(&doc_a, &doc_b)
	testing.expect_value(t, dperr, nil)
	defer diff.destroy_patch(&dp)
	replayed, rerr := stury.patch_apply(&doc_a, dp.ops)
	testing.expect_value(t, rerr, nil)
	defer delete(replayed)
	testing.expect_value(t, string(replayed), `{"x":2,"y":[1,3],"z":true}`)

	// 2. RFC 7396 Merge Patch apply + diff round-trip.
	mp_a := transmute([]u8)string(`{"title":"old","author":{"first":"Ada","last":"Lovelace"},"drop":1}`)
	mp_patch := transmute([]u8)string(`{"title":"new","author":{"last":null},"drop":null,"tags":["math"]}`)
	mp_out, mp_err := stury.merge_patch_apply(mp_a, json.Spec.Json, mp_patch)
	testing.expect_value(t, mp_err, nil)
	defer delete(mp_out)
	testing.expect_value(t, string(mp_out), `{"title":"new","author":{"first":"Ada"},"tags":["math"]}`)

	diff_bytes, md_err := stury.merge_patch_diff(mp_a, json.Spec.Json, mp_out)
	testing.expect_value(t, md_err, nil)
	defer delete(diff_bytes)

	re_merged, rm_err := stury.merge_patch_apply(mp_a, json.Spec.Json, diff_bytes)
	testing.expect_value(t, rm_err, nil)
	defer delete(re_merged)
	testing.expect_value(t, string(re_merged), string(mp_out))

	// Merge patch diff refuses setting a member to `null` (RFC 7396 cannot distinguish deletion vs null).
	_, null_err := stury.merge_patch_diff(transmute([]u8)string(`{"a":1}`), json.Spec.Json, transmute([]u8)string(`{"a":null}`))
	nfault, is_nf := null_err.(stury.Patch_Fault)
	testing.expect(t, is_nf && nfault.kind == .Range)

	// G235-F02/F03: DSV read.format does not leak into JSON patch; merge_patch_apply defaults patch_spec to JSON.
	csv_out, csv_err := stury.patch_apply(transmute([]u8)string("a\n1\n"), dsv.Spec.Csv, transmute([]u8)string(`[{"op":"replace","path":"/0/a","value":"2"}]`), to = json.Spec.Json, read = {format = tape.Dsv_Options{delimiter = ','}})
	testing.expect_value(t, csv_err, nil)
	defer delete(csv_out)
	testing.expect_value(t, string(csv_out), `[{"a":"2"}]`)
	toml_out, toml_err := stury.merge_patch_apply(transmute([]u8)string("a = 1\n"), toml.Spec.Toml_1_0, transmute([]u8)string(`{"a":2}`), to = json.Spec.Json)
	testing.expect_value(t, toml_err, nil)
	defer delete(toml_out)
	testing.expect_value(t, string(toml_out), `{"a":2}`)
}
