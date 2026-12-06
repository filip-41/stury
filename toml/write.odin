package toml

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// TOML's writer and token writer: a document whose root is an object, written as a table. A member that is an object
// is a table under a header, an array of objects an array of tables, and any other value is written in line after its
// key, a table in braces and an array in brackets, so a table's own keys come before its subtables whatever order the
// document holds. Keys are bare where TOML allows it. A string is a basic string, a date-time its own text, a byte
// string a string of its base64, and a number its text. TOML has no null, so that is refused, as is a number with no
// decimal text.
//
// The register-hoisted fast emitter lives in `write_fast.odin`, inline/dotted value writing in `write_inline.odin`,
// scalars/numbers/datetimes in `write_scalars.odin`, and string/key/comment spelling in `write_strings.odin`.

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Refused :: write.Refused

// The kinds of fact a TOML target writes of any document.
@(private = "file")
HELD :: tape.COMMENTS + {.Style, .Tag, .Tag_Number}

// Writes value `opts.node` of `doc`, a document of any format, as a text of `spec` in a buffer from `allocator` that
// the caller owns. The value must be an object. Returns the kinds of the facts `doc` holds that the text does not: a
// comment on an element of an array or a member of a table in braces is not written, nor is any fact but comments,
// styles and date-time tags. A value with no TOML spelling is `Refused` with its node: a null, a number with no
// decimal text, a key that is a container, a duplicate key, and a root that is no object. `indent` and `tab` indent
// each level of table by that much, `sort_keys` writes the members of each table in the order of their keys' texts,
// and `ascii` escapes non-ASCII code points in strings and keys. `framing` has no meaning and is `Bad_Option`.
write :: proc(doc: ^tape.Document, spec := Spec.Toml_1_1, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// `write` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. A sink with no procedure is
// `Bad_Option{"sink"}`. On a refusal or a failed sink the sink may hold a prefix of the text.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Toml_1_1, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

// The token writer: a caller writes a TOML text one token at a time. TOML writes a table's own keys before its tables,
// so the tokens are held as a document, the whole text, and `write` lays it out at `writer_end`. A refusal of `token`
// and of an unfinished text counts every token from 0, closes too. A refusal of `write` at the end names a node of the
// document, which counts every token but a close.

// A text being written token by token. It points into itself, so it is not copied once `writer_start` returns.
Writer :: struct {
	tw: write.Tape_Writer,
}

// Starts `w` to write a text of `spec` under `opts` into `sink`, or into a buffer from `allocator` when `sink` has no
// procedure, which `writer_end` returns. `opts.node`, `opts.framing` and `opts.format` are `Bad_Option`, and so are
// options `write` refuses.
@(require_results)
writer_start :: proc(w: ^Writer, spec := Spec.Toml_1_1, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	write_check(u8(spec), opts) or_return
	write.tape_writer_start(&w.tw, u8(spec), opts, sink, allocator, write_out) or_return
	w.tw.tokens.allow_nonfinite = true
	return nil
}

// Writes `kind` with its `text`: the decoded text of a `.Key` or `.String`, which must be UTF-8, and the text of a
// `.Number`, which must be a JSON number or a non-finite float spelling (`"NaN"`, `"Inf"`, `"+Inf"`, `"-Inf"`,
// `"Infinity"`, `"+Infinity"`, `"-Infinity"`). The other kinds take none. A token the sequence cannot take here is
// `Refused{index, .Malformed}`, and a text with no spelling `Refused{index, .No_Spelling}`; neither is taken, and the
// writer takes the next token.
@(require_results)
token :: proc(w: ^Writer, kind: Token_Kind, text := "") -> Write_Error {
	return write.token_tape_take(&w.tw.tokens, kind, text)
}

// Ends the text and writes it. The bytes of a buffer writer are returned, which the caller owns and frees with its
// allocator, and a sink writer returns none. A text that is no whole sequence is `Refused{index, .Malformed}`, and a
// value with no TOML spelling is refused as `write` refuses it. `w` is not used again.
@(require_results)
writer_end :: proc(w: ^Writer) -> (text: []u8, err: Write_Error) {
	return write.tape_writer_end(&w.tw)
}

// Aborts `w` and frees its buffers without writing text. `w` is not used again.
writer_drop :: proc(w: ^Writer) {
	write.tape_writer_drop(&w.tw)
}

// A member of a table or an element of an array, with under `sort_keys` the text of its key.
@(private)
Member :: struct {
	key, value: tape.Node_Index,
	name:       string,
}

// The writer's state: the walk's helper for texts and errors, the output, the dotted path of the table being written
// and a buffer a spelled key or string is made in.
@(private)
Writing :: struct {
	w:             write.Tree,
	out:           ^write.Out,
	path:          [dynamic]u8,
	dots:          [dynamic]u8, // the keys of the dotted tables around the member being written, each with its point
	via:           [dynamic]u8, // the `dots` of each pending table written under the tables around it, as `Pending.via_lo` says
	tmp:           [dynamic]u8,
	key:           []u8, // the spelling `spell_key` made, the key's own bytes or `tmp`
	pending:       [dynamic]Pending,
	members:       [dynamic]Member,
	inline_stack:  [dynamic]Inline_Frame, // hoisted across `put_inline` calls (zero per-call heap alloc)
	reader:        tape.Reader,
	skipped:       tape.Facts, // the kinds of fact on values that stand where no comment or tag can
	unit:          []u8, // what one level of indent is
	root:          tape.Node_Index, // the table written first, whose foot comments end the text
	toml:          bool, // the document is a TOML text
	v11:           bool, // the text is TOML 1.1's
	wrote:         bool,
	sort:          bool,
	ascii:         bool, // escape non-ASCII code points in strings and keys
	comments:      bool, // the document holds comments
	styled:        bool, // the document holds styles
	tagged:        bool, // the document holds `.Tag` or `.Tag_Number` facts
	has_fact_tags: bool, // `doc.facts` contains at least one `.Tag` or `.Tag_Number` fact in the written subtree
	tag_total:     int,
	tag_used:      int,
	tag_num_total: int,
	tag_num_used:  int,
}

// A table still to be written under its table: an object, one element of a non-native array of tables, or an entire
// native un-partial array of tables (`aot == true`, stepping `next_elem ..< end_elem` without re-spelling its key).
@(private)
Pending :: struct {
	key, value:     tape.Node_Index,
	array:          tape.Node_Index, // the array, for the first element (or the AoT node when `aot`)
	next_elem:      tape.Node_Index, // next element to emit when `aot == true`
	end_elem:       tape.Node_Index, // one past last node of the AoT array when `aot == true`
	via_lo, via_hi: int,
	element:        bool,
	aot:            bool,
	aot_started:    bool,
}

// A table whose pending tables are `pending[cursor:end]`, those of the table written before it `pending[:lo]`, and the
// path and via lengths that are its own.
@(private)
Table_Frame :: struct {
	lo, cursor, end, path_to, via_to: int,
}

// An open dotted-key table walked iteratively by `put_member`.
@(private)
Dotted_Frame :: struct {
	lo, cur, hi: int,
	dots_len:    int,
}

@(private)
Inline_Frame :: struct {
	lo, cur, hi: int,
	node:        tape.Node_Index,
	last:        tape.Node_Index, // the element of a broken array written last, whose comma and comment are still to come
	level:       int, // the indent of the line the container opens on
	object:      bool,
	first:       bool,
	broken:      bool, // an array with comments, one element a line
	dotted:      bool, // the members of a table of dotted keys, written in the table around it
	dots_len:    int, // the length of `Writing.dots` before its key
	// The dotted keys around a container in braces or brackets, which are its line's and not its members', while it is
	// open.
	outer:       [dynamic]u8,
}

@(private)
put_str :: #force_inline proc(t: ^Writing, s: string) {
	write.put(t.out, transmute([]u8)s)
}

@(private)
push_val :: #force_inline proc(t: ^Writing, dst: ^[dynamic]$T, v: T) -> bool {
	if n, err := append(dst, v); err != nil || n == 0 {
		t.w.err = err if err != nil else .Out_Of_Memory
		return false
	}
	return true
}

@(private)
push_slice :: #force_inline proc(t: ^Writing, dst: ^[dynamic]$T, b: []T) -> bool {
	if len(b) == 0 {
		return true
	}
	if n, err := append(dst, ..b); err != nil || n == 0 {
		t.w.err = err if err != nil else .Out_Of_Memory
		return false
	}
	return true
}

// Refuses a `spec` TOML does not have and the options TOML writes no text under.
@(private)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	return write.check_options(spec, u8(max(Spec)), opts, {.Indent, .Sort_Keys, .Ascii, .Node})
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if e := write_check(spec, opts); e != nil {
		return {}, e
	}
	t := Writing{out = out, sort = opts.sort_keys, ascii = opts.ascii, root = opts.node}
	t.path.allocator, t.dots.allocator, t.via.allocator, t.tmp.allocator, t.pending.allocator, t.members.allocator, t.inline_stack.allocator = allocator, allocator, allocator, allocator, allocator, allocator, allocator
	t.unit = transmute([]u8)string("\t") if opts.tab else TABS[:int(opts.indent)]
	defer {
		delete(t.path)
		delete(t.dots)
		delete(t.via)
		delete(t.tmp)
		delete(t.pending)
		release(&t, 0)
		delete(t.members)
		for f in t.inline_stack {
			delete(f.outer)
		}
		delete(t.inline_stack)
	}
	t.v11 = Spec(spec) == .Toml_1_1
	t.toml = doc.format == &FORMATS[.Toml_1_0] || doc.format == &FORMATS[.Toml_1_1]
	if e := write.tree_start(&t.w, doc, opts, HELD, allocator); e != nil {
		return {}, e
	}
	t.reader = {doc, nil}
	t.comments = doc.present & tape.COMMENTS != {}
	t.styled = .Style in doc.present
	t.tagged = doc.present & {.Tag, .Tag_Number} != {}
	if t.tagged && len(doc.facts) > 0 {
		for k := t.w.fact; k < len(doc.facts) && doc.facts[k].node < t.w.end; k += 1 {
			#partial switch doc.facts[k].kind {
			case .Tag:
				t.tag_total += 1
				t.has_fact_tags = true
			case .Tag_Number:
				t.tag_num_total += 1
				t.has_fact_tags = true
			}
		}
	}
	if doc.nodes[opts.node].kind != .Object {
		t.w.err = write.Refused{opts.node, .No_Spelling}
	} else if t.toml && len(t.unit) == 0 && !t.sort && !t.has_fact_tags && .Held not_in doc.flags {
		if t.comments {
			write_tables_fast(&t, opts.node, allocator, true)
		} else {
			write_tables_fast(&t, opts.node, allocator, false)
		}
	} else {
		write_tables(&t, opts.node, allocator)
	}
	if t.tag_used < t.tag_total {
		t.skipped += {.Tag}
	}
	if t.tag_num_used < t.tag_num_total {
		t.skipped += {.Tag_Number}
	}
	// The facts are found by node, not given in order, so the walk reports none of them.
	t.w.fact = len(t.w.facts)
	dropped := write.tree_end(&t.w) + t.skipped
	if t.w.err == nil {
		t.w.err = out.err
	}
	return dropped, t.w.err
}

@(private = "file", rodata)
TABS := [255]u8{0 ..< 255 = ' '}

// Pops completed frames and advances to the next pending table, updating `t.path` and checking `implicit_skip`.
@(private)
next_pending_table :: #force_inline proc(t: ^Writing, stack: ^[dynamic]Table_Frame) -> (elem_node, arr_node: tape.Node_Index, level: int, is_elem, implicit_skip, has_next, ok: bool) {
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		if f.cursor == f.end {
			resize(&t.pending, f.lo)
			resize(&t.path, f.path_to)
			resize(&t.via, f.via_to)
			pop(stack)
			continue
		}
		item := &t.pending[f.cursor]
		arr_node = tape.NO_NODE
		if item.aot {
			if !item.aot_started {
				resize(&t.path, f.path_to)
				if (len(t.path) > 0 && !push_val(t, &t.path, u8('.'))) || !push_slice(t, &t.path, t.via[item.via_lo:item.via_hi]) || !spell_key(t, item.key) || !push_slice(t, &t.path, t.key) {
					return 0, tape.NO_NODE, 0, false, false, false, false
				}
				arr_node = item.array
				item.aot_started = true
			}
			elem_node = item.next_elem
			item.next_elem = tape.node_after(t.w.doc, elem_node)
			if item.next_elem >= item.end_elem {
				f.cursor += 1
			}
			is_elem = true
		} else {
			elem_node = item.value
			arr_node = item.array
			is_elem = item.element
			via_lo, via_hi, ikey := item.via_lo, item.via_hi, item.key
			f.cursor += 1
			resize(&t.path, f.path_to)
			if (len(t.path) > 0 && !push_val(t, &t.path, u8('.'))) || !push_slice(t, &t.path, t.via[via_lo:via_hi]) || !spell_key(t, ikey) || !push_slice(t, &t.path, t.key) {
				return 0, tape.NO_NODE, 0, false, false, false, false
			}
		}
		level = len(stack) - 1
		implicit_skip = t.styled && tape.style(t.w.doc, elem_node) == .Implicit && only_tables(t, elem_node)
		if t.w.err != nil {
			return 0, tape.NO_NODE, 0, false, false, false, false
		}
		return elem_node, arr_node, level, is_elem, implicit_skip, true, true
	}
	return 0, tape.NO_NODE, 0, false, false, false, true
}

@(private)
put_table_header :: proc(t: ^Writing, elem_node, arr_node: tape.Node_Index, level: int, is_elem: bool) {
	if t.wrote {
		write.put_byte(t.out, '\n')
	}
	if arr_node != tape.NO_NODE {
		put_comments(t, arr_node, .Comment, level)
	}
	put_comments(t, elem_node, .Comment, level)
	put_indent(t, level)
	put_str(t, "[[" if is_elem else "[")
	write.put(t.out, t.path[:])
	put_str(t, "]]" if is_elem else "]")
	put_tail(t, elem_node)
	write.put_byte(t.out, '\n')
}

// Writes the table at `root`, then each table below it in turn, on a stack of frames and a list of the tables left.
@(private = "file")
write_tables :: proc(t: ^Writing, root: tape.Node_Index, allocator: runtime.Allocator) {
	stack: [dynamic]Table_Frame
	stack.allocator = allocator
	defer delete(stack)
	if put_comments(t, root, .Comment, 0) {
		write.put_byte(t.out, '\n')
	}
	if !put_table(t, root, &stack, 0) {
		return
	}
	defer if t.w.err == nil {
		put_comments(t, root, .Comment_Foot, 0)
	}
	for t.w.err == nil {
		elem_node, arr_node, level, is_elem, implicit_skip, has_next, pok := next_pending_table(t, &stack)
		if !pok || !has_next {
			return
		}
		if !implicit_skip {
			put_table_header(t, elem_node, arr_node, level, is_elem)
			t.wrote = true
		}
		if !put_table(t, elem_node, &stack, len(stack)) {
			return
		}
	}
}

// Writes the members of the table at `at` that are written in line, at indent `level`, and lists those that are
// tables after the pending ones, as a frame on `stack`.
@(private)
put_table :: proc(t: ^Writing, at: tape.Node_Index, stack: ^[dynamic]Table_Frame, level: int) -> bool {
	path_to, first, via_to := len(t.path), len(t.pending), len(t.via)
	if !t.sort && t.toml && t.w.nodes[at].kind == .Object && t.w.nodes[at].spelling & tape.CONTAINER_PARTIAL == 0 {
		// Native TOML has no duplicate keys, so plain tables stream without copying members.
		for k, end := at + 1, at + tape.Node_Index(t.w.nodes[at].n); k < end; {
			key := k
			val := tape.node_after(t.w.doc, key)
			k = tape.node_after(t.w.doc, val)
			if !put_table_member(t, Member{key = key, value = val}, level) {
				return false
			}
		}
	} else {
		lo, hi, ok := collect(t, at, true)
		if !ok {
			return false
		}
		defer release(t, lo)
		for i in lo ..< hi {
			if !put_table_member(t, t.members[i], level) {
				return false
			}
		}
	}
	if at != t.root {
		put_comments(t, at, .Comment_Foot, level)
	}
	if len(t.pending) == first {
		return true
	}
	return push_val(t, stack, Table_Frame{lo = first, cursor = first, end = len(t.pending), path_to = path_to, via_to = via_to})
}

// Writes member `m` of a table in line, or lists it as a table still to be written under a header.
@(private = "file")
put_table_member :: #force_inline proc(t: ^Writing, m: Member, level: int) -> bool {
	deferred, listed := defer_table(t, m)
	return listed && (deferred || put_member(t, m, level))
}

// Lists the member `m` of a table as a table still to be written when it is written under a header: an object that is
// not in braces or dotted, or an array of objects, each a table of the array. False with the error set when memory or
// a partial container is refused.
@(private)
defer_table :: proc(t: ^Writing, m: Member) -> (deferred, ok: bool) #no_bounds_check {
	vn := &t.w.nodes[m.value]
	kind := vn.kind
	if kind < .Array {
		return false, true
	}
	st := tape.style(t.w.doc, m.value) if t.styled else .None
	via_lo := len(t.via)
	switch {
	case kind == .Object && st != .Flow && st != .Dotted:
		if !push_slice(t, &t.via, t.dots[:]) || !push_val(t, &t.pending, Pending{key = m.key, value = m.value, array = tape.NO_NODE, via_lo = via_lo, via_hi = len(t.via)}) {
			return false, false
		}
	case kind == .Array && st != .Flow:
		if !all_tables(t, m.value) {
			return false, t.w.err == nil
		}
		if !push_slice(t, &t.via, t.dots[:]) {
			return false, false
		}
		// Represent an entire native un-partial AoT in 1 `Pending` entry so its header key is spelled once.
		if t.toml && vn.spelling & tape.CONTAINER_PARTIAL == 0 {
			end := m.value + tape.Node_Index(vn.n)
			if !push_val(t, &t.pending, Pending{key = m.key, value = m.value, array = m.value, next_elem = m.value + 1, end_elem = end, via_lo = via_lo, via_hi = len(t.via), element = true, aot = true}) {
				return false, false
			}
			return true, true
		}
		elements, ok_c := open_children(t, m.value)
		if !ok_c {
			return false, false
		}
		defer tape.destroy_children(&elements)
		array := m.value
		for {
			_, element, q := tape.next_child(t.reader, &elements, .Group)
			if q != .Found {
				break
			}
			if !push_val(t, &t.pending, Pending{key = m.key, value = element, array = array, element = true, via_lo = via_lo, via_hi = len(t.via)}) {
				return false, false
			}
			array = tape.NO_NODE
		}
	case:
		return false, true
	}
	return true, true
}
