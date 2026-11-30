package json

import "core:io"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// The token writer: a caller writes a JSON, JSONC or JSON5 text one token at a time, with the options and spelling of
// `write`. `write.Sequence` judges the order, so a malformed sequence is refused where it is written.

// A text being written token by token. It points into itself, so it is not copied once `writer_start` returns.
Writer :: struct {
	out:  write.Out,
	seq:  write.Sequence,
	opts: Write_Options,
}

// Starts `w` to write a text of `spec` under `opts` into `sink`, or into a buffer from `allocator` when `sink` has no
// procedure, which `writer_end` returns. `opts.framing` makes each root value a record and lets there be any number of
// them. `opts.node`, `opts.sort_keys` and `opts.format` have no meaning for tokens, and `opts.format` is
// `Bad_Option{"format"}`.
@(require_results)
writer_start :: proc(w: ^Writer, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	if err := check_write_opts(opts); err != nil {
		return err
	}
	w^ = {opts = opts}
	write.sequence_start(&w.seq, opts.framing != .None, 0, allocator)
	if e := write.out_start(&w.out, allocator, sink, 0); e != nil {
		write.sequence_drop(&w.seq)
		return e
	}
	return nil
}

// Writes `kind` with its `text`: the decoded text of a `.Key` or `.String`, which must be UTF-8, and the decimal text
// of a `.Number`, which must be a JSON number. The other kinds take none. A token the sequence cannot take here is
// `Refused{index, .Malformed}`, and a text with no JSON spelling `Refused{index, .No_Spelling}`; neither writes a
// byte, and the writer takes the next token. A refused allocation or a failed sink ends the writer.
@(require_results)
token :: proc(w: ^Writer, kind: write.Token_Kind, text := "") -> Write_Error {
	if w.out.err != nil {
		return w.out.err
	}
	out := &w.out
	pretty := !write.compact(w.opts)
	fill := u64(0x0909_0909_0909_0909) if w.opts.tab else u64(0x2020_2020_2020_2020)
	width := 1 if w.opts.tab else int(w.opts.indent)

	if kind == .Key || kind == .String {
		return token_string(w, kind, text, pretty, fill, width)
	}
	if kind == .Number && !tape.is_json_number(transmute([]u8)text) {
		return write.Refused{tape.Node_Index(w.seq.taken), .No_Spelling}
	}
	p, err := write.sequence_take(&w.seq, kind)
	if err != nil {
		return err
	}
	switch kind {
	case .Close:
		if pretty && !p.empty {
			write.line_indent(out, width, fill, p.depth)
		}
		write.put_byte(out, '}' if p.object else ']')
	case .Object, .Array, .Number, .True, .False, .Null:
		if p.root && w.opts.framing == .Seq {
			write.put_byte(out, RECORD_SEPARATOR)
		}
		if !p.root && !p.value {
			if !p.first {
				write.put_byte(out, ',')
			}
			if pretty {
				write.line_indent(out, width, fill, p.depth)
			}
		}
		switch kind {
		case .Object: write.put_byte(out, '{')
		case .Array:  write.put_byte(out, '[')
		case .Number: write.put(out, transmute([]u8)text)
		case .True:   write.put(out, transmute([]u8)string("true"))
		case .False:  write.put(out, transmute([]u8)string("false"))
		case .Null:   write.put(out, transmute([]u8)string("null"))
		case .Key, .String, .Close:
		}
	case .Key, .String:
	}
	if w.opts.framing != .None && w.seq.depth == 0 {
		write.put_byte(out, '\n')
	}
	return w.out.err
}

@(private = "file")
token_string_prefix :: #force_inline proc(out: ^write.Out, kind: write.Token_Kind, p: write.Place, framing: Record_Framing, pretty: bool, fill: u64, width: int) {
	if kind == .Key {
		if !p.first {
			write.put_byte(out, ',')
		}
		if pretty {
			write.line_indent(out, width, fill, p.depth)
		}
		return
	}
	if p.root && framing == .Seq {
		write.put_byte(out, RECORD_SEPARATOR)
	}
	if !p.root && !p.value {
		if !p.first {
			write.put_byte(out, ',')
		}
		if pretty {
			write.line_indent(out, width, fill, p.depth)
		}
	}
}

@(private = "file")
token_string_suffix :: #force_inline proc(w: ^Writer, kind: write.Token_Kind, pretty: bool) {
	out := &w.out
	if kind == .Key {
		write.put_byte(out, ':')
		if pretty {
			write.put_byte(out, ' ')
		}
	} else if w.opts.framing != .None && w.seq.depth == 0 {
		write.put_byte(out, '\n')
	}
}

// Single-pass UTF-8 validate + write for `.Key` and `.String` tokens, leaving both `w.out` and `w.seq` unchanged on error.
@(private = "file", require_results)
token_string :: proc(w: ^Writer, kind: write.Token_Kind, text: string, pretty: bool, fill: u64, width: int) -> Write_Error {
	out := &w.out
	tmp: [64]u8 = ---
	if wrote := fast_put_string_inline(&tmp[0], text); wrote > 0 {
		p, err := write.sequence_take(&w.seq, kind)
		if err != nil {
			return err
		}
		token_string_prefix(out, kind, p, w.opts.framing, pretty, fill, width)
		write.put(out, tmp[:wrote])
		token_string_suffix(w, kind, pretty)
		return w.out.err
	}

	d := w.seq.depth
	indent_room := (1 + d * width) if pretty else 0
	avail := out.size - out.cursor - indent_room - 64
	if out.sink.procedure == nil || (avail > 0 && len(text) <= avail / 6) {
		saved_taken := w.seq.taken
		saved_has_root := w.seq.has_root
		saved_level: u8
		if d > 0 {
			saved_level = ([^]u8)(w.seq.levels)[d - 1]
		}
		saved_cursor := out.cursor
		p, err := write.sequence_take(&w.seq, kind)
		if err != nil {
			if _, ok := kernel.utf8_valid_fast(transmute([]u8)text); !ok {
				return write.Refused{tape.Node_Index(saved_taken), .No_Spelling}
			}
			return err
		}
		token_string_prefix(out, kind, p, w.opts.framing, pretty, fill, width)
		ok := put_string_long_fast(out, text, true, true) if w.opts.ascii else put_string_long_fast(out, text, false, true)
		if !ok {
			out.cursor = saved_cursor
			w.seq.taken = saved_taken
			w.seq.has_root = saved_has_root
			if d > 0 {
				([^]u8)(w.seq.levels)[d - 1] = saved_level
			}
			return write.Refused{tape.Node_Index(saved_taken), .No_Spelling}
		}
		token_string_suffix(w, kind, pretty)
		return w.out.err
	}

	if _, ok := kernel.utf8_valid_fast(transmute([]u8)text); !ok {
		return write.Refused{tape.Node_Index(w.seq.taken), .No_Spelling}
	}
	p, err := write.sequence_take(&w.seq, kind)
	if err != nil {
		return err
	}
	token_string_prefix(out, kind, p, w.opts.framing, pretty, fill, width)
	if w.opts.ascii {
		_ = put_string_long_fast(out, text, true, false)
	} else {
		_ = put_string_long_fast(out, text, false, false)
	}
	token_string_suffix(w, kind, pretty)
	return w.out.err
}

// Writes value `node` of `doc`, a document of any format, as tokens into `w`, as `dsv.put` writes a record.
@(require_results)
put :: proc(w: ^Writer, doc: ^tape.Document, node := tape.ROOT) -> Write_Error {
	return write.tokens_of(doc, node, w, token, w.seq.allocator)
}

// Ends the text. The bytes of a buffer writer are returned, which the caller owns and frees with its allocator, and a
// sink writer returns none. A text that is no whole sequence, a container open or no root value, is
// `Refused{index, .Malformed}`, which leaves no text, though a sink holds what it was given. `w` is not used again.
@(require_results)
writer_end :: proc(w: ^Writer) -> (text: []u8, err: Write_Error) {
	whole := write.sequence_done(&w.seq)
	taken := w.seq.taken
	write.sequence_drop(&w.seq)
	if !whole {
		write.out_drop(&w.out)
		return nil, write.Refused{tape.Node_Index(taken), .Malformed}
	}
	return write.out_finish(&w.out)
}

// Aborts `w` and frees its buffers without flushing or returning text. `w` is not used again.
writer_drop :: proc(w: ^Writer) {
	write.sequence_drop(&w.seq)
	write.out_drop(&w.out)
	w^ = {}
}
