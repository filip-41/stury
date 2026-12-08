package cbor_probe

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import bench "bench:harness"
import "stury:formats/cbor"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// Root CBOR benchmark probe covering validate, DOM build/read/key, find/scan/query, typed unmarshal/marshal,
// document write (including JSON -> CBOR), byte-preserving edit/splice, concatenated CBOR sequence records,
// streaming schema check, and streaming model load/dump.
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
		probe_fail("cbor probe: cannot read %s: %v", path, err)
	}
	return data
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
	spec: cbor.Spec,
	opts: cbor.Options,
}

bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := cbor.validate(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("cbor probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + u64(c.spec) + 1
}

parity_validate :: proc(c: ^Validate_Case) -> string {
	err := cbor.validate(c.src, c.spec, c.opts, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

run_validate_one :: proc(name, fixtures, rel: string, spec: cbor.Spec, runner: ^tape.Runner = nil) {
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
		"validate_logs", "validate_logs_pref", "validate_logs_par",
		"validate_twitter", "validate_citm",
	) {
		return
	}
	if bench.selected("validate_logs", "validate_logs_pref", "validate_logs_par") {
		src := read_fixture(fixtures, "logs.cbor")
		defer delete(src)
		c_seq := Validate_Case{src = src, spec = .Cbor}
		bench.run_with("validate_logs", len(src), &c_seq, bench_validate, parity_validate)
		if bench.selected("validate_logs_pref") {
			doc, berr := cbor.build(src, .Cbor, {}, context.allocator)
			if berr != nil {
				probe_fail("cbor probe: build logs.cbor for validate_logs_pref failed: %v", berr)
			}
			pref_src, _, werr := cbor.write(&doc, .Preferred, {}, context.allocator)
			cbor.destroy(&doc)
			if werr != nil {
				probe_fail("cbor probe: write preferred logs.cbor failed: %v", werr)
			}
			defer delete(pref_src)
			c_pref := Validate_Case{src = pref_src, spec = .Preferred}
			bench.run_with("validate_logs_pref", len(pref_src), &c_pref, bench_validate, parity_validate)
		}
		c_par := Validate_Case{src = src, spec = .Cbor, opts = {runner = runner}}
		bench.run_with("validate_logs_par", len(src), &c_par, bench_validate, parity_validate)
	}
	run_validate_one("validate_twitter", fixtures, "twitter.cbor", .Cbor)
	run_validate_one("validate_citm", fixtures, "citm.cbor", .Cbor)
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build, Read & Key Lookup
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: cbor.Spec,
	opts: cbor.Options,
}

bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := cbor.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("cbor probe: build failed: %v", err)
	}
	defer cbor.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + doc.root_close + 1
}

parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := cbor.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer cbor.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d root_close=%d", len(doc.nodes), len(doc.facts), doc.root_close)
}

Doc_Read_Case :: struct {
	doc:      tape.Document,
	logs_arr: tape.Node_Index,
	src_len:  int,
}

bench_read_logs :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := cbor.Reader{doc = &c.doc}
	arr_it, p, err := cbor.children(rd, c.logs_arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("cbor probe: read_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [512]u8
	entries: u64
	num_sum: u64
	text_len: u64
	for {
		_, elem, ep := cbor.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		obj_it, op, oerr := cbor.children(rd, elem, context.allocator)
		if oerr != nil || op != .Found {
			probe_fail("cbor probe: read_logs obj children failed: p=%v err=%v", op, oerr)
		}
		for {
			k, v, vp := cbor.next_child(rd, &obj_it)
			if vp != .Found {
				break
			}
			if ks, kok := cbor.node_text(&c.doc, k, buf[:]); kok {
				text_len += u64(len(ks))
			}
			node := c.doc.nodes[v]
			if node.kind == .Number {
				if num, nok := cbor.node_number(&c.doc, v); nok {
					if num.kind == .Int {
						num_sum += num.bits
					} else if num.kind == .Float {
						num_sum += u64(i64(transmute(f64)num.bits))
					}
				}
			} else if node.kind == .String {
				if vs, vok := cbor.node_text(&c.doc, v, buf[:]); vok {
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
	rd := cbor.Reader{doc = &c.doc}
	arr_it, p, err := cbor.children(rd, c.logs_arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("cbor probe: key_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [128]u8
	entries: u64
	status_sum: u64
	bytes_sum: u64
	id_len: u64
	for {
		_, elem, ep := cbor.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		if sn, sp := cbor.member(rd, elem, "status"); sp == .Found {
			if num, ok := cbor.node_number(&c.doc, sn); ok {
				status_sum += num.bits
			}
		}
		if bn, bp := cbor.member(rd, elem, "bytes"); bp == .Found {
			if num, ok := cbor.node_number(&c.doc, bn); ok {
				bytes_sum += num.bits
			}
		}
		if dn, dp := cbor.member(rd, elem, "duration_ms"); dp == .Found {
			if num, ok := cbor.node_number(&c.doc, dn); ok {
				bytes_sum += u64(i64(transmute(f64)num.bits))
			}
		}
		if idn, idp := cbor.member(rd, elem, "id"); idp == .Found {
			if s, ok := cbor.node_text(&c.doc, idn, buf[:]); ok {
				id_len += u64(len(s))
			}
		}
	}
	return entries * 31 + status_sum * 17 + bytes_sum * 7 + id_len + 1
}

parity_key_logs :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_key_logs(c))
}

run_build_one :: proc(name, fixtures, rel: string, spec: cbor.Spec, runner: ^tape.Runner = nil) {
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
		"build_logs", "build_logs_par", "read_logs", "key_logs",
		"build_twitter", "build_citm",
	) {
		return
	}
	if bench.selected("build_logs", "build_logs_par", "read_logs", "key_logs") {
		src := read_fixture(fixtures, "logs.cbor")
		defer delete(src)
		c_seq := Build_Case{src = src, spec = .Cbor}
		bench.run_with("build_logs", len(src), &c_seq, bench_build, parity_build)
		c_par := Build_Case{src = src, spec = .Cbor, opts = {runner = runner}}
		bench.run_with("build_logs_par", len(src), &c_par, bench_build, parity_build)
		if bench.selected("read_logs", "key_logs") {
			doc, berr := cbor.build(src, .Cbor, {}, context.allocator)
			if berr != nil {
				probe_fail("cbor probe: build logs for read/key failed: %v", berr)
			}
			defer cbor.destroy(&doc)
			arr, pres := cbor.member(cbor.Reader{doc = &doc}, cbor.ROOT, "logs")
			if pres != .Found {
				probe_fail("cbor probe: logs.cbor missing root.logs")
			}
			rc := Doc_Read_Case{doc = doc, logs_arr = arr, src_len = len(src)}
			bench.run_with("read_logs", len(src), &rc, bench_read_logs, parity_read_logs)
			bench.run_with("key_logs", len(src), &rc, bench_key_logs, parity_key_logs)
		}
	}
	run_build_one("build_twitter", fixtures, "twitter.cbor", .Cbor)
	run_build_one("build_citm", fixtures, "citm.cbor", .Cbor)
}

// ---------------------------------------------------------------------------
// Group 3: Find, Scan & Query
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:      []u8,
	path:     []tape.Step,
	read:     tape.Read_Options,
	expected: tape.Presence,
}

bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := cbor.find(c.src, c.path, .Cbor, c.read, {}, context.allocator)
	if err != nil || ans.outcome != c.expected {
		probe_fail("cbor probe: find failed: err=%v outcome=%v want=%v", err, ans.outcome, c.expected)
	}
	return ans.lo * 31 + ans.hi * 17 + u64(ans.kind) + 1
}

parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := cbor.find(c.src, c.path, .Cbor, c.read, {}, context.allocator)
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
	doc, err := cbor.scan(c.src, &c.demand, .Cbor, {}, {}, context.allocator)
	if err != nil {
		probe_fail("cbor probe: scan failed: %v", err)
	}
	defer cbor.destroy(&doc)
	sum: u64
	rd := cbor.Reader{doc = &doc}
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			ni, pres, has := cbor.answer(rd, pi, k)
			if !has {
				break
			}
			sum += u64(ni) * 13 + u64(pres) + 1
		}
	}
	return u64(len(doc.nodes)) * 31 + sum + 1
}

parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := cbor.scan(c.src, &c.demand, .Cbor, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer cbor.destroy(&doc)
	answers := 0
	rd := cbor.Reader{doc = &doc}
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, _, has := cbor.answer(rd, pi, k)
			if !has {
				break
			}
			answers += 1
		}
	}
	return fmt.tprintf("nodes=%d answers=%d", len(doc.nodes), answers)
}

Query_Case :: struct {
	doc:    tape.Document,
	demand: tape.Demand,
}

bench_query :: proc(c: ^Query_Case) -> u64 {
	qdoc, err := cbor.query(cbor.Reader{doc = &c.doc}, &c.demand, {}, context.allocator)
	if err != nil {
		probe_fail("cbor probe: query failed: %v", err)
	}
	defer cbor.destroy(&qdoc)
	sum: u64
	rd := cbor.Reader{doc = &qdoc}
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			ni, pres, has := cbor.answer(rd, pi, k)
			if !has {
				break
			}
			sum += u64(ni) * 13 + u64(pres) + 1
		}
	}
	return sum + 1
}

parity_query :: proc(c: ^Query_Case) -> string {
	qdoc, err := cbor.query(cbor.Reader{doc = &c.doc}, &c.demand, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer cbor.destroy(&qdoc)
	answers := 0
	rd := cbor.Reader{doc = &qdoc}
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, _, has := cbor.answer(rd, pi, k)
			if !has {
				break
			}
			answers += 1
		}
	}
	return fmt.tprintf("answers=%d", answers)
}

run_find_scan_group :: proc(fixtures: string) {
	if !bench.selected(
		"find_twitter_last", "find_logs_last",
		"scan_logs_id", "scan_logs_five",
		"query_logs_id", "query_logs_five",
	) {
		return
	}

	if bench.selected("find_twitter_last") {
		tw := read_fixture(fixtures, "twitter.cbor")
		defer delete(tw)
		p := [3]tape.Step{tape.Name("statuses"), tape.Index(-1), tape.Name("id")}
		c := Find_Case{src = tw, path = p[:], expected = .Found}
		bench.run_with("find_twitter_last", len(tw), &c, bench_find, parity_find)
	}

	if bench.selected("find_logs_last", "scan_logs_id", "scan_logs_five", "query_logs_id", "query_logs_five") {
		logs := read_fixture(fixtures, "logs.cbor")
		defer delete(logs)

		if bench.selected("find_logs_last") {
			p := [3]tape.Step{tape.Name("logs"), tape.Index(-1), tape.Name("id")}
			c := Find_Case{src = logs, path = p[:], expected = .Found}
			bench.run_with("find_logs_last", len(logs), &c, bench_find, parity_find)
		}

		run_scan_one :: proc(name: string, src: []u8, paths: [][]tape.Step) {
			if !bench.selected(name) {
				return
			}
			dem, derr := cbor.demand_of(paths, allocator = context.allocator)
			if derr != nil {
				probe_fail("cbor probe: demand_of %s failed: %v", name, derr)
			}
			defer cbor.destroy(&dem)
			c := Scan_Case{src = src, demand = dem}
			bench.run_with(name, len(src), &c, bench_scan, parity_scan)
		}

		p_id := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("id")}
		p_ts := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("ts")}
		p_level := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("level")}
		p_service := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("service")}
		p_status := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("status")}
		p_bytes := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("bytes")}

		run_scan_one("scan_logs_id", logs, [][]tape.Step{p_id[:]})
		run_scan_one("scan_logs_five", logs, [][]tape.Step{p_ts[:], p_level[:], p_service[:], p_status[:], p_bytes[:]})

		if bench.selected("query_logs_id", "query_logs_five") {
			doc, berr := cbor.build(logs, .Cbor, {}, context.allocator)
			if berr != nil {
				probe_fail("cbor probe: build logs for query failed: %v", berr)
			}
			defer cbor.destroy(&doc)

			run_query_one :: proc(name: string, doc: tape.Document, src_len: int, paths: [][]tape.Step) {
				if !bench.selected(name) {
					return
				}
				dem, derr := cbor.demand_of(paths, allocator = context.allocator)
				if derr != nil {
					probe_fail("cbor probe: demand_of %s failed: %v", name, derr)
				}
				defer cbor.destroy(&dem)
				c := Query_Case{doc = doc, demand = dem}
				bench.run_with(name, src_len, &c, bench_query, parity_query)
			}

			run_query_one("query_logs_id", doc, len(logs), [][]tape.Step{p_id[:]})
			run_query_one("query_logs_five", doc, len(logs), [][]tape.Step{p_ts[:], p_level[:], p_service[:], p_status[:], p_bytes[:]})
		}
	}
}

// ---------------------------------------------------------------------------
// Group 4: Typed Unmarshal & Marshal
// ---------------------------------------------------------------------------

Logs_Entry :: struct {
	ts:          string `cbor:"ts"`,
	level:       string `cbor:"level"`,
	service:     string `cbor:"service"`,
	msg:         string `cbor:"msg"`,
	status:      i32    `cbor:"status"`,
	bytes:       i64    `cbor:"bytes"`,
	duration_ms: f64    `cbor:"duration_ms"`,
	id:          string `cbor:"id"`,
}

Logs_Doc :: struct {
	logs: []Logs_Entry `cbor:"logs"`,
}

Twitter_Metadata :: struct {
	result_type:       string `cbor:"result_type"`,
	iso_language_code: string `cbor:"iso_language_code"`,
}

Twitter_User_Full :: struct {
	id:               i64           `cbor:"id"`,
	id_str:           string        `cbor:"id_str"`,
	name:             string        `cbor:"name"`,
	screen_name:      string        `cbor:"screen_name"`,
	location:         string        `cbor:"location"`,
	description:      string        `cbor:"description"`,
	url:              Maybe(string) `cbor:"url"`,
	protected:        bool          `cbor:"protected"`,
	followers_count:  i64           `cbor:"followers_count"`,
	friends_count:    i64           `cbor:"friends_count"`,
	listed_count:     i64           `cbor:"listed_count"`,
	created_at:       string        `cbor:"created_at"`,
	favourites_count: i64           `cbor:"favourites_count"`,
	utc_offset:       Maybe(i64)    `cbor:"utc_offset"`,
	time_zone:        Maybe(string) `cbor:"time_zone"`,
	geo_enabled:      bool          `cbor:"geo_enabled"`,
	verified:         bool          `cbor:"verified"`,
	statuses_count:   i64           `cbor:"statuses_count"`,
	lang:             string        `cbor:"lang"`,
}

Twitter_Status :: struct {
	metadata:                Twitter_Metadata  `cbor:"metadata"`,
	created_at:              string            `cbor:"created_at"`,
	id:                      i64               `cbor:"id"`,
	id_str:                  string            `cbor:"id_str"`,
	text:                    string            `cbor:"text"`,
	source:                  string            `cbor:"source"`,
	truncated:               bool              `cbor:"truncated"`,
	in_reply_to_status_id:   Maybe(i64)        `cbor:"in_reply_to_status_id"`,
	in_reply_to_user_id:     Maybe(i64)        `cbor:"in_reply_to_user_id"`,
	in_reply_to_screen_name: Maybe(string)     `cbor:"in_reply_to_screen_name"`,
	user:                    Twitter_User_Full `cbor:"user"`,
	retweet_count:           i64               `cbor:"retweet_count"`,
	favorite_count:          i64               `cbor:"favorite_count"`,
	favorited:               bool              `cbor:"favorited"`,
	retweeted:               bool              `cbor:"retweeted"`,
	lang:                    string            `cbor:"lang"`,
}

Twitter_Search_Meta :: struct {
	completed_in: f64    `cbor:"completed_in"`,
	max_id:       i64    `cbor:"max_id"`,
	max_id_str:   string `cbor:"max_id_str"`,
	next_results: string `cbor:"next_results"`,
	query:        string `cbor:"query"`,
	refresh_url:  string `cbor:"refresh_url"`,
	count:        i32    `cbor:"count"`,
	since_id:     i64    `cbor:"since_id"`,
	since_id_str: string `cbor:"since_id_str"`,
}

Twitter_Doc :: struct {
	statuses:        []Twitter_Status    `cbor:"statuses"`,
	search_metadata: Twitter_Search_Meta `cbor:"search_metadata"`,
}

Citm_Event :: struct {
	description: Maybe(string) `cbor:"description"`,
	id:          i64           `cbor:"id"`,
	logo:        Maybe(string) `cbor:"logo"`,
	name:        string        `cbor:"name"`,
	subTopicIds: []i64         `cbor:"subTopicIds"`,
	subjectCode: Maybe(string) `cbor:"subjectCode"`,
	subtitle:    Maybe(string) `cbor:"subtitle"`,
	topicIds:    []i64         `cbor:"topicIds"`,
}

Citm_Price :: struct {
	amount:                i64 `cbor:"amount"`,
	audienceSubCategoryId: i64 `cbor:"audienceSubCategoryId"`,
	seatCategoryId:        i64 `cbor:"seatCategoryId"`,
}

Citm_Area :: struct {
	areaId:   i64   `cbor:"areaId"`,
	blockIds: []i64 `cbor:"blockIds"`,
}

Citm_Seat_Category :: struct {
	areas:          []Citm_Area `cbor:"areas"`,
	seatCategoryId: i64         `cbor:"seatCategoryId"`,
}

Citm_Performance :: struct {
	eventId:        i64                  `cbor:"eventId"`,
	id:             i64                  `cbor:"id"`,
	logo:           Maybe(string)        `cbor:"logo"`,
	name:           Maybe(string)        `cbor:"name"`,
	prices:         []Citm_Price         `cbor:"prices"`,
	seatCategories: []Citm_Seat_Category `cbor:"seatCategories"`,
	seatMapImage:   Maybe(string)        `cbor:"seatMapImage"`,
	start:          i64                  `cbor:"start"`,
	venueCode:      string               `cbor:"venueCode"`,
}

Citm_Doc :: struct {
	areaNames:                map[string]string     `cbor:"areaNames"`,
	audienceSubCategoryNames: map[string]string     `cbor:"audienceSubCategoryNames"`,
	blockNames:               map[string]string     `cbor:"blockNames"`,
	events:                   map[string]Citm_Event `cbor:"events"`,
	performances:             []Citm_Performance    `cbor:"performances"`,
	seatCategoryNames:        map[string]string     `cbor:"seatCategoryNames"`,
	subTopicNames:            map[string]string     `cbor:"subTopicNames"`,
	subjectNames:             map[string]string     `cbor:"subjectNames"`,
	topicNames:               map[string]string     `cbor:"topicNames"`,
	topicSubTopics:           map[string][]i64      `cbor:"topicSubTopics"`,
	venueNames:               map[string]string     `cbor:"venueNames"`,
}

Unmarshal_Case :: struct($T: typeid) {
	src:    []u8,
	plan:   ^cbor.Plan,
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
	err := cbor.unmarshal(c.src, &val, .Cbor, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		probe_fail("cbor probe: unmarshal failed: %v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return count * 31 + sum * 17 + 1
}

parity_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> string {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := cbor.unmarshal(c.src, &val, .Cbor, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("count=%d sum=%d", count, sum)
}

Marshal_Case :: struct($T: typeid) {
	val:      ^T,
	plan:     ^cbor.Plan,
	spec:     cbor.Spec,
	has_maps: bool,
}

bench_marshal :: proc(c: ^Marshal_Case($T)) -> u64 {
	out, err := cbor.marshal(c.val, c.spec, {}, c.plan, context.allocator)
	if err != nil || len(out) == 0 {
		probe_fail("cbor probe: marshal failed: err=%v len=%d", err, len(out))
	}
	defer delete(out)
	return map_bytes_checksum(out) if c.has_maps else bytes_checksum(out)
}

parity_marshal :: proc(c: ^Marshal_Case($T)) -> string {
	out, err := cbor.marshal(c.val, c.spec, {}, c.plan, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	if c.has_maps {
		return fmt.tprintf("bytes=%d first=%d last=%d", len(out), out[0], out[len(out) - 1])
	}
	return fmt.tprintf("bytes=%d chk=%016x", len(out), bytes_checksum(out))
}

run_typed_group :: proc(fixtures: string) {
	if !bench.selected(
		"unmarshal_logs_borrow", "unmarshal_logs_copy",
		"unmarshal_twitter_borrow", "unmarshal_citm_borrow",
		"marshal_logs_cbor", "marshal_logs_pref", "marshal_logs_det",
		"marshal_twitter_cbor", "marshal_twitter_det",
		"marshal_citm_cbor", "marshal_citm_det",
	) {
		return
	}

	if bench.selected("unmarshal_logs_borrow", "unmarshal_logs_copy", "marshal_logs_cbor", "marshal_logs_pref", "marshal_logs_det") {
		src := read_fixture(fixtures, "logs.cbor")
		defer delete(src)
		plan, perr := cbor.plan_make(Logs_Doc)
		if perr != nil {
			probe_fail("cbor probe: plan_make Logs_Doc failed: %v", perr)
		}
		defer cbor.plan_destroy(&plan)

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
		if bench.selected("marshal_logs_cbor", "marshal_logs_pref", "marshal_logs_det") {
			mem.dynamic_arena_reset(&arena)
			val: Logs_Doc
			if uerr := cbor.unmarshal(src, &val, .Cbor, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("cbor probe: unmarshal logs for marshal failed: %v", uerr)
			}
			for entry in ([?]struct{name: string, spec: cbor.Spec}{
				{"marshal_logs_cbor", .Cbor},
				{"marshal_logs_pref", .Preferred},
				{"marshal_logs_det", .Deterministic},
			}) {
				if !bench.selected(entry.name) {
					continue
				}
				probe_out, merr := cbor.marshal(&val, entry.spec, {}, &plan, context.allocator)
				if merr != nil {
					probe_fail("cbor probe: %s setup failed: %v", entry.name, merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Logs_Doc){val = &val, plan = &plan, spec = entry.spec}
				bench.run_with(entry.name, nbytes, &mc, bench_marshal, parity_marshal)
			}
		}
	}

	if bench.selected("unmarshal_twitter_borrow", "marshal_twitter_cbor", "marshal_twitter_det") {
		src := read_fixture(fixtures, "twitter.cbor")
		defer delete(src)
		plan, perr := cbor.plan_make(Twitter_Doc)
		if perr != nil {
			probe_fail("cbor probe: plan_make Twitter_Doc failed: %v", perr)
		}
		defer cbor.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_twitter_borrow") {
			c := Unmarshal_Case(Twitter_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_twitter_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_twitter_cbor", "marshal_twitter_det") {
			mem.dynamic_arena_reset(&arena)
			val: Twitter_Doc
			if uerr := cbor.unmarshal(src, &val, .Cbor, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("cbor probe: unmarshal twitter for marshal failed: %v", uerr)
			}
			for entry in ([?]struct{name: string, spec: cbor.Spec}{
				{"marshal_twitter_cbor", .Cbor},
				{"marshal_twitter_det", .Deterministic},
			}) {
				if !bench.selected(entry.name) {
					continue
				}
				probe_out, merr := cbor.marshal(&val, entry.spec, {}, &plan, context.allocator)
				if merr != nil {
					probe_fail("cbor probe: %s setup failed: %v", entry.name, merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Twitter_Doc){val = &val, plan = &plan, spec = entry.spec}
				bench.run_with(entry.name, nbytes, &mc, bench_marshal, parity_marshal)
			}
		}
	}

	if bench.selected("unmarshal_citm_borrow", "marshal_citm_cbor", "marshal_citm_det") {
		src := read_fixture(fixtures, "citm.cbor")
		defer delete(src)
		plan, perr := cbor.plan_make(Citm_Doc)
		if perr != nil {
			probe_fail("cbor probe: plan_make Citm_Doc failed: %v", perr)
		}
		defer cbor.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_citm_borrow") {
			c := Unmarshal_Case(Citm_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_citm_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_citm_cbor", "marshal_citm_det") {
			mem.dynamic_arena_reset(&arena)
			val: Citm_Doc
			if uerr := cbor.unmarshal(src, &val, .Cbor, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("cbor probe: unmarshal citm for marshal failed: %v", uerr)
			}
			for entry in ([?]struct{name: string, spec: cbor.Spec}{
				{"marshal_citm_cbor", .Cbor},
				{"marshal_citm_det", .Deterministic},
			}) {
				if !bench.selected(entry.name) {
					continue
				}
				probe_out, merr := cbor.marshal(&val, entry.spec, {}, &plan, context.allocator)
				if merr != nil {
					probe_fail("cbor probe: %s setup failed: %v", entry.name, merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Citm_Doc){val = &val, plan = &plan, spec = entry.spec, has_maps = entry.spec == .Cbor}
				bench.run_with(entry.name, nbytes, &mc, bench_marshal, parity_marshal)
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Group 5: Document Write (CBOR -> CBOR & JSON -> CBOR)
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	spec: cbor.Spec,
	opts: cbor.Write_Options,
}

bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := cbor.write(c.doc, c.spec, c.opts, context.allocator)
	if err != nil || len(out) == 0 {
		probe_fail("cbor probe: write failed: err=%v len=%d", err, len(out))
	}
	defer delete(out)
	return bytes_checksum(out)
}

parity_write :: proc(c: ^Write_Case) -> string {
	out, _, err := cbor.write(c.doc, c.spec, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d chk=%016x", len(out), bytes_checksum(out))
}

run_write_group :: proc(fixtures: string) {
	if !bench.selected(
		"write_logs_cbor", "write_logs_pref", "write_logs_det",
		"write_twitter_pref", "write_citm_pref",
		"write_json_logs_cbor", "write_json_logs_pref",
	) {
		return
	}

	if bench.selected("write_logs_cbor", "write_logs_pref", "write_logs_det") {
		src := read_fixture(fixtures, "logs.cbor")
		defer delete(src)
		doc, berr := cbor.build(src, .Cbor, {}, context.allocator)
		if berr != nil {
			probe_fail("cbor probe: build logs.cbor for write failed: %v", berr)
		}
		defer cbor.destroy(&doc)

		for entry in ([?]struct{name: string, spec: cbor.Spec}{
			{"write_logs_cbor", .Cbor},
			{"write_logs_pref", .Preferred},
			{"write_logs_det", .Deterministic},
		}) {
			if !bench.selected(entry.name) {
				continue
			}
			wc := Write_Case{doc = &doc, spec = entry.spec}
			out, _, werr := cbor.write(&doc, entry.spec, {}, context.allocator)
			if werr != nil {
				probe_fail("cbor probe: %s setup failed: %v", entry.name, werr)
			}
			nbytes := len(out)
			delete(out)
			bench.run_with(entry.name, nbytes, &wc, bench_write, parity_write)
		}
	}

	if bench.selected("write_twitter_pref") {
		src := read_fixture(fixtures, "twitter.cbor")
		defer delete(src)
		doc, berr := cbor.build(src, .Cbor, {}, context.allocator)
		if berr != nil {
			probe_fail("cbor probe: build twitter.cbor for write failed: %v", berr)
		}
		defer cbor.destroy(&doc)
		wc := Write_Case{doc = &doc, spec = .Preferred}
		out, _, werr := cbor.write(&doc, .Preferred, {}, context.allocator)
		if werr != nil {
			probe_fail("cbor probe: write_twitter_pref setup failed: %v", werr)
		}
		nbytes := len(out)
		delete(out)
		bench.run_with("write_twitter_pref", nbytes, &wc, bench_write, parity_write)
	}

	if bench.selected("write_citm_pref") {
		src := read_fixture(fixtures, "citm.cbor")
		defer delete(src)
		doc, berr := cbor.build(src, .Cbor, {}, context.allocator)
		if berr != nil {
			probe_fail("cbor probe: build citm.cbor for write failed: %v", berr)
		}
		defer cbor.destroy(&doc)
		wc := Write_Case{doc = &doc, spec = .Preferred}
		out, _, werr := cbor.write(&doc, .Preferred, {}, context.allocator)
		if werr != nil {
			probe_fail("cbor probe: write_citm_pref setup failed: %v", werr)
		}
		nbytes := len(out)
		delete(out)
		bench.run_with("write_citm_pref", nbytes, &wc, bench_write, parity_write)
	}

	if bench.selected("write_json_logs_cbor", "write_json_logs_pref") {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		doc, berr := json.build(src, .Json, {}, context.allocator)
		if berr != nil {
			probe_fail("cbor probe: build logs.json for write failed: %v", berr)
		}
		defer json.destroy(&doc)

		for entry in ([?]struct{name: string, spec: cbor.Spec}{
			{"write_json_logs_cbor", .Cbor},
			{"write_json_logs_pref", .Preferred},
		}) {
			if !bench.selected(entry.name) {
				continue
			}
			wc := Write_Case{doc = &doc, spec = entry.spec}
			out, _, werr := cbor.write(&doc, entry.spec, {}, context.allocator)
			if werr != nil {
				probe_fail("cbor probe: %s setup failed: %v", entry.name, werr)
			}
			nbytes := len(out)
			delete(out)
			bench.run_with(entry.name, nbytes, &wc, bench_write, parity_write)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 6: Byte-Preserving Edit & Splice
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	ov:   ^cbor.Overlay,
	spec: cbor.Spec,
}

bench_edit_commit :: proc(c: ^Edit_Case) -> u64 {
	res, err := cbor.commit(c.ov, c.spec, {}, context.allocator)
	if err != nil || len(res.bytes) == 0 {
		probe_fail("cbor probe: edit commit failed: err=%v len=%d", err, len(res.bytes))
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes) * 31 + u64(len(res.splices)) + 1
}

parity_edit_commit :: proc(c: ^Edit_Case) -> string {
	res, err := cbor.commit(c.ov, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d splices=%d chk=%016x", len(res.bytes), len(res.splices), bytes_checksum(res.bytes))
}

bench_edit_splice :: proc(c: ^Edit_Case) -> u64 {
	doc, res, err := cbor.commit_document(c.ov, c.spec, {}, context.allocator)
	if err != nil || len(doc.nodes) == 0 || len(res.bytes) == 0 {
		probe_fail("cbor probe: edit splice failed: err=%v nodes=%d bytes=%d", err, len(doc.nodes), len(res.bytes))
	}
	defer cbor.destroy(&doc)
	defer edit.destroy_commit_result(&res)
	return u64(len(doc.nodes)) * 31 + bytes_checksum(res.bytes) * 17 + doc.root_close + 1
}

parity_edit_splice :: proc(c: ^Edit_Case) -> string {
	doc, res, err := cbor.commit_document(c.ov, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer cbor.destroy(&doc)
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d nodes=%d root_close=%d", len(res.bytes), len(doc.nodes), doc.root_close)
}

run_edit_group :: proc(fixtures: string) {
	if !bench.selected("edit_commit_logs", "edit_splice_logs") {
		return
	}
	src := read_fixture(fixtures, "logs.cbor")
	defer delete(src)
	doc, berr := cbor.build(src, .Cbor, {}, context.allocator)
	if berr != nil {
		probe_fail("cbor probe: build logs.cbor for edit failed: %v", berr)
	}
	defer cbor.destroy(&doc)

	ov: cbor.Overlay
	if ierr := cbor.edit_init(&ov, &doc, context.allocator); ierr != nil {
		probe_fail("cbor probe: edit_init failed: %v", ierr)
	}
	defer cbor.edit_destroy(&ov)

	arr, p := cbor.member(cbor.Reader{doc = &doc}, cbor.ROOT, "logs")
	if p != .Found {
		probe_fail("cbor probe: logs.cbor missing root.logs")
	}
	n_elems, lp, lerr := cbor.length(cbor.Reader{doc = &doc}, arr, context.allocator)
	if lerr != nil || lp != .Found || n_elems <= 0 {
		probe_fail("cbor probe: logs.cbor empty logs array: p=%v err=%v", lp, lerr)
	}
	stride := max(n_elems / EDIT_STEPS, 1)
	for i in 0 ..< EDIT_STEPS {
		idx := min(i * stride, n_elems - 1)
		if _, e1 := edit.set_path(&ov, {tape.Name("logs"), tape.Index(idx), tape.Name("status")}, edit.val_int(201)); e1 != nil {
			probe_fail("cbor probe: edit set status failed: %v", e1)
		}
		if _, e2 := edit.set_path(&ov, {tape.Name("logs"), tape.Index(idx), tape.Name("service")}, edit.val_string("edge-gw")); e2 != nil {
			probe_fail("cbor probe: edit set service failed: %v", e2)
		}
	}

	c := Edit_Case{ov = &ov, spec = .Cbor}
	bench.run_with("edit_commit_logs", len(src), &c, bench_edit_commit, parity_edit_commit)
	bench.run_with("edit_splice_logs", len(src), &c, bench_edit_splice, parity_edit_splice)
}

// ---------------------------------------------------------------------------
// Group 7: Records (RFC 8742 Concatenated CBOR Sequence)
// ---------------------------------------------------------------------------

Records_Check_Case :: struct {
	src: []u8,
}

bench_records_check :: proc(c: ^Records_Check_Case) -> u64 {
	r := cbor.records_open(c.src, .Concatenated, .Cbor)
	defer tape.destroy_records(&r)
	bad_buf: [RECORD_BATCH]tape.Record
	bad_total: u64
	for {
		n := cbor.records_validate(&r, bad_buf[:], context.allocator)
		bad_total += u64(n)
		if n < len(bad_buf) {
			break
		}
	}
	if r.err != nil || bad_total != 0 || r.index == 0 {
		probe_fail("cbor probe: records_check failed: err=%v bad=%d count=%d", r.err, bad_total, r.index)
	}
	return r.index * 31 + bad_total + 1
}

parity_records_check :: proc(c: ^Records_Check_Case) -> string {
	r := cbor.records_open(c.src, .Concatenated, .Cbor)
	defer tape.destroy_records(&r)
	bad_buf: [RECORD_BATCH]tape.Record
	bad_total: u64
	for {
		n := cbor.records_validate(&r, bad_buf[:], context.allocator)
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
	r := cbor.records_open(c.src, .Concatenated, .Cbor)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := cbor.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			if recs[i].err != nil {
				probe_fail("cbor probe: records_scan record err=%v", recs[i].err)
			}
			total_recs += 1
			total_nodes += u64(len(docs[i].nodes))
		}
		if n < len(recs) {
			break
		}
	}
	if r.err != nil || total_recs == 0 {
		probe_fail("cbor probe: records_scan failed: err=%v recs=%d", r.err, total_recs)
	}
	return total_recs * 31 + total_nodes * 17 + 1
}

parity_records_scan :: proc(c: ^Records_Scan_Case) -> string {
	r := cbor.records_open(c.src, .Concatenated, .Cbor)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := cbor.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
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

run_records_group :: proc(fixtures: string) {
	if !bench.selected("records_check_logs", "records_build_logs", "records_scan_logs") {
		return
	}
	src := read_fixture(fixtures, "logs.seq.cbor")
	defer delete(src)

	c_chk := Records_Check_Case{src = src}
	bench.run_with("records_check_logs", len(src), &c_chk, bench_records_check, parity_records_check)

	if bench.selected("records_build_logs") {
		dem_all, derr := cbor.demand_of([][]tape.Step{{}}, allocator = context.allocator)
		if derr != nil {
			probe_fail("cbor probe: demand_of records_build_logs failed: %v", derr)
		}
		defer cbor.destroy(&dem_all)
		c_bld := Records_Scan_Case{src = src, demand = dem_all}
		bench.run_with("records_build_logs", len(src), &c_bld, bench_records_scan, parity_records_scan)
	}

	if bench.selected("records_scan_logs") {
		p_id := [1]tape.Step{tape.Name("id")}
		p_status := [1]tape.Step{tape.Name("status")}
		p_bytes := [1]tape.Step{tape.Name("bytes")}
		dem_fields, derr := cbor.demand_of([][]tape.Step{p_id[:], p_status[:], p_bytes[:]}, allocator = context.allocator)
		if derr != nil {
			probe_fail("cbor probe: demand_of records_scan_logs failed: %v", derr)
		}
		defer cbor.destroy(&dem_fields)
		c_scn := Records_Scan_Case{src = src, demand = dem_fields}
		bench.run_with("records_scan_logs", len(src), &c_scn, bench_records_scan, parity_records_scan)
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
	res := cbor.check(c.src, c.plan, .Cbor, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid {
		probe_fail("cbor probe: check_stream failed: err=%v", res.err)
	}
	return u64(len(c.src)) * 31 + 1
}

parity_check_stream :: proc(c: ^Schema_Stream_Case) -> string {
	res := cbor.check(c.src, c.plan, .Cbor, {}, nil, context.allocator)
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
		probe_fail("cbor probe: build schema %s failed: %v", schema_rel, berr)
	}
	defer json.destroy(&sdoc)

	comp, serr := schema.compile_document(&sdoc, tape.ROOT, {}, context.allocator)
	if serr.kind != .None {
		probe_fail("cbor probe: compile schema %s failed: %v %s", schema_rel, serr.kind, serr.message)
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
	run_check_stream_one("check_stream_logs", fixtures, "schema/logs.document.schema.json", "logs.cbor")
	run_check_stream_one("check_stream_twitter", fixtures, "schema/twitter.schema.json", "twitter.cbor")
	run_check_stream_one("check_stream_citm", fixtures, "schema/citm.schema.json", "citm.cbor")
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

Model_Logs_Case :: struct {
	reg:       model.Registry,
	m:         model.Model(Model_Log_Record),
	seq_src:   []u8,
	items:     [][]u8,
	total_len: int,
	values:    []Model_Log_Record,
	spec:      cbor.Spec,
	hold:      mem.Dynamic_Arena,
	arena:     mem.Dynamic_Arena,
	alloc:     runtime.Allocator,
}

bench_model_load :: proc(c: ^Model_Logs_Case) -> u64 {
	accepted, sum: u64
	for item in c.items {
		v: Model_Log_Record
		if lerr := cbor.load(&c.m, item, &v, .Cbor, nil, {}, c.alloc); lerr != nil {
			probe_fail("cbor probe: model load failed: %v", lerr)
		}
		accepted += 1
		sum += u64(v.bytes)
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return sum * 31 + accepted + 1
}

parity_model_load :: proc(c: ^Model_Logs_Case) -> string {
	accepted, sum: u64
	for item in c.items {
		v: Model_Log_Record
		if lerr := cbor.load(&c.m, item, &v, .Cbor, nil, {}, c.alloc); lerr != nil {
			return fmt.tprintf("err=%v", lerr)
		}
		accepted += 1
		sum += u64(v.bytes)
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("accepted=%d sum=%d", accepted, sum)
}

bench_model_dump :: proc(c: ^Model_Logs_Case) -> u64 {
	total_bytes: u64
	for &v in c.values {
		out, derr := cbor.dump(&c.m, &v, c.spec, {}, {}, nil, c.alloc)
		if derr != nil || len(out) == 0 {
			probe_fail("cbor probe: model dump (%v) failed: %v", c.spec, derr)
		}
		total_bytes += u64(len(out))
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return total_bytes * 31 + u64(len(c.values)) + 1
}

parity_model_dump :: proc(c: ^Model_Logs_Case) -> string {
	total_bytes: u64
	for &v in c.values {
		out, derr := cbor.dump(&c.m, &v, c.spec, {}, {}, nil, c.alloc)
		if derr != nil {
			return fmt.tprintf("err=%v", derr)
		}
		total_bytes += u64(len(out))
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("records=%d bytes=%d", len(c.values), total_bytes)
}

run_model_group :: proc(fixtures: string) {
	if !bench.selected("model_load_logs", "model_dump_logs", "model_dump_logs_pref") {
		return
	}
	c: Model_Logs_Case
	mem.dynamic_arena_init(&c.hold, context.allocator, context.allocator, ARENA_BLOCK)
	mem.dynamic_arena_init(&c.arena, context.allocator, context.allocator, ARENA_BLOCK)
	defer {
		model.destroy(&c.m)
		model.destroy(&c.reg)
		delete(c.values)
		delete(c.items)
		delete(c.seq_src)
		mem.dynamic_arena_destroy(&c.hold)
		mem.dynamic_arena_destroy(&c.arena)
	}
	c.alloc = mem.dynamic_arena_allocator(&c.arena)

	if rerr := model.register_default(&c.reg, Model_Log_Record, "region", "local"); rerr != nil {
		probe_fail("cbor probe: model register_default failed: %v", rerr)
	}
	m, cerr := model.compile(&c.reg, Model_Log_Record)
	if cerr != nil {
		probe_fail("cbor probe: model compile failed: %v", cerr)
	}
	c.m = m

	c.seq_src = read_fixture(fixtures, "logs.seq.cbor")
	// Slice first ~MODEL_FILE_BYTES worth of individual CBOR items from logs.seq.cbor.
	items := make([dynamic][]u8)
	r := cbor.records_open(c.seq_src, .Concatenated, .Cbor)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	dem, derr := cbor.demand_of([][]tape.Step{{}}, allocator = context.allocator)
	if derr != nil {
		probe_fail("cbor probe: model demand_of failed: %v", derr)
	}
	defer cbor.destroy(&dem)
	for c.total_len < MODEL_FILE_BYTES {
		n := cbor.records_scan(&r, &dem, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			if recs[i].err != nil {
				probe_fail("cbor probe: logs.seq.cbor record err=%v", recs[i].err)
			}
			item := c.seq_src[recs[i].lo:recs[i].hi]
			append(&items, item)
			c.total_len += len(item)
			if c.total_len >= MODEL_FILE_BYTES {
				break
			}
		}
		if n < len(recs) {
			break
		}
	}
	c.items = items[:]

	if bench.selected("model_load_logs") {
		bench.run_with("model_load_logs", c.total_len, &c, bench_model_load, parity_model_load)
	}
	if bench.selected("model_dump_logs", "model_dump_logs_pref") {
		hold := mem.dynamic_arena_allocator(&c.hold)
		c.values = make([]Model_Log_Record, len(c.items))
		for item, i in c.items {
			if lerr := cbor.load(&c.m, item, &c.values[i], .Cbor, nil, {}, hold); lerr != nil {
				probe_fail("cbor probe: model setup load[%d] failed: %v", i, lerr)
			}
			free_all(context.temp_allocator)
		}
		if bench.selected("model_dump_logs") {
			c.spec = .Cbor
			bench.run_with("model_dump_logs", c.total_len, &c, bench_model_dump, parity_model_dump)
		}
		if bench.selected("model_dump_logs_pref") {
			c.spec = .Preferred
			bench.run_with("model_dump_logs_pref", c.total_len, &c, bench_model_dump, parity_model_dump)
		}
	}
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
			probe_fail("cbor probe: pool_init failed: %v", perr)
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
	run_records_group(fixtures)
	run_check_stream_group(fixtures)
	run_model_group(fixtures)
}
