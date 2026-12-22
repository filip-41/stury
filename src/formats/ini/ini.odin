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

@(private)
CAPS :: tape.Caps{.Names_Ahead, .Json_Numbers}
@(private)
FACTS :: tape.COMMENTS + {.Style}

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Ini = {
		name      = "ini",
		id        = tape.FORMAT_ID_INI,
		facts     = FACTS,
		caps      = CAPS,
		dups      = .Last,
		refuses   = {.Invalid_Utf8},
		bounds    = tape.bounds_string_quoted,
		decode    = text_decoded,
		number    = tape.number_strict,
		same_text = same_text,
		key_hash  = key_hash,
		room      = tape.room_span,
		close_end = close_end,
	},
}

// Returns the static format descriptor for `spec`, or nil if out of range.
as :: proc "contextless" (spec := Spec.Ini) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the runtime `tape.Reads` dispatch table for `spec`, or nil if out of range.
reads :: proc "contextless" (spec := Spec.Ini) -> ^tape.Reads {
	return tape.format_reads(Spec, tape.FORMAT_ID_INI, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

@(private = "file")
check_read_opts :: #force_inline proc "contextless" (spec: Spec, opts: Options) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	return nil
}

// Validates `src` as an INI text under `opts`, returning nil on valid input.
@(require_results)
validate :: proc(src: []u8, spec := Spec.Ini, opts := Options{}, allocator := context.allocator) -> tape.Error {
	check_read_opts(spec, opts) or_return
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, opts, h, regs, a, ctx, hook.no_hook)
	}
	return ops_build.read_validate(src, &FORMATS[spec], opts, allocator, -1, walk_fn)
}

// Builds a `tape.Document` from `src` with root `.Object`, top-level keys, merged `[section]` objects,
// and comments/styles attached as facts.
@(require_results)
build :: proc(src: []u8, spec := Spec.Ini, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if err := check_read_opts(spec, opts); err != nil {
		return {}, err
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, opts, h, regs, a, ctx, ops_build.builder_hook_facts)
	}
	return ops_build.read_build(src, &FORMATS[spec], &RULES, opts, allocator, ops_build.default_node_bound, walk_fn, ini_finish_dups, max(int))
}

@(private = "file")
ini_finish_dups :: proc(doc: ^tape.Document, opts: Options, rules: ^tape.Rules) -> tape.Error {
	if .Dropped not_in doc.flags {
		return nil
	}
	doc.flags -= {.Dropped}
	return ops_build.builder_finish_dups(doc, opts, rules)
}

// Builds a partial `tape.Document` containing only nodes reached by `demand`.
@(require_results)
scan :: proc(src: []u8, demand: ^tape.Demand, spec := Spec.Ini, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if err := check_read_opts(spec, opts); err != nil {
		return {}, err
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, opts, h, regs, a, ctx, ops_build.scanner_key_skip_hook)
	}
	doc, err := ops_build.read_scan(src, demand, &FORMATS[spec], read, opts, allocator, nil, ops_build.default_node_bound, walk_fn)
	return ops_build.spelled_present(doc, err)
}

@(private)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if !tape.token_in_bounds(src, t) {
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
Ini_Stream :: struct {
	q:    config.Quoted_Stream,
	cont: bool,
}

@(private = "file")
ini_stream_init :: #force_inline proc "contextless" (src: []u8, t: tape.Token) -> Ini_Stream {
	if !tape.token_in_bounds(src, t) {
		return {q = {raw_only = true}}
	}
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return {q = {raw = raw, raw_only = true}}
	}
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return {q = config.quoted_stream_init(src, t, .Ini)}
	}
	return {q = {raw = raw[:continuation_trimmed_end(raw)]}, cont = true}
}

@(private)
next_continuation_piece :: proc "contextless" (raw: []u8, pos: ^int) -> (piece: []u8, ok: bool) #no_bounds_check {
	n := len(raw)
	i := pos^
	for i < n && raw[i] == '\\' && i + 1 < n && (raw[i + 1] == '\n' || raw[i + 1] == '\r') {
		i = config.step_eol(raw, i + 1)
		i = config.skip_hws(raw, i, n)
	}
	if i >= n {
		pos^ = n
		return nil, false
	}
	start := i
	i += 1
	for i < n && !(raw[i] == '\\' && i + 1 < n && (raw[i + 1] == '\n' || raw[i + 1] == '\r')) {
		i += 1
	}
	pos^ = i
	return raw[start:i], true
}

@(private = "file")
ini_stream_next :: proc "contextless" (r: ^Ini_Stream) -> (piece: []u8, ok: bool) #no_bounds_check {
	if r.cont {
		return next_continuation_piece(r.q.raw, &r.q.pos)
	}
	return config.quoted_stream_next(&r.q)
}

@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if !tape.token_in_bounds(src, t) || !tape.token_in_bounds(other, o) {
		return false
	}
	return tape.stream_same_text(src, t, other, o, ini_stream_init, ini_stream_next)
}

@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if !tape.token_in_bounds(src, t) {
		return 0
	}
	return tape.stream_key_hash(src, t, ini_stream_init, ini_stream_next, seed)
}

@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		if len(doc.nodes) == 0 || (doc.root_close == 0 && (len(doc.src) > 0 || doc.flags & {.Cut, .Stopped} != {})) || doc.root_close > u64(len(doc.src)) {
			return 0, false
		}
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
		_, tail := tape.bounds_string_quoted(doc.src, vt)
		vhi := vt.lo + u64(vt.n) + u64(tail)
		if vhi > max_hi {
			max_hi = vhi
		}
		k = tape.node_after(doc, val)
	}
	return max_hi, true
}
