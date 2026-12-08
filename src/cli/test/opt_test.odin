package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

// Verifies mmap read-only input view on files > 16 KiB and safe in-place replacement without mapping.
@(test)
mmap_input_and_in_place_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// Build a > 32 KiB JSON array so `read_input_view` uses mmap when allowed.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 900 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, `{{  "id": %d,  "msg": "row-%04d-padding-text" }}`, i, i)
	}
	strings.write_string(&sb, "]\n")
	raw := strings.to_string(sb)
	testing.expect(t, len(raw) > cli.MMAP_MIN_BYTES * 2, "expected > 32 KiB payload")

	p_fmt := write_tmp_file(t, dir, "big_fmt.json", transmute([]u8)raw)
	defer delete(p_fmt)

	v_map, ok1 := cli.read_input_view(p_fmt, nil, io.Writer{}, context.allocator, allow_mmap = true)
	testing.expect(t, ok1, "read_input_view allow_mmap=true")
	when ODIN_OS == .Darwin || ODIN_OS == .Linux || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD || ODIN_OS == .Windows {
		testing.expect_value(t, v_map.backing, cli.Input_Backing.Mapped)
	}
	testing.expect_value(t, string(v_map.data), raw)
	cli.input_view_release(&v_map)

	v_heap, ok2 := cli.read_input_view(p_fmt, nil, io.Writer{}, context.allocator, allow_mmap = false)
	testing.expect(t, ok2, "read_input_view allow_mmap=false")
	testing.expect_value(t, v_heap.backing, cli.Input_Backing.Heap)
	testing.expect_value(t, string(v_heap.data), raw)
	cli.input_view_release(&v_heap)

	// `fmt --in-place --compact` on > 32 KiB file must safely replace without corrupting or crashing.
	rf := invoke({"fmt", "-i", "-c", p_fmt})
	defer run_out_destroy(&rf)
	testing.expectf(t, rf.code == 0, "rf code=%d stderr=%q", rf.code, rf.stderr)
	after_fmt, ferr := os.read_entire_file(p_fmt, context.allocator)
	testing.expect_value(t, ferr, os.Error(nil))
	defer delete(after_fmt)
	testing.expect(t, len(after_fmt) > 1000 && after_fmt[0] == '[' && after_fmt[len(after_fmt) - 1] == '\n', "formatted file valid")
	testing.expect(t, !strings.contains(string(after_fmt), `  "id"`), "compacted whitespace")

	// `edit --in-place` on > 32 KiB JSON object.
	esb := strings.builder_make()
	defer strings.builder_destroy(&esb)
	strings.write_string(&esb, "{\n  \"target\": 1,\n  \"items\": [")
	for i in 0 ..< 1200 {
		if i > 0 { strings.write_byte(&esb, ',') }
		fmt.sbprintf(&esb, `"item-%04d-abcdefgh"`, i)
	}
	strings.write_string(&esb, "]\n}\n")
	p_edit := write_tmp_file(t, dir, "big_edit.json", transmute([]u8)strings.to_string(esb))
	defer delete(p_edit)

	re := invoke({"edit", "-i", `.target = 99`, p_edit})
	defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 0)
	rq := invoke({"-c", `.target`, p_edit})
	defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 0)
	testing.expect_value(t, rq.stdout, "99\n")

	// Multi-file parallel query over two > 32 KiB mapped files.
	p_dup := write_tmp_file(t, dir, "big_edit2.json", transmute([]u8)strings.to_string(esb))
	defer delete(p_dup)
	rm := invoke({"--threads", "2", "-c", `.target`, p_edit, p_dup})
	defer run_out_destroy(&rm)
	testing.expect_value(t, rm.code, 0)
	testing.expect_value(t, rm.stdout, "99\n1\n")
}

// Verifies `-r` direct projection matches evaluator output on strings with escapes/trailing newlines,
// scalars, missing fields, unbuffered mode, parallel NDJSON, and container pretty-print guard.
@(test)
direct_raw_output_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	// Trailing newline inside raw string must still receive its record-separating newline (`-r` and `-r -u`).
	{
		r1 := invoke_str({"-r", `.msg`}, `{"msg":"line1\n"}`)
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		testing.expect_value(t, r1.stdout, "line1\n\n")

		r2 := invoke_str({"-r", "--unbuffered", `.msg`}, `{"msg":"line1\n"}`)
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		testing.expect_value(t, r2.stdout, "line1\n\n")
	}

	// `-r '[.a, .b]'` (without `-c`) must stay pretty-printed, whereas `-rc '[.a, .b]'` is compact.
	{
		rp := invoke_str({"-r", `[.a, .b]`}, `{"a":"x","b":2}`)
		defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 0)
		testing.expect_value(t, rp.stdout, "[\n  \"x\",\n  2\n]\n")

		rc := invoke_str({"-rc", `[.a, .b]`}, `{"a":"x","b":2}`)
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stdout, "[\"x\",2]\n")
	}

	// Large NDJSON (> 128 KiB): compare `-r .msg` on 1 thread vs 4 threads, plus `-r '.msg, .n'` stream.
	nd := strings.builder_make()
	defer strings.builder_destroy(&nd)
	want_msg := strings.builder_make()
	defer strings.builder_destroy(&want_msg)
	for i in 0 ..< 2200 {
		switch i % 5 {
		case 0:
			fmt.sbprintf(&nd, "{{\"id\":%d,\"msg\":\"plain-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\",\"n\":%d}}\n", i, i, i)
			fmt.sbprintf(&want_msg, "plain-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
		case 1:
			fmt.sbprintf(&nd, "{{\"id\":%d,\"msg\":\"esc\\t\\\"%04d\\\"\\n\",\"n\":true}}\n", i, i)
			fmt.sbprintf(&want_msg, "esc\t\"%04d\"\n\n", i)
		case 2:
			fmt.sbprintf(&nd, "{{\"id\":%d,\"msg\":%d,\"n\":null}}\n", i, i)
			fmt.sbprintf(&want_msg, "%d\n", i)
		case 3:
			fmt.sbprintf(&nd, "{{\"id\":%d,\"n\":false}}\n", i)
			strings.write_string(&want_msg, "null\n")
		case 4:
			fmt.sbprintf(&nd, "{{\"id\":%d,\"msg\":\"u\\u0041\\u00e9-%04d\",\"n\":%d}}\n", i, i, i * 2)
			fmt.sbprintf(&want_msg, "uAé-%04d\n", i)
		}
	}
	path := write_tmp_file(t, dir, "raw_proj.ndjson", transmute([]u8)strings.to_string(nd))
	defer delete(path)

	r_t1 := invoke({"--threads", "1", "-r", `.msg`, path})
	defer run_out_destroy(&r_t1)
	r_t4 := invoke({"--threads", "4", "-r", `.msg`, path})
	defer run_out_destroy(&r_t4)
	testing.expectf(t, r_t1.code == 0, "r_t1 code=%d stderr=%q", r_t1.code, r_t1.stderr)
	testing.expectf(t, r_t4.code == 0, "r_t4 code=%d stderr=%q", r_t4.code, r_t4.stderr)
	testing.expect_value(t, r_t1.stdout, strings.to_string(want_msg))
	testing.expect_value(t, r_t4.stdout, strings.to_string(want_msg))

	// Multi-field stream `-r '.msg, .n'` matches across 1 and 4 threads.
	rs1 := invoke({"--threads", "1", "-r", `.msg, .n`, path})
	defer run_out_destroy(&rs1)
	rs4 := invoke({"--threads", "4", "-r", `.msg, .n`, path})
	defer run_out_destroy(&rs4)
	testing.expect_value(t, rs1.code, 0)
	testing.expect_value(t, rs4.code, 0)
	testing.expect_value(t, rs4.stdout, rs1.stdout)
}

// Verifies parallel `stury check` on NDJSON (syntax, `--skip-bad`, `--dups refuse`, and `--schema`
// with `--report lines|basic|problem`) matches single-threaded output byte-for-byte.
@(test)
parallel_check_ndjson_and_schema_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	schema_path := write_tmp_file(t, dir, "row.schema.json", transmute([]u8)string(
		`{"type":"object","required":["id","name"],"properties":{"id":{"type":"integer","minimum":0},"name":{"type":"string"}}}`,
	))
	defer delete(schema_path)

	// 1. All-valid > 160 KiB NDJSON.
	valid_sb := strings.builder_make()
	defer strings.builder_destroy(&valid_sb)
	for i in 0 ..< 2500 {
		fmt.sbprintf(&valid_sb, "{{\"id\":%d,\"name\":\"user-%04d\",\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}\n", i, i)
	}
	p_valid := write_tmp_file(t, dir, "valid.ndjson", transmute([]u8)strings.to_string(valid_sb))
	defer delete(p_valid)

	{
		r1 := invoke({"check", "--threads", "1", p_valid})
		defer run_out_destroy(&r1)
		r4 := invoke({"check", "--threads", "4", p_valid})
		defer run_out_destroy(&r4)
		testing.expectf(t, r1.code == 0, "r1 code=%d stderr=%q", r1.code, r1.stderr)
		testing.expectf(t, r4.code == 0, "r4 code=%d stderr=%q", r4.code, r4.stderr)
		testing.expect_value(t, r4.stderr, r1.stderr)

		rs1 := invoke({"check", "--threads", "1", "--schema", schema_path, p_valid})
		defer run_out_destroy(&rs1)
		rs4 := invoke({"check", "--threads", "4", "--schema", schema_path, p_valid})
		defer run_out_destroy(&rs4)
		testing.expect_value(t, rs1.code, 0)
		testing.expect_value(t, rs4.code, 0)
		testing.expect_value(t, rs4.stdout, rs1.stdout)
		testing.expect_value(t, rs4.stderr, rs1.stderr)
	}

	// 2. Syntax errors at multiple offsets: test stop-on-first AND `--skip-bad`.
	bad_sb := strings.builder_make()
	defer strings.builder_destroy(&bad_sb)
	for i in 0 ..< 2500 {
		if i == 900 || i == 1900 {
			fmt.sbprintf(&bad_sb, "{{\"id\":%d, BAD_TOKEN}}\n", i)
		} else {
			fmt.sbprintf(&bad_sb, "{{\"id\":%d,\"name\":\"user-%04d\",\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}\n", i, i)
		}
	}
	p_bad := write_tmp_file(t, dir, "bad.ndjson", transmute([]u8)strings.to_string(bad_sb))
	defer delete(p_bad)

	{
		r1 := invoke({"check", "--threads", "1", p_bad})
		defer run_out_destroy(&r1)
		r4 := invoke({"check", "--threads", "4", p_bad})
		defer run_out_destroy(&r4)
		testing.expect_value(t, r1.code, 5)
		testing.expect_value(t, r4.code, 5)
		testing.expect_value(t, r4.stderr, r1.stderr)

		sk1 := invoke({"check", "--threads", "1", "--skip-bad", p_bad})
		defer run_out_destroy(&sk1)
		sk4 := invoke({"check", "--threads", "4", "--skip-bad", p_bad})
		defer run_out_destroy(&sk4)
		testing.expect_value(t, sk1.code, 5)
		testing.expect_value(t, sk4.code, 5)
		testing.expect_value(t, sk4.stderr, sk1.stderr)
	}

	// 3. Duplicate key refusal `--dups refuse`.
	dup_sb := strings.builder_make()
	defer strings.builder_destroy(&dup_sb)
	for i in 0 ..< 2500 {
		if i == 1400 {
			fmt.sbprintf(&dup_sb, "{{\"id\":%d,\"id\":999,\"name\":\"dup\",\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}\n", i)
		} else {
			fmt.sbprintf(&dup_sb, "{{\"id\":%d,\"name\":\"user-%04d\",\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}\n", i, i)
		}
	}
	p_dup := write_tmp_file(t, dir, "dup.ndjson", transmute([]u8)strings.to_string(dup_sb))
	defer delete(p_dup)

	{
		d1 := invoke({"check", "--threads", "1", "--dups", "refuse", p_dup})
		defer run_out_destroy(&d1)
		d4 := invoke({"check", "--threads", "4", "--dups", "refuse", p_dup})
		defer run_out_destroy(&d4)
		testing.expect_value(t, d1.code, 5)
		testing.expect_value(t, d4.code, 5)
		testing.expect_value(t, d4.stderr, d1.stderr)
	}

	// 4. Schema failures across `--report lines`, `basic`, and `problem`.
	inv_sb := strings.builder_make()
	defer strings.builder_destroy(&inv_sb)
	for i in 0 ..< 2500 {
		if i == 700 || i == 1800 {
			strings.write_string(&inv_sb, "{\"id\":-5,\"name\":123,\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}\n")
		} else {
			fmt.sbprintf(&inv_sb, "{{\"id\":%d,\"name\":\"user-%04d\",\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}\n", i, i)
		}
	}
	p_inv := write_tmp_file(t, dir, "inv.ndjson", transmute([]u8)strings.to_string(inv_sb))
	defer delete(p_inv)

	for rep in ([3]string{"lines", "basic", "problem"}) {
		s1 := invoke({"check", "--threads", "1", "--schema", schema_path, "--report", rep, p_inv})
		defer run_out_destroy(&s1)
		s4 := invoke({"check", "--threads", "4", "--schema", schema_path, "--report", rep, p_inv})
		defer run_out_destroy(&s4)
		testing.expect_value(t, s1.code, 1)
		testing.expect_value(t, s4.code, 1)
		testing.expect_value(t, s4.stdout, s1.stdout)
		testing.expect_value(t, s4.stderr, s1.stderr)
	}
}

// Verifies single-pass subtree JSON serializer (`append_fast_json_node`), non-canonical escape
// fallback, `--dups all` fallback, and bulk indent rendering across deep nesting.
@(test)
fast_json_node_and_render_scratch_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Subtree extraction with clean strings, escaped strings, non-canonical escapes (`\/`, `\u0041`, DEL).
	doc_src := `{"a":{"s":"plain","esc":"a\nb\"c\\d","slash":"a\/b","u":"\u0041","del":"x` + "\x7f" + `y","nums":[0,-1,3.5,true,false,null],"empty":{}}}`
	{
		rc := invoke_str({"-c", `select(true) | .a`}, doc_src)
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stdout, "{\"s\":\"plain\",\"esc\":\"a\\nb\\\"c\\\\d\",\"slash\":\"a/b\",\"u\":\"A\",\"del\":\"x\\u007fy\",\"nums\":[0,-1,3.5,true,false,null],\"empty\":{}}\n")

		rp := invoke_str({`.a`}, doc_src)
		defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 0)
		testing.expect(t, strings.contains(rp.stdout, "\"slash\": \"a/b\""), rp.stdout)
		testing.expect(t, strings.contains(rp.stdout, "\"u\": \"A\""), rp.stdout)
	}

	// Clean subtree (no non-canonical escapes) in both compact and pretty modes.
	clean_src := `{"wrap":{"k1":"hello","k2":[1,2,{"nested":"ok"}],"k3":true}}`
	{
		rc := invoke_str({"-c", `.wrap`}, clean_src)
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stdout, "{\"k1\":\"hello\",\"k2\":[1,2,{\"nested\":\"ok\"}],\"k3\":true}\n")

		rp := invoke_str({`.wrap`}, clean_src)
		defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 0)
		testing.expect_value(t, rp.stdout, "{\n  \"k1\": \"hello\",\n  \"k2\": [\n    1,\n    2,\n    {\n      \"nested\": \"ok\"\n    }\n  ],\n  \"k3\": true\n}\n")
	}

	// Deep nesting (> 40 levels, exceeding 64-byte bulk indent chunk) with spaces and `--tab`.
	deep_sb := strings.builder_make()
	defer strings.builder_destroy(&deep_sb)
	for _ in 0 ..< 40 { strings.write_string(&deep_sb, `{"x":`) }
	strings.write_byte(&deep_sb, '1')
	for _ in 0 ..< 40 { strings.write_byte(&deep_sb, '}') }
	{
		rs := invoke_str({`.`}, strings.to_string(deep_sb))
		defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		// 40 * 2 = 80 spaces before `"x": 1`
		want_80 := strings.repeat(" ", 80)
		defer delete(want_80)
		testing.expect(t, strings.contains(rs.stdout, want_80), "expected 80-space bulk indent")

		rt := invoke_str({"--tab", `.`}, strings.to_string(deep_sb))
		defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 0)
		want_40t := strings.repeat("\t", 40)
		defer delete(want_40t)
		testing.expect(t, strings.contains(rt.stdout, want_40t), "expected 40-tab bulk indent")
	}

	// `--dups all` disables fast raw-tape JSON bypass so object rendering deduplicates keys identically to jq.
	{
		rd := invoke_str({"--dups", "all", "-c", `select(true) | .a`}, `{"a":{"x":1,"x":2}}`)
		defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 0)
		testing.expect_value(t, rd.stdout, "{\"x\":2}\n")
	}
}
