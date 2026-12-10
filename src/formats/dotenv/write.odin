package dotenv

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:slice"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// dotenv writer (`write`, `write_to`) and token writer (`Writer`).
// Writes flat `.Object` documents as `KEY=VALUE\n` lines, preserving comments and quoting styles,
// refusing nested containers, invalid variable names, and non-finite numbers.

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Refused :: write.Refused

@(private = "file")
HELD :: tape.COMMENTS + {.Style}

// Writable bytes guaranteed ahead of `p` on the register-hoisted `write_dotenv_fast` path.
@(private = "file")
WRITE_SLOP :: 512
#assert(WRITE_SLOP <= write.ROOM_MAX)

// Writes value `opts.node` of `doc` as dotenv into a caller-owned buffer from `allocator`.
@(require_results)
write :: proc(doc: ^tape.Document, spec := Spec.Dotenv, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// Writes value `opts.node` of `doc` as dotenv into `sink`.
@(require_results)
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Dotenv, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

// Streaming token writer buffered via `write.Tape_Writer`.
Writer :: struct {
	tw: write.Tape_Writer,
}

@(require_results)
writer_start :: proc(w: ^Writer, spec := Spec.Dotenv, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	write_check(u8(spec), opts) or_return
	return write.tape_writer_start(&w.tw, u8(spec), opts, sink, allocator, write_out)
}

@(require_results)
token :: proc(w: ^Writer, kind: Token_Kind, text := "") -> Write_Error {
	return write.token_tape_take(&w.tw.tokens, kind, text)
}

@(require_results)
writer_end :: proc(w: ^Writer) -> (text: []u8, err: Write_Error) {
	return write.tape_writer_end(&w.tw)
}

writer_drop :: proc(w: ^Writer) {
	write.tape_writer_drop(&w.tw)
}

@(private, require_results)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	return write.check_options(spec, u8(max(Spec)), opts, {.Sort_Keys, .Ascii, .Node})
}

@(private = "file", require_results)
object_child_bound :: #force_inline proc "contextless" (doc: ^tape.Document, root: tape.Node_Index, rn: tape.Node) -> int {
	n := tape.child_count(doc, root, rn)
	if n < 0 {
		n = int(rn.n) / 2
	}
	return n
}

@(private = "file")
Member_Item :: struct {
	key_node: tape.Node_Index,
	val_node: tape.Node_Index,
	name:     string,
	buf_lo:   u32,
	buf_n:    u32,
	buffered: bool,
}

@(private = "file")
fast_buf_reload :: #force_inline proc "contextless" (out: ^write.Out, oom: [^]u8) -> (buf, p, limit: [^]u8) #no_bounds_check {
	if intrinsics.expect(out.err != nil || out.buf == nil, false) {
		return oom, oom, oom
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - WRITE_SLOP, 0):]
}

@(private = "file")
fast_buf_grow :: #force_no_inline proc(out: ^write.Out, oom, buf, p: [^]u8, need: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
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

@(private = "file")
fast_buf_sync :: #force_inline proc "contextless" (out: ^write.Out, buf, p: [^]u8) {
	if out.err == nil {
		out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if e := write_check(spec, opts); e != nil {
		return {}, e
	}
	w: write.Tree
	if e := write.tree_start(&w, doc, opts, HELD, allocator); e != nil {
		return {}, e
	}
	tree_ended := false
	defer if !tree_ended {
		w.fact = len(w.facts)
		_ = write.tree_end(&w)
	}

	root := opts.node
	rn := doc.nodes[root]
	if rn.kind != .Object {
		return {}, write.Refused{root, .No_Spelling}
	}
	if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, write.Refused{root, .Partial}
	}

	styled := .Style in doc.present
	has_comments := doc.present & tape.COMMENTS != {}

	if styled && doc.format == &FORMATS[.Dotenv] && !opts.sort_keys && .Held not_in doc.flags && .Tolerated not_in doc.flags && !has_comments {
		if err := write_dotenv_fast(&w, out, root, opts.ascii); err != nil {
			return {}, err
		}
		w.fact = len(w.facts)
		tree_ended = true
		dropped := write.tree_end(&w)
		if w.err != nil {
			return {}, w.err
		}
		if out.err != nil {
			return {}, out.err
		}
		return dropped, nil
	}

	if has_comments {
		if .Comment_Inline in doc.present {
			for f in tape.facts_of(doc, root) {
				if f.kind == .Comment_Inline {
					w.dropped += {.Comment_Inline}
					break
				}
			}
		}
		_ = config.write_comments_before(&w, out, root, "")
		if out.err != nil {
			return {}, out.err
		}
	}

	if opts.sort_keys {
		if err := write_sorted(&w, out, root, opts.ascii, styled, has_comments, allocator); err != nil {
			return {}, err
		}
	} else {
		if err := write_unsorted(&w, out, root, opts.ascii, styled, has_comments, allocator); err != nil {
			return {}, err
		}
	}

	if has_comments {
		_ = config.write_foot_comments(&w, out, root, "")
		if out.err != nil {
			return {}, out.err
		}
		if !opts.sort_keys {
			for f in w.facts[w.first:] {
				if f.node >= w.end {
					break
				}
				if w.nodes[f.node].role == .Key {
					w.dropped += {f.kind} & HELD
				}
			}
		}
	}

	w.fact = len(w.facts)
	tree_ended = true
	dropped := write.tree_end(&w)
	if w.err != nil {
		return {}, w.err
	}
	if out.err != nil {
		return {}, out.err
	}
	return dropped, nil
}

// Register-hoisted `(buf, p, limit)` fast emitter for native un-held, un-tolerated, comment-free dotenv documents.
// Copies valid keys and undecoded values verbatim with zero extra allocations.
@(private = "file", require_results)
write_dotenv_fast :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	root: tape.Node_Index,
	ascii: bool,
) -> write.Error #no_bounds_check {
	doc := w.doc
	oom_buf: [WRITE_SLOP]u8 = ---
	oom := &oom_buf[0]
	buf, p, limit := fast_buf_reload(out, oom)

	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	end := tape.node_after(doc, root)

	for k := root + 1; k < end; {
		kn := &nodes[k]
		if intrinsics.expect(kn.kind > .Plain, false) {
			fast_buf_sync(out, buf, p)
			return write.Refused{k, .No_Spelling}
		}
		val := k + 1
		vn := &nodes[val]
		if intrinsics.expect(vn.kind > .Plain, false) {
			fast_buf_sync(out, buf, p)
			return write.Refused{val, .No_Spelling}
		}
		klen := int(kn.n)
		kptr := src[kn.lo:]

		vsp := vn.spelling
		if intrinsics.expect(vn.kind == .String && (vsp & (tape.SPELLING_DECODE | SPELLING_CLEAN_VAL)) == SPELLING_CLEAN_VAL && (!ascii || vsp & tape.SPELLING_ASCII != 0), true) {
			quoted := vsp & tape.SPELLING_QUOTED != 0
			if intrinsics.expect(quoted || vn.n == 0 || src[vn.lo] != '#', true) {
				vptr := src[vn.lo - 1:] if quoted else src[vn.lo:]
				vlen := int(vn.n) + 2 if quoted else int(vn.n)
				total := klen + vlen + 2
				if intrinsics.expect(total <= WRITE_SLOP, true) {
					if intrinsics.expect(uintptr(p) > uintptr(limit), false) {
						buf, p, limit = fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
						if out.err != nil {
							return out.err
						}
					}
					if klen > 0 {
						intrinsics.mem_copy_non_overlapping(p, kptr, klen)
						p = p[klen:]
					}
					p[0] = '='
					p = p[1:]
					if vlen > 0 {
						intrinsics.mem_copy_non_overlapping(p, vptr, vlen)
						p = p[vlen:]
					}
					p[0] = '\n'
					p = p[1:]
					k = val + 1
					continue
				}
				fast_buf_sync(out, buf, p)
				write.put(out, kptr[:klen])
				write.put_byte(out, '=')
				if vlen > 0 {
					write.put(out, vptr[:vlen])
				}
				write.put_byte(out, '\n')
				if out.err != nil {
					return out.err
				}
				buf, p, limit = fast_buf_reload(out, oom)
				k = val + 1
				continue
			}
		}

		fast_buf_sync(out, buf, p)
		write_member(w, out, string(kptr[:klen]), val, ascii, true, false) or_return
		buf, p, limit = fast_buf_reload(out, oom)
		k = val + 1
	}

	fast_buf_sync(out, buf, p)
	return out.err
}

@(private = "file", require_results)
write_unsorted_tabular :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	root: tape.Node_Index,
	c: ^tape.Children,
	ascii, styled, has_comments: bool,
	allocator: runtime.Allocator,
) -> write.Error {
	doc := w.doc
	key_buf: [dynamic]u8
	defer delete(key_buf)

	for {
		kn, vn, q := tape.next_child(w.reader, c, .Group)
		if q != .Found {
			break
		}
		kname: string
		kok: bool
		ref_node := kn if kn != tape.NO_NODE else root
		if kn == tape.NO_NODE {
			kname, kok = write.text_of_token(w, tape.cell_key(w.reader, c^))
		} else {
			if doc.nodes[kn].kind > .Plain {
				return write.Refused{kn, .No_Spelling}
			}
			kname, kok = write.text_of(w, kn)
		}
		if !kok {
			return w.err if w.err != nil else write.Refused{ref_node, .No_Spelling}
		}
		if !is_valid_key(kname) {
			return write.Refused{ref_node, .No_Spelling}
		}
		safe_key := kname
		if write.in_scratch(w, kname) {
			if key_buf.allocator.procedure == nil {
				key_buf.allocator = allocator
			}
			clear(&key_buf)
			append(&key_buf, kname) or_return
			safe_key = string(key_buf[:])
		}
		write_member(w, out, safe_key, vn, ascii, styled, has_comments) or_return
	}
	return nil
}

@(private = "file", require_results)
write_unsorted :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	root: tape.Node_Index,
	ascii, styled, has_comments: bool,
	allocator: runtime.Allocator,
) -> write.Error {
	doc := w.doc
	if write.tree_tables(w) {
		c, p, cerr := tape.children(w.reader, root, allocator, .Group)
		if cerr != nil {
			return cerr
		}
		defer tape.destroy_children(&c)
		if p == .Found && c.keys_n != 0 {
			return write_unsorted_tabular(w, out, root, &c, ascii, styled, has_comments, allocator)
		}
	}

	// Lazily allocated only when a key decodes into `w.scratch` (never for native dotenv).
	key_buf: [dynamic]u8
	defer delete(key_buf)

	end := tape.node_after(doc, root)
	for k := root + 1; k < end; {
		val := tape.node_after(doc, k)
		kn := doc.nodes[k]
		if kn.kind > .Plain {
			return write.Refused{k, .No_Spelling}
		}
		kname, kok := write.text_of(w, k)
		if !kok {
			return w.err if w.err != nil else write.Refused{k, .No_Spelling}
		}
		if !is_valid_key(kname) {
			return write.Refused{k, .No_Spelling}
		}
		// Copy out of `w.scratch` if decoded so `write_member` cannot clobber `safe_key`.
		safe_key := kname
		if write.in_scratch(w, kname) {
			if key_buf.allocator.procedure == nil {
				key_buf.allocator = allocator
			}
			clear(&key_buf)
			append(&key_buf, kname) or_return
			safe_key = string(key_buf[:])
		}
		write_member(w, out, safe_key, val, ascii, styled, has_comments) or_return
		k = tape.node_after(doc, val)
	}
	return nil
}

@(private = "file", require_results)
write_sorted :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	root: tape.Node_Index,
	ascii, styled, has_comments: bool,
	allocator: runtime.Allocator,
) -> write.Error {
	doc := w.doc
	rn := doc.nodes[root]
	n := object_child_bound(doc, root, rn)
	items := make([dynamic]Member_Item, 0, max(n, 0), allocator) or_return
	defer delete(items)
	key_buf: [dynamic]u8
	defer delete(key_buf)

	add_member :: proc(w: ^write.Tree, items: ^[dynamic]Member_Item, key_buf: ^[dynamic]u8, vn, ref_node: tape.Node_Index, kname: string, allocator: runtime.Allocator) -> write.Error {
		if !is_valid_key(kname) {
			return write.Refused{ref_node, .No_Spelling}
		}
		item := Member_Item{key_node = ref_node, val_node = vn}
		if write.in_scratch(w, kname) {
			if key_buf.allocator.procedure == nil {
				key_buf.allocator = allocator
			}
			item.buf_lo = u32(len(key_buf^))
			item.buf_n = u32(len(kname))
			item.buffered = true
			append(key_buf, kname) or_return
		} else {
			item.name = kname
		}
		append(items, item) or_return
		return nil
	}

	listed := false
	if write.tree_tables(w) {
		c, p, cerr := tape.children(w.reader, root, allocator, .Group)
		if cerr != nil {
			return cerr
		}
		defer tape.destroy_children(&c)
		if p == .Found && c.keys_n != 0 {
			listed = true
			for {
				kn, vn, q := tape.next_child(w.reader, &c, .Group)
				if q != .Found {
					break
				}
				ref_node := kn if kn != tape.NO_NODE else root
				kname: string
				kok: bool
				if kn == tape.NO_NODE {
					kname, kok = write.text_of_token(w, tape.cell_key(w.reader, c))
				} else {
					if doc.nodes[kn].kind > .Plain {
						return write.Refused{kn, .No_Spelling}
					}
					kname, kok = write.text_of(w, kn)
				}
				if !kok {
					return w.err if w.err != nil else write.Refused{ref_node, .No_Spelling}
				}
				add_member(w, &items, &key_buf, vn, ref_node, kname, allocator) or_return
			}
		}
	}
	if !listed {
		end := tape.node_after(doc, root)
		for k := root + 1; k < end; {
			val := tape.node_after(doc, k)
			if doc.nodes[k].kind > .Plain {
				return write.Refused{k, .No_Spelling}
			}
			kname, kok := write.text_of(w, k)
			if !kok {
				return w.err if w.err != nil else write.Refused{k, .No_Spelling}
			}
			add_member(w, &items, &key_buf, val, k, kname, allocator) or_return
			k = tape.node_after(doc, val)
		}
	}

	for &it in items {
		if it.buffered {
			it.name = string(key_buf[it.buf_lo:][:it.buf_n])
		}
	}
	slice.stable_sort_by(items[:], proc(a, b: Member_Item) -> bool {
		return a.name < b.name
	})
	for it in items {
		write_member(w, out, it.name, it.val_node, ascii, styled, has_comments) or_return
	}
	return nil
}

@(private = "file", require_results)
write_member :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	key: string,
	val_node: tape.Node_Index,
	ascii, styled, has_comments: bool,
) -> write.Error {
	vn := w.doc.nodes[val_node]
	if vn.kind > .Plain {
		return write.Refused{val_node, .No_Spelling}
	}

	if has_comments {
		_ = config.write_comments_before(w, out, val_node, "")
		if out.err != nil {
			return out.err
		}
	}

	write.put(out, transmute([]u8)key)
	write.put_byte(out, '=')

	#partial switch vn.kind {
	case .Null:
		// Empty value `KEY=`.
	case .True:
		write.put(out, transmute([]u8)string("true"))
	case .False:
		write.put(out, transmute([]u8)string("false"))
	case .Number:
		nbuf: [write.NUMBER_ROOM]u8 = ---
		num, ok := write.number_text(w, val_node, &nbuf)
		if !ok {
			return w.err if w.err != nil else write.Refused{val_node, .No_Spelling}
		}
		write.put(out, transmute([]u8)num)
	case .Bytes:
		b64, ok := write.bytes_base64(w, val_node)
		if !ok {
			return w.err if w.err != nil else write.Refused{val_node, .No_Spelling}
		}
		write.put(out, transmute([]u8)b64)
	case .String, .Plain:
		s, ok := write.text_of(w, val_node)
		if !ok {
			return w.err if w.err != nil else write.Refused{val_node, .No_Spelling}
		}
		st := tape.style(w.doc, val_node) if styled else .None
		write_value_str(out, s, st, ascii)
	}

	if has_comments {
		_ = config.write_inline_comment(w, out, val_node)
	}
	write.put_byte(out, '\n')
	return out.err
}

// Writes string `s` in dotenv value syntax, honoring preferred `style` when lossless and falling back to bare or `config.write_double_quoted`.
@(private)
write_value_str :: proc(out: ^write.Out, s: string, st: tape.Style, ascii: bool) {
	if st == .Single && can_literal_quote(s, '\'', ascii) {
		write.put_byte(out, '\'')
		write.put(out, transmute([]u8)s)
		write.put_byte(out, '\'')
		return
	}
	if st == .Literal && can_literal_quote(s, '`', ascii) {
		write.put_byte(out, '`')
		write.put(out, transmute([]u8)s)
		write.put_byte(out, '`')
		return
	}
	if st == .Double {
		config.write_double_quoted(out, s, ascii)
		return
	}
	if is_safe_bare_value(s, ascii) {
		write.put(out, transmute([]u8)s)
		return
	}
	config.write_double_quoted(out, s, ascii)
}

@(private)
can_literal_quote :: proc "contextless" (s: string, quote: u8, ascii: bool) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		b := s[i]
		if b == quote || b == 0x7F {
			return false
		}
		if ascii && b >= 0x80 {
			return false
		}
	}
	return true
}
