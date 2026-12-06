package dsv

import "base:runtime"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// The token writer and record writer: a caller writes the rows of a delimited text as values, one token at a time or a
// record's value at a time. The rows are written in batches as they come, under a header that is `opts.header` or the
// first row's keys, so a row that lacks a key has an empty cell and a row with a key the header lacks is
// `Refused{.Row_Keys}`, and the memory held is a batch. Under `opts.grow_header` every row is held and written at
// `writer_end` under a header of every key in first-seen order. A table of objects is the root array of them, or under
// `opts.framing` of `.Lines` each root value is a row. A refusal of a row names its token, counting each token but a
// close from 0, and comes from the token that fills a batch or from `writer_end`. A refusal of `token` and of an
// unfinished text counts every token from 0, closes too.

// A text being written token by token. It points into itself, so it is not copied once `writer_start` returns.
Writer :: struct {
	tw: Table_Writer,
}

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

// Starts `w` to write a text of `spec` under `opts` into `sink`, or into a buffer from `allocator` when `sink` has no
// procedure, which `writer_end` returns. `opts.framing` is `.None` for the tokens of one array of rows, or `.Lines`
// for any number of root values, each a row. `.Seq` is `Bad_Option{"framing"}`. `opts.header` names the keys of the
// rows' header, which a first row's keys are when empty, and `Bad_Option{"header"}` under `opts.grow_header` or when a
// key repeats.
@(require_results)
writer_start :: proc(wr: ^Writer, spec := Spec.Csv, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	cells, d, _, rerr := resolve_options(spec, opts, nil)
	if rerr != nil {
		return rerr
	}
	if oerr := check_stream_write_opts(opts); oerr != nil {
		return oerr
	}
	w := &wr.tw
	framed := opts.framing == .Lines
	streaming := !opts.grow_header
	w^ = {target = &FORMATS[spec], cells = cells, d = d, opts = opts, sink = sink, allocator = allocator}
	w.opts.framing = .None
	if streaming {
		init_cell_tables(&w.tables, cells, d)
		if e := table_stream_start(&w.stream, opts.header, opts.sort_keys, allocator); e != nil {
			writer_drop(wr)
			return e
		}
		if e := write.out_start(&w.out, allocator, sink, 0); e != nil {
			writer_drop(wr)
			return e
		}
		write.sequence_start(&w.seq, framed, 0, allocator)
	}
	if e := write.token_tape_start(&w.tokens, framed || streaming, 0, allocator); e != nil {
		writer_drop(wr)
		return e
	}
	return nil
}

// Writes `kind` with its `text`, as `json.token` takes them. A token the sequence cannot take here is
// `Refused{index, .Malformed}`, and a text with no spelling `Refused{index, .No_Spelling}`; neither is taken, and the
// writer takes the next token.
@(require_results)
token :: proc(wr: ^Writer, kind: Token_Kind, text := "") -> Write_Error {
	w := &wr.tw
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

// Writes value `node` of `doc`, a document of any format, as a row, or under no framing the tokens of that value: the
// records a read hands on, one at a time, with the tokens of `token` as their route.
@(require_results)
put :: proc(w: ^Writer, doc: ^tape.Document, node := tape.ROOT) -> Write_Error {
	return write.tokens_of(doc, node, w, token, w.tw.allocator)
}

// Ends the text and writes it. The bytes of a buffer writer are returned, which the caller owns and frees with its
// allocator, and a sink writer returns none. A text that is no whole sequence is `Refused{index, .Malformed}`, and a
// row with no delimited spelling is refused as `write` refuses it. `w` is not used again.
@(require_results)
writer_end :: proc(wr: ^Writer) -> (text: []u8, err: Write_Error) {
	w := &wr.tw
	defer writer_drop(wr)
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

// Aborts `w` and frees its buffers without flushing pending rows or returning text. `w` is not used again.
writer_drop :: proc(wr: ^Writer) {
	w := &wr.tw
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

// Reports whether `w` has already emitted its header line (at least one streaming batch has been written).
@(require_results)
writer_headed :: proc "contextless" (w: ^Writer) -> bool {
	return w.tw.stream.headed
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
		write.drain(&w.out)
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
// its shape.
@(private, require_results)
stream_shape :: proc(t: ^Table_Write, root: tape.Node_Index, h: Header, objects: bool) -> bool {
	s := t.stream
	shape := Rows_Shape.Objects if h.node != tape.NO_NODE && objects else Rows_Shape.Scalars if h.scalars else Rows_Shape.Cells
	if s.shape == .Unset {
		s.shape = shape
	}
	if shape != s.shape {
		return table_refuse(t.w, root + 1, .Not_A_Table)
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
