package json_probe

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// Root JSON benchmark probe covering validate, DOM build/read, find/scan, typed unmarshal/marshal,
// document write, byte-preserving edit/splice, NDJSON records, streaming schema check, and streaming model load/dump.
//
// Each group and fixture is guarded by `bench.selected(...)` so `--only` loads only the fixtures its cases need,
// and frees each group's memory before moving to the next.

PAR_THREADS :: 6
ARENA_BLOCK :: 1 << 20
MODEL_FILE_BYTES :: 2 << 20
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
		probe_fail("json probe: cannot read %s: %v", path, err)
	}
	return data
}

@(private = "file")
read_ndjson_prefix :: proc(fixtures, rel: string, max_bytes: int) -> (buf: []u8, lines: [][]u8, used_bytes: int) {
	path := fmt.tprintf("%s/%s", fixtures, rel)
	f, oerr := os.open(path)
	if oerr != nil {
		probe_fail("json probe: cannot open %s: %v", path, oerr)
	}
	defer os.close(f)

	raw := make([]u8, max_bytes)
	n, rerr := os.read(f, raw)
	if rerr != nil && rerr != .EOF {
		delete(raw)
		probe_fail("json probe: cannot read %s: %v", path, rerr)
	}
	end := n
	if n == max_bytes {
		for end > 0 && raw[end - 1] != '\n' {
			end -= 1
		}
		if end == 0 {
			delete(raw)
			probe_fail("json probe: no whole line in first %d bytes of %s", max_bytes, path)
		}
	}
	text := string(raw[:end])
	out := make([dynamic][]u8)
	for line in strings.split_lines_iterator(&text) {
		if len(line) > 0 {
			append(&out, transmute([]u8)line)
		}
	}
	return raw, out[:], end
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
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) - 1]) + 1
}

// ---------------------------------------------------------------------------
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	spec: json.Spec,
	opts: json.Options,
}

bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := json.validate(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("json probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + u64(c.spec) + 1
}

parity_validate :: proc(c: ^Validate_Case) -> string {
	err := json.validate(c.src, c.spec, c.opts, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

run_validate_one :: proc(name, fixtures, rel: string, spec: json.Spec, runner: ^tape.Runner = nil) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	c := Validate_Case{src = src, spec = spec, opts = {runner = runner}}
	bench.run_with(name, len(src), &c, bench_validate, parity_validate)
}

run_validate_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"validate_logs", "validate_logs_par", "validate_citm", "validate_canada",
		"validate_pretty", "validate_escape", "validate_utf8", "validate_longtext",
		"validate_jsonc", "validate_json5",
	) {
		return
	}
	if bench.selected("validate_logs", "validate_logs_par") {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		c_seq := Validate_Case{src = src, spec = .Json}
		bench.run_with("validate_logs", len(src), &c_seq, bench_validate, parity_validate)
		c_par := Validate_Case{src = src, spec = .Json, opts = {runner = runner}}
		bench.run_with("validate_logs_par", len(src), &c_par, bench_validate, parity_validate)
	}
	run_validate_one("validate_citm", fixtures, "corpus/citm_catalog.json", .Json)
	run_validate_one("validate_canada", fixtures, "corpus/canada.json", .Json)
	run_validate_one("validate_pretty", fixtures, "pretty.json", .Json)
	run_validate_one("validate_escape", fixtures, "escape.json", .Json)
	run_validate_one("validate_utf8", fixtures, "utf8.json", .Json)
	run_validate_one("validate_longtext", fixtures, "longtext.json", .Json)
	run_validate_one("validate_jsonc", fixtures, "logs.jsonc", .Jsonc)
	run_validate_one("validate_json5", fixtures, "logs.json5", .Json5)
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build & Read
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: json.Spec,
	opts: json.Options,
}

bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := json.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("json probe: build failed: %v", err)
	}
	defer json.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + doc.root_close + 1
}

parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := json.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer json.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d root_close=%d", len(doc.nodes), len(doc.facts), doc.root_close)
}

Doc_Read_Case :: struct {
	doc:      tape.Document,
	logs_arr: tape.Node_Index,
	src_len:  int,
}

bench_read_logs :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := json.Reader{doc = &c.doc}
	arr_it, p, err := json.children(rd, c.logs_arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("json probe: read_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [512]u8
	entries: u64
	num_sum: u64
	text_len: u64
	for {
		_, elem, ep := json.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		obj_it, op, oerr := json.children(rd, elem, context.allocator)
		if oerr != nil || op != .Found {
			probe_fail("json probe: read_logs obj children failed: p=%v err=%v", op, oerr)
		}
		for {
			k, v, vp := json.next_child(rd, &obj_it)
			if vp != .Found {
				break
			}
			if ks, kok := json.node_text(&c.doc, k, buf[:]); kok {
				text_len += u64(len(ks))
			}
			node := c.doc.nodes[v]
			if node.kind == .Number {
				if num, nok := json.node_number(&c.doc, v); nok {
					if num.kind == .Int {
						num_sum += num.bits
					} else if num.kind == .Float {
						num_sum += u64(i64(transmute(f64)num.bits))
					}
				}
			} else if node.kind == .String {
				if vs, vok := json.node_text(&c.doc, v, buf[:]); vok {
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
	rd := json.Reader{doc = &c.doc}
	arr_it, p, err := json.children(rd, c.logs_arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("json probe: key_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [128]u8
	entries: u64
	status_sum: u64
	bytes_sum: u64
	id_len: u64
	for {
		_, elem, ep := json.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		if sn, sp := json.member(rd, elem, "status"); sp == .Found {
			if num, ok := json.node_number(&c.doc, sn); ok {
				status_sum += num.bits
			}
		}
		if bn, bp := json.member(rd, elem, "bytes"); bp == .Found {
			if num, ok := json.node_number(&c.doc, bn); ok {
				bytes_sum += num.bits
			}
		}
		if dn, dp := json.member(rd, elem, "duration_ms"); dp == .Found {
			if num, ok := json.node_number(&c.doc, dn); ok {
				bytes_sum += u64(i64(transmute(f64)num.bits))
			}
		}
		if idn, idp := json.member(rd, elem, "id"); idp == .Found {
			if s, ok := json.node_text(&c.doc, idn, buf[:]); ok {
				id_len += u64(len(s))
			}
		}
	}
	return entries * 31 + status_sum * 17 + bytes_sum * 7 + id_len + 1
}

parity_key_logs :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_key_logs(c))
}

run_build_one :: proc(name, fixtures, rel: string, spec: json.Spec, runner: ^tape.Runner = nil) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	c := Build_Case{src = src, spec = spec, opts = {runner = runner}}
	bench.run_with(name, len(src), &c, bench_build, parity_build)
}

run_build_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"build_logs", "build_logs_par", "build_citm", "build_canada",
		"build_pretty", "build_escape", "build_jsonc", "build_json5",
		"read_logs", "key_logs",
	) {
		return
	}
	if bench.selected("build_logs", "build_logs_par", "read_logs", "key_logs") {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		c_seq := Build_Case{src = src, spec = .Json}
		bench.run_with("build_logs", len(src), &c_seq, bench_build, parity_build)
		c_par := Build_Case{src = src, spec = .Json, opts = {runner = runner}}
		bench.run_with("build_logs_par", len(src), &c_par, bench_build, parity_build)

		if bench.selected("read_logs", "key_logs") {
			doc, err := json.build(src, .Json, {}, context.allocator)
			if err != nil {
				probe_fail("json probe: build logs for read/key failed: %v", err)
			}
			defer json.destroy(&doc)
			logs_arr, p := json.member(json.Reader{doc = &doc}, json.ROOT, "logs")
			if p != .Found {
				probe_fail("json probe: logs.json missing root.logs")
			}
			rc := Doc_Read_Case{doc = doc, logs_arr = logs_arr, src_len = len(src)}
			bench.run_with("read_logs", len(src), &rc, bench_read_logs, parity_read_logs)
			bench.run_with("key_logs", len(src), &rc, bench_key_logs, parity_key_logs)
		}
	}
	run_build_one("build_citm", fixtures, "corpus/citm_catalog.json", .Json)
	run_build_one("build_canada", fixtures, "corpus/canada.json", .Json)
	run_build_one("build_pretty", fixtures, "pretty.json", .Json)
	run_build_one("build_escape", fixtures, "escape.json", .Json)
	run_build_one("build_jsonc", fixtures, "logs.jsonc", .Jsonc)
	run_build_one("build_json5", fixtures, "logs.json5", .Json5)
}

// ---------------------------------------------------------------------------
// Group 3: Find / Scan / Get-One-Field
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:      []u8,
	path:     []tape.Step,
	read:     tape.Read_Options,
	opts:     json.Options,
	expected: tape.Presence,
}

bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := json.find(c.src, c.path, .Json, c.read, c.opts, context.allocator)
	if err != nil || ans.outcome != c.expected {
		probe_fail("json probe: find failed: err=%v outcome=%v want=%v", err, ans.outcome, c.expected)
	}
	return ans.lo * 31 + ans.hi * 17 + u64(ans.outcome) * 7 + u64(ans.kind) + 1
}

parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := json.find(c.src, c.path, .Json, c.read, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	val := string(c.src[ans.lo:ans.hi]) if ans.outcome == .Found else ""
	return fmt.tprintf("outcome=%v kind=%v val=%s", ans.outcome, ans.kind, val)
}

Scan_Case :: struct {
	src:    []u8,
	demand: tape.Demand,
}

bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := json.scan(c.src, &c.demand, .Json, {}, {}, context.allocator)
	if err != nil {
		probe_fail("json probe: scan failed: %v", err)
	}
	defer json.destroy(&doc)
	rd := json.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			node, p, ok := json.answer(rd, pi, k)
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
	doc, err := json.scan(c.src, &c.demand, .Json, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer json.destroy(&doc)
	rd := json.Reader{doc = &doc}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, p, ok := json.answer(rd, pi, k)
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

Query_Case :: struct {
	doc:    tape.Document,
	demand: tape.Demand,
}

bench_query :: proc(c: ^Query_Case) -> u64 {
	res, err := json.query({&c.doc, nil}, &c.demand, {}, context.allocator)
	if err != nil {
		probe_fail("json probe: query failed: %v", err)
	}
	defer json.destroy(&res)
	rd := json.Reader{doc = &res}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(res.partial.starts[pi + 1] - res.partial.starts[pi])
		ans_total += u64(cnt)
		if cnt > 0 {
			n0, p0, _ := json.answer(rd, pi, 0)
			nl, pl, _ := json.answer(rd, pi, cnt - 1)
			ans_total += u64(n0) + u64(p0) + u64(nl) + u64(pl)
		}
	}
	return ans_total * 17 + 1
}

parity_query :: proc(c: ^Query_Case) -> string {
	res, err := json.query({&c.doc, nil}, &c.demand, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer json.destroy(&res)
	rd := json.Reader{doc = &res}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, p, ok := json.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("found=%d", found)
}

run_find_scan_group :: proc(fixtures: string) {
	if !bench.selected(
		"find_early", "find_middle", "find_late", "find_absent",
		"find_early_stop", "find_middle_stop", "find_late_stop",
		"find_twitter_last",
		"scan_logs_id", "scan_logs_neg1", "scan_logs_five", "scan_logs_all", "scan_logs_all_all",
		"query_logs_id", "query_logs_all_all", "query_logs_five",
	) {
		return
	}

	if bench.selected(
		"find_early", "find_middle", "find_late", "find_absent",
		"find_early_stop", "find_middle_stop", "find_late_stop",
	) {
		wide := read_fixture(fixtures, "wide.json")
		defer delete(wide)

		early_p := [1]tape.Step{tape.Name("field000005")}
		mid_p := [1]tape.Step{tape.Name("field171329")}
		late_p := [1]tape.Step{tape.Name("field342650")}
		absent_p := [1]tape.Step{tape.Name("field_missing")}

		c_early := Find_Case{src = wide, path = early_p[:], expected = .Found}
		c_mid := Find_Case{src = wide, path = mid_p[:], expected = .Found}
		c_late := Find_Case{src = wide, path = late_p[:], expected = .Found}
		c_absent := Find_Case{src = wide, path = absent_p[:], expected = .Missing}
		c_early_s := Find_Case{src = wide, path = early_p[:], read = {stop_early = true}, opts = {dups = .First}, expected = .Found}
		c_mid_s := Find_Case{src = wide, path = mid_p[:], read = {stop_early = true}, opts = {dups = .First}, expected = .Found}
		c_late_s := Find_Case{src = wide, path = late_p[:], read = {stop_early = true}, opts = {dups = .First}, expected = .Found}

		bench.run_with("find_early", len(wide), &c_early, bench_find, parity_find)
		bench.run_with("find_middle", len(wide), &c_mid, bench_find, parity_find)
		bench.run_with("find_late", len(wide), &c_late, bench_find, parity_find)
		bench.run_with("find_absent", len(wide), &c_absent, bench_find, parity_find)
		bench.run_with("find_early_stop", len(wide), &c_early_s, bench_find, parity_find)
		bench.run_with("find_middle_stop", len(wide), &c_mid_s, bench_find, parity_find)
		bench.run_with("find_late_stop", len(wide), &c_late_s, bench_find, parity_find)
	}

	if bench.selected("find_twitter_last") {
		tw := read_fixture(fixtures, "corpus/twitter.json")
		defer delete(tw)
		p := [3]tape.Step{tape.Name("statuses"), tape.Index(-1), tape.Name("id")}
		c := Find_Case{src = tw, path = p[:], expected = .Found}
		bench.run_with("find_twitter_last", len(tw), &c, bench_find, parity_find)
	}

	if bench.selected(
		"scan_logs_id", "scan_logs_neg1", "scan_logs_five", "scan_logs_all", "scan_logs_all_all",
		"query_logs_id", "query_logs_all_all", "query_logs_five",
	) {
		logs := read_fixture(fixtures, "logs.json")
		defer delete(logs)

		run_scan_one :: proc(name: string, src: []u8, paths: [][]tape.Step) {
			if !bench.selected(name) {
				return
			}
			dem, derr := json.demand_of(paths, allocator = context.allocator)
			if derr != nil {
				probe_fail("json probe: demand_of %s failed: %v", name, derr)
			}
			defer json.destroy(&dem)
			c := Scan_Case{src = src, demand = dem}
			bench.run_with(name, len(src), &c, bench_scan, parity_scan)
		}

		p_id := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("id")}
		p_neg1 := [3]tape.Step{tape.Name("logs"), tape.Index(-1), tape.Name("id")}
		p_ts := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("ts")}
		p_level := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("level")}
		p_service := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("service")}
		p_status := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("status")}
		p_bytes := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("bytes")}
		p_all := [2]tape.Step{tape.Name("logs"), tape.All{}}
		p_all_all := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.All{}}

		run_scan_one("scan_logs_id", logs, [][]tape.Step{p_id[:]})
		run_scan_one("scan_logs_neg1", logs, [][]tape.Step{p_neg1[:]})
		run_scan_one("scan_logs_five", logs, [][]tape.Step{p_ts[:], p_level[:], p_service[:], p_status[:], p_bytes[:]})
		run_scan_one("scan_logs_all", logs, [][]tape.Step{p_all[:]})
		run_scan_one("scan_logs_all_all", logs, [][]tape.Step{p_all_all[:]})

		if bench.selected("query_logs_id", "query_logs_all_all", "query_logs_five") {
			doc, berr := json.build(logs, .Json, {}, context.allocator)
			if berr != nil {
				probe_fail("json probe: build logs for query failed: %v", berr)
			}
			defer json.destroy(&doc)

			run_query_one :: proc(name: string, doc: tape.Document, src_len: int, paths: [][]tape.Step) {
				if !bench.selected(name) {
					return
				}
				dem, derr := json.demand_of(paths, allocator = context.allocator)
				if derr != nil {
					probe_fail("json probe: demand_of %s failed: %v", name, derr)
				}
				defer json.destroy(&dem)
				c := Query_Case{doc = doc, demand = dem}
				bench.run_with(name, src_len, &c, bench_query, parity_query)
			}

			run_query_one("query_logs_id", doc, len(logs), [][]tape.Step{p_id[:]})
			run_query_one("query_logs_all_all", doc, len(logs), [][]tape.Step{p_all_all[:]})
			run_query_one("query_logs_five", doc, len(logs), [][]tape.Step{p_ts[:], p_level[:], p_service[:], p_status[:], p_bytes[:]})
		}
	}
}

// ---------------------------------------------------------------------------
// Group 4: Typed Unmarshal & Marshal
// ---------------------------------------------------------------------------

Logs_Entry :: struct {
	ts:          string `json:"ts"`,
	level:       string `json:"level"`,
	service:     string `json:"service"`,
	msg:         string `json:"msg"`,
	status:      i32    `json:"status"`,
	bytes:       i64    `json:"bytes"`,
	duration_ms: f64    `json:"duration_ms"`,
	id:          string `json:"id"`,
}

Logs_Doc :: struct {
	logs: []Logs_Entry `json:"logs"`,
}

Twitter_Metadata :: struct {
	result_type:       string `json:"result_type"`,
	iso_language_code: string `json:"iso_language_code"`,
}

Twitter_User_Full :: struct {
	id:               i64           `json:"id"`,
	id_str:           string        `json:"id_str"`,
	name:             string        `json:"name"`,
	screen_name:      string        `json:"screen_name"`,
	location:         string        `json:"location"`,
	description:      string        `json:"description"`,
	url:              Maybe(string) `json:"url"`,
	protected:        bool          `json:"protected"`,
	followers_count:  i64           `json:"followers_count"`,
	friends_count:    i64           `json:"friends_count"`,
	listed_count:     i64           `json:"listed_count"`,
	created_at:       string        `json:"created_at"`,
	favourites_count: i64           `json:"favourites_count"`,
	utc_offset:       Maybe(i64)    `json:"utc_offset"`,
	time_zone:        Maybe(string) `json:"time_zone"`,
	geo_enabled:      bool          `json:"geo_enabled"`,
	verified:         bool          `json:"verified"`,
	statuses_count:   i64           `json:"statuses_count"`,
	lang:             string        `json:"lang"`,
}

Twitter_Status :: struct {
	metadata:                 Twitter_Metadata  `json:"metadata"`,
	created_at:               string            `json:"created_at"`,
	id:                       i64               `json:"id"`,
	id_str:                   string            `json:"id_str"`,
	text:                     string            `json:"text"`,
	source:                   string            `json:"source"`,
	truncated:                bool              `json:"truncated"`,
	in_reply_to_status_id:    Maybe(i64)        `json:"in_reply_to_status_id"`,
	in_reply_to_user_id:      Maybe(i64)        `json:"in_reply_to_user_id"`,
	in_reply_to_screen_name:  Maybe(string)     `json:"in_reply_to_screen_name"`,
	user:                     Twitter_User_Full `json:"user"`,
	retweet_count:            i64               `json:"retweet_count"`,
	favorite_count:           i64               `json:"favorite_count"`,
	favorited:                bool              `json:"favorited"`,
	retweeted:                bool              `json:"retweeted"`,
	lang:                     string            `json:"lang"`,
}

Twitter_Search_Meta :: struct {
	completed_in: f64    `json:"completed_in"`,
	max_id:       i64    `json:"max_id"`,
	max_id_str:   string `json:"max_id_str"`,
	next_results: string `json:"next_results"`,
	query:        string `json:"query"`,
	refresh_url:  string `json:"refresh_url"`,
	count:        i32    `json:"count"`,
	since_id:     i64    `json:"since_id"`,
	since_id_str: string `json:"since_id_str"`,
}

Twitter_Doc :: struct {
	statuses:        []Twitter_Status    `json:"statuses"`,
	search_metadata: Twitter_Search_Meta `json:"search_metadata"`,
}

Citm_Event :: struct {
	description: Maybe(string) `json:"description"`,
	id:          i64           `json:"id"`,
	logo:        Maybe(string) `json:"logo"`,
	name:        string        `json:"name"`,
	subTopicIds: []i64         `json:"subTopicIds"`,
	subjectCode: Maybe(string) `json:"subjectCode"`,
	subtitle:    Maybe(string) `json:"subtitle"`,
	topicIds:    []i64         `json:"topicIds"`,
}

Citm_Price :: struct {
	amount:                i64 `json:"amount"`,
	audienceSubCategoryId: i64 `json:"audienceSubCategoryId"`,
	seatCategoryId:        i64 `json:"seatCategoryId"`,
}

Citm_Area :: struct {
	areaId:   i64   `json:"areaId"`,
	blockIds: []i64 `json:"blockIds"`,
}

Citm_Seat_Category :: struct {
	areas:          []Citm_Area `json:"areas"`,
	seatCategoryId: i64         `json:"seatCategoryId"`,
}

Citm_Performance :: struct {
	eventId:        i64                  `json:"eventId"`,
	id:             i64                  `json:"id"`,
	logo:           Maybe(string)        `json:"logo"`,
	name:           Maybe(string)        `json:"name"`,
	prices:         []Citm_Price         `json:"prices"`,
	seatCategories: []Citm_Seat_Category `json:"seatCategories"`,
	seatMapImage:   Maybe(string)        `json:"seatMapImage"`,
	start:          i64                  `json:"start"`,
	venueCode:      string               `json:"venueCode"`,
}

Citm_Doc :: struct {
	areaNames:                map[string]string     `json:"areaNames"`,
	audienceSubCategoryNames: map[string]string     `json:"audienceSubCategoryNames"`,
	blockNames:               map[string]string     `json:"blockNames"`,
	events:                   map[string]Citm_Event `json:"events"`,
	performances:             []Citm_Performance    `json:"performances"`,
	seatCategoryNames:        map[string]string     `json:"seatCategoryNames"`,
	subTopicNames:            map[string]string     `json:"subTopicNames"`,
	subjectNames:             map[string]string     `json:"subjectNames"`,
	topicNames:               map[string]string     `json:"topicNames"`,
	topicSubTopics:           map[string][]i64      `json:"topicSubTopics"`,
	venueNames:               map[string]string     `json:"venueNames"`,
}

Unmarshal_Case :: struct($T: typeid) {
	src:    []u8,
	plan:   ^json.Plan,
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
	err := json.unmarshal(c.src, &val, .Json, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		probe_fail("json probe: unmarshal failed: %v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return count * 31 + sum * 17 + 1
}

parity_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> string {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := json.unmarshal(c.src, &val, .Json, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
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
	plan:      ^json.Plan,
	opts:      json.Write_Options,
	has_maps:  bool,
	out_bytes: int,
}

bench_marshal :: proc(c: ^Marshal_Case($T)) -> u64 {
	text, err := json.marshal(c.val, c.opts, c.plan, context.allocator)
	if err != nil || len(text) == 0 {
		probe_fail("json probe: marshal failed: err=%v len=%d", err, len(text))
	}
	defer delete(text)
	return map_bytes_checksum(text) if c.has_maps else bytes_checksum(text)
}

parity_marshal :: proc(c: ^Marshal_Case($T)) -> string {
	text, err := json.marshal(c.val, c.opts, c.plan, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(text)
	if c.has_maps {
		return fmt.tprintf("bytes=%d first=%d last=%d", len(text), text[0], text[len(text) - 1])
	}
	return fmt.tprintf("bytes=%d chk=%016x", len(text), bytes_checksum(text))
}

run_typed_group :: proc(fixtures: string) {
	if !bench.selected(
		"unmarshal_logs_borrow", "unmarshal_logs_copy",
		"unmarshal_twitter_borrow", "unmarshal_citm_borrow",
		"marshal_logs_compact", "marshal_logs_pretty",
		"marshal_twitter_compact", "marshal_citm_compact",
		"marshal_wide_compact",
	) {
		return
	}

	if bench.selected("unmarshal_logs_borrow", "unmarshal_logs_copy", "marshal_logs_compact", "marshal_logs_pretty") {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		plan, perr := json.plan_make(Logs_Doc)
		if perr != nil {
			probe_fail("json probe: plan_make Logs_Doc failed: %v", perr)
		}
		defer json.plan_destroy(&plan)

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
		if bench.selected("marshal_logs_compact", "marshal_logs_pretty") {
			mem.dynamic_arena_reset(&arena)
			val: Logs_Doc
			if uerr := json.unmarshal(src, &val, .Json, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("json probe: unmarshal logs for marshal failed: %v", uerr)
			}
			if bench.selected("marshal_logs_compact") {
				probe_out, merr := json.marshal(&val, {}, &plan, context.allocator)
				if merr != nil {
					probe_fail("json probe: marshal_logs_compact setup failed: %v", merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Logs_Doc){val = &val, plan = &plan, opts = {}, out_bytes = nbytes}
				bench.run_with("marshal_logs_compact", nbytes, &mc, bench_marshal, parity_marshal)
			}
			if bench.selected("marshal_logs_pretty") {
				probe_out, merr := json.marshal(&val, {indent = 2}, &plan, context.allocator)
				if merr != nil {
					probe_fail("json probe: marshal_logs_pretty setup failed: %v", merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Logs_Doc){val = &val, plan = &plan, opts = {indent = 2}, out_bytes = nbytes}
				bench.run_with("marshal_logs_pretty", nbytes, &mc, bench_marshal, parity_marshal)
			}
		}
	}

	if bench.selected("unmarshal_twitter_borrow", "marshal_twitter_compact") {
		src := read_fixture(fixtures, "corpus/twitter.json")
		defer delete(src)
		plan, perr := json.plan_make(Twitter_Doc)
		if perr != nil {
			probe_fail("json probe: plan_make Twitter_Doc failed: %v", perr)
		}
		defer json.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_twitter_borrow") {
			c := Unmarshal_Case(Twitter_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_twitter_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_twitter_compact") {
			mem.dynamic_arena_reset(&arena)
			val: Twitter_Doc
			if uerr := json.unmarshal(src, &val, .Json, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("json probe: unmarshal twitter for marshal failed: %v", uerr)
			}
			probe_out, merr := json.marshal(&val, {}, &plan, context.allocator)
			if merr != nil {
				probe_fail("json probe: marshal_twitter_compact setup failed: %v", merr)
			}
			nbytes := len(probe_out)
			delete(probe_out)
			mc := Marshal_Case(Twitter_Doc){val = &val, plan = &plan, opts = {}, out_bytes = nbytes}
			bench.run_with("marshal_twitter_compact", nbytes, &mc, bench_marshal, parity_marshal)
		}
	}

	if bench.selected("unmarshal_citm_borrow", "marshal_citm_compact") {
		src := read_fixture(fixtures, "corpus/citm_catalog.json")
		defer delete(src)
		plan, perr := json.plan_make(Citm_Doc)
		if perr != nil {
			probe_fail("json probe: plan_make Citm_Doc failed: %v", perr)
		}
		defer json.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_citm_borrow") {
			c := Unmarshal_Case(Citm_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_citm_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_citm_compact") {
			mem.dynamic_arena_reset(&arena)
			val: Citm_Doc
			if uerr := json.unmarshal(src, &val, .Json, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("json probe: unmarshal citm for marshal failed: %v", uerr)
			}
			probe_out, merr := json.marshal(&val, {}, &plan, context.allocator)
			if merr != nil {
				probe_fail("json probe: marshal_citm_compact setup failed: %v", merr)
			}
			nbytes := len(probe_out)
			delete(probe_out)
			mc := Marshal_Case(Citm_Doc){val = &val, plan = &plan, opts = {}, has_maps = true, out_bytes = nbytes}
			bench.run_with("marshal_citm_compact", nbytes, &mc, bench_marshal, parity_marshal)
		}
	}

	if bench.selected("marshal_wide_compact") {
		src := read_fixture(fixtures, "wide.json")
		defer delete(src)
		plan, perr := json.plan_make(map[string]i64)
		if perr != nil {
			probe_fail("json probe: plan_make map[string]i64 failed: %v", perr)
		}
		defer json.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		val: map[string]i64
		if uerr := json.unmarshal(src, &val, .Json, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
			probe_fail("json probe: unmarshal wide for marshal failed: %v", uerr)
		}
		probe_out, merr := json.marshal(&val, {}, &plan, context.allocator)
		if merr != nil {
			probe_fail("json probe: marshal_wide_compact setup failed: %v", merr)
		}
		nbytes := len(probe_out)
		delete(probe_out)
		mc := Marshal_Case(map[string]i64){val = &val, plan = &plan, opts = {}, has_maps = true, out_bytes = nbytes}
		bench.run_with("marshal_wide_compact", nbytes, &mc, bench_marshal, parity_marshal)
	}
}

// ---------------------------------------------------------------------------
// Group 5: Document Write
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	opts: json.Write_Options,
}

bench_write :: proc(c: ^Write_Case) -> u64 {
	text, _, err := json.write(c.doc, .Json, c.opts, context.allocator)
	if err != nil || len(text) == 0 {
		probe_fail("json probe: write failed: err=%v len=%d", err, len(text))
	}
	defer delete(text)
	return bytes_checksum(text)
}

parity_write :: proc(c: ^Write_Case) -> string {
	text, _, err := json.write(c.doc, .Json, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(text)
	return fmt.tprintf("bytes=%d chk=%016x", len(text), bytes_checksum(text))
}

run_write_one :: proc(name, fixtures, rel: string, opts: json.Write_Options) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	doc, berr := json.build(src, .Json, {}, context.allocator)
	if berr != nil {
		probe_fail("json probe: build %s for write failed: %v", rel, berr)
	}
	defer json.destroy(&doc)

	probe_out, _, werr := json.write(&doc, .Json, opts, context.allocator)
	if werr != nil {
		probe_fail("json probe: write %s setup failed: %v", name, werr)
	}
	nbytes := len(probe_out)
	delete(probe_out)

	c := Write_Case{doc = &doc, opts = opts}
	bench.run_with(name, nbytes, &c, bench_write, parity_write)
}

run_write_group :: proc(fixtures: string) {
	if !bench.selected(
		"write_logs_compact", "write_logs_pretty",
		"write_citm_compact", "write_canada_compact",
		"write_escape_compact", "write_utf8_compact", "write_pretty_compact",
	) {
		return
	}
	if bench.selected("write_logs_compact", "write_logs_pretty") {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		doc, berr := json.build(src, .Json, {}, context.allocator)
		if berr != nil {
			probe_fail("json probe: build logs for write failed: %v", berr)
		}
		defer json.destroy(&doc)

		if bench.selected("write_logs_compact") {
			probe_out, _, werr := json.write(&doc, .Json, {}, context.allocator)
			if werr != nil {
				probe_fail("json probe: write_logs_compact setup failed: %v", werr)
			}
			nbytes := len(probe_out)
			delete(probe_out)
			c := Write_Case{doc = &doc, opts = {}}
			bench.run_with("write_logs_compact", nbytes, &c, bench_write, parity_write)
		}
		if bench.selected("write_logs_pretty") {
			probe_out, _, werr := json.write(&doc, .Json, {indent = 2}, context.allocator)
			if werr != nil {
				probe_fail("json probe: write_logs_pretty setup failed: %v", werr)
			}
			nbytes := len(probe_out)
			delete(probe_out)
			c := Write_Case{doc = &doc, opts = {indent = 2}}
			bench.run_with("write_logs_pretty", nbytes, &c, bench_write, parity_write)
		}
	}
	run_write_one("write_citm_compact", fixtures, "corpus/citm_catalog.json", {})
	run_write_one("write_canada_compact", fixtures, "corpus/canada.json", {})
	run_write_one("write_escape_compact", fixtures, "escape.json", {})
	run_write_one("write_utf8_compact", fixtures, "utf8.json", {})
	run_write_one("write_pretty_compact", fixtures, "pretty.json", {})
}

// ---------------------------------------------------------------------------
// Group 6: Edit / Splice
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	ov:   ^json.Overlay,
	spec: json.Spec,
}

bench_edit_commit :: proc(c: ^Edit_Case) -> u64 {
	res, err := json.commit(c.ov, c.spec, {}, context.allocator)
	if err != nil || len(res.bytes) == 0 {
		probe_fail("json probe: edit commit failed: err=%v len=%d", err, len(res.bytes))
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes) * 31 + u64(len(res.splices)) + 1
}

parity_edit_commit :: proc(c: ^Edit_Case) -> string {
	res, err := json.commit(c.ov, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d splices=%d chk=%016x", len(res.bytes), len(res.splices), bytes_checksum(res.bytes))
}

bench_edit_splice :: proc(c: ^Edit_Case) -> u64 {
	doc, res, err := json.commit_document(c.ov, c.spec, {}, context.allocator)
	if err != nil || len(doc.nodes) == 0 || len(res.bytes) == 0 {
		probe_fail("json probe: edit splice failed: err=%v nodes=%d bytes=%d", err, len(doc.nodes), len(res.bytes))
	}
	defer json.destroy(&doc)
	defer edit.destroy_commit_result(&res)
	return u64(len(doc.nodes)) * 31 + bytes_checksum(res.bytes) * 17 + doc.root_close + 1
}

parity_edit_splice :: proc(c: ^Edit_Case) -> string {
	doc, res, err := json.commit_document(c.ov, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer json.destroy(&doc)
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d nodes=%d root_close=%d", len(res.bytes), len(doc.nodes), doc.root_close)
}

setup_logs_overlay :: proc(ov: ^json.Overlay, doc: ^tape.Document) {
	if ierr := json.edit_init(ov, doc, context.allocator); ierr != nil {
		probe_fail("json probe: edit_init failed: %v", ierr)
	}
	arr, p := json.member(json.Reader{doc = doc}, json.ROOT, "logs")
	if p != .Found {
		probe_fail("json probe: logs overlay missing root.logs")
	}
	n_elems, lp, lerr := json.length(json.Reader{doc = doc}, arr, context.allocator)
	if lerr != nil || lp != .Found || n_elems <= 0 {
		probe_fail("json probe: logs overlay empty logs array: p=%v err=%v", lp, lerr)
	}
	stride := max(n_elems / EDIT_STEPS, 1)
	for i in 0 ..< EDIT_STEPS {
		idx := min(i * stride, n_elems - 1)
		if _, e1 := edit.set_path(ov, {tape.Name("logs"), tape.Index(idx), tape.Name("status")}, edit.val_int(201)); e1 != nil {
			probe_fail("json probe: edit set status failed: %v", e1)
		}
		if _, e2 := edit.set_path(ov, {tape.Name("logs"), tape.Index(idx), tape.Name("service")}, edit.val_string("edge-gw")); e2 != nil {
			probe_fail("json probe: edit set service failed: %v", e2)
		}
	}
}

run_edit_group :: proc(fixtures: string) {
	if !bench.selected("edit_commit_logs", "edit_splice_logs", "edit_commit_twitter", "edit_commit_json5") {
		return
	}

	if bench.selected("edit_commit_logs", "edit_splice_logs") {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		doc, berr := json.build(src, .Json, {}, context.allocator)
		if berr != nil {
			probe_fail("json probe: build logs for edit failed: %v", berr)
		}
		defer json.destroy(&doc)

		ov: json.Overlay
		setup_logs_overlay(&ov, &doc)
		defer json.edit_destroy(&ov)

		c := Edit_Case{ov = &ov, spec = .Json}
		bench.run_with("edit_commit_logs", len(src), &c, bench_edit_commit, parity_edit_commit)
		bench.run_with("edit_splice_logs", len(src), &c, bench_edit_splice, parity_edit_splice)
	}

	if bench.selected("edit_commit_twitter") {
		src := read_fixture(fixtures, "corpus/twitter.json")
		defer delete(src)
		doc, berr := json.build(src, .Json, {}, context.allocator)
		if berr != nil {
			probe_fail("json probe: build twitter for edit failed: %v", berr)
		}
		defer json.destroy(&doc)

		ov: json.Overlay
		if ierr := json.edit_init(&ov, &doc, context.allocator); ierr != nil {
			probe_fail("json probe: edit_init twitter failed: %v", ierr)
		}
		defer json.edit_destroy(&ov)

		for i in 0 ..< 10 {
			idx := i * 10
			if _, e1 := edit.set_path(&ov, {tape.Name("statuses"), tape.Index(idx), tape.Name("retweet_count")}, edit.val_int(i64(100 + i))); e1 != nil {
				probe_fail("json probe: edit twitter retweet_count failed: %v", e1)
			}
			if _, e2 := edit.set_path(&ov, {tape.Name("statuses"), tape.Index(idx), tape.Name("favorite_count")}, edit.val_int(i64(50 + i))); e2 != nil {
				probe_fail("json probe: edit twitter favorite_count failed: %v", e2)
			}
		}
		c := Edit_Case{ov = &ov, spec = .Json}
		bench.run_with("edit_commit_twitter", len(src), &c, bench_edit_commit, parity_edit_commit)
	}

	if bench.selected("edit_commit_json5") {
		src := read_fixture(fixtures, "logs.json5")
		defer delete(src)
		doc, berr := json.build(src, .Json5, {}, context.allocator)
		if berr != nil {
			probe_fail("json probe: build json5 for edit failed: %v", berr)
		}
		defer json.destroy(&doc)

		ov: json.Overlay
		setup_logs_overlay(&ov, &doc)
		defer json.edit_destroy(&ov)

		c := Edit_Case{ov = &ov, spec = .Json5}
		bench.run_with("edit_commit_json5", len(src), &c, bench_edit_commit, parity_edit_commit)
	}
}

// ---------------------------------------------------------------------------
// Group 7: Records (NDJSON)
// ---------------------------------------------------------------------------

Records_Check_Case :: struct {
	src:  []u8,
	opts: json.Options,
}

bench_records_check :: proc(c: ^Records_Check_Case) -> u64 {
	r := json.records_open(c.src, .Lines, .Json, c.opts)
	defer tape.destroy_records(&r)
	bad_buf: [RECORD_BATCH]tape.Record
	bad_total: u64
	for {
		n := json.records_validate(&r, bad_buf[:], context.allocator)
		bad_total += u64(n)
		if n < len(bad_buf) {
			break
		}
	}
	if r.err != nil || bad_total != 0 || r.index == 0 {
		probe_fail("json probe: records_check failed: err=%v bad=%d count=%d", r.err, bad_total, r.index)
	}
	return r.index * 31 + bad_total + 1
}

parity_records_check :: proc(c: ^Records_Check_Case) -> string {
	r := json.records_open(c.src, .Lines, .Json, c.opts)
	defer tape.destroy_records(&r)
	bad_buf: [RECORD_BATCH]tape.Record
	bad_total: u64
	for {
		n := json.records_validate(&r, bad_buf[:], context.allocator)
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
	r := json.records_open(c.src, .Lines, .Json)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := json.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			if recs[i].err != nil {
				probe_fail("json probe: records_scan record err=%v", recs[i].err)
			}
			total_recs += 1
			total_nodes += u64(len(docs[i].nodes))
		}
		if n < len(recs) {
			break
		}
	}
	if r.err != nil || total_recs == 0 {
		probe_fail("json probe: records_scan failed: err=%v recs=%d", r.err, total_recs)
	}
	return total_recs * 31 + total_nodes * 17 + 1
}

parity_records_scan :: proc(c: ^Records_Scan_Case) -> string {
	r := json.records_open(c.src, .Lines, .Json)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := json.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			total_recs += 1
			total_nodes += u64(len(docs[i].nodes))
		}
		if n < len(recs) {
			break
		}
	}
	return fmt.tprintf("records=%d nodes=%d err=%v", total_recs, total_nodes, r.err)
}

run_records_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"records_check_logs", "records_check_logs_par", "records_check_twitter",
		"records_build_logs", "records_scan_logs",
	) {
		return
	}

	if bench.selected("records_check_logs", "records_check_logs_par", "records_build_logs", "records_scan_logs") {
		src := read_fixture(fixtures, "logs.ndjson")
		defer delete(src)

		c_seq := Records_Check_Case{src = src}
		bench.run_with("records_check_logs", len(src), &c_seq, bench_records_check, parity_records_check)

		c_par := Records_Check_Case{src = src, opts = {runner = runner}}
		bench.run_with("records_check_logs_par", len(src), &c_par, bench_records_check, parity_records_check)

		if bench.selected("records_build_logs") {
			dem_all, derr := json.demand_of([][]tape.Step{{}}, allocator = context.allocator)
			if derr != nil {
				probe_fail("json probe: demand_of records_build_logs failed: %v", derr)
			}
			defer json.destroy(&dem_all)
			c_bld := Records_Scan_Case{src = src, demand = dem_all}
			bench.run_with("records_build_logs", len(src), &c_bld, bench_records_scan, parity_records_scan)
		}

		if bench.selected("records_scan_logs") {
			p_id := [1]tape.Step{tape.Name("id")}
			p_status := [1]tape.Step{tape.Name("status")}
			p_bytes := [1]tape.Step{tape.Name("bytes")}
			dem_fields, derr := json.demand_of([][]tape.Step{p_id[:], p_status[:], p_bytes[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("json probe: demand_of records_scan_logs failed: %v", derr)
			}
			defer json.destroy(&dem_fields)
			c_scn := Records_Scan_Case{src = src, demand = dem_fields}
			bench.run_with("records_scan_logs", len(src), &c_scn, bench_records_scan, parity_records_scan)
		}
	}

	if bench.selected("records_check_twitter") {
		src := read_fixture(fixtures, "twitter.ndjson")
		defer delete(src)
		c := Records_Check_Case{src = src}
		bench.run_with("records_check_twitter", len(src), &c, bench_records_check, parity_records_check)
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
	res := json.check(c.src, c.plan, .Json, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid {
		probe_fail("json probe: check_stream failed: err=%v", res.err)
	}
	return u64(len(c.src)) * 31 + 1
}

parity_check_stream :: proc(c: ^Schema_Stream_Case) -> string {
	res := json.check(c.src, c.plan, .Json, {}, nil, context.allocator)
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
		probe_fail("json probe: build schema %s failed: %v", schema_rel, berr)
	}
	defer json.destroy(&sdoc)

	comp, serr := schema.compile_document(&sdoc, tape.ROOT, {}, context.allocator)
	if serr.kind != .None {
		probe_fail("json probe: compile schema %s failed: %v %s", schema_rel, serr.kind, serr.message)
	}
	defer schema.destroy(comp)

	inst_src := read_fixture(fixtures, inst_rel)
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
// Group 9: Model Stream Load & Dump
// ---------------------------------------------------------------------------

Model_Log_Record :: struct {
	ts:          string `model:"pattern=^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$"`,
	level:       string `model:"pattern=^(trace|debug|info|warn|error)$"`,
	service:     string `model:"len>=1,len<=16"`,
	msg:         string `model:"len>=1,len<=200"`,
	status:      i64    `model:">=100,<=599"`,
	bytes:       i64    `model:">=0"`,
	duration_ms: f64    `model:">=0,<=60000"`,
	id:          string `model:"pattern=^req-[0-9a-f]{8}$"`,
	region:      string `model:"len<=16"`,
}

Model_Tweet_Metadata :: struct {
	result_type:       string `model:"pattern=^(recent|popular|mixed)$"`,
	iso_language_code: string `model:"pattern=^[a-z]{2,3}$"`,
}

Model_Twitter_User :: struct {
	id:               i64    `model:">=1"`,
	id_str:           string `model:"pattern=^[0-9]{1,19}$"`,
	name:             string `model:"len>=1,len<=50"`,
	screen_name:      string `model:"pattern=^[A-Za-z0-9_]{1,15}$"`,
	location:         string `model:"len<=100"`,
	description:      string `model:"len<=200"`,
	created_at:       string `model:"pattern=^[A-Z][a-z]{2} [A-Z][a-z]{2} [0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} \+0000 [0-9]{4}$"`,
	followers_count:  i64    `model:">=0"`,
	friends_count:    i64    `model:">=0"`,
	listed_count:     i64    `model:">=0"`,
	favourites_count: i64    `model:">=0"`,
	statuses_count:   i64    `model:">=0"`,
	lang:             string `model:"pattern=^[a-z]{2}(-[a-z]{2})?$"`,
	verified:         bool,
	protected:        bool,
}

Model_Tweet :: struct {
	metadata:       Model_Tweet_Metadata,
	created_at:     string `model:"pattern=^[A-Z][a-z]{2} [A-Z][a-z]{2} [0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} \+0000 [0-9]{4}$"`,
	id:             i64    `model:">=1"`,
	id_str:         string `model:"pattern=^[0-9]{1,19}$"`,
	text:           string `model:"len>=1,len<=140"`,
	source:         string `model:"len>=1,len<=200"`,
	truncated:      bool,
	retweet_count:  i64    `model:">=0"`,
	favorite_count: i64    `model:">=0"`,
	lang:           string `model:"pattern=^[a-z]{2,3}$"`,
	user:           Model_Twitter_User,
	reviewed:       bool,
}

Model_Counts :: struct {
	accepted, refused, failures, sum: u64,
}

model_tally :: proc(v: ^$T) -> u64 {
	when T == Model_Log_Record {
		return u64(v.bytes)
	} else {
		return u64(v.retweet_count)
	}
}

Model_Case :: struct($T: typeid) {
	reg:           model.Registry,
	m:             model.Model(T),
	valid_buf:     []u8,
	valid_lines:   [][]u8,
	valid_bytes:   int,
	invalid_buf:   []u8,
	invalid_lines: [][]u8,
	invalid_bytes: int,
	values:        []T,
	hold:          mem.Dynamic_Arena,
	arena:         mem.Dynamic_Arena,
	alloc:         runtime.Allocator,
}

model_case_destroy :: proc(c: ^Model_Case($T)) {
	model.destroy(&c.m)
	model.destroy(&c.reg)
	delete(c.values)
	delete(c.valid_lines)
	delete(c.valid_buf)
	delete(c.invalid_lines)
	delete(c.invalid_buf)
	mem.dynamic_arena_destroy(&c.hold)
	mem.dynamic_arena_destroy(&c.arena)
}

model_load_pass :: proc(c: ^Model_Case($T), lines: [][]u8, with_sink: bool) -> (n: Model_Counts) {
	sink: model.Sink
	if with_sink {
		model.sink_init(&sink, c.alloc)
	}
	for line in lines {
		v: T
		if with_sink {
			model.sink_clear(&sink)
		}
		if json.load(&c.m, line, &v, .Json, &sink if with_sink else nil, {}, c.alloc) == nil {
			n.accepted += 1
			n.sum += model_tally(&v)
		} else {
			n.refused += 1
			n.failures += u64(len(sink.entries))
		}
		free_all(context.temp_allocator)
	}
	return
}

bench_model_load :: proc(c: ^Model_Case($T)) -> u64 {
	n := model_load_pass(c, c.valid_lines, false)
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	if n.refused != 0 || n.accepted == 0 {
		probe_fail("json probe: model_load refused=%d accepted=%d", n.refused, n.accepted)
	}
	return n.sum * 31 + n.accepted + 1
}

parity_model_load :: proc(c: ^Model_Case($T)) -> string {
	n := model_load_pass(c, c.valid_lines, false)
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("accepted=%d sum=%d", n.accepted, n.sum)
}

bench_model_invalid :: proc(c: ^Model_Case($T)) -> u64 {
	n := model_load_pass(c, c.invalid_lines, true)
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	if n.refused == 0 || n.failures == 0 {
		probe_fail("json probe: model_invalid expected failures, got %v", n)
	}
	return n.failures * 31 + n.refused * 17 + n.accepted + 1
}

parity_model_invalid :: proc(c: ^Model_Case($T)) -> string {
	n := model_load_pass(c, c.invalid_lines, true)
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("accepted=%d refused=%d sum=%d failures=%d", n.accepted, n.refused, n.sum, n.failures)
}

bench_model_first :: proc(c: ^Model_Case($T)) -> u64 {
	n := model_load_pass(c, c.invalid_lines, false)
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	if n.refused == 0 {
		probe_fail("json probe: model_first expected refusals, got %v", n)
	}
	return n.refused * 31 + n.accepted * 17 + n.sum + 1
}

parity_model_first :: proc(c: ^Model_Case($T)) -> string {
	n := model_load_pass(c, c.invalid_lines, false)
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("accepted=%d refused=%d sum=%d", n.accepted, n.refused, n.sum)
}

bench_model_dump :: proc(c: ^Model_Case($T)) -> u64 {
	total_bytes: u64
	for &v in c.values {
		text, derr := json.dump(&c.m, &v, allocator = c.alloc)
		if derr != nil || len(text) == 0 {
			probe_fail("json probe: model json.dump failed: %v", derr)
		}
		total_bytes += u64(len(text))
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return total_bytes * 31 + u64(len(c.values)) + 1
}

parity_model_dump :: proc(c: ^Model_Case($T)) -> string {
	total_bytes: u64
	for &v in c.values {
		text, derr := json.dump(&c.m, &v, allocator = c.alloc)
		if derr != nil {
			return fmt.tprintf("err=%v", derr)
		}
		total_bytes += u64(len(text))
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("records=%d bytes=%d", len(c.values), total_bytes)
}

setup_model_case :: proc(c: ^Model_Case($T), fixtures, shape: string, need_valid, need_invalid, need_values: bool) {
	mem.dynamic_arena_init(&c.hold, context.allocator, context.allocator, ARENA_BLOCK)
	mem.dynamic_arena_init(&c.arena, context.allocator, context.allocator, ARENA_BLOCK)
	c.alloc = mem.dynamic_arena_allocator(&c.arena)

	when T == Model_Log_Record {
		rerr := model.register_default(&c.reg, T, "region", "local")
	} else {
		rerr := model.register_default(&c.reg, T, "reviewed", false)
	}
	if rerr != nil {
		probe_fail("json probe: model register_default %s failed: %v", shape, rerr)
	}
	m, cerr := model.compile(&c.reg, T)
	if cerr != nil {
		probe_fail("json probe: model compile %s failed: %v", shape, cerr)
	}
	c.m = m

	if need_valid || need_values {
		c.valid_buf, c.valid_lines, c.valid_bytes = read_ndjson_prefix(fixtures, fmt.tprintf("model/%s.valid.ndjson", shape), MODEL_FILE_BYTES)
	}
	if need_invalid {
		c.invalid_buf, c.invalid_lines, c.invalid_bytes = read_ndjson_prefix(fixtures, fmt.tprintf("model/%s.invalid.ndjson", shape), MODEL_FILE_BYTES)
	}
	if need_values {
		hold := mem.dynamic_arena_allocator(&c.hold)
		c.values = make([]T, len(c.valid_lines))
		for line, i in c.valid_lines {
			if lerr := json.load(&c.m, line, &c.values[i], .Json, nil, {}, hold); lerr != nil {
				probe_fail("json probe: model setup load %s[%d] failed: %v", shape, i, lerr)
			}
			free_all(context.temp_allocator)
		}
	}
}

run_model_group :: proc(fixtures: string) {
	if !bench.selected(
		"model_load_logs", "model_invalid_logs", "model_first_logs", "model_dump_logs",
		"model_load_twitter", "model_dump_twitter",
	) {
		return
	}

	if bench.selected("model_load_logs", "model_invalid_logs", "model_first_logs", "model_dump_logs") {
		c: Model_Case(Model_Log_Record)
		setup_model_case(
			&c, fixtures, "logs",
			bench.selected("model_load_logs"),
			bench.selected("model_invalid_logs", "model_first_logs"),
			bench.selected("model_dump_logs"),
		)
		defer model_case_destroy(&c)

		bench.run_with("model_load_logs", c.valid_bytes, &c, bench_model_load, parity_model_load)
		bench.run_with("model_invalid_logs", c.invalid_bytes, &c, bench_model_invalid, parity_model_invalid)
		bench.run_with("model_first_logs", c.invalid_bytes, &c, bench_model_first, parity_model_first)
		bench.run_with("model_dump_logs", c.valid_bytes, &c, bench_model_dump, parity_model_dump)
	}

	if bench.selected("model_load_twitter", "model_dump_twitter") {
		c: Model_Case(Model_Tweet)
		setup_model_case(
			&c, fixtures, "twitter",
			bench.selected("model_load_twitter"),
			false,
			bench.selected("model_dump_twitter"),
		)
		defer model_case_destroy(&c)

		bench.run_with("model_load_twitter", c.valid_bytes, &c, bench_model_load, parity_model_load)
		bench.run_with("model_dump_twitter", c.valid_bytes, &c, bench_model_dump, parity_model_dump)
	}
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	pool: host.Pool
	runner: ^tape.Runner
	if bench.selected("validate_logs_par", "build_logs_par", "records_check_logs_par") {
		if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
			probe_fail("json probe: pool_init failed: %v", perr)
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
	run_records_group(fixtures, runner)
	run_check_stream_group(fixtures)
	run_model_group(fixtures)
}
