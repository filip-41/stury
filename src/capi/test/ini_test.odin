package capi_test

import "core:c"
import "core:testing"
import "stury:capi"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
capi_ini_lookup_validate_and_build :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Name_Case :: struct { name: string, want: u32 }
	for tc in ([?]Name_Case{
		{"ini", u32(engine.Format_Id.Ini)},
		{"cfg", u32(engine.Format_Id.Ini)},
	}) {
		testing.expect_value(t, capi.stury_format_by_name(raw_data(tc.name), c.size_t(len(tc.name))), tc.want)
	}

	Path_Case :: struct { path: string, want: u32 }
	for tc in ([?]Path_Case{
		{"app.ini",        u32(engine.Format_Id.Ini)},
		{"service.cfg.gz", u32(engine.Format_Id.Ini)},
	}) {
		testing.expect_value(t, capi.stury_format_of_path(raw_data(tc.path), c.size_t(len(tc.path))), tc.want)
	}

	testing.expect_value(t, u32(capi.STURY_FORMAT_INI), u32(engine.Format_Id.Ini))

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	src := "; header\n[server]\nport = 8080\n"
	p := raw_data(src)
	n := c.size_t(len(src))
	fmt_id := u32(engine.Format_Id.Ini)

	testing.expect_value(t, capi.stury_format_detect(p, n), fmt_id)

	verr := capi.stury_validate(a, p, n, fmt_id, nil)
	testing.expectf(t, verr.code == capi.Err_Code.Ok, "stury_validate ini failed: %v", verr)

	doc: ^tape.Document
	berr := capi.stury_build(a, p, n, fmt_id, nil, &doc)
	testing.expectf(t, berr.code == capi.Err_Code.Ok && doc != nil, "stury_build ini failed: %v", berr)
	testing.expect(t, capi.stury_doc_node_count(doc) >= 3)
}
