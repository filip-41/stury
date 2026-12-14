// Shared model test fixtures, structural document comparison, and format-agnostic dump/load law helpers.
package testkit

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
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"

// Format adapter for `model_expect_dump_parity`.
Model_Parity_Format :: struct {
	name:        string,
	ctx:         rawptr,
	write_doc:   proc(ctx: rawptr, doc: ^tape.Document, wopts: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error),
	validate:    proc(ctx: rawptr, src: []u8) -> tape.Error,
	build_doc:   proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error),
	exact_bytes: bool,
}

// Structural equality between two binary-format documents where `model.dump_document` strips `.0` on whole floats
// (encoding them as integers) while direct `dump` keeps `f64`/`f32` values as floats (matching `marshal`).
model_docs_agree :: proc(t: ^testing.T, x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, loc := #caller_location) {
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
		// Allow ref `.Int`/`.Uint` (from `dump_document` stripping `.0`, including `-0.0` -> `0`) to match direct `.Float`.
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
		model_docs_agree(t, x, va, y, vb, loc)
	}
}

// Verifies direct `dump` and `dump_to` agree with `model.dump_document` + format `write`, pass format validation
// (when supplied), and match either byte-for-byte (`exact_bytes`) or structurally via `model_docs_agree`.
model_expect_dump_parity :: proc(
	t: ^testing.T,
	fmt_ops: Model_Parity_Format,
	m: ^model.Model($T),
	v: ^T,
	dump_fn: proc(ctx: rawptr, m: ^model.Model(T), v: ^T, opts: model.Dump_Opts, wopts: write.Options, a: runtime.Allocator) -> ([]u8, model.Error),
	dump_to_fn: proc(ctx: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, opts: model.Dump_Opts, wopts: write.Options, a: runtime.Allocator) -> model.Error,
	opts := model.Dump_Opts{},
	wopts := write.Options{},
	loc := #caller_location,
) {
	ref_doc, rderr := model.dump_document(m, v, opts, nil, context.allocator)
	testing.expectf(t, rderr == nil, "%s ref dump_document failed: %v", fmt_ops.name, rderr, loc = loc)
	if rderr != nil {
		return
	}
	defer tape.destroy(&ref_doc)

	ref_bytes, _, rwerr := fmt_ops.write_doc(fmt_ops.ctx, &ref_doc, wopts, context.allocator)
	testing.expectf(t, rwerr == nil, "%s ref write failed: %v", fmt_ops.name, rwerr, loc = loc)
	if rwerr != nil {
		return
	}
	defer delete(ref_bytes)

	got, derr := dump_fn(fmt_ops.ctx, m, v, opts, wopts, context.allocator)
	testing.expectf(t, derr == nil, "%s dump failed (wopts=%v): %v", fmt_ops.name, wopts, derr, loc = loc)
	if derr != nil {
		return
	}
	defer delete(got)

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 0, context.allocator)
	defer bytes.buffer_destroy(&buf)
	serr := dump_to_fn(fmt_ops.ctx, bytes.buffer_to_stream(&buf), m, v, opts, wopts, context.allocator)
	testing.expectf(t, serr == nil, "%s dump_to failed (wopts=%v): %v", fmt_ops.name, wopts, serr, loc = loc)
	stream_bytes := bytes.buffer_to_bytes(&buf)

	testing.expectf(t, bytes.equal(got, stream_bytes), "%s dump vs dump_to mismatch (wopts=%v)", fmt_ops.name, wopts, loc = loc)
	if fmt_ops.validate != nil {
		verr := fmt_ops.validate(fmt_ops.ctx, got)
		testing.expectf(t, verr == nil, "%s dump invalid: %v", fmt_ops.name, verr, loc = loc)
	}

	if fmt_ops.exact_bytes || fmt_ops.build_doc == nil {
		testing.expectf(t, bytes.equal(got, ref_bytes), "%s dump byte mismatch (wopts=%v): got %d B, want %d B", fmt_ops.name, wopts, len(got), len(ref_bytes), loc = loc)
		return
	}

	got_doc, gerr := fmt_ops.build_doc(fmt_ops.ctx, got, context.allocator)
	testing.expectf(t, gerr == nil, "%s build(got) failed: %v", fmt_ops.name, gerr, loc = loc)
	if gerr != nil {
		return
	}
	defer tape.destroy(&got_doc)

	ref_fmt_doc, rberr := fmt_ops.build_doc(fmt_ops.ctx, ref_bytes, context.allocator)
	testing.expectf(t, rberr == nil, "%s build(ref) failed: %v", fmt_ops.name, rberr, loc = loc)
	if rberr != nil {
		return
	}
	defer tape.destroy(&ref_fmt_doc)

	model_docs_agree(t, &ref_fmt_doc, tape.ROOT, &got_doc, tape.ROOT, loc)
}

// ---------------------------------------------------------------------------
// Shared model test fixtures
// ---------------------------------------------------------------------------

Model_Role :: enum u8 {
	User,
	Admin = 5,
	Bot,
}

Model_Perm :: enum u8 {
	Read,
	Write,
	Exec,
}

Model_Perms :: bit_set[Model_Perm]

Model_Cat :: struct {
	meows: i32,
}

Model_Dog :: struct {
	barks: string,
}

Model_Pet :: union {
	Model_Cat,
	Model_Dog,
}

Model_Scalar_U :: union {
	i64,
	string,
}

Model_Leaf :: struct {
	label:  string `model:"len>=1"`,
	weight: f64,
}

Model_Record :: struct {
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
	role:       Model_Role,
	perms:      Model_Perms,
	nick:       Maybe(string)       `model:"optional"`,
	opt_count:  int                 `model:"optional"`,
	omit_empty: string              `stury:",omitempty"`,
	omit_unset: Maybe(i64)          `stury:",omitunset"`,
	leaf_ptr:   ^Model_Leaf,
	nil_ptr:    ^Model_Leaf,
	pet:        Model_Pet,
	nil_pet:    Model_Pet,
	scalar_u:   Model_Scalar_U,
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

Model_Complex_Fixture :: struct {
	reg:       model.Registry,
	m:         model.Model(Model_Record),
	leaf:      Model_Leaf,
	scores:    map[string]i64,
	by_int:    map[int]string,
	rep_ab:    string,
	long_utf8: string,
	tags:      [3]string,
	raw_bytes: [4]u8,
	hex_raw:   [2]u8,
	rec:       Model_Record,
}

// Initializes `f` in place so internal pointers (`&f.leaf`, slices) remain valid until `model_complex_fixture_destroy`.
model_complex_fixture_init :: proc(
	t: ^testing.T,
	f: ^Model_Complex_Fixture,
	dyn_val: rules.Value,
	num_text := "999999999999999999999999999",
	loc := #caller_location,
) {
	testing.expect_value(t, model.register(&f.reg, Model_Record, "opt_count", 7), nil, loc = loc)
	testing.expect_value(t, model.register_union(&f.reg, model.Union_Rule{type = Model_Pet, mode = .Tag, tag = "kind"}), runtime.Allocator_Error.None, loc = loc)

	cerr: model.Error
	f.m, cerr = model.compile(&f.reg, Model_Record)
	testing.expect_value(t, cerr, nil, loc = loc)

	f.leaf = {label = "oak", weight = 12.5}
	f.scores = make(map[string]i64)
	f.scores["zeta"] = 1
	f.scores["alpha"] = 2
	f.scores["mu"] = 3

	f.by_int = make(map[int]string)
	f.by_int[10] = "ten"
	f.by_int[2] = "two"

	f.rep_ab = strings.repeat("abcdef", 10)
	f.long_utf8 = strings.concatenate({"Théâtre café — 日本語 🚀 ", f.rep_ab})
	f.tags = {"a", "b\nc", "é"}
	f.raw_bytes = {0xDE, 0xAD, 0xBE, 0xEF}
	f.hex_raw = {0x0A, 0xFF}

	f.rec = Model_Record{
		id         = 42,
		title      = "hello",
		long_utf8  = f.long_utf8,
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
		leaf_ptr   = &f.leaf,
		nil_ptr    = nil,
		pet        = Model_Dog{barks = "woof!"},
		nil_pet    = nil,
		scalar_u   = i64(-99),
		tags       = f.tags[:],
		nums       = {1, 0, -2},
		scores     = f.scores,
		by_int     = f.by_int,
		created_at = time.unix(1_700_000_000, 123_000_000),
		uid        = {0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10},
		raw_bytes  = f.raw_bytes[:],
		hex_data   = model.Hex(f.hex_raw[:]),
		dec        = {text = "12345.67890"},
		num_text   = {text = num_text},
		dyn_val    = dyn_val,
	}
	append(&f.rec.fixed_list, "one", "two")
}

model_complex_fixture_destroy :: proc(f: ^Model_Complex_Fixture) {
	delete(f.long_utf8)
	delete(f.rep_ab)
	delete(f.by_int)
	delete(f.scores)
	model.destroy(&f.m)
	model.destroy(&f.reg)
}

@(private = "file", rodata)
MODEL_REDACT_PATHS := [2]string{"/leaf_ptr/label", "/tags/1"}

// The standard 8 `model.Dump_Opts` combinations exercised by every format's parity test.
model_dump_opts_cases :: proc() -> [8]model.Dump_Opts {
	return {
		{},
		{exclude_none = true},
		{exclude_defaults = true},
		{exclude_unset = true},
		{redact = true},
		{redact = true, redact_mask = "<MASK>"},
		{redact_paths = MODEL_REDACT_PATHS[:], redact_mask = "X"},
		{check = true},
	}
}

Model_Chain_Node :: struct {
	name: string,
	next: ^Model_Chain_Node `stury:",omitunset"`,
}

model_chain_make :: proc(n: int, allocator := context.allocator) -> []Model_Chain_Node {
	nodes := make([]Model_Chain_Node, n, allocator)
	for i in 0 ..< n {
		nodes[i].name = "n"
		if i + 1 < n {
			nodes[i].next = &nodes[i + 1]
		}
	}
	return nodes
}

Model_Checked :: struct {
	name: string `model:"len>=3"`,
	num:  f64,
	nt:   model.Number_Text,
}

Model_Big :: struct {
	items: []string,
}

Model_Big_Fixture :: struct {
	m:     model.Model(Model_Big),
	big:   Model_Big,
	chunk: string,
}

model_big_fixture_init :: proc(t: ^testing.T, f: ^Model_Big_Fixture, count := 300, loc := #caller_location) {
	cerr: model.Error
	f.m, cerr = model.compile(&model.Registry{}, Model_Big)
	testing.expect_value(t, cerr, nil, loc = loc)

	f.big.items = make([]string, count)
	f.chunk = strings.repeat("hello-world-0123456789-", 20)
	for i in 0 ..< count {
		f.big.items[i] = f.chunk
	}
}

model_big_fixture_destroy :: proc(f: ^Model_Big_Fixture) {
	delete(f.chunk)
	delete(f.big.items)
	model.destroy(&f.m)
}

Model_Spill_Rec :: struct {
	pad:     string,
	tail:    string,
	escaped: string,
	num:     f64,
	nt:      model.Number_Text,
}

Model_Cycle :: struct {
	next: ^Model_Cycle `model:"optional"`,
}

Model_Load_Item :: struct {
	a: i64,
	b: string,
}

// ---------------------------------------------------------------------------
// Shared model law assertions
// ---------------------------------------------------------------------------

// Verifies `write_only` never appears in plain output and `secret` is present unredacted, absent when `redact = true`.
model_expect_redaction :: proc(
	t: ^testing.T,
	f: ^Model_Complex_Fixture,
	dump_fn: proc(m: ^model.Model(Model_Record), v: ^Model_Record, opts: model.Dump_Opts) -> ([]u8, model.Error),
	loc := #caller_location,
) {
	plain, perr := dump_fn(&f.m, &f.rec, {})
	defer delete(plain)
	testing.expect_value(t, perr, nil, loc = loc)
	testing.expect(t, !bytes.contains(plain, transmute([]u8)string("must-not-dump")), loc = loc)
	testing.expect(t, bytes.contains(plain, transmute([]u8)string("s3cr3t-token")), loc = loc)

	redacted, rerr := dump_fn(&f.m, &f.rec, {redact = true})
	defer delete(redacted)
	testing.expect_value(t, rerr, nil, loc = loc)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("s3cr3t-token")), loc = loc)
}

// Exercises standard `Model_Checked` refusal paths: `check = true` (.Check_Failed + sink), non-finite float
// (.Non_Finite), invalid UTF-8 (`write.Refused{.No_Spelling}`), invalid `Number_Text` (`write.Refused{.No_Spelling}`),
// nil model (.Bad_Option), nil sink (`tape.Bad_Option{"sink"}`), foreign format (`tape.Bad_Option{"format"}`),
// and optionally `indent = 2` (`tape.Bad_Option{"indent"}`) for binary formats.
model_expect_checked_refusals :: proc(
	t: ^testing.T,
	dump_fn: proc(m: ^model.Model(Model_Checked), v: ^Model_Checked, opts: model.Dump_Opts, wopts: write.Options, sink: ^model.Sink) -> ([]u8, model.Error),
	dump_to_fn: proc(w: io.Writer, m: ^model.Model(Model_Checked), v: ^Model_Checked) -> model.Error,
	refuses_indent := false,
	loc := #caller_location,
) {
	mc, ccerr := model.compile(&model.Registry{}, Model_Checked)
	defer model.destroy(&mc)
	testing.expect_value(t, ccerr, nil, loc = loc)

	bad_chk := Model_Checked{name = "x"}
	chk_sink: model.Sink
	model.sink_init(&chk_sink)
	defer model.destroy(&chk_sink)
	_, chk_err := dump_fn(&mc, &bad_chk, {check = true}, {}, &chk_sink)
	me, is_me := chk_err.(model.Model_Error)
	testing.expectf(t, is_me && me.kind == .Check_Failed, "got %v, want Check_Failed", chk_err, loc = loc)
	testing.expect(t, len(chk_sink.entries) > 0, loc = loc)

	bad_flt := Model_Checked{name = "abc", num = math.nan_f64()}
	_, ferr := dump_fn(&mc, &bad_flt, {}, {}, nil)
	fme, is_fme := ferr.(model.Model_Error)
	testing.expectf(t, is_fme && fme.kind == .Non_Finite, "got %v, want Non_Finite", ferr, loc = loc)

	bad_utf8_bytes := [3]u8{0xFF, 0xFE, 0xFD}
	bad_utf8 := Model_Checked{name = string(bad_utf8_bytes[:])}
	_, uerr := dump_fn(&mc, &bad_utf8, {}, {}, nil)
	uw, is_uw := uerr.(write.Error)
	ur, is_ur := uw.(write.Refused)
	testing.expectf(t, is_uw && is_ur && ur.why == .No_Spelling, "got %v, want Refused(.No_Spelling)", uerr, loc = loc)

	bad_nt := Model_Checked{name = "abc", nt = {text = "not_a_number"}}
	_, nterr := dump_fn(&mc, &bad_nt, {}, {}, nil)
	ntw, is_ntw := nterr.(write.Error)
	ntr, is_ntr := ntw.(write.Refused)
	testing.expectf(t, is_ntw && is_ntr && ntr.why == .No_Spelling, "got %v, want Refused(.No_Spelling)", nterr, loc = loc)

	_, nil_err := dump_fn((^model.Model(Model_Checked))(nil), &bad_chk, {}, {}, nil)
	nil_me, is_nil_me := nil_err.(model.Model_Error)
	testing.expectf(t, is_nil_me && nil_me.kind == .Bad_Option, "nil model: %v", nil_err, loc = loc)

	sink_err := dump_to_fn(io.Writer{}, &mc, &bad_chk)
	sw, is_sw := sink_err.(write.Error)
	sbo, is_sbo := sw.(tape.Bad_Option)
	testing.expectf(t, is_sw && is_sbo && sbo.option == "sink", "nil sink: %v", sink_err, loc = loc)

	_, fmt_err := dump_fn(&mc, &bad_chk, {}, {format = tape.Dsv_Options{}}, nil)
	fw, is_fw := fmt_err.(write.Error)
	fbo, is_fbo := fw.(tape.Bad_Option)
	testing.expectf(t, is_fw && is_fbo && fbo.option == "format", "foreign format: %v", fmt_err, loc = loc)

	if refuses_indent {
		_, ind_err := dump_fn(&mc, &bad_chk, {}, {indent = 2}, nil)
		iw, is_iw := ind_err.(write.Error)
		ibo, is_ibo := iw.(tape.Bad_Option)
		testing.expectf(t, is_iw && is_ibo && ibo.option == "indent", "indent: %v", ind_err, loc = loc)
	}
}

// Verifies failing `eof_sink` returns `io.Error.EOF` and nil/zero allocators return `runtime.Allocator_Error`.
model_expect_big_io_and_oom :: proc(
	t: ^testing.T,
	f: ^Model_Big_Fixture,
	dump_fn: proc(m: ^model.Model(Model_Big), v: ^Model_Big, a: runtime.Allocator) -> ([]u8, model.Error),
	dump_to_fn: proc(w: io.Writer, m: ^model.Model(Model_Big), v: ^Model_Big) -> model.Error,
	loc := #caller_location,
) {
	io_res := dump_to_fn(eof_sink(), &f.m, &f.big)
	iow, is_iow := io_res.(write.Error)
	ioe, is_ioe := iow.(io.Error)
	testing.expectf(t, is_iow && is_ioe && ioe == .EOF, "failing sink: %v", io_res, loc = loc)

	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := dump_fn(&f.m, &f.big, bad_alloc)
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "nil/zero alloc: %v", aerr, loc = loc)
	}
}

// Verifies cyclic pointer graph terminates cleanly with `tape.Exceeded{.Depth}`.
model_expect_cycle_depth :: proc(
	t: ^testing.T,
	dump_fn: proc(m: ^model.Model(Model_Cycle), v: ^Model_Cycle) -> ([]u8, model.Error),
	loc := #caller_location,
) {
	mcyc, cycerr := model.compile(nil, Model_Cycle)
	defer model.destroy(&mcyc)
	testing.expect_value(t, cycerr, nil, loc = loc)
	cyc: Model_Cycle
	cyc.next = &cyc
	_, cderr := dump_fn(&mcyc, &cyc)
	cte, is_cte := cderr.(tape.Error)
	cexc, is_cexc := cte.(tape.Exceeded)
	testing.expectf(t, is_cte && is_cexc && cexc.kind == .Depth, "cycle dump: %v", cderr, loc = loc)
}

// Verifies primitive `[]f64` NaN reports `.Non_Finite` with exact pointer `"/2"` in sink.
model_expect_f64_nan_pointer :: proc(
	t: ^testing.T,
	m_f64: ^model.Model([]f64),
	dump_fn: proc(m: ^model.Model([]f64), v: ^[]f64, sink: ^model.Sink) -> ([]u8, model.Error),
	loc := #caller_location,
) {
	bad_f64s := []f64{1.0, 2.0, math.nan_f64(), 4.0}
	nan_sink: model.Sink
	defer model.destroy(&nan_sink)
	_, nan_err := dump_fn(m_f64, &bad_f64s, &nan_sink)
	nan_me, is_nan_me := nan_err.(model.Model_Error)
	testing.expectf(t, is_nan_me && nan_me.kind == .Non_Finite, "prim list nan: %v", nan_err, loc = loc)
	testing.expect(t, len(nan_sink.entries) == 1 && nan_sink.entries[0].pointer == "/2", loc = loc)
}

// Verifies streaming load duplicate policies (`.Refuse` default, `.Last`, `.First`) on `Model_Load_Item`.
model_expect_load_dups :: proc(
	t: ^testing.T,
	m: ^model.Model(Model_Load_Item),
	dup_src: []u8,
	load_fn: proc(m: ^model.Model(Model_Load_Item), src: []u8, out: ^Model_Load_Item, opts: model.Load_Opts, a: runtime.Allocator) -> model.Error,
	loc := #caller_location,
) {
	v: Model_Load_Item
	err := load_fn(m, dup_src, &v, {}, context.temp_allocator)
	me, is_me := err.(model.Model_Error)
	testing.expectf(t, is_me && me.kind == .Duplicate_Key, "default dups: %v", err, loc = loc)

	v_last: Model_Load_Item
	testing.expect_value(t, load_fn(m, dup_src, &v_last, {dups = .Last}, context.temp_allocator), nil, loc = loc)
	testing.expect_value(t, v_last, Model_Load_Item{a = 2, b = "ok"}, loc = loc)

	v_first: Model_Load_Item
	testing.expect_value(t, load_fn(m, dup_src, &v_first, {dups = .First}, context.temp_allocator), nil, loc = loc)
	testing.expect_value(t, v_first, Model_Load_Item{a = 1, b = "ok"}, loc = loc)
}

// Sweeps `Model_Spill_Rec` across `lengths` x `wopts_list` asserting zero `temp_allocator` allocations and zero output leaks.
model_expect_spill_zero_temp :: proc(
	t: ^testing.T,
	ms: ^model.Model(Model_Spill_Rec),
	pad_src: string,
	lengths: []int,
	wopts_list: []write.Options,
	num: f64,
	nt_text: string,
	dump_fn: proc(m: ^model.Model(Model_Spill_Rec), v: ^Model_Spill_Rec, wopts: write.Options, a: runtime.Allocator) -> ([]u8, model.Error),
	loc := #caller_location,
) {
	temp_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temp_track, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&temp_track)

	out_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&out_track, context.allocator)
	defer mem.tracking_allocator_destroy(&out_track)
	out_alloc := mem.tracking_allocator(&out_track)

	{
		context.temp_allocator = mem.tracking_allocator(&temp_track)
		for n in lengths {
			rec := Model_Spill_Rec{
				pad     = pad_src[:n],
				tail    = "end-tail",
				escaped = "a\"b\ncé",
				num     = num,
				nt      = {text = nt_text},
			}
			for wopts in wopts_list {
				got, derr := dump_fn(ms, &rec, wopts, out_alloc)
				testing.expectf(t, derr == nil, "spill n=%d wopts=%v err=%v", n, wopts, derr, loc = loc)
				if derr == nil {
					delete(got, out_alloc)
				}
			}
		}
		testing.expect_value(t, temp_track.total_allocation_count, 0, loc = loc)
	}
	testing.expect_value(t, len(out_track.allocation_map), 0, loc = loc)
}

// Verifies `.Refuse` rejects `dup_src`, while `.Last` (and optionally `.First`) succeed and match caller checks.
model_expect_dup_policies :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	dup_src: []u8,
	load_fn: proc(m: ^model.Model(T), src: []u8, out: ^T, opts: model.Load_Opts, a: runtime.Allocator) -> model.Error,
	check_last: proc(t: ^testing.T, v: ^T, loc: runtime.Source_Code_Location),
	check_first: proc(t: ^testing.T, v: ^T, loc: runtime.Source_Code_Location) = nil,
	loc := #caller_location,
) {
	out_ref: T
	defer model.free_value(&out_ref, type_info_of(T), context.allocator)
	rerr := load_fn(m, dup_src, &out_ref, {dups = .Refuse}, context.allocator)
	testing.expectf(t, rerr != nil, "dup .Refuse should fail", loc = loc)
	model.error_destroy(rerr)

	out_last: T
	defer model.free_value(&out_last, type_info_of(T), context.allocator)
	lerr := load_fn(m, dup_src, &out_last, {dups = .Last}, context.allocator)
	testing.expect_value(t, lerr, nil, loc = loc)
	model.error_destroy(lerr)
	if check_last != nil && lerr == nil {
		check_last(t, &out_last, loc)
	}

	if check_first != nil {
		out_first: T
		defer model.free_value(&out_first, type_info_of(T), context.allocator)
		ferr := load_fn(m, dup_src, &out_first, {dups = .First}, context.allocator)
		testing.expect_value(t, ferr, nil, loc = loc)
		model.error_destroy(ferr)
		if ferr == nil {
			check_first(t, &out_first, loc)
		}
	}
}

// Exercises `Short_Resize_Alloc` OOM bailout on a format dump/marshal callback.
model_expect_short_resize_oom :: proc(
	t: ^testing.T,
	label: string,
	ctx: rawptr,
	run: proc(ctx: rawptr, a: runtime.Allocator) -> ([]u8, model.Error),
	loc := #caller_location,
) {
	sra := Short_Resize_Alloc{backing = context.allocator, fail_after = 0}
	sa := short_resize_allocator(&sra)
	out, aerr := run(ctx, sa)
	if aerr == nil {
		delete(out, sa)
	} else {
		model.error_destroy(aerr, sa)
	}
	_, is_oom := aerr.(runtime.Allocator_Error)
	if !is_oom {
		if we, is_we := aerr.(write.Error); is_we {
			_, is_oom = we.(runtime.Allocator_Error)
		}
	}
	testing.expectf(t, is_oom && sra.resizes > 0, "short-resize %s: %v (resizes=%d)", label, aerr, sra.resizes, loc = loc)
}

// Fixtures and callbacks for `model_expect_load_dump_errors_and_oom`.
Model_Error_Suite :: struct($T: typeid) {
	name:           string,
	m:              ^model.Model(T),
	ok_val:         ^T,
	bad_check_val:  ^T, // optional: checked dump (`{check = true}`) -> `.Check_Failed` + non-empty sink
	nan_val:        ^T, // optional: NaN dump -> `.Non_Finite`
	sample_src:     []u8,
	bad_wopts:      []write.Options,
	load_fn:        proc(m: ^model.Model(T), src: []u8, dst: ^T, a: runtime.Allocator) -> model.Error,
	dump_fn:        proc(m: ^model.Model(T), v: ^T, opts: model.Dump_Opts, wopts: write.Options, sink: ^model.Sink, a: runtime.Allocator) -> ([]u8, model.Error),
	dump_to_fn:     proc(w: io.Writer, m: ^model.Model(T), v: ^T, wopts: write.Options) -> model.Error,
	bad_spec_check: proc(t: ^testing.T, m: ^model.Model(T), src: []u8, ok_val: ^T, loc: runtime.Source_Code_Location),
	sweep_load:     bool,
	sweep_dump:     bool,
}

// Verifies standard model load/dump refusal paths and allocation-failure sweeps:
// checked dump refusal + sink, NaN `.Non_Finite`, nil model/dst/val, bad specs/wopts,
// empty & `eof_sink` writers, nil/zero allocators, and `sweep_failures` on `load` and `dump`.
model_expect_load_dump_errors_and_oom :: proc(
	t: ^testing.T,
	s: Model_Error_Suite($T),
	loc := #caller_location,
) {
	// 1. Checked dump refusal + sink diagnostics.
	if s.bad_check_val != nil {
		chk_sink: model.Sink
		defer model.destroy(&chk_sink)
		out_chk, cerr_chk := s.dump_fn(s.m, s.bad_check_val, {check = true}, {}, &chk_sink, context.allocator)
		delete(out_chk)
		me_chk, is_me_chk := cerr_chk.(model.Model_Error)
		testing.expectf(t, is_me_chk && me_chk.kind == .Check_Failed && len(chk_sink.entries) > 0, "%s check dump: %v", s.name, cerr_chk, loc = loc)
		model.error_destroy(cerr_chk)
	}

	// 2. Non-finite float refusal.
	if s.nan_val != nil {
		out_nan, nerr := s.dump_fn(s.m, s.nan_val, {}, {}, nil, context.allocator)
		delete(out_nan)
		me_nan, is_me_nan := nerr.(model.Model_Error)
		testing.expectf(t, is_me_nan && me_nan.kind == .Non_Finite, "%s nan dump: %v", s.name, nerr, loc = loc)
		model.error_destroy(nerr)
	}

	// Dump `ok_val` once for valid bytes used in nil-arg checks and load OOM sweep.
	dumped_ok, dok_err := s.dump_fn(s.m, s.ok_val, {}, {}, nil, context.allocator)
	testing.expectf(t, dok_err == nil, "%s dump ok_val: %v", s.name, dok_err, loc = loc)
	defer delete(dumped_ok)
	src := s.sample_src if len(s.sample_src) > 0 else dumped_ok

	// 3. Invalid arguments to `load`, `dump`, and `dump_to`.
	if s.load_fn != nil {
		out: T
		defer model.free_value(&out, type_info_of(T), context.allocator)
		e1 := s.load_fn((^model.Model(T))(nil), src, &out, context.allocator)
		testing.expectf(t, e1 != nil, "%s load nil model", s.name, loc = loc)
		model.error_destroy(e1)
		e2 := s.load_fn(s.m, src, (^T)(nil), context.allocator)
		testing.expectf(t, e2 != nil, "%s load nil dst", s.name, loc = loc)
		model.error_destroy(e2)
	}

	out_d1, d1 := s.dump_fn((^model.Model(T))(nil), s.ok_val, {}, {}, nil, context.allocator)
	delete(out_d1)
	testing.expectf(t, d1 != nil, "%s dump nil model", s.name, loc = loc)
	model.error_destroy(d1)

	out_d2, d2 := s.dump_fn(s.m, (^T)(nil), {}, {}, nil, context.allocator)
	delete(out_d2)
	testing.expectf(t, d2 != nil, "%s dump nil val", s.name, loc = loc)
	model.error_destroy(d2)

	for bw in s.bad_wopts {
		out_bw, berr := s.dump_fn(s.m, s.ok_val, {}, bw, nil, context.allocator)
		delete(out_bw)
		testing.expectf(t, berr != nil, "%s dump bad wopts %v", s.name, bw, loc = loc)
		model.error_destroy(berr)
	}

	if s.dump_to_fn != nil {
		fail_sink := eof_sink()
		e_empty := s.dump_to_fn({}, s.m, s.ok_val, {})
		testing.expectf(t, e_empty != nil, "%s dump_to empty writer", s.name, loc = loc)
		model.error_destroy(e_empty)

		e_eof := s.dump_to_fn(fail_sink, s.m, s.ok_val, {})
		testing.expectf(t, e_eof != nil, "%s dump_to eof_sink", s.name, loc = loc)
		model.error_destroy(e_eof)

		e_nm := s.dump_to_fn(fail_sink, (^model.Model(T))(nil), s.ok_val, {})
		testing.expectf(t, e_nm != nil, "%s dump_to nil model", s.name, loc = loc)
		model.error_destroy(e_nm)

		e_nv := s.dump_to_fn(fail_sink, s.m, (^T)(nil), {})
		testing.expectf(t, e_nv != nil, "%s dump_to nil val", s.name, loc = loc)
		model.error_destroy(e_nv)

		for bw in s.bad_wopts {
			e_bw := s.dump_to_fn(fail_sink, s.m, s.ok_val, bw)
			testing.expectf(t, e_bw != nil, "%s dump_to bad wopts %v", s.name, bw, loc = loc)
			model.error_destroy(e_bw)
		}
	}

	if s.bad_spec_check != nil {
		s.bad_spec_check(t, s.m, src, s.ok_val, loc)
	}

	// 4. Nil and zero allocators return `runtime.Allocator_Error`.
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := s.dump_fn(s.m, s.ok_val, {}, {}, nil, bad_alloc)
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "%s nil/zero alloc: %v", s.name, aerr, loc = loc)
	}

	// 5. Allocation-failure sweeps on `load` and `dump`.
	if s.sweep_load && s.load_fn != nil && dok_err == nil {
		Sweep_Load :: struct {
			m:       ^model.Model(T),
			src:     []u8,
			load_fn: proc(m: ^model.Model(T), src: []u8, dst: ^T, a: runtime.Allocator) -> model.Error,
		}
		ctx := Sweep_Load{s.m, dumped_ok, s.load_fn}
		swl := sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
			c := (^Sweep_Load)(data)
			dst: T
			if err := c.load_fn(c.m, c.src, &dst, a); err == nil {
				model.free_value(&dst, type_info_of(T), a)
			} else {
				model.error_destroy(err, a)
			}
		}, &ctx)
		testing.expectf(t, swl.bad == 0 && swl.refused >= 1, "%s load OOM sweep: %v", s.name, swl, loc = loc)
	}

	if s.sweep_dump {
		Sweep_Dump :: struct {
			m:       ^model.Model(T),
			v:       ^T,
			dump_fn: proc(m: ^model.Model(T), v: ^T, opts: model.Dump_Opts, wopts: write.Options, sink: ^model.Sink, a: runtime.Allocator) -> ([]u8, model.Error),
		}
		ctx := Sweep_Dump{s.m, s.ok_val, s.dump_fn}
		swd := sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
			c := (^Sweep_Dump)(data)
			out_b, err := c.dump_fn(c.m, c.v, {}, {}, nil, a)
			if err == nil {
				delete(out_b, a)
			} else {
				model.error_destroy(err, a)
			}
		}, &ctx)
		testing.expectf(t, swd.bad == 0 && swd.refused >= 1, "%s dump OOM sweep: %v", s.name, swd, loc = loc)
	}
}
