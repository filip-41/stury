package dsv

import "base:runtime"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Streaming and buffered delimited token writer (`Table_Writer`): streams rows in batches under the caller's or first
// row's header, or holds every row under `opts.grow_header` until `table_writer_end`.

// What a table written in batches keeps from one batch to the next, so its rows are written as they come and no union of
// keys is held. Objects whose keys the header lacks are `Refused{.Row_Keys}`, and rows of another shape than the
// first's `Refused{.Not_A_Table}`.
@(private)
Table_Stream :: struct {
	names:   [dynamic]string, // the header's keys in the order they are written
	known:   bool, // `names` is the header
	headed:  bool, // the header line is written
	started: bool, // a line is written
	shape:   Rows_Shape,
	width:   int, // the cells of each row of `.Cells`
}

// What a table's rows are.
@(private = "file")
Rows_Shape :: enum u8 {
	Unset,
	Objects,
	Cells,
	Scalars,
}

// A batch ends at the first row that closes once it holds this many nodes or bytes of text.
@(private = "file")
BATCH_NODES :: 8192
@(private = "file")
BATCH_BYTES :: 256 * 1024

// A delimited text being written token by token, streaming rows in batches under the caller's or first row's header,
// or holding every row under `opts.grow_header`. It points into itself, so it is not copied once started.
@(private)
Table_Writer :: struct {
	tokens:    write.Token_Tape, // every token under `grow_header`, else the rows of the current batch
	target:    ^tape.Format,
	cells:     Cells,
	d:         tape.Dsv_Options,
	opts:      write.Options,
	sink:      io.Writer,
	allocator: runtime.Allocator,
	out:       write.Out, // of a table written in batches
	stream:    Table_Stream,
	seq:       write.Sequence, // the order of the tokens of a table written in batches
	tables:    Cell_Tables,
	rows_root: bool, // the root array holds the rows, which the batches do not take as a row
	base:      u64, // the token index the batch's first row starts at
	err:       write.Error, // the first failure, which ends the writer
}

// Clamps a token count to `tape.Node_Index` without truncating on 64-bit or wrapping on `wasm32`.
@(private = "file", require_results)
clamp_node :: #force_inline proc "contextless" (n: int) -> tape.Node_Index {
	return tape.Node_Index(min(u64(max(n, 0)), u64(max(u32))))
}

// Starts `w` for a delimited target `target` with cell rules `cells` and validated options `d` (delimiter resolved).
@(private, require_results)
table_writer_start :: proc(w: ^Table_Writer, target: ^tape.Format, cells: Cells, d: tape.Dsv_Options, opts: write.Options, sink: io.Writer, allocator: runtime.Allocator) -> write.Error {
	if opts.node != tape.ROOT {
		return tape.Bad_Option{"node"}
	}
	if opts.framing == .Seq || opts.framing > max(write.Record_Framing) {
		return tape.Bad_Option{"framing"}
	}
	if opts.indent != 0 || opts.tab {
		return tape.Bad_Option{"indent"}
	}
	if opts.ascii {
		return tape.Bad_Option{"ascii"}
	}
	if opts.grow_header && len(opts.header) > 0 {
		return tape.Bad_Option{"header"}
	}
	framed := opts.framing == .Lines
	streaming := !opts.grow_header
	w^ = {target = target, cells = cells, d = d, opts = opts, sink = sink, allocator = allocator}
	w.opts.framing = .None
	if streaming {
		init_cell_tables(&w.tables, cells, d)
		if e := table_stream_start(&w.stream, opts.header, opts.sort_keys, allocator); e != nil {
			table_writer_drop(w)
			return e
		}
		if e := write.out_start(&w.out, allocator, sink, 0); e != nil {
			table_writer_drop(w)
			return e
		}
		write.sequence_start(&w.seq, framed, 0, allocator)
	}
	if e := write.token_tape_start(&w.tokens, framed || streaming, 0, allocator); e != nil {
		table_writer_drop(w)
		return e
	}
	return nil
}

// Takes one token for `w`, flushing a batch when a top-level row closes at or past `BATCH_NODES` / `BATCH_BYTES`.
@(private, require_results)
table_writer_token :: proc(w: ^Table_Writer, kind: write.Token_Kind, text := "") -> write.Error {
	if w.opts.grow_header {
		return write.token_tape_take(&w.tokens, kind, text)
	}
	if w.err != nil {
		return w.err
	}
	first := w.seq.taken == 0
	skip_root := w.rows_root
	if first && !w.seq.framed && kind == .Array {
		skip_root = true
	}
	place, err := write.token_tape_take_under(&w.tokens, &w.seq, kind, text, skip_root, false)
	if err != nil {
		if _, refused := err.(write.Refused); !refused {
			w.err = err
		}
		return err
	}
	if first && skip_root {
		w.rows_root = true
		w.base = 1
		return nil
	}
	if skip_root && place.root {
		return nil
	}
	if w.tokens.open_depth == 1 && (len(w.tokens.nodes) >= BATCH_NODES || len(w.tokens.texts) >= BATCH_BYTES) {
		w.err = table_batch_write(w)
		return w.err
	}
	return nil
}

// Ends `w`, flushes any remaining rows (or header-only output), and frees `w`.
@(private, require_results)
table_writer_end :: proc(w: ^Table_Writer) -> (text: []u8, err: write.Error) {
	defer table_writer_drop(w)
	if !w.opts.grow_header {
		if w.err != nil {
			return nil, w.err
		}
		if !write.sequence_done(&w.seq) {
			return nil, write.Refused{clamp_node(w.seq.taken), .Malformed}
		}
		// A header with no row is a text of its own.
		if len(w.tokens.nodes) > 1 || w.stream.known && !w.stream.headed {
			if err = table_batch_write(w); err != nil {
				return nil, err
			}
		}
		return write.out_finish(&w.out)
	}
	if !write.token_tape_done(&w.tokens) {
		return nil, write.Refused{clamp_node(w.tokens.seq.taken), .Malformed}
	}
	doc := write.token_tape_document(&w.tokens) or_return
	out: write.Out
	hint := 0 if w.sink.procedure != nil else int(min(u64(len(doc.src)) + write.ROOM_MAX, u64(max(int) / 2)))
	if e := write.out_start(&out, w.allocator, w.sink, hint); e != nil {
		return nil, e
	}
	if _, err = table(&out, &doc, w.target, w.cells, w.d, false, w.opts, w.allocator); err != nil {
		write.out_drop(&out)
		if refused, ok := err.(write.Refused); ok && w.tokens.seq.framed {
			refused.node = refused.node - 1 if refused.node > 0 else 0
			return nil, refused
		}
		return nil, err
	}
	return write.out_finish(&out)
}

// Frees every buffer `w` holds without flushing pending rows to its sink or returning text.
@(private)
table_writer_drop :: proc(w: ^Table_Writer) {
	write.token_tape_drop(&w.tokens)
	if !w.opts.grow_header {
		write.sequence_drop(&w.seq)
		table_stream_drop(&w.stream)
		if w.out.buf != nil {
			write.out_drop(&w.out)
		}
	}
	w^ = {}
}

// Writes the current batch of `w` into its output and resets the tape for the next batch.
@(private = "file", require_results)
table_batch_write :: proc(w: ^Table_Writer) -> write.Error {
	doc, derr := write.token_tape_document(&w.tokens)
	if derr != nil {
		return derr
	}
	t := Table_Write{
		out     = &w.out,
		cells   = w.cells,
		d       = w.d,
		stream  = &w.stream,
		whole   = true,
		started = w.stream.started,
		tables  = w.tables,
	}
	_, err := table_run(&t, &doc, {}, w.opts, w.opts.sort_keys && !w.stream.known, w.allocator)
	w.stream.started = t.started
	if refused, ok := err.(write.Refused); ok {
		if refused.node > 0 {
			idx := w.base + u64(refused.node - 1)
			refused.node = tape.Node_Index(min(idx, u64(max(u32))))
		}
		return refused
	}
	if err != nil {
		return err
	}
	w.base += u64(len(w.tokens.nodes) - 1)
	write.token_tape_reset(&w.tokens)
	return nil
}

@(private = "file", require_results)
stream_push_name :: proc(s: ^Table_Stream, text: string) -> runtime.Allocator_Error {
	name := strings.clone(text, s.names.allocator) or_return
	if _, err := append(&s.names, name); err != nil {
		delete(name, s.names.allocator)
		return err
	}
	return nil
}

// Starts `s` under `header`, whose keys are copied, in the order of their texts under `sort_keys`, nil for the keys of
// the first row. A repeated or non-UTF-8 key is `Bad_Option{"header"}`.
@(private = "file", require_results)
table_stream_start :: proc(s: ^Table_Stream, header: []string, sort_keys: bool, allocator: runtime.Allocator) -> (err: write.Error) {
	s^ = {known = len(header) > 0}
	s.names.allocator = allocator
	defer if err != nil {
		table_stream_drop(s)
	}
	for k in header {
		if _, ok := kernel.utf8_valid_fast(transmute([]u8)k); !ok {
			return tape.Bad_Option{"header"}
		}
	}
	if !sort_keys && len(header) > 1 {
		copied := slice.clone(header, allocator) or_return
		defer delete(copied, allocator)
		slice.sort(copied)
		for i in 1 ..< len(copied) {
			if copied[i] == copied[i - 1] {
				return tape.Bad_Option{"header"}
			}
		}
	}
	if len(header) > 0 {
		reserve(&s.names, len(header)) or_return
	}
	for k in header {
		stream_push_name(s, k) or_return
	}
	if sort_keys {
		slice.sort(s.names[:])
		for i in 1 ..< len(s.names) {
			if s.names[i] == s.names[i - 1] {
				return tape.Bad_Option{"header"}
			}
		}
	}
	return nil
}

@(private = "file")
table_stream_drop :: proc(s: ^Table_Stream) {
	for name in s.names {
		delete(name, s.names.allocator)
	}
	delete(s.names)
	s^ = {}
}

// Judges the shape of the rows of a batch as the stream's: the first batch sets it, and subsequent batches must match
// its shape and (for `.Cells`) width.
@(private, require_results)
stream_shape :: proc(t: ^Table_Write, root: tape.Node_Index, h: Header, objects: bool) -> bool {
	s := t.stream
	shape := Rows_Shape.Objects if h.node != tape.NO_NODE && objects else Rows_Shape.Scalars if h.scalars else Rows_Shape.Cells
	if s.shape == .Unset {
		s.shape, s.width = shape, h.width
	}
	if shape != s.shape {
		return table_refuse(t.w, root + 1, .Not_A_Table)
	}
	if shape == .Cells && h.width != s.width {
		return table_refuse(t.w, root + 1, .Row_Keys)
	}
	return true
}

// Keeps the keys of the first row of a stream whose header is not known, in the order they are written, as its header.
@(private, require_results)
stream_names :: proc(t: ^Table_Write, h: Header) -> bool {
	s := t.stream
	if s.known || h.node == tape.NO_NODE {
		return true
	}
	for c in 0 ..< h.width {
		k := t.keys_at[column(t, c)]
		text, ok := write.text_of(t.w, k)
		if !ok {
			if t.w.err == nil {
				return table_refuse(t.w, k, .No_Spelling)
			}
			return false
		}
		if err := stream_push_name(s, text); err != nil {
			t.w.err = err
			return false
		}
	}
	s.known = true
	if t.order != nil {
		delete(t.order, t.w.allocator)
		t.order = nil
	}
	return true
}
