package typed

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Helpers for formats whose `unmarshal` materializes a `tape.Document` and replays it
// into `Text_Reader` via `emit_doc_subtree` (Arrow, Parquet, and spreadsheets).

// Replays a materialized `tape.Document` into a `Text_Reader` hook, returning the walk tuple
// expected by `read`.
@(private, require_results)
unmarshal_doc_walk :: proc(
	doc: ^tape.Document,
	h: ^Text_Reader,
	regs: ^hook.Regs,
	a: runtime.Allocator,
	$num_fn: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number,
) -> (u64, tape.Error, bool) {
	h.base = raw_data(doc.src)
	h.len = u64(len(doc.src))
	act: hook.Action
	emit_err: tape.Error
	emit_doc_subtree(doc, tape.ROOT, h, regs, &act, num_fn, a, &emit_err)
	if emit_err != nil {
		return 0, emit_err, false
	}
	return u64(len(doc.src)), nil, .Tolerated in doc.flags
}

// Unmarshals `src` into `target` by building a temporary `tape.Document` via `build_fn`
// and replaying it through `unmarshal_doc_walk`. Forces `borrow_strings = false` because the
// temporary document owns its backing buffer and is destroyed on return.
@(require_results)
read_via_build :: proc(
	src: []u8,
	target: rawptr,
	T: typeid,
	spec: $S,
	formats: ^[S]tape.Format,
	$first: tape.Format_Id,
	tag: string,
	uopts: Unmarshal_Options,
	opts: tape.Options,
	allocator: runtime.Allocator,
	$build_fn: proc(src: []u8, spec: S, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error),
	$num_fn: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number,
) -> tape.Error {
	if spec > max(S) {
		return tape.Bad_Option{"spec"}
	}
	eff_read := uopts
	eff_read.borrow_strings = false
	walk :: proc "contextless" (
		src: []u8,
		opts: tape.Options,
		h: ^Text_Reader,
		regs: ^hook.Regs,
		a: runtime.Allocator,
		ctx: ^runtime.Context,
	) -> (u64, tape.Error, bool) {
		context = ctx^
		s := S(u16(h.format.id - first))
		doc, berr := build_fn(src, s, opts, a)
		if berr != nil {
			return 0, berr, false
		}
		defer tape.destroy(&doc)
		return unmarshal_doc_walk(&doc, h, regs, a, num_fn)
	}
	return read(src, target, T, &formats[spec], tag, opts, eff_read, allocator, Text_Reader, walk)
}
