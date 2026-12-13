package cli_tests

import "base:intrinsics"
import "core:strings"
import "core:testing"
import "stury:testkit"

// Encodes `raw` as a valid single-frame RFC 8878 Zstandard stream (Raw_Block or RLE_Block).
@(private = "file")
make_zstd_bytes :: proc(raw: []u8, use_rle := false, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	append(&out, 0x28, 0xB5, 0x2F, 0xFD) // RFC 8878 Magic
	append(&out, 0xA0)                   // Single_Segment=1, FCS=4B u32le
	fcs: [4]u8
	intrinsics.unaligned_store((^u32le)(&fcs[0]), u32le(u32(len(raw))))
	append(&out, ..fcs[:])

	if len(raw) == 0 {
		append(&out, 0x01, 0x00, 0x00)
		return out[:]
	}
	if use_rle {
		b0 := raw[0]
		uniform := true
		for b in raw[1:] {
			if b != b0 { uniform = false; break }
		}
		if uniform {
			pos := 0
			for pos < len(raw) {
				chunk := min(len(raw) - pos, 128 * 1024)
				last := u32(1) if pos + chunk >= len(raw) else u32(0)
				bh := last | (u32(1) << 1) | (u32(chunk) << 3)
				append(&out, u8(bh & 0xFF), u8((bh >> 8) & 0xFF), u8((bh >> 16) & 0xFF), b0)
				pos += chunk
			}
			return out[:]
		}
	}
	pos := 0
	for pos < len(raw) {
		chunk := min(len(raw) - pos, 128 * 1024)
		last := u32(1) if pos + chunk >= len(raw) else u32(0)
		bh := last | (u32(chunk) << 3)
		append(&out, u8(bh & 0xFF), u8((bh >> 8) & 0xFF), u8((bh >> 16) & 0xFF))
		append(&out, ..raw[pos:][:chunk])
		pos += chunk
	}
	return out[:]
}

@(test)
cli_arrow_parquet_convert_query_check_diff_schema_and_explain :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src := `[{"id":1,"city":"Prague","temp":18.5},{"id":2,"city":"Oslo","temp":7.0},{"id":3,"city":"Rome","temp":24.25}]`
	json_f := write_tmp_file(t, dir, "cities.json", transmute([]u8)src); defer delete(json_f)

	// 1. `fmt --to parquet` and `fmt --to arrow` and `fmt --to arrow:stream`.
	rpq := invoke({"fmt", "--to", "parquet", json_f}); defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	testing.expect(t, len(rpq.stdout) >= 12 && rpq.stdout[:4] == "PAR1" && rpq.stdout[len(rpq.stdout) - 4:] == "PAR1")
	pq_f := write_tmp_file(t, dir, "cities.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	raf := invoke({"fmt", "--to", "arrow", pq_f}); defer run_out_destroy(&raf)
	testing.expect_value(t, raf.code, 0)
	testing.expect(t, len(raf.stdout) >= 16 && raf.stdout[:6] == "ARROW1" && raf.stdout[len(raf.stdout) - 6:] == "ARROW1")
	af_f := write_tmp_file(t, dir, "cities.arrow", transmute([]u8)raf.stdout); defer delete(af_f)

	ras := invoke({"fmt", "--to", "arrow:stream", af_f}); defer run_out_destroy(&ras)
	testing.expect_value(t, ras.code, 0)
	as_f := write_tmp_file(t, dir, "cities.arrows", transmute([]u8)ras.stdout); defer delete(as_f)

	// 2. `check` on Parquet, Arrow File, Arrow Stream.
	for path in ([3]string{pq_f, af_f, as_f}) {
		rc := invoke({"check", path}); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 0, "check %s failed: %s", path, rc.stderr)
	}

	// 3. jq & JSONPath queries over Parquet and Arrow default to record-per-row framing (matching CSV/NDJSON),
	//    while `-s`/`--slurp` collects all rows into one array.
	rq1 := invoke({"-c", "select(.temp > 15) | .city", pq_f}); defer run_out_destroy(&rq1)
	testing.expect_value(t, rq1.code, 0)
	testing.expect_value(t, rq1.stdout, "\"Prague\"\n\"Rome\"\n")

	rq1s := invoke({"-c", "-s", "[.[] | select(.temp > 15) | .city]", pq_f}); defer run_out_destroy(&rq1s)
	testing.expect_value(t, rq1s.code, 0)
	testing.expect_value(t, rq1s.stdout, `["Prague","Rome"]` + "\n")

	rq2 := invoke({"-c", "--jsonpath", "$.city", af_f}); defer run_out_destroy(&rq2)
	testing.expect_value(t, rq2.code, 0)
	testing.expect_value(t, rq2.stdout, "\"Prague\"\n\"Oslo\"\n\"Rome\"\n")

	// Read Parquet from stdin with `--from parquet` (record-per-row and `-s` slurp)!
	rq_stdin := invoke({"-c", "--from", "parquet", ".city"}, transmute([]u8)rpq.stdout); defer run_out_destroy(&rq_stdin)
	testing.expect_value(t, rq_stdin.code, 0)
	testing.expect_value(t, rq_stdin.stdout, "\"Prague\"\n\"Oslo\"\n\"Rome\"\n")

	rq_stdin_s := invoke({"-c", "-s", "--from", "parquet", ".[0].city"}, transmute([]u8)rpq.stdout); defer run_out_destroy(&rq_stdin_s)
	testing.expect_value(t, rq_stdin_s.code, 0)
	testing.expect_value(t, rq_stdin_s.stdout, `"Prague"` + "\n")

	// 4. `diff` across Parquet and Arrow reports identical content (exit 0).
	rdiff := invoke({"diff", pq_f, af_f}); defer run_out_destroy(&rdiff)
	testing.expect_value(t, rdiff.code, 0)

	// 5. `schema infer` on Parquet -> `schema check` on Arrow!
	rinf := invoke({"schema", "infer", pq_f}); defer run_out_destroy(&rinf)
	testing.expect_value(t, rinf.code, 0)
	sc_f := write_tmp_file(t, dir, "cities.schema.json", transmute([]u8)rinf.stdout); defer delete(sc_f)

	rschk := invoke({"schema", "check", "--schema", sc_f, af_f}); defer run_out_destroy(&rschk)
	testing.expect_value(t, rschk.code, 0)

	// 6. `--explain` shows `Apache Parquet`, `framing: elements`, and column-pruned direct/record route on stderr!
	rexp := invoke({"--explain", "-c", ".city", pq_f}); defer run_out_destroy(&rexp)
	testing.expect_value(t, rexp.code, 0)
	testing.expect(t, strings.contains(rexp.stderr, "Apache Parquet"), rexp.stderr)
	testing.expect(t, strings.contains(rexp.stderr, "framing: elements"), rexp.stderr)
	testing.expect(t, strings.contains(rexp.stderr, "route: projection_direct"), rexp.stderr)
	testing.expect_value(t, rexp.stdout, "\"Prague\"\n\"Oslo\"\n\"Rome\"\n")

	// 7. Binary TTY guard refuses raw Parquet/Arrow output to terminal.
	rtty := invoke({"--to", "parquet", ".", json_f}, stdout_tty = true); defer run_out_destroy(&rtty)
	testing.expect_value(t, rtty.code, 2)
	testing.expect(t, strings.contains(rtty.stderr, "Parquet"), rtty.stderr)

	// 8. `edit` refuses lossless edit on rewrite-only Parquet cleanly.
	redit := invoke({"edit", ".[0].id = 99", pq_f}); defer run_out_destroy(&redit)
	testing.expect(t, redit.code != 0)
	testing.expect(t, len(redit.stderr) > 0)

	// 9. `fmt --to yaml` works directly from Parquet, Arrow File, and Arrow Stream (tabular extension).
	for path in ([3]string{pq_f, af_f, as_f}) {
		ry := invoke({"fmt", "--to", "yaml", "--sort-keys", path}); defer run_out_destroy(&ry)
		testing.expectf(t, ry.code == 0, "fmt --to yaml %s failed: %s", path, ry.stderr)
		testing.expect(t, strings.contains(ry.stdout, "city: Prague"), ry.stdout)
		testing.expect(t, strings.contains(ry.stdout, "temp: 18.5"), ry.stdout)
	}

	// 10. Empty object key `[{"": 1}]` roundtrips through Arrow and Parquet cleanly.
	for fmt_name in ([2]string{"arrow", "parquet"}) {
		rempty := invoke({"fmt", "--from", "json", "--to", fmt_name}, transmute([]u8)string(`[{"":1}]`))
		defer run_out_destroy(&rempty)
		testing.expectf(t, rempty.code == 0, "empty key to %s failed: %s", fmt_name, rempty.stderr)
		rback := invoke({"-c", "--from", fmt_name, `.[""]`}, transmute([]u8)rempty.stdout)
		defer run_out_destroy(&rback)
		testing.expect_value(t, rback.code, 0)
		testing.expect_value(t, rback.stdout, "1\n")
	}

	// 11. Stdin `.zst` transparently decompresses even with explicit `--from parquet` or `--from arrow`.
	z_pq_stdin := make_zstd_bytes(transmute([]u8)rpq.stdout); defer delete(z_pq_stdin)
	rpq_zst_in := invoke({"-c", "-s", "--from", "parquet", ".[1].city"}, z_pq_stdin); defer run_out_destroy(&rpq_zst_in)
	testing.expectf(t, rpq_zst_in.code == 0, "stdin zst --from parquet failed: %s", rpq_zst_in.stderr)
	testing.expect_value(t, rpq_zst_in.stdout, `"Oslo"` + "\n")

	z_af_stdin := make_zstd_bytes(transmute([]u8)raf.stdout); defer delete(z_af_stdin)
	raf_zst_in := invoke({"-c", "-s", "--from", "arrow", ".[2].city"}, z_af_stdin); defer run_out_destroy(&raf_zst_in)
	testing.expectf(t, raf_zst_in.code == 0, "stdin zst --from arrow failed: %s", raf_zst_in.stderr)
	testing.expect_value(t, raf_zst_in.stdout, `"Rome"` + "\n")

	// 12. Standard non-single-segment zstd frame with large window descriptor (1 MiB) + small payload succeeds under `--max-memory 32768`.
	win_zst: [dynamic]u8; defer delete(win_zst)
	append(&win_zst, 0x28, 0xB5, 0x2F, 0xFD) // Magic
	append(&win_zst, 0x00)                   // Single_Segment=0, FCS=0
	append(&win_zst, 0x50)                   // Window_Descriptor: exponent=10 (1 << 20 = 1 MiB)
	payload := `{"ok":true}` + "\n"
	bh := u32(1) | (u32(len(payload)) << 3)
	append(&win_zst, u8(bh & 0xFF), u8((bh >> 8) & 0xFF), u8((bh >> 16) & 0xFF))
	append(&win_zst, ..transmute([]u8)payload)
	rwin := invoke({"--max-memory", "32768", "-c", ".ok"}, win_zst[:]); defer run_out_destroy(&rwin)
	testing.expectf(t, rwin.code == 0, "small payload with 1MiB zstd window failed: %s", rwin.stderr)
	testing.expect_value(t, rwin.stdout, "true\n")
}

@(test)
cli_transparent_zstd_all_formats_and_bomb_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `.json.zst` file + stdin zstd auto-detection.
	z_json_bytes := make_zstd_bytes(transmute([]u8)string(`{"hello":"zstd","n":42}` + "\n"))
	defer delete(z_json_bytes)
	z_json := write_tmp_file(t, dir, "data.json.zst", z_json_bytes); defer delete(z_json)

	rf := invoke({"-c", ".hello", z_json}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, `"zstd"` + "\n")

	rs := invoke({"-c", ".n"}, z_json_bytes); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 0)
	testing.expect_value(t, rs.stdout, "42\n")

	// 2. Concatenated multi-frame `.ndjson.zst` + `check`.
	f1 := make_zstd_bytes(transmute([]u8)string("{\"a\":1}\n")); defer delete(f1)
	f2 := make_zstd_bytes(transmute([]u8)string("{\"a\":2}\n")); defer delete(f2)
	mm := make([dynamic]u8, 0, len(f1) + len(f2)); defer delete(mm)
	append(&mm, ..f1); append(&mm, ..f2)
	z_nd := write_tmp_file(t, dir, "events.ndjson.zst", mm[:]); defer delete(z_nd)

	rmm := invoke({"-c", ".a", z_nd}); defer run_out_destroy(&rmm)
	testing.expect_value(t, rmm.code, 0)
	testing.expect_value(t, rmm.stdout, "1\n2\n")

	rchk := invoke({"check", z_nd}); defer run_out_destroy(&rchk)
	testing.expect_value(t, rchk.code, 0)

	// 3. `.csv.zst` and `.yaml.zst`.
	z_csv_bytes := make_zstd_bytes(transmute([]u8)string("a,b\n10,20\n")); defer delete(z_csv_bytes)
	z_csv := write_tmp_file(t, dir, "table.csv.zst", z_csv_bytes); defer delete(z_csv)
	rcsv := invoke({"-c", ".b", z_csv}); defer run_out_destroy(&rcsv)
	testing.expect_value(t, rcsv.code, 0)
	testing.expect_value(t, rcsv.stdout, `"20"` + "\n")

	z_yml_bytes := make_zstd_bytes(transmute([]u8)string("env: prod\nport: 8080\n")); defer delete(z_yml_bytes)
	z_yml := write_tmp_file(t, dir, "cfg.yaml.zst", z_yml_bytes); defer delete(z_yml)
	ryml := invoke({"-c", ".port", z_yml}); defer run_out_destroy(&ryml)
	testing.expect_value(t, ryml.code, 0)
	testing.expect_value(t, ryml.stdout, "8080\n")

	// 4. `.parquet.zst`: outer zstd container transparently unwrapped before Parquet decode!
	rpq := invoke({"fmt", "--from", "json", "--to", "parquet"}, transmute([]u8)string(`[{"x":7},{"x":9}]`))
	defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	z_pq_bytes := make_zstd_bytes(transmute([]u8)rpq.stdout); defer delete(z_pq_bytes)
	z_pq := write_tmp_file(t, dir, "data.parquet.zst", z_pq_bytes); defer delete(z_pq)
	rpqz := invoke({"-c", "-s", "[.[].x]", z_pq}); defer run_out_destroy(&rpqz)
	testing.expect_value(t, rpqz.code, 0)
	testing.expect_value(t, rpqz.stdout, "[7,9]\n")

	// 5. Directory walk transparently reads `.json.zst` (and skips it under `-i`).
	wdir := make_tmp_dir(t); defer drop_tmp_dir(wdir)
	wfile := write_tmp_file(t, wdir, "one.json.zst", z_json_bytes); defer delete(wfile)
	rwalk := invoke({"-r", ".hello", wdir}); defer run_out_destroy(&rwalk)
	testing.expect_value(t, rwalk.code, 0)
	testing.expect_value(t, rwalk.stdout, "zstd\n")

	// 6. `--in-place` refused on `.zst` files.
	rip := invoke({"edit", "-i", ".n = 1", z_json}); defer run_out_destroy(&rip)
	testing.expect_value(t, rip.code, 2)
	testing.expect(t, strings.contains(rip.stderr, "compressed"), rip.stderr)

	// 7. Zstd bomb (`256 KiB` RLE-compressed to ~20 bytes) refused under `--max-memory 32768`.
	bomb_raw := make([]u8, 256 * 1024); defer delete(bomb_raw)
	for i in 0 ..< len(bomb_raw) { bomb_raw[i] = ' ' }
	bomb_zst := make_zstd_bytes(bomb_raw, use_rle = true); defer delete(bomb_zst)
	testing.expect(t, len(bomb_zst) < 64)
	bomb_f := write_tmp_file(t, dir, "bomb.json.zst", bomb_zst); defer delete(bomb_f)
	rbomb := invoke({"--max-memory", "32768", ".", bomb_f}); defer run_out_destroy(&rbomb)
	testing.expect_value(t, rbomb.code, 5)
	testing.expect(t, strings.contains(rbomb.stderr, "memory"), rbomb.stderr)

	// 8. Corrupt zstd exits 5 with clean error.
	bad_zst := write_tmp_file(t, dir, "bad.json.zst", []u8{0x28, 0xB5, 0x2F, 0xFD, 0xFF, 0xFF, 0xFF}); defer delete(bad_zst)
	rbad := invoke({".", bad_zst}); defer run_out_destroy(&rbad)
	testing.expect_value(t, rbad.code, 5)
	testing.expect(t, strings.contains(rbad.stderr, "zstd"), rbad.stderr)
}

@(test)
cli_binary_container_projections_and_stubs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Flat 10-row Arrow and Parquet container projections (record-per-row and `-s` slurp) plus CBOR/Msgpack.
	flat_json := `[{"a":0,"b":7},{"a":10,"b":107},{"a":20,"b":207},{"a":30,"b":307},{"a":40,"b":407},{"a":50,"b":507},{"a":60,"b":607},{"a":70,"b":707},{"a":80,"b":807},{"a":90,"b":907}]`
	for fmt_name in ([4]string{"arrow", "parquet", "cbor", "msgpack"}) {
		enc := invoke({"fmt", "--from", "json", "--to", fmt_name}, transmute([]u8)flat_json)
		defer run_out_destroy(&enc)
		testing.expectf(t, enc.code == 0, "encode %s failed: %s", fmt_name, enc.stderr)
		raw := transmute([]u8)enc.stdout
		is_rec := fmt_name == "arrow" || fmt_name == "parquet"

		r0 := invoke({"-c", "-s", "--from", fmt_name, ".[0]"} if is_rec else {"-c", "--from", fmt_name, ".[0]"}, raw); defer run_out_destroy(&r0)
		testing.expectf(t, r0.code == 0, "%s .[0] failed: %s", fmt_name, r0.stderr)
		testing.expect_value(t, r0.stdout, `{"a":0,"b":7}` + "\n")

		r5 := invoke({"-c", "-s", "--from", fmt_name, ".[5]"} if is_rec else {"-c", "--from", fmt_name, ".[5]"}, raw); defer run_out_destroy(&r5)
		testing.expectf(t, r5.code == 0, "%s .[5] failed: %s", fmt_name, r5.stderr)
		testing.expect_value(t, r5.stdout, `{"a":50,"b":507}` + "\n")

		rlen := invoke({"-c", "-s", "--from", fmt_name, "length"} if is_rec else {"-c", "--from", fmt_name, "length"}, raw); defer run_out_destroy(&rlen)
		testing.expectf(t, rlen.code == 0, "%s length failed: %s", fmt_name, rlen.stderr)
		testing.expect_value(t, rlen.stdout, "10\n")

		rkeys := invoke({"-c", "-s", "--from", fmt_name, ".[5] | keys"} if is_rec else {"-c", "--from", fmt_name, ".[5] | keys"}, raw); defer run_out_destroy(&rkeys)
		testing.expectf(t, rkeys.code == 0, "%s .[5] | keys failed: %s", fmt_name, rkeys.stderr)
		testing.expect_value(t, rkeys.stdout, `["a","b"]` + "\n")
	}

	// 2. Nested Arrow record projections (`.arr`, `.s`, `keys`, `length`, plus `-s` whole-array indexing).
	nested_json := `[{"id":0,"s":{"x":10,"y":20},"arr":[1,2,3]},{"id":1,"s":{"x":30,"y":40},"arr":[4,5]}]`
	nenc := invoke({"fmt", "--from", "json", "--to", "arrow"}, transmute([]u8)nested_json)
	defer run_out_destroy(&nenc)
	testing.expectf(t, nenc.code == 0, "encode nested arrow failed: %s", nenc.stderr)
	nraw := transmute([]u8)nenc.stdout

	n1 := invoke({"-c", "-s", "--from", "arrow", ".[1]"}, nraw); defer run_out_destroy(&n1)
	testing.expectf(t, n1.code == 0, "nested arrow -s .[1] failed: %s", n1.stderr)
	testing.expect_value(t, n1.stdout, `{"id":1,"s":{"x":30,"y":40},"arr":[4,5]}` + "\n")

	narrs := invoke({"-c", "--from", "arrow", ".arr"}, nraw); defer run_out_destroy(&narrs)
	testing.expectf(t, narrs.code == 0, "nested arrow .arr failed: %s", narrs.stderr)
	testing.expect_value(t, narrs.stdout, "[1,2,3]\n[4,5]\n")

	n1s := invoke({"-c", "-s", "--from", "arrow", ".[1].s"}, nraw); defer run_out_destroy(&n1s)
	testing.expectf(t, n1s.code == 0, "nested arrow -s .[1].s failed: %s", n1s.stderr)
	testing.expect_value(t, n1s.stdout, `{"x":30,"y":40}` + "\n")

	n1a := invoke({"-c", "-s", "--from", "arrow", ".[1].arr"}, nraw); defer run_out_destroy(&n1a)
	testing.expectf(t, n1a.code == 0, "nested arrow -s .[1].arr failed: %s", n1a.stderr)
	testing.expect_value(t, n1a.stdout, "[4,5]\n")

	nkeys := invoke({"-c", "-s", "--from", "arrow", "keys"}, nraw); defer run_out_destroy(&nkeys)
	testing.expectf(t, nkeys.code == 0, "nested arrow -s keys failed: %s", nkeys.stderr)
	testing.expect_value(t, nkeys.stdout, "[0,1]\n")

	nlen := invoke({"-c", "-s", "--from", "arrow", "length"}, nraw); defer run_out_destroy(&nlen)
	testing.expectf(t, nlen.code == 0, "nested arrow -s length failed: %s", nlen.stderr)
	testing.expect_value(t, nlen.stdout, "2\n")

	n1k := invoke({"-c", "--from", "arrow", "keys"}, nraw); defer run_out_destroy(&n1k)
	testing.expectf(t, n1k.code == 0, "nested arrow keys failed: %s", n1k.stderr)
	testing.expect_value(t, n1k.stdout, "[\"arr\",\"id\",\"s\"]\n[\"arr\",\"id\",\"s\"]\n")
}

@(test)
cli_parquet_arrow_streaming_write_and_record_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	csv_f := write_tmp_file(t, dir, "cities.csv", transmute([]u8)string(
		"city,pop,temp\nPrague,1300,18.5\nOslo,700,7.0\nRome,2800,24.25\n",
	)); defer delete(csv_f)

	nd_f := write_tmp_file(t, dir, "cities.ndjson", transmute([]u8)string(
		"{\"city\":\"Prague\",\"pop\":1300}\n{\"city\":\"Oslo\",\"pop\":700}\n",
	)); defer delete(nd_f)

	// 1. `stury --to parquet . cities.csv` buffers streamed CSV rows into one valid Parquet file,
	//    and reading it back yields records (`.city`) while `-s '.'` yields the whole array!
	{
		rpq := invoke({"--infer", "--to", "parquet", ".", csv_f}); defer run_out_destroy(&rpq)
		testing.expectf(t, rpq.code == 0, "query --to parquet csv failed: %s", rpq.stderr)
		testing.expect(t, len(rpq.stdout) >= 12 && rpq.stdout[:4] == "PAR1" && rpq.stdout[len(rpq.stdout) - 4:] == "PAR1")
		pq_f := write_tmp_file(t, dir, "from_csv.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

		r_rec := invoke({"-c", ".city", pq_f}); defer run_out_destroy(&r_rec)
		testing.expect_value(t, r_rec.code, 0)
		testing.expect_value(t, r_rec.stdout, "\"Prague\"\n\"Oslo\"\n\"Rome\"\n")

		r_slurp := invoke({"-c", "-s", ".", pq_f}); defer run_out_destroy(&r_slurp)
		testing.expect_value(t, r_slurp.code, 0)
		testing.expect_value(t, r_slurp.stdout, `[{"city":"Prague","pop":1300,"temp":18.5},{"city":"Oslo","pop":700,"temp":7},{"city":"Rome","pop":2800,"temp":24.25}]` + "\n")

		// SQL queries directly over record-framed Parquet AND with `-s` slurp.
		r_sql := invoke({"-c", "--sql", "SELECT city, pop FROM _ WHERE pop > 1000 ORDER BY pop", pq_f}); defer run_out_destroy(&r_sql)
		testing.expect_value(t, r_sql.code, 0)
		testing.expect_value(t, r_sql.stdout, "{\"city\":\"Prague\",\"pop\":1300}\n{\"city\":\"Rome\",\"pop\":2800}\n")

		r_sqls := invoke({"-c", "-s", "--sql", "SELECT city FROM ~jq('.[] | select(.pop < 1000)')", pq_f}); defer run_out_destroy(&r_sqls)
		testing.expect_value(t, r_sqls.code, 0)
		testing.expect_value(t, r_sqls.stdout, "{\"city\":\"Oslo\"}\n")

		// Absent columns on column-pruned Parquet rows evaluate to `null` (never `.Tainted`).
		r_miss := invoke({"-c", ".missing", pq_f}); defer run_out_destroy(&r_miss)
		testing.expectf(t, r_miss.code == 0, "parquet .missing failed: %s", r_miss.stderr)
		testing.expect_value(t, r_miss.stdout, "null\nnull\nnull\n")

		r_mix := invoke({"-c", "{a: .city, b: .missing}", pq_f}); defer run_out_destroy(&r_mix)
		testing.expectf(t, r_mix.code == 0, "parquet {a: .city, b: .missing} failed: %s", r_mix.stderr)
		testing.expect_value(t, r_mix.stdout, "{\"a\":\"Prague\",\"b\":null}\n{\"a\":\"Oslo\",\"b\":null}\n{\"a\":\"Rome\",\"b\":null}\n")

		r_alt := invoke({"-c", ".missing // .city", pq_f}); defer run_out_destroy(&r_alt)
		testing.expectf(t, r_alt.code == 0, "parquet .missing // .city failed: %s", r_alt.stderr)
		testing.expect_value(t, r_alt.stdout, "\"Prague\"\n\"Oslo\"\n\"Rome\"\n")

		r_sqlm_strict := invoke({"-c", "--sql", "SELECT city, missing FROM _", pq_f}); defer run_out_destroy(&r_sqlm_strict)
		testing.expect_value(t, r_sqlm_strict.code, 5)
		testing.expect(t, strings.contains(r_sqlm_strict.stderr, "unknown column: missing"), r_sqlm_strict.stderr)

		r_sqlm := invoke({"-c", "--sql", "--null-missing-columns", "SELECT city, missing FROM _", pq_f}); defer run_out_destroy(&r_sqlm)
		testing.expectf(t, r_sqlm.code == 0, "parquet sql absent col failed: %s", r_sqlm.stderr)
		testing.expect_value(t, r_sqlm.stdout, "{\"city\":\"Prague\",\"missing\":null}\n{\"city\":\"Oslo\",\"missing\":null}\n{\"city\":\"Rome\",\"missing\":null}\n")
	}

	// 2. `stury --to arrow . cities.csv` and `stury --to arrow:stream . cities.csv` roundtrip cleanly,
	//    including `-s`, `--stream`, `-n '[inputs]'` (zero-copy buffer ownership), and absent columns!
	for target in ([2]struct{fmt_name, ext: string}{{"arrow", "from_csv.arrow"}, {"arrow:stream", "from_csv.arrows"}}) {
		ra := invoke({"--infer", "--to", target.fmt_name, ".", csv_f}); defer run_out_destroy(&ra)
		testing.expectf(t, ra.code == 0, "query --to %s csv failed: %s", target.fmt_name, ra.stderr)
		af := write_tmp_file(t, dir, target.ext, transmute([]u8)ra.stdout); defer delete(af)

		r_rec := invoke({"-c", ".city", af}); defer run_out_destroy(&r_rec)
		testing.expect_value(t, r_rec.code, 0)
		testing.expect_value(t, r_rec.stdout, "\"Prague\"\n\"Oslo\"\n\"Rome\"\n")

		r_sel := invoke({"-c", "select(.pop > 1000)", af}); defer run_out_destroy(&r_sel)
		testing.expect_value(t, r_sel.code, 0)
		testing.expect_value(t, r_sel.stdout, "{\"city\":\"Prague\",\"pop\":1300,\"temp\":18.5}\n{\"city\":\"Rome\",\"pop\":2800,\"temp\":24.25}\n")

		r_slurp := invoke({"-c", "-s", ".", af}); defer run_out_destroy(&r_slurp)
		testing.expectf(t, r_slurp.code == 0, "%s -s . failed: %s", target.fmt_name, r_slurp.stderr)
		testing.expect_value(t, r_slurp.stdout, `[{"city":"Prague","pop":1300,"temp":18.5},{"city":"Oslo","pop":700,"temp":7},{"city":"Rome","pop":2800,"temp":24.25}]` + "\n")

		r_inputs := invoke({"-c", "-n", "[inputs | .city]", af}); defer run_out_destroy(&r_inputs)
		testing.expectf(t, r_inputs.code == 0, "%s -n [inputs] failed: %s", target.fmt_name, r_inputs.stderr)
		testing.expect_value(t, r_inputs.stdout, "[\"Prague\",\"Oslo\",\"Rome\"]\n")

		r_stream := invoke({"-c", "--stream", "select(length == 2 and .[0][-1] == \"city\") | .[1]", af}); defer run_out_destroy(&r_stream)
		testing.expectf(t, r_stream.code == 0, "%s --stream failed: %s", target.fmt_name, r_stream.stderr)
		testing.expect_value(t, r_stream.stdout, "\"Prague\"\n\"Oslo\"\n\"Rome\"\n")

		r_miss := invoke({"-c", ".missing", af}); defer run_out_destroy(&r_miss)
		testing.expectf(t, r_miss.code == 0, "%s .missing failed: %s", target.fmt_name, r_miss.stderr)
		testing.expect_value(t, r_miss.stdout, "null\nnull\nnull\n")

		r_mix := invoke({"-c", "{a: .city, b: .missing}", af}); defer run_out_destroy(&r_mix)
		testing.expectf(t, r_mix.code == 0, "%s {a: .city, b: .missing} failed: %s", target.fmt_name, r_mix.stderr)
		testing.expect_value(t, r_mix.stdout, "{\"a\":\"Prague\",\"b\":null}\n{\"a\":\"Oslo\",\"b\":null}\n{\"a\":\"Rome\",\"b\":null}\n")

		r_sqlm_strict := invoke({"-c", "--sql", "SELECT city, missing FROM _", af}); defer run_out_destroy(&r_sqlm_strict)
		testing.expect_value(t, r_sqlm_strict.code, 5)
		testing.expect(t, strings.contains(r_sqlm_strict.stderr, "unknown column: missing"), r_sqlm_strict.stderr)

		r_sqlm := invoke({"-c", "--sql", "--null-missing-columns", "SELECT city, missing FROM _", af}); defer run_out_destroy(&r_sqlm)
		testing.expectf(t, r_sqlm.code == 0, "%s sql absent col failed: %s", target.fmt_name, r_sqlm.stderr)
		testing.expect_value(t, r_sqlm.stdout, "{\"city\":\"Prague\",\"missing\":null}\n{\"city\":\"Oslo\",\"missing\":null}\n{\"city\":\"Rome\",\"missing\":null}\n")
	}

	// 2b. `--follow` rejects whole-dataset columnar outputs (`--to parquet|arrow|arrow:stream`).
	for fmt_name in ([3]string{"parquet", "arrow", "arrow:stream"}) {
		rfol := invoke({"--follow", "--to", fmt_name, ".", nd_f}); defer run_out_destroy(&rfol)
		testing.expectf(t, rfol.code == 2, "--follow --to %s: code=%d stderr=%s", fmt_name, rfol.code, rfol.stderr)
		testing.expect(t, strings.contains(rfol.stderr, "--follow"), rfol.stderr)
	}

	// 3. `fmt --to parquet cities.csv`, `fmt --to parquet cities.ndjson`,
	//    `fmt --to json cities.parquet`, and `fmt --to ndjson cities.parquet`.
	{
		rc1 := invoke({"fmt", "--infer", "--to", "parquet", csv_f}); defer run_out_destroy(&rc1)
		testing.expectf(t, rc1.code == 0, "fmt csv->parquet failed: %s", rc1.stderr)
		pq1 := write_tmp_file(t, dir, "conv1.parquet", transmute([]u8)rc1.stdout); defer delete(pq1)

		rcj := invoke({"fmt", "--to", "json", "-c", pq1}); defer run_out_destroy(&rcj)
		testing.expect_value(t, rcj.code, 0)
		testing.expect_value(t, rcj.stdout, `[{"city":"Prague","pop":1300,"temp":18.5},{"city":"Oslo","pop":700,"temp":7.0},{"city":"Rome","pop":2800,"temp":24.25}]` + "\n")

		rcnd := invoke({"fmt", "--to", "ndjson", pq1}); defer run_out_destroy(&rcnd)
		testing.expect_value(t, rcnd.code, 0)
		testing.expect_value(t, rcnd.stdout, "{\"city\":\"Prague\",\"pop\":1300,\"temp\":18.5}\n{\"city\":\"Oslo\",\"pop\":700,\"temp\":7.0}\n{\"city\":\"Rome\",\"pop\":2800,\"temp\":24.25}\n")

		rc2 := invoke({"fmt", "--to", "parquet", nd_f}); defer run_out_destroy(&rc2)
		testing.expectf(t, rc2.code == 0, "fmt ndjson->parquet failed: %s", rc2.stderr)
		pq2 := write_tmp_file(t, dir, "conv2.parquet", transmute([]u8)rc2.stdout); defer delete(pq2)
		r2 := invoke({"-c", ".city", pq2}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		testing.expect_value(t, r2.stdout, "\"Prague\"\n\"Oslo\"\n")
	}

	// 4. Empty stream (`select(false)`) refuses cleanly for both Parquet and Arrow (0 columns cannot infer schema),
	//    and a runtime error emits ZERO bytes to stdout.
	{
		rempty := invoke({"--to", "parquet", "select(false)", csv_f}); defer run_out_destroy(&rempty)
		testing.expect_value(t, rempty.code, 5)
		testing.expect_value(t, len(rempty.stdout), 0)
		testing.expectf(t, strings.contains(rempty.stderr, "Parquet requires at least one column"), "expected clear empty parquet refusal, got: %s", rempty.stderr)

		rarrow := invoke({"--to", "arrow", "select(false)", csv_f}); defer run_out_destroy(&rarrow)
		testing.expect_value(t, rarrow.code, 5)
		testing.expect_value(t, len(rarrow.stdout), 0)
		testing.expectf(t, strings.contains(rarrow.stderr, "Arrow requires at least one column"), "expected clear empty arrow refusal, got: %s", rarrow.stderr)

		rerr := invoke({"--to", "parquet", `if .city == "Rome" then error("boom") else . end`, csv_f}); defer run_out_destroy(&rerr)
		testing.expect(t, rerr.code != 0)
		testing.expect_value(t, len(rerr.stdout), 0)
	}

	// 5. Single top-level JSON array (`stury --to parquet . array.json`) writes without double-wrapping.
	{
		arr_f := write_tmp_file(t, dir, "arr.json", transmute([]u8)string(`[{"k":"a","n":1},{"k":"b","n":2}]`)); defer delete(arr_f)
		rarr := invoke({"--to", "parquet", ".", arr_f}); defer run_out_destroy(&rarr)
		testing.expectf(t, rarr.code == 0, "single array --to parquet failed: %s", rarr.stderr)
		apq := write_tmp_file(t, dir, "arr.parquet", transmute([]u8)rarr.stdout); defer delete(apq)
		rback := invoke({"-c", ".k", apq}); defer run_out_destroy(&rback)
		testing.expect_value(t, rback.code, 0)
		testing.expect_value(t, rback.stdout, "\"a\"\n\"b\"\n")
	}
}

@(test)
cli_nested_parquet_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	nested := `[{"id":1,"user":{"name":"ada","scores":[10,20]},"tags":["a","b"]},{"id":2,"user":{"name":"grace","scores":[30]},"tags":[]}]`
	rpq := invoke_str({"--to", "parquet", "."}, nested); defer run_out_destroy(&rpq)
	testing.expectf(t, rpq.code == 0, "nested --to parquet failed: %s", rpq.stderr)
	testing.expect(t, len(rpq.stdout) >= 12 && rpq.stdout[:4] == "PAR1")

	pq_f := write_tmp_file(t, dir, "nested.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	// Round-trip query back to JSON
	rback := invoke({"-c", "-s", ".", pq_f}); defer run_out_destroy(&rback)
	testing.expectf(t, rback.code == 0, "nested parquet read failed: %s", rback.stderr)
	testing.expect(t, strings.contains(rback.stdout, `"name":"ada"`), rback.stdout)
	testing.expect(t, strings.contains(rback.stdout, `[10,20]`), rback.stdout)
	testing.expect(t, strings.contains(rback.stdout, `"tags":["a","b"]`), rback.stdout)

	// Inspect shows nested leaf paths
	rinsp := invoke({"inspect", "-c", pq_f}); defer run_out_destroy(&rinsp)
	testing.expect_value(t, rinsp.code, 0)
	testing.expect(t, strings.contains(rinsp.stdout, `"user.name"`), rinsp.stdout)
}

@(test)
cli_parquet_arrow_nonfinite_and_binary_bytes_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. S1-08: NaN, +Infinity, -Infinity survive `stury --non-finite --to parquet .` and `--to arrow .`.
	nf_json := `[{"x":NaN},{"x":Infinity},{"x":-Infinity},{"x":1.5}]`
	for target in ([2]string{"parquet", "arrow"}) {
		rw := invoke_str({"--non-finite", "--to", target, "."}, nf_json); defer run_out_destroy(&rw)
		testing.expectf(t, rw.code == 0, "--non-finite --to %s failed: %s", target, rw.stderr)
		testing.expect(t, len(rw.stdout) > 0, "expected non-empty columnar bytes")

		rr := invoke({"--from", target, "-c", "[(.x | isnan), (.x | isinfinite), (.x > 0), (.x < 0)]"}, transmute([]u8)rw.stdout); defer run_out_destroy(&rr)
		testing.expectf(t, rr.code == 0, "read back %s non-finite failed: %s", target, rr.stderr)
		// In jq's total ordering, NaN sorts before all numbers (`NaN < 0` is true).
		testing.expect_value(t, rr.stdout,
			"[true,false,false,true]\n" +
			"[false,true,true,false]\n" +
			"[false,true,false,true]\n" +
			"[false,false,true,false]\n",
		)
	}

	// 2. S1-06: Raw binary `.Bytes` survive `stury --from cbor --to parquet .` and `--to arrow .` without base64-encoding into string.
	// CBOR: [{"id": 1, "bin": h'deadbeef00ff'}]
	cbor_bytes := []u8{
		0x81,                         // array(1)
		0xa2,                         // map(2)
		0x62, 'i', 'd', 0x01,         // "id": 1
		0x63, 'b', 'i', 'n',          // "bin":
		0x46, 0xde, 0xad, 0xbe, 0xef, 0x00, 0xff, // bytes(6)
	}
	cbor_f := write_tmp_file(t, dir, "bin.cbor", cbor_bytes); defer delete(cbor_f)
	raw_payload_bytes := [7]u8{0x46, 0xde, 0xad, 0xbe, 0xef, 0x00, 0xff}
	raw_payload := string(raw_payload_bytes[:])

	for target in ([2]string{"parquet", "arrow"}) {
		rw := invoke({"--to", target, ".", cbor_f}); defer run_out_destroy(&rw)
		testing.expectf(t, rw.code == 0, "cbor --to %s failed: %s", target, rw.stderr)

		// Round-trip back to CBOR: native `.Bytes` encodes as CBOR major type 2 (`0x46 de ad be ef 00 ff`),
		// whereas base64-encoded strings would NOT carry the raw byte string header + bytes.
		rcb := invoke({"--from", target, "--to", "cbor", "."}, transmute([]u8)rw.stdout); defer run_out_destroy(&rcb)
		testing.expectf(t, rcb.code == 0, "%s --to cbor failed: %s", target, rcb.stderr)
		testing.expectf(t, strings.contains(rcb.stdout, raw_payload), "%s lost native binary .Bytes on round-trip", target)

		// JSON rendering base64-encodes the 6 raw bytes once (`"3q2+7wD/"`), not double-base64.
		rjs := invoke({"--from", target, "-c", ".bin"}, transmute([]u8)rw.stdout); defer run_out_destroy(&rjs)
		testing.expect_value(t, rjs.code, 0)
		testing.expect_value(t, rjs.stdout, "\"3q2+7wD/\"\n")
	}
}

@(test)
cli_sql_parquet_fused_agg :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src := `[
		{"service":"api","status":200,"latency_ms":10,"code":"aa"},
		{"service":"web","status":500,"latency_ms":20,"code":"bb"},
		{"service":"api","status":503,"latency_ms":30,"code":"aa"},
		{"service":"web","status":404,"latency_ms":40,"code":"cc"},
		{"service":"api","status":500,"latency_ms":50,"code":"bb"}
	]`
	json_f := write_tmp_file(t, dir, "agg.json", transmute([]u8)src); defer delete(json_f)
	rpq := invoke({"fmt", "--from", "json", "--to", "parquet", json_f}); defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	pq_f := write_tmp_file(t, dir, "agg.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	run_q :: proc(t: ^testing.T, pq_f: string, threads: bool, q: string, want: string) {
		args := make([dynamic]string, 0, 9)
		defer delete(args)
		if threads {
			append(&args, "--threads", "1")
		}
		append(&args, "--from", "parquet", "--sql", "-c", q, pq_f)
		r := invoke(args[:]); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, want)
	}

	for threads in ([2]bool{false, true}) {
		run_q(t, pq_f, threads, "SELECT service, COUNT(*) AS n, SUM(latency_ms) AS t FROM _ GROUP BY service ORDER BY service",
			"{\"service\":\"api\",\"n\":3,\"t\":90}\n{\"service\":\"web\",\"n\":2,\"t\":60}\n")
		run_q(t, pq_f, threads, "SELECT service, COUNT(*) AS n FROM _ WHERE status >= 500 GROUP BY service ORDER BY service",
			"{\"service\":\"api\",\"n\":2}\n{\"service\":\"web\",\"n\":1}\n")
		run_q(t, pq_f, threads, "SELECT service, MIN(code) AS lo, MAX(code) AS hi FROM _ GROUP BY service ORDER BY service",
			"{\"service\":\"api\",\"lo\":\"aa\",\"hi\":\"bb\"}\n{\"service\":\"web\",\"lo\":\"bb\",\"hi\":\"cc\"}\n")
	}

	// Strict missing-column WHERE must still error (fused path falls back).
	r4 := invoke({"--from", "parquet", "--sql", "-c", "SELECT service, COUNT(*) AS n FROM _ WHERE nosuchcol >= 500 GROUP BY service", pq_f}); defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 5)
	testing.expect(t, strings.contains(r4.stderr, "unknown column: nosuchcol"), r4.stderr)
}

// Fused-vs-generic parity: the same SQL over the JSON source (generic
// per-row path) and over the Parquet conversion (fused column-batch path,
// serial and parallel) must produce byte-identical output. Covers grouped
// COUNT/SUM/AVG/MIN/MAX, COUNT(*) with WHERE only, NULL/absent group keys
// and values, duplicate keys, wide u64 aggregates, and --threads 1/4.
@(test)
cli_sql_parquet_fused_agg_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 8 rows: duplicate "a"/"b" keys, a null cat, an absent cat, a null v,
	// an absent v, and wide u64 values (> i64 max) in `big`.
	src := `[
		{"cat":"a","v":10,"big":9223372036854775808,"code":"m"},
		{"cat":"b","v":20,"big":18446744073709551615,"code":"a"},
		{"cat":"a","v":30,"big":5,"code":"z"},
		{"cat":null,"v":40,"big":7,"code":"q"},
		{"v":50,"big":9,"code":"p"},
		{"cat":"b","v":null,"big":11,"code":"b"},
		{"cat":"a","big":13,"code":"c"},
		{"cat":"b","v":60.5,"big":15,"code":"d"}
	]`
	json_f := write_tmp_file(t, dir, "parity.json", transmute([]u8)src); defer delete(json_f)
	rpq := invoke({"fmt", "--from", "json", "--to", "parquet", json_f}); defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	pq_f := write_tmp_file(t, dir, "parity.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	run_sql :: proc(t: ^testing.T, from: string, path: string, threads: string, q: string) -> string {
		args := make([dynamic]string, 0, 10)
		defer delete(args)
		// Absent JSON fields are strict errors by default; parquet columns
		// materialize them as NULL, so opt the generic lane into the same
		// missing-as-NULL semantics for a like-for-like comparison.
		append(&args, "--threads", threads, "--null-missing-columns", "--from", from, "--sql", "-c", q, path)
		r := invoke(args[:]); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "from=%s threads=%s q=%s stderr=%s", from, threads, q, r.stderr)
		out := make([]u8, len(r.stdout))
		copy(out, transmute([]u8)r.stdout)
		return string(out)
	}

	queries := [?]string{
		"SELECT cat, COUNT(*) AS n, COUNT(v) AS nv, SUM(v) AS s, AVG(v) AS a, MIN(v) AS lo, MAX(v) AS hi FROM _ GROUP BY cat ORDER BY cat",
		"SELECT cat, COUNT(big) AS n, MIN(big) AS lo, MAX(big) AS hi, SUM(big) AS s FROM _ GROUP BY cat ORDER BY cat",
		"SELECT cat, MIN(code) AS lo, MAX(code) AS hi FROM _ GROUP BY cat ORDER BY cat",
		"SELECT COUNT(*) AS n FROM _ WHERE v > 15",
		"SELECT cat, COUNT(*) AS n FROM _ WHERE v >= 20 GROUP BY cat ORDER BY cat",
		"SELECT COUNT(*) AS n, SUM(v) AS s FROM _",
	}
	for q in queries {
		want := run_sql(t, "json", json_f, "1", q); defer delete(transmute([]u8)want)
		for th in ([?]string{"1", "4"}) {
			got := run_sql(t, "parquet", pq_f, th, q); defer delete(transmute([]u8)got)
			testing.expectf(t, got == want, "fused parity threads=%s q=%s\n got=%s\nwant=%s", th, q, got, want)
		}
	}

	// --explain-analyze on the fused lane reports scan accounting
	// (records_scanned covers all 8 source rows even though no per-row
	// documents were built).
	ra := invoke({"--threads", "1", "--explain-analyze", "--null-missing-columns", "--from", "parquet", "--sql", "-c", queries[0], pq_f}); defer run_out_destroy(&ra)
	testing.expect_value(t, ra.code, 0)
	testing.expectf(t, strings.contains(ra.stderr, "records_scanned=8"), "explain-analyze stderr=%s", ra.stderr)
}

// fmt columnar shapes beyond plain NDJSON: tabular CSV with --infer,
// RFC 7464 Seq framing, --range refusal parity, and empty-input errors.
// (The streamed-to-file lane shares the prescan writers covered by the
// parquet/arrow unit parity tests; these pin the CLI shapes and errors.)
@(test)
cli_fmt_columnar_csv_seq_range_empty :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	readback :: proc(t: ^testing.T, dir: string, to: string, blob: []u8) -> string {
		name := "shape.parquet" if to == "parquet" else "shape.arrow"
		f := write_tmp_file(t, dir, name, blob); defer delete(f)
		r := invoke({"--from", to, "-c", ".", f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		out := make([]u8, len(r.stdout))
		copy(out, transmute([]u8)r.stdout)
		return string(out)
	}

	csv_src := "a,b\n1,x\n2,y\n"
	csv_f := write_tmp_file(t, dir, "t.csv", transmute([]u8)csv_src); defer delete(csv_f)
	for to in ([?]string{"parquet", "arrow"}) {
		r := invoke({"fmt", "--from", "csv", "--infer", "--to", to, csv_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got := readback(t, dir, to, transmute([]u8)r.stdout); defer delete(transmute([]u8)got)
		testing.expectf(t, got == "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n", "%s csv readback=%s", to, got)
	}

	seq_src := "\x1e{\"a\":1}\n\x1e{\"a\":2}\n"
	seq_f := write_tmp_file(t, dir, "t.seq", transmute([]u8)seq_src); defer delete(seq_f)
	for to in ([?]string{"parquet", "arrow"}) {
		r := invoke({"fmt", "--from", "json-seq", "--to", to, seq_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got := readback(t, dir, to, transmute([]u8)r.stdout); defer delete(transmute([]u8)got)
		testing.expectf(t, got == "{\"a\":1}\n{\"a\":2}\n", "%s seq readback=%s", to, got)
	}

	nd_src := "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n"
	nd_f := write_tmp_file(t, dir, "r.ndjson", transmute([]u8)nd_src); defer delete(nd_f)
	for to in ([?]string{"parquet", "arrow"}) {
		r := invoke({"fmt", "--from", "ndjson", "--to", to, "--range", "1:1-2:8", nd_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--range cannot be combined"), r.stderr)
	}

	empty_src := ""
	empty_arr := "[]"
	header_src := "a,b\n"
	empty_nd := write_tmp_file(t, dir, "empty.ndjson", transmute([]u8)empty_src); defer delete(empty_nd)
	empty_json := write_tmp_file(t, dir, "empty.json", transmute([]u8)empty_arr); defer delete(empty_json)
	header_csv := write_tmp_file(t, dir, "header.csv", transmute([]u8)header_src); defer delete(header_csv)
	for path in ([?]string{empty_nd, empty_json, header_csv}) {
		for to in ([?]string{"parquet", "arrow"}) {
			r := invoke({"fmt", "--to", to, path}); defer run_out_destroy(&r)
			testing.expect_value(t, r.code, 5)
			testing.expectf(t, strings.contains(r.stderr, "requires at least one column"), "%s to %s stderr=%s", path, to, r.stderr)
		}
	}
}
