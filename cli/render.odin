package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

DEFAULT_COLORS :: [8]string{"\e[0;90m", "\e[0;39m", "\e[0;39m", "\e[0;39m", "\e[0;32m", "\e[1;39m", "\e[1;39m", "\e[1;34m"}
ANSI_RESET :: "\e[0m"
TOO_DEEP_TEXT :: "<skipped: too deep>"
STREAM_CHUNK_FLUSH :: 32 * 1024

@(private = "file", rodata)
INDENT_SPACES := "                                                                "
@(private = "file", rodata)
INDENT_TABS := "\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t"

Render_Config :: struct {
	raw:          bool,
	join:         bool,
	raw0:         bool,
	compact:      bool,
	tab:          bool,
	sort_keys:    bool,
	ascii:        bool,
	seq:          bool,
	color:        bool,
	no_fast_json: bool,
	to_non_json:  bool,
	to_tabular:   bool,
	to_render:    Output_Render,
	one_doc:      bool,
	grow_header:  bool,
	indent:       i8,
	colors:       [8]string,
	colors_owned: [8]bool,
	to_spec:      engine.Spec,
	to_framing:   engine.Framing,
	to_name:      string,
	write_opts:   engine.Write_Options,
	dsv_out:      tape.Dsv_Options,
	docs_emitted: u64,
}

@(private = "file")
Key_Val :: struct { k, v: query.Value }

@(private)
Render_Frame :: struct {
	v:      query.Value,
	c:      query.Cursor,
	sorted: [dynamic]Key_Val,
	i:      int,
	first:  bool,
	object: bool,
}

@(private)
Token_Task :: struct {
	close: bool,
	k, v:  query.Value,
}

// Reusable per-worker scratch buffers eliminating per-value stack allocations in rendering.
Render_Scratch :: struct {
	frames:   [dynamic]Render_Frame,
	tasks:    [dynamic]Token_Task,
	children: [dynamic]Token_Task,
	num_buf:  [dynamic]u8,
}

render_scratch_init :: proc(rs: ^Render_Scratch, alloc: runtime.Allocator) {
	rs.frames.allocator = alloc
	rs.tasks.allocator = alloc
	rs.children.allocator = alloc
	rs.num_buf.allocator = alloc
}

render_scratch_destroy :: proc(rs: ^Render_Scratch) {
	delete(rs.frames)
	delete(rs.tasks)
	delete(rs.children)
	delete(rs.num_buf)
	rs^ = {}
}

@(private = "file", rodata)
RENDER_TAG_TABLE := [1]string{"table"}
@(private = "file", rodata)
RENDER_TAG_MARKDOWN := [1]string{"markdown"}

make_write_opts :: proc(o: ^Options, sp: engine.Spec, indent_val: i8) -> engine.Write_Options {
	if sp == nil {
		if o.to_render == .Table {
			return {indent = 0 if o.compact else 1, sort_keys = o.sort_keys, grow_header = o.dsv_out.no_header, header = RENDER_TAG_TABLE[:]}
		}
		if o.to_render == .Markdown {
			return {indent = 0 if o.compact else 1, sort_keys = o.sort_keys, header = RENDER_TAG_MARKDOWN[:]}
		}
		return {}
	}
	e, ok := engine.entry_of_spec(sp)
	if !ok { return {} }
	ind := u8(0) if o.compact else u8(max(indent_val, 0))
	tab := o.tab && !o.compact
	switch e.family {
	case .Json:
		fr := engine.Write_Record_Framing.Seq if (o.seq || o.to_framing == .Seq) else (.Lines if (o.to_framing == .Lines && (o.compact || strings.equal_fold(o.to_name, "ndjson"))) else .None)
		return {indent = ind, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii, framing = fr}
	case .Toml:    return {indent = ind, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii}
	case .Xml:     return {indent = ind, tab = tab, ascii = o.ascii}
	case .Dsv:     return {sort_keys = o.sort_keys, grow_header = o.grow_header, format = o.dsv_out if o.dsv_out_set else nil}
	case .Cbor, .Msgpack: return {sort_keys = o.sort_keys}
	case .Yaml:    return {indent = ind, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii, format = tape.Yaml_Options{dialect = o.yaml_schema} if o.yaml_schema_set else nil}
	case .Html:    return {indent = ind, tab = tab, ascii = o.ascii}
	}
	return {}
}

write_doc_render_to :: proc(sink_w: io.Writer, doc: ^tape.Document, kind: Output_Render, sort_keys, compact, no_header: bool, node: tape.Node_Index, alloc: runtime.Allocator) -> engine.Write_Error {
	opts := engine.Render_Options{node = node, sort_keys = sort_keys, compact = compact, no_header = no_header}
	switch kind {
	case .Table:    return engine.write_table_to(sink_w, doc, opts, alloc)
	case .Markdown: return engine.write_markdown_to(sink_w, doc, opts, alloc)
	case .None:
	}
	return tape.Bad_Option{"to"}
}

write_doc_render :: proc(doc: ^tape.Document, kind: Output_Render, sort_keys, compact, no_header: bool, node: tape.Node_Index, alloc: runtime.Allocator) -> ([]u8, engine.Write_Error) {
	opts := engine.Render_Options{node = node, sort_keys = sort_keys, compact = compact, no_header = no_header}
	switch kind {
	case .Table:    return engine.write_table(doc, opts, alloc)
	case .Markdown: return engine.write_markdown(doc, opts, alloc)
	case .None:
	}
	return nil, tape.Bad_Option{"to"}
}

// Parses `$JQ_COLORS` as jq's `jq_set_colors`.
parse_jq_colors :: proc(spec: string, alloc: runtime.Allocator) -> (colors: [8]string, owned: [8]bool, ok: bool) {
	colors = DEFAULT_COLORS
	if spec == "" { return colors, owned, true }
	codes: [8]string
	n, rest := 0, spec
	for {
		span := 0
		for span < len(rest) && (rest[span] == ';' || ('0' <= rest[span] && rest[span] <= '9')) { span += 1 }
		codes[n], rest = rest[:span], rest[span:]
		if len(rest) == 0 || n + 1 == len(codes) { break }
		if rest[0] != ':' { return DEFAULT_COLORS, {}, false }
		rest = rest[1:]
		n += 1
	}
	if codes[n] != "" { n += 1 }
	for k in 0 ..< n {
		colors[k], owned[k] = fmt.aprintf("\e[%sm", codes[k], allocator = alloc), true
	}
	return colors, owned, true
}

render_config_destroy :: proc(cfg: ^Render_Config, alloc: runtime.Allocator) {
	for owned, i in cfg.colors_owned {
		if owned { delete(cfg.colors[i], alloc) }
	}
	cfg.colors_owned = {}
}

where_prefix :: proc(b: ^strings.Builder, file: string, p: tape.Place) {
	if file != "" {
		strings.write_string(b, file)
		strings.write_byte(b, ':')
	}
	if p.line == 0 {
		fmt.sbprintf(b, "byte %d: ", p.byte)
	} else {
		fmt.sbprintf(b, "%d:%d: ", p.line, p.col)
	}
}

@(private = "file")
color_wrap :: proc(out: ^[dynamic]u8, cfg: ^Render_Config, slot: int, open: bool) {
	if cfg.color { append(out, cfg.colors[slot] if open else ANSI_RESET) }
}

@(private = "file")
append_colored :: proc(out: ^[dynamic]u8, cfg: ^Render_Config, slot: int, text: string) {
	color_wrap(out, cfg, slot, true)
	append(out, text)
	color_wrap(out, cfg, slot, false)
}

jq_double :: proc(buf: []u8, f: f64) -> string {
	if math.is_nan(f) { return "null" }
	x := clamp(f, -max(f64), max(f64))
	n := 0
	if x < 0 || (x == 0 && (transmute(u64)x >> 63) != 0) {
		if x != 0 { buf[0] = '-'; n = 1 }
		x = -x
	}
	if x == 0 {
		buf[n] = '0'
		return string(buf[:n + 1])
	}
	ebuf: [32]u8
	s := strconv.write_float(ebuf[:], x, 'e', -1, 64, {})
	digits: [17]u8
	count, e_idx := 0, 0
	for c, k in transmute([]u8)s {
		if c == 'e' {
			e_idx = k
			break
		}
		if c != '.' {
			digits[count] = c
			count += 1
		}
	}
	exp, _ := strconv.parse_int(s[e_idx + 1:], 10)
	for count > 1 && digits[count - 1] == '0' {
		count -= 1
	}
	point := exp + 1
	if point <= -4 || point > count + 15 {
		buf[n] = digits[0]
		n += 1
		if count > 1 {
			buf[n] = '.'
			copy(buf[n + 1:], digits[1:count])
			n += count
		}
		e := point - 1
		buf[n], buf[n + 1] = 'e', '-' if e < 0 else '+'
		n += 2
		ea := abs(e)
		if ea < 10 { buf[n] = '0'; n += 1 }
		tmp: [8]u8
		es := strconv.write_int(tmp[:], i64(ea), 10)
		copy(buf[n:], es)
		return string(buf[:n + len(es)])
	}
	if point <= 0 {
		buf[n], buf[n + 1] = '0', '.'
		n += 2
		for _ in 0 ..< -point { buf[n] = '0'; n += 1 }
		copy(buf[n:], digits[:count])
		return string(buf[:n + count])
	}
	if point >= count {
		copy(buf[n:], digits[:count])
		n += count
		for _ in 0 ..< point - count { buf[n] = '0'; n += 1 }
		return string(buf[:n])
	}
	copy(buf[n:], digits[:point])
	n += point
	buf[n] = '.'
	copy(buf[n + 1:], digits[point:count])
	return string(buf[:n + 1 + count - point])
}

@(private = "file")
append_bulk_spaces :: #force_inline proc(out: ^[dynamic]u8, n: int) {
	for rem := n; rem > 0; {
		take := min(rem, len(INDENT_SPACES))
		append(out, INDENT_SPACES[:take])
		rem -= take
	}
}

@(private = "file")
append_bulk_tabs :: #force_inline proc(out: ^[dynamic]u8, n: int) {
	for rem := n; rem > 0; {
		take := min(rem, len(INDENT_TABS))
		append(out, INDENT_TABS[:take])
		rem -= take
	}
}

@(private = "file")
append_indent_nl :: #force_inline proc(out: ^[dynamic]u8, cfg: ^Render_Config, depth: int) {
	if cfg.compact { return }
	append(out, '\n')
	if cfg.tab {
		append_bulk_tabs(out, depth)
		return
	}
	append_bulk_spaces(out, depth * int(max(cfg.indent, 0)))
}

@(private = "file")
has_noncanonical_escapes :: proc "contextless" (raw: []u8) -> bool {
	for pos := 0; pos < len(raw); {
		rel := bytes.index_byte(raw[pos:], '\\')
		if rel < 0 { return false }
		esc := pos + rel + 1
		if esc >= len(raw) || raw[esc] == 'u' || raw[esc] == '/' {
			return true
		}
		pos = esc + 1
	}
	return false
}

@(private = "file")
is_canonical_json_str :: #force_inline proc "contextless" (raw: []u8, spelling: u16) -> bool {
	if bytes.index_byte(raw, 0x7f) >= 0 {
		return false
	}
	if spelling & tape.SPELLING_DECODE != 0 {
		return !has_noncanonical_escapes(raw)
	}
	return true
}

@(private = "file")
Fast_Node_Frame :: struct {
	end_idx:    int,
	is_obj:     bool,
	need_comma: bool,
	expect_val: bool,
}

// Single-pass strict JSON serializer for `.Node` subtrees. Checks non-canonical escapes (`\/`, `\uXXXX`)
// only on string/key nodes flagged with `tape.SPELLING_DECODE`, and falls back when any object contains
// duplicate keys; restores `buf` and returns false on fallback.
@(private = "file")
append_fast_json_node :: proc(buf: ^[dynamic]u8, db: ^query.Doc_Block, root_idx: int, pretty: bool, alloc: runtime.Allocator) -> bool #no_bounds_check {
	if db == nil { return false }
	doc := &db.doc
	if doc.format == nil || doc.format.id != tape.FORMAT_ID_JSON || doc.partial != nil ||
	   doc.flags & {.Tolerated, .Held, .Stopped, .Cut} != {} {
		return false
	}
	nodes := doc.nodes
	if root_idx < 0 || root_idx >= len(nodes) { return false }
	root := nodes[root_idx]
	if root.role != .Value { return false }
	end_idx := root_idx + int(root.n)
	if end_idx > len(nodes) || end_idx <= root_idx { return false }

	saved := len(buf)
	src := doc.src
	reader := tape.Reader{doc = doc, index = &db.index}
	frames: [64]Fast_Node_Frame = ---
	depth := 0
	for idx := root_idx; idx < end_idx; idx += 1 {
		for depth > 0 && idx >= frames[depth - 1].end_idx {
			depth -= 1
			f := &frames[depth]
			if pretty {
				if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
				append_bulk_spaces(buf, depth * 2)
			}
			if _, aerr := append(buf, '}' if f.is_obj else ']'); aerr != nil { resize(buf, saved); return false }
		}
		if depth > 0 {
			top := &frames[depth - 1]
			if top.expect_val {
				top.expect_val = false
			} else {
				if top.need_comma {
					if _, aerr := append(buf, ','); aerr != nil { resize(buf, saved); return false }
				}
				top.need_comma = true
				if pretty {
					if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
					append_bulk_spaces(buf, depth * 2)
				}
			}
		}

		t := nodes[idx]
		if t.role == .Key {
			if depth <= 0 || !frames[depth - 1].is_obj { resize(buf, saved); return false }
			raw := src[t.lo:][:t.n]
			if !is_canonical_json_str(raw, t.spelling) { resize(buf, saved); return false }
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, ..raw); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, "\": " if pretty else "\":"); aerr != nil { resize(buf, saved); return false }
			frames[depth - 1].expect_val = true
			continue
		}
		if t.role != .Value { resize(buf, saved); return false }
		#partial switch t.kind {
		case .Null:
			if _, aerr := append(buf, "null"); aerr != nil { resize(buf, saved); return false }
		case .False:
			if _, aerr := append(buf, "false"); aerr != nil { resize(buf, saved); return false }
		case .True:
			if _, aerr := append(buf, "true"); aerr != nil { resize(buf, saved); return false }
		case .Number:
			if t.spelling & (tape.SPELLING_DECODE | tape.NUMBER_KIND) != 0 { resize(buf, saved); return false }
			if _, aerr := append(buf, ..src[t.lo:][:t.n]); aerr != nil { resize(buf, saved); return false }
		case .String:
			raw := src[t.lo:][:t.n]
			if !is_canonical_json_str(raw, t.spelling) { resize(buf, saved); return false }
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, ..raw); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
		case .Array, .Object:
			is_obj := t.kind == .Object
			if t.n <= 1 {
				if _, aerr := append(buf, "{}" if is_obj else "[]"); aerr != nil { resize(buf, saved); return false }
				continue
			}
			if is_obj && (t.spelling & tape.MAX_CHILDREN) != 1 {
				c, p, cerr := tape.children(reader, tape.Node_Index(idx), alloc)
				unique := cerr == nil && p == .Found && c.once && c.keys_n == 0
				tape.destroy_children(&c)
				if !unique { resize(buf, saved); return false }
			}
			if depth >= len(frames) { resize(buf, saved); return false }
			if _, aerr := append(buf, '{' if is_obj else '['); aerr != nil { resize(buf, saved); return false }
			frames[depth] = {end_idx = idx + int(t.n), is_obj = is_obj}
			depth += 1
		case:
			resize(buf, saved)
			return false
		}
	}
	for depth > 0 {
		depth -= 1
		f := &frames[depth]
		if pretty {
			if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
			append_bulk_spaces(buf, depth * 2)
		}
		if _, aerr := append(buf, '}' if f.is_obj else ']'); aerr != nil { resize(buf, saved); return false }
	}
	return true
}

@(private = "file")
write_json_scalar :: proc(h: ^query.Heap, out: ^[dynamic]u8, v: query.Value, cfg: ^Render_Config) -> query.Status {
	#partial switch query.type_of(v) {
	case .Absent, .Null: append_colored(out, cfg, 0, "null")
	case .False:         append_colored(out, cfg, 1, "false")
	case .True:          append_colored(out, cfg, 2, "true")
	case .String:
		color_wrap(out, cfg, 4, true)
		st := query.write_text(h, out, query.text_of(v), cfg.ascii)
		color_wrap(out, cfg, 4, false)
		return st
	case .Bytes:
		color_wrap(out, cfg, 4, true)
		st := query.write_bytes_base64(h, out, query.bytes_of(v))
		color_wrap(out, cfg, 4, false)
		return st
	case .Number:
		if v.kind == .Double && math.is_nan(v.f) {
			append_colored(out, cfg, 0, "null")
			return .Ok
		}
		color_wrap(out, cfg, 3, true)
		st := query.write_json(h, out, v, {double = jq_double})
		color_wrap(out, cfg, 3, false)
		return st
	}
	return .Ok
}

render_value_to_emitter :: proc(
	h: ^query.Heap,
	v: query.Value,
	cfg: ^Render_Config,
	prefix: []u8,
	scratch: ^[dynamic]u8,
	emit: engine.Emitter,
	stream_chunks: bool,
	nul_err: ^bool,
	rs: ^Render_Scratch = nil,
) -> (st: query.Status, stopped: bool) {
	clear(scratch)
	if len(prefix) > 0 { append(scratch, ..prefix) }
	if cfg.raw && query.type_of(v) == .String {
		txt := query.text_of(v)
		if cfg.ascii {
			if st = query.write_text(h, scratch, txt, true); st != .Ok { return st, false }
		} else {
			if cfg.raw0 && strings.index_byte(txt, 0) >= 0 {
				nul_err^ = true
				return .Error, false
			}
			append(scratch, txt)
		}
	} else {
		if cfg.seq { append(scratch, 0x1e) }
		if t := query.type_of(v); t != .Array && t != .Object {
			if st = write_json_scalar(h, scratch, v, cfg); st != .Ok { return st, false }
		} else if v.kind == .Node && !cfg.no_fast_json && !cfg.sort_keys && !cfg.ascii && !cfg.color && (cfg.compact || (!cfg.tab && cfg.indent == 2)) &&
		          append_fast_json_node(scratch, (^query.Doc_Block)(v.p), int(v.n), !cfg.compact, h.allocator) {
			// Rendered directly from strict JSON tape in a single pass.
		} else {
			local_stack: [dynamic]Render_Frame
			stack: ^[dynamic]Render_Frame
			if rs != nil {
				if rs.frames.allocator.procedure == nil { rs.frames.allocator = h.allocator }
				clear(&rs.frames)
				stack = &rs.frames
			} else {
				local_stack = make([dynamic]Render_Frame, 0, 8, h.allocator)
				stack = &local_stack
			}
			defer {
				for &f in stack^ { drop_render_frame(h, &f) }
				if rs != nil {
					clear(&rs.frames)
				} else {
					delete(local_stack)
				}
			}
			if st = open_render_container(h, scratch, stack, query.retain(v), cfg); st != .Ok { return st, false }
			depth_cap := query.depth_limit(h)
			for len(stack^) > 0 {
				if stream_chunks && emit.fn != nil && len(scratch) >= STREAM_CHUNK_FLUSH {
					if !engine.emit_bytes(emit, scratch[:]) { return .Ok, true }
					clear(scratch)
				}
				f := &stack[len(stack^) - 1]
				k, x: query.Value
				more: bool
				if f.sorted != nil {
					if more = f.i < len(f.sorted); more {
						kv := f.sorted[f.i]
						k, x = query.retain(kv.k), query.retain(kv.v)
						f.i += 1
					}
				} else {
					ns: query.Status
					k, x, more, ns = query.cursor_next(h, &f.c)
					if ns != .Ok { return ns, false }
				}
				cslot := 6 if f.object else 5
				if !more {
					if !f.first { append_indent_nl(scratch, cfg, len(stack^) - 1) }
					append_colored(scratch, cfg, cslot, "}" if f.object else "]")
					drop_render_frame(h, f)
					pop(stack)
					continue
				}
				if !f.first { append_colored(scratch, cfg, cslot, ",") }
				f.first = false
				append_indent_nl(scratch, cfg, len(stack^))
				if f.object {
					color_wrap(scratch, cfg, 7, true)
					st = query.write_text(h, scratch, query.text_of(k), cfg.ascii)
					color_wrap(scratch, cfg, 7, false)
					query.release(h, k)
					if st != .Ok {
						query.release(h, x)
						return st, false
					}
					append_colored(scratch, cfg, 6, ":")
					if !cfg.compact { append(scratch, ' ') }
				}
				if xt := query.type_of(x); xt == .Array || xt == .Object {
					if len(stack^) > depth_cap {
						query.release(h, x)
						append(scratch, TOO_DEEP_TEXT)
						continue
					}
					if st = open_render_container(h, scratch, stack, x, cfg); st != .Ok { return st, false }
					continue
				}
				st = write_json_scalar(h, scratch, x, cfg)
				query.release(h, x)
				if st != .Ok { return st, false }
			}
		}
	}
	if cfg.raw0 {
		append(scratch, 0)
	} else if !cfg.join {
		append(scratch, '\n')
	}
	if len(scratch) > 0 && !engine.emit_bytes(emit, scratch[:]) {
		return .Ok, true
	}
	return .Ok, false
}

@(private = "file")
drop_render_frame :: proc(h: ^query.Heap, f: ^Render_Frame) {
	query.cursor_close(&f.c)
	for kv in f.sorted {
		query.release(h, kv.k)
		query.release(h, kv.v)
	}
	delete(f.sorted)
	query.release(h, f.v)
	f^ = {}
}

@(private = "file")
open_render_container :: proc(h: ^query.Heap, out: ^[dynamic]u8, stack: ^[dynamic]Render_Frame, v: query.Value, cfg: ^Render_Config) -> query.Status {
	object := query.type_of(v) == .Object
	cslot := 6 if object else 5
	if query.length_of(h, v) == 0 {
		query.release(h, v)
		append_colored(out, cfg, cslot, "{}" if object else "[]")
		return .Ok
	}
	append_colored(out, cfg, cslot, "{" if object else "[")
	f := Render_Frame{v = v, first = true, object = object}
	if object && cfg.sort_keys {
		c := query.cursor_open(h, v) or_return
		defer query.cursor_close(&c)
		f.sorted = make([dynamic]Key_Val, 0, max(query.length_of(h, v), 0), h.allocator)
		for {
			k, x, more, ns := query.cursor_next(h, &c)
			if ns != .Ok {
				drop_render_frame(h, &f)
				return ns
			}
			if !more { break }
			append(&f.sorted, Key_Val{k, x})
		}
		slice.sort_by(f.sorted[:], proc(a, b: Key_Val) -> bool { return query.text_of(a.k) < query.text_of(b.k) })
	} else {
		f.c = query.cursor_open(h, v) or_return
	}
	append(stack, f)
	return .Ok
}
