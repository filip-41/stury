package engine_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/hcl"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
hcl_registry_path_and_content_detection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Name_Case :: struct { name: string, want: engine.Format_Id }
	for tc in ([?]Name_Case{
		{"hcl",    .Hcl},
		{"tf",     .Hcl},
		{"tfvars", .Hcl},
		{"hcl2",   .Hcl},
	}) {
		e, ok := engine.format_by_name(tc.name)
		testing.expectf(t, ok && e.id == tc.want, "format_by_name(%q) = (%v, %v)", tc.name, e.id, ok)
	}

	Path_Case :: struct { path: string, want: engine.Format_Id }
	for tc in ([?]Path_Case{
		{"main.tf",     .Hcl},
		{"prod.tfvars", .Hcl},
		{"nomad.hcl",   .Hcl},
		{"main.tf.zst", .Hcl},
	}) {
		e, _, ok := engine.format_of_path(tc.path)
		testing.expectf(t, ok && e.id == tc.want, "format_of_path(%q) = (%v, %v)", tc.path, e.id, ok)
	}

	hcl_src := transmute([]u8)string("resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n}\n")
	dh, _, okh := engine.detect_format(hcl_src)
	testing.expectf(t, okh && dh.id == .Hcl, "detect hcl got (%v, %v)", dh.id, okh)

	// Long `/* ... */` header and `//` / heredoc / `null` HCL inputs detect as `.Hcl`.
	defer free_all(context.temp_allocator)
	long_hdr := strings.concatenate({"/* ", strings.repeat("x", 1500, context.temp_allocator), " */\nresource \"null_resource\" \"a\" {}\n"}, context.temp_allocator)
	dh2, _, okh2 := engine.detect_format(transmute([]u8)long_hdr)
	testing.expectf(t, okh2 && dh2.id == .Hcl, "detect long-header hcl got (%v, %v)", dh2.id, okh2)

	for hcl_sample in ([?]string{
		"// tfvars\nregion = \"us-east-1\"\n",
		"x = null\n",
		"msg = <<EOF\nhello\nEOF\n",
	}) {
		d, _, ok := engine.detect_format(transmute([]u8)hcl_sample)
		testing.expectf(t, ok && d.id == .Hcl, "detect %q got (%v, %v)", hcl_sample, d.id, ok)
	}

	// `.env` inputs containing `{` in comments, strings, or `${VAR}` must NOT be misdetected as `.Hcl`.
	for env_sample in ([?]string{
		"ENV=production\n# payload {\"a\":1}\n",
		"URL=\"https://example.com/{id}\"\nENV=prod\n",
		"MSG=\"hi ${USER}\"\nENV=prod\n",
	}) {
		d, _, ok := engine.detect_format(transmute([]u8)env_sample)
		testing.expectf(t, ok && d.id == .Dotenv, "dotenv %q misdetected as (%v, %v)", env_sample, d.id, ok)
	}
}

@(test)
hcl_cross_format_conversion_and_comment_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ini_in := transmute([]u8)string("# app config\n[server]\n# listen port\nport = 8080\nhost = localhost\n")
	hcl_out, _, h_err := engine.format(ini_in, ini.Spec.Ini, hcl.Spec.Hcl)
	defer delete(hcl_out)
	testing.expect_value(t, h_err, nil)
	testing.expect(t, strings.contains(string(hcl_out), "# app config"), string(hcl_out))
	testing.expect(t, strings.contains(string(hcl_out), "# listen port"), string(hcl_out))
	testing.expect(t, engine.validate(hcl_out, hcl.Spec.Hcl) == nil, string(hcl_out))

	j_out, _, j_err := engine.format(hcl_out, hcl.Spec.Hcl, json.Spec.Json)
	defer delete(j_out)
	testing.expect_value(t, j_err, nil)
	testing.expect_value(t, string(j_out), `{"server":{"port":8080,"host":"localhost"}}`)
}

@(test)
hcl_lossless_edit_through_engine :: proc(t: ^testing.T) {
	testkit.deadline(t)

	hcl_src := transmute([]u8)string("# web tier\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-111\"\n  count = 2\n}\n")
	hdoc, herr := engine.build(hcl_src, hcl.Spec.Hcl)
	defer tape.destroy(&hdoc)
	testing.expect_value(t, herr, nil)

	hov: edit.Overlay
	testing.expect_value(t, edit.init(&hov, &hdoc), nil)
	defer edit.destroy(&hov)
	_, h_set_err := edit.set_path(&hov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("count")}, edit.val_int(5))
	testing.expect_value(t, h_set_err, nil)
	hres, hcerr := engine.edit_commit(&hov, hcl.Spec.Hcl)
	defer edit.destroy_commit_result(&hres)
	testing.expect_value(t, hcerr, nil)
	testing.expect_value(t, string(hres.bytes), "# web tier\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-111\"\n  count = 5\n}\n")
}
