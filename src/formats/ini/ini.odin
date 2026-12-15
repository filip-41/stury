package ini

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// INI configuration format codec: single-pass SIMD/SWAR scanner, flat section-merging tree,
// lossless comment & style preservation, streaming writer, byte-preserving editor, typed decode/encode,
// schema validation, and model load/dump.

Spec :: enum u8 {
	Ini,
}

Options :: tape.Options

ID :: tape.FORMAT_ID_INI
CAPS :: tape.Caps{.Names_Ahead, .Json_Numbers}
FACTS :: tape.COMMENTS + {.Style}

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Ini = {
		name      = "ini",
		id        = ID,
		facts     = FACTS,
		caps      = CAPS,
		dups      = .Last,
		refuses   = {.Invalid_Utf8},
		bounds    = bounds,
		decode    = text_decoded,
		number    = tape.number_strict,
		same_text = same_text,
		key_hash  = key_hash,
		room      = decode_room,
		close_end = close_end,
	},
}

// Returns the static format descriptor for `spec`, or nil if out of range.
as :: proc "contextless" (spec := Spec.Ini) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the runtime `tape.Reads` dispatch table for `spec`, or nil if out of range.
reads :: proc "contextless" (spec := Spec.Ini) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, find, scan, Records, records_open, records_validate, records_find, records_scan) if spec <= max(Spec) else nil
}

// Validates `src` as an INI text under `opts`, returning nil on valid input.
@(require_results)
validate :: proc(src: []u8, spec := Spec.Ini, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, opts, h, regs, a, ctx, hook.no_hook)
	}
	return ops_build.read_validate(src, &FORMATS[spec], opts, allocator, -1, walk_fn)
}

// Builds a `tape.Document` from `src` with root `.Object`, top-level keys, merged `[section]` objects,
// and comments/styles attached as facts.
@(require_results)
build :: proc(src: []u8, spec := Spec.Ini, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_build_text(src, opts, h, regs, a, ctx, ops_build.builder_hook_facts)
	}
	return ops_build.read_build(src, &FORMATS[spec], &RULES, opts, allocator, node_bound, walk_fn, ini_finish_dups, max(int))
}

@(private = "file")
ini_finish_dups :: proc(doc: ^tape.Document, opts: Options, rules: ^tape.Rules) -> tape.Error {
	if .Dropped not_in doc.flags {
		return nil
	}
	doc.flags -= {.Dropped}
	return ops_build.builder_finish_dups(doc, opts, rules)
}

// Finds the value at `path` in `src` without materializing a document.
@(require_results)
find :: proc(src: []u8, path: []tape.Step, spec := Spec.Ini, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Span_Answer, tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, opts, h, regs, a, ctx, ops_build.finder_key_skip_hook)
	}
	return ops_build.read_find(src, path, &FORMATS[spec], read, opts, allocator, tape.number_respell, nil, walk_fn)
}

// Builds a partial `tape.Document` containing only nodes reached by `demand`.
@(require_results)
scan :: proc(src: []u8, demand: ^tape.Demand, spec := Spec.Ini, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, opts, h, regs, a, ctx, ops_build.scanner_key_skip_hook)
	}
	doc, err := ops_build.read_scan(src, demand, &FORMATS[spec], read, opts, allocator, nil, node_bound, walk_fn)
	return spelled_present(doc, err)
}

// Walks `src` as INI for hook `h` from registers `regs`.
walk :: proc(
	src: []u8,
	$S: Spec,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	allocator := context.allocator,
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	#assert(.Walk not_in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0))
	if e := tape.options_refused(&FORMATS[S], opts); e != nil {
		return 0, e, false
	}
	if opts.pieces != nil {
		return 0, tape.Bad_Option{"pieces"}, false
	}
	ctx := context
	return walk_text(src, opts, h, regs, allocator, &ctx, on)
}

@(private)
node_bound :: #force_inline proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 16
}

@(private)
bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (head, tail: u8) {
	if t.kind == .String && t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

@(private)
decode_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	return int(t.n)
}

@(private)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return "", false
	}
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return string(raw), true
	}
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return config.decode_quoted_into(raw, buf, .Ini)
	}
	return decode_continuation_into(raw, buf)
}

@(private = "file")
Ini_Stream_Kind :: enum u8 {
	Raw,
	Quoted,
	Continuation,
}

@(private = "file")
Ini_Stream :: struct {
	kind: Ini_Stream_Kind,
	q:    config.Quoted_Stream,
}

@(private = "file")
ini_stream_init :: #force_inline proc "contextless" (src: []u8, t: tape.Token) -> Ini_Stream {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {kind = .Raw}
	}
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return {kind = .Raw, q = {raw = raw}}
	}
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return {kind = .Quoted, q = config.quoted_stream_init(src, t, .Ini)}
	}
	trimmed := raw[:continuation_trimmed_end(raw)]
	return {kind = .Continuation, q = {raw = trimmed}}
}

@(private = "file")
ini_stream_next :: proc "contextless" (r: ^Ini_Stream) -> (piece: []u8, ok: bool) #no_bounds_check {
	switch r.kind {
	case .Raw:
		if r.q.pos >= len(r.q.raw) {
			return nil, false
		}
		r.q.pos = len(r.q.raw)
		return r.q.raw, true
	case .Quoted:
		return config.quoted_stream_next(&r.q)
	case .Continuation:
		raw := r.q.raw
		n := len(raw)
		i := r.q.pos
		for i < n && raw[i] == '\\' && i + 1 < n && (raw[i + 1] == '\n' || raw[i + 1] == '\r') {
			i = config.step_eol(raw, i + 1)
			i = config.skip_hws(raw, i, n)
		}
		if i >= n {
			r.q.pos = n
			return nil, false
		}
		start := i
		i += 1
		for i < n {
			if raw[i] == '\\' && i + 1 < n && (raw[i + 1] == '\n' || raw[i + 1] == '\r') {
				break
			}
			i += 1
		}
		r.q.pos = i
		return raw[start:i], true
	}
	return nil, false
}

@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo || o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo {
		return false
	}
	return tape.stream_same_text(src, t, other, o, ini_stream_init, ini_stream_next)
}

@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return 0
	}
	return tape.stream_key_hash(src, t, ini_stream_init, ini_stream_next, seed)
}

@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	if .Held in doc.flags || uint(at) >= uint(len(doc.nodes)) {
		return 0, false
	}
	node := doc.nodes[at]
	if node.kind != .Object {
		return 0, false
	}
	if node.n <= 1 {
		// Empty section: advance past closing `]` on header line.
		p := node.lo
		for p < u64(len(doc.src)) && doc.src[p] != ']' && doc.src[p] != '\n' && doc.src[p] != '\r' {
			p += 1
		}
		if p < u64(len(doc.src)) && doc.src[p] == ']' {
			return p + 1, true
		}
		return node.lo, true
	}
	// End at the furthest member value span in this section (handles reopened sections).
	end_idx := at + tape.Node_Index(node.n)
	max_hi := node.lo
	for k := at + 1; k < end_idx; {
		val := tape.node_after(doc, k)
		if val >= end_idx {
			break
		}
		vt := doc.nodes[val]
		_, tail := bounds(doc.src, vt)
		vhi := vt.lo + u64(vt.n) + u64(tail)
		if vhi > max_hi {
			max_hi = vhi
		}
		k = tape.node_after(doc, val)
	}
	return max_hi, true
}

@(private, cold)
spelled_present :: proc "contextless" (doc: tape.Document, err: tape.Error) -> (tape.Document, tape.Error) {
	doc := doc
	if err != nil || len(doc.nodes) == 0 {
		return doc, err
	}
	doc.flags += {.Styles}
	doc.present += {.Style}
	return doc, nil
}
