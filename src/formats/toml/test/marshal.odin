package toml_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"
import "stury:testkit"
import "stury:lib/core/tape"
import "stury:formats/toml"

// Typed writes: a value written as TOML reads back as the same value and matches `toml.write` byte-for-byte.

@(private = "file")
Server :: struct {
	name:  string,
	port:  int `toml:"listen"`,
	tags:  []string,
	inner: struct {
		on: bool,
	},
}

@(test)
a_value_marshals_to_a_table_that_reads_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	tags := []string{"a", "b"}
	value := Server{name = "n", port = 8080, tags = tags, inner = {on = true}}
	text, err := toml.marshal(&value)
	defer delete(text)
	testing.expectf(t, err == nil && string(text) == "name = \"n\"\nlisten = 8080\ntags = [\"a\", \"b\"]\n\n[inner]\non = true\n", "%v\n%s", err, text)
	back: Server
	defer {
		delete(back.name)
		for s in back.tags {
			delete(s)
		}
		delete(back.tags)
	}
	uerr := toml.unmarshal(text, &back)
	testing.expectf(t, uerr == nil && back.name == "n" && back.port == 8080 && len(back.tags) == 2 && back.inner.on, "%v", uerr)

	// Non-bare struct tag keys are quoted, and u64 > max(i64) is refused.
	Odd :: struct {
		a: int `toml:"a b"`,
		b: int `toml:"a.b"`,
	}
	odd := Odd{1, 2}
	odd_text, odd_err := toml.marshal(&odd)
	defer delete(odd_text)
	testing.expectf(t, odd_err == nil && string(odd_text) == "\"a b\" = 1\n\"a.b\" = 2\n" && toml.validate(odd_text) == nil, "odd keys: %v %q", odd_err, odd_text)

	Too_Big :: struct {
		big: u64,
	}
	tb := Too_Big{max(u64)}
	_, tb_err := toml.marshal(&tb)
	r, ok := tb_err.(toml.Refused)
	testing.expectf(t, ok && r.why == .No_Spelling, "marshal u64 max: %v", tb_err)
}

@(private = "file")
Direct_Tls :: struct {
	enabled: bool,
	cert:    string,
}

@(private = "file")
Direct_Addr :: struct {
	tls:  Direct_Tls, // declared BEFORE inline fields to exercise section-after-inline reordering
	host: string,
	port: u16,
}

@(private = "file")
Direct_Log :: struct {
	ts:          string,
	level:       string,
	msg:         string,
	status:      i32,
	bytes:       i64,
	duration_ms: f64,
	score:       f32,
	tags:        []string,
	nums:        []i64,
	floats:      []f64,
}

@(private = "file")
Direct_Color :: enum u8 {
	Red,
	Green,
	Blue,
}

@(private = "file")
Direct_Flags :: bit_set[Direct_Color]

@(private = "file")
Direct_Doc :: struct {
	primary: Direct_Addr,             // section before inline fields
	backup:  Direct_Addr,             // shared struct type at a second path
	logs:    []Direct_Log,            // array of tables
	quoted:  struct {                 // quoted section header
		val: i64 `toml:"k.1"`,
	} `toml:"odd section"`,
	empty_s: struct {},               // empty sub-struct
	title:   string,
	version: i64,
	color:   Direct_Color,
	flags:   Direct_Flags,
	when_at: time.Time,
	hidden:  i64 `toml:"-"`,
}

@(test)
direct_marshal_matches_write_parity_sort_keys_and_sinks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap := context.allocator

	long_ascii := strings.repeat("abcdefgh01234567", 15, heap)
	defer delete(long_ascii, heap)
	escaped_str := "line1\nline2\t\"q\"\\b\r\b\f\x01\x7f_café_🚀"

	logs := []Direct_Log {
		{
			ts          = "2026-01-01T00:00:00Z",
			level       = "INFO",
			msg         = long_ascii,
			status      = 200,
			bytes       = 4096,
			duration_ms = 12.5,
			score       = 1.25,
			tags        = {"api", "v2"},
			nums        = {1, -2, 300},
			floats      = {0.0, 1.5, -2.25},
		},
		{
			ts          = "2026-01-01T00:00:01Z",
			level       = "WARN",
			msg         = escaped_str,
			status      = 404,
			bytes       = 0,
			duration_ms = 0.0,
			score       = -0.5,
			tags        = nil,
			nums        = nil,
			floats      = nil,
		},
	}
	doc_val := Direct_Doc {
		primary = {tls = {enabled = true, cert = "/etc/cert.pem"}, host = "127.0.0.1", port = 8443},
		backup  = {tls = {enabled = false, cert = ""}, host = "10.0.0.2", port = 8444},
		logs    = logs,
		quoted  = {val = 42},
		title   = "demo",
		version = 3,
		color   = .Green,
		flags   = {.Red, .Blue},
		when_at = time.unix(1_700_000_000, 0),
		hidden  = 999,
	}

	plan_toml, perr := toml.plan_make(Direct_Doc, {}, heap)
	testing.expectf(t, perr == nil, "plan_make: %v", perr)
	defer toml.plan_destroy(&plan_toml)

	// Plan built without pre-encoded keys (`keys == nil`) must also produce identical output.
	plan_raw, rperr := typed.plan_make(Direct_Doc, "toml", {}, heap)
	testing.expectf(t, rperr == nil, "typed.plan_make: %v", rperr)
	defer typed.plan_destroy(&plan_raw)

	for sort_k in ([?]bool{false, true}) {
		// Reference via `toml.build` + `toml.write` (on default marshal output, and compare all three plan modes).
		out_plan, err := toml.marshal(&doc_val, .Toml_1_0, {sort_keys = sort_k}, &plan_toml, heap)
		testing.expectf(t, err == nil, "marshal plan sort=%v: %v", sort_k, err)
		defer delete(out_plan, heap)
		testing.expectf(t, toml.validate(out_plan) == nil, "validate sort=%v: %v\n%s", sort_k, toml.validate(out_plan), out_plan)

		parsed, berr := toml.build(out_plan, .Toml_1_0, {}, heap)
		testing.expectf(t, berr == nil, "build sort=%v: %v", sort_k, berr)
		defer tape.destroy(&parsed)
		rewritten, _, werr := toml.write(&parsed, .Toml_1_0, {sort_keys = sort_k}, heap)
		testing.expectf(t, werr == nil, "write sort=%v: %v", sort_k, werr)
		defer delete(rewritten, heap)
		testing.expectf(t, bytes.equal(out_plan, rewritten), "parity sort=%v mismatch:\nGOT:\n%s\nWANT:\n%s", sort_k, out_plan, rewritten)

		out_nil, err_nil := toml.marshal(&doc_val, .Toml_1_0, {sort_keys = sort_k}, nil, heap)
		testing.expectf(t, err_nil == nil && bytes.equal(out_nil, out_plan), "nil plan sort=%v mismatch: %v", sort_k, err_nil)
		delete(out_nil, heap)

		out_raw, err_raw := toml.marshal(&doc_val, .Toml_1_0, {sort_keys = sort_k}, &plan_raw, heap)
		testing.expectf(t, err_raw == nil && bytes.equal(out_raw, out_plan), "raw plan sort=%v mismatch: %v", sort_k, err_raw)
		delete(out_raw, heap)

		// Streaming sink parity.
		sink: bytes.Buffer
		bytes.buffer_init_allocator(&sink, 0, 0, heap)
		defer bytes.buffer_destroy(&sink)
		serr := toml.marshal_to(bytes.buffer_to_stream(&sink), &doc_val, .Toml_1_0, {sort_keys = sort_k}, &plan_toml, heap)
		testing.expectf(t, serr == nil && bytes.equal(bytes.buffer_to_bytes(&sink), out_plan), "marshal_to sort=%v: %v", sort_k, serr)
	}

	// Empty root struct writes 0 bytes.
	Empty_Root :: struct {}
	er := Empty_Root{}
	er_out, er_err := toml.marshal(&er, .Toml_1_0, {}, nil, heap)
	defer delete(er_out, heap)
	testing.expectf(t, er_err == nil && len(er_out) == 0, "empty root: %v %q", er_err, er_out)

	// Empty AoT slice falls back cleanly and writes inline `logs = []` before sections.
	doc_empty_aot := doc_val
	doc_empty_aot.logs = nil
	ea_out, ea_err := toml.marshal(&doc_empty_aot, .Toml_1_0, {}, &plan_toml, heap)
	defer delete(ea_out, heap)
	testing.expectf(t, ea_err == nil && toml.validate(ea_out) == nil && strings.contains(string(ea_out), "logs = []\n"), "empty AoT: %v\n%s", ea_err, ea_out)

	// Non-finite floats marshal as `nan`/`inf`/`-inf` across direct and fallback paths, matching `toml.write`.
	Direct_Float :: struct {
		x: f64,
		y: f32,
	}
	Fallback_Float :: struct {
		x: f64,
		y: f32,
		m: Maybe(int),
	}
	nf_cases := [?]struct {
		f64v: f64,
		f32v: f32,
		want: string,
	}{
		{math.nan_f64(), math.nan_f32(), "x = nan\ny = nan\n"},
		{math.inf_f64(1), math.inf_f32(1), "x = inf\ny = inf\n"},
		{math.inf_f64(-1), math.inf_f32(-1), "x = -inf\ny = -inf\n"},
	}
	for c in nf_cases {
		df := Direct_Float{x = c.f64v, y = c.f32v}
		dout, derr := toml.marshal(&df, .Toml_1_0, {}, nil, heap)
		defer delete(dout, heap)
		testing.expectf(t, derr == nil && string(dout) == c.want && toml.validate(dout, .Toml_1_0) == nil, "direct non-finite %q: err=%v got=%q", c.want, derr, string(dout))

		ff := Fallback_Float{x = c.f64v, y = c.f32v, m = 1}
		fout, ferr := toml.marshal(&ff, .Toml_1_0, {}, nil, heap)
		defer delete(fout, heap)
		want_fb := strings.concatenate({c.want, "m = 1\n"}, heap)
		defer delete(want_fb, heap)
		testing.expectf(t, ferr == nil && string(fout) == want_fb && toml.validate(fout, .Toml_1_0) == nil, "fallback non-finite %q: err=%v got=%q", want_fb, ferr, string(fout))

		// Parity with `toml.build` + `toml.write`.
		pdoc, pberr := toml.build(dout, .Toml_1_0, {}, heap)
		defer tape.destroy(&pdoc)
		testing.expect_value(t, pberr, nil)
		wout, _, werr := toml.write(&pdoc, .Toml_1_0, {}, heap)
		defer delete(wout, heap)
		testing.expectf(t, werr == nil && string(wout) == string(dout), "write parity %q vs %q: %v", string(wout), string(dout), werr)
	}
	// Invalid UTF-8 is still refused with `.No_Spelling`.
	Bad_Str :: struct {
		s: string,
	}
	for bs in ([?]string{"\x80", "ok\xff"}) {
		v := Bad_Str{s = bs}
		_, berr := toml.marshal(&v, .Toml_1_0, {}, nil, heap)
		r, rok := berr.(toml.Refused)
		testing.expectf(t, rok && r.why == .No_Spelling, "bad short utf8: %v", berr)
	}
	long_220 := strings.repeat("a", 220, heap)
	defer delete(long_220, heap)
	bad_long := strings.concatenate({long_220, "\xfe"}, heap)
	defer delete(bad_long, heap)
	blv := Bad_Str{s = bad_long}
	_, blerr := toml.marshal(&blv, .Toml_1_0, {}, nil, heap)
	blr, blrok := blerr.(toml.Refused)
	testing.expectf(t, blrok && blr.why == .No_Spelling, "bad long utf8: %v", blerr)
}

@(test)
direct_marshal_zero_temp_allocs_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap := context.allocator

	logs := []Direct_Log {
		{ts = "2026-01-01T00:00:00Z", level = "INFO", msg = "hello world", status = 200, bytes = 100, duration_ms = 1.5, score = 2.5, tags = {"a", "b"}, nums = {1, 2}, floats = {3.5}},
		{ts = "2026-01-01T00:00:01Z", level = "ERR", msg = "boom", status = 500, bytes = 0, duration_ms = 9.25, score = 0.0},
	}
	doc_val := Direct_Doc {
		primary = {tls = {enabled = true, cert = "c"}, host = "h1", port = 80},
		backup  = {tls = {enabled = false, cert = ""}, host = "h2", port = 81},
		logs    = logs,
		quoted  = {val = 7},
		title   = "t",
		version = 1,
		color   = .Blue,
		flags   = {.Green},
		when_at = time.unix(1_700_000_000, 0),
	}
	plan, perr := toml.plan_make(Direct_Doc, {}, heap)
	testing.expectf(t, perr == nil, "plan: %v", perr)
	defer toml.plan_destroy(&plan)

	// Zero `temp_allocator` allocations during direct marshal (both unsorted and sorted, with and without plan).
	temp_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temp_track, heap)
	defer mem.tracking_allocator_destroy(&temp_track)
	saved_temp := context.temp_allocator
	context.temp_allocator = mem.tracking_allocator(&temp_track)
	defer context.temp_allocator = saved_temp

	for sort_k in ([?]bool{false, true}) {
		out1, e1 := toml.marshal(&doc_val, .Toml_1_0, {sort_keys = sort_k}, &plan, heap)
		testing.expectf(t, e1 == nil, "temp check plan sort=%v: %v", sort_k, e1)
		delete(out1, heap)

		out2, e2 := toml.marshal(&doc_val, .Toml_1_0, {sort_keys = sort_k}, nil, heap)
		testing.expectf(t, e2 == nil, "temp check nil-plan sort=%v: %v", sort_k, e2)
		delete(out2, heap)
	}
	testing.expectf(t, temp_track.total_allocation_count == 0, "expected 0 temp_allocator allocs, got %d", temp_track.total_allocation_count)

	// OOM sweep across direct marshal (precompiled plan + one-shot plan, unsorted + sorted) and failing sink.
	Sweep_Ctx :: struct {
		v:      ^Direct_Doc,
		plan:   ^toml.Plan,
		sort_k: bool,
	}
	marshal_cb :: proc(data: rawptr, a: runtime.Allocator) -> ([]u8, write.Error) {
		s := (^Sweep_Ctx)(data)
		return toml.marshal(s.v, .Toml_1_0, {sort_keys = s.sort_k}, s.plan, a)
	}
	for sort_k in ([?]bool{false, true}) {
		c1 := Sweep_Ctx{&doc_val, &plan, sort_k}
		testkit.marshal_expect_oom_sweep(t, "toml plan", &c1, marshal_cb)
		c2 := Sweep_Ctx{&doc_val, nil, sort_k}
		testkit.marshal_expect_oom_sweep(t, "toml nil-plan", &c2, marshal_cb)
	}

	// Failing sink returns `io.Error.EOF` cleanly without OOB.
	big_logs := make([]Direct_Log, 500, heap)
	defer delete(big_logs, heap)
	for i in 0 ..< len(big_logs) {
		big_logs[i] = logs[0]
	}
	big_doc := doc_val
	big_doc.logs = big_logs
	bc := Sweep_Ctx{&big_doc, &plan, false}
	testkit.marshal_expect_oom_and_sink_suite(t, {
		label          = "toml big",
		ctx            = &bc,
		heap_alloc     = heap,
		marshal_to_fn  = proc(data: rawptr, w: io.Writer, a: runtime.Allocator) -> write.Error {
			s := (^Sweep_Ctx)(data)
			return toml.marshal_to(w, s.v, .Toml_1_0, {}, s.plan, a)
		},
		check_eof_sink = true,
	})
	sa := testkit.Short_Resize_Alloc{backing = heap}
	_, sa_err := toml.marshal(&big_doc, .Toml_1_0, {}, &plan, testkit.short_resize_allocator(&sa))
	testing.expect_value(t, sa_err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
}

@(test)
marshal_ascii_escapes_non_ascii_in_direct_and_fallback_paths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap := context.allocator
	Sub :: struct {
		label: string `toml:"clé"`,
	}
	Doc :: struct {
		msg: string,
		sub: Sub `toml:"café"`,
	}
	v := Doc{msg = "xé🚀", sub = {label = "naïve"}}
	// Direct marshal path (unindented struct) and fallback path (indented struct) must both emit pure ASCII.
	for opts in ([?]toml.Write_Options{{ascii = true}, {ascii = true, sort_keys = true}, {ascii = true, indent = 2}}) {
		out, err := toml.marshal(&v, .Toml_1_0, opts, nil, heap)
		defer delete(out, heap)
		testing.expectf(t, err == nil, "marshal %v: %v", opts, err)
		for b in out {
			testing.expectf(t, b < 0x80, "non-ascii byte 0x%02x in %q", b, out)
		}
		testing.expect(t, strings.contains(string(out), `msg = "x\u00e9\U0001f680"`))
		testing.expect(t, strings.contains(string(out), `["caf\u00e9"]`))
		testing.expect(t, strings.contains(string(out), `"cl\u00e9" = "na\u00efve"`))
		back: Doc
		uerr := toml.unmarshal(out, &back, .Toml_1_0, {}, {}, heap)
		defer {
			delete(back.msg, heap)
			delete(back.sub.label, heap)
		}
		testing.expectf(t, uerr == nil && back.msg == v.msg && back.sub.label == v.sub.label, "unmarshal %v: %v %v", opts, uerr, back)
	}

	// B137 C2: 23-level zero-size diamond DAG completes immediately (visit budget prevents 2^23 blowup).
	D23 :: struct {}
	D22 :: struct { a, b: D23 }; D21 :: struct { a, b: D22 }; D20 :: struct { a, b: D21 }; D19 :: struct { a, b: D20 }
	D18 :: struct { a, b: D19 }; D17 :: struct { a, b: D18 }; D16 :: struct { a, b: D17 }; D15 :: struct { a, b: D16 }
	D14 :: struct { a, b: D15 }; D13 :: struct { a, b: D14 }; D12 :: struct { a, b: D13 }; D11 :: struct { a, b: D12 }
	D10 :: struct { a, b: D11 }; D9  :: struct { a, b: D10 }; D8  :: struct { a, b: D9  }; D7  :: struct { a, b: D8  }
	D6  :: struct { a, b: D7  }; D5  :: struct { a, b: D6  }; D4  :: struct { a, b: D5  }; D3  :: struct { a, b: D4  }
	D2  :: struct { a, b: D3  }; D1  :: struct { a, b: D2  }; D0  :: struct { a, b: D1  }
	d0: D0
	d0_out, d0_err := toml.marshal(&d0)
	defer delete(d0_out)
	testing.expect_value(t, d0_err, nil)
	// B137 C3: invalid UTF-8 section key refuses with 0 bytes flushed to sink.
	Bad_Sub :: struct { x: int }
	Bad_Key :: struct { sub: Bad_Sub "toml:\"\xff\"" }
	bk: Bad_Key
	var_buf: bytes.Buffer
	defer bytes.buffer_destroy(&var_buf)
	bk_err := toml.marshal_to(bytes.buffer_to_stream(&var_buf), &bk)
	bk_ref, bk_ok := bk_err.(toml.Refused)
	testing.expectf(t, bk_ok && bk_ref.why == .No_Spelling && bytes.buffer_length(&var_buf) == 0, "C3: err=%v len=%d", bk_err, bytes.buffer_length(&var_buf))
}
