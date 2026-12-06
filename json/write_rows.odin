package json

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// The write of a document read whole as JSON, JSONC or JSON5, with no table: its rows in document order, each container
// closed where its subtree ends, on a stack of its own. `rows_run` holds the common case, calls nothing, and copies each
// token from the source in 16-byte blocks over chunks of rows the output's room holds. `rows_rare` and `rows_close`
// write each row it stops at: a long token, a deep line, a row whose block copy would read past the source, a string
// the target respells. A document with facts the target writes ends a chunk before each value that holds one, and
// before the close of each container that holds a foot or inline comment. `rows_fact_value` and `rows_fact_close`
// write those as the walk's layout loop does, with their comments.

// The longest token `rows_run` copies.
@(private = "file")
ROW_TOKEN :: 256

// The most indent bytes a line of `rows_run` holds, at least one level of the widest indent.
@(private = "file")
ROW_INDENT :: 1024
#assert(ROW_INDENT / 255 >= 1)

// The levels past the depth its chunk starts at that `rows_run` opens, which bound the indent of a row's lines and so
// the room a row of indented text takes: a separator line, a key and a value of `ROW_TOKEN` bytes, the line of a
// container it opens and of that container's close, and the block a copy or a line stores past its end, within
// `ROOM_MAX` at `ROW_INDENT` bytes of indent.
@(private = "file")
ROW_HEADROOM :: 16
#assert(3 * (ROW_INDENT + 18) + 2 * (ROW_TOKEN + 32) + 8 <= write.ROOM_MAX)

// The room a row of compact text takes, which has no lines: a key and a value, and the bytes of a container that opens
// and closes on the row and of the comma.
@(private = "file")
ROW_ROOM_COMPACT :: 2 * (ROW_TOKEN + 32) + 16

// The fewest rows a chunk is worth starting with, before a sink's buffer is written out to give it room.
@(private = "file")
ROW_CHUNK_MIN :: 16

// The levels the stack of `write_rows` holds in itself. Past them it comes from the write's allocator.
@(private)
ROW_LEVELS :: 64
#assert(ROW_LEVELS > 0, "the stack doubles as it grows")

// An open container: the node its subtree ends before, and its close bracket.
@(private = "file")
Open_Container :: struct {
	end:   tape.Node_Index,
	close: u32,
}

// What a string of the document is to the rows route: `Json` a span between its quotes as written, `Ascii` that too
// where it is all ASCII, which sends any other to the rare path, and `Json5` a span between its own quotes, or a bare
// key, which a plain scalar is not.
@(private)
Rows_Text :: enum {
	Json,
	Ascii,
	Json5,
}

// Precomputed SIMD indent vectors used only when `PRETTY` is true, keeping compact `Rows` free of SIMD spills.
@(private = "file")
Rows_Fill :: struct {
	head:  #simd[16]u8, // a line end and 15 bytes of indent
	comma: #simd[16]u8, // a comma, a line end and 14 bytes of indent
	fill:  #simd[16]u8, // 16 bytes of indent
}

// Where a write of rows stands. `rows_run` holds it in a local, so it keeps all of it in registers.
@(private)
Rows :: struct($PRETTY: bool) {
	p:     [^]u8, // the next byte of the output, in `rows_run`
	stack: [^]Open_Container, // the open containers, over a sentinel that ends at no node
	top:   int,
	limit: int, // the deepest level `rows_run` opens
	end:   tape.Node_Index, // the node the innermost container ends before, in `rows_run` no later than `stop`
	stop:  tape.Node_Index, // the row `rows_run` stops at
	bytes: int, // the indent of level `top`, in `rows_run`
	width: int, // the indent's bytes a level
	after: u32, // 0 at the start and after a key or a separator, 1 after an open bracket, 2 after a value or a close
	fill:  [int(PRETTY)]Rows_Fill,
}

@(private = "file")
make_rows_fill :: #force_inline proc "contextless" (word: u64) -> Rows_Fill {
	when ODIN_ENDIAN == .Little {
		return {
			head  = transmute(#simd[16]u8)[2]u64{(word &~ u64(0xFF)) | u64('\n'), word},
			comma = transmute(#simd[16]u8)[2]u64{(word &~ u64(0xFFFF)) | u64(',') | u64('\n') << 8, word},
			fill  = transmute(#simd[16]u8)[2]u64{word, word},
		}
	} else {
		lanes := transmute([16]u8)[2]u64{word, word}
		fill_v := transmute(#simd[16]u8)lanes
		lanes[0] = '\n'
		head_v := transmute(#simd[16]u8)lanes
		lanes[0], lanes[1] = ',', '\n'
		comma_v := transmute(#simd[16]u8)lanes
		return {head = head_v, comma = comma_v, fill = fill_v}
	}
}

// The first node whose token a block copy may read past the source, so `rows_run` leaves it and every later row to
// the rare path: a token is copied in blocks of 16 bytes, at least 32 bytes, from the byte before its span.
@(private = "file")
rows_copy_end :: proc "contextless" (doc: ^tape.Document) -> tape.Node_Index #no_bounds_check {
	for i := len(doc.nodes); i > 0; i -= 1 {
		t := doc.nodes[i - 1]
		if t.kind < .Array && t.lo + max(u64(t.n), 32) + 32 <= u64(len(doc.src)) {
			return tape.Node_Index(i)
		}
	}
	return 0
}

// Writes the value the walk `w` starts at: `rows_run` over chunks of rows the output's room holds, counting each row at
// the room it takes at most past the closes of the containers open at the chunk's start, so no row tests the room, and
// the rare path for each row it stops at. A chunk starts on a row inside the innermost container. A JSON or JSONC
// document's scalars spell the same in every target, so the rare path writes them as JSON's. With `facts` a chunk ends
// before each value that holds facts and the close of each container that writes some there, and the facts path of
// `spec` writes them.
@(private)
write_rows :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, $PRETTY: bool, $WIDTH: int, $TEXT: Rows_Text, facts: bool, spec: Spec) #no_bounds_check {
	local: [ROW_LEVELS]Open_Container = ---
	r: Rows(PRETTY)
	r.stack = &local[0]
	r.stack[0].end = max(tape.Node_Index)
	held := ROW_LEVELS
	defer hook.free_stack(r.stack, held, ROW_LEVELS, w.allocator)
	width := WIDTH if WIDTH > 0 else l.width
	r.width = width
	when PRETTY {
		r.fill[0] = make_rows_fill(l.fill)
		line_at := ROW_INDENT / width
	} else {
		line_at := max(int)
		row_room :: ROW_ROOM_COMPACT
	}
	r.limit = min(line_at, held - 1)
	nodes, src := w.nodes, raw_data(w.doc.src)
	stop := min(rows_copy_end(w.doc), w.end)
	f := Rows_Facts{spec = spec}
	if facts {
		f.frames.allocator = w.allocator
	}
	defer delete(f.frames)
	i := w.i
	if facts {
		f.row = fact_row(w, i)
	} else {
		f.row = max(tape.Node_Index)
	}
	ok: bool
	i, ok = rows_row(out, w, l, &r, &held, &f, i, TEXT)
	if !ok {
		return
	}
	for r.top > 0 && out.err == nil {
		if facts {
			f.row = fact_row(w, i)
		}
		if r.stack[r.top].end != i && i < stop && r.top <= line_at && l.pending == nil {
			when PRETTY {
				r.limit = min(r.top + ROW_HEADROOM, line_at, held - 1)
				row_room := 3 * (r.limit * width + 18) + 2 * (ROW_TOKEN + 32) + 8
				owed := r.top * (r.top * width + 18)
			} else {
				// The rare path grows the stack, so the limit follows it.
				r.limit = min(line_at, held - 1)
				owed := r.top
			}
			if write.room(out, row_room) == nil || out.err != nil {
				break
			}
			chunk := (out.size - out.cursor - owed) / row_room
			if chunk < ROW_CHUNK_MIN && owed + ROW_CHUNK_MIN * row_room <= out.size {
				// A sink's buffer nearly full would take runs of a few rows each, so it is written out first, unless
				// even an empty one would not hold a chunk.
				write.drain(out)
				if out.err != nil {
					break
				}
				chunk = (out.size - out.cursor - owed) / row_room
			}
			if chunk > 0 {
				r.stop = tape.Node_Index(min(int(i) + chunk, int(stop)))
				if facts {
					r.stop = min(r.stop, f.row, fact_container_end(&f))
				}
				// A chunk ends on a value, since a key is written with its value.
				if nodes[r.stop - 1].role == .Key {
					r.stop -= 1
				}
				if r.stop > i {
					r.p = out.buf[out.cursor:]
					r.end = min(r.stack[r.top].end, r.stop)
					r.bytes = r.top * width
					// What is owed before row `i`, as `after` says.
					when PRETTY {
						if r.after == 2 {
							r.p = line_start(r.p, r.fill[0].comma, r.fill[0].fill, 2 + r.bytes)
						} else if r.after == 1 {
							r.p = line_start(r.p, r.fill[0].head, r.fill[0].fill, 1 + r.bytes)
						}
					} else {
						r.p[0] = ','
						r.p = r.p[int(r.after == 2):]
					}
					r.after = 0
					next := rows_run(&r, nodes, src, i, WIDTH, TEXT)
					out.cursor = int(intrinsics.ptr_sub(r.p, out.buf))
					// A run that stops inside its chunk with nothing owed stops before a row it does not write, and
					// would stop there again.
					stuck := r.after == 0 && next < r.stop
					i = next
					if !stuck {
						continue
					}
				}
			}
		}
		if r.stack[r.top].end == i {
			if facts && (l.pending != nil || fact_container_closes(&f, r.top)) {
				rows_fact_close(out, w, l, &r, &f)
			} else {
				rows_close(out, l, &r)
			}
		} else {
			i, ok = rows_row(out, w, l, &r, &held, &f, i, TEXT)
			if !ok {
				return
			}
		}
	}
	if facts && out.err == nil {
		rows_fact_end(out, w, l, f.spec, PRETTY)
	}
}

// Packs `kind`, `role`, and `spelling` of `t` into a single `u32` (little-endian bit layout).
@(private = "file")
node_word :: #force_inline proc "contextless" (t: ^tape.Node) -> u32 {
	when ODIN_ENDIAN == .Little {
		return (^u32)(&t.kind)^
	} else {
		return u32(t.kind) | u32(t.role) << 8 | u32(t.spelling) << 16
	}
}

// The rows from row `i`, with nothing owed before it, up to `c.stop`, a row and its key at a time. A value is written
// with its key, with no test between. Returns the row it stopped at, and `after` says what is owed before it. It calls
// nothing and holds the cursor in a local, so the loop keeps every value in a register.
@(private = "file")
rows_run :: #force_no_inline proc "contextless" (r: ^Rows($PRETTY), nodes: [^]tape.Node, src: [^]u8, i: tape.Node_Index, $WIDTH: int, $TEXT: Rows_Text) -> tape.Node_Index #no_bounds_check {
	// `kind`, `role` and `spelling` are one word of a node, and a JSON key is a string. The route holds no string a
	// tolerance read, and under `ascii` a string with no ASCII mark goes to the rare path, which respells it.
	when TEXT == .Ascii {
		KEY_MASK :: u32(0xFFFF) | u32(tape.SPELLING_ASCII) << 16
		KEY_WORD :: u32(tape.Kind.String) | u32(tape.Role.Key) << 8 | u32(tape.SPELLING_ASCII) << 16
	} else {
		KEY_MASK :: u32(0xFFFF)
		KEY_WORD :: u32(tape.Kind.String) | u32(tape.Role.Key) << 8
	}
	#assert(tape.SPELLING_QUOTED == 2 && tape.SPELLING_ASCII == 16)
	#assert(tape.Kind.String == tape.Kind(5) && tape.Kind.Plain == tape.Kind(6))
	#assert(offset_of(tape.Node, role) == offset_of(tape.Node, kind) + 1)
	#assert(offset_of(tape.Node, spelling) == offset_of(tape.Node, kind) + 2)
	#assert(u8('[') + 2 == u8(']') && u8('[') | 1 << 5 == u8('{'))
	// Past `Plain` a kind is a container, and one more has bit 3 set.
	#assert(tape.Kind.Plain + tape.Kind(1) == .Array && u8(tape.Kind.Array) + 1 == 8 && u8(tape.Kind.Object) + 1 < 16)
	c := r^
	i := i
	loop: {
		p := c.p
		for {
			t := &nodes[i]
			word := node_word(t)
			if word & KEY_MASK == KEY_WORD {
				// A JSON5 key may be bare, with no quote on either side.
				head := (word >> 17) & 1 when TEXT == .Json5 else u32(1)
				n := t.n + 2 * head
				if !copy_token(p, src[t.lo - u64(head):], n) {
					break
				}
				p = p[n:]
				when PRETTY {
					intrinsics.unaligned_store((^u16le)(p), u16le(':') | u16le(' ') << 8)
					p = p[2:]
				} else {
					p[0] = ':'
					p = p[1:]
				}
				i += 1
				t = &nodes[i]
				word = node_word(t)
			}
			// A string's quotes are the bytes around its span, and of a JSON document's kinds only a string has bit 2.
			// One test takes a container and a string the target must respell: a kind past `Plain`, or under `ascii` a
			// quoted kind with no ASCII mark, or in JSON5 a plain scalar, which is no quoted span.
			quoted := (word >> 2) & 1
			odd := u32(0)
			when TEXT == .Ascii {
				odd = quoted & ~(word >> 20)
			} else when TEXT == .Json5 {
				odd = quoted & (word >> 1)
			}
			if ((word & 0xFF) + 1) >> 3 | odd != 0 {
				// A lax string is rarer than a container, and its test laid out between them delays every open.
				// A container a read kept part of is refused on the rare path.
				if intrinsics.expect(word & 0xFF < u32(tape.Kind.Array) || word >> 16 & u32(tape.CONTAINER_PARTIAL) != 0, false) {
					break
				} else {
					open := '[' | u8(word & 0xFF == u32(tape.Kind.Object)) << 5
					p[0] = open
					if t.n == 1 {
						p[1] = open + 2
						p = p[2:]
					} else {
						if c.top >= c.limit {
							break
						}
						end := i + tape.Node_Index(t.n)
						c.top += 1
						c.stack[c.top] = {end, u32(open) + 2}
						c.end = min(end, c.stop)
						i += 1
						p = p[1:]
						when PRETTY {
							c.bytes += WIDTH if WIDTH > 0 else c.width
						}
						if i >= c.stop {
							// The line of the first child is owed.
							c.after = 1
							break
						}
						when PRETTY {
							p = line_start(p, c.fill[0].head, c.fill[0].fill, 1 + c.bytes)
						}
						continue
					}
				}
			} else {
				n := t.n + 2 * quoted
				if !copy_token(p, src[t.lo - u64(quoted):], n) {
					break
				}
				p = p[n:]
			}
			i += 1
			c.p = p
			if !before_row(&c, i, WIDTH) {
				break loop
			}
			p = c.p
		}
		c.p = p
	}
	r^ = c
	return i
}

// Closes every container that ends before row `i` and writes the separator before that row. Returns false with
// `after` set when `i` is where the chunk stops. `c.end` is held at `c.stop`, so this is the one test a row takes.
@(private = "file")
before_row :: #force_inline proc "contextless" (c: ^Rows($PRETTY), i: tape.Node_Index, $WIDTH: int) -> bool #no_bounds_check {
	p := c.p
	for c.end == i {
		if i >= c.stop {
			c.p = p
			c.after = 2
			return false
		}
		when PRETTY {
			c.bytes -= WIDTH if WIDTH > 0 else c.width
			p = line_start(p, c.fill[0].head, c.fill[0].fill, 1 + c.bytes)
		}
		p[0] = u8(c.stack[c.top].close)
		p = p[1:]
		c.top -= 1
		c.end = min(c.stack[c.top].end, c.stop)
	}
	when PRETTY {
		c.p = line_start(p, c.fill[0].comma, c.fill[0].fill, 2 + c.bytes)
	} else {
		p[0] = ','
		c.p = p[1:]
	}
	return true
}

// Writes row `i` with what is owed before it, with no limit on the room, the depth or the spelling. False with
// `w.err` set when it cannot.
// Invariant: `i` lies within `[w.i, w.end) <= len(w.nodes)` and `1 <= r.top + 1 <= held^` (growing via `grow_stack`).
@(private, cold)
rows_rare :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, r: ^Rows($PRETTY), held: ^int, i: tape.Node_Index, $SPEC: Spec) -> bool #no_bounds_check {
	t := w.nodes[i]
	if t.kind >= .Array && r.top + 1 == held^ {
		if aerr := hook.grow_stack(&r.stack, held, ROW_LEVELS, w.allocator); aerr != nil {
			w.err = aerr
			return false
		}
	}
	if r.after == 2 {
		write.put_byte(out, ',')
	}
	when PRETTY {
		if r.after != 0 {
			line_indent(out, l, r.top)
		}
	}
	if t.kind >= .Array {
		if t.spelling & tape.CONTAINER_PARTIAL != 0 {
			w.err = write.Refused{i, .Partial}
			return false
		}
		open := bracket_of(t.kind)
		write.put_byte(out, open)
		r.top += 1
		r.stack[r.top] = {i + tape.Node_Index(t.n), u32(open) + 2}
		r.after = 1
		return true
	}
	if t.role == .Key {
		if !put_key(out, w, l, i, SPEC) {
			return false
		}
		put_colon(out, PRETTY)
		r.after = 0
		return true
	}
	r.after = 2
	return rows_scalar(out, w, l, i, SPEC)
}

// `put_scalar` of row `i`, out of line. Its number branch writes the token's span as written, through `tape.span_bytes`,
// whose two slice checks a build that checks bounds carries, and one copy serves every row the rare path writes rather
// than one per `rows_rare` instance. The span is in bounds by the document's own invariant: a node's `lo` and `n` name
// bytes of `w.doc.src` from its first byte, so `src[lo:][:n]` ends at `lo + n <= len(src)`, and its `lo` is at most the
// text's length, which `span_bytes` reads past only to compare.
@(private = "file", cold)
rows_scalar :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, i: tape.Node_Index, $SPEC: Spec) -> bool {
	return put_scalar(out, w, l, i, SPEC)
}

// Writes the close of the innermost container, with the line before it.
// Invariant: `write_rows` loops only while `r.top > 0` (`1 <= r.top < held`).
@(private = "file", cold)
rows_close :: #force_no_inline proc(out: ^write.Out, l: ^Layout, r: ^Rows($PRETTY)) #no_bounds_check {
	when PRETTY {
		if r.after == 2 {
			line_indent(out, l, r.top - 1)
		}
	}
	write.put_byte(out, u8(r.stack[r.top].close))
	r.top -= 1
	r.after = 2
}

// A line end and `n - 1` bytes of indent at `p`, from `v`, a block that opens with the line end, and `fill`. Stores up
// to 15 bytes past them.
@(private = "file")
line_start :: #force_inline proc "contextless" (p: [^]u8, v, fill: #simd[16]u8, n: int) -> [^]u8 #no_bounds_check {
	kernel.store16(p, v)
	for k := 16; k < n; k += 16 {
		kernel.store16(p[k:], fill)
	}
	return p[n:]
}

// Copies the `n` bytes of a token from `src` to `dst` in 16-byte blocks and returns true, or returns false past
// `ROW_TOKEN` with `dst` unspecified. It reads and stores up to 31 bytes past them. Blocks from both ends overlap, so a
// length within a class takes no branch.
@(private = "file")
copy_token :: #force_inline proc "contextless" (dst, src: [^]u8, n: u32) -> bool #no_bounds_check {
	block :: #force_inline proc "contextless" (dst, src: [^]u8, k: u32) {
		kernel.store16(dst[k:], kernel.load16(src[k:]))
	}
	block(dst, src, 0)
	block(dst, src, 16)
	if n <= 32 {
		return true
	}
	if n > ROW_TOKEN {
		return false
	}
	if n <= 64 {
		block(dst, src, n - 32)
		block(dst, src, n - 16)
		return true
	}
	block(dst, src, 32)
	block(dst, src, 48)
	if n <= 128 {
		block(dst, src, n - 64)
		block(dst, src, n - 48)
		block(dst, src, n - 32)
		block(dst, src, n - 16)
		return true
	}
	for k := u32(64); k < n; k += 16 {
		block(dst, src, k)
	}
	return true
}
