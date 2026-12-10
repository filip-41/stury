package capi_test

import "core:c"
import "core:testing"
import "stury:capi"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
capi_dotenv_lookup_validate_and_build :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Name_Case :: struct { name: string, want: u32 }
	for tc in ([?]Name_Case{
		{"dotenv", u32(engine.Format_Id.Dotenv)},
		{"env",    u32(engine.Format_Id.Dotenv)},
	}) {
		testing.expect_value(t, capi.stury_format_by_name(raw_data(tc.name), c.size_t(len(tc.name))), tc.want)
	}

	Path_Case :: struct { path: string, want: u32 }
	for tc in ([?]Path_Case{
		{".env",               u32(engine.Format_Id.Dotenv)},
		{".env.local",         u32(engine.Format_Id.Dotenv)},
		{".env.production.gz", u32(engine.Format_Id.Dotenv)},
	}) {
		testing.expect_value(t, capi.stury_format_of_path(raw_data(tc.path), c.size_t(len(tc.path))), tc.want)
	}

	testing.expect_value(t, u32(capi.STURY_FORMAT_DOTENV), u32(engine.Format_Id.Dotenv))

	a := capi.stury_arena_new()
	testing.expect(t, a != nil)
	defer capi.stury_arena_free(a)

	src := "export APP_ENV=prod\nPORT=8080\n"
	p := raw_data(src)
	n := c.size_t(len(src))
	fmt_id := u32(engine.Format_Id.Dotenv)

	testing.expect_value(t, capi.stury_format_detect(p, n), fmt_id)

	verr := capi.stury_validate(a, p, n, fmt_id, nil)
	testing.expectf(t, verr.code == capi.Err_Code.Ok, "stury_validate dotenv failed: %v", verr)

	doc: ^tape.Document
	berr := capi.stury_build(a, p, n, fmt_id, nil, &doc)
	testing.expectf(t, berr.code == capi.Err_Code.Ok && doc != nil, "stury_build dotenv failed: %v", berr)
	testing.expect(t, capi.stury_doc_node_count(doc) >= 3)
}
