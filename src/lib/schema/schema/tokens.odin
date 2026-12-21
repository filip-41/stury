// The documents the package makes (written schemas, reports, samples, witnesses), as tokens on a `write.Token_Tape`
// that any format's writer spells.
package schema

import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"

// The document of `v`, owned by the caller and freed with `tape.destroy_document`. False when `v` holds a number or
// string no token can spell, or when an allocation fails.
@(require_results)
value_document :: proc(v: rules.Value, allocator := context.allocator) -> (tape.Document, bool) {
	w: Token_Writer
	if !tw_start(&w, allocator) { return {}, false }
	if !tw_value(&w, v) { tw_drop(&w); return {}, false }
	doc, err := tw_finish(&w)
	return doc, err == nil
}

// The tokens of a document being made, keeping the first failure. Holds a `write.Token_Tape`, so it must not be copied
// after `tw_start`.
@(private)
Token_Writer :: struct {
	tt:     write.Token_Tape,
	frames: [dynamic]Value_Frame, // the stack `value_tokens` walks a value with, kept for the next value
	err:    write.Error,
}

@(private)
tw_start :: proc(w: ^Token_Writer, allocator: runtime.Allocator) -> bool {
	w.frames.allocator = allocator
	if err := write.token_tape_start(&w.tt, false, 0, allocator); err != nil { w.err = err; return false }
	return true
}

// The document of `w`'s tokens, owning its bytes. `w` is dropped either way.
@(private)
tw_finish :: proc(w: ^Token_Writer) -> (doc: tape.Document, err: write.Error) {
	if w.err == nil {
		d, derr := write.token_tape_release(&w.tt)
		if derr == nil { delete(w.frames); return d, nil }
		w.err = derr
	}
	tw_drop(w)
	return {}, w.err
}

@(private)
tw_drop :: proc(w: ^Token_Writer) {
	delete(w.frames)
	write.token_tape_drop(&w.tt)
}

@(private)
tw_take :: #force_inline proc(w: ^Token_Writer, kind: write.Token_Kind, text: string) -> write.Error {
	if w.err == nil { w.err = write.token_tape_take(&w.tt, kind, text) }
	return w.err
}

@(private) tw_open_object :: #force_inline proc(w: ^Token_Writer) { tw_take(w, .Object, "") }
@(private) tw_open_array :: #force_inline proc(w: ^Token_Writer)  { tw_take(w, .Array, "") }
@(private) tw_close :: #force_inline proc(w: ^Token_Writer)       { tw_take(w, .Close, "") }
@(private) tw_key :: #force_inline proc(w: ^Token_Writer, name: string) { tw_take(w, .Key, name) }
@(private) tw_bool :: #force_inline proc(w: ^Token_Writer, b: bool) { tw_take(w, .True if b else .False, "") }
@(private) tw_number :: #force_inline proc(w: ^Token_Writer, text: string) { tw_take(w, .Number, text) }
@(private) tw_string :: #force_inline proc(w: ^Token_Writer, s: string) { tw_take(w, .String, s) }

// A string of text the checked document or the caller chose, which may not be UTF-8: each bad byte is spelled U+FFFD.
@(private)
tw_text :: #force_inline proc(w: ^Token_Writer, s: string, allocator: runtime.Allocator) {
	if w.err != nil { return }
	if err := write.token_tape_take(&w.tt, .String, s); err != nil {
		tw_text_slow(w, s, err, allocator)
	}
}

@(private = "file", cold)
tw_text_slow :: #force_no_inline proc(w: ^Token_Writer, s: string, err: write.Error, allocator: runtime.Allocator) {
	if refusal, refused := err.(write.Refused); !refused || refusal.why != .No_Spelling { w.err = err; return }
	fixed, aerr := strings.to_valid_utf8(s, "\uFFFD", allocator)
	if aerr != nil { w.err = aerr; return }
	tw_string(w, fixed)
	delete(fixed, allocator)
}

@(private)
tw_fail :: proc(w: ^Token_Writer, err: write.Error) {
	if w.err == nil { w.err = err }
}

@(private)
tw_uint :: proc(w: ^Token_Writer, n: u64) {
	buf: [32]u8 = ---
	tw_number(w, strconv.write_uint(buf[:], n, 10))
}

@(private)
tw_int :: proc(w: ^Token_Writer, n: i64) {
	buf: [32]u8 = ---
	tw_number(w, strconv.write_int(buf[:], n, 10))
}

@(private)
tw_value :: proc(w: ^Token_Writer, v: rules.Value) -> bool {
	if w.err != nil { return false }
	#partial switch x in v {
	case nil, rules.Null: tw_take(w, .Null, ""); return w.err == nil
	case bool:            tw_bool(w, x); return w.err == nil
	case string:          tw_string(w, x); return w.err == nil
	case i64:             tw_int(w, x); return w.err == nil
	case u64:             tw_uint(w, x); return w.err == nil
	case rules.Number_Text:
		s := x.text[1:] if len(x.text) > 0 && x.text[0] == '+' else x.text
		if tape.is_json_number(transmute([]u8)s) {
			tw_number(w, s)
			return w.err == nil
		}
	case rules.Node_Ref:
		if x.doc == nil || x.node == tape.NO_NODE || uint(x.node) >= uint(len(x.doc.nodes)) {
			w.err = write.Refused{}
			return false
		}
		if err := write.tokens_of(x.doc, x.node, w, tw_take, w.frames.allocator); err != nil && w.err == nil { w.err = err }
		return w.err == nil
	}
	if err := value_tokens(v, w, tw_take, &w.frames); err != nil && w.err == nil { w.err = err }
	return w.err == nil
}

// The borrowed document of `v` on `tt`, valid until `write.token_tape_drop(tt)`.
@(private)
value_to_tape :: proc(v: rules.Value, tt: ^write.Token_Tape, allocator: runtime.Allocator) -> (tape.Document, bool) {
	if write.token_tape_start(tt, false, 0, allocator) != nil { return {}, false }
	frames: [dynamic]Value_Frame
	frames.allocator = allocator
	defer delete(frames)
	if value_tokens(v, tt, write.token_tape_take, &frames) != nil { write.token_tape_drop(tt); return {}, false }
	d, derr := write.token_tape_document(tt)
	if derr != nil { write.token_tape_drop(tt); return {}, false }
	return d, true
}

// A token's number is RFC 8259's. `rules` has already respelled the numbers of `Number_Text` and scalar values as
// decimal text, which still allows `.5`, `5.` and `01`: those are spelled again in that grammar. A `+` sign is dropped
// without rescaling, so `+1.50` stays `1.50`. Other text is refused. The numbers of a `Node_Ref` skip this and are spelled
// from the document by `write.tokens_of`.
@(private)
canonical_number :: proc(raw: string, b: ^strings.Builder) -> (string, bool) {
	s := raw[1:] if len(raw) > 0 && raw[0] == '+' else raw
	if tape.is_json_number(transmute([]u8)s) { return s, true }
	if !spell.valid_decimal_text(s) { return "", false }
	strings.builder_reset(b)
	rules.write_decimal(b, spell.decimal_parse(s))
	return strings.to_string(b^), true
}

@(private = "file")
Value_Frame :: struct { kind: enum u8 { Value, Key, Close }, val: rules.Value, key: string }

// The tokens of `v` into `sink`, walking it with `stack`, whose allocator is also that of its scratch.
@(private = "file")
value_tokens :: proc(v: rules.Value, sink: ^$S, $take: proc(sink: ^S, kind: write.Token_Kind, text: string) -> write.Error, stack: ^[dynamic]Value_Frame) -> write.Error {
	Frame :: Value_Frame
	scratch := stack.allocator
	clear(stack)
	append(stack, Frame{kind = .Value, val = v}) or_return
	num_b := strings.builder_make(scratch)
	defer strings.builder_destroy(&num_b)
	buf: [128]u8 = ---

	for len(stack^) > 0 {
		fr := pop(stack)
		switch fr.kind {
		case .Close: take(sink, .Close, "") or_return; continue
		case .Key:   take(sink, .Key, fr.key) or_return; continue
		case .Value:
		}
		if nr, is_ref := fr.val.(rules.Node_Ref); is_ref {
			if nr.doc == nil || nr.node == tape.NO_NODE || uint(nr.node) >= uint(len(nr.doc.nodes)) { return write.Refused{} }
			write.tokens_of(nr.doc, nr.node, sink, take, scratch) or_return
			continue
		}
		switch rules.value_kind(fr.val) {
		case .Null:  take(sink, .Null, "") or_return
		case .True:  take(sink, .True, "") or_return
		case .False: take(sink, .False, "") or_return
		case .Number:
			raw_txt, owned, nok := rules.value_number_text(fr.val, buf[:], scratch)
			if !nok { return write.Refused{} }
			txt, cok := canonical_number(raw_txt, &num_b)
			if !cok {
				if owned { delete(raw_txt, scratch) }
				return write.Refused{}
			}
			terr := take(sink, .Number, txt)
			if owned { delete(raw_txt, scratch) }
			if terr != nil { return terr }
		case .String:
			txt, owned, sok := rules.value_string(fr.val, buf[:], scratch)
			if !sok { return write.Refused{} }
			terr := take(sink, .String, txt)
			if owned { delete(txt, scratch) }
			if terr != nil { return terr }
		case .Bytes:
			raw, owned, bok := rules.value_bytes(fr.val, buf[:], scratch)
			if !bok { return write.Refused{} }
			defer if owned { delete(raw, scratch) }
			room, rok := spell.base64_room(len(raw))
			if !rok { return write.Refused{} }
			enc_buf, eerr := make([]u8, room, scratch)
			if eerr != nil || len(enc_buf) < room { return .Out_Of_Memory }
			defer delete(enc_buf, scratch)
			enc := string(spell.base64_encode(enc_buf, raw))
			take(sink, .String, enc) or_return
		case .Array:
			take(sink, .Array, "") or_return
			append(stack, Frame{kind = .Close}) or_return
			if av, is_arr := fr.val.([]rules.Value); is_arr {
				for i := len(av) - 1; i >= 0; i -= 1 {
					append(stack, Frame{kind = .Value, val = av[i]}) or_return
				}
			}
		case .Object:
			take(sink, .Object, "") or_return
			append(stack, Frame{kind = .Close}) or_return
			if ov, is_obj := fr.val.([]rules.Member_Value); is_obj {
				for i := len(ov) - 1; i >= 0; i -= 1 {
					append(stack, Frame{kind = .Value, val = ov[i].value}, Frame{kind = .Key, key = ov[i].key}) or_return
				}
			}
		}
	}
	return nil
}
