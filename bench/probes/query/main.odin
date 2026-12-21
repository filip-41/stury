package query_probe

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:unicode/utf8"
import bench "bench:harness"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/query"

// The query operations a jq program spends its time in, over documents read from the bench fixtures (the first
// argument, `bench/fixtures` by default) by a mock JSON walk: reads of members through document values, sorts,
// groups, extremes, JSON text, deep copies, hashing, text natives, regex searches, joins, updates, time, digests,
// encodings, statistics and numbers. Each case does its job over every record of `logs.json` unless it names
// another fixture, and gives back every value it made.

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

// ---------------------------------------------------------------------------
// Mock JSON
// ---------------------------------------------------------------------------

@(rodata)
MOCK_RULES := tape.Rules {
	format  = "mock",
	details = {{}, {"bad_syntax", "Bad mock syntax"}},
}

@(rodata)
MOCK := tape.Format {
	name      = "mock",
	id        = tape.Format_Id(200),
	caps      = {.Rewalk, .Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

mock_bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (head, tail: u8) {
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) #no_bounds_check {
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	out := 0
	for i := 0; i < len(raw); {
		if raw[i] != '\\' {
			buf[out] = raw[i]
			out += 1
			i += 1
			continue
		}
		r, n := spell.string_escape(([^]u8)(raw_data(raw))[i:], len(raw) - i)
		if n == 0 {
			return "", false
		}
		bytes, w := utf8.encode_rune(r)
		copy(buf[out:], bytes[:w])
		out += w
		i += n
	}
	return string(buf[:out]), true
}

mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	num, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return num
}

mock_key_text :: proc "contextless" (src: []u8, t: tape.Token, buf: []u8) -> []u8 {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return src[t.lo:][:t.n]
	}
	s, _ := mock_decode(src, t, buf, nil)
	return transmute([]u8)s
}

mock_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	a_buf, b_buf: [256]u8
	return string(mock_key_text(src, t, a_buf[:])) == string(mock_key_text(other, o, b_buf[:]))
}

mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	buf: [256]u8
	return tape.text_hash(mock_key_text(src, t, buf[:]), seed)
}

mock_bound :: proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 2
}

Walk :: struct {
	src:      []u8,
	pos, end: u64,
	h:        ^build.Builder,
	regs:     ^hook.Regs,
	res:      hook.Walk_Result,
}

walk_ws :: proc "contextless" (w: ^Walk) {
	for w.pos < w.end && (w.src[w.pos] == ' ' || w.src[w.pos] == '\t' || w.src[w.pos] == '\n' || w.src[w.pos] == '\r') {
		w.pos += 1
	}
}

walk_fail :: proc "contextless" (w: ^Walk) -> bool {
	w.res = hook.walk_result(w.pos, u8(tape.Fault_Kind.Bad_Char))
	return false
}

walk_emit :: proc "contextless" (w: ^Walk, t: tape.Token) -> bool {
	act: hook.Action
	w.regs^, act = build.builder_hook(w.h, w.regs^, t)
	if act == .Stop {
		w.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
		return false
	}
	return true
}

walk_string :: proc "contextless" (w: ^Walk, role: tape.Role) -> bool {
	if w.pos >= w.end || w.src[w.pos] != '"' {
		return walk_fail(w)
	}
	w.pos += 1
	lo := w.pos
	spelling := tape.SPELLING_QUOTED
	for w.pos < w.end && w.src[w.pos] != '"' {
		if w.src[w.pos] == '\\' {
			spelling |= tape.SPELLING_DECODE
			w.pos += 1
		}
		w.pos += 1
	}
	if w.pos >= w.end {
		return walk_fail(w)
	}
	t := tape.Token{lo = lo, n = u32(w.pos - lo), kind = .String, role = role, spelling = spelling}
	w.pos += 1
	return walk_emit(w, t)
}

walk_value :: proc "contextless" (w: ^Walk) -> bool #no_bounds_check {
	walk_ws(w)
	if w.pos >= w.end {
		return walk_fail(w)
	}
	switch c := w.src[w.pos]; c {
	case '{', '[':
		kind := tape.Kind.Object if c == '{' else .Array
		close := u8('}' if c == '{' else ']')
		if !walk_emit(w, {lo = w.pos, n = 1, kind = kind, role = .Value}) {
			return false
		}
		w.pos += 1
		for first := true; ; first = false {
			walk_ws(w)
			if w.pos >= w.end {
				return walk_fail(w)
			}
			if w.src[w.pos] == close {
				break
			}
			if !first {
				if w.src[w.pos] != ',' {
					return walk_fail(w)
				}
				w.pos += 1
				walk_ws(w)
			}
			if kind == .Object {
				if !walk_string(w, .Key) {
					return false
				}
				walk_ws(w)
				if w.pos >= w.end || w.src[w.pos] != ':' {
					return walk_fail(w)
				}
				w.pos += 1
			}
			if !walk_value(w) {
				return false
			}
		}
		if !walk_emit(w, {lo = w.pos, n = 1, kind = .End, role = .Value}) {
			return false
		}
		w.pos += 1
		return true
	case '"':
		return walk_string(w, .Value)
	case 't', 'f', 'n':
		word := "true" if c == 't' else "false" if c == 'f' else "null"
		kind := tape.Kind.True if c == 't' else .False if c == 'f' else .Null
		if w.pos + u64(len(word)) > w.end || string(w.src[w.pos:][:len(word)]) != word {
			return walk_fail(w)
		}
		t := tape.Token{lo = w.pos, n = u32(len(word)), kind = kind, role = .Value}
		w.pos += u64(len(word))
		return walk_emit(w, t)
	case '-', '0' ..= '9':
		base := ([^]u8)(raw_data(w.src))
		q, spelling, fault := tape.number_scan(base[w.pos:], base[w.end:], true, false)
		if fault != .None {
			return walk_fail(w)
		}
		lo := w.pos
		w.pos = u64(uintptr(q) - uintptr(base))
		return walk_emit(w, {lo = lo, n = u32(w.pos - lo), kind = .Number, role = .Value, spelling = u16(spelling)})
	}
	return walk_fail(w)
}

walk_build :: proc "contextless" (src: []u8, _: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	w := Walk{src = src, end = u64(len(src)), h = h, regs = regs}
	if !walk_value(&w) {
		at, err, _ := hook.walk_error(w.res, &MOCK_RULES)
		return at, err, false
	}
	root_close := w.pos
	walk_ws(&w)
	if w.pos < w.end {
		return w.pos, tape.Fault{at = w.pos, rules = &MOCK_RULES, kind = .Bad_Char}, false
	}
	return root_close, nil, false
}

read_doc :: proc(src: []u8) -> tape.Document {
	doc, err := build.read_build(src, &MOCK, &MOCK_RULES, {}, context.allocator, mock_bound, walk_build, build.builder_finish_dups)
	if err != nil {
		probe_fail("fixture does not read: %v", err)
	}
	return doc
}

read_fixture :: proc(fixtures, name: string) -> []u8 {
	path := fmt.tprintf("%s/%s", fixtures, name)
	src, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		probe_fail("missing fixture %s", path)
	}
	return src
}

// ---------------------------------------------------------------------------
// Data
// ---------------------------------------------------------------------------

Data :: struct {
	h:        query.Heap,
	logs_src: []u8,
	logs_doc: query.Value, // the whole `logs.json` document
	logs:     query.Value, // its array of records, read through the document
	built:    query.Value, // the same array, built
	durs:     query.Value, // an array of each record's `duration_ms`
	wide_src: []u8,
	wide:     query.Value, // `wide.json`, one object of many members
	text_src: []u8,
	texts:    query.Value, // `utf8.json`'s records
	esc_src:  []u8,
	escaped:  query.Value, // `escape.json`'s records
	regexes:  query.Regex_Cache,
	re:       ^query.Regex,
	services: query.Value, // one record per service, to join with
	appends:  query.Value, // a JSON Patch of `APPENDS` `add /items/-` ops
	empty:    query.Value, // `{"items": []}`, the document `appends` patches
}

APPENDS :: 16384

@(private = "file")
check :: #force_inline proc(s: query.Status, what: string) {
	if s != .Ok {
		probe_fail("%s failed", what)
	}
}

@(private = "file")
member :: #force_inline proc(d: ^Data, v: query.Value, key: string) -> query.Value {
	m, s := query.member(&d.h, v, key)
	check(s, key)
	return m
}

// The array of `key` of each record of `xs`.
@(private = "file")
keys_by :: proc(d: ^Data, xs: query.Value, key: string) -> query.Value {
	n := query.length_of(&d.h, xs)
	ks, s := query.make_array(&d.h, n)
	check(s, "keys")
	for i in 0 ..< n {
		x, es := query.element(&d.h, xs, i)
		check(es, "element")
		check(query.append_owned(&d.h, &ks, member(d, x, key)), "append")
		query.release(&d.h, x)
	}
	return ks
}

// Calls `each(d, record)` on each record of `xs` and sums what it gives.
@(private = "file")
each :: proc(d: ^Data, xs: query.Value, each: proc(d: ^Data, x: query.Value) -> u64) -> (sum: u64) {
	c, s := query.cursor_open(&d.h, xs)
	check(s, "cursor")
	defer query.cursor_close(&c)
	for {
		_, x, more, ns := query.cursor_next(&d.h, &c)
		check(ns, "cursor")
		if !more {
			return
		}
		sum += each(d, x)
		query.release(&d.h, x)
	}
}

@(private = "file")
gone :: #force_inline proc(d: ^Data, v: query.Value) -> u64 {
	n := u64(query.length_of(&d.h, v))
	query.release(&d.h, v)
	return n
}

// ---------------------------------------------------------------------------
// Cases
// ---------------------------------------------------------------------------

// `[.logs[] | select(.level == "error")] | length` and `map(.status) | add`, as values of the document.
case_members :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		level, status := member(d, x, "level"), member(d, x, "status")
		defer query.release(&d.h, level)
		defer query.release(&d.h, status)
		n, _ := query.as_i64(status)
		return u64(n) + (1 << 32 if query.text_of(level) == "error" else 0)
	})
}

// `sort_by(.duration_ms)`.
case_sort_by :: proc(d: ^Data) -> u64 {
	keys := keys_by(d, d.logs, "duration_ms")
	defer query.release(&d.h, keys)
	r, s := query.sort_by(&d.h, d.logs, keys)
	check(s, "sort_by")
	return gone(d, r)
}

// `sort`, of whole records.
case_sort :: proc(d: ^Data) -> u64 {
	r, s := query.sort_by(&d.h, d.logs)
	check(s, "sort")
	return gone(d, r)
}

// `group_by(.service)`.
case_group_by :: proc(d: ^Data) -> u64 {
	keys := keys_by(d, d.logs, "service")
	defer query.release(&d.h, keys)
	r, s := query.runs_by(&d.h, d.logs, keys, .Group)
	check(s, "group_by")
	return gone(d, r)
}

// `unique_by(.level)`.
case_unique_by :: proc(d: ^Data) -> u64 {
	keys := keys_by(d, d.logs, "level")
	defer query.release(&d.h, keys)
	r, s := query.runs_by(&d.h, d.logs, keys, .First)
	check(s, "unique_by")
	return gone(d, r)
}

// `max_by(.bytes)`.
case_max_by :: proc(d: ^Data) -> u64 {
	keys := keys_by(d, d.logs, "bytes")
	defer query.release(&d.h, keys)
	r, s := query.extreme_by(&d.h, d.logs, keys, true)
	check(s, "max_by")
	return gone(d, r)
}

// `tojson` of the document's records.
case_tojson :: proc(d: ^Data) -> u64 {
	out := make([dynamic]u8, 0, len(d.logs_src))
	defer delete(out)
	check(query.write_json(&d.h, &out, d.logs), "tojson")
	return u64(len(out))
}

// `tojson` of the built records.
case_tojson_built :: proc(d: ^Data) -> u64 {
	out := make([dynamic]u8, 0, len(d.logs_src))
	defer delete(out)
	check(query.write_json(&d.h, &out, d.built), "tojson")
	return u64(len(out))
}

// The deep copy of the records an update of each makes.
case_built_deep :: proc(d: ^Data) -> u64 {
	r, s := query.built_deep(&d.h, d.logs)
	check(s, "built_deep")
	return gone(d, r)
}

// `. == $built`, document against built, and the hash of each record.
case_equal_hash :: proc(d: ^Data) -> u64 {
	same, s := query.equal(&d.h, d.logs, d.built)
	check(s, "equal")
	return u64(same) + each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		hv, s := query.hash(&d.h, x)
		check(s, "hash")
		return hv & 0xFFFF
	})
}

// `map(keys)`.
case_keys :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		k, s := query.keys_of(&d.h, x)
		check(s, "keys")
		return gone(d, k)
	})
}

// `map(.msg | split(" "))`.
case_split :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		msg := member(d, x, "msg")
		defer query.release(&d.h, msg)
		parts, s := query.text_split(&d.h, msg, " ")
		check(s, "split")
		return gone(d, parts)
	})
}

// `map(.msg | ascii_upcase)`.
case_upcase :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		msg := member(d, x, "msg")
		defer query.release(&d.h, msg)
		up, s := query.ascii_case(&d.h, msg, true)
		check(s, "ascii_upcase")
		n := u64(len(query.text_of(up)))
		query.release(&d.h, up)
		return n
	})
}

// `map(select(.msg | test("time(out)?|refused")))`.
case_regex :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		msg := member(d, x, "msg")
		defer query.release(&d.h, msg)
		found: [2]int
		hit, s := query.regex_search(&d.h, &d.regexes, d.re, query.text_of(msg), 0, found[:])
		check(s, "test")
		return u64(hit)
	})
}

// `map(.ts | fromdateiso8601)`.
case_time :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		ts := member(d, x, "ts")
		defer query.release(&d.h, ts)
		secs, s := query.from_rfc3339(&d.h, ts)
		check(s, "fromdateiso8601")
		defer query.release(&d.h, secs)
		return u64(query.trunc_i64(secs))
	})
}

// `map(.msg | @base64)`.
case_base64 :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		msg := member(d, x, "msg")
		defer query.release(&d.h, msg)
		b, s := query.encode_base(&d.h, query.text_of(msg), .Base64, true)
		check(s, "@base64")
		n := u64(len(query.text_of(b)))
		query.release(&d.h, b)
		return n
	})
}

// `map(.id | @sha256)`.
case_sha256 :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		id := member(d, x, "id")
		defer query.release(&d.h, id)
		hex, s := query.digest_hex(&d.h, query.text_of(id), .Sha256)
		check(s, "@sha256")
		n := u64(len(query.text_of(hex)))
		query.release(&d.h, hex)
		return n
	})
}

// `to_entries | map(.value.x = .key | .value)` over the document's records, each a shallow copy with one more member.
case_set :: proc(d: ^Data) -> u64 {
	n := query.length_of(&d.h, d.logs)
	out, s := query.make_array(&d.h, n)
	check(s, "array")
	for i in 0 ..< n {
		x, es := query.element(&d.h, d.logs, i)
		check(es, "element")
		x, s = query.set_one_key_owned(&d.h, x, query.text_borrowed("x"), query.int_value(i64(i)))
		check(s, ".x = 1")
		check(query.append_owned(&d.h, &out, x), "append")
	}
	return gone(d, out)
}

// `map(. + {"region": "eu"})` over the document's records.
case_merge :: proc(d: ^Data) -> u64 {
	extra, s := query.make_object(&d.h, 1)
	check(s, "object")
	check(query.object_put(&d.h, &extra, query.text_borrowed("region"), query.text_borrowed("eu")), "object_put")
	defer query.release(&d.h, extra)
	sum: u64
	n := query.length_of(&d.h, d.logs)
	for i in 0 ..< n {
		x, es := query.element(&d.h, d.logs, i)
		check(es, "element")
		m, ms := query.object_merge(&d.h, x, extra, false)
		check(ms, "+")
		query.release(&d.h, x)
		sum += gone(d, m)
	}
	return sum
}

// `JOIN(INDEX($services[]; .service); .logs[]; .service)`.
case_join :: proc(d: ^Data) -> u64 {
	field_service_key :: proc(_: rawptr, h: ^query.Heap, row: query.Value) -> (key: query.Value, ok: bool, status: query.Status) {
		if query.type_of(row) != .Object { return query.ABSENT, false, .Ok }
		v := query.member(h, row, "service") or_return
		return v, v.kind != .Absent, .Ok
	}
	idx, s := query.hash_index_build(&d.h, d.services, field_service_key)
	check(s, "INDEX")
	defer query.hash_index_destroy(&idx)
	sum: u64
	n := query.length_of(&d.h, d.logs)
	for i in 0 ..< n {
		x, es := query.element(&d.h, d.logs, i)
		check(es, "element")
		key := member(d, x, "service")
		rows, ls := query.hash_index_lookup(&idx, key)
		check(ls, "lookup")
		sum += u64(len(rows))
		query.release(&d.h, key)
		query.release(&d.h, x)
	}
	return sum
}

// `[.[].duration_ms] | (add / length), median`.
case_stats :: proc(d: ^Data) -> u64 {
	mean, ms := query.mean(&d.h, d.durs)
	check(ms, "mean")
	defer query.release(&d.h, mean)
	median, ds := query.median(&d.h, d.durs)
	check(ds, "median")
	defer query.release(&d.h, median)
	return u64(query.as_f64(mean) + query.as_f64(median))
}

// `map(.bytes * .status + .duration_ms)`.
case_numbers :: proc(d: ^Data) -> u64 {
	return each(d, d.logs, proc(d: ^Data, x: query.Value) -> u64 {
		b, st, du := member(d, x, "bytes"), member(d, x, "status"), member(d, x, "duration_ms")
		defer query.release(&d.h, b)
		defer query.release(&d.h, st)
		defer query.release(&d.h, du)
		p, s := query.num_mul(&d.h, b, st)
		check(s, "*")
		r, as := query.num_add(&d.h, p, du)
		check(as, "+")
		query.release(&d.h, p)
		defer query.release(&d.h, r)
		return u64(query.trunc_i64(r))
	})
}

// `del(.id) | .status += 1` over the document's records, as paths.
case_paths :: proc(d: ^Data) -> u64 {
	path, s := query.make_array(&d.h, 1)
	check(s, "path")
	check(query.append_owned(&d.h, &path, query.text_borrowed("status")), "path")
	defer query.release(&d.h, path)
	sum: u64
	n := query.length_of(&d.h, d.logs)
	for i in 0 ..< n {
		x, es := query.element(&d.h, d.logs, i)
		check(es, "element")
		y, ds := query.del_one(&d.h, x, query.text_borrowed("id"))
		check(ds, "del")
		cur, gs := query.get_path(&d.h, y, path)
		check(gs, "getpath")
		next, ns := query.num_add(&d.h, cur, query.int_value(1))
		check(ns, "+")
		query.release(&d.h, cur)
		z, ss := query.set_path(&d.h, y, path, next)
		check(ss, "setpath")
		sum += gone(d, z)
	}
	return sum
}

// `keys` and `to_entries | length` of `wide.json`'s one object.
case_wide :: proc(d: ^Data) -> u64 {
	k, s := query.keys_of(&d.h, d.wide)
	check(s, "keys")
	n := gone(d, k)
	c, cs := query.cursor_open(&d.h, d.wide)
	check(cs, "cursor")
	defer query.cursor_close(&c)
	for {
		key, v, more, ns := query.cursor_next(&d.h, &c)
		check(ns, "cursor")
		if !more {
			return n
		}
		i, _ := query.as_i64(v)
		n += u64(i) & 0xFF
		query.release(&d.h, key)
		query.release(&d.h, v)
	}
}

// `map(.body | length)` over `utf8.json`, code points of texts with no escape.
case_utf8_length :: proc(d: ^Data) -> u64 {
	return each(d, d.texts, proc(d: ^Data, x: query.Value) -> u64 {
		body := member(d, x, "body")
		defer query.release(&d.h, body)
		return u64(query.codepoint_count_of(body))
	})
}

// `[.[] | .[] | strings | length] | add` over `escape.json`, each string decoded out of its document.
case_escaped :: proc(d: ^Data) -> u64 {
	return each(d, d.escaped, proc(d: ^Data, x: query.Value) -> (n: u64) {
		c, s := query.cursor_open(&d.h, x)
		check(s, "cursor")
		defer query.cursor_close(&c)
		for {
			key, v, more, ns := query.cursor_next(&d.h, &c)
			check(ns, "cursor")
			if !more {
				return
			}
			if query.is_text(v) {
				n += u64(query.codepoint_count(query.text_of(v)))
			}
			query.release(&d.h, key)
			query.release(&d.h, v)
		}
	})
}

// `.logs[range(0; length; 16)].status |= . + 1` through an overlay of the document, then `.logs | length`.
case_overlay :: proc(d: ^Data) -> u64 {
	doc := (^query.Doc_Block)(d.logs_doc.p).doc
	v, _, s := query.overlay_from_doc(&d.h, doc, false)
	check(s, "overlay")
	n := query.length_of(&d.h, d.logs)
	for i := 0; i < n; i += 16 {
		path, ps := query.make_array(&d.h, 3)
		check(ps, "path")
		check(query.append_owned(&d.h, &path, query.text_borrowed("logs")), "path")
		check(query.append_owned(&d.h, &path, query.int_value(i64(i))), "path")
		check(query.append_owned(&d.h, &path, query.text_borrowed("status")), "path")
		cur, gs := query.get_path(&d.h, v, path)
		check(gs, "getpath")
		next, ns := query.num_add(&d.h, cur, query.int_value(1))
		check(ns, "+")
		query.release(&d.h, cur)
		v, s = query.set_path(&d.h, v, path, next)
		check(s, "setpath")
		query.release(&d.h, path)
	}
	logs := member(d, v, "logs")
	defer query.release(&d.h, logs)
	query.release(&d.h, v)
	return u64(query.length_of(&d.h, logs))
}

// `.logs[range(0; length; 16)].status |= . + 1` on the document's value, then `.logs | length`.
case_update :: proc(d: ^Data) -> u64 {
	v := query.retain(d.logs_doc)
	s: query.Status
	n := query.length_of(&d.h, d.logs)
	for i := 0; i < n; i += 16 {
		path, ps := query.make_array(&d.h, 3)
		check(ps, "path")
		check(query.append_owned(&d.h, &path, query.text_borrowed("logs")), "path")
		check(query.append_owned(&d.h, &path, query.int_value(i64(i))), "path")
		check(query.append_owned(&d.h, &path, query.text_borrowed("status")), "path")
		cur, gs := query.get_path(&d.h, v, path)
		check(gs, "getpath")
		next, ns := query.num_add(&d.h, cur, query.int_value(1))
		check(ns, "+")
		query.release(&d.h, cur)
		v, s = query.set_path(&d.h, v, path, next)
		check(s, "setpath")
		query.release(&d.h, path)
	}
	logs := member(d, v, "logs")
	defer query.release(&d.h, logs)
	query.release(&d.h, v)
	return u64(query.length_of(&d.h, logs))
}

// `apply_patch` of `APPENDS` appends to one array.
case_patch_append :: proc(d: ^Data) -> u64 {
	r, s := query.apply_patch(&d.h, d.empty, d.appends)
	check(s, "apply_patch")
	items := member(d, r, "items")
	defer query.release(&d.h, items)
	query.release(&d.h, r)
	return u64(query.length_of(&d.h, items))
}

@(private = "file")
appends_patch :: proc(d: ^Data) -> query.Value {
	patch, s := query.make_array(&d.h, APPENDS)
	check(s, "patch")
	for i in 0 ..< APPENDS {
		op, os := query.make_object(&d.h, 3)
		check(os, "op")
		check(query.object_put(&d.h, &op, query.text_borrowed("op"), query.text_borrowed("add")), "op")
		check(query.object_put(&d.h, &op, query.text_borrowed("path"), query.text_borrowed("/items/-")), "op")
		check(query.object_put(&d.h, &op, query.text_borrowed("value"), query.int_value(i64(i))), "op")
		check(query.append_owned(&d.h, &patch, op), "patch")
	}
	return patch
}

@(private = "file")
empty_items :: proc(d: ^Data) -> query.Value {
	doc, s := query.make_object(&d.h, 1)
	check(s, "empty")
	items, is := query.make_array(&d.h, 0)
	check(is, "empty")
	check(query.object_put(&d.h, &doc, query.text_borrowed("items"), items), "empty")
	return doc
}

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"
	d := new(Data)
	query.heap_init(&d.h, context.allocator)
	s: query.Status

	d.logs_src = read_fixture(fixtures, "logs.json")
	d.logs_doc, s = query.document_value(&d.h, read_doc(d.logs_src), true)
	check(s, "logs")
	d.logs = member(d, d.logs_doc, "logs")
	d.built, s = query.built_deep(&d.h, d.logs)
	check(s, "built")
	d.durs = keys_by(d, d.logs, "duration_ms")
	d.wide_src = read_fixture(fixtures, "wide.json")
	d.wide, s = query.document_value(&d.h, read_doc(d.wide_src), true)
	check(s, "wide")
	d.text_src = read_fixture(fixtures, "utf8.json")
	d.texts, s = query.document_value(&d.h, read_doc(d.text_src), true)
	check(s, "utf8")
	d.esc_src = read_fixture(fixtures, "escape.json")
	d.escaped, s = query.document_value(&d.h, read_doc(d.esc_src), true)
	check(s, "escape")
	d.re, s = query.regex_compile(&d.h, &d.regexes, query.text_borrowed("time(out)?|refused"), .Oniguruma, {})
	check(s, "regex")
	svc_keys := keys_by(d, d.logs, "service")
	d.services, s = query.runs_by(&d.h, d.logs, svc_keys, .First)
	query.release(&d.h, svc_keys)
	check(s, "services")
	d.appends = appends_patch(d)
	d.empty = empty_items(d)
	defer {
		query.release(&d.h, d.empty)
		query.release(&d.h, d.appends)
		query.release(&d.h, d.services)
		query.regex_cache_destroy(&d.regexes)
		query.release(&d.h, d.escaped)
		query.release(&d.h, d.texts)
		query.release(&d.h, d.wide)
		query.release(&d.h, d.durs)
		query.release(&d.h, d.built)
		query.release(&d.h, d.logs)
		query.release(&d.h, d.logs_doc)
		query.heap_destroy(&d.h)
		delete(d.esc_src)
		delete(d.text_src)
		delete(d.wide_src)
		delete(d.logs_src)
		free(d)
	}

	logs_bytes := len(d.logs_src)
	bench.run_with("members", logs_bytes, d, case_members)
	bench.run_with("sort_by", logs_bytes, d, case_sort_by)
	bench.run_with("sort", logs_bytes, d, case_sort)
	bench.run_with("group_by", logs_bytes, d, case_group_by)
	bench.run_with("unique_by", logs_bytes, d, case_unique_by)
	bench.run_with("max_by", logs_bytes, d, case_max_by)
	bench.run_with("tojson", logs_bytes, d, case_tojson)
	bench.run_with("tojson_built", logs_bytes, d, case_tojson_built)
	bench.run_with("built_deep", logs_bytes, d, case_built_deep)
	bench.run_with("equal_hash", logs_bytes, d, case_equal_hash)
	bench.run_with("keys", logs_bytes, d, case_keys)
	bench.run_with("split", logs_bytes, d, case_split)
	bench.run_with("upcase", logs_bytes, d, case_upcase)
	bench.run_with("regex", logs_bytes, d, case_regex)
	bench.run_with("time", logs_bytes, d, case_time)
	bench.run_with("base64", logs_bytes, d, case_base64)
	bench.run_with("sha256", logs_bytes, d, case_sha256)
	bench.run_with("set", logs_bytes, d, case_set)
	bench.run_with("merge", logs_bytes, d, case_merge)
	bench.run_with("join", logs_bytes, d, case_join)
	bench.run_with("stats", logs_bytes, d, case_stats)
	bench.run_with("numbers", logs_bytes, d, case_numbers)
	bench.run_with("paths", logs_bytes, d, case_paths)
	bench.run_with("wide", len(d.wide_src), d, case_wide)
	bench.run_with("utf8_length", len(d.text_src), d, case_utf8_length)
	bench.run_with("escaped", len(d.esc_src), d, case_escaped)
	bench.run_with("update", logs_bytes, d, case_update)
	bench.run_with("overlay", logs_bytes, d, case_overlay)
	bench.run_with("patch_append", APPENDS * 40, d, case_patch_append)
}
