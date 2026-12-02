// Direct-buffer `cbor.dump` / `cbor.dump_to` parity against `model.dump_document` + `cbor.write`,
// streaming `cbor.load` spec/dup-policy coverage, and OOM / short-resize safety (for both `dump` and `marshal`).
package cbor_tests

import "base:runtime"
import "core:bytes"
import "core:encoding/uuid"
import "core:io"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:cbor"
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
	spec := cbor.Spec.Cbor,
	opts := model.Dump_Opts{},
	wopts := cbor.Write_Options{},
	loc := #caller_location,
) {
	ref_doc, rderr := model.dump_document(m, v, opts, nil, context.allocator)
	testing.expectf(t, rderr == nil, "ref dump_document failed: %v", rderr, loc = loc)
	if rderr != nil {
		return
	}
	defer tape.destroy(&ref_doc)

	ref_bytes, _, rwerr := cbor.write(&ref_doc, spec, wopts, context.allocator)
	testing.expectf(t, rwerr == nil, "ref cbor.write failed (spec=%v): %v", spec, rwerr, loc = loc)
	if rwerr != nil {
		return
	}
	defer delete(ref_bytes)

	got, derr := cbor.dump(m, v, spec, opts, wopts, nil, context.allocator)
	testing.expectf(t, derr == nil, "cbor.dump failed (spec=%v wopts=%v): %v", spec, wopts, derr, loc = loc)
	if derr != nil {
		return
	}
	defer delete(got)

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 0, context.allocator)
	defer bytes.buffer_destroy(&buf)
	serr := cbor.dump_to(bytes.buffer_to_stream(&buf), m, v, spec, opts, wopts, nil, context.allocator)
	testing.expectf(t, serr == nil, "cbor.dump_to failed (spec=%v wopts=%v): %v", spec, wopts, serr, loc = loc)
	stream_bytes := bytes.buffer_to_bytes(&buf)

	testing.expectf(t, bytes.equal(got, stream_bytes), "cbor.dump vs cbor.dump_to mismatch (spec=%v wopts=%v)", spec, wopts, loc = loc)
	testing.expectf(t, cbor.validate(got, spec) == nil, "cbor.dump invalid for %v: %v", spec, cbor.validate(got, spec), loc = loc)

	if (spec != .Cbor && spec != .Preferred) || wopts.sort_keys || wopts.node != tape.ROOT {
		testing.expectf(t, bytes.equal(got, ref_bytes), "cbor.dump byte mismatch (spec=%v wopts=%v): got %d B, want %d B", spec, wopts, len(got), len(ref_bytes), loc = loc)
		return
	}

	got_doc, gerr := cbor.build(got, .Cbor, {}, context.allocator)
	testing.expectf(t, gerr == nil, "cbor.build(got) failed: %v", gerr, loc = loc)
	if gerr != nil {
		return
	}
	defer tape.destroy(&got_doc)

	ref_cbor_doc, rberr := cbor.build(ref_bytes, .Cbor, {}, context.allocator)
	testing.expectf(t, rberr == nil, "cbor.build(ref) failed: %v", rberr, loc = loc)
	if rberr != nil {
		return
	}
	defer tape.destroy(&ref_cbor_doc)

	cbor_docs_agree(t, &ref_cbor_doc, tape.ROOT, &got_doc, tape.ROOT, loc)
}

// Structural equality between two CBOR documents where `model.dump_document` strips `.0` on whole floats (encoding
// them as CBOR integers) while direct `cbor.dump` keeps `f64`/`f32` values as CBOR floats (matching `cbor.marshal`).
@(private = "file")
cbor_docs_agree :: proc(t: ^testing.T, x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, loc := #caller_location) {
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
		// Allow ref `.Int`/`.Uint` (from `dump_document` stripping `.0`, including `-0.0` -> `0`) to match direct CBOR `.Float`.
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
		cbor_docs_agree(t, x, va, y, vb, loc)
	}
}

@(test)
cbor_dump_parity_complex_types_and_options :: proc(t: ^testing.T) {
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
		id:         i64                 `model:"read_only"`,
		title:      string              `model:"len>=2"`,
		long_utf8:  string,
		escaped:    string,
		secret_tok: string              `model:"secret"`,
		write_only: string              `model:"write_only,optional"`,
		flag:       bool,
		whole_f64:  f64,
		neg_zero:   f64,
		frac_f32:   f32,
		sci_f64:    f64,
		small_u:    u64,
		role:       Role,
		perms:      Perms,
		nick:       Maybe(string)       `model:"optional"`,
		opt_count:  int                 `model:"optional"`,
		omit_empty: string              `stury:",omitempty"`,
		omit_unset: Maybe(i64)          `stury:",omitunset"`,
		leaf_ptr:   ^Leaf,
		nil_ptr:    ^Leaf,
		pet:        Pet,
		nil_pet:    Pet,
		scalar_u:   Scalar_U,
		tags:       []string,
		nums:       [3]i32,
		fixed_list: [dynamic; 4]string,
		scores:     map[string]i64,
		by_int:     map[int]string,
		created_at: time.Time,
		uid:        uuid.Identifier,
		raw_bytes:  []u8,
		hex_data:   model.Hex,
		dec:        model.Decimal,
		num_text:   model.Number_Text,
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

	for dopts in dopts_cases {
		expect_dump_parity(t, &m, &rec, .Cbor, dopts, {})
		expect_dump_parity(t, &m, &rec, .Preferred, dopts, {})
	}
	for spec in cbor.Spec {
		expect_dump_parity(t, &m, &rec, spec, {}, {})
	}
	expect_dump_parity(t, &m, &rec, .Cbor, {}, {sort_keys = true})

	// Verify write_only never appears and secret is redacted when redact = true.
	plain, perr := cbor.dump(&m, &rec)
	defer delete(plain)
	testing.expect_value(t, perr, nil)
	testing.expect(t, !bytes.contains(plain, transmute([]u8)string("must-not-dump")))
	testing.expect(t, bytes.contains(plain, transmute([]u8)string("s3cr3t-token")))

	redacted, rerr := cbor.dump(&m, &rec, .Cbor, {redact = true})
	defer delete(redacted)
	testing.expect_value(t, rerr, nil)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("s3cr3t-token")))
}

@(test)
cbor_dump_deep_nesting_refusals_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Deep nesting > 64 levels grows container stack cleanly and matches `model.dump_document`.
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
	expect_dump_parity(t, &mn, &nodes[0], .Cbor)
	expect_dump_parity(t, &mn, &nodes[0], .Deterministic)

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
	_, chk_err := cbor.dump(&mc, &bad_chk, .Cbor, {check = true}, {}, &chk_sink)
	me, is_me := chk_err.(model.Model_Error)
	testing.expectf(t, is_me && me.kind == .Check_Failed, "got %v, want Check_Failed", chk_err)
	testing.expect(t, len(chk_sink.entries) > 0)

	// 3. Non-finite float -> `.Non_Finite`.
	bad_flt := Checked{name = "abc", num = math.nan_f64()}
	_, ferr := cbor.dump(&mc, &bad_flt)
	fme, is_fme := ferr.(model.Model_Error)
	testing.expectf(t, is_fme && fme.kind == .Non_Finite, "got %v, want Non_Finite", ferr)

	// 4. Invalid UTF-8 string -> `write.Refused{.No_Spelling}`.
	bad_utf8_bytes := [3]u8{0xFF, 0xFE, 0xFD}
	bad_utf8 := Checked{name = string(bad_utf8_bytes[:])}
	_, uerr := cbor.dump(&mc, &bad_utf8)
	uw, is_uw := uerr.(write.Error)
	ur, is_ur := uw.(write.Refused)
	testing.expectf(t, is_uw && is_ur && ur.why == .No_Spelling, "got %v, want Refused(.No_Spelling)", uerr)

	// 5. Invalid `Number_Text` -> `write.Refused{.No_Spelling}`.
	bad_nt := Checked{name = "abc", nt = {text = "not_a_number"}}
	_, nterr := cbor.dump(&mc, &bad_nt)
	ntw, is_ntw := nterr.(write.Error)
	ntr, is_ntr := ntw.(write.Refused)
	testing.expectf(t, is_ntw && is_ntr && ntr.why == .No_Spelling, "got %v, want Refused(.No_Spelling)", nterr)

	// 6. Nil model / nil value / nil sink / bad write options.
	_, nil_err := cbor.dump((^model.Model(Checked))(nil), &bad_chk)
	nil_me, is_nil_me := nil_err.(model.Model_Error)
	testing.expectf(t, is_nil_me && nil_me.kind == .Bad_Option, "nil model: %v", nil_err)

	sink_err := cbor.dump_to(io.Writer{}, &mc, &bad_chk)
	sw, is_sw := sink_err.(write.Error)
	sbo, is_sbo := sw.(tape.Bad_Option)
	testing.expectf(t, is_sw && is_sbo && sbo.option == "sink", "nil sink: %v", sink_err)

	_, fmt_err := cbor.dump(&mc, &bad_chk, .Cbor, {}, {format = tape.Dsv_Options{}})
	fw, is_fw := fmt_err.(write.Error)
	fbo, is_fbo := fw.(tape.Bad_Option)
	testing.expectf(t, is_fw && is_fbo && fbo.option == "format", "foreign format: %v", fmt_err)

	_, ind_err := cbor.dump(&mc, &bad_chk, .Cbor, {}, {indent = 2})
	iw, is_iw := ind_err.(write.Error)
	ibo, is_ibo := iw.(tape.Bad_Option)
	testing.expectf(t, is_iw && is_ibo && ibo.option == "indent", "indent: %v", ind_err)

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
	io_res := cbor.dump_to(fail_sink, &mb, &big)
	iow, is_iow := io_res.(write.Error)
	ioe, is_ioe := iow.(io.Error)
	testing.expectf(t, is_iow && is_ioe && ioe == .EOF, "failing sink: %v", io_res)

	// 8. OOM via `mem.nil_allocator()`, zero allocator, and short-returning resize allocator for BOTH `dump` and `marshal`.
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := cbor.dump(&mb, &big, .Cbor, {}, {}, nil, bad_alloc)
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "dump nil/zero alloc: %v", aerr)

		_, merr := cbor.marshal(&big, .Cbor, {}, nil, bad_alloc)
		_, is_moom := merr.(runtime.Allocator_Error)
		testing.expectf(t, is_moom, "marshal nil/zero alloc: %v", merr)
	}
	// Direct-buffer `cbor.dump(..., .Cbor/.Preferred)` and `cbor.marshal` resize `write.Out`, so short-resize triggers OOM cleanly.
	for spec in ([?]cbor.Spec{.Cbor, .Preferred}) {
		sra := Short_Resize_Alloc{backing = context.allocator, fail_after = 0}
		sa := short_resize_allocator(&sra)
		out, aerr := cbor.dump(&mb, &big, spec, {}, {}, nil, sa)
		if aerr == nil {
			delete(out, sa)
		}
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom && sra.resizes > 0, "short-resize dump %v: %v (resizes=%d)", spec, aerr, sra.resizes)
	}
	for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic}) {
		sra2 := Short_Resize_Alloc{backing = context.allocator, fail_after = 0}
		sa2 := short_resize_allocator(&sra2)
		out2, merr := cbor.marshal(&big, spec, {}, nil, sa2)
		if merr == nil {
			delete(out2, sa2)
		}
		_, is_moom := merr.(runtime.Allocator_Error)
		testing.expectf(t, is_moom && sra2.resizes > 0, "short-resize marshal spec=%v: %v (resizes=%d)", spec, merr, sra2.resizes)
	}
}

@(test)
cbor_load_specs_and_duplicate_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Item :: struct {
		a: i64,
		b: string,
	}
	m, cerr := model.compile(&model.Registry{}, Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// {"a": 1, "a": 2, "b": "ok"} in CBOR
	dup_src := []u8{0xA3, 0x61, 'a', 0x01, 0x61, 'a', 0x02, 0x61, 'b', 0x62, 'o', 'k'}
	v: Item
	err := cbor.load(&m, dup_src, &v)
	me, is_me := err.(model.Model_Error)
	testing.expectf(t, is_me && me.kind == .Duplicate_Key, "default dups: %v", err)

	v_last: Item
	testing.expect_value(t, cbor.load(&m, dup_src, &v_last, .Cbor, nil, {dups = .Last}, context.temp_allocator), nil)
	testing.expect_value(t, v_last, Item{a = 2, b = "ok"})

	v_first: Item
	testing.expect_value(t, cbor.load(&m, dup_src, &v_first, .Cbor, nil, {dups = .First}, context.temp_allocator), nil)
	testing.expect_value(t, v_first, Item{a = 1, b = "ok"})

	// Round-trip across all 4 specs and with step budget (lax walk).
	orig := Item{a = -42, b = "hello"}
	for spec in cbor.Spec {
		enc, derr := cbor.dump(&m, &orig, spec, {}, {}, nil, context.temp_allocator)
		testing.expectf(t, derr == nil, "dump %v: %v", spec, derr)
		out: Item
		testing.expectf(t, cbor.load(&m, enc, &out, spec, nil, {budget = {steps = 100}}, context.temp_allocator) == nil, "load %v failed", spec)
		testing.expect_value(t, out, orig)
	}

	// Non-preferred CBOR rejected by `.Preferred`.
	non_pref := []u8{0xA2, 0x61, 'a', 0x18, 0x01, 0x61, 'b', 0x62, 'o', 'k'}
	vp: Item
	testing.expect(t, cbor.load(&m, non_pref, &vp, .Preferred, nil, {}, context.temp_allocator) != nil)
	testing.expect_value(t, cbor.load(&m, non_pref, &vp, .Cbor, nil, {}, context.temp_allocator), nil)
	testing.expect_value(t, vp, Item{a = 1, b = "ok"})

	free_all(context.temp_allocator)
}

@(test)
cbor_dump_stack_spill_non_struct_roots_and_allocs :: proc(t: ^testing.T) {
	testkit.deadline(t)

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
		for n in ([]int{0, 16, 32, 33, 128, 3500, 3580, 3600, 4080, 4100, 4400}) {
			rec := Spill_Rec{
				pad     = pad_src[:n],
				tail    = "end-tail",
				escaped = "a\"b\ncé",
				num     = 12.5,
				nt      = {text = "123456789012345678901234567890"},
			}
			got, derr := cbor.dump(&ms, &rec, .Cbor, {}, {}, nil, out_alloc)
			testing.expectf(t, derr == nil, "spill n=%d err=%v", n, derr)
			if derr == nil {
				delete(got, out_alloc)
			}
		}
		testing.expect_value(t, temp_track.total_allocation_count, 0)
	}
	testing.expect_value(t, len(out_track.allocation_map), 0)

	for n in ([]int{3550, 3600, 4080, 4120}) {
		rec := Spill_Rec{
			pad     = pad_src[:n],
			tail    = "tail-value-1234567890",
			escaped = "quote:\" slash:\\ 日本語",
			num     = 42.5,
			nt      = {text = "9999999999999999999999"},
		}
		expect_dump_parity(t, &ms, &rec, .Cbor)
		expect_dump_parity(t, &ms, &rec, .Preferred)
	}

	// Non-struct roots: slices, maps, scalars, primitive list NaN pointer.
	m_i64_slice, e1 := model.compile(nil, []i64)
	defer model.destroy(&m_i64_slice)
	testing.expect_value(t, e1, nil)
	i64s := []i64{-1, 0, 42, max(i64)}
	expect_dump_parity(t, &m_i64_slice, &i64s, .Cbor)
	expect_dump_parity(t, &m_i64_slice, &i64s, .Preferred)

	m_f64_slice, e2 := model.compile(nil, []f64)
	defer model.destroy(&m_f64_slice)
	testing.expect_value(t, e2, nil)
	f64s := []f64{1.0, 2.5, -0.0}
	expect_dump_parity(t, &m_f64_slice, &f64s, .Cbor)
	expect_dump_parity(t, &m_f64_slice, &f64s, .Preferred)

	bad_f64s := []f64{1.0, 2.0, math.nan_f64(), 4.0}
	nan_sink: model.Sink
	defer model.destroy(&nan_sink)
	_, nan_err := cbor.dump(&m_f64_slice, &bad_f64s, .Cbor, {}, {}, &nan_sink)
	nan_me, is_nan_me := nan_err.(model.Model_Error)
	testing.expectf(t, is_nan_me && nan_me.kind == .Non_Finite, "prim list nan: %v", nan_err)
	testing.expect(t, len(nan_sink.entries) == 1 && nan_sink.entries[0].pointer == "/2")

	// Cyclic pointer stops cleanly at `tape.DEFAULT_DEPTH`.
	Cycle :: struct {
		next: ^Cycle `model:"optional"`,
	}
	mcyc, cycerr := model.compile(nil, Cycle)
	defer model.destroy(&mcyc)
	testing.expect_value(t, cycerr, nil)
	cyc: Cycle
	cyc.next = &cyc
	_, cderr := cbor.dump(&mcyc, &cyc)
	cte, is_cte := cderr.(tape.Error)
	cexc, is_cexc := cte.(tape.Exceeded)
	testing.expectf(t, is_cte && is_cexc && cexc.kind == .Depth, "cycle dump: %v", cderr)
}
