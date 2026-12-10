package engine_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
ini_registry_path_and_content_detection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Name_Case :: struct { name: string, want: engine.Format_Id }
	for tc in ([?]Name_Case{
		{"ini", .Ini},
		{"cfg", .Ini},
	}) {
		e, ok := engine.format_by_name(tc.name)
		testing.expectf(t, ok && e.id == tc.want, "format_by_name(%q) = (%v, %v)", tc.name, e.id, ok)
	}

	Path_Case :: struct { path: string, want: engine.Format_Id }
	for tc in ([?]Path_Case{
		{"app.ini",         .Ini},
		{"service.cfg",     .Ini},
		{"app.ini.gz",      .Ini},
		{"service.cfg.zst", .Ini},
	}) {
		e, _, ok := engine.format_of_path(tc.path)
		testing.expectf(t, ok && e.id == tc.want, "format_of_path(%q) = (%v, %v)", tc.path, e.id, ok)
	}

	ini_src := transmute([]u8)string("; comment\n[server]\nhost = localhost\nport = 8080\n")
	di, _, oki := engine.detect_format(ini_src)
	testing.expectf(t, oki && di.id == .Ini, "detect ini got (%v, %v)", di.id, oki)

	// YAML with inline list `[web]` must NOT be misclassified as INI.
	yaml_inline := transmute([]u8)string("name: app\ntags: [web]\n")
	dy1, _, oky1 := engine.detect_format(yaml_inline)
	testing.expectf(t, !(oky1 && dy1.id == .Ini), "yaml with [web] misclassified as INI")

	yaml_doc := transmute([]u8)string("---\nname: app\ntags: [web, api]\n")
	dy2, _, oky2 := engine.detect_format(yaml_doc)
	testing.expectf(t, oky2 && dy2.id == .Yaml, "yaml doc misclassified as (%v, %v)", dy2.id, oky2)
}

@(test)
ini_cross_format_conversion_and_comment_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ini_in := transmute([]u8)string("# app config\n[server]\n# listen port\nport = 8080\nhost = localhost\n")
	j_out, _, j_err := engine.format(ini_in, ini.Spec.Ini, json.Spec.Json)
	defer delete(j_out)
	testing.expect_value(t, j_err, nil)
	testing.expect_value(t, string(j_out), `{"server":{"port":8080,"host":"localhost"}}`)

	toml_out, _, t_err := engine.format(ini_in, ini.Spec.Ini, toml.Spec.Toml_1_1)
	defer delete(toml_out)
	testing.expect_value(t, t_err, nil)
	testing.expect(t, strings.contains(string(toml_out), "# app config"), string(toml_out))

	yaml_out, _, y_err := engine.format(ini_in, ini.Spec.Ini, yaml.Spec.Yaml_1_2)
	defer delete(yaml_out)
	testing.expect_value(t, y_err, nil)
	testing.expect(t, strings.contains(string(yaml_out), "# app config"), string(yaml_out))

	ini_back, _, ib_err := engine.format(toml_out, toml.Spec.Toml_1_1, ini.Spec.Ini)
	defer delete(ini_back)
	testing.expect_value(t, ib_err, nil)
	testing.expect(t, strings.contains(string(ini_back), "# app config"), string(ini_back))
	testing.expect(t, engine.validate(ini_back, ini.Spec.Ini) == nil, string(ini_back))
}

@(test)
ini_lossless_edit_through_engine :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ini_src := transmute([]u8)string("; header\n[server]\nhost = localhost\nport = 8080 # default\n\n[db]\nurl = pg://local\n")
	idoc, ierr := engine.build(ini_src, ini.Spec.Ini)
	defer tape.destroy(&idoc)
	testing.expect_value(t, ierr, nil)

	iov: edit.Overlay
	testing.expect_value(t, edit.init(&iov, &idoc), nil)
	defer edit.destroy(&iov)
	_, i_set_err := edit.set_path(&iov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090))
	testing.expect_value(t, i_set_err, nil)
	ires, icerr := engine.edit_commit(&iov, ini.Spec.Ini)
	defer edit.destroy_commit_result(&ires)
	testing.expect_value(t, icerr, nil)
	testing.expect_value(t, string(ires.bytes), "; header\n[server]\nhost = localhost\nport = 9090 # default\n\n[db]\nurl = pg://local\n")
}

@(test)
ini_write_from_tabular_csv_row :: proc(t: ^testing.T) {
	testkit.deadline(t)

	csv_in := transmute([]u8)string("host,port\nlocalhost,8080\n")
	cdoc, cerr := engine.build(csv_in, dsv.Spec.Csv)
	defer tape.destroy(&cdoc)
	testing.expect_value(t, cerr, nil)

	row0, p := tape.element({doc = &cdoc}, tape.ROOT, 0)
	testing.expect_value(t, p, tape.Presence.Found)

	out, _, werr := ini.write(&cdoc, .Ini, {node = row0})
	defer delete(out)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, string(out), "host = localhost\nport = \"8080\"\n")
}
