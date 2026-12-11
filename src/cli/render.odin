package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:math"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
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
	dedup_all:    bool,
	to_non_json:  bool,
	to_tabular:   bool,
	to_columnar:  bool,
	to_render:    Output_Render,
	one_doc:      bool,
	grow_header:  bool,
	indent:       i8,
	colors:       [8]string,
	colors_owned: [8]bool,
	to_spec:      engine.Spec,
	to_framing:   engine.Framing,
	to_name:      string,
	write_opts:          engine.Write_Options,
	dsv_out:             tape.Dsv_Options,
	docs_emitted:        u64,
	non_clamping_json:   bool,
	guard_non_finite:    bool,
	guard_double_nf:     bool,
	target_facts:        tape.Facts,
	watch_dropped_facts: tape.Facts,
	dropped_facts_bits:  u32,
	sql_saw_str_num_cmp: i32,
}

@(private = "file")
Key_Val :: struct { k, v: query.Value }

@(private = "file")
Render_Frame :: struct {
	v:       query.Value,
	cur_key: query.Value,
	c:       query.Cursor,
	sorted:  [dynamic]Key_Val,
	i:       int,
	cur_idx: int,
	first:   bool,
	object:  bool,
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
		fr := engine.Write_Record_Framing.Seq if (o.seq || o.to_framing == .Seq) else (.Lines if o.to_framing == .Lines else .None)
		return {indent = 0 if fr == .Lines else ind, tab = false if fr == .Lines else tab, sort_keys = o.sort_keys, ascii = o.ascii, framing = fr}
	case .Toml:    return {indent = ind if (o.indent_set || o.tab) else 0, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii}
	case .Xml:     return {indent = ind, tab = tab, ascii = o.ascii, format = tape.Xml_Options{root = o.xml_root} if o.xml_root != "" else nil}
	case .Dsv:     return {sort_keys = o.sort_keys, grow_header = o.grow_header, format = o.dsv_out if o.dsv_out_set else nil}
	case .Cbor, .Msgpack: return {sort_keys = o.sort_keys}
	case .Arrow, .Parquet: return {sort_keys = o.sort_keys}
	case .Sheet:
		so := tape.Sheet_Options{sheet = o.sheet_in.sheet, no_header = o.dsv_out.no_header}
		if so.sheet != "" || so.no_header {
			return {sort_keys = o.sort_keys, format = so}
		}
		return {sort_keys = o.sort_keys}
	case .Yaml:    return {indent = ind, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii, format = tape.Yaml_Options{dialect = o.yaml_schema} if o.yaml_schema_set else nil}
	case .Html:    return {indent = ind, tab = tab, ascii = o.ascii}
	case .Dotenv:  return {sort_keys = o.sort_keys, ascii = o.ascii}
	case .Ini:     return {indent = ind if (o.indent_set || o.tab) else 0, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii}
	case .Hcl:     return {indent = ind, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii}
	}
	return {}
}

@(private)
dyn_bytes_writer :: proc(out: ^[dynamic]u8) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		#partial switch mode {
		case .Query: return io.query_utility({.Write})
		case .Write:
			if _, err := append((^[dynamic]u8)(data), ..p); err != nil { return 0, .Short_Write }
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return {procedure = stream_proc, data = out}
}

write_doc_render_to :: proc(sink_w: io.Writer, doc: ^tape.Document, kind: Output_Render, opts: engine.Render_Options, alloc: runtime.Allocator) -> engine.Write_Error {
	switch kind {
	case .Table:    return engine.write_table_to(sink_w, doc, opts, alloc)
	case .Markdown: return engine.write_markdown_to(sink_w, doc, opts, alloc)
	case .None:
	}
	return tape.Bad_Option{"to"}
}

write_doc_render :: proc(doc: ^tape.Document, kind: Output_Render, opts: engine.Render_Options, alloc: runtime.Allocator) -> ([]u8, engine.Write_Error) {
	out := make([dynamic]u8, alloc)
	if err := write_doc_render_to(dyn_bytes_writer(&out), doc, kind, opts, alloc); err != nil {
		delete(out)
		return nil, err
	}
	return out[:], nil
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

where_computed_prefix :: proc(b: ^strings.Builder, file: string, p: tape.Place, rec_index: u64, is_framed: bool) {
	if p.ok {
		if file != "" {
			strings.write_string(b, file)
			strings.write_byte(b, ':')
		}
		if p.line > 0 {
			fmt.sbprintf(b, "%d:%d (computed): ", p.line, p.col)
		} else if p.byte == 0 && is_framed {
			fmt.sbprintf(b, "record %d (computed): ", rec_index + 1)
		} else {
			fmt.sbprintf(b, "byte %d (computed): ", p.byte)
		}
		return
	}
	if file != "" {
		strings.write_string(b, file)
		strings.write_string(b, " (computed): ")
	} else {
		strings.write_string(b, "(computed): ")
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

@(private = "file")
append_bulk_repeat :: #force_inline proc(out: ^[dynamic]u8, pat: string, n: int) {
	for rem := n; rem > 0; {
		take := min(rem, len(pat))
		append(out, pat[:take])
		rem -= take
	}
}

@(private = "file")
append_indent_nl :: #force_inline proc(out: ^[dynamic]u8, cfg: ^Render_Config, depth: int) {
	if cfg.compact { return }
	append(out, '\n')
	if cfg.tab {
		append_bulk_repeat(out, INDENT_TABS, depth)
		return
	}
	append_bulk_repeat(out, INDENT_SPACES, depth * int(max(cfg.indent, 0)))
}

@(private = "file")
value_is_non_finite_guarded :: proc(h: ^query.Heap, v: query.Value, cfg: ^Render_Config) -> bool {
	if !cfg.guard_non_finite { return false }
	if v.kind == .Double {
		return cfg.guard_double_nf && !cfg.non_clamping_json && (math.is_nan(v.f) || math.is_inf(v.f))
	}
	if v.kind == .Node {
		if db := (^query.Doc_Block)(v.p); db != nil {
			if n, ok := tape.node_number(&db.doc, tape.Node_Index(v.n)); ok && n.kind == .Float {
				f := transmute(f64)n.bits
				return math.is_nan(f) || math.is_inf(f)
			}
		}
		return false
	}
	if v.kind == .Overlay {
		if nv, nst := query.number_of(h, v); nst == .Ok {
			defer query.release(h, nv)
			return nv.kind == .Double && (math.is_nan(nv.f) || math.is_inf(nv.f))
		}
	}
	return false
}

@(private = "file")
render_stack_pointer :: proc(stack: []Render_Frame, alloc: runtime.Allocator) -> (ptr: string, owned: bool) {
	if len(stack) == 0 {
		return "/", false
	}
	sb := strings.builder_make(alloc)
	for f in stack {
		if f.object {
			_ = append_pointer_seg(&sb, query.text_of(f.cur_key))
		} else {
			fmt.sbprintf(&sb, "/%d", f.cur_idx)
		}
	}
	if strings.builder_len(sb) == 0 {
		strings.builder_destroy(&sb)
		return "/", false
	}
	return strings.to_string(sb), true
}

@(private = "file")
write_json_scalar :: proc(
	h: ^query.Heap,
	out: ^[dynamic]u8,
	v: query.Value,
	cfg: ^Render_Config,
	stack: []Render_Frame = nil,
	nf_err: ^string = nil,
	err_alloc := runtime.Allocator{},
) -> query.Status {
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
		if value_is_non_finite_guarded(h, v, cfg) {
			if nf_err != nil {
				ea := err_alloc if err_alloc.procedure != nil else h.allocator
				ptr, owned := render_stack_pointer(stack, ea)
				nf_err^ = format_non_finite_json_error(ptr, ea)
				if owned { delete(ptr, ea) }
			}
			return .Error
		}
		if v.kind == .Double && (math.is_nan(v.f) || (cfg.non_clamping_json && math.is_inf(v.f))) {
			append_colored(out, cfg, 0, "null")
			return .Ok
		}
		color_wrap(out, cfg, 3, true)
		dfmt: proc(buf: []u8, f: f64) -> string = nil if cfg.non_clamping_json else jq.jq_double
		st := query.write_json(h, out, v, {double = dfmt})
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
	nf_err: ^string = nil,
	err_alloc := runtime.Allocator{},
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
			if st = write_json_scalar(h, scratch, v, cfg, nil, nf_err, err_alloc); st != .Ok { return st, false }
		} else if v.kind == .Node && v.p != nil && !cfg.no_fast_json && !cfg.sort_keys && !cfg.ascii && !cfg.color && (cfg.compact || (!cfg.tab && cfg.indent == 2)) &&
		          engine.append_fast_json_node(scratch, &(^query.Doc_Block)(v.p).doc, int(v.n), .Compact if cfg.compact else .Pretty2, false, &(^query.Doc_Block)(v.p).index, h.allocator) {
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
				if !f.first {
					append_colored(scratch, cfg, cslot, ",")
					f.cur_idx += 1
				} else {
					f.cur_idx = 0
				}
				f.first = false
				append_indent_nl(scratch, cfg, len(stack^))
				if f.object {
					color_wrap(scratch, cfg, 7, true)
					st = query.write_text(h, scratch, query.text_of(k), cfg.ascii)
					color_wrap(scratch, cfg, 7, false)
					if f.cur_key.kind != .Absent { query.release(h, f.cur_key) }
					f.cur_key = k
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
				st = write_json_scalar(h, scratch, x, cfg, stack^[:], nf_err, err_alloc)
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
	if f.cur_key.kind != .Absent {
		query.release(h, f.cur_key)
	}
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
		c, cs := query.cursor_open(h, v)
		if cs != .Ok {
			drop_render_frame(h, &f)
			return cs
		}
		defer query.cursor_close(&c)
		f.sorted = make([dynamic]Key_Val, 0, max(query.length_of(h, v), 0), h.allocator)
		for {
			k, x, more, ns := query.cursor_next(h, &c)
			if ns != .Ok {
				drop_render_frame(h, &f)
				return ns
			}
			if !more { break }
			if _, aerr := append(&f.sorted, Key_Val{k, x}); aerr != nil {
				query.release(h, k)
				query.release(h, x)
				drop_render_frame(h, &f)
				return .Error
			}
		}
		slice.sort_by(f.sorted[:], proc(a, b: Key_Val) -> bool { return query.text_of(a.k) < query.text_of(b.k) })
	} else {
		c, cs := query.cursor_open(h, v)
		if cs != .Ok {
			drop_render_frame(h, &f)
			return cs
		}
		f.c = c
	}
	if _, aerr := append(stack, f); aerr != nil {
		drop_render_frame(h, &f)
		return .Error
	}
	return .Ok
}
