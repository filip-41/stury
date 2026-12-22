package lua

import "base:runtime"
import "core:io"
import "core:math"
import "core:unicode/utf8"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Data-only Lua 5.4 writer (`write`, `write_to`).
// Strictly iterative (zero recursion): safe inside 1 MiB stacks at `tape.DEFAULT_DEPTH` (10,000).
// Honors `opts.indent` (`0 && !tab` = compact `return {...}`), `opts.tab`, `opts.sort_keys`, `opts.ascii`, `opts.node`.
// Preserves `.Single`/`.Double`/`.Literal`/`.Hex`/`.Flow`/`.Block` styles and `--`/`--[=[...]=]` comments.
// Refuses `.Bytes` and non-finite numbers.

Write_Options :: write.Options

@(require_results)
write :: proc(doc: ^tape.Document, spec := Spec.Lua, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: write.Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

@(require_results)
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Lua, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: write.Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private, require_results)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> write.Error {
	return write.check_options(spec, u8(max(Spec)), opts, {.Indent, .Sort_Keys, .Ascii, .Node})
}

@(private = "file")
Write_Frame :: struct {
	node:        tape.Node_Index,
	end:         tape.Node_Index,
	cur:         tape.Node_Index,
	prev_child:  tape.Node_Index,
	is_obj:      bool,
	use_flow:    bool,
	first:       bool,
	is_tbl:      bool,
	tbl:         tape.Children,
	tbl_has:     bool,
	tbl_kn:      tape.Node_Index,
	tbl_vn:      tape.Node_Index,
	sorted_idx:  int,
	sorted_lo:   int,
	sorted_hi:   int,
	key_buf_lo:  int,
}

@(private = "file")
indent_step :: proc(opts: Write_Options) -> (step: string, compact: bool) {
	if opts.tab {
		return "\t", false
	}
	if opts.indent == 0 {
		return "", true
	}
	if opts.indent == 1 {
		return " ", false
	}
	spaces := "        "
	return spaces[:min(int(opts.indent), 8)], false
}

@(private = "file")
write_indent :: proc(out: ^write.Out, step: string, depth: int) {
	if len(step) == 0 || depth <= 0 {
		return
	}
	for _ in 0 ..< depth {
		write.put_str(out, step)
	}
}

@(private = "file")
write_lua_comments :: proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, step: string, depth: int, kind: tape.Fact_Kind = .Comment) {
	if kind not_in w.doc.present {
		return
	}
	for f in tape.facts_of(w.doc, node) {
		if f.kind != kind {
			continue
		}
		write_indent(out, step, depth)
		body := string(tape.fact_body(w.doc, f))
		if tape.fact_tail(f.spelling) >= 2 || config.has_line_break(body) {
			eq := min_long_eq(body)
			write.put_str(out, "--[")
			for _ in 0 ..< eq { write.put_byte(out, '=') }
			write.put_byte(out, '[')
			write.put_str(out, body)
			write.put_byte(out, ']')
			for _ in 0 ..< eq { write.put_byte(out, '=') }
			write.put_str(out, "]\n")
		} else {
			write.put_str(out, "--")
			if len(body) > 0 && body[0] != ' ' && body[0] != '\t' {
				write.put_byte(out, ' ')
			}
			write.put_str(out, body)
			write.put_byte(out, '\n')
		}
	}
}

// Finds the smallest `eq >= 0` such that `]=*]` does not appear in `s` AND `s` does not end
// with `]=^eq` (which would merge with the closing delimiter `]=^eq]`).
@(private = "file")
min_long_eq :: proc "contextless" (s: string) -> int #no_bounds_check {
	raw := transmute([]u8)s
	n := len(raw)
	eq := 0
	for {
		conflict := false
		for i := 0; i + eq + 1 < n; i += 1 {
			if raw[i] == ']' {
				ok := true
				for k in 0 ..< eq {
					if raw[i + 1 + k] != '=' {
						ok = false
						break
					}
				}
				if ok && raw[i + eq + 1] == ']' {
					conflict = true
					break
				}
			}
		}
		if !conflict && n >= eq + 1 && raw[n - eq - 1] == ']' {
			tail_eq := true
			for k in 0 ..< eq {
				if raw[n - eq + k] != '=' {
					tail_eq = false
					break
				}
			}
			if tail_eq {
				conflict = true
			}
		}
		if !conflict {
			return eq
		}
		eq += 1
	}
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

	step, compact := indent_step(opts)
	has_comments := doc.present & tape.COMMENTS != {}
	root := opts.node
	if has_comments {
		write_lua_comments(&w, out, root, "", 0, .Comment)
	}
	write.put_str(out, "return ")
	if err := write_iterative(&w, out, root, step, opts.sort_keys, opts.ascii, compact, has_comments, allocator); err != nil {
		return {}, err
	}
	if has_comments {
		_ = config.write_inline_comment(&w, out, root, prefix = "--")
	}
	has_foot := false
	if has_comments && .Comment_Foot in doc.present {
		for f in tape.facts_of(doc, root) {
			if f.kind == .Comment_Foot {
				has_foot = true
				break
			}
		}
	}
	if !compact || has_foot {
		write.put_byte(out, '\n')
	}
	if has_foot {
		write_lua_comments(&w, out, root, "", 0, .Comment_Foot)
	}
	if has_comments {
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
write_scalar :: proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, ascii: bool) -> write.Error {
	doc := w.doc
	nd := doc.nodes[node]
	#partial switch nd.kind {
	case .Null:
		write.put_str(out, "nil")
	case .True:
		write.put_str(out, "true")
	case .False:
		write.put_str(out, "false")
	case .Bytes, .End:
		return write.Refused{node, .No_Spelling}
	case .Number:
		if doc.format == &FORMATS[.Lua] && (nd.spelling & tape.NUMBER_KIND == tape.NUMBER_HEX || (nd.spelling & tape.NUMBER_TEXT != 0 && tape.text_style(nd.spelling) == .Hex)) {
			nval := lua_number(doc.src, nd)
			if nval.kind == .Float {
				fv := transmute(f64)nval.bits
				if math.is_nan(fv) || math.is_inf(fv) {
					return write.Refused{node, .No_Spelling}
				}
			}
			write.put(out, tape.span_bytes(doc, nd.lo, nd.n))
			return out.err
		}
		if .Style in doc.present && tape.style(doc, node) == .Hex && doc.format != nil && doc.format.number != nil {
			nval := doc.format.number(doc.src, nd)
			if nval.kind == .Int || nval.kind == .Uint {
				hbuf: [24]u8 = ---
				v := nval.bits
				neg := nval.kind == .Int && i64(v) < 0
				if neg {
					v = u64(-i64(v))
				}
				digits: [16]u8 = ---
				dn := 0
				for v > 0 || dn == 0 {
					digits[dn] = spell.HEX_LOWER[v & 0xF]
					v >>= 4
					dn += 1
				}
				p := 0
				if neg {
					hbuf[p] = '-'
					p += 1
				}
				hbuf[p], hbuf[p + 1] = '0', 'x'
				p += 2
				for k in 0 ..< dn {
					hbuf[p + k] = digits[dn - 1 - k]
				}
				write.put(out, hbuf[:p + dn])
				return out.err
			}
		}
		nbuf: [write.NUMBER_ROOM]u8 = ---
		num, ok := write.number_text(w, node, &nbuf)
		if !ok {
			return w.err if w.err != nil else write.Refused{node, .No_Spelling}
		}
		write.put_str(out, num)
	case .String, .Plain:
		s, ok := write.text_of(w, node)
		if !ok {
			return w.err if w.err != nil else write.Refused{node, .No_Spelling}
		}
		st := tape.style(doc, node) if .Style in doc.present else .Double
		_ = emit_lua_string(out, s, st, ascii)
	}
	return out.err
}

@(private = "file", require_results)
write_iterative :: proc(
	w: ^write.Tree,
	out: ^write.Out,
	root: tape.Node_Index,
	step: string,
	sort_keys, ascii, compact, has_comments: bool,
	allocator: runtime.Allocator,
) -> write.Error {
	doc := w.doc
	if doc.nodes[root].kind < .Array {
		return write_scalar(w, out, root, ascii)
	}

	frames: [dynamic]Write_Frame
	frames.allocator = allocator
	defer {
		for &fr in frames {
			if fr.is_tbl {
				tape.destroy_children(&fr.tbl)
			}
		}
		delete(frames)
	}

	sorted_items: [dynamic]config.Member_Item
	sorted_items.allocator = allocator
	defer delete(sorted_items)

	sorted_keys: [dynamic]u8
	sorted_keys.allocator = allocator
	defer delete(sorted_keys)

	key_buf: [dynamic]u8
	key_buf.allocator = allocator
	defer delete(key_buf)

	open_container :: proc(
		w: ^write.Tree, out: ^write.Out, node: tape.Node_Index,
		step: string, sort_keys, compact, has_comments: bool,
		frames: ^[dynamic]Write_Frame,
		sorted_items: ^[dynamic]config.Member_Item,
		sorted_keys: ^[dynamic]u8,
		allocator: runtime.Allocator,
	) -> (opened: bool, err: write.Error) {
		doc := w.doc
		nd := doc.nodes[node]
		if nd.spelling & tape.CONTAINER_PARTIAL != 0 {
			return false, write.Refused{node, .Partial}
		}
		end := tape.node_after(doc, node)
		is_obj := nd.kind == .Object
		is_tbl := false
		tbl: tape.Children
		tbl_has := false
		tbl_kn := tape.NO_NODE
		tbl_vn := tape.NO_NODE
		if is_obj && write.tree_tables(w) {
			c, p, cerr := tape.children(w.reader, node, allocator, .Group)
			if cerr != nil {
				return false, cerr
			}
			if p == .Found && c.keys_n != 0 {
				is_tbl = true
				tbl = c
				kn, vn, q := tape.next_child(w.reader, &tbl, .Group)
				if q == .Found {
					tbl_has = true
					tbl_kn = kn
					tbl_vn = vn
				} else {
					tape.destroy_children(&tbl)
					write.put_str(out, "{}")
					return false, out.err
				}
			} else {
				tape.destroy_children(&c)
			}
		}
		if !is_tbl && node + 1 >= end {
			write.put_str(out, "{}")
			return false, out.err
		}
		st := tape.style(doc, node) if .Style in doc.present else .Block
		use_flow := compact || (st == .Flow && !has_comments)
		write.put_byte(out, '{')
		if !use_flow {
			write.put_byte(out, '\n')
		}
		fr := Write_Frame{
			node     = node,
			end      = end,
			cur      = node + 1,
			is_obj   = is_obj,
			use_flow = use_flow,
			first    = true,
			is_tbl   = is_tbl && !sort_keys,
			tbl      = tbl if (is_tbl && !sort_keys) else {},
			tbl_has  = tbl_has,
			tbl_kn   = tbl_kn,
			tbl_vn   = tbl_vn,
		}
		if is_obj && sort_keys {
			fr.sorted_lo = len(sorted_items^)
			fr.key_buf_lo = len(sorted_keys^)
			if is_tbl {
				defer tape.destroy_children(&tbl)
				for tbl_has {
					kname, _, kerr := config.read_table_key(w, tbl, tbl_kn, node)
					if kerr != nil {
						return false, kerr
					}
					config.push_member_item(w, sorted_items, sorted_keys, tbl_vn, kname, allocator) or_return
					kn, vn, q := tape.next_child(w.reader, &tbl, .Group)
					tbl_has = (q == .Found)
					tbl_kn, tbl_vn = kn, vn
				}
			} else {
				for k := node + 1; k < end; {
					vn := tape.node_after(doc, k)
					kname, kok := write.text_of(w, k)
					if !kok {
						return false, w.err if w.err != nil else write.Refused{k, .No_Spelling}
					}
					config.push_member_item(w, sorted_items, sorted_keys, vn, kname, allocator) or_return
					k = tape.node_after(doc, vn)
				}
			}
			config.resolve_member_items(sorted_items[fr.sorted_lo:], sorted_keys[:])
			base_sort.stable_by(sorted_items[fr.sorted_lo:], proc(a, b: config.Member_Item) -> bool { return a.name < b.name })
			fr.sorted_idx = fr.sorted_lo
			fr.sorted_hi = len(sorted_items^)
		}
		append(frames, fr) or_return
		_ = allocator
		return true, out.err
	}

	if _, err := open_container(w, out, root, step, sort_keys, compact, has_comments, &frames, &sorted_items, &sorted_keys, allocator); err != nil {
		return err
	}

	for len(frames) > 0 {
		f := &frames[len(frames) - 1]
		done := (f.sorted_idx >= f.sorted_hi) if (f.is_obj && sort_keys) else (!f.tbl_has if f.is_tbl else (f.cur >= f.end))
		if done {
			if f.is_tbl {
				tape.destroy_children(&f.tbl)
				f.is_tbl = false
			}
			if !f.use_flow {
				if f.prev_child != 0 && has_comments {
					_ = config.write_inline_comment(w, out, f.prev_child, prefix = "--")
				}
				write.put_byte(out, '\n')
				if has_comments {
					write_lua_comments(w, out, f.node, step, len(frames), .Comment_Foot)
				}
				write_indent(out, step, len(frames) - 1)
			}
			write.put_byte(out, '}')
			if f.is_obj && sort_keys {
				resize(&sorted_items, f.sorted_lo)
				resize(&sorted_keys, f.key_buf_lo)
			}
			closed_node := f.node
			pop(&frames)
			if len(frames) > 0 {
				frames[len(frames) - 1].prev_child = closed_node
			}
			if out.err != nil {
				return out.err
			}
			continue
		}

		// Separator (comma ALWAYS emitted BEFORE the previous entry's inline comment!).
		if !f.first {
			if f.use_flow {
				write.put_str(out, "," if compact else ", ")
			} else {
				write.put_byte(out, ',')
				if has_comments && f.prev_child != 0 {
					_ = config.write_inline_comment(w, out, f.prev_child, prefix = "--")
				}
				write.put_byte(out, '\n')
			}
		}
		f.first = false

		val_node: tape.Node_Index
		key_str: string
		if f.is_obj {
			if sort_keys {
				it := sorted_items[f.sorted_idx]
				f.sorted_idx += 1
				val_node = it.val_node
				key_str = string(sorted_keys[it.buf_lo:][:it.buf_n]) if it.buffered else it.name
			} else if f.is_tbl {
				kname, _, kerr := config.read_table_key(w, f.tbl, f.tbl_kn, f.node)
				if kerr != nil {
					return kerr
				}
				key_str = config.copy_scratch_key(w, &key_buf, kname, allocator) or_return
				val_node = f.tbl_vn
				kn, vn, q := tape.next_child(w.reader, &f.tbl, .Group)
				f.tbl_has = (q == .Found)
				f.tbl_kn, f.tbl_vn = kn, vn
			} else {
				k := f.cur
				vn := tape.node_after(doc, k)
				kname, kok := write.text_of(w, k)
				if !kok {
					return w.err if w.err != nil else write.Refused{k, .No_Spelling}
				}
				key_str = config.copy_scratch_key(w, &key_buf, kname, allocator) or_return
				val_node = vn
				f.cur = tape.node_after(doc, vn)
			}
		} else {
			val_node = f.cur
			f.cur = tape.node_after(doc, val_node)
		}

		if !f.use_flow {
			if has_comments {
				write_lua_comments(w, out, val_node, step, len(frames), .Comment)
			}
			write_indent(out, step, len(frames))
		}
		if f.is_obj {
			_ = emit_lua_key(out, key_str, compact, ascii)
		}

		if doc.nodes[val_node].kind >= .Array {
			opened := open_container(w, out, val_node, step, sort_keys, compact, has_comments, &frames, &sorted_items, &sorted_keys, allocator) or_return
			if !opened {
				frames[len(frames) - 1].prev_child = val_node
			}
			continue
		}
		write_scalar(w, out, val_node, ascii) or_return
		f.prev_child = val_node
	}
	return out.err
}

@(private)
emit_lua_key :: proc(dst: $D, key: string, compact, ascii: bool) -> runtime.Allocator_Error {
	put_s :: #force_inline proc(d: D, s: string) -> runtime.Allocator_Error {
		when D == ^write.Out { write.put_str(d, s); return nil } else { _, err := append(d, s); return err }
	}
	if is_valid_ident(key) {
		put_s(dst, key) or_return
	} else {
		put_s(dst, "[") or_return
		emit_lua_string(dst, key, .Double, ascii) or_return
		put_s(dst, "]") or_return
	}
	return put_s(dst, "=" if compact else " = ")
}

@(private)
emit_lua_string :: proc(dst: $D, s: string, st: tape.Style, ascii: bool) -> runtime.Allocator_Error #no_bounds_check {
	put_b :: #force_inline proc(d: D, b: u8) -> runtime.Allocator_Error {
		when D == ^write.Out { write.put_byte(d, b); return nil } else { _, err := append(d, b); return err }
	}
	put_bytes :: #force_inline proc(d: D, bs: []u8) -> runtime.Allocator_Error {
		when D == ^write.Out { write.put(d, bs); return nil } else { _, err := append(d, ..bs); return err }
	}
	// Long-bracket strings normalize `\r` / `\r\n` / `\n\r` -> `\n` on read, so fall back to quoted spelling if `\r` is present.
	can_long := st == .Literal && !ascii
	if can_long {
		raw := transmute([]u8)s
		for b in raw {
			if b == '\r' || b < 0x09 || (b > 0x0D && b < 0x20) || b == 0x7F {
				can_long = false
				break
			}
		}
	}
	if can_long {
		eq := min_long_eq(s)
		put_b(dst, '[') or_return
		for _ in 0 ..< eq { put_b(dst, '=') or_return }
		put_b(dst, '[') or_return
		if len(s) > 0 && s[0] == '\n' {
			put_b(dst, '\n') or_return
		}
		put_bytes(dst, transmute([]u8)s) or_return
		put_b(dst, ']') or_return
		for _ in 0 ..< eq { put_b(dst, '=') or_return }
		return put_b(dst, ']')
	}
	quote := u8('\'') if st == .Single else u8('"')
	put_b(dst, quote) or_return
	raw := transmute([]u8)s
	n := len(raw)
	i := 0
	for i < n {
		b := raw[i]
		if b >= 0x80 {
			if ascii {
				r, rlen := utf8.decode_rune_in_string(s[i:])
				if rlen <= 0 { rlen = 1 }
				buf: [12]u8 = ---
				buf[0], buf[1], buf[2] = '\\', 'u', '{'
				cp := u32(r)
				digits: [8]u8 = ---
				dn := 0
				for cp > 0 || dn == 0 {
					digits[dn] = spell.HEX_LOWER[cp & 0xF]
					cp >>= 4
					dn += 1
				}
				for k in 0 ..< dn {
					buf[3 + k] = digits[dn - 1 - k]
				}
				buf[3 + dn] = '}'
				put_bytes(dst, buf[:4 + dn]) or_return
				i += rlen
				continue
			}
			start := i
			for i += 1; i < n && raw[i] >= 0x80; i += 1 {}
			put_bytes(dst, raw[start:i]) or_return
			continue
		}
		switch b {
		case '\\': put_bytes(dst, transmute([]u8)string(`\\`)) or_return
		case '\n': put_bytes(dst, transmute([]u8)string(`\n`)) or_return
		case '\r': put_bytes(dst, transmute([]u8)string(`\r`)) or_return
		case '\t': put_bytes(dst, transmute([]u8)string(`\t`)) or_return
		case 0x07: put_bytes(dst, transmute([]u8)string(`\a`)) or_return
		case 0x08: put_bytes(dst, transmute([]u8)string(`\b`)) or_return
		case 0x0C: put_bytes(dst, transmute([]u8)string(`\f`)) or_return
		case 0x0B: put_bytes(dst, transmute([]u8)string(`\v`)) or_return
		case '"':
			if quote == '"' {
				put_bytes(dst, transmute([]u8)string(`\"`)) or_return
			} else {
				put_b(dst, '"') or_return
			}
		case '\'':
			if quote == '\'' {
				put_bytes(dst, transmute([]u8)string(`\'`)) or_return
			} else {
				put_b(dst, '\'') or_return
			}
		case:
			if b < 0x20 || b == 0x7F {
				esc := [4]u8{'\\', 'x', spell.HEX_LOWER[b >> 4], spell.HEX_LOWER[b & 0x0F]}
				put_bytes(dst, esc[:]) or_return
			} else {
				put_b(dst, b) or_return
			}
		}
		i += 1
	}
	return put_b(dst, quote)
}
