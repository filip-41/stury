package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_dotenv_query_fmt_edit_and_autodetect :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. dotenv (.env alias) query, fmt, and lossless edit.
	env_src := "# env\nexport DB_URL=\"postgres://localhost/app\"\nPORT=3000\n"
	r_env := invoke_str({"--from", "env", "-r", ".DB_URL"}, env_src)
	defer run_out_destroy(&r_env)
	testing.expect_value(t, r_env.code, 0)
	testing.expect_value(t, r_env.stdout, "postgres://localhost/app\n")

	r_env_fmt := invoke_str({"--from", "dotenv", "fmt"}, env_src)
	defer run_out_destroy(&r_env_fmt)
	testing.expect_value(t, r_env_fmt.code, 0)
	testing.expect(t, strings.contains(r_env_fmt.stdout, "DB_URL="), r_env_fmt.stdout)

	r_env_edit := invoke_str({"--from", "dotenv", "edit", ".PORT = \"4000\""}, env_src)
	defer run_out_destroy(&r_env_edit)
	testing.expect_value(t, r_env_edit.code, 0)
	testing.expect_value(t, r_env_edit.stdout, "# env\nexport DB_URL=\"postgres://localhost/app\"\nPORT=4000\n")

	// 2. File-path auto-detection for `.env` and `.env.local`.
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	p_env := write_tmp_file(t, dir, ".env.local", transmute([]u8)string("API_HOST=api.local\n")); defer delete(p_env)
	rf := invoke({"-r", ".API_HOST", p_env}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, "api.local\n")

	// 3. Helpful write refusal errors for non-flat dotenv writes.
	r_bad := invoke_str({"--to", "dotenv", "."}, `{"nested":{"a":1}}`)
	defer run_out_destroy(&r_bad)
	testing.expect(t, r_bad.code != 0, "nested dotenv write must fail")
	testing.expect(t, strings.contains(r_bad.stderr, "dotenv supports flat scalar key-value pairs only"), r_bad.stderr)

	// 4. Shell completions advertise dotenv.
	r_comp := invoke_str({"completions", "bash"}, "")
	defer run_out_destroy(&r_comp)
	testing.expect_value(t, r_comp.code, 0)
	testing.expect(t, strings.contains(r_comp.stdout, "dotenv"), r_comp.stdout)
}
