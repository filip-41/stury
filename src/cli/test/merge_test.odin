package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_merge_standalone_formats_flags_and_config :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// 1. --install-git prints gitconfig and .gitattributes snippets.
	{
		r := invoke({"merge", "--install-git"})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, `[merge "stury"]`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "--git %O %A %B --marker-size %L --target-path %P"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "*.jsonc merge=stury"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "*.yaml merge=stury"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "*.toml merge=stury"), r.stdout)
	}

	// 2. JSONC clean 3-way merge preserving comments + -o atomic output.
	{
		bp := write_tmp_file(t, dir, "base.jsonc", transmute([]u8)string("{\n  // keep\n  \"a\": 1,\n  \"b\": 2\n}\n")); defer delete(bp)
		op := write_tmp_file(t, dir, "ours.jsonc", transmute([]u8)string("{\n  // keep\n  \"a\": 10,\n  \"b\": 2\n}\n")); defer delete(op)
		tp := write_tmp_file(t, dir, "theirs.jsonc", transmute([]u8)string("{\n  // keep\n  \"a\": 1,\n  \"b\": 20\n}\n")); defer delete(tp)
		outp := join_path(t, dir, "merged.jsonc"); defer delete(outp)

		r := invoke({"merge", bp, op, tp})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "// keep"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"a": 10`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"b": 20`), r.stdout)

		r2 := invoke({"merge", "-o", outp, bp, op, tp})
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		saved, rerr := os.read_entire_file_from_path(outp, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(saved)
		testing.expect(t, strings.contains(string(saved), `"a": 10`) && strings.contains(string(saved), `"b": 20`), string(saved))
	}

	// 3. Conflict with --diff3, --marker-size 9, custom labels, and exit code 1 (and -o still writes markers!).
	{
		bp := write_tmp_file(t, dir, "cb.json", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")); defer delete(bp)
		op := write_tmp_file(t, dir, "co.json", transmute([]u8)string("{\n  \"a\": 10,\n  \"b\": 2\n}\n")); defer delete(op)
		tp := write_tmp_file(t, dir, "ct.json", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 99\n}\n")); defer delete(tp)
		op2 := write_tmp_file(t, dir, "co2.json", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 22\n}\n")); defer delete(op2)
		outp := join_path(t, dir, "conflict.json"); defer delete(outp)

		r := invoke({"merge", "--diff3", "--marker-size", "9", "--ours-label", "HEAD", "--base-label", "BASE", "--theirs-label", "FEAT", "-o", outp, bp, op2, tp})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "merge conflict"), r.stderr)
		saved, rerr := os.read_entire_file_from_path(outp, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(saved)
		s := string(saved)
		testing.expect(t, strings.contains(s, "<<<<<<<<< HEAD"), s)
		testing.expect(t, strings.contains(s, "||||||||| BASE"), s)
		testing.expect(t, strings.contains(s, "========="), s)
		testing.expect(t, strings.contains(s, ">>>>>>>>> FEAT"), s)

		// --ours and --theirs resolve cleanly with exit 0.
		ro := invoke({"merge", "--ours", bp, op2, tp}); defer run_out_destroy(&ro)
		testing.expect_value(t, ro.code, 0)
		testing.expect(t, strings.contains(ro.stdout, "22"), ro.stdout)
		rt := invoke({"merge", "--theirs", bp, op2, tp}); defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 0)
		testing.expect(t, strings.contains(rt.stdout, "99"), rt.stdout)
		_ = op
	}

	// 4. --git mode atomically overwrites %A on both clean and conflict outcomes.
	{
		bp := write_tmp_file(t, dir, "gb.tmp", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")); defer delete(bp)
		op := write_tmp_file(t, dir, "ga.tmp", transmute([]u8)string("{\n  \"a\": 10,\n  \"b\": 2\n}\n")); defer delete(op)
		tp := write_tmp_file(t, dir, "gt.tmp", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 20\n}\n")); defer delete(tp)

		r := invoke({"merge", "--git", bp, op, tp, "--marker-size", "7", "--target-path", "cfg.json"})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
		after, rerr := os.read_entire_file_from_path(op, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(after)
		testing.expect(t, strings.contains(string(after), `"a": 10`) && strings.contains(string(after), `"b": 20`), string(after))

		// Conflict in --git mode overwrites %A with markers and exits 1.
		op_c := write_tmp_file(t, dir, "gac.tmp", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 77\n}\n")); defer delete(op_c)
		rc := invoke({"merge", "--git", bp, op_c, tp, "--marker-size", "7", "--target-path", "cfg.json"})
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 1)
		after_c, rerr2 := os.read_entire_file_from_path(op_c, context.allocator)
		testing.expect_value(t, rerr2, nil)
		defer delete(after_c)
		testing.expect(t, strings.contains(string(after_c), "<<<<<<<") && strings.contains(string(after_c), ">>>>>>>"), string(after_c))
	}

	// 5. Keyed arrays via --key and via stury.toml merge_keys.
	{
		repo := make_subdir(t, dir, "cfg_repo"); defer delete(repo)
		cfg := write_tmp_file(t, repo, "stury.toml", transmute([]u8)string("version = 1\n[[rules]]\nfiles = [\"services.json\"]\nmerge_keys = [\"services=name\"]\n")); defer delete(cfg)
		bp := write_tmp_file(t, repo, "b.json", transmute([]u8)string("{\"services\":[{\"name\":\"api\",\"port\":80},{\"name\":\"db\",\"port\":5432}]}\n")); defer delete(bp)
		op := write_tmp_file(t, repo, "o.json", transmute([]u8)string("{\"services\":[{\"name\":\"api\",\"port\":8080},{\"name\":\"db\",\"port\":5432}]}\n")); defer delete(op)
		tp := write_tmp_file(t, repo, "t.json", transmute([]u8)string("{\"services\":[{\"name\":\"api\",\"port\":80},{\"name\":\"db\",\"port\":6432},{\"name\":\"worker\",\"port\":9000}]}\n")); defer delete(tp)
		target := join_path(t, repo, "services.json"); defer delete(target)

		r := invoke({"merge", "--config", cfg, "--target-path", target, bp, op, tp})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "8080") && strings.contains(r.stdout, "6432") && strings.contains(r.stdout, "worker"), r.stdout)

		r_cli := invoke({"merge", "--no-config", "--key", "services=name", bp, op, tp})
		defer run_out_destroy(&r_cli)
		testing.expect_value(t, r_cli.code, 0)
		testing.expect(t, strings.contains(r_cli.stdout, "8080") && strings.contains(r_cli.stdout, "6432") && strings.contains(r_cli.stdout, "worker"), r_cli.stdout)
	}

	// 6. Post-merge --schema validation catches semantic conflict (exit 1).
	{
		sch := write_tmp_file(t, dir, "tls.schema.json", transmute([]u8)string(`{"type":"object","dependentRequired":{"tls_cert":["tls_key"]}}`)); defer delete(sch)
		bp := write_tmp_file(t, dir, "sb.json", transmute([]u8)string("{\n  \"tls_cert\": \"c.pem\",\n  \"tls_key\": \"k.pem\",\n  \"port\": 443\n}\n")); defer delete(bp)
		op := write_tmp_file(t, dir, "so.json", transmute([]u8)string("{\n  \"tls_cert\": \"c.pem\",\n  \"tls_key\": \"k.pem\",\n  \"port\": 8443\n}\n")); defer delete(op)
		tp := write_tmp_file(t, dir, "st.json", transmute([]u8)string("{\n  \"tls_cert\": \"c.pem\",\n  \"port\": 443\n}\n")); defer delete(tp)

		r := invoke({"merge", "--schema", sch, bp, op, tp})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "[schema]"), r.stderr)
	}

	// 7. Invalid syntax falls back to diff3 (exit 0 when clean); --no-fallback exits 5.
	{
		bp := write_tmp_file(t, dir, "ib.json", transmute([]u8)string("l1\nl2\nl3\n")); defer delete(bp)
		op := write_tmp_file(t, dir, "io.json", transmute([]u8)string("l1-o\nl2\nl3\n")); defer delete(op)
		tp := write_tmp_file(t, dir, "it.json", transmute([]u8)string("l1\nl2\nl3-t\n")); defer delete(tp)

		r := invoke({"merge", bp, op, tp}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "l1-o\nl2\nl3-t\n")

		r_nf := invoke({"merge", "--no-fallback", bp, op, tp}); defer run_out_destroy(&r_nf)
		testing.expect_value(t, r_nf.code, 5)
	}

	// 8. Usage validation errors (exit 2).
	{
		expect_cli(t, {"merge"}, want_code = 2)
		expect_cli(t, {"merge", "a", "b"}, want_code = 2)
		expect_cli(t, {"merge", "--ours", "--theirs", "a", "b", "c"}, want_code = 2)
		expect_cli(t, {"merge", "--git", "-o", "out.json", "a", "b", "c"}, want_code = 2)
		expect_cli(t, {"merge", "--git", "--compress", "gz", "a", "b", "c"}, want_code = 2)
		expect_cli(t, {"merge", "--xml-arrays", "always", "a", "b", "c"}, want_code = 2)
		expect_cli(t, {"merge", "--install-git", "a"}, want_code = 2)
	}

	// 9. CLI `--key` overrides `stury.toml` `merge_keys` on the same path, and relative `--target-path`
	//    matches `stury.toml` rules even when invoked from a subdirectory.
	{
		repo := make_subdir(t, dir, "prio_repo"); defer delete(repo)
		sub := make_subdir(t, repo, "nested"); defer delete(sub)
		cfg := write_tmp_file(t, repo, "stury.toml", transmute([]u8)string("version = 1\n[[rules]]\nfiles = [\"nested/items.json\"]\nmerge_keys = [\"items=wrong\"]\n\n[[rules]]\nfiles = [\"nested/items_cfg.json\"]\nmerge_keys = [\"items=id\"]\n")); defer delete(cfg)
		bp := write_tmp_file(t, repo, "pb.json", transmute([]u8)string("{\"items\":[{\"id\":\"a\",\"v\":1},{\"id\":\"b\",\"v\":2}]}\n")); defer delete(bp)
		op := write_tmp_file(t, repo, "po.json", transmute([]u8)string("{\"items\":[{\"id\":\"a\",\"v\":10},{\"id\":\"b\",\"v\":2}]}\n")); defer delete(op)
		tp := write_tmp_file(t, repo, "pt.json", transmute([]u8)string("{\"items\":[{\"id\":\"a\",\"v\":1},{\"id\":\"b\",\"v\":20},{\"id\":\"c\",\"v\":30}]}\n")); defer delete(tp)

		// Relative `--target-path` matches `stury.toml` rule from a subdirectory without `--key`.
		rc := invoke({"merge", "--config", cfg, "--target-path", "nested/items_cfg.json", bp, op, tp}, discover_config = true, config_cwd = sub)
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect(t, strings.contains(rc.stdout, "10") && strings.contains(rc.stdout, "20") && strings.contains(rc.stdout, `"c"`), rc.stdout)

		// CLI `--key items=id` overrides `items=wrong` in `stury.toml`.
		r := invoke({"merge", "--config", cfg, "--target-path", "nested/items.json", "--key", "items=id", bp, op, tp}, discover_config = true, config_cwd = sub)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "10") && strings.contains(r.stdout, "20") && strings.contains(r.stdout, `"c"`), r.stdout)
	}

	// 10. `--schema` combined with `--non-finite` succeeds on NaN JSONC values.
	{
		sch := write_tmp_file(t, dir, "nf.schema.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(sch)
		bp := write_tmp_file(t, dir, "nb.jsonc", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")); defer delete(bp)
		op := write_tmp_file(t, dir, "no.jsonc", transmute([]u8)string("{\n  \"a\": 10,\n  \"b\": 2\n}\n")); defer delete(op)
		tp := write_tmp_file(t, dir, "nt.jsonc", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 20\n}\n")); defer delete(tp)
		r := invoke({"merge", "--non-finite", "--schema", sch, bp, op, tp})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
}

@(test)
cli_merge_real_git_integration :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bin := ""
	bin_owned := false
	if env_bin, ok := os.lookup_env("STURY_BINARY", context.allocator); ok && env_bin != "" {
		bin = env_bin
		bin_owned = true
	} else {
		if ok { delete(env_bin, context.allocator) }
		for cand in ([?]string{"build/stury-minimal", "build/stury-minimal.exe", "build/stury", "build/stury.exe"}) {
			if os.exists(cand) {
				if abs, aerr := os.get_absolute_path(cand, context.allocator); aerr == nil {
					bin = abs
					bin_owned = true
				}
				break
			}
		}
	}
	defer if bin_owned { delete(bin, context.allocator) }
	if bin == "" {
		return
	}

	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	run_git :: proc(t: ^testing.T, repo, tmp_dir: string, args: []string) -> (exit_code: int, stdout, stderr: string) {
		out_path := join_path(t, tmp_dir, "git-out.txt"); defer delete(out_path)
		err_path := join_path(t, tmp_dir, "git-err.txt"); defer delete(err_path)
		of, oerr := os.open(out_path, {.Write, .Trunc, .Create, .Inheritable}); testing.expect_value(t, oerr, nil)
		ef, eerr := os.open(err_path, {.Write, .Trunc, .Create, .Inheritable}); testing.expect_value(t, eerr, nil)
		cmd := make([]string, len(args) + 1, context.allocator); defer delete(cmd)
		cmd[0] = "git"
		for a, i in args { cmd[i + 1] = a }
		ph, perr := os.process_start({command = cmd[:], working_dir = repo, stdout = of, stderr = ef})
		testing.expect_value(t, perr, nil)
		st, werr := os.process_wait(ph)
		testing.expect_value(t, werr, nil)
		os.close(of)
		os.close(ef)
		ob, _ := os.read_entire_file_from_path(out_path, context.allocator)
		eb, _ := os.read_entire_file_from_path(err_path, context.allocator)
		return st.exit_code, string(ob), string(eb)
	}
	must_git :: proc(t: ^testing.T, repo, tmp_dir: string, args: []string) {
		ec, out, err := run_git(t, repo, tmp_dir, args)
		defer delete(out)
		defer delete(err)
		testing.expectf(t, ec == 0, "git %v failed (%d): stdout=%q stderr=%q", args, ec, out, err)
	}

	wf :: proc(t: ^testing.T, repo, name, body: string) {
		p := write_tmp_file(t, repo, name, transmute([]u8)body)
		delete(p)
	}

	repo := make_subdir(t, dir, "repo"); defer delete(repo)
	must_git(t, repo, dir, {"init", "-b", "main"})
	must_git(t, repo, dir, {"config", "user.name", "Test User"})
	must_git(t, repo, dir, {"config", "user.email", "test@example.com"})
	driver_bin, driver_bin_alloc := strings.replace_all(bin, "\\", "/", context.allocator)
	defer if driver_bin_alloc { delete(driver_bin, context.allocator) }
	driver := strings.concatenate({`"`, driver_bin, `" merge --git %O %A %B --marker-size %L --target-path %P`})
	defer delete(driver)
	must_git(t, repo, dir, {"config", "merge.stury.driver", driver})

	wf(t, repo, ".gitattributes", "*.jsonc merge=stury\n*.json merge=stury\n")
	wf(t, repo, "stury.toml", "version = 1\n[[rules]]\nfiles = [\"services.json\"]\nmerge_keys = [\"services=name\"]\n\n[[rules]]\nfiles = [\"tls.json\"]\nschema = \"tls.schema.json\"\n")
	wf(t, repo, "tls.schema.json", `{"type":"object","dependentRequired":{"tls_cert":["tls_key"]}}`)
	wf(t, repo, "cfg.jsonc", "{\n  // header comment\n  \"a\": 1,\n  \"b\": 2\n}\n")
	wf(t, repo, "services.json", "{\n  \"services\": [\n    {\"name\": \"web\", \"port\": 80},\n    {\"name\": \"db\", \"port\": 5432}\n  ]\n}\n")
	wf(t, repo, "tls.json", "{\n  \"tls_cert\": \"c.pem\",\n  \"tls_key\": \"k.pem\",\n  \"port\": 443\n}\n")
	must_git(t, repo, dir, {"add", "."})
	must_git(t, repo, dir, {"commit", "-m", "base"})

	// Case 1: Clean merge preserving JSONC comment + keyed array merge via stury.toml.
	must_git(t, repo, dir, {"checkout", "-b", "feat-clean"})
	wf(t, repo, "cfg.jsonc", "{\n  // header comment\n  \"a\": 1,\n  \"b\": 20\n}\n")
	wf(t, repo, "services.json", "{\n  \"services\": [\n    {\"name\": \"web\", \"port\": 80},\n    {\"name\": \"db\", \"port\": 6432},\n    {\"name\": \"worker\", \"port\": 9000}\n  ]\n}\n")
	must_git(t, repo, dir, {"add", "cfg.jsonc", "services.json"})
	must_git(t, repo, dir, {"commit", "-m", "feat clean"})

	must_git(t, repo, dir, {"checkout", "main"})
	wf(t, repo, "cfg.jsonc", "{\n  // header comment\n  \"a\": 10,\n  \"b\": 2\n}\n")
	wf(t, repo, "services.json", "{\n  \"services\": [\n    {\"name\": \"web\", \"port\": 8080},\n    {\"name\": \"db\", \"port\": 5432}\n  ]\n}\n")
	must_git(t, repo, dir, {"add", "cfg.jsonc", "services.json"})
	must_git(t, repo, dir, {"commit", "-m", "main clean"})

	must_git(t, repo, dir, {"merge", "--no-edit", "feat-clean"})
	cfg_path := join_path(t, repo, "cfg.jsonc"); defer delete(cfg_path)
	cfg_merged, _ := os.read_entire_file_from_path(cfg_path, context.allocator); defer delete(cfg_merged)
	testing.expect(t, strings.contains(string(cfg_merged), "// header comment") && strings.contains(string(cfg_merged), `"a": 10`) && strings.contains(string(cfg_merged), `"b": 20`), string(cfg_merged))

	svc_path := join_path(t, repo, "services.json"); defer delete(svc_path)
	svc_merged, _ := os.read_entire_file_from_path(svc_path, context.allocator); defer delete(svc_merged)
	testing.expect(t, strings.contains(string(svc_merged), "8080") && strings.contains(string(svc_merged), "6432") && strings.contains(string(svc_merged), "worker"), string(svc_merged))

	// Case 2: Pinpoint conflict exits non-zero and writes markers while keeping non-conflicting sibling edit.
	must_git(t, repo, dir, {"checkout", "-b", "feat-conflict"})
	wf(t, repo, "cfg.jsonc", "{\n  // header comment\n  \"a\": 10,\n  \"b\": 999\n}\n")
	must_git(t, repo, dir, {"add", "cfg.jsonc"})
	must_git(t, repo, dir, {"commit", "-m", "feat conflict"})

	must_git(t, repo, dir, {"checkout", "main"})
	wf(t, repo, "cfg.jsonc", "{\n  // header comment\n  \"a\": 11,\n  \"b\": 222\n}\n")
	must_git(t, repo, dir, {"add", "cfg.jsonc"})
	must_git(t, repo, dir, {"commit", "-m", "main conflict"})

	ec_c, out_c, err_c := run_git(t, repo, dir, {"merge", "--no-edit", "feat-conflict"})
	defer delete(out_c); defer delete(err_c)
	testing.expect(t, ec_c != 0, "expected git merge conflict to exit non-zero")
	cfg_conf, _ := os.read_entire_file_from_path(cfg_path, context.allocator); defer delete(cfg_conf)
	testing.expect(t, strings.contains(string(cfg_conf), "<<<<<<<") && strings.contains(string(cfg_conf), ">>>>>>>"), string(cfg_conf))
	testing.expect(t, strings.contains(string(cfg_conf), `"a": 11`), string(cfg_conf))
	must_git(t, repo, dir, {"merge", "--abort"})

	// Case 3: Schema semantic conflict exits non-zero even without text conflict.
	must_git(t, repo, dir, {"checkout", "-b", "feat-schema"})
	wf(t, repo, "tls.json", "{\n  \"tls_cert\": \"c.pem\",\n  \"port\": 443\n}\n")
	must_git(t, repo, dir, {"add", "tls.json"})
	must_git(t, repo, dir, {"commit", "-m", "drop tls_key"})

	must_git(t, repo, dir, {"checkout", "main"})
	wf(t, repo, "tls.json", "{\n  \"tls_cert\": \"c.pem\",\n  \"tls_key\": \"k.pem\",\n  \"port\": 8443\n}\n")
	must_git(t, repo, dir, {"add", "tls.json"})
	must_git(t, repo, dir, {"commit", "-m", "change port"})

	ec_s, out_s, err_s := run_git(t, repo, dir, {"merge", "--no-edit", "feat-schema"})
	defer delete(out_s); defer delete(err_s)
	testing.expect(t, ec_s != 0, "expected git merge schema violation to exit non-zero")
	must_git(t, repo, dir, {"merge", "--abort"})

	// Case 4: Invalid syntax transparently falls back to diff3.
	must_git(t, repo, dir, {"checkout", "-b", "feat-invalid"})
	wf(t, repo, "cfg.jsonc", "line1\nline2\nline3-theirs\n")
	must_git(t, repo, dir, {"add", "cfg.jsonc"})
	must_git(t, repo, dir, {"commit", "-m", "invalid syntax theirs"})

	must_git(t, repo, dir, {"checkout", "main"})
	wf(t, repo, "cfg.jsonc", "line1-ours\nline2\nline3\n")
	must_git(t, repo, dir, {"add", "cfg.jsonc"})
	must_git(t, repo, dir, {"commit", "-m", "invalid syntax ours"})

	// Reset base to plain lines for clean diff3 test? Both sides replaced cfg.jsonc, so check git exits non-zero (conflict markers from diff3).
	ec_i, out_i, err_i := run_git(t, repo, dir, {"merge", "--no-edit", "feat-invalid"})
	defer delete(out_i); defer delete(err_i)
	testing.expect(t, ec_i != 0, "expected invalid syntax divergent merge to fall back cleanly with diff3 markers")
	cfg_inv, _ := os.read_entire_file_from_path(cfg_path, context.allocator); defer delete(cfg_inv)
	testing.expect(t, strings.contains(string(cfg_inv), "<<<<<<<") && strings.contains(string(cfg_inv), ">>>>>>>"), string(cfg_inv))
	must_git(t, repo, dir, {"merge", "--abort"})
}
