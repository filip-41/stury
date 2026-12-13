package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

@(test)
cli_perf_lazy_pool_and_env_pruning :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Null-input (`-n`) and small single-doc queries skip worker pool init cleanly when threads are auto.
	{
		rn := invoke({"-nc", `[range(5)] | add`})
		defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 0)
		testing.expect_value(t, rn.stdout, "10\n")
	}

	// 2. Unused `$ENV`/`ARGS` pruning leaves output identical while referenced `$ENV.HOME != null` still reads env.
	{
		r_no_env := invoke_str({"-c", `{a: .x, b: .y}`}, `{"x":1,"y":2,"z":3}`)
		defer run_out_destroy(&r_no_env)
		testing.expect_value(t, r_no_env.code, 0)
		testing.expect_value(t, r_no_env.stdout, "{\"a\":1,\"b\":2}\n")

		r_env := invoke({"-nc", `($ENV | type)`})
		defer run_out_destroy(&r_env)
		testing.expect_value(t, r_env.code, 0)
		testing.expect_value(t, r_env.stdout, "\"object\"\n")

		r_arg := invoke_str({"--arg", "x", "hi", "--arg", "unused", "skip", "-c", `$x`}, `{}`)
		defer run_out_destroy(&r_arg)
		testing.expect_value(t, r_arg.code, 0)
		testing.expect_value(t, r_arg.stdout, "\"hi\"\n")
	}
}

@(test)
cli_perf_fast_json_and_coarse_parallel_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	min_bytes := max(int(engine.RECORDS_PARALLEL_FROM), int(engine.SPINE_PARALLEL_FROM), 48 * 1024)

	// 1. Canonical + non-canonical (`\/`, `\u0041`, DEL) `fast_json` `.Compact` & `.Pretty2` parity against `-S` non-fast fallback.
	{
		inputs := [?]string{
			`{"b":[1,true,null],"a":{"k":"plain","n":42}}`,
			`{"a":"a\/b\u0041"}`,
			"{\"a\":\"ctrl\x7fend\"}",
		}
		for raw in inputs {
			r_fast_c := invoke_str({"-c", `.`}, raw)
			defer run_out_destroy(&r_fast_c)
			testing.expect_value(t, r_fast_c.code, 0)

			// Force general serializer via `if true then . else . end` (`!is_identity`).
			r_gen_c := invoke_str({"-c", `if true then . else . end`}, raw)
			defer run_out_destroy(&r_gen_c)
			testing.expect_value(t, r_gen_c.code, 0)
			testing.expect_value(t, r_fast_c.stdout, r_gen_c.stdout)

			r_fast_p := invoke_str({`.`}, raw)
			defer run_out_destroy(&r_fast_p)
			testing.expect_value(t, r_fast_p.code, 0)

			r_gen_p := invoke_str({`if true then . else . end`}, raw)
			defer run_out_destroy(&r_gen_p)
			testing.expect_value(t, r_gen_p.code, 0)
			testing.expect_value(t, r_fast_p.stdout, r_gen_p.stdout)
		}
	}

	// 2. Coarse parallel NDJSON (`.`, `.id` Projection_Direct) `--threads 4` == `--threads 1`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		svcs := [?]string{"auth", "api", "db", "edge"}
		for i := 0; strings.builder_len(sb) < min_bytes || i < 400; i += 1 {
			if i == 111 {
				strings.write_string(&sb, "{\"id\":111,\"service\":\"auth\",\"msg\":\"esc \\/ \\u0041\"}\n")
			} else {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"service\":\"%s\",\"msg\":\"ok worker started port %d\"}}\n", i, svcs[i % len(svcs)], 8000 + (i % 100))
			}
		}
		nd := strings.to_string(sb)

		for args in ([?][]string{
			{"--from", "ndjson", "-c", `.`},
			{"--from", "ndjson", "-c", `.id`},
		}) {
			a1 := make([dynamic]string, 0, len(args) + 2)
			defer delete(a1)
			append(&a1, "--threads", "1")
			append(&a1, ..args)
			r1 := invoke_str(a1[:], nd)
			defer run_out_destroy(&r1)
			testing.expect_value(t, r1.code, 0)

			a4 := make([dynamic]string, 0, len(args) + 2)
			defer delete(a4)
			append(&a4, "--threads", "4")
			append(&a4, ..args)
			r4 := invoke_str(a4[:], nd)
			defer run_out_destroy(&r4)
			testing.expect_value(t, r4.code, 0)
			testing.expect_value(t, r4.stdout, r1.stdout)
		}
	}

	// 3. Large single JSON document: `--threads 4` vs `--threads 1` exact stdout parity across Hint 1, `group_by`, `gsub`, `splits`, `tally`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"logs":[`)
		svcs := [?]string{"auth", "api", "db", "cache", "edge"}
		for i := 0; strings.builder_len(sb) < min_bytes || i < 400; i += 1 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			fmt.sbprintf(
				&sb,
				"{{\"id\":%d,\"service\":\"%s\",\"duration_ms\":%d,\"msg\":\"worker %d timeout retry ok\",\"arr\":[1,2,%d]}}",
				i,
				svcs[i % len(svcs)],
				(i * 7) % 100,
				i,
				i,
			)
		}
		// Ensure the last element contains a long string boundary right before `]}` (`entry_quoted` split case).
		strings.write_string(&sb, `,{"id":999999,"service":"edge","duration_ms":1,"msg":"`)
		for _ in 0 ..< 4096 {
			strings.write_byte(&sb, 'a')
		}
		strings.write_string(&sb, `","arr":[9,8,7]}]}`)
		doc := strings.to_string(sb)

		for pair in ([?][2]string{
			{"", `.logs[]`},
			{"-c", `.logs | map({id, ms: .duration_ms})`},
			{"-c", `.logs | group_by(.service) | map([.[0].service, length])`},
			{"-r", `.logs[].msg | gsub("\\b(?<w>[a-z])"; "\(.w | ascii_upcase)")`},
			{"-c", `[.logs[].msg | splits(" +")] | length`},
			{"-c", `[.logs[].arr[]] | length`},
			{"-c", `.logs[].arr | arrays | .[-1]`},
		}) {
			a1: [dynamic]string
			defer delete(a1)
			append(&a1, "--threads", "1")
			if pair[0] != "" {
				append(&a1, pair[0])
			}
			append(&a1, pair[1])

			a4: [dynamic]string
			defer delete(a4)
			append(&a4, "--threads", "4")
			if pair[0] != "" {
				append(&a4, pair[0])
			}
			append(&a4, pair[1])

			r1 := invoke_str(a1[:], doc)
			defer run_out_destroy(&r1)
			testing.expectf(t, r1.code == 0, "t=1 %s failed: %s", pair[1], r1.stderr)

			r4 := invoke_str(a4[:], doc)
			defer run_out_destroy(&r4)
			testing.expectf(t, r4.code == 0, "t=4 %s failed: %s", pair[1], r4.stderr)
			testing.expectf(t, r4.stdout == r1.stdout, "parity mismatch on %s", pair[1])
		}
	}
}

@(test)
cli_parallel_localtime_where_depth_and_plan_pinning :: proc(t: ^testing.T) {
	testkit.deadline(t)

	min_bytes := max(int(engine.RECORDS_PARALLEL_FROM), int(engine.SPINE_PARALLEL_FROM), 140 * 1024)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// 1. Concurrent `strflocaltime` across parallel workers (TSan) and pre-1970 `-1 | strflocaltime("%Y")`.
	{
		r_pre := invoke_str({"-c", `strflocaltime("%Y")`}, "-1\n")
		defer run_out_destroy(&r_pre)
		testing.expect_value(t, r_pre.code, 0)
		testing.expect(t, r_pre.stdout == `"1969"`+"\n" || r_pre.stdout == `"1970"`+"\n", r_pre.stdout)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for i := 0; strings.builder_len(sb) < min_bytes || i < 400; i += 1 {
			if i % 3 == 0 {
				strings.write_string(&sb, "-1\n")
			} else if i % 2 == 0 {
				strings.write_string(&sb, "1700000000\n")
			} else {
				strings.write_string(&sb, "1690000000\n")
			}
		}
		ts_nd := strings.to_string(sb)
		r1 := invoke_str({"--threads", "1", "--from", "ndjson", "-c", `strflocaltime("%Y-%m-%d %Z %z")`}, ts_nd)
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)

		r4 := invoke_str({"--threads", "4", "--from", "ndjson", "-c", `strflocaltime("%Y-%m-%d %Z %z")`}, ts_nd)
		defer run_out_destroy(&r4)
		testing.expect_value(t, r4.code, 0)
		testing.expect_value(t, r4.stdout, r1.stdout)
	}

	// 2. `--where '.logs[] | .a'` real source offsets, `input_line_number` sequential ordering, and `--max-depth 4` on deep spine element.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "{\n  \"logs\": [\n")
		i := 0
		for strings.builder_len(sb) < min_bytes || i < 300 {
			if i > 0 {
				strings.write_string(&sb, ",\n")
			}
			fmt.sbprintf(&sb, `    {{"a":%d,"pad":"spine_guard_pad_%d_0123456789"}}`, i, i)
			i += 1
		}
		strings.write_string(&sb, "\n  ]\n}\n")
		p_where := write_tmp_file(t, dir, "where_spine.json", transmute([]u8)strings.to_string(sb))
		defer delete(p_where)

		rw1 := invoke({"--threads", "1", "--where", "-c", `.logs[] | .a`, p_where})
		defer run_out_destroy(&rw1)
		testing.expect_value(t, rw1.code, 0)

		rw4 := invoke({"--threads", "4", "--where", "-c", `.logs[] | .a`, p_where})
		defer run_out_destroy(&rw4)
		testing.expect_value(t, rw4.code, 0)
		testing.expect_value(t, rw4.stdout, rw1.stdout)
		testing.expect(t, strings.contains(rw4.stdout, ":3:10: "), rw4.stdout)

		// Sequential `input_line_number` across coarse parallel NDJSON and single-doc spine.
		nd_sb := strings.builder_make()
		defer strings.builder_destroy(&nd_sb)
		n_lines := 0
		for strings.builder_len(nd_sb) < min_bytes || n_lines < 300 {
			fmt.sbprintf(&nd_sb, "{{\"k\":%d,\"msg\":\"nd_line_num_pad_%d_0123456789\"}}\n", n_lines, n_lines)
			n_lines += 1
		}
		r_ln1 := invoke_str({"--threads", "1", "--from", "ndjson", "-c", `input_line_number`}, strings.to_string(nd_sb))
		defer run_out_destroy(&r_ln1)
		r_ln4 := invoke_str({"--threads", "4", "--from", "ndjson", "-c", `input_line_number`}, strings.to_string(nd_sb))
		defer run_out_destroy(&r_ln4)
		testing.expect_value(t, r_ln1.code, 0)
		testing.expect_value(t, r_ln4.stdout, r_ln1.stdout)

		r_spln := invoke({"--threads", "4", "-c", `.logs[] | input_line_number`, p_where})
		defer run_out_destroy(&r_spln)
		testing.expect_value(t, r_spln.code, 0)

		// Deep spine element (> depth 4) rejected cleanly by `--max-depth 4`.
		deep_sb := strings.builder_make()
		defer strings.builder_destroy(&deep_sb)
		strings.write_string(&deep_sb, `{"logs":[{"a":{"b":{"c":{"d":1}}}}`)
		for j := 0; strings.builder_len(deep_sb) < min_bytes || j < 300; j += 1 {
			fmt.sbprintf(&deep_sb, `,{"id":%d,"pad":"depth_check_%d_0123456789"}`, j, j)
		}
		strings.write_string(&deep_sb, `]}`)
		deep_doc := strings.to_string(deep_sb)

		rd1 := invoke_str({"--threads", "1", "--max-depth", "4", "-c", `.logs[].id`}, deep_doc)
		defer run_out_destroy(&rd1)
		rd4 := invoke_str({"--threads", "4", "--max-depth", "4", "-c", `.logs[].id`}, deep_doc)
		defer run_out_destroy(&rd4)
		testing.expect_value(t, rd1.code, 5)
		testing.expect_value(t, rd4.code, 5)
	}

	// 3. `--dups last` deduplicates JSON query output; YAML writes the source members; `fmt --dups all` preserves all keys.
	{
		r_dot := invoke_str({"--dups", "last", "-c", `.`}, `{"a":1,"a":2}`)
		defer run_out_destroy(&r_dot)
		r_pipe := invoke_str({"--dups", "last", "-c", `. | .`}, `{"a":1,"a":2}`)
		defer run_out_destroy(&r_pipe)
		r_yaml := invoke_str({"--dups", "last", "--to", "yaml", `.`}, `{"a":1,"a":2}`)
		defer run_out_destroy(&r_yaml)
		r_fmt := invoke_str({"fmt", "--dups", "all", "-c"}, `{"a":1,"a":2}`)
		defer run_out_destroy(&r_fmt)
		testing.expect_value(t, r_dot.code, 0)
		testing.expect_value(t, r_pipe.code, 0)
		testing.expect_value(t, r_yaml.code, 0)
		testing.expect_value(t, r_fmt.code, 0)
		testing.expect_value(t, r_dot.stdout, "{\"a\":2}\n")
		testing.expect_value(t, r_dot.stdout, r_pipe.stdout)
		testing.expect_value(t, r_yaml.stdout, "a: 1\na: 2\n")
		testing.expect_value(t, r_fmt.stdout, "{\"a\":1,\"a\":2}\n")
	}

	// 4. 20,000-level deep `.a.a...` filter succeeds cleanly in CLI without stack overflow.
	{
		fb := strings.builder_make()
		defer strings.builder_destroy(&fb)
		for _ in 0 ..< 20_000 {
			strings.write_string(&fb, ".a")
		}
		r_deep := invoke_str({"-c", strings.to_string(fb)}, `{"a":null}`)
		defer run_out_destroy(&r_deep)
		testing.expect_value(t, r_deep.code, 0)
		testing.expect_value(t, r_deep.stdout, "null\n")
	}

	// 5. `--explain`, `--plan-out`, and `--plan-file` match actual route on large single JSON file.
	{
		wb := strings.builder_make()
		defer strings.builder_destroy(&wb)
		strings.write_string(&wb, `{"vals":[`)
		for i := 0; strings.builder_len(wb) < min_bytes || i < 4000; i += 1 {
			if i > 0 {
				strings.write_byte(&wb, ',')
			}
			fmt.sbprintf(&wb, `%d`, i)
		}
		strings.write_string(&wb, `]}`)
		big_p := write_tmp_file(t, dir, "big_whole.json", transmute([]u8)strings.to_string(wb))
		defer delete(big_p)
		pin_p := join_path(t, dir, "big_whole.pin.json")
		defer delete(pin_p)

		// Identity filter `.` selects the `.Whole` route on a single large JSON file.
		r_norm := invoke({"--threads", "4", "-c", `.`, big_p})
		defer run_out_destroy(&r_norm)
		testing.expect_value(t, r_norm.code, 0)

		r_exp := invoke({"--threads", "4", "--explain", "-c", `.`, big_p})
		defer run_out_destroy(&r_exp)
		testing.expect_value(t, r_exp.code, 0)
		testing.expect_value(t, r_exp.stdout, r_norm.stdout)
		testing.expect(t, strings.contains(r_exp.stderr, "framing: single"), r_exp.stderr)
		testing.expect(t, strings.contains(r_exp.stderr, "route: whole"), r_exp.stderr)

		r_pout := invoke({"--threads", "4", "--plan-out", pin_p, "-c", `.`, big_p})
		defer run_out_destroy(&r_pout)
		testing.expect_value(t, r_pout.code, 0)
		testing.expect_value(t, r_pout.stdout, r_norm.stdout)

		pin_bytes, perr := os.read_entire_file_from_path(pin_p, context.allocator)
		testing.expect(t, perr == nil)
		defer delete(pin_bytes)
		testing.expect(t, strings.contains(string(pin_bytes), `"framing":"single"`), string(pin_bytes))
		testing.expect(t, strings.contains(string(pin_bytes), `"route":"whole"`), string(pin_bytes))

		r_pin := invoke({"--threads", "4", "--plan-file", pin_p, "-c", `.`, big_p})
		defer run_out_destroy(&r_pin)
		testing.expect_value(t, r_pin.code, 0)
		testing.expect_value(t, r_pin.stdout, r_norm.stdout)
	}
}

@(test)
cli_perf_jsonc_coarse_spine_parity_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	min_bytes := max(int(engine.SPINE_PARALLEL_FROM), 140 * 1024)

	// 1. Multi-line JSONC with `//` and multi-line `/* */` comments containing quotes/brackets/commas,
	//    strings containing `//` and `/* */`, and trailing commas in objects and the outer array.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "// top header \"not a string\" ]}\n{\n  /* block\n     comment with ], }, \" and , */\n  \"logs\": [\n")
		for i := 0; strings.builder_len(sb) < min_bytes || i < 400; i += 1 {
			if i % 7 == 0 {
				strings.write_string(&sb, "    // line comment with \", ], }, /*, ,\n")
			} else if i % 11 == 0 {
				strings.write_string(&sb, "    /* multi-line block\n       * star, \"quote\", [1,2], // nested\n       */\n")
			}
			fmt.sbprintf(
				&sb,
				"    {{\"id\":\"req-%06d\",\"url\":\"https://example.com/*not-comment*/?a=1//b\",\"n\":%d,}},\n",
				i,
				i,
			)
		}
		strings.write_string(&sb, "    /* trailing comment after last comma */\n  ],\n}\n")
		doc := strings.to_string(sb)

		for pair in ([?][2]string{
			{"-c", `.logs[].id`},
			{"-r", `.logs[].url`},
			{"-c", `[.logs[].id]`},
			{"-c", `[.logs[].id] | length`},
		}) {
			r1 := invoke_str({"--threads", "1", "--from", "jsonc", pair[0], pair[1]}, doc)
			defer run_out_destroy(&r1)
			testing.expectf(t, r1.code == 0, "jsonc t=1 %s failed: %s", pair[1], r1.stderr)

			r4 := invoke_str({"--threads", "4", "--from", "jsonc", pair[0], pair[1]}, doc)
			defer run_out_destroy(&r4)
			testing.expectf(t, r4.code == 0, "jsonc t=4 %s failed: %s", pair[1], r4.stderr)
			testing.expectf(t, r4.stdout == r1.stdout, "jsonc parity mismatch on %s", pair[1])
		}
	}

	// 2. Single-line minified JSONC with `/* */` comments and long strings crossing chunk boundaries.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"logs":[`)
		for i := 0; strings.builder_len(sb) < min_bytes || i < 300; i += 1 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			if i % 5 == 0 {
				strings.write_string(&sb, `/* c "],}" */`)
			}
			fmt.sbprintf(&sb, `{{"id":%d,"pad":"http://host/%d/*x*/_0123456789abcdef",}}`, i, i)
		}
		strings.write_string(&sb, `,{"id":99999,"pad":"`)
		for _ in 0 ..< 4096 {
			strings.write_byte(&sb, 'z')
		}
		strings.write_string(&sb, `",},/*end*/]}`)
		doc := strings.to_string(sb)

		r1 := invoke_str({"--threads", "1", "--from", "jsonc", "-c", `.logs[].id`}, doc)
		defer run_out_destroy(&r1)
		r4 := invoke_str({"--threads", "4", "--from", "jsonc", "-c", `.logs[].id`}, doc)
		defer run_out_destroy(&r4)
		testing.expect_value(t, r1.code, 0)
		testing.expect_value(t, r4.code, 0)
		testing.expect_value(t, r4.stdout, r1.stdout)
	}

	// 3. Invalid JSONC (double comma, unclosed block comment, stray slash) fails cleanly under `--threads 4`.
	{
		make_bad_jsonc :: proc(tail: string, min_b: int) -> string {
			sb := strings.builder_make()
			strings.write_string(&sb, "{\"logs\":[\n")
			for i := 0; strings.builder_len(sb) < min_b; i += 1 {
				fmt.sbprintf(&sb, "  {{\"id\":%d,\"msg\":\"pad_%d_0123456789abcdef\"}},\n", i, i)
			}
			strings.write_string(&sb, tail)
			return strings.to_string(sb)
		}

		for tail in ([?]string{
			"  ,\n]}\n",
			"  /* unclosed comment\n]}\n",
			"  / stray\n]}\n",
		}) {
			bad := make_bad_jsonc(tail, min_bytes)
			defer delete(bad)
			r1 := invoke_str({"--threads", "1", "--from", "jsonc", "-c", `.logs[].id`}, bad)
			defer run_out_destroy(&r1)
			r4 := invoke_str({"--threads", "4", "--from", "jsonc", "-c", `.logs[].id`}, bad)
			defer run_out_destroy(&r4)
			testing.expect_value(t, r1.code, 5)
			testing.expect_value(t, r4.code, 5)
		}
	}
}

@(test)
cli_parallel_csv_parity_and_explain :: proc(t: ^testing.T) {
	testkit.deadline(t)

	min_bytes := max(int(engine.RECORDS_PARALLEL_FROM), 320 * 1024)

	// Build plain + quoted CSV fixtures with embedded newlines, doubled quotes, commas, UTF-8, and empty cells.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "id,qty,name,quote,note\n")
	for i := 0; strings.builder_len(sb) < min_bytes || i < 600; i += 1 {
		qty := 8200 + (i * 23) % 1800
		switch i % 5 {
		case 0:
			fmt.sbprintf(&sb, "%d,%d,Ada Tanaka,\"to returns \"\"returns\"\" on\n pending billing, %d\",\"n%d, ok\"\n", i, qty, i, i)
		case 1:
			fmt.sbprintf(&sb, "%d,%d,Emre Müller,\"unnecessary_quote_%d\",ok\n", i, qty, i)
		case 2:
			fmt.sbprintf(&sb, "%d,%d,Zoë O'Neil,,n%d\n", i, qty, i)
		case 3:
			fmt.sbprintf(&sb, "%d,%d,Łukasz Nowak,\"\",\"quoted_empty_%d\"\n", i, qty, i)
		case:
			fmt.sbprintf(&sb, "%d,%d,Hana Ngu,plain text %d,ok\n", i, qty, i)
		}
	}
	csv_doc := strings.to_string(sb)

	Case :: struct {
		args:     []string,
		want_exp: string,
	}
	cases := [?]Case{
		{{"--from", "csv", "--to", "csv", `{id,qty}`}, "route: projection_direct (hint=projection_direct, parallel=yes"},
		{{"--from", "csv", "--to", "csv", `{id,quote}`}, "route: projection_direct (hint=projection_direct, parallel=yes"},
		{{"--from", "csv", "--to", "csv", `select(.qty | tonumber >= 9000)`}, "route: conditional_whole (hint=conditional_whole, parallel=yes"},
		{{"--from", "csv", "--to", "csv", `select(.qty | tonumber >= 999999)`}, "route: conditional_whole (hint=conditional_whole, parallel=yes"},
		{{"--from", "csv", "-c", `.`}, "route: records_parallel (hint=none, parallel=yes"},
		{{"--from", "csv", "-c", `select(.qty | tonumber >= 9500)`}, "route: conditional_whole (hint=conditional_whole, parallel=yes"},
	}

	for tc in cases {
		a1 := make([dynamic]string, 0, len(tc.args) + 2)
		defer delete(a1)
		append(&a1, "--threads", "1")
		append(&a1, ..tc.args)
		r1 := invoke_str(a1[:], csv_doc)
		defer run_out_destroy(&r1)
		testing.expectf(t, r1.code == 0, "t=1 %v failed: %s", tc.args, r1.stderr)

		// Compare 1T direct path against `--unbuffered` (non-coalesced serial oracle).
		au := make([dynamic]string, 0, len(tc.args) + 3)
		defer delete(au)
		append(&au, "--threads", "1", "--unbuffered")
		append(&au, ..tc.args)
		ru := invoke_str(au[:], csv_doc)
		defer run_out_destroy(&ru)
		testing.expectf(t, ru.code == 0, "t=1 unbuf %v failed: %s", tc.args, ru.stderr)
		testing.expectf(t, r1.stdout == ru.stdout, "1T direct vs unbuffered mismatch on %v", tc.args)

		a4 := make([dynamic]string, 0, len(tc.args) + 3)
		defer delete(a4)
		append(&a4, "--threads", "4", "--explain")
		append(&a4, ..tc.args)
		r4 := invoke_str(a4[:], csv_doc)
		defer run_out_destroy(&r4)
		testing.expectf(t, r4.code == 0, "t=4 %v failed: %s", tc.args, r4.stderr)
		testing.expectf(t, r4.stdout == r1.stdout, "parity mismatch on %v", tc.args)
		testing.expectf(t, strings.contains(r4.stderr, tc.want_exp), "explain for %v missing %q:\n%s", tc.args, tc.want_exp, r4.stderr)
	}

	// Malformed CSV (ragged width mid-file at a clean row boundary) must fail identically under 1T and 4T.
	bad_sb := strings.builder_make()
	defer strings.builder_destroy(&bad_sb)
	strings.write_string(&bad_sb, csv_doc)
	strings.write_string(&bad_sb, "bad_row_too_few_cols\n")
	strings.write_string(&bad_sb, "999999,9500,Hana Ngu,plain tail,ok\n")
	bad_csv := strings.to_string(bad_sb)

	rb1 := invoke_str({"--threads", "1", "--from", "csv", "--to", "csv", `{id,qty}`}, bad_csv)
	defer run_out_destroy(&rb1)
	rb4 := invoke_str({"--threads", "4", "--from", "csv", "--to", "csv", `{id,qty}`}, bad_csv)
	defer run_out_destroy(&rb4)
	testing.expect(t, rb1.code != 0)
	testing.expect_value(t, rb4.code, rb1.code)

	// Multi-file `--threads 1 --from csv --to csv 'select(...)'` must emit only a single CSV header.
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)
	f1 := write_tmp_file(t, dir, "a.csv", transmute([]u8)string("id,qty\n1,9500\n2,100\n"))
	defer delete(f1)
	f2 := write_tmp_file(t, dir, "b.csv", transmute([]u8)string("id,qty\n3,9800\n4,200\n"))
	defer delete(f2)
	rm := invoke({"--threads", "1", "--from", "csv", "--to", "csv", `select(.qty | tonumber >= 9000)`, f1, f2})
	defer run_out_destroy(&rm)
	testing.expect_value(t, rm.code, 0)
	testing.expect_value(t, rm.stdout, "id,qty\n1,9500\n3,9800\n")

	// CSV `--infer` parallel conditional parity and CSV -> NDJSON query/fmt parity.
	{
		csb := strings.builder_make()
		defer strings.builder_destroy(&csb)
		strings.write_string(&csb, "id,score,flag\n")
		for i in 0 ..< 5000 {
			fmt.sbprintf(&csb, "%d,%d,%s\n", i, i % 1000, "true" if i % 2 == 0 else "false")
		}
		cf := write_tmp_file(t, dir, "scores.csv", transmute([]u8)strings.to_string(csb))
		defer delete(cf)

		r_1t := invoke({"--infer", "--threads", "1", "-c", "select(.score > 995)", cf})
		r_par := invoke({"--infer", "--threads", "4", "-c", "select(.score > 995)", cf})
		defer { run_out_destroy(&r_1t); run_out_destroy(&r_par) }
		testing.expect_value(t, r_1t.code, 0)
		testing.expect_value(t, r_par.code, 0)
		testing.expect_value(t, r_1t.stdout, r_par.stdout)

		r_q := invoke({"--from", "csv", "--to", "ndjson", ".", cf})
		r_f := invoke({"fmt", "--from", "csv", "--to", "ndjson", cf})
		defer { run_out_destroy(&r_q); run_out_destroy(&r_f) }
		testing.expect_value(t, r_q.code, 0)
		testing.expect_value(t, r_f.code, 0)
		testing.expect_value(t, r_q.stdout, r_f.stdout)
	}
}

@(test)
cli_parallel_shared_memory_budget_and_spine_error :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Build a ~2.2 MiB JSON array so `--threads 4` uses parallel paths and exceeds a 400 KiB limit.
	sb := strings.builder_make(context.allocator); defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	pad := strings.repeat("x", 180, context.allocator); defer delete(pad)
	for i in 0 ..< 10000 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, "{{\"id\":%d,\"text\":\"%s\"}}", i, pad)
	}
	strings.write_byte(&sb, ']')
	big := write_tmp_file(t, dir, "big.json", transmute([]u8)strings.to_string(sb)); defer delete(big)

	// Whole-doc parallel build (`--threads 4`) and serial build (`--threads 1`) both fail with `"Exceeds the memory limit"`.
	for th in ([2]string{"1", "4"}) {
		r := invoke({"--threads", th, "--max-memory", "400000", ".", big}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 5, "threads=%s '.': code=%d stderr=%q", th, r.code, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, "Exceeds the memory limit"), "threads=%s '.': stderr=%q", th, r.stderr)
		testing.expectf(t, !strings.contains(r.stderr, ": parse error\n"), "threads=%s '.': bare parse error: %q", th, r.stderr)
	}

	// Parallel spine collect (`map(.id)`) under `--threads 4` with tight `--max-memory` reports `"Exceeds the memory limit"`.
	for th in ([2]string{"1", "4"}) {
		rm := invoke({"--threads", th, "--max-memory", "100000", "map(.id)", big}); defer run_out_destroy(&rm)
		testing.expectf(t, rm.code == 5, "threads=%s map: code=%d stderr=%q", th, rm.code, rm.stderr)
		testing.expectf(t, strings.contains(rm.stderr, "Exceeds the memory limit"), "threads=%s map: stderr=%q", th, rm.stderr)
		testing.expectf(t, !strings.contains(rm.stderr, ": parse error\n"), "threads=%s map: bare parse error: %q", th, rm.stderr)
	}
}

@(test)
dsv_direct_projection_fallback_matches_ndjson :: proc(t: ^testing.T) {
	testkit.deadline(t)

	td := make_tmp_dir(t)
	defer drop_tmp_dir(td)

	csv_path := write_tmp_file(t, td, "m.csv", transmute([]u8)string("a,b\n,1\n5,2\n,3\n"))
	defer delete(csv_path)
	tsv_path := write_tmp_file(t, td, "m.tsv", transmute([]u8)string("a\tb\n\t1\n5\t2\n\t3\n"))
	defer delete(tsv_path)
	nd_path := write_tmp_file(t, td, "m.ndjson", transmute([]u8)string("{\"a\":null,\"b\":1}\n{\"a\":5,\"b\":2}\n{\"a\":null,\"b\":3}\n"))
	defer delete(nd_path)

	// 1. `-c --infer '.a.x' m.csv` matches NDJSON/jq 1.8.2: emits null, real error at line 3, null, exit 0.
	{
		r_nd := invoke({"-c", ".a.x", nd_path})
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 0)
		testing.expect_value(t, r_nd.stdout, "null\nnull\n")
		testing.expect(t, strings.contains(r_nd.stderr, `Cannot index number with string ("x")`), r_nd.stderr)

		r_csv := invoke({"-c", "--infer", ".a.x", csv_path})
		defer run_out_destroy(&r_csv)
		testing.expect_value(t, r_csv.code, 0)
		testing.expect_value(t, r_csv.stdout, "null\nnull\n")
		testing.expect(t, strings.contains(r_csv.stderr, `Cannot index number with string ("x")`), r_csv.stderr)
		testing.expect(t, strings.contains(r_csv.stderr, ":3):"), r_csv.stderr)
		testing.expect(t, !strings.contains(r_csv.stderr, "execution failed"), r_csv.stderr)

		r_tsv := invoke({"-c", "--infer", ".a.x", tsv_path})
		defer run_out_destroy(&r_tsv)
		testing.expect_value(t, r_tsv.code, 0)
		testing.expect_value(t, r_tsv.stdout, "null\nnull\n")
		testing.expect(t, strings.contains(r_tsv.stderr, `Cannot index number with string ("x")`), r_tsv.stderr)
		testing.expect(t, strings.contains(r_tsv.stderr, ":3):"), r_tsv.stderr)
	}

	// 2. Without `--infer`, direct route emits real per-row errors with line numbers (never generic `execution failed`).
	{
		r_m := invoke({"-c", ".a.x", csv_path})
		defer run_out_destroy(&r_m)
		testing.expect_value(t, r_m.code, 0)
		testing.expect_value(t, r_m.stdout, "null\nnull\n")
		testing.expect(t, strings.contains(r_m.stderr, `Cannot index string with string ("x")`), r_m.stderr)
		testing.expect(t, strings.contains(r_m.stderr, ":3):"), r_m.stderr)
		testing.expect(t, !strings.contains(r_m.stderr, "execution failed"), r_m.stderr)

		all_str_path := write_tmp_file(t, td, "s.csv", transmute([]u8)string("a,b\nx,1\ny,2\nz,3\n"))
		defer delete(all_str_path)
		r := invoke({"-c", ".a.x", all_str_path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect_value(t, r.stdout, "")
		testing.expect_value(t, strings.count(r.stderr, `Cannot index string with string ("x")`), 3)
		testing.expect(t, strings.contains(r.stderr, ":2):"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":3):"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":4):"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "execution failed"), r.stderr)
	}

	// 3. `--sql 'select a.x from input'` matches NDJSON (3 rows, exit 0) on CSV and TSV, with and without `--infer`.
	{
		r_nd := invoke({"-c", "--sql", "select a.x from input", nd_path})
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 0)

		for args in ([?][]string{
			{"-c", "--infer", "--sql", "select a.x from input", csv_path},
			{"-c", "--sql", "select a.x from input", csv_path},
			{"-c", "--infer", "--sql", "select a.x from input", tsv_path},
			{"-c", "--sql", "select a.x from input", tsv_path},
		}) {
			r := invoke(args)
			defer run_out_destroy(&r)
			testing.expect_value(t, r.code, r_nd.code)
			testing.expect_value(t, r.stdout, r_nd.stdout)
			testing.expect_value(t, r.stderr, "")
		}
	}

	// 4. `--jsonpath '$.a.x'` matches NDJSON (empty result, exit 0) on CSV and TSV, with and without `--infer`.
	{
		r_nd := invoke({"-c", "--jsonpath", "$.a.x", nd_path})
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 0)

		for args in ([?][]string{
			{"-c", "--infer", "--jsonpath", "$.a.x", csv_path},
			{"-c", "--jsonpath", "$.a.x", csv_path},
			{"-c", "--infer", "--jsonpath", "$.a.x", tsv_path},
			{"-c", "--jsonpath", "$.a.x", tsv_path},
		}) {
			r := invoke(args)
			defer run_out_destroy(&r)
			testing.expect_value(t, r.code, r_nd.code)
			testing.expect_value(t, r.stdout, r_nd.stdout)
			testing.expect_value(t, r.stderr, "")
		}
	}

	// 5. Large CSV with `--threads 2` and a middle error row reports the exact line and keeps all trailing rows.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "a,b,pad\n")
		for i in 0 ..< 6000 {
			if i == 3000 {
				fmt.sbprintf(&sb, "5,%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
			} else {
				fmt.sbprintf(&sb, ",%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
			}
		}
		big_path := write_tmp_file(t, td, "big.csv", transmute([]u8)strings.to_string(sb))
		defer delete(big_path)

		r := invoke({"-c", "--threads", "2", "--infer", ".a.x", big_path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.count(r.stdout, "null\n"), 5999)
		testing.expect(t, strings.contains(r.stderr, `Cannot index number with string ("x")`), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":3002):"), r.stderr)
	}
}

@(test)
cli_perf_mmap_prefix_release :: proc(t: ^testing.T) {
	testkit.deadline(t)

	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// Build a >17 MiB valid NDJSON file (> 2 * MMAP_RELEASE_STEP) to exercise real mmap prefix release
	// across parallel `check`, `.Projection_Direct`, `.Conditional_Whole` (compound pred), parse errors,
	// and coordinator `.Wrong_Kind` jq runtime errors past 16 MiB without faulting.
	line := `{"id":1,"service":"edge","msg":"mmap wave release check payload 0123456789abcdef0123456789abcdef0123456789abcdef"}` + "\n"
	target := 17 << 20
	n_lines := target / len(line) + 1
	sb := strings.builder_make(0, n_lines * len(line) + 128, context.allocator)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< n_lines {
		strings.write_string(&sb, line)
	}
	valid_p := write_tmp_file(t, dir, "mmap_17m.ndjson", transmute([]u8)strings.to_string(sb))
	defer delete(valid_p)

	// 1. Parallel `stury check` on >17 MiB mmapped NDJSON.
	{
		rv := invoke({"--threads", "4", "check", valid_p})
		defer run_out_destroy(&rv)
		testing.expectf(t, rv.code == 0, "17 MiB parallel check failed: %s", rv.stderr)
	}

	// 2. Parallel `.Projection_Direct` (`.id`) and compound `.Conditional_Whole` (`select(...)`) on >17 MiB mmapped NDJSON.
	{
		rp := invoke({"--threads", "4", "-c", `.id`, valid_p})
		defer run_out_destroy(&rp)
		testing.expectf(t, rp.code == 0, "17 MiB parallel .id failed: %s", rp.stderr)
		testing.expect_value(t, strings.count(rp.stdout, "\n"), n_lines)

		rc := invoke({"--threads", "4", "-c", `select(.service == "edge" and (.msg | contains("missing")))`, valid_p})
		defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 0, "17 MiB parallel compound select failed: %s", rc.stderr)
		testing.expect_value(t, rc.stdout, "")
	}

	// 3. Coordinator `.Wrong_Kind` jq runtime error past 17 MiB (`123` under `.id`) restores released prefix for line count.
	{
		err_sb := strings.builder_make(0, strings.builder_len(sb) + 16, context.allocator)
		defer strings.builder_destroy(&err_sb)
		strings.write_string(&err_sb, strings.to_string(sb))
		strings.write_string(&err_sb, "123\n")
		wk_p := write_tmp_file(t, dir, "mmap_17m_wk.ndjson", transmute([]u8)strings.to_string(err_sb))
		defer delete(wk_p)

		rwk := invoke({"--threads", "4", "-c", `.id`, wk_p})
		defer run_out_destroy(&rwk)
		testing.expect_value(t, rwk.code, 5)
		want_loc := fmt.aprintf(":%d)", n_lines + 1)
		defer delete(want_loc)
		testing.expectf(t, strings.contains(rwk.stderr, want_loc), "expected line %d in runtime error stderr, got: %s", n_lines + 1, rwk.stderr)
	}

	// 4. Parse error past 17 MiB in both `check` and parallel query reports exact line number with no fault.
	{
		strings.write_string(&sb, `{"bad": }` + "\n")
		bad_p := write_tmp_file(t, dir, "mmap_17m_bad.ndjson", transmute([]u8)strings.to_string(sb))
		defer delete(bad_p)

		rb := invoke({"--threads", "4", "check", bad_p})
		defer run_out_destroy(&rb)
		testing.expect_value(t, rb.code, 5)
		want_loc := fmt.aprintf(":%d:", n_lines + 1)
		defer delete(want_loc)
		testing.expectf(t, strings.contains(rb.stderr, want_loc), "expected line %d in check stderr, got: %s", n_lines + 1, rb.stderr)

		rqb := invoke({"--threads", "4", "-c", `.id`, bad_p})
		defer run_out_destroy(&rqb)
		testing.expect_value(t, rqb.code, 5)
		testing.expectf(t, strings.contains(rqb.stderr, want_loc), "expected line %d in query stderr, got: %s", n_lines + 1, rqb.stderr)
	}
}

@(private)
invoke_pipe_stdin_async :: proc(t: ^testing.T, args: []string, input: []u8) -> Run_Out {
	Pipe_Feed :: struct {
		w:    ^os.File,
		data: []u8,
	}
	feed_proc :: proc(th: ^thread.Thread) {
		pf := (^Pipe_Feed)(th.data)
		for off := 0; off < len(pf.data); {
			end := min(off + 64 * 1024, len(pf.data))
			n, werr := os.write(pf.w, pf.data[off:end])
			if werr != nil || n <= 0 { break }
			off += n
		}
		_ = os.close(pf.w)
	}

	sync.mutex_guard(&pipe_stdin_lock)
	r, w, perr := os.pipe()
	testing.expectf(t, perr == nil && r != nil && w != nil, "os.pipe failed: %v", perr)
	if perr != nil || r == nil || w == nil {
		return {}
	}
	pf := Pipe_Feed{w = w, data = input}
	th := thread.create(feed_proc)
	th.data = &pf
	thread.start(th)

	prev_stdin := os.stdin
	os.stdin = r
	ob := strings.builder_make(context.allocator)
	eb := strings.builder_make(context.allocator)
	code := cli.run_cli(args, nil, strings.to_writer(&ob), strings.to_writer(&eb), false, false, context.allocator)
	os.stdin = prev_stdin

	// Drain unread pipe bytes so the writer thread exits cleanly without triggering SIGPIPE.
	drain_buf: [8192]u8
	for {
		n, derr := os.read(r, drain_buf[:])
		if derr != nil || n <= 0 { break }
	}
	_ = os.close(r)
	thread.join(th)
	thread.destroy(th)
	return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
}

@(test)
cli_perf_piped_ndjson_parallel_batching :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a >= 320 KiB NDJSON stream with a trailing non-newline-terminated last record.
	sb := strings.builder_make(0, 360 * 1024, context.allocator)
	defer strings.builder_destroy(&sb)
	svcs := [?]string{"auth", "api", "db", "edge"}
	n_recs := 0
	for strings.builder_len(sb) < 320 * 1024 {
		fmt.sbprintf(&sb, "{{\"id\":%d,\"service\":\"%s\",\"ok\":%s,\"msg\":\"pipe batch payload %d 0123456789abcdef\"}}\n",
			n_recs, svcs[n_recs % len(svcs)], "true" if n_recs % 2 == 0 else "false", n_recs)
		n_recs += 1
	}
	fmt.sbprintf(&sb, "{{\"id\":%d,\"service\":\"tail\",\"ok\":false,\"msg\":\"no trailing newline\"}}", n_recs)
	n_recs += 1
	big_nd := strings.to_string(sb)
	big_bytes := transmute([]u8)big_nd

	// 1. Large piped NDJSON (`Projection_Direct` + general parallel) matches `--threads 1` and file mode byte-for-byte.
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)
	nd_file := write_tmp_file(t, dir, "pipe_big.ndjson", big_bytes)
	defer delete(nd_file)

	for filter in ([?]string{`.id`, `{id, s: .service}`}) {
		rf := invoke({"--from", "ndjson", "-c", filter, nd_file})
		defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)

		rp1 := invoke_pipe_stdin_async(t, {"--threads", "1", "--from", "ndjson", "-c", filter}, big_bytes)
		defer run_out_destroy(&rp1)
		testing.expect_value(t, rp1.code, 0)
		testing.expect_value(t, rp1.stdout, rf.stdout)

		rp4 := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-c", filter}, big_bytes)
		defer run_out_destroy(&rp4)
		testing.expect_value(t, rp4.code, 0)
		testing.expect_value(t, rp4.stdout, rf.stdout)

		rpa := invoke_pipe_stdin_async(t, {"--from", "ndjson", "-c", filter}, big_bytes)
		defer run_out_destroy(&rpa)
		testing.expect_value(t, rpa.code, 0)
		testing.expect_value(t, rpa.stdout, rf.stdout)
	}

	// 2. Small pipe (< 64 KiB) falls straight through to line-by-line cleanly.
	{
		small := "{\"id\":1}\n{\"id\":2}\n"
		rs := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-c", `.id`}, transmute([]u8)small)
		defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rs.stdout, "1\n2\n")
	}

	// 3. Parse error in the middle of a large piped batch exits 5 with exact line number.
	{
		bad_sb := strings.builder_make(0, 260 * 1024, context.allocator)
		defer strings.builder_destroy(&bad_sb)
		ok_lines := 0
		for strings.builder_len(bad_sb) < 160 * 1024 {
			fmt.sbprintf(&bad_sb, "{{\"id\":%d,\"msg\":\"valid prefix line 0123456789abcdef0123456789abcdef\"}}\n", ok_lines)
			ok_lines += 1
		}
		bad_line_no := ok_lines + 1
		strings.write_string(&bad_sb, "{\"id\": broken}\n")
		for i in 0 ..< 1000 {
			fmt.sbprintf(&bad_sb, "{{\"id\":%d,\"msg\":\"trailing suffix 0123456789abcdef0123456789abcdef\"}}\n", ok_lines + i)
		}
		rb := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-c", `.id`}, transmute([]u8)strings.to_string(bad_sb))
		defer run_out_destroy(&rb)
		testing.expect_value(t, rb.code, 5)
		want_loc := fmt.aprintf("<stdin>:%d:", bad_line_no)
		defer delete(want_loc)
		testing.expectf(t, strings.contains(rb.stderr, want_loc), "expected %q in stderr, got: %s", want_loc, rb.stderr)
	}

	// 4. `halt_error(7)` and `halt` stop cleanly in large piped NDJSON.
	{
		rh := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-c", `if .id == 5 then halt_error(7) else .id end`}, big_bytes)
		defer run_out_destroy(&rh)
		testing.expect_value(t, rh.code, 7)
		testing.expect_value(t, rh.stdout, "0\n1\n2\n3\n4\n")

		rh0 := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-c", `if .id == 5 then halt else .id end`}, big_bytes)
		defer run_out_destroy(&rh0)
		testing.expect_value(t, rh0.code, 0)
		testing.expect_value(t, rh0.stdout, "0\n1\n2\n3\n4\n")
	}

	// 5. `-e` exit status on large piped NDJSON (falsy last -> 1, truthy last -> 0, empty stdin -> 4).
	{
		re_false := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-ec", `.ok`}, big_bytes)
		defer run_out_destroy(&re_false)
		testing.expect_value(t, re_false.code, 1)

		re_true := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-ec", `.ok | not`}, big_bytes)
		defer run_out_destroy(&re_true)
		testing.expect_value(t, re_true.code, 0)

		re_empty := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-ec", `.id`}, nil)
		defer run_out_destroy(&re_empty)
		testing.expect_value(t, re_empty.code, 4)
		testing.expect_value(t, re_empty.stdout, "")
	}

	// 6. Empty stdin without `-e` exits 0 with empty stdout.
	{
		r0 := invoke_pipe_stdin_async(t, {"--threads", "4", "--from", "ndjson", "-c", `.id`}, nil)
		defer run_out_destroy(&r0)
		testing.expect_value(t, r0.code, 0)
		testing.expect_value(t, r0.stdout, "")
	}
}

@(test)
cli_perf_slurp_compact_ndjson :: proc(t: ^testing.T) {
	testkit.deadline(t)

	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// 1. Multi-thousand-line NDJSON `-s` slurp (`map(.bytes) | add` and `length`) across `.ndjson` and `.json`.
	{
		sb := strings.builder_make(0, 256 * 1024, context.allocator)
		defer strings.builder_destroy(&sb)
		n := 3000
		want_sum := 0
		for i in 0 ..< n {
			b := (i * 13) % 500 + 1
			want_sum += b
			fmt.sbprintf(&sb, "{{\"id\":%d,\"bytes\":%d,\"svc\":\"api\"}}\n", i, b)
		}
		nd_p := write_tmp_file(t, dir, "slurp.ndjson", transmute([]u8)strings.to_string(sb))
		defer delete(nd_p)
		concat_p := write_tmp_file(t, dir, "slurp_concat.json", transmute([]u8)strings.to_string(sb))
		defer delete(concat_p)

		want_sum_s := fmt.aprintf("%d\n", want_sum)
		defer delete(want_sum_s)
		want_len_s := fmt.aprintf("%d\n", n)
		defer delete(want_len_s)

		for path in ([2]string{nd_p, concat_p}) {
			rs := invoke({"-s", `map(.bytes) | add`, path})
			defer run_out_destroy(&rs)
			testing.expectf(t, rs.code == 0, "slurp sum %s failed: %s", path, rs.stderr)
			testing.expect_value(t, rs.stdout, want_sum_s)

			rl := invoke({"-s", `length`, path})
			defer run_out_destroy(&rl)
			testing.expectf(t, rl.code == 0, "slurp len %s failed: %s", path, rl.stderr)
			testing.expect_value(t, rl.stdout, want_len_s)
		}
	}

	// 2. Empty and whitespace-only NDJSON produce `[]` / length 0.
	{
		ws_p := write_tmp_file(t, dir, "ws.ndjson", transmute([]u8)string("\n  \t \r\n\n"))
		defer delete(ws_p)
		rws := invoke({"-sc", `.`, ws_p})
		defer run_out_destroy(&rws)
		testing.expect_value(t, rws.code, 0)
		testing.expect_value(t, rws.stdout, "[]\n")

		emp_p := write_tmp_file(t, dir, "empty.ndjson", nil)
		defer delete(emp_p)
		remp := invoke({"-sc", `.`, emp_p})
		defer run_out_destroy(&remp)
		testing.expect_value(t, remp.code, 0)
		testing.expect_value(t, remp.stdout, "[]\n")
	}

	// 3. Invalid NDJSON (comma on one line `1,2`, syntax error mid-file, `--dups refuse`) must fail cleanly via fallback.
	{
		comma_p := write_tmp_file(t, dir, "comma.ndjson", transmute([]u8)string("1,2\n"))
		defer delete(comma_p)
		rc := invoke({"-sc", `.`, comma_p})
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 5)

		mid_p := write_tmp_file(t, dir, "mid_bad.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":}\n{\"a\":3}\n"))
		defer delete(mid_p)
		rmid := invoke({"-sc", `.`, mid_p})
		defer run_out_destroy(&rmid)
		testing.expect_value(t, rmid.code, 5)
		testing.expect(t, strings.contains(rmid.stderr, ":2:"), rmid.stderr)

		dup_p := write_tmp_file(t, dir, "dup.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":1,\"a\":2}\n"))
		defer delete(dup_p)
		rdup := invoke({"--dups", "refuse", "-sc", `.`, dup_p})
		defer run_out_destroy(&rdup)
		testing.expect_value(t, rdup.code, 5)
		testing.expect(t, strings.contains(rdup.stderr, ":2:"), rdup.stderr)
	}

	// 4. `--max-depth 2` skips the outer-array wrapper so depth is NOT off-by-one.
	{
		depth_p := write_tmp_file(t, dir, "depth.ndjson", transmute([]u8)string("{\"a\":{\"b\":1}}\n{\"c\":2}\n"))
		defer delete(depth_p)
		rdep := invoke({"--max-depth", "2", "-sc", `length`, depth_p})
		defer run_out_destroy(&rdep)
		testing.expectf(t, rdep.code == 0, "expected --max-depth 2 slurp to pass, got: %s", rdep.stderr)
		testing.expect_value(t, rdep.stdout, "2\n")
	}

	// 5. Leading UTF-8 BOM passes; embedded BOM on line 2 fails.
	{
		bom_ok := write_tmp_file(t, dir, "bom_ok.ndjson", transmute([]u8)string("\xEF\xBB\xBF{\"a\":1}\n{\"a\":2}\n"))
		defer delete(bom_ok)
		rbok := invoke({"-sc", `length`, bom_ok})
		defer run_out_destroy(&rbok)
		testing.expect_value(t, rbok.code, 0)
		testing.expect_value(t, rbok.stdout, "2\n")

		bom_bad := write_tmp_file(t, dir, "bom_bad.ndjson", transmute([]u8)string("{\"a\":1}\n\xEF\xBB\xBF{\"a\":2}\n"))
		defer delete(bom_bad)
		rbbad := invoke({"-sc", `length`, bom_bad})
		defer run_out_destroy(&rbbad)
		testing.expect_value(t, rbbad.code, 5)
	}
}

@(test)
cli_check_and_fmt_piped_stdin_streaming :: proc(t: ^testing.T) {
	testkit.deadline(t)

	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object","required":["a"],"properties":{"a":{"type":"integer"}}}`))
	defer delete(sch)

	// Build > 4.2 MiB NDJSON with a single bad line past the 4 MiB streaming batch boundary.
	good_line := "{\"a\":1,\"pad\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"}\n"
	n_pre := (4 * 1024 * 1024 + 256 * 1024) / len(good_line)
	expected_line := fmt.aprintf(":%d:", n_pre + 1)
	defer delete(expected_line)

	sb := strings.builder_make(0, (n_pre + 4) * len(good_line), context.allocator)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< n_pre {
		strings.write_string(&sb, good_line)
	}
	pre_len := strings.builder_len(sb)

	// 1. Valid multi-batch NDJSON streams through `check` and `fmt` (both `--from ndjson` and plain pipe).
	{
		valid_bytes := transmute([]u8)strings.to_string(sb)
		r1 := invoke_pipe_stdin_async(t, {"check", "--from", "ndjson"}, valid_bytes)
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)

		r2 := invoke_pipe_stdin_async(t, {"check"}, valid_bytes)
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)

		rf := invoke_pipe_stdin_async(t, {"fmt", "--from", "ndjson"}, valid_bytes[:1024 * len(good_line)])
		defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
		testing.expect_value(t, len(rf.stdout), 1024 * len(good_line))
	}

	// 2. Parse error past 4 MiB reports the exact cumulative 1-based line number in both `check` and `fmt`.
	{
		strings.write_string(&sb, "{\"a\": bad}\n")
		strings.write_string(&sb, good_line)
		bad_parse := transmute([]u8)strings.to_string(sb)

		for args in ([][]string{
			{"check", "--from", "ndjson"},
			{"check"},
			{"fmt", "--from", "ndjson"},
			{"fmt"},
		}) {
			r := invoke_pipe_stdin_async(t, args, bad_parse)
			defer run_out_destroy(&r)
			testing.expect_value(t, r.code, 5)
			testing.expectf(t, strings.contains(r.stderr, expected_line), "args=%v expected %s in %s", args, expected_line, r.stderr)
		}

		// `--skip-bad` continues past the bad line in streaming mode.
		rskip := invoke_pipe_stdin_async(t, {"check", "--from", "ndjson", "--skip-bad"}, bad_parse)
		defer run_out_destroy(&rskip)
		testing.expect_value(t, rskip.code, 5)
		testing.expect(t, strings.contains(rskip.stderr, expected_line), rskip.stderr)
		testing.expect(t, strings.contains(rskip.stderr, "1 bad record skipped"), rskip.stderr)
	}

	// 3. Schema failure & `--dups=refuse` past 4 MiB report exact cumulative line numbers.
	{
		resize(&sb.buf, pre_len)
		strings.write_string(&sb, "{\"a\":\"oops\"}\n")
		bad_sch := transmute([]u8)strings.to_string(sb)
		for args in ([][]string{
			{"check", "--from", "ndjson", "--schema", sch},
			{"check", "--schema", sch},
			{"fmt", "--from", "ndjson", "--schema", sch},
		}) {
			r := invoke_pipe_stdin_async(t, args, bad_sch)
			defer run_out_destroy(&r)
			testing.expect_value(t, r.code, 1)
			testing.expectf(t, strings.contains(r.stderr, expected_line), "args=%v expected %s in %s", args, expected_line, r.stderr)
		}

		resize(&sb.buf, pre_len)
		strings.write_string(&sb, "{\"a\":1,\"a\":2}\n")
		bad_dup := transmute([]u8)strings.to_string(sb)
		rdup := invoke_pipe_stdin_async(t, {"check", "--from", "ndjson", "--dups=refuse"}, bad_dup)
		defer run_out_destroy(&rdup)
		testing.expect_value(t, rdup.code, 5)
		testing.expect(t, strings.contains(rdup.stderr, expected_line), rdup.stderr)
	}

	// 4. Leading BOM, mid-stream BOM, empty stdin, `--seq`, multi-line pretty JSON, `--to yaml`/`toml`, and `--max-memory`.
	{
		bom_ok := transmute([]u8)string("\xEF\xBB\xBF{\"a\":1}\n{\"a\":2}\n")
		rc_bom := invoke_pipe_stdin_async(t, {"check", "--from", "ndjson"}, bom_ok)
		defer run_out_destroy(&rc_bom)
		testing.expect_value(t, rc_bom.code, 0)

		rf_bom := invoke_pipe_stdin_async(t, {"fmt", "--from", "ndjson"}, bom_ok)
		defer run_out_destroy(&rf_bom)
		testing.expect_value(t, rf_bom.code, 0)
		testing.expect_value(t, rf_bom.stdout, "{\"a\":1}\n{\"a\":2}\n")

		bom_mid := transmute([]u8)string("{\"a\":1}\n\xEF\xBB\xBF{\"a\":2}\n")
		rc_mid := invoke_pipe_stdin_async(t, {"check", "--from", "ndjson"}, bom_mid)
		defer run_out_destroy(&rc_mid)
		testing.expect_value(t, rc_mid.code, 5)

		rc_emp := invoke_pipe_stdin_async(t, {"check"}, nil)
		defer run_out_destroy(&rc_emp)
		testing.expect_value(t, rc_emp.code, 5)

		rf_emp := invoke_pipe_stdin_async(t, {"fmt"}, nil)
		defer run_out_destroy(&rf_emp)
		testing.expect_value(t, rf_emp.code, 5)

		rf_emp_nd := invoke_pipe_stdin_async(t, {"fmt", "--from", "ndjson"}, nil)
		defer run_out_destroy(&rf_emp_nd)
		testing.expect_value(t, rf_emp_nd.code, 0)

		seq_in := transmute([]u8)string("\x1e{\"a\": 1}\n\x1e{\"a\": 2}\n")
		rc_seq := invoke_pipe_stdin_async(t, {"check", "--seq"}, seq_in)
		defer run_out_destroy(&rc_seq)
		testing.expect_value(t, rc_seq.code, 0)

		rf_seq := invoke_pipe_stdin_async(t, {"fmt", "--seq"}, seq_in)
		defer run_out_destroy(&rf_seq)
		testing.expect_value(t, rf_seq.code, 0)
		testing.expect_value(t, rf_seq.stdout, "\x1e{\n  \"a\": 1\n}\n\x1e{\n  \"a\": 2\n}\n")

		pretty_in := transmute([]u8)string("{\n  \"a\": 1\n}\n{\n  \"a\": 2\n}\n")
		rf_pretty := invoke_pipe_stdin_async(t, {"fmt", "-c"}, pretty_in)
		defer run_out_destroy(&rf_pretty)
		testing.expect_value(t, rf_pretty.code, 0)
		testing.expect_value(t, rf_pretty.stdout, "{\"a\":1}\n{\"a\":2}\n")

		rf_yaml := invoke_pipe_stdin_async(t, {"fmt", "--from", "ndjson", "--to", "yaml"}, transmute([]u8)string("{\"a\":1}\n{\"b\":2}\n"))
		defer run_out_destroy(&rf_yaml)
		testing.expect_value(t, rf_yaml.code, 0)
		testing.expect_value(t, rf_yaml.stdout, "a: 1\n---\nb: 2\n")

		rf_toml := invoke_pipe_stdin_async(t, {"fmt", "--from", "ndjson", "--to", "toml"}, transmute([]u8)string("{\"a\":1}\n{\"b\":2}\n"))
		defer run_out_destroy(&rf_toml)
		testing.expect_value(t, rf_toml.code, 5)

		// `--from json-seq --to yaml` emits YAML `---` without raw `0x1e` prefix, while `--seq --to yaml` is rejected.
		rf_seq_yaml := invoke_pipe_stdin_async(t, {"fmt", "--from", "json-seq", "--to", "yaml"}, seq_in)
		defer run_out_destroy(&rf_seq_yaml)
		testing.expect_value(t, rf_seq_yaml.code, 0)
		testing.expect_value(t, rf_seq_yaml.stdout, "a: 1\n---\na: 2\n")

		rf_seq_yaml_rej := invoke_pipe_stdin_async(t, {"fmt", "--seq", "--to", "yaml"}, seq_in)
		defer run_out_destroy(&rf_seq_yaml_rej)
		testing.expect_value(t, rf_seq_yaml_rej.code, 2)

		// Piped `--seq` rejects non-RS NDJSON input with exit 2 across query, check, and fmt.
		nd_in := transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n")
		rq_seq_bad := invoke_pipe_stdin_async(t, {"--seq", "-c", "."}, nd_in)
		defer run_out_destroy(&rq_seq_bad)
		testing.expect_value(t, rq_seq_bad.code, 2)
		testing.expect_value(t, rq_seq_bad.stdout, "")

		rc_seq_bad := invoke_pipe_stdin_async(t, {"check", "--seq"}, nd_in)
		defer run_out_destroy(&rc_seq_bad)
		testing.expect_value(t, rc_seq_bad.code, 2)

		rf_seq_bad := invoke_pipe_stdin_async(t, {"fmt", "--seq"}, nd_in)
		defer run_out_destroy(&rf_seq_bad)
		testing.expect_value(t, rf_seq_bad.code, 2)
		testing.expect_value(t, rf_seq_bad.stdout, "")

		// Scalar followed by `,` (`1,2`) must NOT emit `1\n` before failing on piped `fmt`.
		rf_comma := invoke_pipe_stdin_async(t, {"fmt"}, transmute([]u8)string("1,2\n"))
		defer run_out_destroy(&rf_comma)
		testing.expect_value(t, rf_comma.code, 5)
		testing.expect_value(t, rf_comma.stdout, "")

		// Multi-record NDJSON larger than `--max-memory` succeeds when each record fits, while a single >limit line fails.
		multi_small := strings.builder_make(0, 4096, context.allocator)
		defer strings.builder_destroy(&multi_small)
		for _ in 0 ..< 80 { strings.write_string(&multi_small, "{\"k\":1234567890}\n") }
		multi_bytes := transmute([]u8)strings.to_string(multi_small)
		rc_mem_ok := invoke_pipe_stdin_async(t, {"check", "--from", "ndjson", "--max-memory", "512"}, multi_bytes)
		defer run_out_destroy(&rc_mem_ok)
		testing.expectf(t, rc_mem_ok.code == 0, "multi-record --max-memory failed: %s", rc_mem_ok.stderr)

		rf_mem_ok := invoke_pipe_stdin_async(t, {"fmt", "--from", "ndjson", "--max-memory", "512"}, multi_bytes)
		defer run_out_destroy(&rf_mem_ok)
		testing.expectf(t, rf_mem_ok.code == 0, "fmt multi-record --max-memory failed: %s", rf_mem_ok.stderr)
		testing.expect_value(t, len(rf_mem_ok.stdout), len(multi_bytes))

		oversized := make([]u8, 4096)
		defer delete(oversized)
		oversized[0] = '"'
		for i in 1 ..< len(oversized) - 2 { oversized[i] = 'a' }
		oversized[len(oversized) - 2] = '"'
		oversized[len(oversized) - 1] = '\n'
		rc_mem := invoke_pipe_stdin_async(t, {"check", "--from", "ndjson", "--max-memory", "1024"}, oversized)
		defer run_out_destroy(&rc_mem)
		testing.expect_value(t, rc_mem.code, 5)
		testing.expect(t, strings.contains(rc_mem.stderr, "memory limit"), rc_mem.stderr)
	}
}
