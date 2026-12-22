package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(private = "file")
has_internal_leak :: proc(stderr: string) -> (bad: string, found: bool) {
	needles := [?]string{
		"tape.Fault",
		"Refusal{",
		"Allocator_Error",
		"Error_Kind.",
		"panic",
		"Segmentation",
	}
	for n in needles {
		if strings.contains(stderr, n) {
			return n, true
		}
	}
	return "", false
}

@(test)
cli_messy_real_world_corpus_gauntlet :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// 1. Piped CSV & TSV without `--from`.
	{
		csv_in := "id,name,score\n1,ada,95\n2,bob,80\n"
		r := invoke_str({"--infer", "-c", "map(select(.score > 85) | .name)"}, csv_in, alloc)
		defer run_out_destroy(&r, alloc)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "[\"ada\"]\n")

		tsv_in := "id\tname\n1\tada\n2\tbob\n"
		rt := invoke_str({"-c", ".[1].name"}, tsv_in, alloc)
		defer run_out_destroy(&rt, alloc)
		testing.expect_value(t, rt.code, 0)
		testing.expect_value(t, rt.stdout, "\"bob\"\n")
	}

	// 2. BOM + CRLF CSV without `--from`.
	{
		bom_csv := "\xef\xbb\xbfid,name\r\n1,ada\r\n2,grace\r\n"
		r := invoke_str({"-c", "length"}, bom_csv, alloc)
		defer run_out_destroy(&r, alloc)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "2\n")
	}

	// 3. Multi-doc K8s-style YAML with anchors, merge keys, comments, blank separator, CRLF.
	{
		k8s := "# base defaults\r\napiVersion: v1\r\nkind: ConfigMap\r\nmetadata:\r\n  name: base\r\n---\r\n---\r\napiVersion: apps/v1\r\nkind: Deployment\r\nx-env: &env\r\n  LOG: info\r\nmetadata:\r\n  name: web\r\n  labels:\r\n    <<: *env\r\n    app: web\r\n"
		r := invoke_str({"--from", "yaml:merge", "-c", "select(.kind == \"Deployment\") | .metadata.labels.LOG"}, k8s, alloc)
		defer run_out_destroy(&r, alloc)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"info\"\n")
	}

	// 4. OpenAPI-style JSON -> schema infer -> schema sample -> check.
	{
		tmp, terr := os.make_directory_temp("", "stury-c2-oa-*", alloc)
		testing.expect_value(t, terr, nil)
		defer {
			_ = os.remove_all(tmp)
			delete(tmp, alloc)
		}
		oa := `{"openapi":"3.1.0","info":{"title":"demo","version":"1.0"},"paths":{"/ping":{"get":{"summary":"ok"}}}}`
		in_p := fmt.tprintf("%s/api.json", tmp)
		sc_p := fmt.tprintf("%s/schema.json", tmp)
		_ = os.write_entire_file(in_p, transmute([]u8)oa)
		ri := invoke({"schema", "infer", in_p}, nil, alloc = alloc)
		defer run_out_destroy(&ri, alloc)
		testing.expect_value(t, ri.code, 0)
		_ = os.write_entire_file(sc_p, transmute([]u8)ri.stdout)

		rs := invoke({"schema", "sample", "--seed", "7", "--count", "1", "-c", sc_p}, nil, alloc = alloc)
		defer run_out_destroy(&rs, alloc)
		testing.expect_value(t, rs.code, 0)
		testing.expect(t, len(rs.stdout) > 2)

		rc := invoke({"check", "--schema", sc_p, in_p}, nil, alloc = alloc)
		defer run_out_destroy(&rc, alloc)
		testing.expect_value(t, rc.code, 0)
	}

	// 5. Gnarly HTML5 + SVG + multi-match non-fact CSS edit.
	{
		html_src := `<!doctype html><div><p>one<p>two<br><span>a &amp; b</span><svg viewBox="0 0 10 10"><rect/></svg><ul><li>x</li><li>y</li><li>z</li></ul></div>`
		rq := invoke_str({"--from", "html", "--css", "span", "-r"}, html_src, alloc)
		defer run_out_destroy(&rq, alloc)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "a & b\n")

		re := invoke_str({"edit", "--from", "html", `(css("li") |= "ok")`}, html_src, alloc)
		defer run_out_destroy(&re, alloc)
		testing.expect_value(t, re.code, 0)
		testing.expect(t, strings.contains(re.stdout, "<li>ok</li>"))
		testing.expect(t, strings.contains(re.stdout, `<svg viewBox="0 0 10 10">`))
	}

	// 6. Namespaced XML -> XPath, CSS, and bstury round-trip.
	{
		xml_src := `<!-- note --><root xmlns="urn:def" xmlns:ns="urn:ns"><ns:item id="42"><![CDATA[raw<val>]]></ns:item></root>`
		rx := invoke_str({"--from", "xml", "--xpath", "string(//*[local-name()='item'])", "-r"}, xml_src, alloc)
		defer run_out_destroy(&rx, alloc)
		testing.expect_value(t, rx.code, 0)
		testing.expect_value(t, rx.stdout, "raw<val>\n")

		rb := invoke_str({"fmt", "--from", "xml", "--to", "bstury"}, xml_src, alloc)
		defer run_out_destroy(&rb, alloc)
		testing.expect_value(t, rb.code, 0)
		rx2 := invoke({"fmt", "--from", "bstury", "--to", "xml"}, transmute([]u8)rb.stdout, alloc = alloc)
		defer run_out_destroy(&rx2, alloc)
		testing.expect_value(t, rx2.code, 0)
		testing.expect(t, strings.contains(rx2.stdout, `id="42"`))
		testing.expect(t, strings.contains(rx2.stdout, "urn:ns"))
	}

	// 7. Cargo.toml, Terraform HCL, .gitconfig INI, .env (BOM + export + comments).
	{
		cargo := "# crate\n[package]\nname = \"demo\"\nversion = \"0.1.0\"\n[[bin]]\nname = \"app\"\nmeta = { opt = true }\n"
		rc := invoke_str({"--from", "toml", "-c", ".bin[0].meta.opt"}, cargo, alloc)
		defer run_out_destroy(&rc, alloc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stdout, "true\n")

		tf := "# infra\nresource \"null_resource\" \"x\" {\n  count = 2\n}\n"
		rh := invoke_str({"--from", "hcl", "-c", ".resource.null_resource.x.count"}, tf, alloc)
		defer run_out_destroy(&rh, alloc)
		testing.expect_value(t, rh.code, 0)
		testing.expect_value(t, rh.stdout, "2\n")

		gitcfg := "; user config\n[core]\n  editor = vim\n  bare = false\n"
		ri := invoke_str({"--from", "ini", "-c", ".core.editor"}, gitcfg, alloc)
		defer run_out_destroy(&ri, alloc)
		testing.expect_value(t, ri.code, 0)
		testing.expect_value(t, ri.stdout, "\"vim\"\n")

		env_src := "\xef\xbb\xbf# app env\nexport APP_MODE=prod\nDB_URL=\"postgres://h/db\"\n"
		re := invoke_str({"--from", "dotenv", "-c", ".APP_MODE"}, env_src, alloc)
		defer run_out_destroy(&re, alloc)
		testing.expect_value(t, re.code, 0)
		testing.expect_value(t, re.stdout, "\"prod\"\n")
	}

	// 8. 0-byte stdin & lone JSON scalars.
	{
		r0 := invoke_str({"."}, "", alloc)
		defer run_out_destroy(&r0, alloc)
		testing.expect_value(t, r0.code, 0)
		testing.expect_value(t, r0.stdout, "")

		for sc in ([?]string{"42", `"hi"`, "null"}) {
			rs := invoke_str({"-c", "."}, sc, alloc)
			defer run_out_destroy(&rs, alloc)
			testing.expect_value(t, rs.code, 0)
			testing.expect_value(t, rs.stdout, fmt.tprintf("%s\n", sc))
		}
	}
}

@(test)
cli_stderr_hygiene_no_internal_leaks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	cases := [?]struct {
		args:  []string,
		input: string,
	}{
		{{"."}, "{broken"},
		{{"--from", "yaml", "."}, "a: [1, 2"},
		{{"--from", "toml", "."}, "a = [1, 2"},
		{{"if then"}, "{}"},
		{{"--sql", "SELECT FROM WHERE"}, "[]"},
		{{"--sq", "for x in"}, "{}"},
		{{"--definitely-not-a-flag"}, "{}"},
		{{"/nonexistent/stury_c2_missing_file_xyz.json"}, ""},
	}
	for c in cases {
		r := invoke_str(c.args, c.input, alloc)
		defer run_out_destroy(&r, alloc)
		testing.expectf(t, r.code != 0, "args=%v expected non-zero exit", c.args)
		testing.expectf(t, len(r.stderr) > 0, "args=%v expected non-empty stderr", c.args)
		if bad, leaked := has_internal_leak(r.stderr); leaked {
			testing.expectf(t, false, "args=%v leaked internal token %q in stderr: %s", c.args, bad, r.stderr)
		}
	}
}

when ODIN_OS != .Windows {
	@(private = "file")
	find_cli_bin :: proc(alloc := context.allocator) -> (bin: string, owned: bool) {
		if env_bin, ok := os.lookup_env("STURY_BINARY", alloc); ok && env_bin != "" {
			return env_bin, true
		} else if ok {
			delete(env_bin, alloc)
		}
		cands := [?]string{
			"build/stury-minimal",
			"build/stury",
		}
		for p in cands {
			if os.exists(p) {
				return p, false
			}
		}
		return "", false
	}

	@(test)
	campaign2_real_process_sigpipe_and_fifo :: proc(t: ^testing.T) {
		testkit.deadline(t)
		alloc := context.allocator
		bin, bin_owned := find_cli_bin(alloc)
		defer if bin_owned { delete(bin, alloc) }
		if bin == "" {
			return
		}

		// 1. SIGPIPE / EPIPE: piping large output to `head -n 1` produces clean "0\n" with no crash/panic.
		{
			cmd := []string{"/bin/sh", "-c", `"$1" -n 'range(10000)' | head -n 1`, "_", bin}
			st, stdout, stderr, err := os.process_exec({command = cmd}, alloc)
			defer delete(stdout, alloc)
			defer delete(stderr, alloc)
			testing.expectf(t, err == nil && st.exited && st.exit_code == 0, "sigpipe failed err=%v code=%d stderr=%s", err, st.exit_code, string(stderr))
			testing.expect_value(t, string(stdout), "0\n")
			if bad, leaked := has_internal_leak(string(stderr)); leaked {
				testing.expectf(t, false, "sigpipe leaked %q: %s", bad, string(stderr))
			}
		}

		// 2. Named FIFO (non-seekable pipe) + piped CSV auto-detection.
		{
			tmp, terr := os.make_directory_temp("", "stury-c2-fifo-*", alloc)
			testing.expect_value(t, terr, nil)
			defer {
				_ = os.remove_all(tmp)
				delete(tmp, alloc)
			}
			fifo := fmt.tprintf("%s/in.fifo", tmp)
			mk_st, mk_out, mk_err, mk_e := os.process_exec({command = []string{"mkfifo", fifo}}, alloc)
			defer delete(mk_out, alloc)
			defer delete(mk_err, alloc)
			testing.expectf(t, mk_e == nil && mk_st.exited && mk_st.exit_code == 0, "mkfifo failed: %s", string(mk_err))
			if mk_e != nil || mk_st.exit_code != 0 { return }

			cmd := []string{"/bin/sh", "-c", `printf 'id,name\n1,ada\n2,bob\n' > "$1" & "$2" -c '.[0].name' < "$1"; rc=$?; wait; exit $rc`, "_", fifo, bin}
			st, stdout, stderr, err := os.process_exec({command = cmd}, alloc)
			defer delete(stdout, alloc)
			defer delete(stderr, alloc)
			testing.expectf(t, err == nil && st.exited && st.exit_code == 0, "fifo failed err=%v code=%d stderr=%s", err, st.exit_code, string(stderr))
			testing.expect_value(t, string(stdout), "\"ada\"\n")
		}
	}
}
