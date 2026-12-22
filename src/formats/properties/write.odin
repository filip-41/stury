package properties

import "base:runtime"
import "core:io"
import "core:unicode/utf8"
import base_sort "stury:lib/base/sort"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Java `.properties` document writer (`write`, `write_to`).
// Writes flat `.Object` documents as `key=value\n` lines, preserving `#`/`!` comments,
// refusing nested containers, `.Bytes`, and non-finite numbers.

Write_Options :: write.Options

// Writes value `opts.node` of `doc` as Java `.properties` into a caller-owned buffer from `allocator`.
@(require_results)
write :: proc(doc: ^tape.Document, spec := Spec.Properties, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: write.Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// Writes value `opts.node` of `doc` as Java `.properties` into `sink`.
@(require_results)
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Properties, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: write.Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private, require_results)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> write.Error {
	return write.check_options(spec, u8(max(Spec)), opts, {.Sort_Keys, .Ascii, .Node})
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if e := write_check(spec, opts); e != nil {
		return {}, e
	}
	w: write.Tree
	if e := write.tree_start(&w, doc, opts, FACTS, allocator); e != nil {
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

	has_comments := doc.present & tape.COMMENTS != {}
	if has_comments {
		_ = config.write_comments(&w, out, root, "", prefix = "#", alt_prefix = '!')
		if out.err != nil {
			return {}, out.err
		}
	}

	if opts.sort_keys {
		if err := write_sorted(&w, out, root, opts.ascii, has_comments, allocator); err != nil {
			return {}, err
		}
	} else {
		if err := write_unsorted(&w, out, root, opts.ascii, has_comments, allocator); err != nil {
			return {}, err
		}
	}

	if has_comments {
		_ = config.write_comments(&w, out, root, "", kind = .Comment_Foot, prefix = "#", alt_prefix = '!')
		if out.err != nil {
			return {}, out.err
		}
		config.drop_unplaced_comments(&w, root)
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

@(private = "file", require_results)
write_unsorted :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	root: tape.Node_Index,
	ascii, has_comments: bool,
	allocator: runtime.Allocator,
) -> write.Error {
	doc := w.doc
	key_buf: [dynamic]u8
	defer delete(key_buf)

	if write.tree_tables(w) {
		c, p, cerr := tape.children(w.reader, root, allocator, .Group)
		if cerr != nil {
			return cerr
		}
		defer tape.destroy_children(&c)
		if p == .Found && c.keys_n != 0 {
			for {
				kn, vn, q := tape.next_child(w.reader, &c, .Group)
				if q != .Found {
					break
				}
				kname, _, kerr := config.read_table_key(w, c, kn, root)
				if kerr != nil {
					return kerr
				}
				safe_key := config.copy_scratch_key(w, &key_buf, kname, allocator) or_return
				write_member(w, out, safe_key, vn, ascii, has_comments) or_return
			}
			return nil
		}
	}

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
		safe_key := config.copy_scratch_key(w, &key_buf, kname, allocator) or_return
		write_member(w, out, safe_key, val, ascii, has_comments) or_return
		k = tape.node_after(doc, val)
	}
	return nil
}

@(private = "file", require_results)
write_sorted :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	root: tape.Node_Index,
	ascii, has_comments: bool,
	allocator: runtime.Allocator,
) -> write.Error {
	doc := w.doc
	rn := doc.nodes[root]
	n := tape.child_count(doc, root, rn)
	if n < 0 {
		n = int(rn.n) / 2
	}
	items := make([dynamic]config.Member_Item, 0, max(n, 0), allocator) or_return
	defer delete(items)
	key_buf: [dynamic]u8
	defer delete(key_buf)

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
				kname, _, kerr := config.read_table_key(w, c, kn, root)
				if kerr != nil {
					return kerr
				}
				config.push_member_item(w, &items, &key_buf, vn, kname, allocator) or_return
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
			config.push_member_item(w, &items, &key_buf, val, kname, allocator) or_return
			k = tape.node_after(doc, val)
		}
	}

	config.resolve_member_items(items[:], key_buf[:])
	base_sort.stable_by(items[:], proc(a, b: config.Member_Item) -> bool {
		return a.name < b.name
	})
	for it in items {
		write_member(w, out, it.name, it.val_node, ascii, has_comments) or_return
	}
	return nil
}

@(private = "file", require_results)
write_member :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	key: string,
	val_node: tape.Node_Index,
	ascii, has_comments: bool,
) -> write.Error {
	vn := w.doc.nodes[val_node]
	if vn.kind > .Plain || vn.kind == .Bytes {
		return write.Refused{val_node, .No_Spelling}
	}

	if has_comments {
		_ = config.write_comments(w, out, val_node, "", prefix = "#", alt_prefix = '!')
		if out.err != nil {
			return out.err
		}
	}

	_ = emit_escaped(out, key, is_key = true, ascii = ascii)
	write.put_byte(out, '=')

	#partial switch vn.kind {
	case .Null:
		// Empty value `key=`.
	case .True:
		write.put_str(out, "true")
	case .False:
		write.put_str(out, "false")
	case .Number:
		nbuf: [write.NUMBER_ROOM]u8 = ---
		num, ok := write.number_text(w, val_node, &nbuf)
		if !ok {
			return w.err if w.err != nil else write.Refused{val_node, .No_Spelling}
		}
		write.put_str(out, num)
	case .String, .Plain:
		s, ok := write.text_of(w, val_node)
		if !ok {
			return w.err if w.err != nil else write.Refused{val_node, .No_Spelling}
		}
		_ = emit_escaped(out, s, is_key = false, ascii = ascii)
	}

	write.put_byte(out, '\n')
	return out.err
}

@(private = "file")
put_unicode_escape :: #force_inline proc(dst: $D, r: rune) -> runtime.Allocator_Error {
	buf: [12]u8 = ---
	esc := config.unicode_escape_bytes(r, &buf)
	when D == ^write.Out {
		write.put(dst, esc)
		return nil
	} else {
		_, err := append(dst, ..esc)
		return err
	}
}

// Writes a Java `.properties` key or value string, escaping control/special bytes and (when `ascii`) non-ASCII code points.
@(private)
emit_escaped :: proc(dst: $D, s: string, is_key, ascii: bool) -> runtime.Allocator_Error #no_bounds_check {
	put_b :: #force_inline proc(d: D, b: u8) -> runtime.Allocator_Error {
		when D == ^write.Out { write.put_byte(d, b); return nil } else { _, err := append(d, b); return err }
	}
	put_bytes :: #force_inline proc(d: D, bs: []u8) -> runtime.Allocator_Error {
		when D == ^write.Out { write.put(d, bs); return nil } else { _, err := append(d, ..bs); return err }
	}
	raw := transmute([]u8)s
	n := len(raw)
	leading_ws := true
	i := 0
	for i < n {
		b := raw[i]
		if b >= 0x80 {
			leading_ws = false
			if ascii {
				r, rlen := utf8.decode_rune_in_string(s[i:])
				if rlen <= 0 { rlen = 1 }
				put_unicode_escape(dst, r) or_return
				i += rlen
				continue
			}
			start := i
			for i += 1; i < n && raw[i] >= 0x80; i += 1 {}
			put_bytes(dst, raw[start:i]) or_return
			continue
		}
		switch b {
		case '\\': put_bytes(dst, transmute([]u8)string(`\\`)) or_return; leading_ws = false
		case '\t': put_bytes(dst, transmute([]u8)string(`\t`)) or_return; leading_ws = false
		case '\n': put_bytes(dst, transmute([]u8)string(`\n`)) or_return; leading_ws = false
		case '\r': put_bytes(dst, transmute([]u8)string(`\r`)) or_return; leading_ws = false
		case '\f': put_bytes(dst, transmute([]u8)string(`\f`)) or_return; leading_ws = false
		case ' ':
			if is_key || leading_ws {
				put_bytes(dst, transmute([]u8)string(`\ `)) or_return
			} else {
				put_b(dst, ' ') or_return
			}
		case '=', ':':
			leading_ws = false
			if is_key {
				esc := [2]u8{'\\', b}
				put_bytes(dst, esc[:]) or_return
			} else {
				put_b(dst, b) or_return
			}
		case '#', '!':
			if is_key && i == 0 {
				esc := [2]u8{'\\', b}
				put_bytes(dst, esc[:]) or_return
			} else {
				put_b(dst, b) or_return
			}
			leading_ws = false
		case:
			leading_ws = false
			if b < 0x20 || b == 0x7F {
				put_unicode_escape(dst, rune(b)) or_return
			} else {
				put_b(dst, b) or_return
			}
		}
		i += 1
	}
	return nil
}
