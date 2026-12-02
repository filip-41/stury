package msgpack

import "base:runtime"
import "core:io"
import "core:math"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Streaming token writer for MessagePack over `ops_write.Tape_Writer` (`Token_Tape`), adding MessagePack-specific
// `bytes()`, `ext()`, `timestamp()`, `"datetime"` tag staging, and `NaN`/`Inf` number tokens.

Writer :: struct {
	tw:         ops_write.Tape_Writer,
	pending_dt: bool, // `"datetime"` tag staged for the next `.String` token
}

// Starts `w` to write a MessagePack item of `spec` into `sink` (or buffer when `sink` has no procedure).
@(require_results)
writer_start :: proc(w: ^Writer, spec := Spec.Msgpack, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	check_write_opts(u8(spec), opts) or_return
	w.pending_dt = false
	return ops_write.tape_writer_start(&w.tw, u8(spec), opts, sink, allocator, write_out)
}

// Stages a semantic tag (such as `"datetime"`) before a matching scalar token, clearing prior incompatible tags.
@(require_results)
tag :: proc(w: ^Writer, name: string) -> Write_Error {
	w.pending_dt = name == "datetime" || name == "!!timestamp"
	return nil
}

// Writes the value at `node` of `doc` as tokens into `w`.
@(require_results)
put :: proc(w: ^Writer, doc: ^tape.Document, node := tape.ROOT) -> Write_Error {
	return ops_write.tokens_of(doc, node, w, token, w.tw.allocator, tag)
}

// Writes one token into `w`. Refuses invalid sequence transitions as `.Malformed` and unspellable values as `.No_Spelling`.
@(require_results)
token :: proc(w: ^Writer, kind: Token_Kind, text := "") -> Write_Error {
	t := &w.tw.tokens
	if kind == .Close {
		w.pending_dt = false
		return ops_write.token_tape_take(t, .Close, "")
	}
	if kind == .String && w.pending_dt {
		index := tape.Node_Index(t.seq.taken)
		if _, ok := kernel.utf8_valid_fast(transmute([]u8)text); !ok {
			return ops_write.Refused{index, .No_Spelling}
		}
		sec, nsec, ok := spell.date_time_utc(text)
		if !ok {
			return ops_write.Refused{index, .No_Spelling}
		}
		return timestamp(w, sec, nsec)
	}
	if kind == .Number {
		num, ok := parse_token_number(text)
		if !ok {
			return ops_write.Refused{tape.Node_Index(t.seq.taken), .No_Spelling}
		}
		lo := len(t.texts)
		put_compact_number_bytes(&t.texts, num) or_return
		if err := ops_write.token_tape_take(t, .Null, ""); err != nil {
			(^runtime.Raw_Dynamic_Array)(&t.texts).len = lo
			return err
		}
		w.pending_dt = false
		node := &t.nodes[len(t.nodes) - 1]
		node.kind = .Number
		node.lo = u64(lo)
		node.n = u32(len(t.texts) - lo)
		node.spelling = NUMBER_FLOAT if num.kind == .Float else NUMBER_INT
		return nil
	}
	if (kind == .Key || kind == .String) && u64(len(text)) > u64(max(u32)) {
		return ops_write.Refused{tape.Node_Index(t.seq.taken), .No_Spelling}
	}
	ops_write.token_tape_take(t, kind, text) or_return
	w.pending_dt = false
	return nil
}

// Writes a binary payload (`bin 8/16/32`) at the next value or key position.
@(require_results)
bytes :: proc(w: ^Writer, payload: []u8) -> Write_Error {
	t := &w.tw.tokens
	if u64(len(payload)) > u64(max(u32)) {
		return ops_write.Refused{tape.Node_Index(t.seq.taken), .No_Spelling}
	}
	lo := len(t.texts)
	append(&t.texts, ..payload) or_return
	err := ops_write.token_tape_take(t, .Key, "")
	if ref, is_ref := err.(ops_write.Refused); is_ref && ref.why == .Malformed {
		err = ops_write.token_tape_take(t, .Null, "")
	}
	if err != nil {
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = lo
		return err
	}
	w.pending_dt = false
	node := &t.nodes[len(t.nodes) - 1]
	node.kind = .Bytes
	node.lo = u64(lo)
	node.n = u32(len(payload))
	node.spelling = tape.SPELLING_DECODE if node.role == .Key else 0
	return nil
}

// Writes a MessagePack `ext` item (`type` in `-128..127`) at the next value position.
@(require_results)
ext :: proc(w: ^Writer, ext_type: i8, payload: []u8) -> Write_Error {
	index := tape.Node_Index(w.tw.tokens.seq.taken)
	if u64(len(payload)) > u64(max(u32)) {
		return ops_write.Refused{index, .No_Spelling}
	}
	if ext_type == -1 {
		if _, _, ok := timestamp_decode(payload); !ok {
			return ops_write.Refused{index, .No_Spelling}
		}
	}
	buf: [6]u8 = ---
	hk := encode_ext_head(&buf[0], ext_type, u32(len(payload)))
	return push_ext_node(w, ext_type, buf[:hk], payload)
}

// Writes a MessagePack Timestamp (`ext -1`) encoded in shortest 32/64/96-bit form.
@(require_results)
timestamp :: proc(w: ^Writer, sec: i64, nsec: u32 = 0) -> Write_Error {
	if nsec > 999_999_999 {
		return ops_write.Refused{tape.Node_Index(w.tw.tokens.seq.taken), .No_Spelling}
	}
	buf: [15]u8 = ---
	total, head_len := encode_timestamp(&buf[0], sec, nsec)
	return push_ext_node(w, -1, buf[:head_len], buf[head_len:total])
}

// Finishes `w`, returning the encoded MessagePack buffer (or nil for a sink writer).
@(require_results)
writer_end :: proc(w: ^Writer) -> (item: []u8, err: Write_Error) {
	defer writer_drop(w)
	if !ops_write.token_tape_done(&w.tw.tokens) {
		return nil, ops_write.Refused{tape.Node_Index(w.tw.tokens.seq.taken), .Malformed}
	}
	doc := ops_write.token_tape_document(&w.tw.tokens) or_return
	doc.format = as(Spec(w.tw.spec))
	doc.flags += {.Dates}
	mark_dates(&doc)
	if w.tw.sink.procedure != nil {
		_, err = write_to(w.tw.sink, &doc, Spec(w.tw.spec), w.tw.opts, w.tw.allocator)
		return nil, err
	}
	item, _, err = write(&doc, Spec(w.tw.spec), w.tw.opts, w.tw.allocator)
	return item, err
}

// Frees all buffers owned by `w` without producing output.
writer_drop :: proc(w: ^Writer) {
	ops_write.tape_writer_drop(&w.tw)
	w.pending_dt = false
}

@(private = "file", require_results)
push_ext_node :: proc(w: ^Writer, ext_type: i8, head, payload: []u8) -> Write_Error {
	t := &w.tw.tokens
	saved_texts, saved_facts := len(t.texts), len(t.facts)
	head_lo := u64(saved_texts)
	if _, err := append(&t.texts, ..head); err != nil {
		return err
	}
	pay_lo := u64(len(t.texts))
	if _, err := append(&t.texts, ..payload); err != nil {
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = saved_texts
		return err
	}
	node_idx := tape.Node_Index(len(t.nodes))
	val_at, marks := tape.tag_number_marks({u64(i64(ext_type)), .Int})
	if _, err := append(&t.facts, tape.Fact{lo = head_lo, n = u32(len(head)), node = node_idx, value_at = val_at, kind = .Tag_Number, marks = marks}); err != nil {
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = saved_texts
		return err
	}
	if err := ops_write.token_tape_take(t, .Null, ""); err != nil {
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = saved_texts
		(^runtime.Raw_Dynamic_Array)(&t.facts).len = saved_facts
		return err
	}
	w.pending_dt = false
	t.present += {.Tag_Number}
	node := &t.nodes[node_idx]
	node.lo = pay_lo
	node.n = u32(len(payload))
	node.kind = .String if ext_type == -1 else .Bytes
	node.spelling = tape.SPELLING_DECODE | tape.SPELLING_LAX | tape.date_bits(.Datetime) if ext_type == -1 else STR_EXT
	return nil
}

// Parses a token `.Number` string into a `spell.Number`, allowing `"NaN"`, `"Inf"`, `"+Inf"`, `"-Inf"`
// alongside finite JSON numbers within 64-bit integer or IEEE binary64 range.
@(private)
parse_token_number :: proc "contextless" (text: string) -> (spell.Number, bool) {
	switch text {
	case "NaN":
		return {transmute(u64)math.nan_f64(), .Float}, true
	case "Inf", "+Inf":
		return {transmute(u64)math.inf_f64(1), .Float}, true
	case "-Inf":
		return {transmute(u64)math.inf_f64(-1), .Float}, true
	}
	if !tape.is_json_number(transmute([]u8)text) {
		return {}, false
	}
	num, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text)))
	if !ok || num.kind == .Wide {
		return {}, false
	}
	if num.kind == .Float {
		f := transmute(f64)num.bits
		if math.is_nan(f) || math.is_inf(f) {
			return {}, false
		}
	}
	return num, true
}

@(private)
append_ext_head_bytes :: proc(dst: ^[dynamic]u8, ext_type: i8, n: u32) -> runtime.Allocator_Error {
	buf: [6]u8 = ---
	k := encode_ext_head(&buf[0], ext_type, n)
	_, err := append(dst, ..buf[:k])
	return err
}

@(private)
put_compact_number_bytes :: proc(dst: ^[dynamic]u8, n: spell.Number) -> runtime.Allocator_Error {
	buf: [9]u8 = ---
	k: int
	#partial switch n.kind {
	case .Int:   k = encode_i64(&buf[0], i64(n.bits))
	case .Uint:  k = encode_u64(&buf[0], n.bits)
	case .Float: k = encode_float_bits(&buf[0], n.bits)
	case:        return nil
	}
	_, err := append(dst, ..buf[:k])
	return err
}
