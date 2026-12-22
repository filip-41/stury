package engine_tests

import "core:strings"
import "core:testing"
import "stury:formats/bstury"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:engine"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/xml"

@(test)
registry_entries_and_handles_complete :: proc(t: ^testing.T) {
	testkit.deadline(t)

	seen := make(map[tape.Format_Id]engine.Format_Id)
	defer delete(seen)
	for id in engine.Format_Id {
		e, ok := engine.entry_of_id(id)
		testing.expectf(t, ok, "entry_of_id(%v) failed", id)
		testing.expect_value(t, e.id, id)
		testing.expect(t, e.format != nil)
		testing.expect(t, e.reads != nil)
		testing.expect_value(t, e.format.id, e.tape_id)
		prev, dup := seen[e.tape_id]
		testing.expectf(t, !dup, "tape Format_Id %d collides between %v and %v", e.tape_id, prev, id)
		seen[e.tape_id] = id

		// Round-trip Spec <-> Format_Id <-> ^tape.Format.
		spec_from_id := engine.spec_of_id(id)
		e_spec, spec_ok := engine.entry_of_spec(spec_from_id)
		testing.expect(t, spec_ok)
		testing.expect_value(t, e_spec.id, id)

		rt_spec, rt_ok := engine.spec_of(e.format)
		testing.expect(t, rt_ok)
		rt_e, _ := engine.entry_of_spec(rt_spec)
		testing.expect_value(t, rt_e.id, id)
	}
	testing.expect_value(t, len(seen), 30)

	// Scan support & format traits match v2 design (`analysis.md` §3).
	spec_supports_scan :: proc(sp: engine.Spec) -> bool {
		e, ok := engine.entry_of_spec(sp)
		return ok && e.supports_scan
	}
	testing.expect(t, spec_supports_scan(json.Spec.Json))
	testing.expect(t, spec_supports_scan(json.Spec.Jsonc))
	testing.expect(t, spec_supports_scan(json.Spec.Json5))
	testing.expect(t, !spec_supports_scan(toml.Spec.Toml_1_0))
	testing.expect(t, !spec_supports_scan(toml.Spec.Toml_1_1))
	testing.expect(t, spec_supports_scan(xml.Spec.Xml))
	testing.expect(t, spec_supports_scan(dsv.Spec.Csv))
	testing.expect(t, spec_supports_scan(dsv.Spec.Tsv))
	testing.expect(t, spec_supports_scan(dsv.Spec.Plain))
	testing.expect(t, spec_supports_scan(cbor.Spec.Cbor))
	testing.expect(t, spec_supports_scan(cbor.Spec.Deterministic))
	testing.expect(t, spec_supports_scan(bstury.Spec.Bstury))

	// Zero / nil guards.
	_, nil_spec_ok := engine.entry_of_spec(nil)
	testing.expect(t, !nil_spec_ok)
	_, nil_fmt_ok := engine.spec_of(nil)
	testing.expect(t, !nil_fmt_ok)
	testing.expect(t, !spec_supports_scan(nil))

	// `to_tape_framing` covers every engine Framing variant.
	tf_single, is_framed_single := engine.to_tape_framing(.Single)
	testing.expect(t, !is_framed_single)
	_ = tf_single
	tf_lines, is_framed_lines := engine.to_tape_framing(.Lines)
	testing.expect(t, is_framed_lines && tf_lines == .Lines)
	tf_seq, is_framed_seq := engine.to_tape_framing(.Seq)
	testing.expect(t, is_framed_seq && tf_seq == .Seq)
	tf_elems, is_framed_elems := engine.to_tape_framing(.Elements)
	testing.expect(t, is_framed_elems && tf_elems == .Elements)
	tf_mems, is_framed_mems := engine.to_tape_framing(.Members)
	testing.expect(t, is_framed_mems && tf_mems == .Members)
	tf_cat, is_framed_cat := engine.to_tape_framing(.Concatenated)
	testing.expect(t, is_framed_cat && tf_cat == .Concatenated)
}

@(test)
registry_names_aliases_and_case_folding :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		name:    string,
		id:      engine.Format_Id,
		framing: engine.Framing,
	}
	cases := [?]Case {
		{"json", .Json, .Single},
		{"JSON", .Json, .Single},
		{"ndjson", .Json, .Lines},
		{"JSONL", .Json, .Lines},
		{"ldjson", .Json, .Lines},
		{"jsonlines", .Json, .Lines},
		{"json-seq", .Json, .Seq},
		{"RFC7464", .Json, .Seq},
		{"jsonc", .Jsonc, .Single},
		{"JSON-C", .Jsonc, .Single},
		{"json5", .Json5, .Single},
		{"toml", .Toml_1_1, .Single},
		{"TOML1.0", .Toml_1_0, .Single},
		{"toml1.1", .Toml_1_1, .Single},
		{"toml:1.1", .Toml_1_1, .Single},
		{"xml", .Xml, .Single},
		{"xml1.0", .Xml, .Single},
		{"csv", .Csv, .Lines},
		{"TSV", .Tsv, .Lines},
		{"plain", .Plain, .Lines},
		{"dsv", .Plain, .Lines},
		{"cbor", .Cbor, .Concatenated},
		{"cbor:preferred", .Cbor_Preferred, .Concatenated},
		{"CBOR:DETERMINISTIC", .Cbor_Deterministic, .Concatenated},
		{"cbor:length-first", .Cbor_Length_First, .Concatenated},
		{"yaml", .Yaml, .Single},
		{"yml", .Yaml, .Single},
		{"yaml:1.2", .Yaml, .Single},
		{"YAML:MERGE", .Yaml_Merge, .Single},
		{"yaml-merge", .Yaml_Merge, .Single},
		{"html", .Html, .Single},
		{"htm", .Html, .Single},
		{"html:fragment", .Html_Fragment, .Single},
		{"msgpack", .Msgpack, .Concatenated},
		{"mpk", .Msgpack, .Concatenated},
		{"msgpack:compact", .Msgpack_Compact, .Concatenated},
		{"dotenv", .Dotenv, .Single},
		{"env", .Dotenv, .Single},
		{"hcl", .Hcl, .Single},
		{"tf", .Hcl, .Single},
		{"tfvars", .Hcl, .Single},
		{"hcl2", .Hcl, .Single},
		{"ini", .Ini, .Single},
		{"cfg", .Ini, .Single},
		{"xlsx", .Xlsx, .Elements},
		{"xlsm", .Xlsx, .Elements},
		{"excel", .Xlsx, .Elements},
		{"ods", .Ods, .Elements},
		{"opendocument", .Ods, .Elements},
		{"odf", .Ods, .Elements},
		{"arrow", .Arrow, .Elements},
		{"feather", .Arrow, .Elements},
		{"ipc", .Arrow, .Elements},
		{"arrow:file", .Arrow, .Elements},
		{"arrow:stream", .Arrow_Stream, .Elements},
		{"arrows", .Arrow_Stream, .Elements},
		{"parquet", .Parquet, .Elements},
		{"pq", .Parquet, .Elements},
		{"parq", .Parquet, .Elements},
	}
	for c in cases {
		e1, ok1 := engine.format_by_name(c.name)
		testing.expectf(t, ok1, "format_by_name(%q) failed", c.name)
		testing.expect_value(t, e1.id, c.id)

		e2, fr, ok2 := engine.format_and_framing_by_name(c.name)
		testing.expectf(t, ok2, "format_and_framing_by_name(%q) failed", c.name)
		testing.expect_value(t, e2.id, c.id)
		testing.expect_value(t, fr, c.framing)
		if c.id == .Arrow || c.id == .Arrow_Stream || c.id == .Parquet {
			testing.expect(t, e2.binary && e2.supports_scan && !e2.tabular)
		}
	}

	_, bad1 := engine.format_by_name("")
	testing.expect(t, !bad1)
	_, bad2 := engine.format_by_name("yaml-nope")
	testing.expect(t, !bad2)
	_, _, bad3 := engine.format_and_framing_by_name("unknown")
	testing.expect(t, !bad3)
}

@(test)
detect_paths_and_compression :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Compression suffix stripping preserves inner path cleanly and ignores single-ext archives / dotfiles.
	s1, c1 := engine.strip_compression_suffix("/tmp/events.NDJSON.GZ")
	testing.expect_value(t, s1, "/tmp/events.NDJSON")
	testing.expect_value(t, c1, engine.Compression_Kind.Gzip)

	s2, c2 := engine.strip_compression_suffix("C:\\data\\dump.cbor.zst")
	testing.expect_value(t, s2, "C:\\data\\dump.cbor")
	testing.expect_value(t, c2, engine.Compression_Kind.Zstd)

	s3, c3 := engine.strip_compression_suffix("archive.gz")
	testing.expect_value(t, s3, "archive.gz")
	testing.expect_value(t, c3, engine.Compression_Kind.Gzip)

	s4, c4 := engine.strip_compression_suffix(".hidden.json")
	testing.expect_value(t, s4, ".hidden.json")
	testing.expect_value(t, c4, engine.Compression_Kind.None)

	s5, c5 := engine.strip_compression_suffix("payload.json.zlib")
	testing.expect_value(t, s5, "payload.json")
	testing.expect_value(t, c5, engine.Compression_Kind.Zlib)

	s6, c6 := engine.strip_compression_suffix("archive.toml.lzma")
	testing.expect_value(t, s6, "archive.toml")
	testing.expect_value(t, c6, engine.Compression_Kind.Lzma)

	s7, c7 := engine.strip_compression_suffix("archive.yaml.lz")
	testing.expect_value(t, s7, "archive.yaml")
	testing.expect_value(t, c7, engine.Compression_Kind.Lzip)

	// Magic-byte compression detection via `core:compress.which` + RFC 8878 Zstd.
	Comp_Case :: struct {
		name: string,
		data: []u8,
		want: engine.Compression_Kind,
	}
	gzip_hdr := []u8{0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00}
	zstd_hdr := []u8{0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58}
	zlib_def := []u8{0x78, 0x9c, 0x03, 0x00}
	zlib_no  := []u8{0x78, 0x01, 0x01, 0x00}
	zlib_max := []u8{0x78, 0xda, 0x03, 0x00}
	bz2_hdr  := []u8{'B', 'Z', 'h', '9', 0x31, 0x41, 0x59, 0x26, 0x53, 0x59}
	short_bz2 := []u8{'B', 'Z', 'h', '9', ' ', '=', ' ', '1', '\n'}
	xz_hdr   := []u8{0xfd, '7', 'z', 'X', 'Z', 0x00, 0x00}
	lz4_hdr  := []u8{0x04, 0x22, 0x4d, 0x18, 0x64, 0x40}
	lzma_hdr := []u8{0x5d, 0x00, 0x00, 0x80, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff}
	lzip_hdr := []u8{'L', 'Z', 'I', 'P', 0x01, 0x0c}
	bad_zlib := []u8{0x78, 0x00, 0x00, 0x00}
	bad_bz2  := []u8{'B', 'Z', 'h', '0', 0x00}
	bad_gzip := []u8{0x1f, 0x8b, 0x09}
	for cc in ([?]Comp_Case{
		{"gzip", gzip_hdr, .Gzip},
		{"zstd", zstd_hdr, .Zstd},
		{"zlib default", zlib_def, .Zlib},
		{"zlib store", zlib_no, .Zlib},
		{"zlib best", zlib_max, .Zlib},
		{"bzip2", bz2_hdr, .Bzip2},
		{"bzip2 text prefix", short_bz2, .None},
		{"xz", xz_hdr, .Xz},
		{"lz4", lz4_hdr, .Lz4},
		{"lzma", lzma_hdr, .Lzma},
		{"lzip", lzip_hdr, .Lzip},
		{"empty", nil, .None},
		{"one byte", []u8{0x1f}, .None},
		{"json text", transmute([]u8)string(`{"a":1}`), .None},
		{"bad zlib checksum", bad_zlib, .None},
		{"bad bzip2 level", bad_bz2, .None},
		{"bad gzip method", bad_gzip, .None},
	}) {
		testing.expectf(t, engine.detect_compression(cc.data) == cc.want, "detect_compression(%s) = %v, want %v", cc.name, engine.detect_compression(cc.data), cc.want)
	}

	Path_Case :: struct {
		path:    string,
		id:      engine.Format_Id,
		framing: engine.Framing,
		ok:      bool,
	}
	cases := [?]Path_Case {
		{"config.json", .Json, .Single, true},
		{"config.JSON.gz", .Json, .Single, true},
		{"logs/app.ndjson.zst", .Json, .Lines, true},
		{"stream.jsonl.bz2", .Json, .Lines, true},
		{"events.jsonlines", .Json, .Lines, true},
		{"events.jsonlines.gz", .Json, .Lines, true},
		{"seq.jsonseq.xz", .Json, .Seq, true},
		{"tsconfig.jsonc", .Jsonc, .Single, true},
		{"settings.json5", .Json5, .Single, true},
		{"Cargo.toml", .Toml_1_1, .Single, true},
		{"Cargo.lock", .Toml_1_1, .Single, true},
		{"path/to/uv.lock", .Toml_1_1, .Single, true},
		{"CARGO.LOCK.gz", .Toml_1_1, .Single, true},
		{"layout.svg.br", .Xml, .Single, true},
		{"feed.atom", .Xml, .Single, true},
		{"metrics.CSV.lz4", .Csv, .Lines, true},
		{"rows.tsv", .Tsv, .Lines, true},
		{"data.dsv", .Plain, .Lines, true},
		{"packet.cbor", .Cbor, .Concatenated, true},
		{"config.yaml", .Yaml, .Single, true},
		{"compose.yml.gz", .Yaml, .Single, true},
		{"index.html", .Html, .Single, true},
		{"page.htm.zst", .Html, .Single, true},
		{"payload.msgpack", .Msgpack, .Concatenated, true},
		{"packet.mpk.bz2", .Msgpack, .Concatenated, true},
		{".env", .Dotenv, .Single, true},
		{"/srv/app/.env", .Dotenv, .Single, true},
		{".env.local", .Dotenv, .Single, true},
		{".env.production", .Dotenv, .Single, true},
		{"config.env", .Dotenv, .Single, true},
		{".env.gz", .Dotenv, .Single, true},
		{".env.production.gz", .Dotenv, .Single, true},
		{".env.production.zst", .Dotenv, .Single, true},
		{".env.json", .Json, .Single, true},
		{".env.yaml", .Yaml, .Single, true},
		{".env.toml", .Toml_1_1, .Single, true},
		{"main.tf", .Hcl, .Single, true},
		{"prod.tfvars", .Hcl, .Single, true},
		{"nomad.hcl", .Hcl, .Single, true},
		{"main.tf.zst", .Hcl, .Single, true},
		{"app.ini", .Ini, .Single, true},
		{"service.cfg", .Ini, .Single, true},
		{"app.ini.gz", .Ini, .Single, true},
		{"service.cfg.zst", .Ini, .Single, true},
		{"report.xlsx", .Xlsx, .Elements, true},
		{"report.xlsx.gz", .Xlsx, .Elements, true},
		{"macro.xlsm", .Xlsx, .Elements, true},
		{"macro.xlsm.gz", .Xlsx, .Elements, true},
		{"calc.ods", .Ods, .Elements, true},
		{"calc.ods.zst", .Ods, .Elements, true},
		{"table.parquet", .Parquet, .Elements, true},
		{"table.pq.zst", .Parquet, .Elements, true},
		{"table.parq.gz", .Parquet, .Elements, true},
		{"data.arrow", .Arrow, .Elements, true},
		{"data.feather.zst", .Arrow, .Elements, true},
		{"batch.ipc", .Arrow, .Elements, true},
		{"stream.arrows.zst", .Arrow_Stream, .Elements, true},
		{".gitignore", .Json, .Single, false},
		{"Makefile", .Json, .Single, false},
		{"dir.json/noext", .Json, .Single, false},
	}
	for c in cases {
		e, fr, ok := engine.format_of_path(c.path)
		testing.expectf(t, ok == c.ok, "path %q ok=%v, want %v", c.path, ok, c.ok)
		if c.ok {
			testing.expect_value(t, e.id, c.id)
			testing.expect_value(t, fr, c.framing)
		}
	}
}

@(test)
detect_content_all_formats_and_framings :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Content_Case :: struct {
		name:    string,
		data:    []u8,
		id:      engine.Format_Id,
		framing: engine.Framing,
		ok:      bool,
	}
	json_bom := []u8{0xEF, 0xBB, 0xBF, '{', '"', 'a', '"', ':', '1', '}'}
	cbor_single := []u8{0xA1, 0x61, 'a', 0x01}
	cbor_seq := []u8{0xA1, 0x61, 'a', 0x01, 0xA1, 0x61, 'a', 0x02}
	json_seq := []u8{0x1E, '{', '"', 'a', '"', ':', '1', '}', '\n', 0x1E, '{', '"', 'a', '"', ':', '2', '}', '\n'}
	mp_single := []u8{0x81, 0xA1, 'k', 0x05}
	mp_seq := []u8{0x81, 0xA1, 'k', 0x05, 0x81, 0xA1, 'k', 0x06}
	mp_arr := []u8{0x92, 0x01, 0x02}
	mp_bin := []u8{0xC4, 0x02, 0xDE, 0xAD}
	mp_stream := []u8{0x92, 0x01, 0x02, 0x92, 0x03, 0x04}

	cases := [?]Content_Case {
		{"json object", transmute([]u8)string(`{"a":1}`), .Json, .Single, true},
		{"json array", transmute([]u8)string(`[1, 2, 3]`), .Json, .Single, true},
		{"json bom", json_bom, .Json, .Single, true},
		{"jsonc", transmute([]u8)string("// comment\n{\"a\": 1,}"), .Jsonc, .Single, true},
		{"json5", transmute([]u8)string(`{bare: 'ok', hex: 0x10}`), .Json5, .Single, true},
		{"json5 formfeed", transmute([]u8)string("{\x0ca: 1}"), .Json5, .Single, true},
		{"json5 vtab", transmute([]u8)string("{\x0ba: 1}"), .Json5, .Single, true},
		{"ndjson", transmute([]u8)string("{\"id\":1}\n{\"id\":2}\n"), .Json, .Lines, true},
		{"json seq", json_seq, .Json, .Seq, true},
		{"json concat", transmute([]u8)string(`{"a":1}{"a":2}`), .Json, .Concatenated, true},
		{"toml section", transmute([]u8)string("[pkg]\nname = \"stury\"\n"), .Toml_1_1, .Single, true},
		{"toml kv", transmute([]u8)string("# header\ntitle = \"hello\"\ncount = 42\n"), .Toml_1_1, .Single, true},
		{"toml bare dashes", transmute([]u8)string("--- = 1\n"), .Toml_1_1, .Single, true},
		{"toml 1.1", transmute([]u8)string("a = {\n  x = 1,\n  y = 2,\n}\n"), .Toml_1_1, .Single, true},
		{"toml invalid", transmute([]u8)string("[bad\nx = 1\n"), .Json, .Single, false},
		{"xml", transmute([]u8)string(`<?xml version="1.0"?><root id="1"><item>v</item></root>`), .Xml, .Single, true},
		{"html5", transmute([]u8)string("<!DOCTYPE html><html><body><p>hi</p></body></html>"), .Html, .Single, true},
		{"yaml doc", transmute([]u8)string("---\nname: stury\n"), .Yaml, .Single, true},
		{"yaml stream", transmute([]u8)string("%YAML 1.2\n---\na: 1\n---\na: 2\n"), .Yaml, .Concatenated, true},
		{"csv", transmute([]u8)string("name,age\nalice,30\nbob,25\n"), .Csv, .Lines, true},
		{"csv formfeed", transmute([]u8)string("a,b\n1\x0c,2\n"), .Csv, .Lines, true},
		{"tsv", transmute([]u8)string("name\tage\nalice\t30\n"), .Tsv, .Lines, true},
		{"cbor single", cbor_single, .Cbor, .Single, true},
		{"msgpack single", mp_single, .Msgpack, .Single, true},
		{"msgpack seq", mp_seq, .Msgpack, .Concatenated, true},
		{"msgpack arr", mp_arr, .Msgpack, .Single, true},
		{"msgpack bin", mp_bin, .Msgpack, .Single, true},
		{"msgpack stream", mp_stream, .Msgpack, .Concatenated, true},
		{"plain word not cbor", transmute([]u8)string("cabc"), .Json, .Single, false},
		{"ascii bel not msgpack", transmute([]u8)string("hello\x07world"), .Json, .Single, false},
		{"empty", nil, .Json, .Single, false},
		{"whitespace", transmute([]u8)string("   \n\t "), .Json, .Single, false},
		{"unparsed", transmute([]u8)string(`{{{bad`), .Json, .Single, false},
		{"dotenv export", transmute([]u8)string("export APP_ENV=production\nPORT=8080\n"), .Dotenv, .Single, true},
		{"dotenv commented", transmute([]u8)string("# secrets\nexport\tTOKEN=abc\n"), .Dotenv, .Single, true},
		{"dotenv brace comment", transmute([]u8)string("ENV=production\n# payload {\"a\":1}\n"), .Dotenv, .Single, true},
		{"dotenv brace string", transmute([]u8)string("URL=\"https://example.com/{id}\"\nENV=prod\n"), .Dotenv, .Single, true},
		{"dotenv var interp", transmute([]u8)string("MSG=\"hi ${USER}\"\nENV=prod\n"), .Dotenv, .Single, true},
		{"dotenv bool and int", transmute([]u8)string("DEBUG=true\nPORT=1\n"), .Dotenv, .Single, true},
		{"dotenv commented bool", transmute([]u8)string("# env\nDEBUG=true\nPORT=8080\n"), .Dotenv, .Single, true},
		{"toml spaced caps", transmute([]u8)string("DEBUG = true\nPORT = 1\n"), .Toml_1_1, .Single, true},
		{"toml caps array", transmute([]u8)string("PORTS=[1,2]\n"), .Toml_1_1, .Single, true},
		{"toml caps date", transmute([]u8)string("CREATED=2026-01-01\n"), .Toml_1_1, .Single, true},
		{"hcl resource", transmute([]u8)string("resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n}\n"), .Hcl, .Single, true},
		{"hcl slash comment", transmute([]u8)string("// tfvars\nregion = \"us-east-1\"\n"), .Hcl, .Single, true},
		{"hcl null", transmute([]u8)string("x = null\n"), .Hcl, .Single, true},
		{"hcl heredoc", transmute([]u8)string("msg = <<EOF\nhello\nEOF\n"), .Hcl, .Single, true},
		{"ini section", transmute([]u8)string("; comment\n[server]\nhost = localhost\nport = 8080\n"), .Ini, .Single, true},
		{"yaml doc inline list", transmute([]u8)string("---\nname: app\ntags: [web, api]\n"), .Yaml, .Single, true},
	}

	for c in cases {
		e, fr, ok := engine.detect_format(c.data)
		testing.expectf(t, ok == c.ok, "detect(%s) ok=%v, want %v", c.name, ok, c.ok)
		if c.ok {
			testing.expectf(t, e.id == c.id, "detect(%s) id=%v, want %v", c.name, e.id, c.id)
			testing.expectf(t, fr == c.framing, "detect(%s) framing=%v, want %v", c.name, fr, c.framing)
		}
	}

	// Long `/* ... */` header still detects as `.Hcl`; YAML with inline `[web]` must NOT be misclassified as `.Ini`.
	defer free_all(context.temp_allocator)
	long_hdr := strings.concatenate({"/* ", strings.repeat("x", 1500, context.temp_allocator), " */\nresource \"null_resource\" \"a\" {}\n"}, context.temp_allocator)
	dh2, _, okh2 := engine.detect_format(transmute([]u8)long_hdr)
	testing.expectf(t, okh2 && dh2.id == .Hcl, "detect long-header hcl got (%v, %v)", dh2.id, okh2)

	dy1, _, oky1 := engine.detect_format(transmute([]u8)string("name: app\ntags: [web]\n"))
	testing.expectf(t, !(oky1 && dy1.id == .Ini), "yaml with [web] misclassified as INI")

	// Binary magic detection for XLSX, ODS, Parquet, Arrow File, and Arrow Stream.
	rows_json := transmute([]u8)string(`[{"id":1,"name":"ada","ok":true},{"id":2,"name":"bob","ok":false}]`)
	for fid in ([?]engine.Format_Id{.Xlsx, .Ods, .Parquet, .Arrow, .Arrow_Stream}) {
		bin, _, ferr := engine.format(rows_json, json.Spec.Json, engine.spec_of_id(fid))
		testing.expectf(t, ferr == nil, "json->%v failed: %v", fid, ferr)
		defer delete(bin)
		de, dfr, dok := engine.detect_format(bin)
		testing.expectf(t, dok && de.id == fid && dfr == .Elements, "detect(%v) got (%v, %v, %v)", fid, de.id, dfr, dok)
	}

	ec, frc, okc := engine.detect_format(cbor_seq)
	testing.expect(t, okc)
	testing.expect_value(t, ec.id, engine.Format_Id.Cbor)
	testing.expect_value(t, frc, engine.Framing.Concatenated)

	// Plain YAML mappings are detected as `.Yaml` (not misclassified as `.Csv`), while plain prose stays unknown.
	yaml_like := transmute([]u8)string("name: stury\nversion: 2\nnote: multi-line without commas or tabs\n")
	yaml_e, _, yaml_ok := engine.detect_format(yaml_like)
	testing.expect(t, yaml_ok && yaml_e.id == .Yaml)
	prose_like := transmute([]u8)string("plain multi-line prose\nwithout delimiters or colons\n")
	_, _, prose_ok := engine.detect_format(prose_like)
	testing.expect(t, !prose_ok)

	// >= 513 consecutive UTF-8 continuation bytes (`0x80` = empty CBOR array) must be flagged non-UTF8 and detected as CBOR sequence!
	long_cbor: [520]u8
	for i in 0 ..< len(long_cbor) {
		long_cbor[i] = 0x80
	}
	lc_e, lc_fr, lc_ok := engine.detect_format(long_cbor[:])
	testing.expect(t, lc_ok)
	testing.expect_value(t, lc_e.id, engine.Format_Id.Cbor)
	testing.expect_value(t, lc_fr, engine.Framing.Concatenated)
}

@(test)
probe_content_bounded_and_broken_json_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Valid JSON and broken JSON MUST stay JSON (`ok == false` from `probe_content_format`).
	stay_json := [?]string{
		`{"a":1}`,
		`[1, 2, 3]`,
		"[1]\n[2]\n",
		"[\"a\"]\n[\"b\"]\n",
		"[\"hello\"]\n",
		`"hello"`,
		`42`,
		`-3.14`,
		`true`,
		`false`,
		`null`,
		"\xef\xbb\xbf{\"bom\":true}",
		`{broken`,
		`[1, 2`,
		`{"a": 1,}`,
		`"unterminated`,
		`01`,
		`plainword`,
		`<broken`,
		`<a><b></a>`,
		`- 1`,
		`   `,
		``,
	}
	for s in stay_json {
		e, _, ok := engine.probe_content_format(transmute([]u8)s)
		testing.expectf(t, !ok, "probe_content_format(%q) unexpectedly probed as %v", s, e.id)
	}

	// 2. Fast JSON start helper avoids blocking on live JSON pipes while letting non-JSON through.
	testing.expect(t, engine.probe_is_fast_json_start(transmute([]u8)string(`{"a":1}`)))
	testing.expect(t, engine.probe_is_fast_json_start(transmute([]u8)string(`[1, 2]`)))
	testing.expect(t, engine.probe_is_fast_json_start(transmute([]u8)string(`[1, 2`)))
	testing.expect(t, engine.probe_is_fast_json_start(transmute([]u8)string("[\"hello\"]\n")))
	testing.expect(t, engine.probe_is_fast_json_start(transmute([]u8)string("[1]\n[2]\n")))
	testing.expect(t, engine.probe_is_fast_json_start(transmute([]u8)string(`true`)))
	testing.expect(t, !engine.probe_is_fast_json_start(transmute([]u8)string(`-`)))
	testing.expect(t, !engine.probe_is_fast_json_start(transmute([]u8)string(`--`)))
	testing.expect(t, !engine.probe_is_fast_json_start(transmute([]u8)string(`t`)))
	testing.expect(t, engine.probe_is_fast_json_start(transmute([]u8)string("-42\n")))
	testing.expect(t, !engine.probe_is_fast_json_start(transmute([]u8)string(`title: hello`)))
	testing.expect(t, !engine.probe_is_fast_json_start(transmute([]u8)string("name = \"stury\"\n")))
	testing.expect(t, !engine.probe_is_fast_json_start(transmute([]u8)string("[server]\nhost = \"a\"\n")))
	testing.expect(t, !engine.probe_is_fast_json_start(transmute([]u8)string("<root/>")))
	testing.expect(t, !engine.probe_is_fast_json_start(transmute([]u8)string("---\na: 1\n")))

	// 3. Deterministic non-JSON probing: XML, HTML, YAML, TOML (only on successful candidate parse).
	Probe_Case :: struct {
		name: string,
		src:  string,
		id:   engine.Format_Id,
	}
	cases := [?]Probe_Case{
		{"xml prolog", `<?xml version="1.0"?><root><item>v</item></root>`, .Xml},
		{"xml generic", `<root id="1"><a>1</a></root>`, .Xml},
		{"html doctype", "<!DOCTYPE html><html><body><p>hi</p></body></html>", .Html},
		{"html root", "<html><body><p>hi</p></body></html>", .Html},
		{"html void tag", "<div><p>hi<br>there</p></div>", .Html},
		{"yaml marker", "---\nname: stury\nport: 8080\n", .Yaml},
		{"yaml key", "name: stury\nport: 8080\n", .Yaml},
		{"yaml comment+key", "# header\nname: stury\n", .Yaml},
		{"yaml seq", "- alpha\n- beta\n", .Yaml},
		{"toml section", "[server]\nhost = \"localhost\"\nport = 8080\n", .Toml_1_1},
		{"toml array table", "[[items]]\nid = 1\n", .Toml_1_1},
		{"toml kv", "title = \"stury\"\nversion = 1\n", .Toml_1_1},
		{"toml comment+kv", "# cfg\ntitle = \"stury\"\n", .Toml_1_1},
		{"toml url value", "url = \"https://example.com:8080/path\"\n", .Toml_1_1},
	}
	for tc in cases {
		e, _, ok := engine.probe_content_format(transmute([]u8)tc.src)
		testing.expectf(t, ok, "probe(%s) expected ok", tc.name)
		if ok {
			testing.expectf(t, e.id == tc.id, "probe(%s) got %v, want %v", tc.name, e.id, tc.id)
		}
	}

	// 4. Bounded > 8 KiB probing still detects large XML, YAML, and TOML documents cleanly.
	{
		buf := make([dynamic]u8, 0, 12000)
		defer delete(buf)
		append(&buf, "<root>\n")
		for len(buf) < 10000 {
			append(&buf, "  <item>0123456789abcdef</item>\n")
		}
		append(&buf, "</root>\n")
		e, _, ok := engine.probe_content_format(buf[:])
		testing.expect(t, ok && e.id == .Xml)
	}
	{
		buf := make([dynamic]u8, 0, 12000)
		defer delete(buf)
		append(&buf, "header: ok\nitems:\n")
		for len(buf) < 10000 {
			append(&buf, "  - payload_line_0123456789\n")
		}
		e, _, ok := engine.probe_content_format(buf[:])
		testing.expect(t, ok && e.id == .Yaml)
	}
	{
		buf := make([dynamic]u8, 0, 12000)
		defer delete(buf)
		append(&buf, "[section]\n")
		for i := 0; len(buf) < 10000; i += 1 {
			append(&buf, "k")
			d0 := u8('0' + (i / 100) % 10)
			d1 := u8('0' + (i / 10) % 10)
			d2 := u8('0' + i % 10)
			append(&buf, d0, d1, d2)
			append(&buf, " = \"value_0123456789abcdef\"\n")
		}
		e, _, ok := engine.probe_content_format(buf[:])
		testing.expect(t, ok && e.id == .Toml_1_1)
	}

	// 5. > 8 KiB multibyte UTF-8 XML and HTML where `PROBE_MAX_BYTES` lands on a UTF-8 continuation byte.
	{
		buf := make([dynamic]u8, 0, 12000)
		defer delete(buf)
		append(&buf, "<root><p>")
		// Pad so a 3-byte UTF-8 rune (`€` = 0xE2 0x82 0xAC) straddles offset `PROBE_MAX_BYTES` (8192).
		for len(buf) < engine.PROBE_MAX_BYTES - 1 {
			append(&buf, 'a')
		}
		append(&buf, "€€€</p></root>")
		testing.expect(t, (buf[engine.PROBE_MAX_BYTES] & 0xC0) == 0x80)
		e, _, ok := engine.probe_content_format(buf[:])
		testing.expectf(t, ok && e.id == .Xml, "expected multibyte >8 KiB XML to probe as .Xml, got ok=%v id=%v", ok, e.id)
	}
	{
		buf := make([dynamic]u8, 0, 12000)
		defer delete(buf)
		append(&buf, "<!DOCTYPE html><html><body><p>")
		for len(buf) < engine.PROBE_MAX_BYTES - 2 {
			append(&buf, 'b')
		}
		append(&buf, "😀😀</p></body></html>")
		testing.expect(t, (buf[engine.PROBE_MAX_BYTES] & 0xC0) == 0x80)
		e, _, ok := engine.probe_content_format(buf[:])
		testing.expectf(t, ok && e.id == .Html, "expected multibyte >8 KiB HTML to probe as .Html, got ok=%v id=%v", ok, e.id)
	}
}

@(test)
engine_jsonc_json5_concat_promote_capability :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for fid in ([2]engine.Format_Id{.Jsonc, .Json5}) {
		e, ok := engine.entry_of_id(fid)
		testing.expect(t, ok)
		testing.expect(t, .Concat_Promote in e.caps)
		testing.expect(t, .Concat_Try_Single in e.caps)
	}
	// G259-F05: truncated JSON array/object must not fall through to DSV.
	_, _, bad_j := engine.detect_format(transmute([]u8)string("[1, 2"))
	testing.expect(t, !bad_j)

	// Piped CSV/TSV auto-detection (rectangular multi-line only; single-line & ragged stay JSON).
	dsv_ok := [?]struct {
		name, src: string,
		id:        engine.Format_Id,
	}{
		{"csv basic", "id,name,score\n1,ada,95\n2,bob,80\n", .Csv},
		{"csv quoted", "id,note\n1,\"hello, world\"\n2,\"plain\"\n", .Csv},
		{"csv bom crlf", "\xef\xbb\xbfid,name\r\n1,ada\r\n2,bob\r\n", .Csv},
		{"tsv basic", "id\tname\n1\tada\n2\tbob\n", .Tsv},
	}
	for tc in dsv_ok {
		e, _, ok := engine.probe_content_format(transmute([]u8)tc.src)
		testing.expectf(t, ok && e.id == tc.id, "probe(%s) got ok=%v id=%v, want %v", tc.name, ok, e.id, tc.id)
	}
	dsv_no := [?]string{
		"a,b,c",
		"a,b,c\n",
		"a,b\n1,2,3\n",
		",b\n1,2\n",
		"[1, 2\n3, 4\n",
	}
	for s in dsv_no {
		e, _, ok := engine.probe_content_format(transmute([]u8)s)
		testing.expectf(t, !ok, "probe(%q) unexpectedly probed as %v", s, e.id)
	}

	// Phase 2: Lua & Java .properties detection (must never steal YAML `---`, INI, or dotenv).
	p2_cases := [?]struct {
		name, src: string,
		id:        engine.Format_Id,
	}{
		{"lua return", "return { a = 1, b = 'two' }\n", .Lua},
		{"lua comment", "-- config\nreturn {}\n", .Lua},
		{"yaml doc marker", "---\na: 1\nb: 2\n", .Yaml},
		{"properties bang", "! app config\nserver.host = localhost\n", .Properties},
		{"properties escaped", "a\\=b=hello\\u0020world\n", .Properties},
		{"dotenv stays dotenv", "APP_NAME=stury\nPORT=8080\n", .Dotenv},
		{"ini stays ini", "[db]\nhost=localhost\n", .Ini},
	}
	for tc in p2_cases {
		e, _, ok := engine.detect_format(transmute([]u8)tc.src)
		testing.expectf(t, ok && e.id == tc.id, "detect(%s) got ok=%v id=%v, want %v", tc.name, ok, e.id, tc.id)
	}
	// YAML tags must not be stolen as `.properties`; comment-only `-- comment` must not be stolen as Lua.
	if pe, _, pok := engine.detect_format(transmute([]u8)string("!!map\na: 1\n")); pok && pe.id == .Properties {
		testing.fail_now(t, "YAML tag must not auto-detect as .properties")
	}
	if le, _, lok := engine.detect_format(transmute([]u8)string("-- just a comment\n")); lok && le.id == .Lua {
		testing.fail_now(t, "comment-only input must not auto-detect as Lua")
	}

	// Round 2: unambiguous `.properties` starting with `#` or JSON-start bytes still detect as `.Properties`.
	p2_prop_ok := [?]struct {
		name, src: string,
	}{
		{"hash header plus bang", "# hdr\n! bang\na=1\n"},
		{"escaped eq starting with t", "timeout\\=ms=5000\n"},
		{"u-escape starting with n", "name=caf\\u00e9\n"},
		{"u-escape starting with digit", "1.key=val\\u00e9\n"},
	}
	for tc in p2_prop_ok {
		e, _, ok := engine.detect_format(transmute([]u8)tc.src)
		testing.expectf(t, ok && e.id == .Properties, "detect(%s) got ok=%v id=%v, want .Properties", tc.name, ok, e.id)
	}
	// Broken JSON / broken TOML must never be stolen as `.Properties`.
	for s in ([?]string{`{"a.b=1`, `[1, 2`, `server.host = "unterminated`}) {
		if e, _, ok := engine.detect_format(transmute([]u8)s); ok && e.id == .Properties {
			testing.fail_now(t, "broken JSON/TOML must not auto-detect as .Properties")
		}
	}

	// Unambiguous INI and HCL content probing on stdin/extensionless inputs.
	ini_hcl_ok := [?]struct {
		name, src: string,
		id:        engine.Format_Id,
	}{
		{"ini section unquoted", "[section]\nk = v\n", .Ini},
		{"ini semicolon comment", "; config\n[db]\nhost = localhost\n", .Ini},
		{"ini inline semicolon comment", "[section]\n; comment\nk = v\n", .Ini},
		{"ini slash section", "[section/sub]\nk = v\n", .Ini},
		{"ini colon section", "[host:8080]\nk = v\n", .Ini},
		{"ini plus section", "[a+b]\nk = v\n", .Ini},
		{"ini header semicolon comment", "[section] ; inline\nk = v\n", .Ini},
		{"hcl resource block", "resource \"aws_s3_bucket\" \"b\" {\n  bucket = \"demo\"\n}\n", .Hcl},
		{"hcl bare block", "block {\n  x = 1\n}\n", .Hcl},
		{"hcl c-comment attr", "// hcl header\nport = 8080\n", .Hcl},
		{"toml stays toml", "[section]\nk = \"v\"\n", .Toml_1_1},
		{"lua stays lua", "return { a = 1 }\n", .Lua},
		{"yaml stays yaml", "a: 1\nb: 2\n", .Yaml},
	}
	for tc in ini_hcl_ok {
		e, _, ok := engine.probe_content_format(transmute([]u8)tc.src)
		testing.expectf(t, ok && e.id == tc.id, "probe(%s) got ok=%v id=%v, want %v", tc.name, ok, e.id, tc.id)
	}
	for s in ([?]string{"[1, 2]", "[1, 2", "[broken]", "; only a comment\n", "// only a comment\n", "{\"a\": 1}", "// c\n{\"a\": 1}\n"}) {
		e, _, ok := engine.probe_content_format(transmute([]u8)s)
		testing.expectf(t, !ok, "probe(%q) unexpectedly probed as %v", s, e.id)
	}
}
