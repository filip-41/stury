package xml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed XML marshaling (`marshal`, `marshal_to`, `plan_make`) and unmarshaling (`unmarshal`).
// Struct fields honor `xml:"..."` tags first, then `stury:"..."` (or a prebuilt `Plan` when provided).

Plan :: typed.Plan
plan_destroy :: typed.plan_destroy
Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
Typed_Refusal :: typed.Typed_Refusal

@(private)
TAG :: "xml"

// Maximum tag name length pre-encoded as `<name>` in `Plan.strings` (`2 + 240 = 242 <= max(u8)`).
@(private)
XML_FAST_KEY_MAX :: 240
#assert(2 + XML_FAST_KEY_MAX <= int(max(u8)))

// Pre-encodes a valid XML element name (`<= XML_FAST_KEY_MAX` B, not `#text`) as `<name>` into `Plan.strings`.
@(private)
xml_key :: proc "contextless" (name: string, dst: []u8) -> int #no_bounds_check {
	n := len(name)
	if n == 0 || n > XML_FAST_KEY_MAX || name == tape.TEXT_KEY || !is_name(name) {
		return 0
	}
	total := n + 2
	if dst == nil {
		return total
	}
	p := raw_data(dst)
	p[0] = '<'
	intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), n)
	p[1 + n] = '>'
	return total
}

// The plan of `T` for XML reads and writes, as `typed.plan_make` makes it, which `marshal`, `marshal_to`, and
// `unmarshal` take.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	o := opts
	if o.keys == nil {
		o.keys = xml_key
	}
	return typed.plan_make(T, TAG, o, allocator)
}

// Reads `src`, an XML text of `spec`, into `target`. Absent fields keep destination defaults.
@(require_results)
unmarshal :: proc(src: []u8, target: ^$T, spec := Spec.Xml, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_into(src, target, T, spec, read, opts, allocator)
}

@(private = "file")
unmarshal_into :: proc(src: []u8, target: rawptr, T: typeid, spec: Spec, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> tape.Error {
	if spec > max(Spec) { return tape.Bad_Option{"spec"} }
	s := spec
	cfg := markup.Unmarshal_Config{tag = TAG, rules = &RULES, ignore_attr_marks = ATTR_MARK_NS}
	return markup.unmarshal_doc(src, target, T, &FORMATS[spec], read, opts, cfg, xml_build_doc, &s, caller)
}

@(private = "file")
xml_build_doc :: proc(src: []u8, opts: tape.Options, scratch: runtime.Allocator, ctx: rawptr) -> (tape.Document, tape.Error) {
	return build(src, (^Spec)(ctx)^, opts, scratch)
}

// Writes `value`, of a type the plan takes, as an XML text of `spec` under `opts` in a buffer from `allocator` that
// the caller owns. `plan` is the plan of `T` that `plan_make` made, which a call that writes many values of one type
// makes once, else nil. A `Raw` member or a `time.Time` outside years 0 to 9999 is `Bad_Option` naming it, and a value
// with no XML spelling, a non-finite float or an invalid element name, is `Refused`.
marshal :: proc(value: ^$T, spec := Spec.Xml, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the text.
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Xml, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = write.check_options(u8(spec), u8(max(Spec)), opts, {.Indent, .Ascii}); err != nil {
		return nil, err
	}
	if xml_can_direct(T, opts, plan) {
		fx: Fast_Xml
		oom_buf: [XML_SLOP]u8 = ---
		scratch := write.fast_start(&fx.fast, &oom_buf[0], allocator, sink) or_return
		return write.fast_finish(&fx.fast, marshal_direct_out(&fx, value, T, plan, scratch))
	}
	w: write.Tape_Writer
	write.tape_writer_start(&w, u8(spec), opts, sink, allocator, write_out) or_return
	take :: proc(tw: ^write.Tape_Writer, kind: write.Token_Kind, text := "") -> Write_Error {
		return write.token_tape_take(&tw.tokens, kind, text)
	}
	werr, terr := typed.marshal(value, T, TAG, plan, &w, take, allocator)
	if werr != nil || terr != nil {
		write.tape_writer_drop(&w)
		return nil, werr if werr != nil else write.typed_error(terr)
	}
	return write.tape_writer_end(&w)
}
