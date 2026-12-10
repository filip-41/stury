package capi_test

import "core:c"
import "core:testing"
import "stury:capi"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
capi_hcl_lookup_validate_and_build :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Name_Case :: struct { name: string, want: u32 }
	for tc in ([?]Name_Case{
		{"hcl",    u32(engine.Format_Id.Hcl)},
		{"tf",     u32(engine.Format_Id.Hcl)},
		{"tfvars", u32(engine.Format_Id.Hcl)},
		{"hcl2",   u32(engine.Format_Id.Hcl)},
	}) {
		testing.expect_value(t, capi.stury_format_by_name(raw_data(tc.name), c.size_t(len(tc.name))), tc.want)
	}

	Path_Case :: struct { path: string, want: u32 }
	for tc in ([?]Path_Case{
		{"main.tf",         u32(engine.Format_Id.Hcl)},
		{"prod.tfvars",     u32(engine.Format_Id.Hcl)},
		{"nomad.hcl",       u32(engine.Format_Id.Hcl)},
		{"main.tf.zst",     u32(engine.Format_Id.Hcl)},
	}) {
		testing.expect_value(t, capi.stury_format_of_path(raw_data(tc.path), c.size_t(len(tc.path))), tc.want)
	}

	testing.expect_value(t, u32(capi.STURY_FORMAT_HCL), u32(engine.Format_Id.Hcl))

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	src := "resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n}\n"
	p := raw_data(src)
	n := c.size_t(len(src))
	testing.expect_value(t, capi.stury_format_detect(p, n), u32(engine.Format_Id.Hcl))

	verr := capi.stury_validate(a, p, n, u32(engine.Format_Id.Hcl), nil)
	testing.expectf(t, verr.code == capi.Err_Code.Ok, "stury_validate hcl failed: %v", verr)

	doc: ^tape.Document
	berr := capi.stury_build(a, p, n, u32(engine.Format_Id.Hcl), nil, &doc)
	testing.expectf(t, berr.code == capi.Err_Code.Ok && doc != nil, "stury_build hcl failed: %v", berr)
	testing.expect(t, capi.stury_doc_node_count(doc) >= 3)
}
