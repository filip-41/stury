package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_ini_query_fmt_edit_and_autodetect :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. INI query, fmt, and lossless edit.
	r_ini := invoke_str({"--from", "ini", "-c", ".server.port + 1"}, "[server]\nport = 8080\n")
	defer run_out_destroy(&r_ini)
	testing.expect_value(t, r_ini.code, 0)
	testing.expect_value(t, r_ini.stdout, "8081\n")

	r_ini_fmt := invoke_str({"--from", "ini", "fmt"}, "[server]\nport = 8080\n")
	defer run_out_destroy(&r_ini_fmt)
	testing.expect_value(t, r_ini_fmt.code, 0)
	testing.expect(t, strings.contains(r_ini_fmt.stdout, "[server]"), r_ini_fmt.stdout)

	r_ini_edit := invoke_str({"--from", "ini", "edit", ".server.port = 9000"}, "; keep\n[server]\nport = 8080 # note\n")
	defer run_out_destroy(&r_ini_edit)
	testing.expect_value(t, r_ini_edit.code, 0)
	testing.expect_value(t, r_ini_edit.stdout, "; keep\n[server]\nport = 9000 # note\n")

	// 2. File-path auto-detection for `.ini` and `.cfg`.
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	p_ini := write_tmp_file(t, dir, "app.ini", transmute([]u8)string("[app]\nname = stury\n")); defer delete(p_ini)
	rf := invoke({"-r", ".app.name", p_ini}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, "stury\n")

	// 3. Helpful write refusal errors for nested INI objects.
	r_bad := invoke_str({"--to", "ini", "."}, `{"a":{"b":{"c":1}}}`)
	defer run_out_destroy(&r_bad)
	testing.expect(t, r_bad.code != 0, "depth-3 INI write must fail")
	testing.expect(t, strings.contains(r_bad.stderr, "INI sections cannot contain nested objects"), r_bad.stderr)

	// 4. Shell completions advertise ini.
	r_comp := invoke_str({"completions", "bash"}, "")
	defer run_out_destroy(&r_comp)
	testing.expect_value(t, r_comp.code, 0)
	testing.expect(t, strings.contains(r_comp.stdout, "ini"), r_comp.stdout)
}
