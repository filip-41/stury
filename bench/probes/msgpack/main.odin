package msgpack_probe

import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"
import bench "bench:harness"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/schema"
import "stury:formats/msgpack"

// Root MessagePack benchmark probe covering validate, DOM build/read, find/scan, typed unmarshal/marshal,
// document write, byte-preserving edit/splice, concatenated records, and streaming schema check.
//
// Converts JSON corpus fixtures (`logs.json`, `twitter.json`, `citm_catalog.json`, `canada.json`) to compact
// MessagePack at startup alongside generated `binary_ext` and `concat_records` payloads.
// Each group and fixture is guarded by `bench.selected(...)` with deterministic parity checksums.

PAR_THREADS :: 6
ARENA_BLOCK :: 1 << 20
RECORD_BATCH :: 64
EDIT_STEPS :: 16

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
read_fixture :: proc(fixtures, rel: string) -> []u8 {
	path := fmt.tprintf("%s/%s", fixtures, rel)
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		probe_fail("msgpack probe: cannot read %s: %v", path, err)
	}
	return data
}

@(private = "file")
load_msgpack_fixture :: proc(fixtures, rel: string) -> []u8 {
	jdata := read_fixture(fixtures, rel)
	defer delete(jdata)
	jdoc, berr := json.build(jdata, .Json, {}, context.allocator)
	if berr != nil {
		probe_fail("msgpack probe: json.build %s failed: %v", rel, berr)
	}
	defer json.destroy(&jdoc)
	mp, _, werr := msgpack.write(&jdoc, .Compact, {}, context.allocator)
	if werr != nil || len(mp) == 0 {
		probe_fail("msgpack probe: msgpack.write %s failed: %v", rel, werr)
	}
	return mp
}

// Generates a ~1 MiB compact MessagePack array of objects mixing strings, ints, floats, bins, custom exts, and timestamps.
@(private = "file")
generate_binary_ext :: proc() -> []u8 {
	COUNT :: 4096
	w: msgpack.Writer
	if err := msgpack.writer_start(&w, .Compact, {}, {}, context.allocator); err != nil {
		probe_fail("msgpack probe: binary_ext writer_start failed: %v", err)
	}
	if err := msgpack.token(&w, .Array); err != nil {
		probe_fail("msgpack probe: binary_ext array open failed: %v", err)
	}
	bin_buf: [64]u8
	ext_buf: [16]u8
	for i in 0 ..< COUNT {
		for k in 0 ..< len(bin_buf) {
			bin_buf[k] = u8((i * 13 + k * 7) & 0xff)
		}
		for k in 0 ..< len(ext_buf) {
			ext_buf[k] = u8((i * 31 + k) & 0xff)
		}
		_ = msgpack.token(&w, .Object)
		_ = msgpack.token(&w, .Key, "id")
		_ = msgpack.token(&w, .Number, fmt.tprintf("%d", i))
		_ = msgpack.token(&w, .Key, "ts")
		_ = msgpack.timestamp(&w, 1_700_000_000 + i64(i), u32((i * 1000) % 1_000_000_000))
		_ = msgpack.token(&w, .Key, "payload")
		_ = msgpack.bytes(&w, bin_buf[:])
		_ = msgpack.token(&w, .Key, "sig")
		_ = msgpack.ext(&w, i8((i % 60) + 1), ext_buf[:])
		_ = msgpack.token(&w, .Key, "tag")
		_ = msgpack.token(&w, .String, "edge-telemetry-frame")
		_ = msgpack.token(&w, .Close)
		free_all(context.temp_allocator)
	}
	_ = msgpack.token(&w, .Close)
	out, werr := msgpack.writer_end(&w)
	if werr != nil || len(out) == 0 {
		probe_fail("msgpack probe: binary_ext writer_end failed: %v", werr)
	}
	return out
}

// Generates a concatenated MessagePack record stream of 4,096 compact log-like maps (~200 KiB).
@(private = "file")
generate_concat_records :: proc() -> []u8 {
	put_u32_compact :: proc(buf: ^[dynamic]u8, v: u32) {
		switch {
		case v <= 127:
			append(buf, u8(v))
		case v <= 255:
			append(buf, 0xcc, u8(v))
		case v <= 65535:
			b2: [3]u8 = {0xcd, 0, 0}
			endian.unchecked_put_u16be(b2[1:3], u16(v))
			append(buf, ..b2[:])
		case:
			b4: [5]u8 = {0xce, 0, 0, 0, 0}
			endian.unchecked_put_u32be(b4[1:5], v)
			append(buf, ..b4[:])
		}
	}
	COUNT :: 4096
	buf := make([dynamic]u8, 0, COUNT * 64)
	for i in 0 ..< COUNT {
		// Fixmap of 5 pairs: {"id": i, "status": 200+i%5, "bytes": 1024+i*17, "service": "api-gw", "ts": ts32}
		append(&buf, 0x85)
		append(&buf, 0xa2, 'i', 'd')
		put_u32_compact(&buf, u32(i))
		append(&buf, 0xa6, 's', 't', 'a', 't', 'u', 's', 0xcc, u8(200 + i % 5))
		append(&buf, 0xa5, 'b', 'y', 't', 'e', 's')
		put_u32_compact(&buf, u32(1024 + i * 17))
		append(&buf, 0xa7, 's', 'e', 'r', 'v', 'i', 'c', 'e', 0xa6, 'a', 'p', 'i', '-', 'g', 'w')
		append(&buf, 0xa2, 't', 's', 0xd6, 0xff)
		t4: [4]u8
		endian.unchecked_put_u32be(t4[:], u32(1_700_000_000 + i))
		append(&buf, ..t4[:])
	}
	return buf[:]
}

@(private = "file")
bytes_checksum :: proc "contextless" (b: []u8) -> u64 {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) / 2]) * 7 + u64(b[len(b) - 1]) + 1
}

@(private = "file")
map_bytes_checksum :: proc "contextless" (b: []u8) -> u64 {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + 1
}

// ---------------------------------------------------------------------------
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	spec: msgpack.Spec,
	opts: msgpack.Options,
}

bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := msgpack.validate(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("msgpack probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + u64(c.spec) + 1
}

parity_validate :: proc(c: ^Validate_Case) -> string {
	err := msgpack.validate(c.src, c.spec, c.opts, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

run_validate_one :: proc(name, fixtures, rel: string, spec: msgpack.Spec, runner: ^tape.Runner = nil) {
	if !bench.selected(name) {
		return
	}
	src := load_msgpack_fixture(fixtures, rel)
	defer delete(src)
	c := Validate_Case{src = src, spec = spec, opts = {runner = runner}}
	bench.run_with(name, len(src), &c, bench_validate, parity_validate)
}

run_validate_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"validate_logs", "validate_logs_par", "validate_logs_compact",
		"validate_twitter", "validate_citm", "validate_canada", "validate_binary_ext",
	) {
		return
	}
	if bench.selected("validate_logs", "validate_logs_par", "validate_logs_compact") {
		src := load_msgpack_fixture(fixtures, "logs.json")
		defer delete(src)
		c_seq := Validate_Case{src = src, spec = .Msgpack}
		bench.run_with("validate_logs", len(src), &c_seq, bench_validate, parity_validate)
		c_par := Validate_Case{src = src, spec = .Msgpack, opts = {runner = runner}}
		bench.run_with("validate_logs_par", len(src), &c_par, bench_validate, parity_validate)
		c_cmp := Validate_Case{src = src, spec = .Compact}
		bench.run_with("validate_logs_compact", len(src), &c_cmp, bench_validate, parity_validate)
	}
	run_validate_one("validate_twitter", fixtures, "corpus/twitter.json", .Msgpack)
	run_validate_one("validate_citm", fixtures, "corpus/citm_catalog.json", .Msgpack)
	run_validate_one("validate_canada", fixtures, "corpus/canada.json", .Msgpack)
	if bench.selected("validate_binary_ext") {
		src := generate_binary_ext()
		defer delete(src)
		c := Validate_Case{src = src, spec = .Compact}
		bench.run_with("validate_binary_ext", len(src), &c, bench_validate, parity_validate)
	}
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build & Read
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: msgpack.Spec,
	opts: msgpack.Options,
}

bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := msgpack.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("msgpack probe: build failed: %v", err)
	}
	defer msgpack.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + doc.root_close + 1
}

parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := msgpack.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer msgpack.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d root_close=%d", len(doc.nodes), len(doc.facts), doc.root_close)
}

Doc_Read_Case :: struct {
	doc:      tape.Document,
	logs_arr: tape.Node_Index,
	src_len:  int,
}

bench_read_logs :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := msgpack.Reader{doc = &c.doc}
	arr_it, p, err := msgpack.children(rd, c.logs_arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("msgpack probe: read_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [512]u8
	entries: u64
	num_sum: u64
	text_len: u64
	for {
		_, elem, ep := msgpack.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		obj_it, op, oerr := msgpack.children(rd, elem, context.allocator)
		if oerr != nil || op != .Found {
			probe_fail("msgpack probe: read_logs obj children failed: p=%v err=%v", op, oerr)
		}
		for {
			k, v, vp := msgpack.next_child(rd, &obj_it)
			if vp != .Found {
				break
			}
			if ks, kok := msgpack.node_text(&c.doc, k, buf[:]); kok {
				text_len += u64(len(ks))
			}
			node := c.doc.nodes[v]
			if node.kind == .Number {
				if num, nok := msgpack.node_number(&c.doc, v); nok {
					if num.kind == .Int {
						num_sum += num.bits
					} else if num.kind == .Float {
						num_sum += u64(i64(transmute(f64)num.bits))
					}
				}
			} else if node.kind == .String {
				if vs, vok := msgpack.node_text(&c.doc, v, buf[:]); vok {
					text_len += u64(len(vs))
				}
			}
		}
		tape.destroy_children(&obj_it)
	}
	return entries * 31 + num_sum * 17 + text_len + 1
}

parity_read_logs :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_read_logs(c))
}

bench_key_logs :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := msgpack.Reader{doc = &c.doc}
	arr_it, p, err := msgpack.children(rd, c.logs_arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("msgpack probe: key_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [128]u8
	entries: u64
	status_sum: u64
	bytes_sum: u64
	id_len: u64
	for {
		_, elem, ep := msgpack.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		if sn, sp := msgpack.member(rd, elem, "status"); sp == .Found {
			if num, ok := msgpack.node_number(&c.doc, sn); ok {
				status_sum += num.bits
			}
		}
		if bn, bp := msgpack.member(rd, elem, "bytes"); bp == .Found {
			if num, ok := msgpack.node_number(&c.doc, bn); ok {
				bytes_sum += num.bits
			}
		}
		if dn, dp := msgpack.member(rd, elem, "duration_ms"); dp == .Found {
			if num, ok := msgpack.node_number(&c.doc, dn); ok {
				bytes_sum += u64(i64(transmute(f64)num.bits))
			}
		}
		if idn, idp := msgpack.member(rd, elem, "id"); idp == .Found {
			if s, ok := msgpack.node_text(&c.doc, idn, buf[:]); ok {
				id_len += u64(len(s))
			}
		}
	}
	return entries * 31 + status_sum * 17 + bytes_sum * 7 + id_len + 1
}

parity_key_logs :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_key_logs(c))
}

run_build_one :: proc(name, fixtures, rel: string, spec: msgpack.Spec, runner: ^tape.Runner = nil) {
	if !bench.selected(name) {
		return
	}
	src := load_msgpack_fixture(fixtures, rel)
	defer delete(src)
	c := Build_Case{src = src, spec = spec, opts = {runner = runner}}
	bench.run_with(name, len(src), &c, bench_build, parity_build)
}

run_build_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"build_logs", "build_logs_par", "build_twitter", "build_citm",
		"build_canada", "build_binary_ext", "read_logs", "key_logs",
	) {
		return
	}
	if bench.selected("build_logs", "build_logs_par", "read_logs", "key_logs") {
		src := load_msgpack_fixture(fixtures, "logs.json")
		defer delete(src)
		c_seq := Build_Case{src = src, spec = .Msgpack}
		bench.run_with("build_logs", len(src), &c_seq, bench_build, parity_build)
		c_par := Build_Case{src = src, spec = .Msgpack, opts = {runner = runner}}
		bench.run_with("build_logs_par", len(src), &c_par, bench_build, parity_build)

		if bench.selected("read_logs", "key_logs") {
			doc, err := msgpack.build(src, .Msgpack, {}, context.allocator)
			if err != nil {
				probe_fail("msgpack probe: build logs for read/key failed: %v", err)
			}
			defer msgpack.destroy(&doc)
			logs_arr, p := msgpack.member(msgpack.Reader{doc = &doc}, msgpack.ROOT, "logs")
			if p != .Found {
				probe_fail("msgpack probe: logs missing root.logs")
			}
			rc := Doc_Read_Case{doc = doc, logs_arr = logs_arr, src_len = len(src)}
			bench.run_with("read_logs", len(src), &rc, bench_read_logs, parity_read_logs)
			bench.run_with("key_logs", len(src), &rc, bench_key_logs, parity_key_logs)
		}
	}
	run_build_one("build_twitter", fixtures, "corpus/twitter.json", .Msgpack)
	run_build_one("build_citm", fixtures, "corpus/citm_catalog.json", .Msgpack)
	run_build_one("build_canada", fixtures, "corpus/canada.json", .Msgpack)
	if bench.selected("build_binary_ext") {
		src := generate_binary_ext()
		defer delete(src)
		c := Build_Case{src = src, spec = .Compact}
		bench.run_with("build_binary_ext", len(src), &c, bench_build, parity_build)
	}
}

// ---------------------------------------------------------------------------
// Group 3: Find & Scan
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:      []u8,
	path:     []tape.Step,
	read:     tape.Read_Options,
	opts:     msgpack.Options,
	expected: tape.Presence,
}

bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := msgpack.find(c.src, c.path, .Msgpack, c.read, c.opts, context.allocator)
	if err != nil || ans.outcome != c.expected {
		probe_fail("msgpack probe: find failed: err=%v outcome=%v want=%v", err, ans.outcome, c.expected)
	}
	return ans.lo * 31 + ans.hi * 17 + u64(ans.outcome) * 7 + u64(ans.kind) + 1
}

parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := msgpack.find(c.src, c.path, .Msgpack, c.read, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	return fmt.tprintf("outcome=%v kind=%v lo=%d hi=%d", ans.outcome, ans.kind, ans.lo, ans.hi)
}

Scan_Case :: struct {
	src:    []u8,
	demand: tape.Demand,
}

bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := msgpack.scan(c.src, &c.demand, .Msgpack, {}, {}, context.allocator)
	if err != nil {
		probe_fail("msgpack probe: scan failed: %v", err)
	}
	defer msgpack.destroy(&doc)
	rd := msgpack.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			node, p, ok := msgpack.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				ans_total += 1
				if k == 0 {
					ans_total += doc.nodes[node].lo & 0xFF
				}
			}
		}
	}
	return u64(len(doc.nodes)) * 31 + ans_total * 17 + 1
}

parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := msgpack.scan(c.src, &c.demand, .Msgpack, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer msgpack.destroy(&doc)
	rd := msgpack.Reader{doc = &doc}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, p, ok := msgpack.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("nodes=%d found=%d", len(doc.nodes), found)
}

run_find_scan_group :: proc(fixtures: string) {
	if !bench.selected(
		"find_twitter_last", "find_logs_neg1",
		"scan_logs_id", "scan_logs_five", "scan_logs_all",
	) {
		return
	}

	if bench.selected("find_twitter_last") {
		tw := load_msgpack_fixture(fixtures, "corpus/twitter.json")
		defer delete(tw)
		p := [3]tape.Step{tape.Name("statuses"), tape.Index(-1), tape.Name("id")}
		c := Find_Case{src = tw, path = p[:], expected = .Found}
		bench.run_with("find_twitter_last", len(tw), &c, bench_find, parity_find)
	}

	if bench.selected("find_logs_neg1", "scan_logs_id", "scan_logs_five", "scan_logs_all") {
		logs := load_msgpack_fixture(fixtures, "logs.json")
		defer delete(logs)

		if bench.selected("find_logs_neg1") {
			p := [3]tape.Step{tape.Name("logs"), tape.Index(-1), tape.Name("id")}
			c := Find_Case{src = logs, path = p[:], expected = .Found}
			bench.run_with("find_logs_neg1", len(logs), &c, bench_find, parity_find)
		}

		run_scan_one :: proc(name: string, src: []u8, paths: [][]tape.Step) {
			if !bench.selected(name) {
				return
			}
			dem, derr := msgpack.demand_of(paths, allocator = context.allocator)
			if derr != nil {
				probe_fail("msgpack probe: demand_of %s failed: %v", name, derr)
			}
			defer msgpack.destroy(&dem)
			c := Scan_Case{src = src, demand = dem}
			bench.run_with(name, len(src), &c, bench_scan, parity_scan)
		}

		p_id := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("id")}
		p_ts := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("ts")}
		p_level := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("level")}
		p_service := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("service")}
		p_status := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("status")}
		p_bytes := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("bytes")}
		p_all := [2]tape.Step{tape.Name("logs"), tape.All{}}

		run_scan_one("scan_logs_id", logs, [][]tape.Step{p_id[:]})
		run_scan_one("scan_logs_five", logs, [][]tape.Step{p_ts[:], p_level[:], p_service[:], p_status[:], p_bytes[:]})
		run_scan_one("scan_logs_all", logs, [][]tape.Step{p_all[:]})
	}
}

// ---------------------------------------------------------------------------
// Group 4: Typed Unmarshal & Marshal
// ---------------------------------------------------------------------------

Logs_Entry :: struct {
	ts:          string `msgpack:"ts"`,
	level:       string `msgpack:"level"`,
	service:     string `msgpack:"service"`,
	msg:         string `msgpack:"msg"`,
	status:      i32    `msgpack:"status"`,
	bytes:       i64    `msgpack:"bytes"`,
	duration_ms: f64    `msgpack:"duration_ms"`,
	id:          string `msgpack:"id"`,
}

Logs_Doc :: struct {
	logs: []Logs_Entry `msgpack:"logs"`,
}

Twitter_Metadata :: struct {
	result_type:       string `msgpack:"result_type"`,
	iso_language_code: string `msgpack:"iso_language_code"`,
}

Twitter_User_Full :: struct {
	id:               i64           `msgpack:"id"`,
	id_str:           string        `msgpack:"id_str"`,
	name:             string        `msgpack:"name"`,
	screen_name:      string        `msgpack:"screen_name"`,
	location:         string        `msgpack:"location"`,
	description:      string        `msgpack:"description"`,
	url:              Maybe(string) `msgpack:"url"`,
	protected:        bool          `msgpack:"protected"`,
	followers_count:  i64           `msgpack:"followers_count"`,
	friends_count:    i64           `msgpack:"friends_count"`,
	listed_count:     i64           `msgpack:"listed_count"`,
	created_at:       string        `msgpack:"created_at"`,
	favourites_count: i64           `msgpack:"favourites_count"`,
	utc_offset:       Maybe(i64)    `msgpack:"utc_offset"`,
	time_zone:        Maybe(string) `msgpack:"time_zone"`,
	geo_enabled:      bool          `msgpack:"geo_enabled"`,
	verified:         bool          `msgpack:"verified"`,
	statuses_count:   i64           `msgpack:"statuses_count"`,
	lang:             string        `msgpack:"lang"`,
}

Twitter_Status :: struct {
	metadata:                Twitter_Metadata  `msgpack:"metadata"`,
	created_at:              string            `msgpack:"created_at"`,
	id:                      i64               `msgpack:"id"`,
	id_str:                  string            `msgpack:"id_str"`,
	text:                    string            `msgpack:"text"`,
	source:                  string            `msgpack:"source"`,
	truncated:               bool              `msgpack:"truncated"`,
	in_reply_to_status_id:   Maybe(i64)        `msgpack:"in_reply_to_status_id"`,
	in_reply_to_user_id:     Maybe(i64)        `msgpack:"in_reply_to_user_id"`,
	in_reply_to_screen_name: Maybe(string)     `msgpack:"in_reply_to_screen_name"`,
	user:                    Twitter_User_Full `msgpack:"user"`,
	retweet_count:           i64               `msgpack:"retweet_count"`,
	favorite_count:          i64               `msgpack:"favorite_count"`,
	favorited:               bool              `msgpack:"favorited"`,
	retweeted:               bool              `msgpack:"retweeted"`,
	lang:                    string            `msgpack:"lang"`,
}

Twitter_Search_Meta :: struct {
	completed_in: f64    `msgpack:"completed_in"`,
	max_id:       i64    `msgpack:"max_id"`,
	max_id_str:   string `msgpack:"max_id_str"`,
	next_results: string `msgpack:"next_results"`,
	query:        string `msgpack:"query"`,
	refresh_url:  string `msgpack:"refresh_url"`,
	count:        i32    `msgpack:"count"`,
	since_id:     i64    `msgpack:"since_id"`,
	since_id_str: string `msgpack:"since_id_str"`,
}

Twitter_Doc :: struct {
	statuses:        []Twitter_Status    `msgpack:"statuses"`,
	search_metadata: Twitter_Search_Meta `msgpack:"search_metadata"`,
}

Citm_Event :: struct {
	description: Maybe(string) `msgpack:"description"`,
	id:          i64           `msgpack:"id"`,
	logo:        Maybe(string) `msgpack:"logo"`,
	name:        string        `msgpack:"name"`,
	subTopicIds: []i64         `msgpack:"subTopicIds"`,
	subjectCode: Maybe(string) `msgpack:"subjectCode"`,
	subtitle:    Maybe(string) `msgpack:"subtitle"`,
	topicIds:    []i64         `msgpack:"topicIds"`,
}

Citm_Price :: struct {
	amount:                i64 `msgpack:"amount"`,
	audienceSubCategoryId: i64 `msgpack:"audienceSubCategoryId"`,
	seatCategoryId:        i64 `msgpack:"seatCategoryId"`,
}

Citm_Area :: struct {
	areaId:   i64   `msgpack:"areaId"`,
	blockIds: []i64 `msgpack:"blockIds"`,
}

Citm_Seat_Category :: struct {
	areas:          []Citm_Area `msgpack:"areas"`,
	seatCategoryId: i64         `msgpack:"seatCategoryId"`,
}

Citm_Performance :: struct {
	eventId:        i64                  `msgpack:"eventId"`,
	id:             i64                  `msgpack:"id"`,
	logo:           Maybe(string)        `msgpack:"logo"`,
	name:           Maybe(string)        `msgpack:"name"`,
	prices:         []Citm_Price         `msgpack:"prices"`,
	seatCategories: []Citm_Seat_Category `msgpack:"seatCategories"`,
	seatMapImage:   Maybe(string)        `msgpack:"seatMapImage"`,
	start:          i64                  `msgpack:"start"`,
	venueCode:      string               `msgpack:"venueCode"`,
}

Citm_Doc :: struct {
	areaNames:                map[string]string     `msgpack:"areaNames"`,
	audienceSubCategoryNames: map[string]string     `msgpack:"audienceSubCategoryNames"`,
	blockNames:               map[string]string     `msgpack:"blockNames"`,
	events:                   map[string]Citm_Event `msgpack:"events"`,
	performances:             []Citm_Performance    `msgpack:"performances"`,
	seatCategoryNames:        map[string]string     `msgpack:"seatCategoryNames"`,
	subTopicNames:            map[string]string     `msgpack:"subTopicNames"`,
	subjectNames:             map[string]string     `msgpack:"subjectNames"`,
	topicNames:               map[string]string     `msgpack:"topicNames"`,
	topicSubTopics:           map[string][]i64      `msgpack:"topicSubTopics"`,
	venueNames:               map[string]string     `msgpack:"venueNames"`,
}

Telemetry_Frame :: struct {
	id:   i64       `msgpack:"id"`,
	ts:   time.Time `msgpack:"ts"`,
	tag:  string    `msgpack:"tag"`,
	rate: f64       `msgpack:"rate"`,
	ok:   bool      `msgpack:"ok"`,
}

Unmarshal_Case :: struct($T: typeid) {
	src:    []u8,
	plan:   ^msgpack.Plan,
	borrow: bool,
	arena:  ^mem.Dynamic_Arena,
	alloc:  runtime.Allocator,
}

unmarshal_tally :: proc(v: ^$T) -> (count, sum: u64) {
	when T == Logs_Doc {
		count = u64(len(v.logs))
		for e in v.logs {
			sum += u64(e.bytes) + u64(e.status) + u64(len(e.id))
		}
	} else when T == Twitter_Doc {
		count = u64(len(v.statuses))
		for st in v.statuses {
			sum += u64(st.id) + u64(st.retweet_count) + u64(len(st.user.screen_name))
		}
	} else when T == Citm_Doc {
		count = u64(len(v.performances)) + u64(len(v.events))
		for perf in v.performances {
			sum += u64(perf.id) + u64(len(perf.prices)) + u64(len(perf.seatCategories))
		}
	}
	return
}

bench_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> u64 {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := msgpack.unmarshal(c.src, &val, .Msgpack, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		probe_fail("msgpack probe: unmarshal failed: %v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return count * 31 + sum * 17 + 1
}

parity_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> string {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := msgpack.unmarshal(c.src, &val, .Msgpack, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("count=%d sum=%d", count, sum)
}

Marshal_Case :: struct($T: typeid) {
	val:       ^T,
	plan:      ^msgpack.Plan,
	opts:      msgpack.Write_Options,
	has_maps:  bool,
	out_bytes: int,
}

bench_marshal :: proc(c: ^Marshal_Case($T)) -> u64 {
	item, err := msgpack.marshal(c.val, .Compact, c.opts, c.plan, context.allocator)
	if err != nil || len(item) == 0 {
		probe_fail("msgpack probe: marshal failed: err=%v len=%d", err, len(item))
	}
	defer delete(item)
	return map_bytes_checksum(item) if c.has_maps else bytes_checksum(item)
}

parity_marshal :: proc(c: ^Marshal_Case($T)) -> string {
	item, err := msgpack.marshal(c.val, .Compact, c.opts, c.plan, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(item)
	if c.has_maps {
		return fmt.tprintf("bytes=%d first=%d", len(item), item[0])
	}
	return fmt.tprintf("bytes=%d chk=%016x", len(item), bytes_checksum(item))
}

run_typed_group :: proc(fixtures: string) {
	if !bench.selected(
		"unmarshal_logs_borrow", "unmarshal_logs_copy",
		"unmarshal_twitter_borrow", "unmarshal_citm_borrow",
		"marshal_logs", "marshal_logs_sort",
		"marshal_twitter", "marshal_citm", "marshal_citm_sort", "marshal_telemetry",
	) {
		return
	}

	if bench.selected("unmarshal_logs_borrow", "unmarshal_logs_copy", "marshal_logs", "marshal_logs_sort") {
		src := load_msgpack_fixture(fixtures, "logs.json")
		defer delete(src)
		plan, perr := msgpack.plan_make(Logs_Doc)
		if perr != nil {
			probe_fail("msgpack probe: plan_make Logs_Doc failed: %v", perr)
		}
		defer msgpack.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_logs_borrow", "unmarshal_logs_copy") {
			c_b := Unmarshal_Case(Logs_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_logs_borrow", len(src), &c_b, bench_unmarshal, parity_unmarshal)
			c_c := Unmarshal_Case(Logs_Doc){src = src, plan = &plan, borrow = false, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_logs_copy", len(src), &c_c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_logs", "marshal_logs_sort") {
			mem.dynamic_arena_reset(&arena)
			val: Logs_Doc
			if uerr := msgpack.unmarshal(src, &val, .Msgpack, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("msgpack probe: unmarshal logs for marshal failed: %v", uerr)
			}
			if bench.selected("marshal_logs") {
				probe_out, merr := msgpack.marshal(&val, .Compact, {}, &plan, context.allocator)
				if merr != nil {
					probe_fail("msgpack probe: marshal_logs setup failed: %v", merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Logs_Doc){val = &val, plan = &plan, opts = {}, out_bytes = nbytes}
				bench.run_with("marshal_logs", nbytes, &mc, bench_marshal, parity_marshal)
			}
			if bench.selected("marshal_logs_sort") {
				probe_out, merr := msgpack.marshal(&val, .Compact, {sort_keys = true}, &plan, context.allocator)
				if merr != nil {
					probe_fail("msgpack probe: marshal_logs_sort setup failed: %v", merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Logs_Doc){val = &val, plan = &plan, opts = {sort_keys = true}, out_bytes = nbytes}
				bench.run_with("marshal_logs_sort", nbytes, &mc, bench_marshal, parity_marshal)
			}
		}
	}

	if bench.selected("unmarshal_twitter_borrow", "marshal_twitter") {
		src := load_msgpack_fixture(fixtures, "corpus/twitter.json")
		defer delete(src)
		plan, perr := msgpack.plan_make(Twitter_Doc)
		if perr != nil {
			probe_fail("msgpack probe: plan_make Twitter_Doc failed: %v", perr)
		}
		defer msgpack.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_twitter_borrow") {
			c := Unmarshal_Case(Twitter_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_twitter_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_twitter") {
			mem.dynamic_arena_reset(&arena)
			val: Twitter_Doc
			if uerr := msgpack.unmarshal(src, &val, .Msgpack, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("msgpack probe: unmarshal twitter for marshal failed: %v", uerr)
			}
			probe_out, merr := msgpack.marshal(&val, .Compact, {}, &plan, context.allocator)
			if merr != nil {
				probe_fail("msgpack probe: marshal_twitter setup failed: %v", merr)
			}
			nbytes := len(probe_out)
			delete(probe_out)
			mc := Marshal_Case(Twitter_Doc){val = &val, plan = &plan, opts = {}, out_bytes = nbytes}
			bench.run_with("marshal_twitter", nbytes, &mc, bench_marshal, parity_marshal)
		}
	}

	if bench.selected("unmarshal_citm_borrow", "marshal_citm", "marshal_citm_sort") {
		src := load_msgpack_fixture(fixtures, "corpus/citm_catalog.json")
		defer delete(src)
		plan, perr := msgpack.plan_make(Citm_Doc)
		if perr != nil {
			probe_fail("msgpack probe: plan_make Citm_Doc failed: %v", perr)
		}
		defer msgpack.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_citm_borrow") {
			c := Unmarshal_Case(Citm_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_citm_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_citm", "marshal_citm_sort") {
			mem.dynamic_arena_reset(&arena)
			val: Citm_Doc
			if uerr := msgpack.unmarshal(src, &val, .Msgpack, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("msgpack probe: unmarshal citm for marshal failed: %v", uerr)
			}
			if bench.selected("marshal_citm") {
				probe_out, merr := msgpack.marshal(&val, .Compact, {}, &plan, context.allocator)
				if merr != nil {
					probe_fail("msgpack probe: marshal_citm setup failed: %v", merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Citm_Doc){val = &val, plan = &plan, opts = {}, has_maps = true, out_bytes = nbytes}
				bench.run_with("marshal_citm", nbytes, &mc, bench_marshal, parity_marshal)
			}
			if bench.selected("marshal_citm_sort") {
				probe_out, merr := msgpack.marshal(&val, .Compact, {sort_keys = true}, &plan, context.allocator)
				if merr != nil {
					probe_fail("msgpack probe: marshal_citm_sort setup failed: %v", merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Citm_Doc){val = &val, plan = &plan, opts = {sort_keys = true}, has_maps = false, out_bytes = nbytes}
				bench.run_with("marshal_citm_sort", nbytes, &mc, bench_marshal, parity_marshal)
			}
		}
	}

	if bench.selected("marshal_telemetry") {
		COUNT :: 4096
		frames := make([]Telemetry_Frame, COUNT)
		defer delete(frames)
		for i in 0 ..< COUNT {
			frames[i] = Telemetry_Frame {
				id   = i64(i * 17 - 100),
				ts   = time.unix(1_700_000_000 + i64(i), i64((i * 1000) % 1_000_000_000)),
				tag  = "edge-telemetry-frame",
				rate = f64(i) * 0.25 + 1.5,
				ok   = i % 3 != 0,
			}
		}
		plan, perr := msgpack.plan_make([]Telemetry_Frame)
		if perr != nil {
			probe_fail("msgpack probe: plan_make []Telemetry_Frame failed: %v", perr)
		}
		defer msgpack.plan_destroy(&plan)
		probe_out, merr := msgpack.marshal(&frames, .Compact, {}, &plan, context.allocator)
		if merr != nil {
			probe_fail("msgpack probe: marshal_telemetry setup failed: %v", merr)
		}
		nbytes := len(probe_out)
		delete(probe_out)
		mc := Marshal_Case([]Telemetry_Frame){val = &frames, plan = &plan, opts = {}, out_bytes = nbytes}
		bench.run_with("marshal_telemetry", nbytes, &mc, bench_marshal, parity_marshal)
	}
}

// ---------------------------------------------------------------------------
// Group 5: Document Write
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	spec: msgpack.Spec,
	opts: msgpack.Write_Options,
}

bench_write :: proc(c: ^Write_Case) -> u64 {
	item, _, err := msgpack.write(c.doc, c.spec, c.opts, context.allocator)
	if err != nil || len(item) == 0 {
		probe_fail("msgpack probe: write failed: err=%v len=%d", err, len(item))
	}
	defer delete(item)
	return bytes_checksum(item)
}

parity_write :: proc(c: ^Write_Case) -> string {
	item, _, err := msgpack.write(c.doc, c.spec, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(item)
	return fmt.tprintf("bytes=%d chk=%016x", len(item), bytes_checksum(item))
}

run_write_from_json :: proc(name, fixtures, rel: string, spec: msgpack.Spec, opts: msgpack.Write_Options) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	doc, berr := json.build(src, .Json, {}, context.allocator)
	if berr != nil {
		probe_fail("msgpack probe: json.build %s for write failed: %v", rel, berr)
	}
	defer json.destroy(&doc)

	probe_out, _, werr := msgpack.write(&doc, spec, opts, context.allocator)
	if werr != nil {
		probe_fail("msgpack probe: write %s setup failed: %v", name, werr)
	}
	nbytes := len(probe_out)
	delete(probe_out)

	c := Write_Case{doc = &doc, spec = spec, opts = opts}
	bench.run_with(name, nbytes, &c, bench_write, parity_write)
}

run_write_group :: proc(fixtures: string) {
	if !bench.selected(
		"write_logs_verbatim", "write_logs_compact", "write_logs_sort",
		"write_twitter_compact", "write_citm_compact", "write_canada_compact",
		"write_binary_ext_compact",
	) {
		return
	}
	if bench.selected("write_logs_verbatim") {
		src := load_msgpack_fixture(fixtures, "logs.json")
		defer delete(src)
		doc, berr := msgpack.build(src, .Compact, {}, context.allocator)
		if berr != nil {
			probe_fail("msgpack probe: build logs for verbatim write failed: %v", berr)
		}
		defer msgpack.destroy(&doc)
		c := Write_Case{doc = &doc, spec = .Compact}
		bench.run_with("write_logs_verbatim", len(src), &c, bench_write, parity_write)
	}
	run_write_from_json("write_logs_compact", fixtures, "logs.json", .Compact, {})
	run_write_from_json("write_logs_sort", fixtures, "logs.json", .Compact, {sort_keys = true})
	run_write_from_json("write_twitter_compact", fixtures, "corpus/twitter.json", .Compact, {})
	run_write_from_json("write_citm_compact", fixtures, "corpus/citm_catalog.json", .Compact, {})
	run_write_from_json("write_canada_compact", fixtures, "corpus/canada.json", .Compact, {})
	if bench.selected("write_binary_ext_compact") {
		src := generate_binary_ext()
		defer delete(src)
		doc, berr := msgpack.build(src, .Msgpack, {}, context.allocator)
		if berr != nil {
			probe_fail("msgpack probe: build binary_ext for write failed: %v", berr)
		}
		defer msgpack.destroy(&doc)
		c := Write_Case{doc = &doc, spec = .Compact}
		bench.run_with("write_binary_ext_compact", len(src), &c, bench_write, parity_write)
	}
}

// ---------------------------------------------------------------------------
// Group 6: Edit / Splice
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	ov:   ^msgpack.Overlay,
	spec: msgpack.Spec,
}

bench_edit_commit :: proc(c: ^Edit_Case) -> u64 {
	res, err := msgpack.commit(c.ov, c.spec, {}, context.allocator)
	if err != nil || len(res.bytes) == 0 {
		probe_fail("msgpack probe: edit commit failed: err=%v len=%d", err, len(res.bytes))
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes) * 31 + u64(len(res.splices)) + 1
}

parity_edit_commit :: proc(c: ^Edit_Case) -> string {
	res, err := msgpack.commit(c.ov, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d splices=%d chk=%016x", len(res.bytes), len(res.splices), bytes_checksum(res.bytes))
}

bench_edit_splice :: proc(c: ^Edit_Case) -> u64 {
	doc, res, err := msgpack.commit_document(c.ov, c.spec, {}, context.allocator)
	if err != nil || len(doc.nodes) == 0 || len(res.bytes) == 0 {
		probe_fail("msgpack probe: edit splice failed: err=%v nodes=%d bytes=%d", err, len(doc.nodes), len(res.bytes))
	}
	defer msgpack.destroy(&doc)
	defer edit.destroy_commit_result(&res)
	return u64(len(doc.nodes)) * 31 + bytes_checksum(res.bytes) * 17 + doc.root_close + 1
}

parity_edit_splice :: proc(c: ^Edit_Case) -> string {
	doc, res, err := msgpack.commit_document(c.ov, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer msgpack.destroy(&doc)
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d nodes=%d root_close=%d", len(res.bytes), len(doc.nodes), doc.root_close)
}

setup_logs_overlay :: proc(ov: ^msgpack.Overlay, doc: ^tape.Document) {
	if ierr := msgpack.edit_init(ov, doc, context.allocator); ierr != nil {
		probe_fail("msgpack probe: edit_init failed: %v", ierr)
	}
	arr, p := msgpack.member(msgpack.Reader{doc = doc}, msgpack.ROOT, "logs")
	if p != .Found {
		probe_fail("msgpack probe: logs overlay missing root.logs")
	}
	n_elems, lp, lerr := msgpack.length(msgpack.Reader{doc = doc}, arr, context.allocator)
	if lerr != nil || lp != .Found || n_elems <= 0 {
		probe_fail("msgpack probe: logs overlay empty logs array: p=%v err=%v", lp, lerr)
	}
	stride := max(n_elems / EDIT_STEPS, 1)
	for i in 0 ..< EDIT_STEPS {
		idx := min(i * stride, n_elems - 1)
		if _, e1 := edit.set_path(ov, {tape.Name("logs"), tape.Index(idx), tape.Name("status")}, edit.val_int(201)); e1 != nil {
			probe_fail("msgpack probe: edit set status failed: %v", e1)
		}
		if _, e2 := edit.set_path(ov, {tape.Name("logs"), tape.Index(idx), tape.Name("service")}, edit.val_string("edge-gw")); e2 != nil {
			probe_fail("msgpack probe: edit set service failed: %v", e2)
		}
	}
}

run_edit_group :: proc(fixtures: string) {
	if !bench.selected("edit_commit_logs", "edit_splice_logs", "edit_commit_twitter") {
		return
	}

	if bench.selected("edit_commit_logs", "edit_splice_logs") {
		src := load_msgpack_fixture(fixtures, "logs.json")
		defer delete(src)
		doc, berr := msgpack.build(src, .Compact, {}, context.allocator)
		if berr != nil {
			probe_fail("msgpack probe: build logs for edit failed: %v", berr)
		}
		defer msgpack.destroy(&doc)

		ov: msgpack.Overlay
		setup_logs_overlay(&ov, &doc)
		defer msgpack.edit_destroy(&ov)

		c := Edit_Case{ov = &ov, spec = .Compact}
		bench.run_with("edit_commit_logs", len(src), &c, bench_edit_commit, parity_edit_commit)
		bench.run_with("edit_splice_logs", len(src), &c, bench_edit_splice, parity_edit_splice)
	}

	if bench.selected("edit_commit_twitter") {
		src := load_msgpack_fixture(fixtures, "corpus/twitter.json")
		defer delete(src)
		doc, berr := msgpack.build(src, .Compact, {}, context.allocator)
		if berr != nil {
			probe_fail("msgpack probe: build twitter for edit failed: %v", berr)
		}
		defer msgpack.destroy(&doc)

		ov: msgpack.Overlay
		if ierr := msgpack.edit_init(&ov, &doc, context.allocator); ierr != nil {
			probe_fail("msgpack probe: edit_init twitter failed: %v", ierr)
		}
		defer msgpack.edit_destroy(&ov)

		for i in 0 ..< 10 {
			idx := i * 10
			if _, e1 := edit.set_path(&ov, {tape.Name("statuses"), tape.Index(idx), tape.Name("retweet_count")}, edit.val_int(i64(100 + i))); e1 != nil {
				probe_fail("msgpack probe: edit twitter retweet_count failed: %v", e1)
			}
			if _, e2 := edit.set_path(&ov, {tape.Name("statuses"), tape.Index(idx), tape.Name("favorite_count")}, edit.val_int(i64(50 + i))); e2 != nil {
				probe_fail("msgpack probe: edit twitter favorite_count failed: %v", e2)
			}
		}
		c := Edit_Case{ov = &ov, spec = .Compact}
		bench.run_with("edit_commit_twitter", len(src), &c, bench_edit_commit, parity_edit_commit)
	}
}

// ---------------------------------------------------------------------------
// Group 7: Records (Concatenated Stream)
// ---------------------------------------------------------------------------

Records_Check_Case :: struct {
	src: []u8,
}

bench_records_check :: proc(c: ^Records_Check_Case) -> u64 {
	r := msgpack.records_open(c.src, .Concatenated, .Compact)
	defer tape.destroy_records(&r)
	bad_buf: [RECORD_BATCH]tape.Record
	bad_total: u64
	for {
		n := msgpack.records_validate(&r, bad_buf[:], context.allocator)
		bad_total += u64(n)
		if n < len(bad_buf) {
			break
		}
	}
	if r.err != nil || bad_total != 0 || r.index == 0 {
		probe_fail("msgpack probe: records_check failed: err=%v bad=%d count=%d", r.err, bad_total, r.index)
	}
	return r.index * 31 + bad_total + 1
}

parity_records_check :: proc(c: ^Records_Check_Case) -> string {
	r := msgpack.records_open(c.src, .Concatenated, .Compact)
	defer tape.destroy_records(&r)
	bad_buf: [RECORD_BATCH]tape.Record
	bad_total: u64
	for {
		n := msgpack.records_validate(&r, bad_buf[:], context.allocator)
		bad_total += u64(n)
		if n < len(bad_buf) {
			break
		}
	}
	return fmt.tprintf("records=%d bad=%d err=%v", r.index, bad_total, r.err)
}

Records_Scan_Case :: struct {
	src:    []u8,
	demand: tape.Demand,
}

bench_records_scan :: proc(c: ^Records_Scan_Case) -> u64 {
	r := msgpack.records_open(c.src, .Concatenated, .Compact)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := msgpack.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			if recs[i].err != nil {
				probe_fail("msgpack probe: records_scan record err=%v", recs[i].err)
			}
			total_recs += 1
			total_nodes += u64(len(docs[i].nodes))
			msgpack.destroy(&docs[i])
		}
		if n < len(recs) {
			break
		}
	}
	if r.err != nil || total_recs == 0 {
		probe_fail("msgpack probe: records_scan failed: err=%v recs=%d", r.err, total_recs)
	}
	return total_recs * 31 + total_nodes * 17 + 1
}

parity_records_scan :: proc(c: ^Records_Scan_Case) -> string {
	r := msgpack.records_open(c.src, .Concatenated, .Compact)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := msgpack.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			total_recs += 1
			total_nodes += u64(len(docs[i].nodes))
			msgpack.destroy(&docs[i])
		}
		if n < len(recs) {
			break
		}
	}
	return fmt.tprintf("records=%d nodes=%d err=%v", total_recs, total_nodes, r.err)
}

run_records_group :: proc() {
	if !bench.selected("records_check_concat", "records_scan_concat") {
		return
	}
	src := generate_concat_records()
	defer delete(src)

	if bench.selected("records_check_concat") {
		c := Records_Check_Case{src = src}
		bench.run_with("records_check_concat", len(src), &c, bench_records_check, parity_records_check)
	}
	if bench.selected("records_scan_concat") {
		p_id := [1]tape.Step{tape.Name("id")}
		p_status := [1]tape.Step{tape.Name("status")}
		p_bytes := [1]tape.Step{tape.Name("bytes")}
		dem, derr := msgpack.demand_of([][]tape.Step{p_id[:], p_status[:], p_bytes[:]}, allocator = context.allocator)
		if derr != nil {
			probe_fail("msgpack probe: demand_of records_scan_concat failed: %v", derr)
		}
		defer msgpack.destroy(&dem)
		c := Records_Scan_Case{src = src, demand = dem}
		bench.run_with("records_scan_concat", len(src), &c, bench_records_scan, parity_records_scan)
	}
}

// ---------------------------------------------------------------------------
// Group 8: Schema Check Stream
// ---------------------------------------------------------------------------

Schema_Stream_Case :: struct {
	src:  []u8,
	plan: ^check.Plan,
}

bench_check_stream :: proc(c: ^Schema_Stream_Case) -> u64 {
	res := msgpack.check(c.src, c.plan, .Msgpack, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid {
		probe_fail("msgpack probe: check_stream failed: err=%v", res.err)
	}
	return u64(len(c.src)) * 31 + 1
}

parity_check_stream :: proc(c: ^Schema_Stream_Case) -> string {
	res := msgpack.check(c.src, c.plan, .Msgpack, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	return fmt.tprintf("valid=%v bytes=%d", res.valid, len(c.src))
}

run_check_stream_one :: proc(name, fixtures, schema_rel, inst_rel: string) {
	if !bench.selected(name) {
		return
	}
	schema_src := read_fixture(fixtures, schema_rel)
	defer delete(schema_src)
	sdoc, berr := json.build(schema_src, .Json, {}, context.allocator)
	if berr != nil {
		probe_fail("msgpack probe: build schema %s failed: %v", schema_rel, berr)
	}
	defer json.destroy(&sdoc)

	comp, serr := schema.compile_document(&sdoc, tape.ROOT, {}, context.allocator)
	if serr.kind != .None {
		probe_fail("msgpack probe: compile schema %s failed: %v %s", schema_rel, serr.kind, serr.message)
	}
	defer schema.destroy(comp)

	inst_src := load_msgpack_fixture(fixtures, inst_rel)
	defer delete(inst_src)

	c := Schema_Stream_Case{src = inst_src, plan = &comp.plan}
	bench.run_with(name, len(inst_src), &c, bench_check_stream, parity_check_stream)
}

run_check_stream_group :: proc(fixtures: string) {
	if !bench.selected("check_stream_logs", "check_stream_twitter", "check_stream_citm") {
		return
	}
	run_check_stream_one("check_stream_logs", fixtures, "schema/logs.document.schema.json", "schema/logs.json")
	run_check_stream_one("check_stream_twitter", fixtures, "schema/twitter.schema.json", "schema/twitter.json")
	run_check_stream_one("check_stream_citm", fixtures, "schema/citm.schema.json", "schema/citm.json")
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	pool: host.Pool
	runner: ^tape.Runner
	if bench.selected("validate_logs_par", "build_logs_par") {
		if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
			probe_fail("msgpack probe: pool_init failed: %v", perr)
		}
		runner = &pool.runner
	}
	defer if runner != nil {
		host.pool_destroy(&pool)
	}

	run_validate_group(fixtures, runner)
	run_build_group(fixtures, runner)
	run_find_scan_group(fixtures)
	run_typed_group(fixtures)
	run_write_group(fixtures)
	run_edit_group(fixtures)
	run_records_group()
	run_check_stream_group(fixtures)
}
