// Streaming `msgpack.load` and `msgpack.dump` / `msgpack.dump_to` tests:
// round-trips, parity with `model.dump_document` + `msgpack.write`, spec & dup policies, constraints, sinks, and OOM.
package msgpack_tests

import "base:runtime"
import "core:bytes"
import "core:encoding/uuid"
import "core:io"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:msgpack"
import "stury:testkit"

@(private = "file")
expect_mp_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	spec := msgpack.Spec.Msgpack,
	opts := model.Dump_Opts{},
	wopts := msgpack.Write_Options{},
	loc := #caller_location,
) {
	ref_doc, rderr := model.dump_document(m, v, opts, nil, context.allocator)
	testing.expectf(t, rderr == nil, "ref dump_document failed: %v", rderr, loc = loc)
	if rderr != nil {
		return
	}
	defer tape.destroy(&ref_doc)

	ref_bytes, _, rwerr := msgpack.write(&ref_doc, spec, wopts, context.allocator)
	testing.expectf(t, rwerr == nil, "ref msgpack.write failed: %v", rwerr, loc = loc)
	if rwerr != nil {
		return
	}
	defer delete(ref_bytes)

	got, derr := msgpack.dump(m, v, spec, opts, wopts, nil, context.allocator)
	testing.expectf(t, derr == nil, "msgpack.dump failed (spec=%v wopts=%v): %v", spec, wopts, derr, loc = loc)
	if derr != nil {
		return
	}
	defer delete(got)
	testing.expectf(t, msgpack.validate(got, spec) == nil, "msgpack.dump invalid under %v: %v", spec, msgpack.validate(got, spec), loc = loc)

	sink: bytes.Buffer
	bytes.buffer_init_allocator(&sink, 0, 0, context.allocator)
	defer bytes.buffer_destroy(&sink)
	serr := msgpack.dump_to(bytes.buffer_to_stream(&sink), m, v, spec, opts, wopts, nil, context.allocator)
	testing.expectf(t, serr == nil, "msgpack.dump_to failed (spec=%v wopts=%v): %v", spec, wopts, serr, loc = loc)
	stream_bytes := bytes.buffer_to_bytes(&sink)
	testing.expectf(t, bytes.equal(got, stream_bytes), "msgpack.dump vs dump_to mismatch (spec=%v wopts=%v)", spec, wopts, loc = loc)

	if wopts.sort_keys || wopts.node != tape.ROOT {
		testing.expectf(t, bytes.equal(got, ref_bytes), "msgpack.dump byte mismatch (spec=%v wopts=%v)", spec, wopts, loc = loc)
		return
	}

	got_doc, gerr := msgpack.build(got, spec, {}, context.allocator)
	testing.expectf(t, gerr == nil, "msgpack.build(got) failed: %v", gerr, loc = loc)
	if gerr != nil {
		return
	}
	defer tape.destroy(&got_doc)

	ref_mp_doc, rberr := msgpack.build(ref_bytes, spec, {}, context.allocator)
	testing.expectf(t, rberr == nil, "msgpack.build(ref) failed: %v", rberr, loc = loc)
	if rberr != nil {
		return
	}
	defer tape.destroy(&ref_mp_doc)

	mp_docs_agree(t, &ref_mp_doc, tape.ROOT, &got_doc, tape.ROOT, loc)
}

// Structural equality between two MessagePack documents where `model.dump_document` strips `.0` on whole floats
// (encoding them as integers) while direct `msgpack.dump` keeps `f64`/`f32` values as floats (matching `msgpack.marshal`).
@(private = "file")
mp_docs_agree :: proc(t: ^testing.T, x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, loc := #caller_location) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	p, q := x.nodes[a], y.nodes[b]
	if !testing.expectf(t, p.kind == q.kind, "kind mismatch: ref %v vs got %v", p.kind, q.kind, loc = loc) {
		return
	}
	#partial switch p.kind {
	case .Null, .False, .True:
		return
	case .Number:
		m, mok := tape.node_number(x, a)
		n, nok := tape.node_number(y, b)
		if !testing.expectf(t, mok == nok, "number ok mismatch: %v vs %v", mok, nok, loc = loc) {
			return
		}
		if m == n || (m.kind == .Wide && n.kind == .Wide) {
			return
		}
		if m.kind == .Int && n.kind == .Float && f64(i64(m.bits)) == transmute(f64)n.bits {
			return
		}
		if m.kind == .Uint && n.kind == .Float && f64(m.bits) == transmute(f64)n.bits {
			return
		}
		testing.expectf(t, false, "number mismatch: ref %v vs got %v", m, n, loc = loc)
		return
	case .String, .Plain, .Bytes:
		ba := make([]u8, max(tape.text_room(x, a), 1), context.temp_allocator)
		bb := make([]u8, max(tape.text_room(y, b), 1), context.temp_allocator)
		sa, oka := tape.node_text(x, a, ba)
		sb, okb := tape.node_text(y, b, bb)
		testing.expectf(t, oka && okb && sa == sb, "text mismatch: %q vs %q", sa, sb, loc = loc)
		return
	}
	rx, ry := tape.Reader{doc = x}, tape.Reader{doc = y}
	cx, _, _ := tape.children(rx, a, context.temp_allocator)
	cy, _, _ := tape.children(ry, b, context.temp_allocator)
	defer tape.destroy_children(&cx)
	defer tape.destroy_children(&cy)
	for {
		ka, va, pa := tape.next_child(rx, &cx, .Group)
		kb, vb, pb := tape.next_child(ry, &cy, .Group)
		if !testing.expectf(t, pa == pb, "child presence mismatch: %v vs %v", pa, pb, loc = loc) || pa != .Found {
			return
		}
		if p.kind == .Object {
			ba := make([]u8, max(tape.text_room(x, ka), 1), context.temp_allocator)
			bb := make([]u8, max(tape.text_room(y, kb), 1), context.temp_allocator)
			ska, _ := tape.node_text(x, ka, ba)
			skb, _ := tape.node_text(y, kb, bb)
			testing.expectf(t, ska == skb, "key mismatch: %q vs %q", ska, skb, loc = loc)
		}
		mp_docs_agree(t, x, va, y, vb, loc)
	}
}

@(test)
msgpack_model_load_and_dump_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Role :: enum u8 {
		User,
		Admin = 5,
		Bot,
	}
	Perm :: enum u8 {
		Read,
		Write,
		Exec,
	}
	Perms :: bit_set[Perm]
	Cat :: struct {
		meows: i32,
	}
	Dog :: struct {
		barks: string,
	}
	Pet :: union {
		Cat,
		Dog,
	}
	Leaf :: struct {
		label:  string `model:"len>=1"`,
		weight: f64,
	}
	Record :: struct {
		id:         i64              `model:"read_only"`,
		title:      string           `model:"len>=2"`,
		long_utf8:  string,
		secret_tok: string           `model:"secret"`,
		write_only: string           `model:"write_only,optional"`,
		flag:       bool,
		whole_f64:  f64,
		neg_zero:   f64,
		frac_f32:   f32,
		small_u:    u64,
		role:       Role,
		perms:      Perms,
		nick:       Maybe(string)    `model:"optional"`,
		opt_count:  int              `model:"optional"`,
		omit_empty: string           `stury:",omitempty"`,
		omit_unset: Maybe(i64)       `stury:",omitunset"`,
		leaf_ptr:   ^Leaf,
		nil_ptr:    ^Leaf,
		pet:        Pet,
		tags:       []string,
		nums:       [3]i32,
		scores:     map[string]i64,
		by_int:     map[int]string,
		created_at: time.Time,
		uid:        uuid.Identifier,
		raw_bytes:  []u8,
		hex_data:   model.Hex,
		dyn_val:    rules.Value,
		set:        model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Record, "opt_count", 7), nil)
	testing.expect_value(t, model.register_union(&reg, model.Union_Rule{type = Pet, mode = .Tag, tag = "kind"}), runtime.Allocator_Error.None)

	m, cerr := model.compile(&reg, Record)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	leaf := Leaf{label = "oak", weight = 12.5}
	nested_bytes := testkit.hex("81 a6 6e6573746564 93 01 c3 c0", context.allocator) // {"nested": [1, true, nil]}
	defer delete(nested_bytes)
	ref_doc, berr := msgpack.build(nested_bytes)
	defer msgpack.destroy(&ref_doc)
	testing.expect_value(t, berr, nil)

	scores := make(map[string]i64)
	defer delete(scores)
	scores["zeta"] = 1
	scores["alpha"] = 2

	by_int := make(map[int]string)
	defer delete(by_int)
	by_int[10] = "ten"
	by_int[2] = "two"

	rep := strings.repeat("abcdef", 10)
	defer delete(rep)
	long_utf8 := strings.concatenate({"Théâtre café — 日本語 🚀 ", rep})
	defer delete(long_utf8)

	rec := Record {
		id         = 42,
		title      = "hello",
		long_utf8  = long_utf8,
		secret_tok = "s3cr3t-token",
		write_only = "must-not-dump",
		flag       = true,
		whole_f64  = 396.0,
		neg_zero   = math.copy_sign_f64(0.0, -1.0),
		frac_f32   = 1.25,
		small_u    = max(u64),
		role       = .Admin,
		perms      = {.Read, .Exec},
		nick       = nil,
		opt_count  = 7,
		omit_empty = "",
		omit_unset = nil,
		leaf_ptr   = &leaf,
		nil_ptr    = nil,
		pet        = Dog{barks = "woof!"},
		tags       = []string{"a", "b\nc", "é"},
		nums       = {1, 0, -2},
		scores     = scores,
		by_int     = by_int,
		created_at = time.unix(1_700_000_000, 123_000_000),
		uid        = {0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10},
		raw_bytes  = []u8{0xDE, 0xAD, 0xBE, 0xEF},
		hex_data   = model.Hex([]u8{0x0A, 0xFF}),
		dyn_val    = rules.Node_Ref{&ref_doc, tape.ROOT},
	}

	dopts_cases := [?]model.Dump_Opts{
		{},
		{exclude_none = true},
		{exclude_defaults = true},
		{exclude_unset = true},
		{redact = true},
		{redact = true, redact_mask = "<MASK>"},
		{redact_paths = []string{"/leaf_ptr/label", "/tags/1"}, redact_mask = "X"},
		{check = true},
	}
	for spec in msgpack.Spec {
		for dopts in dopts_cases {
			expect_mp_dump_parity(t, &m, &rec, spec, dopts, {})
			expect_mp_dump_parity(t, &m, &rec, spec, dopts, {sort_keys = true})
		}
	}

	// Stream load round-trip on a simpler loadable model (including defaults, constraints, timestamps, and `Fields_Set`).
	Item :: struct {
		name:       string    `model:"len>=2"`,
		count:      i64       `model:"optional,>=0,<=1000"`,
		score:      f64       `model:"optional"`,
		active:     bool,
		tags:       []string  `model:"optional"`,
		created_at: time.Time `model:"optional"`,
		set:        model.Fields_Set,
	}
	ireg: model.Registry
	defer model.destroy(&ireg)
	testing.expect_value(t, model.register(&ireg, Item, "count", i64(11)), nil)
	im, icerr := model.compile(&ireg, Item)
	defer model.destroy(&im)
	testing.expect_value(t, icerr, nil)

	src_item := Item {
		name       = "widget",
		count      = 42,
		score      = 3.5,
		active     = true,
		tags       = []string{"alpha", "β"},
		created_at = time.unix(1_700_000_000, 0),
	}
	for spec in msgpack.Spec {
		dumped, derr := msgpack.dump(&im, &src_item, spec, {}, {sort_keys = true})
		testing.expectf(t, derr == nil, "dump item %v: %v", spec, derr)
		defer delete(dumped)

		loaded: Item
		lerr := msgpack.load(&im, dumped, &loaded, spec, nil, {}, context.temp_allocator)
		defer free_all(context.temp_allocator)
		testing.expectf(t, lerr == nil, "load item %v: %v", spec, lerr)
		testing.expect_value(t, loaded.name, "widget")
		testing.expect_value(t, loaded.count, i64(42))
		testing.expect_value(t, loaded.score, 3.5)
		testing.expect_value(t, loaded.active, true)
		testing.expect(t, len(loaded.tags) == 2 && loaded.tags[0] == "alpha" && loaded.tags[1] == "β")
		testing.expect(t, time.diff(loaded.created_at, src_item.created_at) == 0)
	}
}

@(test)
msgpack_model_specs_dups_diagnostics_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Simple :: struct {
		name: string   `model:"len>=3"`,
		age:  i64      `model:"optional,>=0"`,
		tags: []string `model:"optional"`,
		set:  model.Fields_Set,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Simple, "age", i64(18)), nil)
	m, cerr := model.compile(&reg, Simple)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// 1. Default applied when optional field absent; `.Compact` rejects non-compact int (`0xcc 0x05` for 5).
	non_compact := testkit.hex("82 a4 6e616d65 a3 616263 a3 616765 cc 05", context.allocator)
	defer delete(non_compact)
	out: Simple
	testing.expect_value(t, msgpack.load(&m, non_compact, &out, .Msgpack, nil, {}, context.temp_allocator), nil)
	testing.expect_value(t, out.name, "abc")
	testing.expect_value(t, out.age, i64(5))
	free_all(context.temp_allocator)

	out_c: Simple
	cerr_compact := msgpack.load(&m, non_compact, &out_c, .Compact, nil, {}, context.temp_allocator)
	testing.expect(t, cerr_compact != nil)
	free_all(context.temp_allocator)

	// 2. Duplicate keys: `.Refuse` (default) refuses, `.Last` takes the last value.
	dup_src := testkit.hex("82 a4 6e616d65 a3 6f6c64 a4 6e616d65 a3 6e6577", context.allocator)
	defer delete(dup_src)
	out_dup: Simple
	testing.expect(t, msgpack.load(&m, dup_src, &out_dup, .Msgpack, nil, {dups = .Refuse}, context.temp_allocator) != nil)
	free_all(context.temp_allocator)

	out_last: Simple
	testing.expect_value(t, msgpack.load(&m, dup_src, &out_last, .Msgpack, nil, {dups = .Last}, context.temp_allocator), nil)
	testing.expect_value(t, out_last.name, "new")
	testing.expect_value(t, out_last.age, i64(18))
	free_all(context.temp_allocator)

	// 3. Constraint diagnostics collected into `model.Sink`, plus `budget.steps` (lax path).
	bad_vals := testkit.hex("82 a4 6e616d65 a1 78 a3 616765 ff", context.allocator) // name="x" (<3), age=-1 (<0)
	defer delete(bad_vals)
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: Simple
	lerr := msgpack.load(&m, bad_vals, &out_bad, .Msgpack, &sink, {budget = {steps = 1000}}, context.temp_allocator)
	testing.expect(t, lerr != nil && len(sink.entries) >= 2)
	free_all(context.temp_allocator)

	// 4. Budget exceeded on steps (2 containers: root map + tags array exceeds steps = 1).
	two_containers := testkit.hex("82 a4 6e616d65 a3 616263 a4 74616773 91 a1 78", context.allocator)
	defer delete(two_containers)
	out_b: Simple
	berr := msgpack.load(&m, two_containers, &out_b, .Msgpack, nil, {budget = {steps = 1}}, context.temp_allocator)
	testing.expect(t, berr != nil)
	free_all(context.temp_allocator)

	// 5. Invalid arguments to `load`, `dump`, `dump_to`.
	v := Simple{name = "alice", age = 30}
	testing.expect(t, msgpack.load((^model.Model(Simple))(nil), non_compact, &out) != nil)
	testing.expect(t, msgpack.load(&m, non_compact, (^Simple)(nil)) != nil)
	testing.expect(t, msgpack.load(&m, non_compact, &out, msgpack.Spec(99)) != nil)

	_, d1 := msgpack.dump((^model.Model(Simple))(nil), &v)
	testing.expect(t, d1 != nil)
	_, d2 := msgpack.dump(&m, (^Simple)(nil))
	testing.expect(t, d2 != nil)
	_, d3 := msgpack.dump(&m, &v, msgpack.Spec(99))
	testing.expect(t, d3 != nil)
	_, d4 := msgpack.dump(&m, &v, .Msgpack, {}, {indent = 2})
	testing.expect(t, d4 != nil)

	testing.expect(t, msgpack.dump_to({}, &m, &v) != nil)
	fail_sink := io.Writer {
		procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
			return 0, .EOF
		},
	}
	testing.expect(t, msgpack.dump_to(fail_sink, &m, &v) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, (^model.Model(Simple))(nil), &v) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, &m, (^Simple)(nil)) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, &m, &v, msgpack.Spec(99)) != nil)
	testing.expect(t, msgpack.dump_to(fail_sink, &m, &v, .Msgpack, {}, {indent = 2}) != nil)

	// 6. OOM sweep on `msgpack.load` and `msgpack.dump`.
	dumped_ok, derr_ok := msgpack.dump(&m, &v, .Compact)
	testing.expect_value(t, derr_ok, nil)
	defer delete(dumped_ok)

	Sweep_Load :: struct {
		m:   ^model.Model(Simple),
		src: []u8,
	}
	run_load :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Load)(data)
		dst: Simple
		if err := msgpack.load(s.m, s.src, &dst, .Compact, nil, {}, a); err == nil {
			delete(dst.name, a)
		}
	}
	swl := testkit.sweep_failures(run_load, &Sweep_Load{&m, dumped_ok})
	testing.expectf(t, swl.bad == 0 && swl.refused >= 1, "msgpack.load OOM sweep: %v", swl)

	Sweep_Dump :: struct {
		m: ^model.Model(Simple),
		v: ^Simple,
	}
	run_dump :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Dump)(data)
		out_b, err := msgpack.dump(s.m, s.v, .Compact, {}, {}, nil, a)
		if err == nil {
			delete(out_b, a)
		}
	}
	swd := testkit.sweep_failures(run_dump, &Sweep_Dump{&m, &v})
	testing.expectf(t, swd.bad == 0 && swd.refused >= 1, "msgpack.dump OOM sweep: %v", swd)
}

@(test)
msgpack_model_direct_dump_spill_capture_keys_and_temp_zero :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Child :: struct {
		a:   i64,
		msg: string,
	}
	Big :: struct {
		long_field_name_exceeding_thirty_one_bytes_fixstr_limit: string,
		utf8_key_field:                                          i64 `stury:"clé_🚀"`,
		items:                                                   []Child,
		blob:                                                    string,
		extra:                                                   map[string]rules.Value `stury:",unknown"`,
		empty_list:                                              []i64,
		empty_map:                                               map[string]i64,
		set:                                                     model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Big)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	items := make([]Child, 220)
	defer delete(items)
	for i in 0 ..< len(items) {
		items[i] = {a = i64(i) - 100, msg = "payload-entry-0123456789"}
	}
	blob := strings.repeat("0123456789abcdef", 300) // 4800 B (> 4 KiB stack buffer)
	defer delete(blob)
	extra := make(map[string]rules.Value)
	defer delete(extra)
	extra["k1"] = i64(12345)
	extra["k2"] = "captured-value"
	extra["k3"] = true

	big := Big {
		long_field_name_exceeding_thirty_one_bytes_fixstr_limit = "long-key-ok",
		utf8_key_field                                          = -99999,
		items                                                   = items,
		blob                                                    = blob,
		extra                                                   = extra,
	}

	// Parity for both specs across 4 KiB stack spill, capture, long keys, and UTF-8 keys.
	for spec in msgpack.Spec {
		expect_mp_dump_parity(t, &m, &big, spec, {}, {})
		expect_mp_dump_parity(t, &m, &big, spec, {exclude_none = true}, {})
	}

	// Zero temp_allocator usage on direct fast path (plain struct without capture/omit).
	Plain :: struct {
		id:    i64,
		name:  string,
		score: f64,
		flag:  bool,
		tags:  []string,
	}
	preg: model.Registry
	defer model.destroy(&preg)
	pm, pcerr := model.compile(&preg, Plain)
	defer model.destroy(&pm)
	testing.expect_value(t, pcerr, nil)

	pv := Plain{id = 7, name = "widget", score = 1.5, flag = true, tags = {"a", "b"}}
	temp_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temp_track, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&temp_track)
	saved_temp := context.temp_allocator
	context.temp_allocator = mem.tracking_allocator(&temp_track)
	defer context.temp_allocator = saved_temp

	for spec in msgpack.Spec {
		raw, derr := msgpack.dump(&pm, &pv, spec)
		testing.expectf(t, derr == nil && len(raw) > 0, "direct dump with zero temp alloc spec=%v: %v", spec, derr)
		delete(raw)
	}
	testing.expect_value(t, temp_track.total_allocation_count, 0)

	// Non-finite floats are refused cleanly with `.Non_Finite`.
	Float_Box :: struct {
		x: f64,
		y: f32,
	}
	freg: model.Registry
	defer model.destroy(&freg)
	fm, fcerr := model.compile(&freg, Float_Box)
	defer model.destroy(&fm)
	testing.expect_value(t, fcerr, nil)

	bad_f64 := Float_Box{x = math.nan_f64(), y = 1.0}
	_, f1 := msgpack.dump(&fm, &bad_f64, .Compact)
	testing.expect(t, f1 != nil)
	bad_f32 := Float_Box{x = 1.0, y = math.inf_f32(1)}
	_, f2 := msgpack.dump(&fm, &bad_f32, .Msgpack)
	testing.expect(t, f2 != nil)

	// Invalid UTF-8 string is refused cleanly.
	bad_bytes := [?]u8{0xff, 0xfe}
	bad_utf8 := Plain{name = string(bad_bytes[:])}
	_, uerr := msgpack.dump(&pm, &bad_utf8, .Compact)
	testing.expect(t, uerr != nil)

	// OOM sweep across 4 KiB spill boundary.
	Sweep_Big :: struct {
		m: ^model.Model(Big),
		v: ^Big,
	}
	run_big :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Big)(data)
		out_b, err := msgpack.dump(s.m, s.v, .Compact, {}, {}, nil, a)
		if err == nil {
			delete(out_b, a)
		}
	}
	context.temp_allocator = saved_temp
	swb := testkit.sweep_failures(run_big, &Sweep_Big{&m, &big})
	testing.expectf(t, swb.bad == 0 && swb.refused >= 1, "msgpack.dump spill OOM sweep: %v", swb)

	// Zero / nil allocator fails cleanly on spilled payload.
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := msgpack.dump(&m, &big, .Compact, {}, {}, nil, bad_alloc)
		testing.expect(t, aerr != nil)
	}
}
