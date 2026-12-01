package toml

import "base:runtime"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// TOML's writer: a document whose root is an object, written as a table. A member that is an object is a table under a
// header, an array of objects an array of tables, and any other value is written in line after its key, a table in
// braces and an array in brackets, so a table's own keys come before its subtables whatever order the document holds.
// Keys are bare where TOML allows it. A string is a basic string, a date-time its own text, a byte string a string of
// its base64, and a number its text. TOML has no null, so that is refused, as is a number with no decimal text.
//
// The facts it holds are written: the comments of a value as `#` lines before it, after it on its line and after the
// last member of its table, date-time tags, and styles (quotes, integer radix, and container layout).

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Record_Framing :: write.Record_Framing
Refused :: write.Refused
Refusal :: write.Refusal

// The kinds of fact a TOML target writes of any document.
@(private)
HELD :: tape.COMMENTS + {.Style, .Tag}

// Writes value `opts.node` of `doc`, a document of any format, as a text of `spec` in a buffer from `allocator` that
// the caller owns. The value must be an object. Returns the kinds of the facts `doc` holds that the text does not: a
// comment on an element of an array or a member of a table in braces is not written, nor is any fact but comments,
// styles and date-time tags. A value with no TOML spelling is `Refused` with its node: a null, a number with no
// decimal text, a key that is a container, a duplicate key, and a root that is no object. `indent` and `tab` indent
// each level of table by that much, and `sort_keys` writes the members of each table in the order of their keys'
// texts. `ascii` and `framing` have no meaning and are `Bad_Option`.
write :: proc(doc: ^tape.Document, spec := Spec.Toml_1_0, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// `write` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. A sink with no procedure is
// `Bad_Option{"sink"}`. On a refusal or a failed sink the sink may hold a prefix of the text.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Toml_1_0, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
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
	w:        write.Tree,
	out:      ^write.Out,
	path:     [dynamic]u8,
	dots:     [dynamic]u8, // the keys of the dotted tables around the member being written, each with its point
	via:      [dynamic]u8, // the `dots` of each pending table written under the tables around it, as `Pending.via_lo` says
	tmp:      [dynamic]u8,
	key:      []u8, // the spelling `spell_key` made, the key's own bytes or `tmp`
	pending:  [dynamic]Pending,
	members:  [dynamic]Member,
	reader:   tape.Reader,
	skipped:  tape.Facts, // the kinds of fact on values that stand where no comment or tag can
	unit:     []u8, // what one level of indent is
	root:     tape.Node_Index, // the table written first, whose foot comments end the text
	toml:     bool, // the document is a TOML text
	v11:      bool, // the text is TOML 1.1's
	wrote:    bool,
	sort:     bool,
	comments: bool, // the document holds comments
	styled:   bool, // the document holds styles
	tagged:   bool, // the document holds `.Tag` facts
}

// A table still to be written under its table: an object, or one element of an array of tables, whose array's own
// comments are written before its first.
@(private)
Pending :: struct {
	key, value: tape.Node_Index,
	array:      tape.Node_Index, // the array, for the first element
	element:    bool,
	// The keys of the dotted tables it stands in, each with its point, as `via[via_lo:via_hi]`: a table under a header
	// whose table a dotted key made is named by them in its header.
	via_lo, via_hi: int,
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
	if _, err := append(dst, v); err != nil {
		t.w.err = err
		return false
	}
	return true
}

@(private)
push_slice :: #force_inline proc(t: ^Writing, dst: ^[dynamic]$T, b: []T) -> bool {
	if _, err := append(dst, ..b); err != nil {
		t.w.err = err
		return false
	}
	return true
}

// Refuses a `spec` TOML does not have and the options TOML writes no text under.
@(private)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	if spec > u8(max(Spec)) {
		return tape.Bad_Option{"spec"}
	}
	if opts.format != nil || opts.ascii || opts.framing != .None || opts.grow_header || len(opts.header) > 0 {
		opt := "format" if opts.format != nil else "header" if len(opts.header) > 0 || opts.grow_header else "options"
		return tape.Bad_Option{opt}
	}
	return nil
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if e := write_check(spec, opts); e != nil {
		return {}, e
	}
	t := Writing{out = out, sort = opts.sort_keys, root = opts.node}
	t.path.allocator, t.dots.allocator, t.via.allocator, t.tmp.allocator, t.pending.allocator, t.members.allocator = allocator, allocator, allocator, allocator, allocator, allocator
	t.unit = transmute([]u8)string("\t") if opts.tab else TABS[:int(opts.indent)]
	defer {
		delete(t.path)
		delete(t.dots)
		delete(t.via)
		delete(t.tmp)
		delete(t.pending)
		release(&t, 0)
		delete(t.members)
	}
	t.v11 = Spec(spec) == .Toml_1_1
	t.toml = doc.format == &FORMATS[.Toml_1_0] || doc.format == &FORMATS[.Toml_1_1]
	if e := write.tree_start(&t.w, doc, opts, HELD, allocator); e != nil {
		return {}, e
	}
	t.reader = {doc, nil}
	t.comments = doc.present & tape.COMMENTS != {}
	t.styled = .Style in doc.present
	t.tagged = .Tag in doc.present
	if doc.nodes[opts.node].kind != .Object {
		t.w.err = write.Refused{opts.node, .No_Spelling}
	} else {
		write_tables(&t, opts.node, allocator)
	}
	// The facts are found by node, not given in order, so the walk reports none of them.
	t.w.fact = len(t.w.facts)
	dropped := write.tree_end(&t.w) + t.skipped
	if t.w.err == nil {
		t.w.err = out.err
	}
	return dropped, t.w.err
}

@(private, rodata)
TABS := [255]u8{0 ..< 255 = ' '}

// Writes the table at `root`, then each table below it in turn, on a stack of frames and a list of the tables left.
@(private)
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
	for len(stack) > 0 && t.w.err == nil {
		f := &stack[len(stack) - 1]
		if f.cursor == f.end {
			resize(&t.pending, f.lo)
			resize(&t.path, f.path_to)
			resize(&t.via, f.via_to)
			pop(&stack)
			continue
		}
		item := t.pending[f.cursor]
		f.cursor += 1
		resize(&t.path, f.path_to)
		if (len(t.path) > 0 && !push_val(t, &t.path, u8('.'))) || !push_slice(t, &t.path, t.via[item.via_lo:item.via_hi]) || !spell_key(t, item.key) || !push_slice(t, &t.path, t.key) {
			return
		}
		level := len(stack) - 1
		implicit_skip := t.styled && tape.style(t.w.doc, item.value) == .Implicit && only_tables(t, item.value)
		if t.w.err != nil {
			return
		}
		if !implicit_skip {
			if t.wrote {
				write.put_byte(t.out, '\n')
			}
			if item.array != tape.NO_NODE {
				put_comments(t, item.array, .Comment, level)
			}
			put_comments(t, item.value, .Comment, level)
			put_indent(t, level)
			put_str(t, "[[" if item.element else "[")
			write.put(t.out, t.path[:])
			put_str(t, "]]" if item.element else "]")
			put_tail(t, item.value)
			write.put_byte(t.out, '\n')
			t.wrote = true
		}
		if !put_table(t, item.value, &stack, len(stack)) {
			return
		}
	}
}

// Opens the children of container `at` as written (`.Group`), refusing partial containers.
@(private = "file")
open_children :: proc(t: ^Writing, at: tape.Node_Index) -> (c: tape.Children, ok: bool) {
	if t.w.nodes[at].kind >= .Array && t.w.nodes[at].spelling & tape.CONTAINER_PARTIAL != 0 {
		t.w.err = write.Refused{at, .Partial}
		return {}, false
	}
	p: tape.Presence
	aerr: runtime.Allocator_Error
	c, p, aerr = tape.children(t.reader, at, t.w.allocator, .Group)
	if aerr != nil {
		t.w.err = aerr
		return {}, false
	}
	if p != .Found {
		tape.destroy_children(&c)
		if p == .Not_Loaded {
			t.w.err = write.Refused{at, .Partial}
		}
		return {}, false
	}
	return c, true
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
@(private)
put_table_member :: #force_inline proc(t: ^Writing, m: Member, level: int) -> bool {
	deferred, listed := defer_table(t, m)
	return listed && (deferred || put_member(t, m, level))
}

// Lists the member `m` of a table as a table still to be written when it is written under a header: an object that is
// not in braces or dotted, or an array of objects, each a table of the array. False with the error set when memory or
// a partial container is refused.
@(private)
defer_table :: proc(t: ^Writing, m: Member) -> (deferred, ok: bool) {
	kind := t.w.nodes[m.value].kind
	via_lo := len(t.via)
	st := tape.style(t.w.doc, m.value) if t.styled else .None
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

// Writes member `m` of a table as a line at indent `level`: its comments, its key, its value in line, or for a table of
// dotted keys each of its members iteratively on a heap stack so deep dotted keys never recurse on the call stack.
@(private)
put_member :: proc(t: ^Writing, m: Member, level: int) -> bool {
	if is_dotted(t, m.value) {
		return put_dotted_member(t, m, level)
	}
	put_comments(t, m.value, .Comment, level)
	put_indent(t, level)
	write.put(t.out, t.dots[:])
	if !spell_key(t, m.key) {
		return false
	}
	write.put(t.out, t.key)
	put_str(t, " = ")
	// A scalar opens no container, so it takes no walk of its own.
	if !(put_scalar(t, m.value) if t.w.nodes[m.value].kind < .Array else put_inline(t, m.value, level)) {
		return false
	}
	put_tail(t, m.value)
	write.put_byte(t.out, '\n')
	t.wrote = true
	return true
}

// Writes a dotted-key table member `m` iteratively on a heap stack so deep dotted keys never recurse on the call stack.
@(private)
put_dotted_member :: proc(t: ^Writing, m: Member, level: int) -> bool {
	dstack: [dynamic]Dotted_Frame
	dstack.allocator = t.w.allocator
	dots_base, members_base := len(t.dots), len(t.members)
	defer {
		delete(dstack)
		release(t, members_base)
		resize(&t.dots, dots_base)
	}
	cur := m
	for {
		if !spell_key(t, cur.key) {
			return false
		}
		put_comments(t, cur.value, .Comment, level)
		dots_len := len(t.dots)
		if !push_slice(t, &t.dots, t.key) || !push_val(t, &t.dots, u8('.')) {
			return false
		}
		lo, hi, ok := collect(t, cur.value, true)
		if !ok || !push_val(t, &dstack, Dotted_Frame{lo = lo, cur = lo, hi = hi, dots_len = dots_len}) {
			return false
		}
		for len(dstack) > 0 {
			f := &dstack[len(dstack) - 1]
			if f.cur == f.hi {
				resize(&t.dots, f.dots_len)
				release(t, f.lo)
				pop(&dstack)
				continue
			}
			inner := t.members[f.cur]
			f.cur += 1
			deferred, listed := defer_table(t, inner)
			if !listed {
				return false
			}
			if deferred {
				continue
			}
			if is_dotted(t, inner.value) {
				cur = inner
				break
			}
			if !put_member(t, inner, level) {
				return false
			}
		}
		if len(dstack) == 0 {
			return true
		}
	}
}

// Whether the array at `at` holds objects and nothing else, at least one.
@(private)
all_tables :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	c, ok_c := open_children(t, at)
	if !ok_c {
		return false
	}
	defer tape.destroy_children(&c)
	any := false
	for {
		_, value, p := tape.next_child(t.reader, &c, .Group)
		if p != .Found {
			return any
		}
		if t.w.nodes[value].kind != .Object {
			return false
		}
		any = true
	}
}

// Whether every member of the table at `at` is itself written under a header, so that a header of the table says
// nothing its subtables' do not.
@(private)
only_tables :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	lo, hi, ok := collect(t, at, false)
	if !ok {
		return false
	}
	defer release(t, lo)
	for m in t.members[lo:hi] {
		kind := t.w.nodes[m.value].kind
		st := tape.style(t.w.doc, m.value) if t.styled else .None
		if kind == .Object && st != .Flow && st != .Dotted {
			continue
		}
		if kind == .Array && st != .Flow && all_tables(t, m.value) {
			continue
		}
		return false
	}
	return true
}

// Appends the children of the container at `at` to `members`, `lo` to `hi`, and under `sort_keys` orders those of an
// object by their keys' texts, which it holds as copies. Refuses duplicate keys in non-TOML objects.
@(private)
collect :: proc(t: ^Writing, at: tape.Node_Index, object: bool) -> (lo, hi: int, ok: bool) {
	lo = len(t.members)
	c, ok_c := open_children(t, at)
	if !ok_c {
		return lo, lo, false
	}
	defer tape.destroy_children(&c)
	for {
		key, value, p := tape.next_child(t.reader, &c, .Group)
		if p != .Found {
			break
		}
		if !push_val(t, &t.members, Member{key = key, value = value}) {
			return lo, lo, false
		}
	}
	hi = len(t.members)
	if object && t.sort {
		for &m in t.members[lo:hi] {
			if m.key == tape.NO_NODE || t.w.nodes[m.key].kind > .Plain {
				refuse(t, m.key if m.key != tape.NO_NODE else at)
				return lo, hi, false
			}
			s, good := write.text_of(&t.w, m.key)
			if !good {
				return lo, hi, false
			}
			aerr: runtime.Allocator_Error
			if m.name, aerr = strings.clone(s, t.w.allocator); aerr != nil {
				t.w.err = aerr
				return lo, hi, false
			}
		}
		slice.stable_sort_by(t.members[lo:hi], proc(a, b: Member) -> bool {return a.name < b.name})
		if !t.toml {
			for i in lo + 1 ..< hi {
				if t.members[i].name == t.members[i - 1].name {
					refuse(t, t.members[i].key)
					return lo, hi, false
				}
			}
		}
	} else if object && !t.toml && hi - lo > 1 && !check_no_dups(t, at, lo, hi) {
		return lo, hi, false
	}
	return lo, hi, true
}

// Drops the members from `lo` on and the key texts they hold.
@(private)
release :: proc(t: ^Writing, lo: int) {
	for m in t.members[lo:] {
		delete(m.name, t.w.allocator)
	}
	resize(&t.members, lo)
}

// Writes the value at `at` in line: a scalar, a table in braces or an array in brackets, with a stack of its own.
@(private)
put_inline :: proc(t: ^Writing, at: tape.Node_Index, level: int) -> bool {
	stack: [dynamic]Inline_Frame
	stack.allocator = t.w.allocator
	base := len(t.members)
	defer {
		release(t, base)
		for f in stack {
			delete(f.outer)
		}
		delete(stack)
	}
	next := at
	for {
		kind := t.w.nodes[next].kind
		inside, in_broken := level, false
		if len(stack) > 0 {
			up := stack[len(stack) - 1]
			in_broken = up.broken
			inside = up.level + 1 if in_broken else up.level
		}
		if next != at && !in_broken {
			skip_comments(t, next)
		}
		if kind >= .Array {
			lo, hi, ok := collect(t, next, kind == .Object)
			if !ok {
				return false
			}
			// A table in braces holds a comment between its members in a text of TOML 1.1, which has a line for each.
			broken := (kind == .Array || kind == .Object && t.v11) && has_notes(t, next, lo, hi)
			frame := Inline_Frame{lo = lo, cur = lo, hi = hi, node = next, last = tape.NO_NODE, level = inside, object = kind == .Object, first = true, broken = broken}
			if len(t.dots) > 0 {
				frame.outer = t.dots
				t.dots = make([dynamic]u8, t.w.allocator)
			}
			if !push_val(t, &stack, frame) {
				return false
			}
			write.put_byte(t.out, '{' if kind == .Object else '[')
			if broken {
				write.put_byte(t.out, '\n')
			}
		} else if !put_scalar(t, next) {
			return false
		}
		// The next value of the innermost container that has one, or the end of the value.
		for {
			if len(stack) == 0 {
				return true
			}
			f := &stack[len(stack) - 1]
			if f.last != tape.NO_NODE {
				write.put_byte(t.out, ',')
				put_tail(t, f.last)
				write.put_byte(t.out, '\n')
				f.last = tape.NO_NODE
			}
			if f.cur == f.hi {
				if f.broken {
					put_comments(t, f.node, .Comment_Foot, f.level + 1)
					put_indent(t, f.level)
				} else {
					for fact in comments_of(t, f.node) {
						if fact.kind == .Comment_Foot {
							t.skipped += {.Comment_Foot}
						}
					}
				}
				if f.dotted {
					resize(&t.dots, f.dots_len)
				} else {
					write.put_byte(t.out, '}' if f.object else ']')
					if f.outer != nil {
						delete(t.dots)
						t.dots = f.outer
					}
				}
				release(t, f.lo)
				pop(&stack)
				continue
			}
			m := t.members[f.cur]
			f.cur += 1
			if f.broken {
				put_comments(t, m.value, .Comment, f.level + 1)
				put_indent(t, f.level + 1)
				f.last = m.value
			} else if !f.first {
				put_str(t, ", ")
			}
			f.first = false
			if f.object {
				if !spell_key(t, m.key) {
					return false
				}
				if is_dotted(t, m.value) {
					// The members of a table of dotted keys stand in this one's, each under the key and a point.
					dots_len := len(t.dots)
					if !push_slice(t, &t.dots, t.key) || !push_val(t, &t.dots, u8('.')) {
						return false
					}
					lo, hi, ok := collect(t, m.value, true)
					if !ok || !push_val(t, &stack, Inline_Frame{lo = lo, cur = lo, hi = hi, node = m.value, last = tape.NO_NODE, level = f.level, object = true, first = true, dotted = true, dots_len = dots_len}) {
						return false
					}
					// The separator before the first of them is written, so each after it takes its own.
					continue
				}
				write.put(t.out, t.dots[:])
				write.put(t.out, t.key)
				put_str(t, " = ")
			}
			next = m.value
			break
		}
	}
}

// Whether the object at `at` is written as dotted keys: it was, and it holds more than itself.
@(private)
is_dotted :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	return t.styled && t.w.nodes[at].kind == .Object && t.w.nodes[at].n > 1 && tape.style(t.w.doc, at) == .Dotted
}
