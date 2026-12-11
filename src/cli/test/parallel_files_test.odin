package cli_tests

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(test)
parallel_check_multi_file_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "item.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["id", "name"],
		"properties": {
			"id": {"type": "integer", "minimum": 1},
			"name": {"type": "string", "minLength": 2}
		}
	}`)); defer delete(sch)

	// 12 files > wave_cap (8 for --threads 2) mixing valid, schema-invalid, and syntax-invalid inputs.
	files := make([dynamic]string, 0, 12)
	defer {
		for f in files { delete(f) }
		delete(files)
	}
	for i in 0 ..< 12 {
		name := fmt.aprintf("f%02d.json", i); defer delete(name)
		body: string
		switch i % 4 {
		case 0:
			body = fmt.aprintf("{{\"id\": %d, \"name\": \"ok-%d\"}}\n", i + 1, i)
		case 1:
			body = fmt.aprintf("{{\n  \"id\": 0,\n  \"name\": \"ok-%d\"\n}}\n", i)
		case 2:
			body = fmt.aprintf("{{\"id\": %d, \"name\": \"x\"}}\n", i + 1)
		case:
			body = fmt.aprintf("{{\"id\": 0%d, \"name\": \"bad\"}}\n", i)
		}
		p := write_tmp_file(t, dir, name, transmute([]u8)body)
		delete(body)
		append(&files, p)
	}

	// Verify byte-for-byte parity across --threads 1, 2, 4 for lines, basic, json, and sarif reports.
	for rep in ([]string{"lines", "basic", "json", "sarif"}) {
		args1 := make([dynamic]string, 0, len(files) + 8); defer delete(args1)
		append(&args1, "check", "--threads", "1", "--schema", sch, "--report", rep)
		append(&args1, ..files[:])
		r1 := invoke(args1[:]); defer run_out_destroy(&r1)

		for th in ([]string{"2", "4"}) {
			args_p := make([dynamic]string, 0, len(files) + 8); defer delete(args_p)
			append(&args_p, "check", "--threads", th, "--schema", sch, "--report", rep)
			append(&args_p, ..files[:])
			rp := invoke(args_p[:]); defer run_out_destroy(&rp)
			testing.expectf(t, rp.code == r1.code, "check --report %s --threads %s code=%d want=%d", rep, th, rp.code, r1.code)
			testing.expectf(t, rp.stdout == r1.stdout, "check --report %s --threads %s stdout mismatch", rep, th)
			testing.expectf(t, rp.stderr == r1.stderr, "check --report %s --threads %s stderr mismatch", rep, th)
		}
	}

	// Verify baseline update + baseline check parity under --threads 4.
	bl := join_path(t, dir, "bl.json"); defer delete(bl)
	{
		args_u := make([dynamic]string, 0, len(files) + 6); defer delete(args_u)
		append(&args_u, "check", "--threads", "4", "--schema", sch, "--update-baseline", bl)
		append(&args_u, ..files[:4])
		ru := invoke(args_u[:]); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)

		args_b1 := make([dynamic]string, 0, len(files) + 8); defer delete(args_b1)
		append(&args_b1, "check", "--threads", "1", "--schema", sch, "--baseline", bl)
		append(&args_b1, ..files[:])
		rb1 := invoke(args_b1[:]); defer run_out_destroy(&rb1)

		args_b4 := make([dynamic]string, 0, len(files) + 8); defer delete(args_b4)
		append(&args_b4, "check", "--threads", "4", "--schema", sch, "--baseline", bl)
		append(&args_b4, ..files[:])
		rb4 := invoke(args_b4[:]); defer run_out_destroy(&rb4)

		testing.expect_value(t, rb4.code, rb1.code)
		testing.expect_value(t, rb4.stdout, rb1.stdout)
		testing.expect_value(t, rb4.stderr, rb1.stderr)
		testing.expect(t, strings.contains(rb4.stderr, "^\n"), rb4.stderr)
	}

	// Verify syntax-only check with --dups refuse and missing file preserves exact ordering and exit 2.
	{
		dup_f := write_tmp_file(t, dir, "dup.json", transmute([]u8)string(`{"a":1,"a":2}` + "\n")); defer delete(dup_f)
		miss_f := join_path(t, dir, "missing.json"); defer delete(miss_f)

		args1 := []string{"check", "--threads", "1", "--dups", "refuse", files[0], dup_f, miss_f, files[3]}
		args4 := []string{"check", "--threads", "4", "--dups", "refuse", files[0], dup_f, miss_f, files[3]}
		r1 := invoke(args1); defer run_out_destroy(&r1)
		r4 := invoke(args4); defer run_out_destroy(&r4)
		testing.expect_value(t, r1.code, 2)
		testing.expect_value(t, r4.code, r1.code)
		testing.expect_value(t, r4.stdout, r1.stdout)
		testing.expect_value(t, r4.stderr, r1.stderr)
	}
}

@(test)
parallel_fmt_multi_file_parity_and_in_place :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 12 files mixing unformatted, already-formatted, and invalid JSON.
	files := make([dynamic]string, 0, 12)
	defer {
		for f in files { delete(f) }
		delete(files)
	}
	for i in 0 ..< 12 {
		name := fmt.aprintf("doc%02d.json", i); defer delete(name)
		body: string
		switch i % 3 {
		case 0:
			body = fmt.aprintf("{{\"b\":%d,\"a\":true}}\n", i)
		case 1:
			body = fmt.aprintf("{{\n  \"a\": true,\n  \"b\": %d\n}}\n", i)
		case:
			body = fmt.aprintf("{{\"bad\": 0%d}}\n", i)
		}
		p := write_tmp_file(t, dir, name, transmute([]u8)body)
		delete(body)
		append(&files, p)
	}

	// 1. stdout fmt, --check, --check --report json, and --diff must match --threads 1 byte-for-byte.
	modes := [?][]string{
		{"--sort-keys"},
		{"--check", "--sort-keys"},
		{"--check", "--sort-keys", "--report", "json"},
		{"--diff", "--sort-keys"},
	}
	for mode in modes {
		a1 := make([dynamic]string, 0, len(files) + 8); defer delete(a1)
		append(&a1, "fmt", "--threads", "1")
		append(&a1, ..mode)
		append(&a1, ..files[:])
		r1 := invoke(a1[:]); defer run_out_destroy(&r1)

		for th in ([]string{"2", "4"}) {
			ap := make([dynamic]string, 0, len(files) + 8); defer delete(ap)
			append(&ap, "fmt", "--threads", th)
			append(&ap, ..mode)
			append(&ap, ..files[:])
			rp := invoke(ap[:]); defer run_out_destroy(&rp)
			testing.expectf(t, rp.code == r1.code, "fmt %v --threads %s code=%d want=%d", mode, th, rp.code, r1.code)
			testing.expectf(t, rp.stdout == r1.stdout, "fmt %v --threads %s stdout mismatch", mode, th)
			testing.expectf(t, rp.stderr == r1.stderr, "fmt %v --threads %s stderr mismatch", mode, th)
		}
	}

	// 2. `--in-place` on two identical directory trees (`--threads 1` vs `--threads 4`) produces identical files and summary.
	d1 := join_path(t, dir, "ip1"); defer delete(d1)
	d4 := join_path(t, dir, "ip4"); defer delete(d4)
	testing.expect(t, os.make_directory(d1) == nil, "mkdir ip1")
	testing.expect(t, os.make_directory(d4) == nil, "mkdir ip4")

	f1 := make([dynamic]string, 0, 10); defer { for f in f1 { delete(f) }; delete(f1) }
	f4 := make([dynamic]string, 0, 10); defer { for f in f4 { delete(f) }; delete(f4) }
	for i in 0 ..< 10 {
		name := fmt.aprintf("k%02d.json", i); defer delete(name)
		raw := fmt.aprintf("{{\"z\":%d,\"a\":1}}\n", i) if i % 2 == 0 else fmt.aprintf("{{\n  \"a\": 1,\n  \"z\": %d\n}}\n", i)
		p1 := write_tmp_file(t, d1, name, transmute([]u8)raw)
		p4 := write_tmp_file(t, d4, name, transmute([]u8)raw)
		delete(raw)
		append(&f1, p1)
		append(&f4, p4)
	}
	a1 := make([dynamic]string, 0, len(f1) + 5); defer delete(a1)
	append(&a1, "fmt", "--threads", "1", "--in-place", "--sort-keys")
	append(&a1, ..f1[:])
	r1 := invoke(a1[:]); defer run_out_destroy(&r1)

	a4 := make([dynamic]string, 0, len(f4) + 5); defer delete(a4)
	append(&a4, "fmt", "--threads", "4", "--in-place", "--sort-keys")
	append(&a4, ..f4[:])
	r4 := invoke(a4[:]); defer run_out_destroy(&r4)

	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stdout, r1.stdout)
	testing.expect_value(t, r4.stderr, r1.stderr)
	testing.expect_value(t, r4.stderr, "stury: 5 of 10 files changed\n")

	for i in 0 ..< len(f1) {
		b1, e1 := os.read_entire_file(f1[i], context.allocator); testing.expect_value(t, e1, nil); defer delete(b1)
		b4, e4 := os.read_entire_file(f4[i], context.allocator); testing.expect_value(t, e4, nil); defer delete(b4)
		testing.expect_value(t, string(b4), string(b1))
	}

	// 3. Duplicate target paths under `--in-place --threads 4` stay atomic and match `--threads 1` (`1 of 2 files changed`).
	{
		dup_a := write_tmp_file(t, dir, "dup_target.json", transmute([]u8)string(`{"b":1,"a":2}` + "\n")); defer delete(dup_a)
		dup_alias, jerr := filepath.join({dir, ".", "dup_target.json"}, context.allocator); testing.expect_value(t, jerr, nil); defer delete(dup_alias)
		rd := invoke({"fmt", "--threads", "4", "--in-place", "--sort-keys", dup_a, dup_alias})
		defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 0)
		testing.expect_value(t, rd.stderr, "stury: 1 of 2 files changed\n")
		got, gerr := os.read_entire_file(dup_a, context.allocator); testing.expect_value(t, gerr, nil); defer delete(got)
		testing.expect_value(t, string(got), "{\n  \"a\": 2,\n  \"b\": 1\n}\n")
	}
}

@(test)
parallel_each_multi_file_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	files := make([dynamic]string, 0, 12)
	defer {
		for f in files { delete(f) }
		delete(files)
	}
	for i in 0 ..< 12 {
		name := fmt.aprintf("e%02d.json", i); defer delete(name)
		body := fmt.aprintf("{{\"id\": %d, \"tag\": \"t%d\"}}\n", i, i) if i != 7 else string("{\"id\": 07}\n")
		p := write_tmp_file(t, dir, name, transmute([]u8)body)
		if i != 7 { delete(body) }
		append(&files, p)
	}

	// 1. Default `--each` with filename labels, `--no-filename`, `-j`, `-s`, and `--stream` must match `--threads 1`.
	cases := [?][]string{
		{"--each", "-c", ".id"},
		{"--each", "--no-filename", "-c", "{id, tag}"},
		{"--each", "-j", ".tag"},
		{"--each", "-s", "-c", "length"},
		{"--each", "--stream", "-c", "."},
	}
	for flags in cases {
		a1 := make([dynamic]string, 0, len(files) + 8); defer delete(a1)
		append(&a1, "--threads", "1")
		append(&a1, ..flags)
		append(&a1, ..files[:])
		r1 := invoke(a1[:]); defer run_out_destroy(&r1)

		for th in ([]string{"2", "4"}) {
			ap := make([dynamic]string, 0, len(files) + 8); defer delete(ap)
			append(&ap, "--threads", th)
			append(&ap, ..flags)
			append(&ap, ..files[:])
			rp := invoke(ap[:]); defer run_out_destroy(&rp)
			testing.expectf(t, rp.code == r1.code, "--each %v --threads %s code=%d want=%d", flags, th, rp.code, r1.code)
			testing.expectf(t, rp.stdout == r1.stdout, "--each %v --threads %s stdout mismatch", flags, th)
			testing.expectf(t, rp.stderr == r1.stderr, "--each %v --threads %s stderr mismatch", flags, th)
		}
	}

	// 2. `halt_error(7)` mid-wave stops in exact input order without flushing later files in the wave.
	{
		valid_files := files[:6]
		filter := `if .id == 3 then ("stop-3" | halt_error(7)) else .id end`
		a1 := make([dynamic]string, 0, len(valid_files) + 6); defer delete(a1)
		append(&a1, "--threads", "1", "--each", "-c", filter)
		append(&a1, ..valid_files)
		r1 := invoke(a1[:]); defer run_out_destroy(&r1)

		a4 := make([dynamic]string, 0, len(valid_files) + 6); defer delete(a4)
		append(&a4, "--threads", "4", "--each", "-c", filter)
		append(&a4, ..valid_files)
		r4 := invoke(a4[:]); defer run_out_destroy(&r4)

		testing.expect_value(t, r1.code, 7)
		testing.expect_value(t, r4.code, r1.code)
		testing.expect_value(t, r4.stdout, r1.stdout)
		testing.expect_value(t, r4.stderr, r1.stderr)
		testing.expect(t, !strings.contains(r4.stdout, "e04.json"), r4.stdout)
		testing.expect(t, !strings.contains(r4.stdout, "e05.json"), r4.stdout)
	}
}

@(test)
parallel_check_regex_schema_tsan_regression :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Exercises lazy regex automaton compilation (`ready_automaton`) on shared `sc_cache` under `--threads 4`.
	sch := write_tmp_file(t, dir, "slug.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["slug"],
		"properties": {
			"slug": {"type": "string", "pattern": "^[a-z0-9-]+$"}
		},
		"patternProperties": {
			"^x-[a-z]+$": {"type": "string", "pattern": "^[0-9]{2,}$"}
		}
	}`)); defer delete(sch)

	files := make([dynamic]string, 0, 12)
	defer {
		for f in files { delete(f) }
		delete(files)
	}
	for i in 0 ..< 12 {
		name := fmt.aprintf("s%02d.json", i); defer delete(name)
		body := fmt.aprintf("{{\"slug\": \"ok-item-%d\", \"x-val\": \"%02d\"}}\n", i, i + 10) if i % 3 != 0 else fmt.aprintf("{{\"slug\": \"BAD_%d\", \"x-val\": \"no\"}}\n", i)
		p := write_tmp_file(t, dir, name, transmute([]u8)body)
		delete(body)
		append(&files, p)
	}

	a1 := make([dynamic]string, 0, len(files) + 6); defer delete(a1)
	append(&a1, "check", "--threads", "1", "--schema", sch)
	append(&a1, ..files[:])
	r1 := invoke(a1[:]); defer run_out_destroy(&r1)

	a4 := make([dynamic]string, 0, len(files) + 6); defer delete(a4)
	append(&a4, "check", "--threads", "4", "--schema", sch)
	append(&a4, ..files[:])
	r4 := invoke(a4[:]); defer run_out_destroy(&r4)

	testing.expect_value(t, r1.code, 1)
	testing.expect_value(t, r4.code, r1.code)
	testing.expect_value(t, r4.stdout, r1.stdout)
	testing.expect_value(t, r4.stderr, r1.stderr)
}

@(test)
parallel_each_stury_toml_and_rawfile_regression :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `stury.toml` rules + `--each -s --threads 4` exercises `detect_file_spec` allocator path under TSan.
	cfg_p := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
		"version = 1\n[[rules]]\nfiles = [\"*.cfg\"]\nformat = \"jsonc\"\n",
	)); defer delete(cfg_p)

	files := make([dynamic]string, 0, 8)
	defer {
		for f in files { delete(f) }
		delete(files)
	}
	for i in 0 ..< 8 {
		name := fmt.aprintf("c%02d.cfg", i); defer delete(name)
		body := fmt.aprintf("// comment %d\n{{\"id\": %d,}}\n", i, i)
		p := write_tmp_file(t, dir, name, transmute([]u8)body)
		delete(body)
		append(&files, p)
	}

	run_cfg :: proc(args: []string, cwd: string) -> Run_Out {
		ob := strings.builder_make()
		eb := strings.builder_make()
		code := cli.run_cli(args, nil, strings.to_writer(&ob), strings.to_writer(&eb), discover_config = true, config_cwd = cwd)
		return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
	}

	a1 := make([dynamic]string, 0, len(files) + 6); defer delete(a1)
	append(&a1, "--threads", "1", "--each", "-s", "-c", ".[0].id")
	append(&a1, ..files[:])
	r1 := run_cfg(a1[:], dir); defer run_out_destroy(&r1)

	a4 := make([dynamic]string, 0, len(files) + 6); defer delete(a4)
	append(&a4, "--threads", "4", "--each", "-s", "-c", ".[0].id")
	append(&a4, ..files[:])
	r4 := run_cfg(a4[:], dir); defer run_out_destroy(&r4)

	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r4.code, r1.code)
	testing.expect_value(t, r4.stdout, r1.stdout)
	testing.expect_value(t, r4.stderr, r1.stderr)

	// 2. `--each --threads 4` with `--rawfile` and `--slurpfile` borrows parent preloaded vars without re-opening.
	raw_f := write_tmp_file(t, dir, "prefix.txt", transmute([]u8)string("pfx:")); defer delete(raw_f)
	slurp_f := write_tmp_file(t, dir, "meta.json", transmute([]u8)string(`{"k":10}`)); defer delete(slurp_f)
	jfiles := make([dynamic]string, 0, 6)
	defer {
		for f in jfiles { delete(f) }
		delete(jfiles)
	}
	for i in 0 ..< 6 {
		name := fmt.aprintf("v%02d.json", i); defer delete(name)
		body := fmt.aprintf("{{\"n\": %d}}\n", i)
		p := write_tmp_file(t, dir, name, transmute([]u8)body)
		delete(body)
		append(&jfiles, p)
	}

	rf1 := make([dynamic]string, 0, len(jfiles) + 12); defer delete(rf1)
	append(&rf1, "--threads", "1", "--each", "--no-filename", "-c", "--rawfile", "p", raw_f, "--slurpfile", "m", slurp_f, `"\($p)\(.n + $m[0].k)"`)
	append(&rf1, ..jfiles[:])
	rr1 := invoke(rf1[:]); defer run_out_destroy(&rr1)

	rf4 := make([dynamic]string, 0, len(jfiles) + 12); defer delete(rf4)
	append(&rf4, "--threads", "4", "--each", "--no-filename", "-c", "--rawfile", "p", raw_f, "--slurpfile", "m", slurp_f, `"\($p)\(.n + $m[0].k)"`)
	append(&rf4, ..jfiles[:])
	rr4 := invoke(rf4[:]); defer run_out_destroy(&rr4)

	testing.expect_value(t, rr1.code, 0)
	testing.expect_value(t, rr4.code, rr1.code)
	testing.expect_value(t, rr4.stdout, rr1.stdout)
	testing.expect_value(t, rr4.stderr, rr1.stderr)
}

@(test)
parallel_each_yaml_deterministic :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	files := make([dynamic]string, 0, 6)
	defer {
		for p in files { delete(p) }
		delete(files)
	}
	for i in 0 ..< 6 {
		name := fmt.aprintf("f%d.json", i); defer delete(name)
		body := fmt.aprintf(`{{"id":%d,"k":"v%d"}}`, i, i); defer delete(body)
		append(&files, write_tmp_file(t, dir, name, transmute([]u8)body))
	}

	args1 := make([dynamic]string, 0, 14); defer delete(args1)
	append(&args1, "--threads", "1", "--each", "--no-filename", "--to", "yaml", ".")
	append(&args1, ..files[:])
	r1 := invoke(args1[:]); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect(t, !strings.has_prefix(r1.stdout, "---\n"), r1.stdout)

	args4 := make([dynamic]string, 0, 14); defer delete(args4)
	append(&args4, "--threads", "4", "--each", "--no-filename", "--to", "yaml", ".")
	append(&args4, ..files[:])
	for _ in 0 ..< 5 {
		r4 := invoke(args4[:]); defer run_out_destroy(&r4)
		testing.expect_value(t, r4.code, 0)
		testing.expect_value(t, r4.stdout, r1.stdout)
	}
}

@(test)
each_where_no_doubled_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	f1 := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":10}` + "\n")); defer delete(f1)
	f2 := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"a":20}` + "\n")); defer delete(f2)

	want_default := fmt.aprintf("%s:1:6: 10\n%s:1:6: 20\n", f1, f2); defer delete(want_default)

	// Serial `--each --where` does not double the filename prefix.
	r1 := invoke({"--threads", "1", "--each", "--where", "-c", ".a", f1, f2}); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, want_default)

	// Parallel `--threads 4` matches serial output identically.
	r4 := invoke({"--threads", "4", "--each", "--where", "-c", ".a", f1, f2}); defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stdout, want_default)

	// `--each --where --no-filename` omits the filename while preserving `line:col: `.
	rnf := invoke({"--each", "--where", "--no-filename", "-c", ".a", f1, f2}); defer run_out_destroy(&rnf)
	testing.expect_value(t, rnf.code, 0)
	testing.expect_value(t, rnf.stdout, "1:6: 10\n1:6: 20\n")

	// `--each --where -j` does not double the filename prefix under join output.
	rj := invoke({"--each", "--where", "-j", ".a", f1, f2}); defer run_out_destroy(&rj)
	testing.expect_value(t, rj.code, 0)
	want_join := fmt.aprintf("%s:1:6: 10%s:1:6: 20", f1, f2); defer delete(want_join)
	testing.expect_value(t, rj.stdout, want_join)

	// Synthesized computed value under `--each --where` falls back to record origin (`file:line:col (computed): `)
	// without doubling the filename prefix (and omits filename under `--no-filename`).
	rsyn := invoke({"--each", "--where", "-c", ".a + 1", f1, f2}); defer run_out_destroy(&rsyn)
	testing.expect_value(t, rsyn.code, 0)
	want_syn := fmt.aprintf("%s:1:1 (computed): 11\n%s:1:1 (computed): 21\n", f1, f2); defer delete(want_syn)
	testing.expect_value(t, rsyn.stdout, want_syn)

	rsyn_nf := invoke({"--each", "--where", "--no-filename", "-c", ".a + 1", f1, f2}); defer run_out_destroy(&rsyn_nf)
	testing.expect_value(t, rsyn_nf.code, 0)
	testing.expect_value(t, rsyn_nf.stdout, "1:1 (computed): 11\n1:1 (computed): 21\n")
}
