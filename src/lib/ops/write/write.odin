package write

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/core/tape"

// Shared writer primitives: `Out` buffered/sink output, `Tree` document walk, scalar text/number/base64 spelling,
// and streaming `Sequence` / `Token_Tape` helpers. Formats provide layout and scalar spelling over these.

Options :: struct {
	header:      []string,          // delimited column order (nil = first row's keys); invalid with `grow_header` or duplicate names
	format:      tape.Format_Options, // format-specific options (`Dsv_Options`, `Xml_Options`, `Yaml_Options`, or `Sheet_Options`); foreign family is `Bad_Option{"format"}`
	node:        tape.Node_Index,   // root value node to write; key nodes are `Bad_Option{"node"}`
	indent:      u8,                // spaces per level (0 with `!tab` = compact); `tab` wins over `indent` except in YAML
	tab:         bool,              // indent with tabs instead of `indent` spaces
	sort_keys:   bool,              // sort object members (and table columns) by decoded key bytes
	ascii:       bool,              // escape non-ASCII code points in JSON, YAML, XML, and HTML
	framing:     Record_Framing,    // record framing for root values (`.Lines` = NDJSON, `.Seq` = RFC 7464)
	grow_header: bool,              // buffer streaming delimited rows to emit the union of all keys as header at end
	jcs:         bool,              // canonical RFC 8785 JSON Serialization (JSON only)
	non_finite:  bool,              // allow non-finite floats in JSON output (NaN -> null, ±Inf -> ±max f64)
}

when size_of(int) == 8 {
	#assert(size_of(Options) == 64)
}

Record_Framing :: enum u8 {
	None,
	Lines,
	Seq,
}

Refusal :: enum u8 {
	No_Spelling, // target cannot represent the value (non-finite in JSON, container key, wide number without decimal, unspellable cell)
	Not_A_Table, // delimited target requires an array of scalar-valued object or array rows
	Row_Keys,    // streaming row keys differ from header, or headerless array row width mismatches
	Partial,     // container kept partially by path scan or truncated by cut input
	Malformed,   // out-of-order token or nesting past `max_depth`; `Refused.node` is the token index
}

Refused :: struct {
	node: tape.Node_Index,
	why:  Refusal,
}

// Write error; on sink failure (`io.Error`) a prefix may already be written.
Error :: union {
	Refused,
	runtime.Allocator_Error,
	io.Error,
	tape.Bad_Option,
}

// Maps a `tape.Error` from `typed.marshal*` into `Error`; unexpected read/budget variants become `Refused{0, .Malformed}`.
@(require_results)
typed_error :: proc "contextless" (err: tape.Error) -> Error {
	switch e in err {
	case nil:
		return nil
	case runtime.Allocator_Error:
		return e
	case tape.Bad_Option:
		return e
	case tape.Fault, tape.Exceeded, tape.Piece_Gap:
		return Refused{0, .Malformed}
	}
	return nil
}

@(require_results)
compact :: #force_inline proc "contextless" (opts: Options) -> bool {
	return opts.indent == 0 && !opts.tab
}

// Option capabilities accepted by a format writer/marshaler in `check_options`.
Option_Flag :: enum u8 {
	Indent,       // `indent` / `tab`
	Sort_Keys,    // `sort_keys`
	Ascii,        // `ascii`
	Framing,      // `framing` (`.Lines` requires compact output)
	Yaml_Format,  // `tape.Yaml_Options` in `opts.format`
	Sheet_Format, // `tape.Sheet_Options` in `opts.format`
	Xml_Format,   // `tape.Xml_Options` (write-only fields) in `opts.format`
	Dsv_Format,   // `tape.Dsv_Options` in `opts.format`
	Dsv_Header,   // `opts.header` / `opts.grow_header` (mutually exclusive)
	Node,         // non-zero `opts.node` (allowed by `write`, refused by `marshal` / `Writer`)
	Jcs,          // `opts.jcs` (RFC 8785 JSON Canonicalization Scheme; JSON only)
	Non_Finite,   // `opts.non_finite` (allow non-finite floats in JSON output; JSON `write` only)
}

Option_Flags :: bit_set[Option_Flag; u16]

// Validates `spec <= max_spec` and checks `opts` against `allowed`, returning `tape.Bad_Option` on refusal.
@(require_results)
check_options :: proc "contextless" (spec, max_spec: u8, opts: Options, allowed: Option_Flags) -> Error {
	if spec > max_spec {
		return tape.Bad_Option{"spec"}
	}
	if .Node not_in allowed && opts.node != tape.ROOT {
		return tape.Bad_Option{"node"}
	}
	if opts.format != nil {
		if .Yaml_Format in allowed {
			if y, ok := opts.format.(tape.Yaml_Options); !ok || y.dialect > max(tape.Yaml_Dialect) {
				return tape.Bad_Option{"format"}
			}
		} else if .Sheet_Format in allowed {
			if _, ok := opts.format.(tape.Sheet_Options); !ok {
				return tape.Bad_Option{"format"}
			}
		} else if .Xml_Format in allowed {
			if x, ok := opts.format.(tape.Xml_Options); !ok || x.infer || x.arrays != .Auto || x.transcoded {
				return tape.Bad_Option{"format"}
			}
		} else if .Dsv_Format in allowed {
			if _, ok := opts.format.(tape.Dsv_Options); !ok {
				return tape.Bad_Option{"format"}
			}
		} else {
			return tape.Bad_Option{"format"}
		}
	}
	if .Dsv_Header not_in allowed {
		if len(opts.header) > 0 || opts.grow_header {
			return tape.Bad_Option{"header"}
		}
	} else if opts.grow_header && len(opts.header) > 0 {
		return tape.Bad_Option{"header"}
	}
	if .Indent not_in allowed && (opts.indent != 0 || opts.tab) {
		return tape.Bad_Option{"indent"}
	}
	if .Ascii not_in allowed && opts.ascii {
		return tape.Bad_Option{"options"}
	}
	if .Sort_Keys not_in allowed && opts.sort_keys {
		return tape.Bad_Option{"options"}
	}
	if .Jcs not_in allowed && opts.jcs {
		return tape.Bad_Option{"options"}
	}
	if .Non_Finite not_in allowed && opts.non_finite {
		return tape.Bad_Option{"options"}
	}
	if opts.framing != .None {
		if .Framing not_in allowed {
			return tape.Bad_Option{"options"}
		}
		if opts.framing > max(Record_Framing) || (opts.framing == .Lines && !compact(opts)) {
			return tape.Bad_Option{"framing"}
		}
	}
	return nil
}

// Shared marshal shell for formats that materialize a `Token_Tape` document before encoding
// (`bstury`, Arrow, Parquet, and spreadsheets).
@(require_results)
marshal_via_token_tape :: proc(
	sink: io.Writer,
	use_sink: bool,
	value: rawptr,
	T: typeid,
	spec: $S,
	opts: Options,
	allowed: Option_Flags,
	enc: $E,
	plan: ^$P,
	allocator: runtime.Allocator,
	$emit: proc(w: ^Token_Tape, value: rawptr, T: typeid, plan: ^P, allocator: runtime.Allocator) -> (Error, tape.Error),
	$write_buf: proc(doc: ^tape.Document, spec: S, opts: Options, enc: E, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Error),
	$write_sink: proc(sink: io.Writer, doc: ^tape.Document, spec: S, opts: Options, enc: E, allocator: runtime.Allocator) -> (tape.Facts, Error),
) -> (out: []u8, err: Error) {
	if use_sink && sink.procedure == nil {
		return nil, tape.Bad_Option{"sink"}
	}
	if cerr := check_options(u8(spec), u8(max(S)), opts, allowed); cerr != nil {
		return nil, cerr
	}
	tt: Token_Tape
	if serr := token_tape_start(&tt, false, 0, allocator); serr != nil {
		return nil, serr
	}
	defer token_tape_drop(&tt)
	werr, merr := emit(&tt, value, T, plan, allocator)
	if werr != nil {
		return nil, werr
	}
	if merr != nil {
		return nil, typed_error(merr)
	}
	if !token_tape_done(&tt) {
		return nil, Refused{clamp_node(tt.seq.taken), .Malformed}
	}
	doc, derr := token_tape_document(&tt)
	if derr != nil {
		return nil, derr
	}
	if use_sink {
		_, aerr := write_sink(sink, &doc, spec, opts, enc, allocator)
		return nil, aerr
	}
	bytes, _, aerr := write_buf(&doc, spec, opts, enc, allocator)
	return bytes, aerr
}

// Clamps a token count to `tape.Node_Index` without truncating on 64-bit or wrapping on `wasm32`.
@(require_results)
clamp_node :: #force_inline proc "contextless" (n: int) -> tape.Node_Index {
	return tape.Node_Index(min(u64(max(n, 0)), u64(max(u32))))
}

// Initial buffer estimate for `doc` under `opts`, avoiding repeated reallocations while capping indent growth.
@(require_results)
size_hint :: proc "contextless" (doc: ^tape.Document, opts: Options) -> int {
	if len(doc.nodes) == 0 || u64(opts.node) >= u64(len(doc.nodes)) {
		return 0
	}
	src := u64(len(doc.src))
	nodes := u64(len(doc.nodes))
	if opts.node != tape.ROOT {
		t := doc.nodes[opts.node]
		nodes = u64(tape.node_after(doc, opts.node) - opts.node)
		if t.kind < .Array {
			src = u64(t.n)
		} else {
			last := doc.nodes[opts.node + tape.Node_Index(nodes) - 1]
			tail := u64(last.n) if last.kind < .Array else 0
			if .Held not_in doc.flags && last.lo >= t.lo && last.lo <= u64(len(doc.src)) && tail <= u64(len(doc.src)) - last.lo {
				src = last.lo + tail - t.lo
			} else {
				src = min(src, nodes * 16)
			}
		}
	}
	est := src + ROOM_MAX
	if !compact(opts) {
		unit := u64(1) if opts.tab else min(u64(opts.indent), 8)
		est += nodes * (3 + 8 * unit)
	}
	return int(min(est, u64(max(int) / 2)))
}

// Maximum bytes a single `room` call may reserve; larger writes go through `put`.
ROOM_MAX :: 4096

// Buffer size flushed to `Out.sink` on refill.
SINK_BYTES :: 64 * 1024

#assert(ROOM_MAX > 0 && SINK_BYTES >= ROOM_MAX)

// Buffered or sink output. Must be started with `out_start` and not copied afterward.
// After an error, `room` normally returns `buf` as scratch so writers only check `err` at safe stopping points;
// if a short-returning resize loses the buffer (`buf == nil && size == 0`), `put`/`put_byte`/`line_indent` become no-ops.
Out :: struct {
	buf:       [^]u8,
	size:      int,
	cursor:    int,
	sink:      io.Writer, // nil procedure selects buffer mode
	allocator: runtime.Allocator,
	err:       Error,     // first failure, sticky
}

when size_of(int) == 8 {
	#assert(size_of(Out) == 80)
}

Write_Out :: #type proc(out: ^Out, doc: ^tape.Document, spec: u8, opts: Options, allocator: runtime.Allocator) -> (tape.Facts, Error)

// Runs `write_out` into a newly allocated buffer owned by the caller; returns `(nil, {}, err)` on failure.
// Groups repeated sibling keys of `.Group` documents (XML, HTML) into synthetic arrays for non-markup targets.
@(require_results)
to_buffer :: proc(doc: ^tape.Document, spec: u8, opts: Options, allocator: runtime.Allocator, write_out: Write_Out) -> (text: []u8, dropped: tape.Facts, err: Error) {
	return run_out_grouped({}, doc, spec, opts, allocator, write_out)
}

// Runs `write_out` into `sink` via a `SINK_BYTES` buffer. Nil sink returns `Bad_Option{"sink"}`.
// Groups repeated sibling keys of `.Group` documents (XML, HTML) into synthetic arrays for non-markup targets.
@(require_results)
to_sink :: proc(sink: io.Writer, doc: ^tape.Document, spec: u8, opts: Options, allocator: runtime.Allocator, write_out: Write_Out) -> (dropped: tape.Facts, err: Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	_, dropped, err = run_out_grouped(sink, doc, spec, opts, allocator, write_out)
	return
}

// Like `to_buffer`, without grouping `.Group` documents (for markup targets like XML and HTML that preserve sibling order).
@(require_results)
to_buffer_raw :: proc(doc: ^tape.Document, spec: u8, opts: Options, allocator: runtime.Allocator, write_out: Write_Out) -> (text: []u8, dropped: tape.Facts, err: Error) {
	return run_out({}, doc, spec, opts, allocator, write_out)
}

// Like `to_sink`, without grouping `.Group` documents (for markup targets like XML and HTML that preserve sibling order).
@(require_results)
to_sink_raw :: proc(sink: io.Writer, doc: ^tape.Document, spec: u8, opts: Options, allocator: runtime.Allocator, write_out: Write_Out) -> (dropped: tape.Facts, err: Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	_, dropped, err = run_out(sink, doc, spec, opts, allocator, write_out)
	return
}

@(private = "file", require_results)
run_out :: #force_inline proc(sink: io.Writer, doc: ^tape.Document, spec: u8, opts: Options, allocator: runtime.Allocator, write_out: Write_Out) -> (text: []u8, dropped: tape.Facts, err: Error) {
	out: Out
	hint := 0 if sink.procedure != nil else size_hint(doc, opts)
	if e := out_start(&out, allocator, sink, hint); e != nil {
		return nil, {}, e
	}
	if dropped, err = write_out(&out, doc, spec, opts, allocator); err != nil {
		out_drop(&out)
		return nil, {}, err
	}
	if text, err = out_finish(&out); err != nil {
		dropped = {}
	}
	return
}

// Whether `doc` at `root` should have `.Group` duplicate sibling keys materialized into synthetic arrays.
is_groupable_doc :: #force_inline proc "contextless" (doc: ^tape.Document, root: tape.Node_Index) -> bool {
	return doc != nil && doc.format != nil && doc.format.dups == .Group && doc.partial == nil && .Cut not_in doc.flags && u64(root) < u64(len(doc.nodes)) && doc.nodes[root].role == .Value && doc.nodes[root].kind >= .Array
}

// Generic buffer/sink lifecycle wrapper for typed format encoders (`arrow`, `parquet`, `sheet`).
// When `group` is true, `.Group` documents are grouped via `group_doc_subtree` before calling `write_fn`.
@(require_results)
run_encode_out :: proc(
	sink: io.Writer,
	use_sink: bool,
	doc: ^tape.Document,
	spec: $S,
	opts: Options,
	enc: $E,
	allocator: runtime.Allocator,
	$write_fn: proc(out: ^Out, doc: ^tape.Document, spec: S, opts: Options, enc: E, allocator: runtime.Allocator) -> (tape.Facts, Error),
	group := true,
) -> (text: []u8, dropped: tape.Facts, err: Error) {
	if use_sink && sink.procedure == nil {
		return nil, {}, tape.Bad_Option{"sink"}
	}
	grouped: Grouped_Doc
	eff_doc, eff_root := doc, opts.node
	if group {
		gerr: runtime.Allocator_Error
		eff_doc, eff_root, gerr = group_doc_enter(&grouped, doc, opts.node, allocator)
		if gerr != nil { return nil, {}, gerr }
	}
	defer destroy_grouped_doc(&grouped, allocator)
	eff_opts := opts
	eff_opts.node = eff_root
	out: Out
	if e := out_start(&out, allocator, sink if use_sink else {}, 0 if use_sink else 4096); e != nil {
		return nil, {}, e
	}
	if dropped, err = write_fn(&out, eff_doc, spec, eff_opts, enc, allocator); err != nil {
		out_drop(&out)
		return nil, {}, group_doc_remap_err(&grouped, err)
	}
	if text, err = out_finish(&out); err != nil {
		dropped = {}
	}
	return
}

@(private = "file", require_results)
run_out_grouped :: #force_inline proc(sink: io.Writer, doc: ^tape.Document, spec: u8, opts: Options, allocator: runtime.Allocator, write_out: Write_Out) -> (text: []u8, dropped: tape.Facts, err: Error) {
	if is_groupable_doc(doc, opts.node) {
		return run_out_with_group(sink, doc, spec, opts, allocator, write_out)
	}
	return run_out(sink, doc, spec, opts, allocator, write_out)
}

@(private = "file", cold, require_results)
run_out_with_group :: #force_no_inline proc(sink: io.Writer, doc: ^tape.Document, spec: u8, opts: Options, allocator: runtime.Allocator, write_out: Write_Out) -> (text: []u8, dropped: tape.Facts, err: Error) {
	grouped: Grouped_Doc
	eff_doc, eff_opts := doc, opts
	has_dups, gerr := group_doc_subtree(&grouped, doc, opts.node, allocator)
	if gerr != nil {
		return nil, {}, gerr
	}
	defer destroy_grouped_doc(&grouped, allocator)
	if has_dups {
		eff_doc = &grouped.doc
		eff_opts.node = tape.ROOT
	}
	text, dropped, err = run_out(sink, eff_doc, spec, eff_opts, allocator, write_out)
	if err != nil && grouped.active {
		if r, ok := err.(Refused); ok && u64(r.node) < u64(len(grouped.new_to_old)) {
			r.node = grouped.new_to_old[r.node]
			err = r
		}
	}
	return
}

// Initializes `out` with a buffer of at least `max(hint, ROOM_MAX)` bytes (or `SINK_BYTES` for a sink).
@(require_results)
out_start :: proc(out: ^Out, allocator: runtime.Allocator, sink: io.Writer, hint: int) -> runtime.Allocator_Error {
	out^ = {sink = sink, allocator = allocator}
	size := SINK_BYTES if sink.procedure != nil else max(hint, ROOM_MAX)
	raw := tape.alloc_exact(size, 1, allocator) or_return
	out.buf, out.size = raw_data(raw), size
	return nil
}

// Reserves at least `n` bytes (`n <= ROOM_MAX`) at the cursor. Returns `nil` if a failed short resize dropped `out.buf`;
// callers writing through the returned pointer should check `out.err != nil || p == nil`.
room :: #force_inline proc(out: ^Out, n: int) -> [^]u8 #no_bounds_check {
	if out.size - out.cursor < n {
		return refill(out, n)
	}
	return out.buf[out.cursor:]
}

// Writes raw UTF-8 string bytes of `s` into `out`.
put_str :: #force_inline proc(out: ^Out, s: string) {
	put(out, transmute([]u8)s)
}

put :: #force_inline proc(out: ^Out, b: []u8) {
	if len(b) <= ROOM_MAX {
		if len(b) == 0 {
			return
		}
		if out.size - out.cursor >= len(b) {
			intrinsics.mem_copy_non_overlapping(out.buf[out.cursor:], raw_data(b), len(b))
			out.cursor += len(b)
			return
		}
		if p := refill(out, len(b)); p != nil {
			intrinsics.mem_copy_non_overlapping(p, raw_data(b), len(b))
			out.cursor += len(b)
		}
		return
	}
	put_long(out, b)
}

// Invariant: `at < out.size` or non-nil `refill(out, 1)` guarantees 1 writable byte.
put_byte :: #force_inline proc(out: ^Out, c: u8) #no_bounds_check {
	at := out.cursor
	if at < out.size {
		out.buf[at] = c
		out.cursor = at + 1
		return
	}
	if p := refill(out, 1); p != nil {
		p[0] = c
		out.cursor += 1
	}
}

// Writes `'\n'` plus `level * width` bytes from repeated-byte word `fill`.
// Invariant: `n <= out.size - at - 8` keeps the newline and trailing 8-byte store inside `out.buf[:out.size]`.
line_indent :: #force_inline proc(out: ^Out, width: int, fill: u64, level: int) #no_bounds_check {
	n := level * width
	at := out.cursor
	if n >= 0 && n <= out.size - at - 8 {
		p := out.buf[at:]
		p[0] = '\n'
		for k := 0; k < n; k += 8 {
			intrinsics.unaligned_store((^u64)(p[1 + k:]), fill)
		}
		out.cursor = at + n + 1
		return
	}
	line_indent_long(out, fill, n)
}

@(private = "file", cold)
line_indent_long :: #force_no_inline proc(out: ^Out, fill: u64, n: int) {
	put_byte(out, '\n')
	for left := n; left > 0 && out.err == nil; {
		k := min(left, ROOM_MAX - 8)
		p := room(out, k + 8)
		if p == nil {
			return
		}
		for i := 0; i < k; i += 8 {
			intrinsics.unaligned_store((^u64)(p[i:]), fill)
		}
		out.cursor += k
		left -= k
	}
}

// Flushes buffered bytes to `out.sink` immediately; no-op in buffer mode.
drain :: proc(out: ^Out) {
	if out.sink.procedure != nil && out.err == nil && out.cursor > 0 {
		flush(out)
	}
}

// Finishes and zeroes `out`. Buffer mode returns caller-owned bytes (or `nil, nil` when empty; backing capacity may
// exceed `len(text)`); sink mode flushes and returns `nil`.
@(require_results)
out_finish :: proc(out: ^Out) -> (text: []u8, err: Error) {
	drain(out)
	if out.sink.procedure == nil && out.err == nil && out.cursor > 0 {
		text = out.buf[:out.cursor]
		out^ = {}
		return text, nil
	}
	err = out.err
	out_drop(out)
	return nil, err
}

// Aborts and frees `out` without flushing.
out_drop :: proc(out: ^Out) {
	if out.buf != nil {
		runtime.mem_free_with_size(out.buf, out.size, out.allocator)
	}
	out^ = {}
}

@(private = "file", cold)
put_long :: #force_no_inline proc(out: ^Out, b: []u8) {
	if out.err != nil {
		return
	}
	if out.size - out.cursor >= len(b) {
		intrinsics.mem_copy_non_overlapping(out.buf[out.cursor:], raw_data(b), len(b))
		out.cursor += len(b)
		return
	}
	if out.sink.procedure == nil {
		if !grow_buf(out, len(b)) {
			return
		}
		intrinsics.mem_copy_non_overlapping(out.buf[out.cursor:], raw_data(b), len(b))
		out.cursor += len(b)
		return
	}
	if out.cursor > 0 {
		flush(out)
		if out.err != nil {
			return
		}
	}
	for left := b; len(left) > 0 && out.err == nil; {
		if len(left) < SINK_BYTES {
			intrinsics.mem_copy_non_overlapping(out.buf, raw_data(left), len(left))
			out.cursor = len(left)
			return
		}
		flush_slice(out, left[:SINK_BYTES])
		left = left[SINK_BYTES:]
	}
}

// Grows buffer mode to hold `n` bytes past `cursor`; on OOM records `out.err` and resets `cursor` to 0 for scratch reuse.
@(private)
grow_buf :: proc(out: ^Out, n: int) -> bool {
	if n > max(int) - out.cursor {
		out.err = .Out_Of_Memory
		out.cursor = 0
		return false
	}
	need := out.cursor + n
	size := max(2 * out.size, need) if out.size <= max(int) / 2 else need
	raw, err := runtime.non_zero_mem_resize(out.buf, out.size, size, 1, out.allocator)
	if err == nil && (raw_data(raw) == nil || len(raw) < size) {
		if raw_data(raw) != nil {
			if len(raw) >= ROOM_MAX {
				out.buf, out.size = raw_data(raw), len(raw)
			} else {
				// Resize succeeded with a block too small for `ROOM_MAX` (replacing/freeing old `out.buf`); release it and drop `out.buf`.
				runtime.mem_free_with_size(raw_data(raw), len(raw), out.allocator)
				out.buf, out.size = nil, 0
			}
		}
		err = .Out_Of_Memory
	}
	if err != nil {
		out.err = err
		out.cursor = 0
		return false
	}
	out.buf, out.size = raw_data(raw), size
	return true
}

@(private = "file", cold)
refill :: #force_no_inline proc(out: ^Out, n: int) -> [^]u8 {
	assert(n <= ROOM_MAX, "room asked for more than ROOM_MAX")
	if out.err != nil {
		out.cursor = 0
		return out.buf
	}
	if out.sink.procedure != nil {
		flush(out)
		return out.buf
	}
	if !grow_buf(out, n) {
		return out.buf
	}
	return out.buf[out.cursor:]
}

@(private = "file")
flush :: proc(out: ^Out) {
	left := out.buf[:out.cursor]
	out.cursor = 0
	flush_slice(out, left)
}

// Writes all of `data` to `out.sink`, recording `.Short_Write` or `.Invalid_Write` on non-progressing/over-reporting sinks.
@(private = "file")
flush_slice :: proc(out: ^Out, data: []u8) {
	left := data
	for len(left) > 0 {
		wrote, err := io.write(out.sink, left)
		if err == .None && wrote <= 0 {
			err = .Short_Write
		}
		if err == .None && wrote > len(left) {
			err = .Invalid_Write
		}
		if err != .None {
			out.err = err
			return
		}
		left = left[wrote:]
	}
}

// Collects the row-object nodes of a table-shaped root (an array of objects,
// or one object as a single row), refusing partial and non-object values.
// Shared by the streaming Parquet and Arrow writers for schema inference and
// object-row writes.
@(private, require_results)
collect_table_rows_into :: proc(out: ^[dynamic]tape.Node_Index, doc: ^tape.Document, root: tape.Node_Index, allocator: runtime.Allocator, hint := 64) -> (err: Error) {
	rn := doc.nodes[root]
	if out.allocator.procedure == nil {
		out.allocator = allocator
	}
	clear(out)
	if rn.kind == .Object {
		if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
			return Refused{root, .Partial}
		}
		append(out, root) or_return
		return nil
	}
	if rn.kind != .Array {
		return Refused{root, .Not_A_Table}
	}
	need := max(hint, 1)
	if cap(out^) < need {
		reserve(out, need) or_return
	}
	if .Held not_in doc.flags && rn.spelling & tape.CONTAINER_PARTIAL == 0 {
		#no_bounds_check {
			(^runtime.Raw_Dynamic_Array)(out).len = cap(out^)
			rp := raw_data(out^)
			rcap := len(out^)
			rw := 0
			nodes_p := raw_data(doc.nodes)
			cur := root + 1
			arr_end := root + tape.Node_Index(rn.n)
			for cur < arr_end {
				cn := nodes_p[cur]
				if cn.role != .Value {
					cur = tape.node_after(doc, cur)
					continue
				}
				if cn.kind != .Object {
					(^runtime.Raw_Dynamic_Array)(out).len = rw
					return Refused{cur, .Not_A_Table}
				}
				if rw == rcap {
					if rcap > max(int) / 2 {
						(^runtime.Raw_Dynamic_Array)(out).len = rw
						return .Out_Of_Memory
					}
					new_cap := max(rcap * 2, 64)
					if new_cap > max(int) / size_of(tape.Node_Index) {
						(^runtime.Raw_Dynamic_Array)(out).len = rw
						return .Out_Of_Memory
					}
					need_bytes := new_cap * size_of(tape.Node_Index)
					raw, rerr := runtime.non_zero_mem_resize(raw_data(out^), rcap * size_of(tape.Node_Index), need_bytes, align_of(tape.Node_Index), out.allocator)
					if rerr != nil {
						(^runtime.Raw_Dynamic_Array)(out).len = rw
						return rerr
					}
					if raw_data(raw) == nil || len(raw) < need_bytes {
						if raw_data(raw) != nil {
							runtime.mem_free_with_size(raw_data(raw), len(raw), out.allocator)
						}
						out^ = {}
						out.allocator = allocator
						return .Out_Of_Memory
					}
					ra := (^runtime.Raw_Dynamic_Array)(out)
					ra.data, ra.len, ra.cap = raw_data(raw), new_cap, new_cap
					rp = raw_data(out^)
					rcap = new_cap
				}
				rp[rw] = cur
				rw += 1
				cur += tape.Node_Index(cn.n)
			}
			(^runtime.Raw_Dynamic_Array)(out).len = rw
		}
	} else {
		r := tape.Reader{doc = doc}
		c, p, cerr := tape.children(r, root, allocator)
		if cerr != nil {
			return cerr
		}
		if p != .Found {
			return Refused{root, .Partial}
		}
		defer tape.destroy_children(&c)
		for {
			_, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found {
				return Refused{root, .Partial}
			}
			if doc.nodes[val].kind != .Object {
				return Refused{val, .Not_A_Table}
			}
			append(out, val) or_return
		}
	}
	return nil
}

@(require_results)
collect_table_rows :: proc(doc: ^tape.Document, root: tape.Node_Index, allocator: runtime.Allocator, hint := 64) -> (rows: [dynamic]tape.Node_Index, err: Error) {
	rows.allocator = allocator
	if err = collect_table_rows_into(&rows, doc, root, allocator, hint); err != nil {
		delete(rows)
		return nil, err
	}
	return rows, nil
}
