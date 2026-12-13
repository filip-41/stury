package stury_tests

import "base:intrinsics"
import "core:bytes"
import "core:encoding/endian"
import "core:hash"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:engine"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:formats/sheet"
import "stury:lib/ops/edit"
import "stury:stury"
import "stury:testkit"
import "stury:formats/yaml"

@(private = "file")
make_gzip :: proc(raw: []u8, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(raw) + 32, alloc)
	append(&out, 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff)
	pos := 0
	for {
		rem := len(raw) - pos
		chunk := min(rem, 65535)
		is_last := pos + chunk == len(raw)
		append(&out, u8(1 if is_last else 0))
		len16 := u16(chunk)
		hdr: [4]u8
		endian.unchecked_put_u16le(hdr[0:2], len16)
		endian.unchecked_put_u16le(hdr[2:4], ~len16)
		append(&out, ..hdr[:])
		if chunk > 0 {
			append(&out, ..raw[pos:pos + chunk])
		}
		pos += chunk
		if is_last { break }
	}
	trl: [8]u8
	endian.unchecked_put_u32le(trl[0:4], hash.crc32(raw))
	endian.unchecked_put_u32le(trl[4:8], u32(len(raw)))
	append(&out, ..trl[:])
	return out[:]
}

@(private = "file")
make_zstd :: proc(raw: []u8, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	append(&out, 0x28, 0xB5, 0x2F, 0xFD, 0xA0)
	fcs: [4]u8
	intrinsics.unaligned_store((^u32le)(&fcs[0]), u32le(u32(len(raw))))
	append(&out, ..fcs[:])
	if len(raw) == 0 {
		append(&out, 0x01, 0x00, 0x00)
		return out[:]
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
stury_transparent_gzip_and_zstd_decompression :: proc(t: ^testing.T) {
	testkit.deadline(t)

	plain := `{"name":"alice","score":42}`
	plain_b := `{"name":"alice","score":99}`
	gz := make_gzip(transmute([]u8)plain)
	defer delete(gz)
	gz_b := make_gzip(transmute([]u8)plain_b)
	defer delete(gz_b)
	zs := make_zstd(transmute([]u8)plain)
	defer delete(zs)
	zs_b := make_zstd(transmute([]u8)plain_b)
	defer delete(zs_b)

	sc, serr := stury.schema_compile(transmute([]u8)string(`{"type":"object","required":["name","score"],"properties":{"name":{"type":"string"},"score":{"type":"integer"}}}`))
	testing.expect(t, serr.kind == .None)
	defer stury.destroy(sc)

	jqp, jqerrs := stury.jq_compile(`.name`)
	testing.expect(t, jqp != nil && len(jqerrs) == 0)
	defer stury.destroy(jqp)

	jpp, jperr := stury.jsonpath_compile(`$.score`)
	testing.expect(t, jpp != nil && jperr.kind == .None)
	defer stury.destroy(jpp)

	sqlp, sqlerr := stury.sql_compile(`SELECT name, score FROM _`)
	testing.expect(t, sqlp != nil && sqlerr.kind == .None)
	defer stury.sql_destroy(sqlp)

	Row :: struct {
		name:  string,
		score: int,
	}

	payloads := [2]struct {
		label:  string,
		data:   []u8,
		data_b: []u8,
	}{
		{"gzip", gz, gz_b},
		{"zstd", zs, zs_b},
	}

	for p in payloads {
		// 1. validate
		verr := stury.validate(p.data, json.Spec.Json)
		testing.expectf(t, verr == nil, "%s validate: %v", p.label, verr)

		// 2. build (must own decompressed src cleanly with zero leaks)
		doc, berr := stury.build(p.data, json.Spec.Json)
		testing.expectf(t, berr == nil, "%s build: %v", p.label, berr)
		testing.expect(t, .Owns_Src in doc.flags)
		stury.destroy(&doc)

		// 3. scan
		path := [1]tape.Step{tape.Name("name")}
		paths := [1][]tape.Step{path[:]}
		dem, derr := tape.demand_of(paths[:], {.Whole})
		testing.expect(t, derr == nil)
		defer stury.destroy(&dem)
		sdoc, ser := stury.scan(p.data, &dem, json.Spec.Json)
		testing.expectf(t, ser == nil, "%s scan: %v", p.label, ser)
		stury.destroy(&sdoc)

		// 4. unmarshal
		row: Row
		uerr := stury.unmarshal(p.data, &row, json.Spec.Json)
		testing.expectf(t, uerr == nil && row.name == "alice" && row.score == 42, "%s unmarshal: %v %v", p.label, uerr, row)
		delete(row.name)

		// 5. format (buffer + io.Writer) and diff
		yml, _, ferr := stury.format(p.data, json.Spec.Json, yaml.Spec.Yaml_1_2)
		testing.expectf(t, ferr == nil && strings.contains(string(yml), "alice"), "%s format: %v %q", p.label, ferr, string(yml))
		defer delete(yml)

		wb: bytes.Buffer
		bytes.buffer_init_allocator(&wb, 0, 64)
		defer bytes.buffer_destroy(&wb)
		_, fwerr := stury.format(bytes.buffer_to_stream(&wb), p.data, json.Spec.Json, yaml.Spec.Yaml_1_2)
		testing.expectf(t, fwerr == nil && bytes.buffer_to_string(&wb) == string(yml), "%s format writer: %v", p.label, fwerr)

		dres, differr := stury.diff(p.data, json.Spec.Json, p.data_b, json.Spec.Json)
		testing.expectf(t, differr == nil && len(dres.changes) == 1, "%s diff: %v len=%d", p.label, differr, len(dres.changes))
		stury.destroy(&dres)

		// 6. check_schema
		cres := stury.check_schema(p.data, json.Spec.Json, sc)
		testing.expectf(t, cres.valid, "%s check_schema: %v", p.label, cres.err)
		stury.destroy(&cres)

		// 7. jq_run
		Out :: struct {
			sb: strings.Builder,
		}
		o1 := Out{sb = strings.builder_make()}
		defer strings.builder_destroy(&o1.sb)
		jqres := stury.jq_run(jqp, p.data, json.Spec.Json, proc(ctx: rawptr, b: []u8) -> bool {
			strings.write_bytes(&(^Out)(ctx).sb, b)
			return true
		}, &o1)
		testing.expectf(t, jqres.err == .None && strings.to_string(o1.sb) == `"alice"`, "%s jq_run: %v %q", p.label, jqres.err, strings.to_string(o1.sb))
		stury.destroy(&jqres)

		// 8. jsonpath_eval
		o2 := Out{sb = strings.builder_make()}
		defer strings.builder_destroy(&o2.sb)
		jpres := stury.jsonpath_eval(jpp, p.data, json.Spec.Json, proc(ctx: rawptr, b: []u8, _: string) -> bool {
			strings.write_bytes(&(^Out)(ctx).sb, b)
			return true
		}, &o2)
		testing.expectf(t, jpres.err == .None && strings.to_string(o2.sb) == "42", "%s jsonpath_eval: %v %q", p.label, jpres.err, strings.to_string(o2.sb))

		// 9. sql_eval
		o3 := Out{sb = strings.builder_make()}
		defer strings.builder_destroy(&o3.sb)
		sqlres := stury.sql_eval(sqlp, p.data, json.Spec.Json, proc(ctx: rawptr, b: []u8) -> bool {
			strings.write_bytes(&(^Out)(ctx).sb, b)
			return true
		}, &o3)
		testing.expectf(t, sqlres.err == .None && strings.contains(strings.to_string(o3.sb), `"alice"`), "%s sql_eval: %v %q", p.label, sqlres.err, strings.to_string(o3.sb))
		stury.sql_eval_result_destroy(&sqlres)

		// 10. budget.memory limits decompression output cleanly
		big_verr := stury.validate(p.data, json.Spec.Json, {budget = {memory = 8}})
		_, is_exc := big_verr.(tape.Exceeded)
		testing.expectf(t, is_exc, "%s budget.memory expected Exceeded, got %v", p.label, big_verr)

		jq_lim := stury.jq_run(jqp, p.data, json.Spec.Json, nil, nil, {budget = {memory = 8}})
		testing.expectf(t, jq_lim.err == .Exceeded, "%s jq_run budget expected Exceeded, got %v", p.label, jq_lim.err)
		stury.destroy(&jq_lim)
	}

	// 11. CBOR and MessagePack (`.Magic_Decomp_Collide`) bypass magic-byte decompression unless `force = true`.
	raw_out, comp, owned, merr := engine.maybe_decompress(gz, cbor.Spec.Cbor)
	testing.expect(t, merr == .None && comp == .None && !owned && raw_data(raw_out) == raw_data(gz))

	raw_mpk, comp_mpk, owned_mpk, merr_mpk := engine.maybe_decompress(zs, msgpack.Spec.Msgpack)
	testing.expect(t, merr_mpk == .None && comp_mpk == .None && !owned_mpk && raw_data(raw_mpk) == raw_data(zs))

	// Explicit `force = true` decompresses even for `.Magic_Decomp_Collide` specs.
	forced_cbor, fcomp1, fown1, ferr1 := engine.maybe_decompress(gz, cbor.Spec.Cbor, {force = true})
	testing.expect(t, ferr1 == .None && fcomp1 == .Gzip && fown1 && string(forced_cbor) == plain)
	if fown1 { delete(forced_cbor) }

	forced_mpk, fcomp2, fown2, ferr2 := engine.maybe_decompress(zs, msgpack.Spec.Msgpack, {force = true})
	testing.expect(t, ferr2 == .None && fcomp2 == .Zstd && fown2 && string(forced_mpk) == plain)
	if fown2 { delete(forced_mpk) }
}

@(test)
stury_decompress_negative_and_unmarshal_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty compressed streams (0-byte payload).
	empty_gz := make_gzip(nil)
	defer delete(empty_gz)
	empty_zs := make_zstd(nil)
	defer delete(empty_zs)

	for item in ([2]struct { data: []u8, want: engine.Compression_Kind }{
		{empty_gz, .Gzip},
		{empty_zs, .Zstd},
	}) {
		out, comp, owned, derr := engine.maybe_decompress(item.data, json.Spec.Json)
		testing.expect(t, derr == .None && comp == item.want && len(out) == 0)
		if owned { delete(out) }
		verr := stury.validate(item.data, json.Spec.Json)
		testing.expect(t, verr != nil)
	}

	// 2. Truncated / corrupt gzip and zstd payloads fail cleanly with `.Invalid` / `tape.Fault`.
	plain := `{"a":1}`
	gz := make_gzip(transmute([]u8)plain)
	defer delete(gz)
	zs := make_zstd(transmute([]u8)plain)
	defer delete(zs)

	bad_cases := [?][]u8{
		gz[:len(gz) - 3],
		zs[:len(zs) - 2],
		{0x1f, 0x8b, 0x08, 0x00, 0xff, 0xff},
		{0x28, 0xb5, 0x2f, 0xfd, 0xff, 0xff, 0xff},
	}
	for bad in bad_cases {
		out, _, owned, derr := engine.maybe_decompress(bad, json.Spec.Json)
		testing.expectf(t, derr == .Invalid && !owned && out == nil, "expected .Invalid, got %v", derr)
		verr := stury.validate(bad, json.Spec.Json)
		_, is_fault := verr.(tape.Fault)
		testing.expectf(t, is_fault, "expected Fault on corrupt stream, got %v", verr)
	}

	// 3. Trailing garbage after valid gzip/zstd fails with `.Invalid`.
	gz_trail := make([]u8, len(gz) + 4)
	defer delete(gz_trail)
	copy(gz_trail, gz)
	copy(gz_trail[len(gz):], []u8{0xde, 0xad, 0xbe, 0xef})
	_, _, owned_gt, derr_gt := engine.maybe_decompress(gz_trail, json.Spec.Json)
	testing.expect(t, derr_gt == .Invalid && !owned_gt)

	zs_trail := make([]u8, len(zs) + 4)
	defer delete(zs_trail)
	copy(zs_trail, zs)
	copy(zs_trail[len(zs):], []u8{0xde, 0xad, 0xbe, 0xef})
	_, _, owned_zt, derr_zt := engine.maybe_decompress(zs_trail, json.Spec.Json)
	testing.expect(t, derr_zt == .Invalid && !owned_zt)

	// 4. Truncated bzip2/xz streams fail as `.Invalid` / `tape.Fault`, while unsupported compression magic (lzip)
	// returns `.Unsupported` / `tape.Bad_Option`.
	bz2 := [?]u8{'B', 'Z', 'h', '9', 0x31, 0x41, 0x59, 0x26, 0x53, 0x59}
	xz := [?]u8{0xfd, '7', 'z', 'X', 'Z', 0x00, 0x00, 0x01}
	for trunc in ([2][]u8{bz2[:], xz[:]}) {
		_, _, owned_tr, derr_tr := engine.maybe_decompress(trunc, json.Spec.Json)
		testing.expect(t, derr_tr == .Invalid && !owned_tr)
		verr := stury.validate(trunc, json.Spec.Json)
		_, is_fault := verr.(tape.Fault)
		testing.expectf(t, is_fault, "expected Fault on truncated bzip2/xz, got %v", verr)
	}
	lzip := [?]u8{'L', 'Z', 'I', 'P', 0x01, 0x0c}
	_, _, owned_u, derr_u := engine.maybe_decompress(lzip[:], json.Spec.Json)
	testing.expect(t, derr_u == .Unsupported && !owned_u)
	verr_u := stury.validate(lzip[:], json.Spec.Json)
	bo_u, is_bo_u := verr_u.(tape.Bad_Option)
	testing.expectf(t, is_bo_u && bo_u.option == "compression", "expected Bad_Option{compression}, got %v", verr_u)

	// 5. `stury.unmarshal` refuses `borrow_strings = true` on compressed input instead of returning dangling slices.
	Rec :: struct {
		name: string,
	}
	rec_gz := make_gzip(transmute([]u8)string(`{"name":"alice"}`))
	defer delete(rec_gz)
	var_rec: Rec
	berr := stury.unmarshal(rec_gz, &var_rec, json.Spec.Json, {borrow_strings = true})
	bo, is_bo := berr.(tape.Bad_Option)
	testing.expectf(t, is_bo && bo.option == "borrow_strings", "expected Bad_Option{borrow_strings}, got %v", berr)

	// 6. `stury.unmarshal` map-key refusal on compressed input scrubs slices pointing into the freed buffer.
	bad_map_gz := make_gzip(transmute([]u8)string(`{"badkey":"not_an_int"}`))
	defer delete(bad_map_gz)
	dst_map: map[string]int
	defer {
		for k in dst_map { delete(k) }
		delete(dst_map)
	}
	path := make([dynamic]tape.Step)
	defer delete(path)
	merr := stury.unmarshal(bad_map_gz, &dst_map, json.Spec.Json, {path = &path})
	testing.expect(t, merr != nil)
	for step in path {
		if nm, ok := step.(tape.Name); ok {
			testing.expect_value(t, string(nm), "")
		}
	}

	// 7. `budget.expansion` enforces transparent decompression size limits even when `budget.memory == 0`.
	big_json := strings.concatenate({`{"pad":"`, strings.repeat("a", 4096, context.temp_allocator), `"}`}, context.temp_allocator)
	big_gz := make_gzip(transmute([]u8)big_json)
	defer delete(big_gz)
	exp_err := stury.validate(big_gz, json.Spec.Json, {budget = {expansion = 512}})
	exp_ex, is_exp_ex := exp_err.(tape.Exceeded)
	testing.expectf(t, is_exp_ex && exp_ex.kind == .Memory, "expected Exceeded on budget.expansion, got %v", exp_err)
}

@(test)
stury_xlsx_gz_surgical_edit_no_leak :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a clean `.xlsx` via `stury.write_value` (or `sheet.write`), gzip-wrap it,
	// build via `stury.build` (retaining decompressed archive on `doc.ext.sheet.archive` with `heap_archive = true`),
	// edit a cell, commit surgically, and verify zero leaks!
	src_json := `[{"name":"alice","score":42},{"name":"bob","score":10}]`
	jdoc, jerr := stury.build(transmute([]u8)src_json, json.Spec.Json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	xlsx_bytes, _, werr := sheet.write(&jdoc, .Xlsx)
	testing.expect_value(t, werr, nil)
	defer delete(xlsx_bytes)

	gz := make_gzip(xlsx_bytes)
	defer delete(gz)

	xdoc, xerr := stury.build(gz, sheet.Spec.Xlsx)
	testing.expect_value(t, xerr, nil)
	defer tape.destroy(&xdoc)

	testing.expect(t, xdoc.ext != nil && xdoc.ext.sheet.archive_mode == .Heap, "xlsx.gz must retain heap archive")

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &xdoc), nil)
	defer edit.destroy(&ov)
	_, se := edit.set_path(&ov, {tape.Index(0), tape.Name("score")}, {kind = .Int, i = 99})
	testing.expect_value(t, se, nil)

	cres, cerr := stury.commit(&ov, sheet.Spec.Xlsx)
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&cres)

	xdoc2, xerr2 := stury.build(cres.bytes, sheet.Spec.Xlsx)
	testing.expect_value(t, xerr2, nil)
	defer tape.destroy(&xdoc2)
	r := tape.Reader{doc = &xdoc2}
	row0, _ := tape.element(r, tape.ROOT, 0)
	sc_n, _ := tape.member(r, row0, "score")
	nv, nok := tape.node_number(&xdoc2, sc_n)
	testing.expect(t, nok && i64(nv.bits) == 99)
}
