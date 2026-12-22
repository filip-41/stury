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

@(private = "file", require_results)
token_tape_open_framed_root :: proc(t: ^Token_Tape) -> runtime.Allocator_Error {
	docbuf.push(&t.nodes, tape.Node{kind = .Array, role = .Value}) or_return
	t.open[0] = Open_Container{at = 0}
	t.open_depth = 1
	return nil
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
		if err := token_tape_open_framed_root(t); err != nil {
			token_tape_drop(t)
			return err
		}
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
	tape.destroy_ext(t.ext, a)
	t^ = {}
}

// Validates `text`, advances `seq`, and appends to `t` (unless `skip_root && place.depth == 0`), rolling back `seq` on OOM when `ROLLBACK` is true.
@(require_results)
token_tape_take_under :: #force_inline proc(t: ^Token_Tape, seq: ^Sequence, kind: Token_Kind, text: string, skip_root: bool, $ROLLBACK: bool) -> (place: Place, err: Error) {
	spelling, ok := token_text_ok(kind, text, t.allow_nonfinite)
	if !ok {
		return {}, Refused{clamp_node(seq.taken), .No_Spelling}
	}
	when ROLLBACK {
		mark := sequence_mark(seq)
	}
	place, err = sequence_take(seq, kind)
	if err != nil {
		return {}, err
	}
	if skip_root && place.depth == 0 {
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
token_tape_append_text :: #force_inline proc(t: ^Token_Tape, data: []u8) -> (lo: u64, n: u32, err: runtime.Allocator_Error) {
	when size_of(int) > size_of(u32) {
		if len(data) > int(max(u32)) {
			return 0, 0, .Out_Of_Memory
		}
	}
	texts_len := len(t.texts)
	if len(data) > max(int) - texts_len {
		return 0, 0, .Out_Of_Memory
	}
	if len(data) > 0 {
		if intrinsics.expect(cap(t.texts) - texts_len < len(data), false) {
			docbuf.grow_for(&t.texts, len(data)) or_return
		}
		if uint(len(data)) <= 16 {
			intrinsics.mem_copy_non_overlapping(raw_data(t.texts)[texts_len:], raw_data(data), len(data))
		} else {
			kernel.copy_short(raw_data(t.texts)[texts_len:], raw_data(data), len(data))
		}
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = texts_len + len(data)
	}
	return u64(texts_len), u32(len(data)), nil
}

@(private = "file", require_results)
token_tape_push_bytes :: proc(t: ^Token_Tape, data: []u8, counts_child: bool) -> Error {
	when size_of(int) > size_of(u32) {
		if len(t.nodes) >= int(tape.NO_NODE) - 1 {
			return .Out_Of_Memory
		}
	}
	lo, n := token_tape_append_text(t, data) or_return
	if err := docbuf.push(&t.nodes, tape.Node{kind = .Bytes, role = .Value, lo = lo, n = n}); err != nil {
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = int(lo)
		return err
	}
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
		if len(t.nodes) >= int(tape.NO_NODE) - 1 {
			return .Out_Of_Memory
		}
	}
	f := tape.Fact{node = tape.Node_Index(len(t.nodes)), kind = kind}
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
	f.lo, f.n = token_tape_append_text(t, transmute([]u8)text) or_return
	if err := docbuf.push(&t.facts, f); err != nil {
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = int(f.lo)
		return err
	}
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
	node := tape.Node{kind = TOKEN_KIND[kind], role = .Key if kind == .Key else .Value, spelling = spelling}
	if kind == .Key || kind == .String || kind == .Number {
		node.lo, node.n = token_tape_append_text(t, transmute([]u8)text) or_return
	} else {
		node.lo = u64(len(t.texts))
	}
	nodes_len := len(t.nodes)
	if err := docbuf.push(&t.nodes, node); err != nil {
		(^runtime.Raw_Dynamic_Array)(&t.texts).len = int(node.lo)
		return err
	}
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
	if intrinsics.expect(allow_nonfinite, false) {
		if _, nf_ok := spell.number_nonfinite(text); nf_ok {
			return 0, true
		}
	}
	return tape.scan_json_number(transmute([]u8)text, true)
}

// Absorbs the workbook-extra flags of a source document into `t` (spreadsheet formulas, merged
// cells, styled cells, hidden content, tables, defined names, auto-filters), so
// `token_tape_document` preserves them and a later spreadsheet write reports those extras as
// dropped instead of losing the warning in the tape.
token_tape_absorb_flags :: proc(t: ^Token_Tape, flags: tape.Doc_Flags) {
	t.flags += flags & {.Formulas, .Missing_Cached_Formulas, .Merged_Cells, .Styled_Cells, .Hidden_Content, .Tables, .Defined_Names, .Auto_Filter}
}

// Resets a framed `t` for reuse, retaining its backing capacity. Precondition: `t.seq.framed && cap(t.nodes) >= 1`.
token_tape_reset :: proc(t: ^Token_Tape) {
	assert(t.seq.framed && t.open_held >= 1 && cap(t.nodes) >= 1)
	clear(&t.nodes)
	clear(&t.texts)
	clear(&t.counts)
	clear(&t.facts)
	tape.destroy_ext(t.ext, t.seq.allocator)
	t.ext = nil
	t.present = {}
	t.flags = {}
	t.seq.depth, t.seq.has_root, t.seq.taken = 0, false, 0
	err := token_tape_open_framed_root(t)
	assert(err == nil)
}

@(require_results)
token_tape_done :: #force_inline proc "contextless" (t: ^Token_Tape) -> bool {
	return sequence_done(&t.seq)
}

@(private = "file")
TOKEN_FORMAT_FACTS :: tape.COMMENTS + {.Tag, .Tag_Number, .Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive, .Attribute, .Formula, .Merge, .Link}

// Neutral format for `Token_Tape` documents (decoded UTF-8 strings and strict RFC 8259 decimal numbers).
@(private = "file", rodata)
TOKEN_FORMAT := tape.Format {
	name      = "tokens",
	id        = 0,
	options   = .None,
	facts     = TOKEN_FORMAT_FACTS,
	caps      = {.Json_Numbers},
	dups      = .Last,
	number    = tape.number_strict,
	same_text = tape.plain_same_text,
	key_hash  = tape.plain_key_hash,
}

@(private = "file", rodata)
TOKEN_FORMAT_EXTENDED := tape.Format {
	name      = "tokens",
	id        = 0,
	options   = .None,
	facts     = TOKEN_FORMAT_FACTS,
	caps      = {},
	dups      = .Last,
	number    = docbuf.extended_number,
	same_text = tape.plain_same_text,
	key_hash  = tape.plain_key_hash,
}

// Drops trailing facts at or past `node_count` and recomputes `present^` if any were dropped.
// Precondition: `facts` is sorted ascending by `.node`.
@(private = "file", cold)
trim_trailing_facts :: #force_no_inline proc(facts: ^[dynamic]tape.Fact, present: ^tape.Facts, node_count: int) {
	for len(facts^) > 0 && i64(facts[len(facts^) - 1].node) >= i64(node_count) {
		pop(facts)
	}
	p: tape.Facts
	for f in facts^ {
		p += {f.kind}
	}
	present^ = p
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
	if len(t.facts) > 0 && i64(t.facts[len(t.facts) - 1].node) >= i64(len(t.nodes)) {
		trim_trailing_facts(&t.facts, &t.present, len(t.nodes))
	}
	fmt := &TOKEN_FORMAT_EXTENDED if t.allow_nonfinite else &TOKEN_FORMAT
	if .Tag_Number in t.present {
		docbuf.resolve_wide_tags(t.texts[:], fmt, t.facts[:], &t.ext, t.seq.allocator) or_return
	}
	return {src = t.texts[:], nodes = t.nodes[:], counts = t.counts[:], facts = t.facts[:], present = t.present, format = fmt, flags = t.flags, ext = t.ext, allocator = t.nodes.allocator}, nil
}

// Moves `t`'s buffers into an owning `tape.Document`, freed by `tape.destroy_document`, and drops `t`. On error `t` is
// unchanged and the caller drops it.
@(require_results)
token_tape_release :: #force_inline proc(t: ^Token_Tape) -> (doc: tape.Document, err: runtime.Allocator_Error) {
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
		return nil, Refused{tape.Node_Index(min(u64(max(w.tokens.seq.taken, 0)), u64(max(u32)))), .Malformed}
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

// Passes token writes from `typed.marshal` straight into `tw.tokens`.
tape_writer_take :: proc(tw: ^Tape_Writer, kind: Token_Kind, text := "") -> Error {
	return token_tape_take(&tw.tokens, kind, text)
}

// Shared marshal shell for formats streaming `typed.marshal` through a `Tape_Writer`.
@(require_results)
marshal_via_tape_writer :: proc(
	spec: u8, opts: Options, sink: io.Writer, allocator: runtime.Allocator,
	write_out: Write_Out, value: rawptr, T: typeid, plan: ^$P,
	$emit: proc(w: ^Tape_Writer, value: rawptr, T: typeid, plan: ^P, allocator: runtime.Allocator) -> (Error, tape.Error),
	allow_nonfinite := false,
) -> (text: []u8, err: Error) {
	w: Tape_Writer
	tape_writer_start(&w, spec, opts, sink, allocator, write_out) or_return
	w.tokens.allow_nonfinite = allow_nonfinite
	werr, terr := emit(&w, value, T, plan, allocator)
	if werr != nil || terr != nil {
		tape_writer_drop(&w)
		return nil, werr if werr != nil else typed_error(terr)
	}
	return tape_writer_end(&w)
}
