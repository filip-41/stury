// Direct-buffer `json.dump` / `json.dump_to` parity against `model.dump_document` + `json.write`,
// streaming `json.load` spec/dup-policy coverage, and OOM / short-resize safety.
package json_tests

import "base:runtime"
import "core:encoding/uuid"
import "core:io"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit"

// Allocator wrapper that returns a short block (< `write.ROOM_MAX`) on the Nth resize so `write.room`
// drops `out.buf` to `nil` and returns `nil`, exercising every NULL-safe OOM bailout path.
@(private = "file")
Short_Resize_Alloc :: struct {
	backing:    runtime.Allocator,
	resizes:    int,
	fail_after: int,
}

@(private = "file")
short_resize_allocator :: proc(s: ^Short_Resize_Alloc) -> runtime.Allocator {
	return {
		data = s,
		procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			s := (^Short_Resize_Alloc)(data)
			if mode == .Resize || mode == .Resize_Non_Zeroed {
				s.resizes += 1
				if s.resizes > s.fail_after {
					// Free old memory and return a valid tiny block (< write.ROOM_MAX) with err == nil.
					if old_memory != nil {
						runtime.mem_free_with_size(old_memory, old_size, s.backing, loc)
					}
					tiny, err := runtime.mem_alloc(64, max(alignment, 1), s.backing, loc)
					return tiny, err
				}
			}
			return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
		},
	}
}

@(private = "file")
expect_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	opts := model.Dump_Opts{},
	wopts := json.Write_Options{},
	loc := #caller_location,
) {
	ref_doc, rderr := model.dump_document(m, v, opts, nil, context.allocator)
	testing.expectf(t, rderr == nil, "ref dump_document failed: %v", rderr, loc = loc)
	if rderr != nil {
		return
	}
	defer tape.destroy(&ref_doc)

	ref_bytes, _, rwerr := json.write(&ref_doc, .Json, wopts, context.allocator)
	testing.expectf(t, rwerr == nil, "ref json.write failed: %v", rwerr, loc = loc)
	if rwerr != nil {
		return
	}
	defer delete(ref_bytes)

	got, derr := json.dump(m, v, opts, wopts, nil, context.allocator)
	testing.expectf(t, derr == nil, "json.dump failed (wopts=%v): %v", wopts, derr, loc = loc)
	if derr != nil {
		return
	}
	defer delete(got)
	testing.expectf(t, string(got) == string(ref_bytes), "json.dump mismatch (wopts=%v):\ngot:  %s\nwant: %s", wopts, string(got), string(ref_bytes), loc = loc)

	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	serr := json.dump_to(strings.to_writer(&sb), m, v, opts, wopts, nil, context.allocator)
	testing.expectf(t, serr == nil, "json.dump_to failed (wopts=%v): %v", wopts, serr, loc = loc)
	testing.expectf(t, strings.to_string(sb) == string(ref_bytes), "json.dump_to mismatch (wopts=%v):\ngot:  %s\nwant: %s", wopts, strings.to_string(sb), string(ref_bytes), loc = loc)
}

@(test)
json_dump_parity_complex_types_and_options :: proc(t: ^testing.T) {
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
	Scalar_U :: union {
		i64,
		string,
	}

	Leaf :: struct {
		label:  string `model:"len>=1"`,
		weight: f64,
	}
	Record :: struct {
		id:          i64                  `model:"read_only"`,
		title:       string               `model:"len>=2"`,
		long_utf8:   string,
		escaped:     string,
		secret_tok:  string               `model:"secret"`,
		write_only:  string               `model:"write_only,optional"`,
		flag:        bool,
		whole_f64:   f64,
		neg_zero:    f64,
		frac_f32:    f32,
		sci_f64:     f64,
		small_u:     u64,
		role:        Role,
		perms:       Perms,
		nick:        Maybe(string)        `model:"optional"`,
		opt_count:   int                  `model:"optional"`,
		omit_empty:  string               `stury:",omitempty"`,
		omit_unset:  Maybe(i64)           `stury:",omitunset"`,
		leaf_ptr:    ^Leaf,
		nil_ptr:     ^Leaf,
		pet:         Pet,
		nil_pet:     Pet,
		scalar_u:    Scalar_U,
		tags:        []string,
		nums:        [3]i32,
		fixed_list:  [dynamic; 4]string,
		scores:      map[string]i64,
		by_int:      map[int]string,
		created_at:  time.Time,
		uid:         uuid.Identifier,
		raw_bytes:   []u8,
		hex_data:    model.Hex,
		dec:         model.Decimal,
		num_text:    model.Number_Text,
		dyn_val:     rules.Value,
		set:         model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Record, "opt_count", 7), nil)
	testing.expect_value(t, model.register_union(&reg, model.Union_Rule{type = Pet, mode = .Tag, tag = "kind"}), runtime.Allocator_Error.None)

	m, cerr := model.compile(&reg, Record)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	leaf := Leaf{label = "oak", weight = 12.5}
	ref_src := transmute([]u8)string(`{"nested":[1,true,null,"hi"]}`)
	ref_doc, berr := json.build(ref_src)
	defer tape.destroy(&ref_doc)
	testing.expect_value(t, berr, nil)

	scores := make(map[string]i64)
	defer delete(scores)
	scores["zeta"] = 1
	scores["alpha"] = 2
	scores["mu"] = 3

	by_int := make(map[int]string)
	defer delete(by_int)
	by_int[10] = "ten"
	by_int[2] = "two"

	rep_ab := strings.repeat("abcdef", 10)
	defer delete(rep_ab)
	long_utf8 := strings.concatenate({"Théâtre café — 日本語 🚀 ", rep_ab})
	defer delete(long_utf8)

	rec := Record{
		id         = 42,
		title      = "hello",
		long_utf8  = long_utf8,
		escaped    = "quote:\" slash:\\ nl:\n tab:\t ctrl:\x01\x1f end",
		secret_tok = "s3cr3t-token",
		write_only = "must-not-dump",
		flag       = true,
		whole_f64  = 396.0,
		neg_zero   = math.copy_sign_f64(0.0, -1.0),
		frac_f32   = 1.25,
		sci_f64    = 1e+12,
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
		nil_pet    = nil,
		scalar_u   = i64(-99),
		tags       = []string{"a", "b\nc", "é"},
		nums       = {1, 0, -2},
		scores     = scores,
		by_int     = by_int,
		created_at = time.unix(1_700_000_000, 123_000_000),
		uid        = {0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10},
		raw_bytes  = []u8{0xDE, 0xAD, 0xBE, 0xEF},
		hex_data   = model.Hex([]u8{0x0A, 0xFF}),
		dec        = {text = "12345.67890"},
		num_text   = {text = "999999999999999999999999999"},
		dyn_val    = rules.Node_Ref{&ref_doc, tape.ROOT},
	}
	append(&rec.fixed_list, "one", "two")

	// Mark only `title` and `flag` as set via `json.load` on a copy for `exclude_unset` parity.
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
	wopts_cases := [?]json.Write_Options{
		{},
		{indent = 2},
		{indent = 4},
		{tab = true},
		{ascii = true},
		{indent = 2, ascii = true},
		{sort_keys = true},
		{sort_keys = true, indent = 2},
		{framing = .Lines},
		{framing = .Seq},
		{framing = .Seq, indent = 2},
	}

	for dopts in dopts_cases {
		expect_dump_parity(t, &m, &rec, dopts, {})
		expect_dump_parity(t, &m, &rec, dopts, {indent = 2, ascii = true})
	}
	for wopts in wopts_cases {
		expect_dump_parity(t, &m, &rec, {}, wopts)
	}

	// Verify write_only never appears and secret is redacted when redact = true.
	plain, perr := json.dump(&m, &rec)
	defer delete(plain)
	testing.expect_value(t, perr, nil)
	testing.expect(t, !strings.contains(string(plain), "must-not-dump"))
	testing.expect(t, strings.contains(string(plain), `"whole_f64":396,`))
	testing.expect(t, strings.contains(string(plain), `"s3cr3t-token"`))

	redacted, rerr := json.dump(&m, &rec, {redact = true})
	defer delete(redacted)
	testing.expect_value(t, rerr, nil)
	testing.expect(t, !strings.contains(string(redacted), "s3cr3t-token"))
}

@(test)
json_dump_deep_nesting_refusals_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Deep nesting > 64 levels grows `Json_Dump` container stack cleanly and matches `model.dump_document`.
	Node :: struct {
		name: string,
		next: ^Node `stury:",omitunset"`,
	}
	mn, cerr := model.compile(&model.Registry{}, Node)
	defer model.destroy(&mn)
	testing.expect_value(t, cerr, nil)

	nodes := make([]Node, 90)
	defer delete(nodes)
	for i in 0 ..< len(nodes) {
		nodes[i].name = "n"
		if i + 1 < len(nodes) {
			nodes[i].next = &nodes[i + 1]
		}
	}
	expect_dump_parity(t, &mn, &nodes[0], {}, {})
	expect_dump_parity(t, &mn, &nodes[0], {}, {indent = 2})

	// 2. `check = true` failure reports `.Check_Failed` and populates sink.
	Checked :: struct {
		name: string `model:"len>=3"`,
		num:  f64,
		nt:   model.Number_Text,
	}
	mc, ccerr := model.compile(&model.Registry{}, Checked)
	defer model.destroy(&mc)
	testing.expect_value(t, ccerr, nil)

	bad_chk := Checked{name = "x"}
	chk_sink: model.Sink
	model.sink_init(&chk_sink)
	defer model.destroy(&chk_sink)
	_, chk_err := json.dump(&mc, &bad_chk, {check = true}, {}, &chk_sink)
	me, is_me := chk_err.(model.Model_Error)
	testing.expectf(t, is_me && me.kind == .Check_Failed, "got %v, want Check_Failed", chk_err)
	testing.expect(t, len(chk_sink.entries) > 0)

	// 3. Non-finite float -> `.Non_Finite`.
	bad_flt := Checked{name = "abc", num = math.nan_f64()}
	_, ferr := json.dump(&mc, &bad_flt)
	fme, is_fme := ferr.(model.Model_Error)
	testing.expectf(t, is_fme && fme.kind == .Non_Finite, "got %v, want Non_Finite", ferr)

	// 4. Invalid UTF-8 string -> `write.Refused{.No_Spelling}`.
	bad_utf8_bytes := [3]u8{0xFF, 0xFE, 0xFD}
	bad_utf8 := Checked{name = string(bad_utf8_bytes[:])}
	_, uerr := json.dump(&mc, &bad_utf8)
	uw, is_uw := uerr.(write.Error)
	ur, is_ur := uw.(write.Refused)
	testing.expectf(t, is_uw && is_ur && ur.why == .No_Spelling, "got %v, want Refused(.No_Spelling)", uerr)

	// 5. Invalid `Number_Text` -> `write.Refused{.No_Spelling}`.
	bad_nt := Checked{name = "abc", nt = {text = "not_a_number"}}
	_, nterr := json.dump(&mc, &bad_nt)
	ntw, is_ntw := nterr.(write.Error)
	ntr, is_ntr := ntw.(write.Refused)
	testing.expectf(t, is_ntw && is_ntr && ntr.why == .No_Spelling, "got %v, want Refused(.No_Spelling)", nterr)

	// 6. Nil model / nil value / nil sink / bad write options.
	_, nil_err := json.dump((^model.Model(Checked))(nil), &bad_chk)
	nil_me, is_nil_me := nil_err.(model.Model_Error)
	testing.expectf(t, is_nil_me && nil_me.kind == .Bad_Option, "nil model: %v", nil_err)

	sink_err := json.dump_to(io.Writer{}, &mc, &bad_chk)
	sw, is_sw := sink_err.(write.Error)
	sbo, is_sbo := sw.(tape.Bad_Option)
	testing.expectf(t, is_sw && is_sbo && sbo.option == "sink", "nil sink: %v", sink_err)

	_, fmt_err := json.dump(&mc, &bad_chk, {}, {format = tape.Dsv_Options{}})
	fw, is_fw := fmt_err.(write.Error)
	fbo, is_fbo := fw.(tape.Bad_Option)
	testing.expectf(t, is_fw && is_fbo && fbo.option == "format", "foreign format: %v", fmt_err)

	// 7. Failing sink (`io.Error.EOF`).
	Big :: struct {
		items: []string,
	}
	mb, berr := model.compile(&model.Registry{}, Big)
	defer model.destroy(&mb)
	testing.expect_value(t, berr, nil)

	big := Big{items = make([]string, 300)}
	defer delete(big.items)
	chunk := strings.repeat("hello-world-0123456789-", 20)
	defer delete(chunk)
	for i in 0 ..< len(big.items) {
		big.items[i] = chunk
	}
	fail_sink := io.Writer{
		procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
			return 0, .EOF
		},
	}
	io_res := json.dump_to(fail_sink, &mb, &big)
	iow, is_iow := io_res.(write.Error)
	ioe, is_ioe := iow.(io.Error)
	testing.expectf(t, is_iow && is_ioe && ioe == .EOF, "failing sink: %v", io_res)

	// 8. OOM via `mem.nil_allocator()`, zero allocator, and short-returning resize allocator (`write.room` returns `nil`).
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := json.dump(&mb, &big, {}, {}, nil, bad_alloc)
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "nil/zero alloc: %v", aerr)
	}
	for wopts in ([?]json.Write_Options{{}, {indent = 2}, {ascii = true}}) {
		sra := Short_Resize_Alloc{backing = context.allocator, fail_after = 0}
		_, aerr := json.dump(&mb, &big, {}, wopts, nil, short_resize_allocator(&sra))
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom && sra.resizes > 0, "short-resize dump wopts=%v: %v (resizes=%d)", wopts, aerr, sra.resizes)
	}
}

@(test)
json_load_specs_and_duplicate_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Item :: struct {
		a: i64,
		b: string,
	}
	m, cerr := model.compile(&model.Registry{}, Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Default policy is `.Refuse` on JSON.
	dup_src := transmute([]u8)string(`{"a":1,"a":2,"b":"ok"}`)
	v: Item
	err := json.load(&m, dup_src, &v)
	me, is_me := err.(model.Model_Error)
	testing.expectf(t, is_me && me.kind == .Duplicate_Key, "default dups: %v", err)

	// `.Last` and `.First` use the non-refusing walk.
	v_last: Item
	testing.expect_value(t, json.load(&m, dup_src, &v_last, .Json, nil, {dups = .Last}, context.temp_allocator), nil)
	testing.expect_value(t, v_last, Item{a = 2, b = "ok"})

	v_first: Item
	testing.expect_value(t, json.load(&m, dup_src, &v_first, .Json, nil, {dups = .First}, context.temp_allocator), nil)
	testing.expect_value(t, v_first, Item{a = 1, b = "ok"})

	// JSONC and JSON5 specs with step budget (lax walk).
	v_c: Item
	testing.expect_value(t, json.load(&m, transmute([]u8)string(`/* c */ {"a": 7, "b": "c",}`), &v_c, .Jsonc, nil, {budget = {steps = 100}}, context.temp_allocator), nil)
	testing.expect_value(t, v_c, Item{a = 7, b = "c"})

	v_5: Item
	testing.expect_value(t, json.load(&m, transmute([]u8)string(`{a: 0x10, b: 'five',}`), &v_5, .Json5, nil, {}, context.temp_allocator), nil)
	testing.expect_value(t, v_5, Item{a = 16, b = "five"})

	free_all(context.temp_allocator)
}

@(test)
json_dump_stack_spill_non_struct_roots_capture_custom_and_temp_alloc :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Stack-buffer spill boundary: sweep string lengths across compact and pretty slop boundaries
	// with clean ASCII, escaped/UTF-8 text, framing, and tracking allocator (zero leaks, zero temp allocs).
	Spill_Rec :: struct {
		pad:     string,
		tail:    string,
		escaped: string,
		num:     f64,
		nt:      model.Number_Text,
	}
	ms, mserr := model.compile(nil, Spill_Rec)
	defer model.destroy(&ms)
	testing.expect_value(t, mserr, nil)

	pad_src := strings.repeat("abcdefghij", 450)
	defer delete(pad_src)

	temp_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temp_track, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&temp_track)

	out_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&out_track, context.allocator)
	defer mem.tracking_allocator_destroy(&out_track)
	out_alloc := mem.tracking_allocator(&out_track)

	{
		context.temp_allocator = mem.tracking_allocator(&temp_track)
		for n in ([]int{0, 16, 32, 33, 128, 1950, 2000, 2048, 3700, 3750, 3800, 4090, 4100, 4400}) {
			rec := Spill_Rec{
				pad     = pad_src[:n],
				tail    = "end-tail",
				escaped = "a\"b\ncé",
				num     = 12.0,
				nt      = {text = "12345678901234567890"},
			}
			for wopts in ([]json.Write_Options{{}, {indent = 2}, {ascii = true}, {framing = .Lines}, {framing = .Seq, indent = 2}}) {
				got, derr := json.dump(&ms, &rec, {}, wopts, nil, out_alloc)
				testing.expectf(t, derr == nil, "spill n=%d wopts=%v err=%v", n, wopts, derr)
				if derr == nil {
					delete(got, out_alloc)
				}
			}
		}
		testing.expect_value(t, temp_track.total_allocation_count, 0)
	}
	testing.expect_value(t, len(out_track.allocation_map), 0)

	// Verify exact parity right across the 4096-byte stack spill boundary.
	for n in ([]int{1980, 2020, 3740, 3770, 4080, 4120}) {
		rec := Spill_Rec{
			pad     = pad_src[:n],
			tail    = "tail-value-123456789012345678901234567890",
			escaped = "quote:\" slash:\\ 日本語",
			num     = 42.0,
			nt      = {text = "9999999999999999999999"},
		}
		expect_dump_parity(t, &ms, &rec, {}, {})
		expect_dump_parity(t, &ms, &rec, {}, {indent = 2})
		expect_dump_parity(t, &ms, &rec, {}, {indent = 2, ascii = true})
		expect_dump_parity(t, &ms, &rec, {}, {framing = .Lines})
		expect_dump_parity(t, &ms, &rec, {}, {framing = .Seq})
	}

	// 2. Non-struct roots: slices, maps, scalars, unions, bit_set, rules.Value.
	m_i64_slice, e1 := model.compile(nil, []i64)
	defer model.destroy(&m_i64_slice)
	testing.expect_value(t, e1, nil)
	i64s := []i64{-1, 0, 42, max(i64)}
	expect_dump_parity(t, &m_i64_slice, &i64s, {}, {})
	expect_dump_parity(t, &m_i64_slice, &i64s, {}, {indent = 2})

	m_f64_slice, e2 := model.compile(nil, []f64)
	defer model.destroy(&m_f64_slice)
	testing.expect_value(t, e2, nil)
	f64s := []f64{1.0, 2.5, -0.0}
	expect_dump_parity(t, &m_f64_slice, &f64s, {}, {})
	expect_dump_parity(t, &m_f64_slice, &f64s, {}, {indent = 2})

	// Primitive list NaN reports exact index pointer into sink.
	bad_f64s := []f64{1.0, 2.0, math.nan_f64(), 4.0}
	nan_sink: model.Sink
	defer model.destroy(&nan_sink)
	_, nan_err := json.dump(&m_f64_slice, &bad_f64s, {}, {}, &nan_sink)
	nan_me, is_nan_me := nan_err.(model.Model_Error)
	testing.expectf(t, is_nan_me && nan_me.kind == .Non_Finite, "prim list nan: %v", nan_err)
	testing.expect(t, len(nan_sink.entries) == 1 && nan_sink.entries[0].pointer == "/2")

	m_map, e3 := model.compile(nil, map[string]i64)
	defer model.destroy(&m_map)
	testing.expect_value(t, e3, nil)
	rm := make(map[string]i64)
	defer delete(rm)
	rm["b"] = 2
	rm["a"] = 1
	expect_dump_parity(t, &m_map, &rm, {}, {})
	expect_dump_parity(t, &m_map, &rm, {}, {indent = 2})

	m_str, e4 := model.compile(nil, string)
	defer model.destroy(&m_str)
	testing.expect_value(t, e4, nil)
	rs := "hello world"
	expect_dump_parity(t, &m_str, &rs, {}, {})

	// 3. List-of-structs frame reuse (both empty structs and populated structs) + custom carrier + capture + long bytes/hex.
	Point :: struct {
		x, y: i64,
	}
	Empty_St :: struct {
		hidden: string `model:"write_only,optional"`,
	}
	Wrapped :: struct {
		val: i64,
	}
	Carrier_St :: struct {
		doubled: i64,
	}
	Cap_Host :: struct {
		a:       i32,
		wide:    b32,
		cs:      cstring,
		nil_cs:  cstring,
		pts:     []Point,
		empties: []Empty_St,
		custom:  Wrapped,
		big_b64: []u8,
		big_hex: model.Hex,
		extra:   map[string]i32 `stury:",unknown"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register_custom(&reg, model.Custom(Wrapped, Carrier_St){
		from = proc(c: ^Carrier_St, out: ^Wrapped, a: runtime.Allocator) -> model.Error_Kind {
			out.val = c.doubled / 2
			return .None
		},
		to = proc(v: ^Wrapped, a: runtime.Allocator) -> (Carrier_St, model.Error_Kind) {
			if v.val < 0 {
				return {}, .Custom
			}
			return {doubled = v.val * 2}, .None
		},
	}), runtime.Allocator_Error.None)

	mc, mcerr := model.compile(&reg, Cap_Host)
	defer model.destroy(&mc)
	testing.expect_value(t, mcerr, nil)

	big_raw := make([]u8, 600)
	defer delete(big_raw)
	for i in 0 ..< len(big_raw) {
		big_raw[i] = u8(i & 0xFF)
	}
	extra := make(map[string]i32)
	defer delete(extra)
	extra["z_extra"] = 9
	extra["b_extra"] = 4

	host := Cap_Host{
		a       = 1,
		wide    = true,
		cs      = "cstr-ok",
		nil_cs  = nil,
		pts     = {{1, 2}, {3, 4}, {5, 6}},
		empties = {{hidden = "a"}, {hidden = "b"}},
		custom  = {val = 21},
		big_b64 = big_raw,
		big_hex = model.Hex(big_raw),
		extra   = extra,
	}
	expect_dump_parity(t, &mc, &host, {}, {})
	expect_dump_parity(t, &mc, &host, {}, {indent = 2})
	expect_dump_parity(t, &mc, &host, {redact_paths = []string{"/pts/1/x", "/extra/z_extra"}}, {})
	expect_dump_parity(t, &mc, &host, {redact_paths = []string{"/pts/1"}}, {indent = 2})

	// Capture duplicate key reports exact JSON pointer even without sink.
	dup_extra := make(map[string]i32)
	defer delete(dup_extra)
	dup_extra["a"] = 99
	bad_cap := host
	bad_cap.extra = dup_extra
	_, cap_err := json.dump(&mc, &bad_cap)
	defer model.error_destroy(cap_err)
	cap_me, is_cap_me := cap_err.(model.Model_Error)
	testing.expectf(t, is_cap_me && cap_me.kind == .Duplicate_Key && cap_me.pointer == "/a", "capture dup: %v", cap_err)

	// Custom converter failure reports pointer into sink.
	bad_cust := host
	bad_cust.custom = {val = -1}
	cust_sink: model.Sink
	defer model.destroy(&cust_sink)
	_, cust_err := json.dump(&mc, &bad_cust, {}, {}, &cust_sink)
	cust_me, is_cust_me := cust_err.(model.Model_Error)
	testing.expectf(t, is_cust_me && cust_me.kind == .Custom, "custom fail: %v", cust_err)
	testing.expect(t, len(cust_sink.entries) == 1 && cust_sink.entries[0].pointer == "/custom")

	// Cyclic pointer stops cleanly at `tape.DEFAULT_DEPTH`.
	Cycle :: struct {
		next: ^Cycle `model:"optional"`,
	}
	mcyc, cycerr := model.compile(nil, Cycle)
	defer model.destroy(&mcyc)
	testing.expect_value(t, cycerr, nil)
	cyc: Cycle
	cyc.next = &cyc
	_, cderr := json.dump(&mcyc, &cyc)
	cte, is_cte := cderr.(tape.Error)
	cexc, is_cexc := cte.(tape.Exceeded)
	testing.expectf(t, is_cte && is_cexc && cexc.kind == .Depth, "cycle dump: %v", cderr)
}
