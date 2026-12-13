package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
auxiliary_output_same_path_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	input := write_tmp_file(t, dir, "in.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n"))
	defer delete(input)
	original := "{\"a\":1}\n{\"a\":2}\n"

	schema := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"]}`)); defer delete(schema)

	for args in ([?][]string{
		{"--quarantine", input, "-c", ".a", input},
		{"--plan-out", input, "-c", ".a", input},
		{"--follow", "--quarantine", input, "-c", ".a", input},
		{"--follow", "--plan-out", input, "-c", ".a", input},
		{"check", "--schema", schema, "--quarantine", input, input},
	}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expectf(t, strings.contains(r.stderr, "would overwrite input file"), "stderr: %s", r.stderr)
		data, err := os.read_entire_file_from_path(input, context.allocator)
		defer delete(data)
		testing.expect(t, err == nil, "input remains readable")
		testing.expect_value(t, string(data), original)
	}

	// Symlink alias pointing to the input must also be refused via file identity.
	sym := join_path(t, dir, "alias.ndjson"); defer delete(sym)
	if os.symlink(input, sym) == nil {
		rs := invoke({"--follow", "--quarantine", sym, "-c", ".a", input}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 2)
		testing.expectf(t, strings.contains(rs.stderr, "would overwrite input file"), "symlink stderr: %s", rs.stderr)
		data, err := os.read_entire_file_from_path(input, context.allocator)
		defer delete(data)
		testing.expect(t, err == nil, "input remains readable after symlink refusal")
		testing.expect_value(t, string(data), original)
	}
}

@(test)
fmt_to_yaml_separates_documents_across_files :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	f1 := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}`)); defer delete(f1)
	f2 := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"a":2}`)); defer delete(f2)
	r := invoke({"fmt", "--to", "yaml", f1, f2}); defer run_out_destroy(&r)
	testing.expectf(t, r.code == 0, "fmt failed: %s", r.stderr)
	testing.expectf(t, strings.contains(r.stdout, "a: 1\n---\na: 2\n"), "missing document separator:\n%s", r.stdout)
}
