package engine_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/dotenv"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
dotenv_registry_path_and_content_detection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Name_Case :: struct { name: string, want: engine.Format_Id }
	for tc in ([?]Name_Case{
		{"dotenv", .Dotenv},
		{"env",    .Dotenv},
	}) {
		e, ok := engine.format_by_name(tc.name)
		testing.expectf(t, ok && e.id == tc.want, "format_by_name(%q) = (%v, %v)", tc.name, e.id, ok)
	}

	Path_Case :: struct { path: string, want: engine.Format_Id }
	for tc in ([?]Path_Case{
		{".env",                .Dotenv},
		{"/srv/app/.env",       .Dotenv},
		{".env.local",          .Dotenv},
		{".env.production",     .Dotenv},
		{"config.env",          .Dotenv},
		{".env.gz",             .Dotenv},
		{".env.production.gz",  .Dotenv},
		{".env.production.zst", .Dotenv},
		{".env.json",           .Json},
		{".env.yaml",           .Yaml},
		{".env.toml",           .Toml_1_1},
	}) {
		e, _, ok := engine.format_of_path(tc.path)
		testing.expectf(t, ok && e.id == tc.want, "format_of_path(%q) = (%v, %v)", tc.path, e.id, ok)
	}

	env_src := transmute([]u8)string("export APP_ENV=production\nPORT=8080\n")
	de, _, oke := engine.detect_format(env_src)
	testing.expectf(t, oke && de.id == .Dotenv, "detect dotenv got (%v, %v)", de.id, oke)

	env_comment := transmute([]u8)string("# secrets\nexport\tTOKEN=abc\n")
	dc, _, okc := engine.detect_format(env_comment)
	testing.expectf(t, okc && dc.id == .Dotenv, "detect commented dotenv got (%v, %v)", dc.id, okc)
}

@(test)
dotenv_cross_format_conversion_and_comment_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	env_in := transmute([]u8)string("# database settings\nexport DB_HOST=localhost # local\nDB_PORT=5432\n")
	j_out, _, j_err := engine.format(env_in, dotenv.Spec.Dotenv, json.Spec.Json)
	defer delete(j_out)
	testing.expect_value(t, j_err, nil)
	testing.expect_value(t, string(j_out), `{"DB_HOST":"localhost","DB_PORT":"5432"}`)

	toml_out, _, t_err := engine.format(env_in, dotenv.Spec.Dotenv, toml.Spec.Toml_1_1)
	defer delete(toml_out)
	testing.expect_value(t, t_err, nil)
	testing.expect(t, strings.contains(string(toml_out), "# database settings"), string(toml_out))

	yaml_out, _, y_err := engine.format(env_in, dotenv.Spec.Dotenv, yaml.Spec.Yaml_1_2)
	defer delete(yaml_out)
	testing.expect_value(t, y_err, nil)
	testing.expect(t, strings.contains(string(yaml_out), "# database settings"), string(yaml_out))

	env_back, _, eb_err := engine.format(toml_out, toml.Spec.Toml_1_1, dotenv.Spec.Dotenv)
	defer delete(env_back)
	testing.expect_value(t, eb_err, nil)
	testing.expect(t, strings.contains(string(env_back), "# database settings"), string(env_back))
	testing.expect(t, engine.validate(env_back, dotenv.Spec.Dotenv) == nil, string(env_back))
}

@(test)
dotenv_lossless_edit_through_engine :: proc(t: ^testing.T) {
	testkit.deadline(t)

	env_src := transmute([]u8)string("# secrets\nexport API_KEY=\"old\"\nPORT=8080 # keep\n")
	edoc, eerr := engine.build(env_src, dotenv.Spec.Dotenv)
	defer tape.destroy(&edoc)
	testing.expect_value(t, eerr, nil)

	eov: edit.Overlay
	testing.expect_value(t, edit.init(&eov, &edoc), nil)
	defer edit.destroy(&eov)
	_, e_set_err := edit.set_path(&eov, {tape.Name("API_KEY")}, edit.val_string("new-secret"))
	testing.expect_value(t, e_set_err, nil)
	eres, ecerr := engine.edit_commit(&eov, dotenv.Spec.Dotenv)
	defer edit.destroy_commit_result(&eres)
	testing.expect_value(t, ecerr, nil)
	testing.expect_value(t, string(eres.bytes), "# secrets\nexport API_KEY=\"new-secret\"\nPORT=8080 # keep\n")
}
