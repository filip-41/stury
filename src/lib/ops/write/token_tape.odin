package write

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/docbuf"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Buffered token tape (`Token_Tape`) and whole-document token writer (`Tape_Writer`) for targets whose layout needs a
// complete `tape.Document` (TOML, XML, HTML, YAML, grow-header DSV).

@(private = "file")
OPEN_INLINE :: 16
#assert(OPEN_INLINE > 0, "the stack doubles as it grows")

@(private = "file")
Open_Container :: struct {
	at:       tape.Node_Index,
	children: u32,
}

#assert(size_of(Open_Container) == 8)

// Self-referential (`open` and `seq` point into inline buffers), so must not be copied after `token_tape_start`.
Token_Tape :: struct {
	seq:         Sequence,
	nodes:       [dynamic]tape.Node,
	texts:       [dynamic]u8,
	counts:      [dynamic]tape.Child_Count,
	facts:       [dynamic]tape.Fact,
	present:     tape.Facts,
	open:        [^]Open_Container,
	open_depth:  int,
	open_held:   int,
	open_inline:     [OPEN_INLINE]Open_Container,
	ext:             ^tape.Doc_Ext, // the numbers of the `.Wide` tag numbers, made by `token_tape_document`
	allow_nonfinite: bool,
	// Workbook-extra flags absorbed from source documents (`token_tape_absorb_flags`), carried
	// into the built document so a spreadsheet write still reports formulas/merges/styles/hidden
	// dropped when the tokens passed through this tape. Empty for ordinary token streams.
	flags:           tape.Doc_Flags,
}

// Starts `t`; under `framed`, accepts any number of root values wrapped in a synthetic root array.
@(require_results)
token_tape_start :: proc(t: ^Token_Tape, framed: bool, max_depth: int, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	t^ = {}
	if allocator.procedure == nil {
		return .Out_Of_Memory
	}
	t.nodes.allocator, t.texts.allocator, t.counts.allocator, t.facts.allocator = allocator, allocator, allocator, allocator
	t.open, t.open_held = &t.open_inline[0], OPEN_INLINE
	sequence_start(&t.seq, framed, max_depth, allocator)
	if framed {
		if err := docbuf.grow_for(&t.nodes, 1); err != nil {
			token_tape_drop(t)
			return err
		}
		append(&t.nodes, tape.Node{kind = .Array, role = .Value})
		t.open[0] = Open_Container{at = 0}
		t.open_depth = 1
	}
	return nil
}

// Frees `t` and invalidates any `Document` returned by `token_tape_document`.
token_tape_drop :: proc(t: ^Token_Tape) {
	a := t.seq.allocator
	sequence_drop(&t.seq)
	hook.free_stack(t.open, t.open_held, OPEN_INLINE, a)
	delete(t.nodes)
	delete(t.texts)
	delete(t.counts)
	delete(t.facts)
	free(t.ext, a)
	t^ = {}
}

// Validates `text`, advances `seq`, and appends to `t` (unless `skip_root && place.root`), rolling back `seq` on OOM when `ROLLBACK` is true.
@(require_results)
token_tape_take_under :: #force_inline proc(t: ^Token_Tape, seq: ^Sequence, kind: Token_Kind, text: string, skip_root: bool, $ROLLBACK: bool) -> (place: Place, err: Error) {
	spelling, ok := token_text_ok(kind, text, t.allow_nonfinite)
	if !ok {
		return {}, Refused{tape.Node_Index(min(u64(max(seq.taken, 0)), u64(max(u32)))), .No_Spelling}
	}
	when ROLLBACK {
		mark := sequence_mark(seq)
	}
	place, err = sequence_take(seq, kind)
	if err != nil {
		return {}, err
	}
	if skip_root && place.root {
		return place, nil
	}
	if err = token_tape_push(t, kind, text, spelling, !place.value); err != nil {
		when ROLLBACK {
			sequence_undo(seq, mark)
		}
		return {}, err
	}
	return place, nil
}

// Validates `text`, advances `t.seq`, and appends the token to `t`; leaves `t` unchanged on any error.
@(require_results)
token_tape_take :: proc(t: ^Token_Tape, kind: Token_Kind, text: string) -> Error {
	_, err := token_tape_take_under(t, &t.seq, kind, text, false, true)
	return err
}

// Appends a raw binary `.Bytes` value node directly to `t` without UTF-8 validation or base64 encoding.
@(require_results)
token_tape_bytes :: proc(t: ^Token_Tape, data: []u8) -> Error {
	mark := sequence_mark(&t.seq)
	place, err := sequence_take(&t.seq, .String)
	if err != nil {
		return err
	}
	if err = token_tape_push_bytes(t, data, !place.value); err != nil {
		sequence_undo(&t.seq, mark)
		return err
	}
	return nil
}

@(private = "file", require_results)
token_tape_push_bytes :: proc(t: ^Token_Tape, data: []u8, counts_child: bool) -> Error {
	when size_of(int) > size_of(u32) {
		if len(t.nodes) >= int(tape.NO_NODE) - 1 || len(data) > int(max(u32)) {
			return .Out_Of_Memory
		}
	}
	texts_len := len(t.texts)
	if len(data) > max(int) - texts_len {
		return .Out_Of_Memory
	}
	if len(data) > 0 {
		if cap(t.texts) - texts_len < len(data) {
			docbuf.grow_for(&t.texts, len(data)) or_return
		}
		intrinsics.mem_copy_non_overlapping(raw_data(t.texts)[texts_len:], raw_data(data), len(data))
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = texts_len + len(data)
	}
	nodes_len := len(t.nodes)
	if nodes_len == cap(t.nodes) {
		if err := docbuf.grow_for(&t.nodes, 1); err != nil {
			(^runtime.Raw_Dynamic_Array)(&t.texts).len = texts_len
			return err
		}
	}
	raw_data(t.nodes)[nodes_len] = tape.Node{kind = .Bytes, role = .Value, lo = u64(texts_len), n = u32(len(data))}
	(^runtime.Raw_Dynamic_Array)(&t.nodes).len = nodes_len + 1
	parent := t.open_depth - 1
	if parent >= 0 && counts_child {
		t.open[parent].children += 1
	}
	return nil
}

@(private = "file", rodata)
TOKEN_KIND := [Token_Kind]tape.Kind {
	.Object = .Object,
	.Array  = .Array,
	.Key    = .String,
	.String = .String,
	.Number = .Number,
	.True   = .True,
	.False  = .False,
	.Null   = .Null,
	.Close  = .End,
}

// Stores `text` as a fact of kind `kind` on the next token `t` takes: a comment's or a tag's text, or a tag number's
// decimal digits. A kind with no span, or a tag number that is no integer, is refused with `Bad_Option{"fact"}`.
@(require_results)
token_tape_fact :: proc(t: ^Token_Tape, kind: tape.Fact_Kind, text: string) -> Error {
	if kind > max(tape.Fact_Kind) {
		return tape.Bad_Option{"fact"}
	}
	when size_of(int) > size_of(u32) {
		if len(t.nodes) >= int(tape.NO_NODE) - 1 || len(text) > int(max(u32)) {
			return .Out_Of_Memory
		}
	}
	texts_len := len(t.texts)
	if len(text) > max(int) - texts_len {
		return .Out_Of_Memory
	}
	f := tape.Fact{lo = u64(texts_len), node = tape.Node_Index(len(t.nodes)), n = u32(len(text)), kind = kind}
	switch kind {
	case .Style, .Template_Syntax, .Name, .Namespace, .Content, .Absent, .Attribute, .Hidden, .Table, .Defined_Name, .Auto_Filter:
		return tape.Bad_Option{"fact"}
	case .Tag_Number:
		num, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text)))
		if !ok || (num.kind != .Int && num.kind != .Uint) {
			return tape.Bad_Option{"fact"}
		}
		f.value_at, f.marks = tape.tag_number_marks(num)
	case .Comment, .Comment_Inline, .Comment_Foot, .Tag, .Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive, .Formula, .Merge, .Link:
	}
	if len(text) > 0 {
		if cap(t.texts) - texts_len < len(text) {
			docbuf.grow_for(&t.texts, len(text)) or_return
		}
		append(&t.texts, text)
	}
	if len(t.facts) == cap(t.facts) {
		if err := docbuf.grow_for(&t.facts, 1); err != nil {
			(^runtime.Raw_Dynamic_Array)(&t.texts).len = texts_len
			return err
		}
	}
	append(&t.facts, f)
	t.present += {kind}
	return nil
}

@(private = "file", require_results)
token_tape_push :: #force_inline proc(t: ^Token_Tape, kind: Token_Kind, text: string, spelling: u16, counts_child: bool) -> Error {
	if kind == .Close {
		closed := t.open[t.open_depth - 1]
		docbuf.close_container(t.nodes[:], &t.counts, closed.at, closed.children, preserve_flags = false) or_return
		t.open_depth -= 1
		return nil
	}
	when size_of(int) > size_of(u32) {
		if len(t.nodes) >= int(tape.NO_NODE) - 1 {
			return .Out_Of_Memory
		}
	}
	texts_len := len(t.texts)
	node := tape.Node{kind = TOKEN_KIND[kind], role = .Key if kind == .Key else .Value, spelling = spelling, lo = u64(texts_len)}
	if kind == .Key || kind == .String || kind == .Number {
		when size_of(int) > size_of(u32) {
			if len(text) > int(max(u32)) {
				return .Out_Of_Memory
			}
		}
		if len(text) > max(int) - texts_len {
			return .Out_Of_Memory
		}
		node.n = u32(len(text))
		if intrinsics.expect(cap(t.texts) - texts_len < len(text), false) {
			docbuf.grow_for(&t.texts, len(text)) or_return
		}
		if uint(len(text)) <= 16 {
			intrinsics.mem_copy_non_overlapping(raw_data(t.texts)[texts_len:], raw_data(text), len(text))
		} else {
			kernel.copy_short(raw_data(t.texts)[texts_len:], raw_data(text), len(text))
		}
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = texts_len + len(text)
	}
	nodes_len := len(t.nodes)
	if intrinsics.expect(nodes_len == cap(t.nodes), false) {
		if err := docbuf.grow_for(&t.nodes, 1); err != nil {
			(^runtime.Raw_Dynamic_Array)(&t.texts).len = texts_len
			return err
		}
	}
	raw_data(t.nodes)[nodes_len] = node
	(^runtime.Raw_Dynamic_Array)(&t.nodes).len = nodes_len + 1
	opens := kind == .Object || kind == .Array
	if opens {
		if intrinsics.expect(t.open_depth == t.open_held, false) {
			if aerr := hook.grow_stack(&t.open, &t.open_held, OPEN_INLINE, t.nodes.allocator); aerr != nil {
				(^runtime.Raw_Dynamic_Array)(&t.nodes).len = nodes_len
				return aerr
			}
		}
		t.open[t.open_depth] = Open_Container{at = tape.Node_Index(nodes_len)}
		t.open_depth += 1
	}
	// A member counts at its key, an element at its value (`!place.value`).
	parent := t.open_depth - (2 if opens else 1)
	if parent >= 0 && counts_child {
		t.open[parent].children += 1
	}
	return nil
}

@(private = "file", require_results)
token_text_ok :: #force_inline proc "contextless" (kind: Token_Kind, text: string, allow_nonfinite := false) -> (spelling: u16, ok: bool) {
	if kind == .Key || kind == .String {
		valid, ascii := kernel.utf8_valid(transmute([]u8)text)
		return tape.SPELLING_ASCII if ascii else 0, valid
	}
	if kind != .Number {
		return 0, true
	}
	if intrinsics.expect(allow_nonfinite, false) && is_nonfinite_text(text) {
		return 0, true
	}
	return tape.scan_json_number(transmute([]u8)text, true)
}

@(private = "file", cold, require_results)
is_nonfinite_text :: #force_no_inline proc "contextless" (text: string) -> bool {
	switch text {
	case "NaN", "Inf", "+Inf", "-Inf", "Infinity", "+Infinity", "-Infinity":
		return true
	}
	return false
}

// Absorbs the workbook-extra flags of a source document into `t` (spreadsheet formulas, merged
// cells, styled cells, hidden content, tables, defined names, auto-filters), so
// `token_tape_document` preserves them and a later spreadsheet write reports those extras as
// dropped instead of losing the warning in the tape.
token_tape_absorb_flags :: proc(t: ^Token_Tape, flags: tape.Doc_Flags) {
	t.flags += flags & {.Formulas, .Merged_Cells, .Styled_Cells, .Hidden_Content, .Tables, .Defined_Names, .Auto_Filter}
}

// Resets a framed `t` for reuse, retaining its backing capacity. Precondition: `t.seq.framed && cap(t.nodes) >= 1`.
token_tape_reset :: proc(t: ^Token_Tape) {
	assert(t.seq.framed && t.open_held >= 1 && cap(t.nodes) >= 1)
	clear(&t.nodes)
	clear(&t.texts)
	clear(&t.counts)
	clear(&t.facts)
	free(t.ext, t.seq.allocator)
	t.ext = nil
	t.present = {}
	t.flags = {}
	t.open_depth = 1
	t.open[0] = Open_Container{at = 0}
	t.seq.depth, t.seq.has_root, t.seq.taken = 0, false, 0
	append(&t.nodes, tape.Node{kind = .Array, role = .Value})
}

@(require_results)
token_tape_done :: #force_inline proc "contextless" (t: ^Token_Tape) -> bool {
	return sequence_done(&t.seq)
}

// Neutral format for `Token_Tape` documents (decoded UTF-8 strings and strict RFC 8259 decimal numbers).
@(private = "file", rodata)
TOKEN_FORMAT := tape.Format {
	name      = "tokens",
	id        = 0,
	options   = .None,
	facts     = tape.COMMENTS + {.Tag, .Tag_Number, .Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive, .Attribute},
	caps      = {.Json_Numbers},
	dups      = .Last,
	number    = docbuf.strict_number,
	same_text = docbuf.plain_same_text,
	key_hash  = docbuf.plain_key_hash,
}

@(private = "file", rodata)
TOKEN_FORMAT_EXTENDED := tape.Format {
	name      = "tokens",
	id        = 0,
	options   = .None,
	facts     = tape.COMMENTS + {.Tag, .Tag_Number, .Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive, .Attribute},
	caps      = {},
	dups      = .Last,
	number    = docbuf.extended_number,
	same_text = docbuf.plain_same_text,
	key_hash  = docbuf.plain_key_hash,
}

// Borrows a `tape.Document` over `t`'s buffered tokens (valid until `token_tape_drop`; caller does not destroy it).
@(require_results)
token_tape_document :: proc(t: ^Token_Tape) -> (doc: tape.Document, err: runtime.Allocator_Error) {
	if t.seq.framed {
		count := t.open[0].children
		if count >= u32(tape.MAX_CHILDREN) && len(t.counts) > 0 && t.counts[0].node == 0 {
			t.nodes[0].n = u32(len(t.nodes))
			t.nodes[0].spelling = tape.MAX_CHILDREN
			t.counts[0].count = count
		} else {
			docbuf.close_container(t.nodes[:], &t.counts, 0, count, preserve_flags = false) or_return
		}
	}
	docbuf.sort_counts(t.counts[:])
	// A fact given after the last token describes no node.
	docbuf.trim_trailing_facts(&t.facts, &t.present, len(t.nodes))
	fmt := &TOKEN_FORMAT_EXTENDED if t.allow_nonfinite else &TOKEN_FORMAT
	if .Tag_Number in t.present {
		docbuf.resolve_wide_tags(t.texts[:], fmt, t.facts[:], &t.ext, t.seq.allocator) or_return
	}
	return {src = t.texts[:], nodes = t.nodes[:], counts = t.counts[:], facts = t.facts[:], present = t.present, format = fmt, flags = t.flags, ext = t.ext, allocator = t.nodes.allocator}, nil
}

// Moves `t`'s buffers into an owning `tape.Document`, freed by `tape.destroy_document`, and drops `t`. On error `t` is
// unchanged and the caller drops it.
@(require_results)
token_tape_release :: proc(t: ^Token_Tape) -> (doc: tape.Document, err: runtime.Allocator_Error) {
	doc = token_tape_document(t) or_return
	doc.flags += {.Owns_Src}
	t.nodes, t.texts, t.counts, t.facts, t.ext = nil, nil, nil, nil, nil
	token_tape_drop(t)
	return doc, nil
}

// Self-referential (`tokens` points into itself), so must not be copied after `tape_writer_start`.
Tape_Writer :: struct {
	tokens:    Token_Tape,
	write_out: Write_Out,
	opts:      Options,
	sink:      io.Writer,
	allocator: runtime.Allocator,
	spec:      u8,
}

// Starts `w` after the target validates `spec` and `opts`; rejects non-root `opts.node` with `Bad_Option{"node"}`.
@(require_results)
tape_writer_start :: proc(w: ^Tape_Writer, spec: u8, opts: Options, sink: io.Writer, allocator: runtime.Allocator, write_out: Write_Out) -> Error {
	if opts.node != tape.ROOT {
		return tape.Bad_Option{"node"}
	}
	w^ = {}
	token_tape_start(&w.tokens, false, 0, allocator) or_return
	w.write_out, w.opts, w.sink, w.allocator, w.spec = write_out, opts, sink, allocator, spec
	return nil
}

// Writes the buffered token document via `write_out`, frees `w`, and returns caller-owned bytes in buffer mode.
@(require_results)
tape_writer_end :: proc(w: ^Tape_Writer) -> (text: []u8, err: Error) {
	defer tape_writer_drop(w)
	if !token_tape_done(&w.tokens) {
		return nil, Refused{tape.Node_Index(w.tokens.seq.taken), .Malformed}
	}
	doc := token_tape_document(&w.tokens) or_return
	if w.sink.procedure != nil {
		_, err = to_sink(w.sink, &doc, w.spec, w.opts, w.allocator, w.write_out)
		return nil, err
	}
	text, _, err = to_buffer(&doc, w.spec, w.opts, w.allocator, w.write_out)
	return
}

tape_writer_drop :: proc(w: ^Tape_Writer) {
	token_tape_drop(&w.tokens)
	w^ = {}
}
