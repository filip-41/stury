package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:testkit"

// Streaming columnar `fmt` lane coverage. In-process `invoke` captures
// stdout to a buffer, so the regular-file streaming lane never engages
// there; `force_regular_stdout = true` injects the regular-file sink kind
// (see `Out_Stream.force_regular_file`), which deterministically
// exercises the prescan + `columnar_writer_doc`/flush glue in the gate.
// The subprocess test at the bottom additionally covers the real
// `fstat(os.stdout)` path when a built binary is available.

@(test)
cli_fmt_stream_regular_file_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	csv_f := write_tmp_file(t, dir, "t.csv", transmute([]u8)string("a,b\n1,x\n2,y\n"))
	defer delete(csv_f)
	seq_f := write_tmp_file(t, dir, "t.seq", transmute([]u8)string("\x1e{\"a\":1,\"b\":\"x\"}\n\x1e{\"a\":2,\"b\":\"y\"}\n"))
	defer delete(seq_f)
	nd_f := write_tmp_file(t, dir, "r.ndjson", transmute([]u8)string("{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n{\"a\":3,\"b\":null}\n"))
	defer delete(nd_f)

	Shape :: struct {
		name: string,
		args: []string,
		want: string,
	}
	shapes := [?]Shape{
		{name = "csv", args = {"fmt", "--from", "csv", "--infer"}, want = "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n"},
		{name = "seq", args = {"fmt", "--from", "json-seq"}, want = "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n"},
		{name = "ndjson", args = {"fmt", "--from", "ndjson"}, want = "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n{\"a\":3,\"b\":null}\n"},
	}
	files := [?]string{csv_f, seq_f, nd_f}
	for shape_i in 0 ..< len(shapes) {
		shape := shapes[shape_i]
		f := files[shape_i]
		for to in ([?]string{"parquet", "arrow"}) {
			args := make([dynamic]string, 0, 8)
			defer delete(args)
			for a in shape.args { append(&args, a) }
			append(&args, "--to", to, f)

			rb := invoke(args[:])
			defer run_out_destroy(&rb)
			testing.expectf(t, rb.code == 0, "%s to %s buffered failed: %s", shape.name, to, rb.stderr)
			want := columnar_readback(t, dir, to, transmute([]u8)rb.stdout)
			defer delete(transmute([]u8)want)
			testing.expectf(t, want == shape.want, "%s to %s buffered readback=%s", shape.name, to, want)

			rs := invoke(args[:], force_regular_stdout = true)
			defer run_out_destroy(&rs)
			testing.expectf(t, rs.code == 0, "%s to %s streamed failed: %s", shape.name, to, rs.stderr)
			got := columnar_readback(t, dir, to, transmute([]u8)rs.stdout)
			defer delete(transmute([]u8)got)
			testing.expectf(t, got == want, "%s to %s streamed=%s buffered=%s", shape.name, to, got, want)
		}
	}

	// Chunk flushing: more rows than the columnar writer's flush chunk
	// (65,536) forces mid-stream RowGroup/RecordBatch flushes in pass 2.
	large_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&large_sb)
	for i in 0 ..< 70000 {
		fmt.sbprintf(&large_sb, "{{\"a\":%d,\"b\":\"x%d\"}}\n", i, i % 100)
	}
	large_f := write_tmp_file(t, dir, "large.ndjson", transmute([]u8)strings.to_string(large_sb))
	defer delete(large_f)
	for to in ([?]string{"parquet", "arrow"}) {
		args := [?]string{"fmt", "--from", "ndjson", "--to", to, large_f}
		rb := invoke(args[:])
		defer run_out_destroy(&rb)
		testing.expectf(t, rb.code == 0, "large to %s buffered failed: %s", to, rb.stderr)
		want := columnar_readback(t, dir, to, transmute([]u8)rb.stdout)
		defer delete(transmute([]u8)want)
		rs := invoke(args[:], force_regular_stdout = true)
		defer run_out_destroy(&rs)
		testing.expectf(t, rs.code == 0, "large to %s streamed failed: %s", to, rs.stderr)
		got := columnar_readback(t, dir, to, transmute([]u8)rs.stdout)
		defer delete(transmute([]u8)got)
		testing.expectf(t, got == want, "large to %s streamed readback (%d bytes) != buffered (%d bytes)", to, len(got), len(want))
	}
}

// `--compress` stays buffered (docs/cli.md): with a regular-file sink
// the output must be a complete gzip stream on success and nothing at
// all on failure, never a partial compressed file.
@(test)
cli_fmt_compress_regular_file_stays_buffered :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	nd_f := write_tmp_file(t, dir, "r.ndjson", transmute([]u8)string("{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n"))
	defer delete(nd_f)
	for to in ([?]string{"parquet", "arrow"}) {
		r := invoke({"fmt", "--compress", "gz", "--to", to, nd_f}, force_regular_stdout = true)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "compress to %s failed: %s", to, r.stderr)
		testing.expect(t, len(r.stdout) > 0, "compress must emit a gzip stream")
		dec, kind, owned, derr := engine.maybe_decompress(transmute([]u8)r.stdout)
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, kind, engine.Compression_Kind.Gzip)
		defer if owned { delete(dec) }
		got := columnar_readback(t, dir, to, dec)
		defer delete(transmute([]u8)got)
		testing.expect_value(t, got, "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n")
	}

	bad_f := write_tmp_file(t, dir, "bad.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":\"x\"}\n"))
	defer delete(bad_f)
	for to in ([?]string{"parquet", "arrow"}) {
		r := invoke({"fmt", "--compress", "gz", "--to", to, bad_f}, force_regular_stdout = true)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code != 0, "compress to %s conflicting input must fail", to)
		testing.expectf(t, len(r.stdout) == 0, "compress to %s must write nothing on failure (got %d bytes)", to, len(r.stdout))
	}
}

// End-to-end subprocess coverage with a real regular-file stdout
// redirect, against a built binary (`STURY_BINARY` env override, else
// `build/stury-minimal`, else `build/stury`). Skips when no binary is
// present; the injection test above covers the same lane in the gate.
@(test)
cli_fmt_stream_regular_file_subprocess :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bin := ""
	bin_owned := false
	if env_bin, ok := os.lookup_env("STURY_BINARY", context.allocator); ok && env_bin != "" {
		bin = env_bin
		bin_owned = true
		testing.expectf(t, os.exists(bin), "STURY_BINARY=%s does not exist", bin)
	} else {
		if ok { delete(env_bin, context.allocator) }
		for cand in ([?]string{"build/stury-minimal", "build/stury-minimal.exe", "build/stury", "build/stury.exe"}) {
			if os.exists(cand) {
				bin = cand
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
	csv_f := write_tmp_file(t, dir, "t.csv", transmute([]u8)string("a,b\n1,x\n2,y\n"))
	defer delete(csv_f)
	seq_f := write_tmp_file(t, dir, "t.seq", transmute([]u8)string("\x1e{\"a\":1,\"b\":\"x\"}\n\x1e{\"a\":2,\"b\":\"y\"}\n"))
	defer delete(seq_f)
	nd_f := write_tmp_file(t, dir, "r.ndjson", transmute([]u8)string("{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n"))
	defer delete(nd_f)

	Shape :: struct {
		name: string,
		args: []string,
		want: string,
	}
	shapes := [?]Shape{
		{name = "csv", args = {"fmt", "--from", "csv", "--infer"}, want = "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n"},
		{name = "seq", args = {"fmt", "--from", "json-seq"}, want = "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n"},
		{name = "ndjson", args = {"fmt", "--from", "ndjson"}, want = "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n"},
	}
	files := [?]string{csv_f, seq_f, nd_f}

	run_sub :: proc(t: ^testing.T, dir, bin: string, args: []string) -> []u8 {
		out_path := join_path(t, dir, "sub-out.bin")
		defer delete(out_path)
		err_path := join_path(t, dir, "sub-err.txt")
		defer delete(err_path)
		of, oerr := os.open(out_path, {.Write, .Trunc, .Create, .Inheritable})
		testing.expect_value(t, oerr, nil)
		ef, eerr := os.open(err_path, {.Write, .Trunc, .Create, .Inheritable})
		testing.expect_value(t, eerr, nil)
		cmd := make([]string, len(args) + 1, context.allocator)
		defer delete(cmd)
		cmd[0] = bin
		for a, i in args { cmd[i + 1] = a }
		proc_h, perr := os.process_start({command = cmd[:], stdout = of, stderr = ef})
		testing.expect_value(t, perr, nil)
		state, werr := os.process_wait(proc_h)
		testing.expect_value(t, werr, nil)
		os.close(of)
		os.close(ef)
		testing.expectf(t, state.exit_code == 0, "subprocess %v exit=%d", args, state.exit_code)
		blob, rerr := os.read_entire_file_from_path(out_path, context.allocator)
		testing.expect_value(t, rerr, nil)
		return blob
	}

	for shape_i in 0 ..< len(shapes) {
		shape := shapes[shape_i]
		f := files[shape_i]
		for to in ([?]string{"parquet", "arrow"}) {
			args := make([dynamic]string, 0, 8)
			defer delete(args)
			for a in shape.args { append(&args, a) }
			append(&args, "--to", to, f)
			blob := run_sub(t, dir, bin, args[:])
			defer delete(blob)
			got := columnar_readback(t, dir, to, blob)
			defer delete(transmute([]u8)got)
			testing.expectf(t, got == shape.want, "%s to %s subprocess readback=%s want=%s", shape.name, to, got, shape.want)
		}
	}
}

@(test)
cli_fmt_stream_tabular_prescan_fallback_and_dropped_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Empty NDJSON / empty JSON array (and header-only CSV to Parquet) fail cleanly with "requires at least one column";
	// header-only CSV to Arrow emits valid 0-row Arrow IPC (`G060-F04`), and streaming prescan fallback matches buffered output.
	hdr_only := write_tmp_str(t, dir, "empty_rows.csv", "a,b\n"); defer delete(hdr_only)
	empty_nd := write_tmp_str(t, dir, "empty.ndjson", ""); defer delete(empty_nd)
	empty_json := write_tmp_str(t, dir, "empty.json", "[]"); defer delete(empty_json)
	for path in ([?]string{empty_nd, empty_json, hdr_only}) {
		for to in ([?]string{"parquet", "arrow"}) {
			rb := invoke({"fmt", "--to", to, path}); defer run_out_destroy(&rb)
			if path == hdr_only && to == "arrow" {
				testing.expect_value(t, rb.code, 0)
				testing.expect(t, len(rb.stdout) > 0, "expected 0-row Arrow IPC output")
			} else {
				testing.expect_value(t, rb.code, 5)
				testing.expectf(t, strings.contains(rb.stderr, "requires at least one column"), "%s to %s stderr=%s", path, to, rb.stderr)
			}
			if path == hdr_only {
				rs := invoke({"fmt", "--from", "csv", "--to", to, hdr_only}, force_regular_stdout = true); defer run_out_destroy(&rs)
				testing.expect_value(t, rs.code, rb.code)
				testing.expect_value(t, rs.stderr, rb.stderr)
			}
		}
	}

	// `--range` refusal on columnar targets.
	rng_nd := write_tmp_str(t, dir, "r.ndjson", "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n"); defer delete(rng_nd)
	for to in ([?]string{"parquet", "arrow"}) {
		expect_cli(t, {"fmt", "--from", "ndjson", "--to", to, "--range", "1:1-2:8", rng_nd}, want_code = 2, stderr_contains = "--range cannot be combined")
	}

	// Malformed CSV (unclosed quote) must also fail consistently when streaming prescan rejects it.
	bad_csv := write_tmp_file(t, dir, "bad.csv", transmute([]u8)string("a,b\n1,\"unterminated\n")); defer delete(bad_csv)
	for to in ([?]string{"parquet", "arrow"}) {
		rb := invoke({"fmt", "--from", "csv", "--to", to, bad_csv}); defer run_out_destroy(&rb)
		rs := invoke({"fmt", "--from", "csv", "--to", to, bad_csv}, force_regular_stdout = true); defer run_out_destroy(&rs)
		testing.expect_value(t, rb.code, 5)
		testing.expect_value(t, rs.code, 5)
	}

	// Streaming columnar `fmt --facts` records source dropped facts (e.g. YAML comments -> Parquet).
	yml_f := write_tmp_file(t, dir, "c.yaml", transmute([]u8)string("# hdr\na: 1\n---\na: 2\n")); defer delete(yml_f)
	rf := invoke({"fmt", "--facts", "--to", "parquet", yml_f}, force_regular_stdout = true); defer run_out_destroy(&rf)
	testing.expectf(t, rf.code == 0, "yaml->parquet stream failed: %s", rf.stderr)
	testing.expect(t, strings.contains(rf.stderr, "dropped comments"), rf.stderr)

	// `diff --emit-patch` accepts 1-doc NDJSON vs 1-doc JSON cleanly without synthetic `/0/` paths.
	nd1 := write_tmp_file(t, dir, "one.ndjson", transmute([]u8)string("{\"a\":1}\n")); defer delete(nd1)
	js1 := write_tmp_file(t, dir, "one.json", transmute([]u8)string(`{"a":2}`)); defer delete(js1)
	rd := invoke({"diff", "--emit-patch", nd1, js1}); defer run_out_destroy(&rd)
	testing.expect_value(t, rd.code, 1)
	testing.expect(t, strings.contains(rd.stdout, `"/a"`) && !strings.contains(rd.stdout, `"/0/`), rd.stdout)
}
