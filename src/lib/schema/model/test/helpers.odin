package model_test

import "base:runtime"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"

// Loads `text` of the mock format into `out` through the streaming walk, as a format's own `load` does.
stream_load :: proc(m: ^model.Model($T), text: string, out: ^T, sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator) -> model.Error {
	src := transmute([]u8)text
	walk_opts := tape.Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	if opts.dups == .Refuse || opts.dups == .Default {
		return model.load_stream_one(model.model_view(m), src, &mock.FMT, rawptr(out), sink, opts, walk_opts, allocator, model.Refusing_Loader, walk_refusing, build_fallback)
	}
	return model.load_stream_one(model.model_view(m), src, &mock.FMT, rawptr(out), sink, opts, walk_opts, allocator, model.Stream_Loader, walk_streaming, build_fallback)
}

@(private = "file")
walk_streaming :: proc "contextless" (src: []u8, opts: tape.Options, h: ^model.Stream_Loader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	on :: #force_inline proc "contextless" (h: ^model.Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		return model.stream_loader_hook(h, s, t, mock.number)
	}
	return mock.walk(src, opts, h, regs, on)
}

@(private = "file")
walk_refusing :: proc "contextless" (src: []u8, opts: tape.Options, h: ^model.Refusing_Loader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	on :: #force_inline proc "contextless" (h: ^model.Refusing_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		return model.refusing_loader_hook(h, s, t, mock.number)
	}
	return mock.walk(src, opts, h, regs, on)
}

@(private = "file")
build_fallback :: proc(src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return mock.build_text(string(src), nil, opts, a)
}

// Loads `text` of the mock format into `out` through a built document.
doc_load :: proc(m: ^model.Model($T), text: string, out: ^T, sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator) -> model.Error {
	if opts.dups == .All { return model.Model_Error{kind = .Bad_Option, want = {text = "dups"}} }
	policy := tape.Duplicates.Refuse if opts.dups == .Default else opts.dups
	walk_opts := tape.Options{dups = policy, budget = opts.budget, scratch = opts.scratch}
	doc, berr := build_fallback(transmute([]u8)text, walk_opts, context.allocator)
	if berr != nil {
		if f, is_f := berr.(tape.Fault); is_f && f.kind == .Duplicate_Key {
			if sink != nil { append(&sink.entries, model.Error_Entry{kind = .Duplicate_Key, at = f.at}) }
			return model.Model_Error{kind = .Duplicate_Key, at = f.at}
		}
		return berr
	}
	defer tape.destroy(&doc)
	return model.load_document(m, &doc, out, sink, opts, allocator)
}

// The two ways a text of the mock format loads: through the streaming walk and through a built document.
Load_Path :: enum {
	Stream,
	Document,
}

load_by :: proc(path: Load_Path, m: ^model.Model($T), text: string, out: ^T, sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator) -> model.Error {
	switch path {
	case .Stream:   return stream_load(m, text, out, sink, opts, allocator)
	case .Document: return doc_load(m, text, out, sink, opts, allocator)
	}
	return nil
}

// Expects `text` to load the same way through the streaming walk and through a built document, and returns the
// streamed error. `out` holds the streamed value.
both_load :: proc(t: ^testing.T, m: ^model.Model($T), text: string, out: ^T, opts := model.Load_Opts{}, allocator := context.allocator, loc := #caller_location) -> model.Error {
	built: T
	berr := doc_load(m, text, &built, nil, opts, allocator)
	defer model.free_value(&built, type_info_of(T), allocator)
	serr := stream_load(m, text, out, nil, opts, allocator)
	testing.expectf(t, (serr == nil) == (berr == nil), "stream and document loads disagree on %q: %v vs %v", text, serr, berr, loc = loc)
	model.error_destroy(berr, allocator)
	return serr
}

// The mock text of `v` dumped through `m`, in `context.temp_allocator`, "" when the dump fails. The dump's working
// memory comes from `allocator`.
dumped :: proc(m: ^model.Model($T), v: ^T, opts := model.Dump_Opts{}, sink: ^model.Sink = nil, allocator := context.allocator) -> (string, model.Error) {
	doc, err := model.dump_document(m, v, opts, sink, allocator)
	if err != nil { return "", err }
	defer tape.destroy(&doc)
	return mock.text_of(&doc, context.temp_allocator), nil
}

// The document of mock `text`, which the test destroys.
built :: proc(t: ^testing.T, text: string, format: ^tape.Format = nil, opts := tape.Options{}, loc := #caller_location) -> tape.Document {
	doc, err := mock.build_text(text, format, opts)
	testing.expectf(t, err == nil, "build failed on %q: %v", text, err, loc = loc)
	return doc
}

Celsius :: distinct f64

Room :: struct {
	name: string,
	temp: Celsius,
}

Account :: struct {
	id:     i64 `model:"read_only"`,
	name:   string `model:"len=1..=8,pattern=^[a-z]+$"`,
	age:    u8 `model:">=18,<130"`,
	score:  f64 `model:"0..<1,optional"`,
	step:   i32 `model:"multiple_of=5,optional"`,
	tags:   []string `model:"len<=2,optional"`,
	mail:   string `stury:"email" model:"format=email"`,
	secret: string `model:"write_only,optional"`,
	note:   string `stury:"-"`,
	rooms:  []Room `model:"optional"`,
	temps:  map[string]Celsius `model:"optional"`,
}

account_registry :: proc(t: ^testing.T, reg: ^model.Registry) {
	testing.expect_value(t, model.register(reg, model.Type_Rule{Celsius, ">=-273.15"}), nil)
	testing.expect_value(t, model.register(reg, model.Field_Rule_Of{Room, "name", "len>=2"}), nil)
}

// Mock `write.Write_Out` passed to `model.dump_out` and `model.dump_to_out`.
core_write_mock_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: write.Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	_ = spec
	_ = opts
	text := mock.text_of(doc, allocator)
	defer delete(text, allocator)
	if text == "" {
		return {}, tape.Bad_Option{"document"}
	}
	write.put(out, transmute([]u8)text)
	return {}, nil
}

// The document of mock `text` flagged as a tabular text: its scalar cells read as the numbers and booleans they spell.
tabular_doc :: proc(t: ^testing.T, text: string, loc := #caller_location) -> tape.Document {
	doc := built(t, text, loc = loc)
	ext, err := tape.ext_make(tape.Doc_Ext{format = tape.Tabular_Ext{}}, doc.allocator)
	testing.expect_value(t, err, nil, loc = loc)
	doc.ext = ext
	return doc
}

Token_Spec :: struct {
	kind:       write.Token_Kind,
	text:       string,
	attributes: [][2]string,
	tag_number: string,
}

@(private = "file")
push_attribute :: proc(tt: ^write.Token_Tape, name, value: string) -> write.Error {
	lo := u64(len(tt.texts))
	for part in ([4]string{name, `="`, value, `"`}) {
		append(&tt.texts, part) or_return
	}
	f, ok := tape.attribute_fact(tape.Node_Index(len(tt.nodes)), lo, u32(len(name)), u64(len(tt.texts)))
	if !ok {
		return tape.Bad_Option{"fact"}
	}
	append(&tt.facts, f) or_return
	tt.present += {.Attribute}
	return nil
}

// The document of `specs`, whose attributes and tag number go on the token they are listed with.
token_doc :: proc(t: ^testing.T, specs: []Token_Spec, loc := #caller_location) -> tape.Document {
	tt: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt, false, tape.DEFAULT_DEPTH, context.allocator), nil, loc = loc)
	for s in specs {
		for a in s.attributes {
			testing.expect_value(t, push_attribute(&tt, a[0], a[1]), nil, loc = loc)
		}
		if s.tag_number != "" {
			testing.expect_value(t, write.token_tape_fact(&tt, .Tag_Number, s.tag_number), nil, loc = loc)
		}
		testing.expect_value(t, write.token_tape_take(&tt, s.kind, s.text), nil, loc = loc)
	}
	testing.expect(t, write.token_tape_done(&tt), loc = loc)
	doc, err := write.token_tape_release(&tt)
	testing.expect_value(t, err, nil, loc = loc)
	return doc
}

// Marks string node `at` of `doc` as a date of `kind`, as a format that reads dates does.
mark_date :: proc(doc: ^tape.Document, at: tape.Node_Index, kind: tape.Date_Kind) {
	doc.flags += {.Dates}
	nodes := doc.nodes
	nodes[at].spelling |= tape.date_bits(kind)
}

// Expects `err` to be a model error of `kind`.
expect_kind :: proc(t: ^testing.T, err: model.Error, kind: model.Error_Kind, loc := #caller_location) {
	me, ok := err.(model.Model_Error)
	testing.expectf(t, ok && me.kind == kind, "want a model error of kind %v, got %v", kind, err, loc = loc)
}

// Expects `a` and `b` to be model errors of one kind, as the two ways to load one text give.
expect_same_kind :: proc(t: ^testing.T, a, b: model.Error, loc := #caller_location) {
	ma, oka := a.(model.Model_Error)
	mb, okb := b.(model.Model_Error)
	testing.expectf(t, oka && okb && ma.kind == mb.kind, "model errors of one kind expected, got %v and %v", a, b, loc = loc)
}

// Builds `m`'s description for `direction` and compiles it into a `check.Plan` (caller calls `check.plan_destroy`).
compile_schema_check :: proc(t: ^testing.T, m: ^model.Model($T), direction: model.Direction, loc := #caller_location) -> check.Plan {
	d, err := model.schema(m, direction)
	defer rules.description_destroy(&d)
	testing.expect_value(t, err, nil, loc = loc)
	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None, loc = loc)
	return plan
}

// Expects `text` to fail with `.Duplicate_Key` across both `Load_Path`s, optionally also verifying single-entry sink reporting.
expect_dup_refused :: proc(t: ^testing.T, m: ^model.Model($T), text: string, with_sink := true, loc := #caller_location) {
	for path in Load_Path {
		v: T
		err := load_by(path, m, text, &v)
		expect_kind(t, err, .Duplicate_Key, loc = loc)
		model.error_destroy(err)
		if with_sink {
			sink: model.Sink
			defer model.destroy(&sink)
			v2: T
			serr := load_by(path, m, text, &v2, &sink)
			expect_kind(t, serr, .Duplicate_Key, loc = loc)
			testing.expect_value(t, len(sink.entries), 1, loc = loc)
			model.error_destroy(serr)
		}
	}
}
