package toml

import "base:intrinsics"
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
HELD :: tape.COMMENTS + {.Style, .Tag, .Tag_Number}

// Guaranteed writable bytes ahead of `p` on the register-hoisted `write_tables_fast` path.
@(private = "file")
WRITE_SLOP :: 512
#assert(WRITE_SLOP <= write.ROOM_MAX)

// Writes value `opts.node` of `doc`, a document of any format, as a text of `spec` in a buffer from `allocator` that
// the caller owns. The value must be an object. Returns the kinds of the facts `doc` holds that the text does not: a
// comment on an element of an array or a member of a table in braces is not written, nor is any fact but comments,
// styles and date-time tags. A value with no TOML spelling is `Refused` with its node: a null, a number with no
// decimal text, a key that is a container, a duplicate key, and a root that is no object. `indent` and `tab` indent
// each level of table by that much, `sort_keys` writes the members of each table in the order of their keys' texts,
// and `ascii` escapes non-ASCII code points in strings and keys. `framing` has no meaning and is `Bad_Option`.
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
	if opts.format != nil || opts.framing != .None || opts.grow_header || len(opts.header) > 0 {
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

@(private, rodata)
TABS := [255]u8{0 ..< 255 = ' '}

// Register-hoisted `(buf, p, limit)` emitter for native un-held TOML documents with no indent, no key sorting, and no
// explicit `.Tag` facts. Handles plain scalar lines, flat inline containers, and AoT headers via direct memory copies,
// delegating commented nodes, complex scalars, and nested inline/dotted containers to the general helpers.
@(private = "file")
write_tables_fast :: proc(t: ^Writing, root: tape.Node_Index, allocator: runtime.Allocator, $COMMENTS: bool) #no_bounds_check {
	oom_buf: [WRITE_SLOP]u8 = ---
	oom_ptr := &oom_buf[0]
	out := t.out
	doc := t.w.doc
	nodes := t.w.nodes
	src := raw_data(doc.src)
	max_fact_node: tape.Node_Index
	when COMMENTS {
		if len(doc.facts) > 0 {
			max_fact_node = doc.facts[len(doc.facts) - 1].node
		}
	}

	range_has_facts :: proc "contextless" (doc: ^tape.Document, lo, hi: tape.Node_Index) -> bool #no_bounds_check {
		facts := doc.facts
		l, r := 0, len(facts)
		for l < r {
			m := int(uint(l + r) >> 1)
			if facts[m].node < lo {
				l = m + 1
			} else {
				r = m
			}
		}
		return l < len(facts) && facts[l].node < hi
	}
	_ = range_has_facts

	buf_reload :: #force_inline proc "contextless" (out: ^write.Out, oom: [^]u8) -> (buf, p, limit: [^]u8) #no_bounds_check {
		if intrinsics.expect(out.err != nil || out.buf == nil, false) {
			return oom, oom, oom
		}
		return out.buf, out.buf[out.cursor:], out.buf[max(out.size - WRITE_SLOP, 0):]
	}
	buf_grow :: #force_no_inline proc(out: ^write.Out, oom, buf, p: [^]u8, need: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		if intrinsics.expect(out.err != nil, false) {
			return oom, oom, oom
		}
		out.cursor = int(intrinsics.ptr_sub(p, buf))
		q := write.room(out, need)
		if intrinsics.expect(q == nil, false) {
			return oom, oom, oom
		}
		return out.buf, q, out.buf[max(out.size - WRITE_SLOP, 0):]
	}
	buf_sync :: #force_inline proc "contextless" (out: ^write.Out, buf, p: [^]u8) {
		if out.err == nil {
			out.cursor = int(intrinsics.ptr_sub(p, buf))
		}
	}

	is_flat_obj :: proc "contextless" (doc: ^tape.Document, nodes: [^]tape.Node, at: tape.Node_Index) -> bool #no_bounds_check {
		if nodes[at].spelling & tape.CONTAINER_PARTIAL != 0 {
			return false
		}
		end := at + tape.Node_Index(nodes[at].n)
		for k := at + 1; k < end; {
			val := tape.node_after(doc, k)
			if nodes[val].kind >= .Array {
				return false
			}
			k = tape.node_after(doc, val)
		}
		return true
	}

	put_key_fast :: #force_inline proc(
		t: ^Writing,
		out: ^write.Out,
		oom: [^]u8,
		nodes: [^]tape.Node,
		src: [^]u8,
		key: tape.Node_Index,
		buf0, p0, limit0: [^]u8,
	) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
		buf, p, limit = buf0, p0, limit0
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = buf_grow(out, oom, buf, p, WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		kn := &nodes[key]
		if intrinsics.expect(kn.kind <= .Plain && kn.spelling & tape.SPELLING_QUOTED == 0 && kn.n <= 200, true) {
			klen := int(kn.n)
			intrinsics.mem_copy_non_overlapping(p, src[kn.lo:], klen)
			p = p[klen:]
			p[0], p[1], p[2] = ' ', '=', ' '
			return buf, p[3:], limit, true
		}
		buf_sync(out, buf, p)
		if !spell_key(t, key) {
			return buf, p, limit, false
		}
		write.put(out, t.key)
		put_str(t, " = ")
		buf, p, limit = buf_reload(out, oom)
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = buf_grow(out, oom, buf, p, WRITE_SLOP)
		}
		return buf, p, limit, out.err == nil && t.w.err == nil
	}

	put_val_fast :: #force_inline proc(
		t: ^Writing,
		out: ^write.Out,
		oom: [^]u8,
		nodes: [^]tape.Node,
		src: [^]u8,
		val: tape.Node_Index,
		buf0, p0, limit0: [^]u8,
	) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
		buf, p, limit = buf0, p0, limit0
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = buf_grow(out, oom, buf, p, WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		vn := &nodes[val]
		vkind := vn.kind
		if vkind == .String && (vn.spelling & SPELLING_CLEAN_QUOTED) == SPELLING_CLEAN_QUOTED && vn.n <= 240 {
			slen := int(vn.n) + 2
			intrinsics.mem_copy_non_overlapping(p, src[vn.lo - 1:], slen)
			return buf, p[slen:], limit, true
		}
		if vkind == .String && (vn.spelling & tape.TEXT_STYLE) == tape.STYLE_DATED && vn.n <= 64 {
			if t.v11 || vn.n == 10 || (vn.n > 16 && src[vn.lo + 16] == ':') {
				dlen := int(vn.n)
				intrinsics.mem_copy_non_overlapping(p, src[vn.lo:], dlen)
				return buf, p[dlen:], limit, true
			}
		}
		if vkind == .Number && (vn.spelling & tape.NUMBER_KIND) == u16(Number_Spelling.Plain) && vn.n <= 64 {
			nlen := int(vn.n)
			intrinsics.mem_copy_non_overlapping(p, src[vn.lo:], nlen)
			return buf, p[nlen:], limit, true
		}
		if vkind == .True {
			p[0], p[1], p[2], p[3] = 't', 'r', 'u', 'e'
			return buf, p[4:], limit, true
		}
		if vkind == .False {
			p[0], p[1], p[2], p[3], p[4] = 'f', 'a', 'l', 's', 'e'
			return buf, p[5:], limit, true
		}
		buf_sync(out, buf, p)
		if !put_scalar(t, val) {
			return buf, p, limit, false
		}
		buf, p, limit = buf_reload(out, oom)
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = buf_grow(out, oom, buf, p, WRITE_SLOP)
		}
		return buf, p, limit, out.err == nil && t.w.err == nil
	}

	put_flat_obj_fast :: #force_inline proc(
		t: ^Writing,
		out: ^write.Out,
		oom: [^]u8,
		doc: ^tape.Document,
		nodes: [^]tape.Node,
		src: [^]u8,
		at: tape.Node_Index,
		buf0, p0, limit0: [^]u8,
	) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
		buf, p, limit = buf0, p0, limit0
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = buf_grow(out, oom, buf, p, WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		p[0] = '{'
		p = p[1:]
		end := at + tape.Node_Index(nodes[at].n)
		first := true
		for k := at + 1; k < end; {
			key := k
			val := tape.node_after(doc, key)
			k = tape.node_after(doc, val)
			if !first {
				p[0], p[1] = ',', ' '
				p = p[2:]
			}
			first = false
			buf, p, limit, ok = put_key_fast(t, out, oom, nodes, src, key, buf, p, limit)
			if !ok {
				return buf, p, limit, false
			}
			buf, p, limit, ok = put_val_fast(t, out, oom, nodes, src, val, buf, p, limit)
			if !ok {
				return buf, p, limit, false
			}
		}
		p[0] = '}'
		return buf, p[1:], limit, true
	}

	put_inline_container_fast :: #force_no_inline proc(
		t: ^Writing,
		out: ^write.Out,
		oom: [^]u8,
		doc: ^tape.Document,
		nodes: [^]tape.Node,
		src: [^]u8,
		key, val, max_fact: tape.Node_Index,
		buf0, p0, limit0: [^]u8,
	) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
		buf, p, limit = buf0, p0, limit0
		vn := &nodes[val]
		no_comments := true
		when COMMENTS {
			if val <= max_fact && range_has_facts(doc, val, val + tape.Node_Index(vn.n)) {
				no_comments = false
			}
		} else {
			_ = max_fact
		}
		if no_comments && vn.spelling & tape.CONTAINER_PARTIAL == 0 {
			if vn.kind == .Object && (!t.styled || tape.style(doc, val) != .Dotted) && is_flat_obj(doc, nodes, val) {
				buf, p, limit, ok = put_key_fast(t, out, oom, nodes, src, key, buf, p, limit)
				if !ok {
					return buf, p, limit, false
				}
				buf, p, limit, ok = put_flat_obj_fast(t, out, oom, doc, nodes, src, val, buf, p, limit)
				if !ok {
					return buf, p, limit, false
				}
				p[0] = '\n'
				t.wrote = true
				return buf, p[1:], limit, true
			}
			if vn.kind == .Array {
				end := val + tape.Node_Index(vn.n)
				can_fast := true
				for e := val + 1; e < end; e = tape.node_after(doc, e) {
					ek := nodes[e].kind
					if ek >= .Array && (ek != .Object || !is_flat_obj(doc, nodes, e)) {
						can_fast = false
						break
					}
				}
				if can_fast {
					buf, p, limit, ok = put_key_fast(t, out, oom, nodes, src, key, buf, p, limit)
					if !ok {
						return buf, p, limit, false
					}
					p[0] = '['
					p = p[1:]
					first := true
					for e := val + 1; e < end; e = tape.node_after(doc, e) {
						if !first {
							p[0], p[1] = ',', ' '
							p = p[2:]
						}
						first = false
						if nodes[e].kind < .Array {
							buf, p, limit, ok = put_val_fast(t, out, oom, nodes, src, e, buf, p, limit)
						} else {
							buf, p, limit, ok = put_flat_obj_fast(t, out, oom, doc, nodes, src, e, buf, p, limit)
						}
						if !ok {
							return buf, p, limit, false
						}
					}
					p[0], p[1] = ']', '\n'
					t.wrote = true
					return buf, p[2:], limit, true
				}
			}
		}
		buf_sync(out, buf, p)
		if !put_member(t, Member{key = key, value = val}, 0) {
			return buf, p, limit, false
		}
		buf, p, limit = buf_reload(out, oom)
		return buf, p, limit, out.err == nil && t.w.err == nil
	}

	put_table_fast :: proc(
		t: ^Writing,
		at: tape.Node_Index,
		stack: ^[dynamic]Table_Frame,
		out: ^write.Out,
		oom: [^]u8,
		doc: ^tape.Document,
		nodes: [^]tape.Node,
		src: [^]u8,
		max_fact: tape.Node_Index,
		buf0, p0, limit0: [^]u8,
	) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
		buf, p, limit = buf0, p0, limit0
		path_to, first, via_to := len(t.path), len(t.pending), len(t.via)
		at_n := &nodes[at]
		if intrinsics.expect(at_n.kind != .Object || at_n.spelling & tape.CONTAINER_PARTIAL != 0, false) {
			buf_sync(out, buf, p)
			ok = put_table(t, at, stack, 0)
			buf, p, limit = buf_reload(out, oom)
			return buf, p, limit, ok
		}
		end := at + tape.Node_Index(at_n.n)
		for k := at + 1; k < end; {
			key := k
			val := tape.node_after(doc, key)
			k = tape.node_after(doc, val)
			vn := &nodes[val]
			vkind := vn.kind
			if intrinsics.expect(vkind < .Array, true) {
				when COMMENTS {
					if intrinsics.expect(val <= max_fact && len(tape.facts_of(doc, val)) > 0, false) {
						buf_sync(out, buf, p)
						if !put_member(t, Member{key = key, value = val}, 0) {
							return buf, p, limit, false
						}
						buf, p, limit = buf_reload(out, oom)
						continue
					}
				}
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = buf_grow(out, oom, buf, p, WRITE_SLOP)
					if out.err != nil {
						return buf, p, limit, false
					}
				}
				kn := &nodes[key]
				if intrinsics.expect(kn.kind <= .Plain && kn.spelling & tape.SPELLING_QUOTED == 0 && kn.n <= 200, true) {
					klen := int(kn.n)
					intrinsics.mem_copy_non_overlapping(p, src[kn.lo:], klen)
					p = p[klen:]
					p[0], p[1], p[2] = ' ', '=', ' '
					p = p[3:]
				} else {
					buf_sync(out, buf, p)
					if !spell_key(t, key) {
						return buf, p, limit, false
					}
					write.put(out, t.key)
					put_str(t, " = ")
					buf, p, limit = buf_reload(out, oom)
					if uintptr(p) > uintptr(limit) {
						buf, p, limit = buf_grow(out, oom, buf, p, WRITE_SLOP)
					}
				}
				if vkind == .String && (vn.spelling & SPELLING_CLEAN_QUOTED) == SPELLING_CLEAN_QUOTED && vn.n <= 240 {
					slen := int(vn.n) + 2
					intrinsics.mem_copy_non_overlapping(p, src[vn.lo - 1:], slen)
					p[slen] = '\n'
					p = p[slen + 1:]
					t.wrote = true
					continue
				}
				if vkind == .Number && (vn.spelling & tape.NUMBER_KIND) == u16(Number_Spelling.Plain) && vn.n <= 64 {
					nlen := int(vn.n)
					intrinsics.mem_copy_non_overlapping(p, src[vn.lo:], nlen)
					p[nlen] = '\n'
					p = p[nlen + 1:]
					t.wrote = true
					continue
				}
				if vkind == .True {
					p[0], p[1], p[2], p[3], p[4] = 't', 'r', 'u', 'e', '\n'
					p = p[5:]
					t.wrote = true
					continue
				}
				if vkind == .False {
					p[0], p[1], p[2], p[3], p[4], p[5] = 'f', 'a', 'l', 's', 'e', '\n'
					p = p[6:]
					t.wrote = true
					continue
				}
				buf_sync(out, buf, p)
				if !put_scalar(t, val) {
					return buf, p, limit, false
				}
				write.put_byte(out, '\n')
				t.wrote = true
				buf, p, limit = buf_reload(out, oom)
				continue
			}
			// Container value: inline array/table, dotted table, or deferred section/AoT.
			deferred, listed := defer_table(t, Member{key = key, value = val})
			if !listed {
				buf_sync(out, buf, p)
				return buf, p, limit, false
			}
			if deferred {
				continue
			}
			buf, p, limit, ok = put_inline_container_fast(t, out, oom, doc, nodes, src, key, val, max_fact, buf, p, limit)
			if !ok {
				return buf, p, limit, false
			}
		}
		when COMMENTS {
			if at != t.root && intrinsics.expect(at <= max_fact && len(tape.facts_of(doc, at)) > 0, false) {
				buf_sync(out, buf, p)
				put_comments(t, at, .Comment_Foot, 0)
				buf, p, limit = buf_reload(out, oom)
			}
		}
		if len(t.pending) == first {
			return buf, p, limit, true
		}
		if !push_val(t, stack, Table_Frame{lo = first, cursor = first, end = len(t.pending), path_to = path_to, via_to = via_to}) {
			buf_sync(out, buf, p)
			return buf, p, limit, false
		}
		return buf, p, limit, true
	}

	stack: [dynamic]Table_Frame
	stack.allocator = allocator
	defer delete(stack)

	when COMMENTS {
		if put_comments(t, root, .Comment, 0) {
			write.put_byte(out, '\n')
		}
	}
	buf, p, limit := buf_reload(out, oom_ptr)
	ok: bool
	buf, p, limit, ok = put_table_fast(t, root, &stack, out, oom_ptr, doc, nodes, src, max_fact_node, buf, p, limit)
	if !ok {
		return
	}
	for len(stack) > 0 && t.w.err == nil && out.err == nil {
		f := &stack[len(stack) - 1]
		if f.cursor == f.end {
			resize(&t.pending, f.lo)
			resize(&t.path, f.path_to)
			resize(&t.via, f.via_to)
			pop(&stack)
			continue
		}
		item := &t.pending[f.cursor]
		elem_node: tape.Node_Index
		arr_node := tape.NO_NODE
		is_elem: bool
		if item.aot {
			if !item.aot_started {
				resize(&t.path, f.path_to)
				if (len(t.path) > 0 && !push_val(t, &t.path, u8('.'))) || !push_slice(t, &t.path, t.via[item.via_lo:item.via_hi]) || !spell_key(t, item.key) || !push_slice(t, &t.path, t.key) {
					buf_sync(out, buf, p)
					return
				}
				arr_node = item.array
				item.aot_started = true
			}
			elem_node = item.next_elem
			item.next_elem = tape.node_after(doc, elem_node)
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
				buf_sync(out, buf, p)
				return
			}
		}
		implicit_skip := t.styled && tape.style(doc, elem_node) == .Implicit && only_tables(t, elem_node)
		if t.w.err != nil {
			buf_sync(out, buf, p)
			return
		}
		if !implicit_skip {
			header_commented := false
			when COMMENTS {
				if (arr_node != tape.NO_NODE && arr_node <= max_fact_node && len(tape.facts_of(doc, arr_node)) > 0) || (elem_node <= max_fact_node && len(tape.facts_of(doc, elem_node)) > 0) {
					header_commented = true
				}
			} else {
				_ = arr_node
			}
			if header_commented {
				buf_sync(out, buf, p)
				if t.wrote {
					write.put_byte(out, '\n')
				}
				if arr_node != tape.NO_NODE {
					put_comments(t, arr_node, .Comment, 0)
				}
				put_comments(t, elem_node, .Comment, 0)
				put_str(t, "[[" if is_elem else "[")
				write.put(out, t.path[:])
				put_str(t, "]]" if is_elem else "]")
				put_tail(t, elem_node)
				write.put_byte(out, '\n')
				buf, p, limit = buf_reload(out, oom_ptr)
			} else if plen := len(t.path); intrinsics.expect(plen <= 240, true) {
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = buf_grow(out, oom_ptr, buf, p, WRITE_SLOP)
					if out.err != nil {
						return
					}
				}
				if t.wrote {
					p[0] = '\n'
					p = p[1:]
				}
				p[0] = '['
				p = p[1:]
				if is_elem {
					p[0] = '['
					p = p[1:]
				}
				intrinsics.mem_copy_non_overlapping(p, raw_data(t.path), plen)
				p = p[plen:]
				p[0] = ']'
				p = p[1:]
				if is_elem {
					p[0] = ']'
					p = p[1:]
				}
				p[0] = '\n'
				p = p[1:]
			} else {
				buf_sync(out, buf, p)
				if t.wrote {
					write.put_byte(out, '\n')
				}
				put_str(t, "[[" if is_elem else "[")
				write.put(out, t.path[:])
				put_str(t, "]]\n" if is_elem else "]\n")
				buf, p, limit = buf_reload(out, oom_ptr)
			}
			t.wrote = true
		}
		buf, p, limit, ok = put_table_fast(t, elem_node, &stack, out, oom_ptr, doc, nodes, src, max_fact_node, buf, p, limit)
		if !ok {
			return
		}
	}
	buf_sync(out, buf, p)
	when COMMENTS {
		if t.w.err == nil && out.err == nil {
			put_comments(t, root, .Comment_Foot, 0)
		}
	}
}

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
		item := &t.pending[f.cursor]
		elem_node: tape.Node_Index
		arr_node := tape.NO_NODE
		is_elem: bool
		if item.aot {
			if !item.aot_started {
				resize(&t.path, f.path_to)
				if (len(t.path) > 0 && !push_val(t, &t.path, u8('.'))) || !push_slice(t, &t.path, t.via[item.via_lo:item.via_hi]) || !spell_key(t, item.key) || !push_slice(t, &t.path, t.key) {
					return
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
				return
			}
		}
		level := len(stack) - 1
		implicit_skip := t.styled && tape.style(t.w.doc, elem_node) == .Implicit && only_tables(t, elem_node)
		if t.w.err != nil {
			return
		}
		if !implicit_skip {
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
			t.wrote = true
		}
		if !put_table(t, elem_node, &stack, len(stack)) {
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

// Writes member `m` of a table as a line at indent `level`: its comments, its key, its value in line, or for a table of
// dotted keys each of its members iteratively on a heap stack so deep dotted keys never recurse on the call stack.
@(private)
put_member :: proc(t: ^Writing, m: Member, level: int) -> bool {
	if is_dotted(t, m.value) {
		return put_dotted_member(t, m, level)
	}
	put_comments(t, m.value, .Comment, level)
	put_indent(t, level)
	if len(t.dots) > 0 {
		write.put(t.out, t.dots[:])
	}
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
all_tables :: proc(t: ^Writing, at: tape.Node_Index) -> bool #no_bounds_check {
	n := &t.w.nodes[at]
	if t.toml && n.spelling & tape.CONTAINER_PARTIAL == 0 {
		end := at + tape.Node_Index(n.n)
		if at + 1 >= end {
			return false
		}
		for e := at + 1; e < end; e = tape.node_after(t.w.doc, e) {
			if t.w.nodes[e].kind != .Object {
				return false
			}
		}
		return true
	}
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
collect :: proc(t: ^Writing, at: tape.Node_Index, object: bool) -> (lo, hi: int, ok: bool) #no_bounds_check {
	lo = len(t.members)
	if t.toml && t.w.nodes[at].spelling & tape.CONTAINER_PARTIAL == 0 {
		end := at + tape.Node_Index(t.w.nodes[at].n)
		if t.w.nodes[at].kind == .Object {
			for k := at + 1; k < end; {
				key := k
				val := tape.node_after(t.w.doc, key)
				k = tape.node_after(t.w.doc, val)
				if !push_val(t, &t.members, Member{key = key, value = val}) {
					return lo, lo, false
				}
			}
		} else {
			for e := at + 1; e < end; e = tape.node_after(t.w.doc, e) {
				if !push_val(t, &t.members, Member{key = tape.NO_NODE, value = e}) {
					return lo, lo, false
				}
			}
		}
	} else {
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
	if t.sort {
		for m in t.members[lo:] {
			delete(m.name, t.w.allocator)
		}
	}
	resize(&t.members, lo)
}

// Writes the value at `at` in line: a scalar, a table in braces or an array in brackets, reusing `t.inline_stack`.
@(private)
put_inline :: proc(t: ^Writing, at: tape.Node_Index, level: int) -> bool #no_bounds_check {
	// Fast path for flat inline arrays of scalars (e.g. `dependencies = ["a", "b"]`) with no comments/dotted prefix.
	if t.toml && !t.comments && len(t.dots) == 0 && t.w.nodes[at].kind == .Array && t.w.nodes[at].spelling & tape.CONTAINER_PARTIAL == 0 {
		end := at + tape.Node_Index(t.w.nodes[at].n)
		flat := true
		for e := at + 1; e < end; e = tape.node_after(t.w.doc, e) {
			if t.w.nodes[e].kind >= .Array {
				flat = false
				break
			}
		}
		if flat {
			write.put_byte(t.out, '[')
			first := true
			for e := at + 1; e < end; e = tape.node_after(t.w.doc, e) {
				if !first {
					put_str(t, ", ")
				}
				first = false
				if !put_scalar(t, e) {
					return false
				}
			}
			write.put_byte(t.out, ']')
			return true
		}
	}

	stack := &t.inline_stack
	stack_base := len(stack^)
	base := len(t.members)
	defer {
		release(t, base)
		for f in stack^[stack_base:] {
			delete(f.outer)
		}
		resize(stack, stack_base)
	}
	next := at
	for {
		kind := t.w.nodes[next].kind
		inside, in_broken := level, false
		if len(stack^) > stack_base {
			up := stack^[len(stack^) - 1]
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
			if !push_val(t, stack, frame) {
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
			if len(stack^) == stack_base {
				return true
			}
			f := &stack^[len(stack^) - 1]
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
				} else if t.comments {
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
				pop(stack)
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
					if !ok || !push_val(t, stack, Inline_Frame{lo = lo, cur = lo, hi = hi, node = m.value, last = tape.NO_NODE, level = f.level, object = true, first = true, dotted = true, dots_len = dots_len}) {
						return false
					}
					// The separator before the first of them is written, so each after it takes its own.
					continue
				}
				if len(t.dots) > 0 {
					write.put(t.out, t.dots[:])
				}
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
