package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:math"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"

DEFAULT_COLORS :: [8]string{"\e[0;90m", "\e[0;39m", "\e[0;39m", "\e[0;39m", "\e[0;32m", "\e[1;39m", "\e[1;39m", "\e[1;34m"}
@(private)
ANSI_RESET :: "\e[0m"
@(private)
TOO_DEEP_TEXT :: "<skipped: too deep>"
@(private)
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
	to_jcs:       bool,
	one_doc:      bool,
	indent:       i8,
	colors:       [8]string,
	colors_owned: [8]bool,
	to_spec:      engine.Spec,
	to_name:      string,
	write_opts:          engine.Write_Options,
	docs_emitted:        u64,
	yaml_docs_emitted:   u64,
	non_clamping_json:   bool,
	guard_non_finite:    bool,
	target_facts:        tape.Facts,
	watch_dropped_facts: tape.Facts,
	dropped_facts_bits:  u32,
	sql_saw_str_num_cmp:    i32,
	sql_param_str_num_mask: u64,
}

@(private = "file")
Key_Val :: struct { k, v: query.Value }

@(private = "file")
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
@(private)
Render_Scratch :: struct {
	frames:    [dynamic]Render_Frame,
	tasks:     [dynamic]Token_Task,
	children:  [dynamic]Token_Task,
	num_buf:   [dynamic]u8,
	nf_err:    string,
	err_alloc: runtime.Allocator,
}

@(private)
render_scratch_init :: proc(rs: ^Render_Scratch, alloc: runtime.Allocator) {
	rs.frames.allocator = alloc
	rs.tasks.allocator = alloc
	rs.children.allocator = alloc
	rs.num_buf.allocator = alloc
	rs.err_alloc = alloc
}

@(private)
render_scratch_destroy :: proc(rs: ^Render_Scratch) {
	if rs.nf_err != "" && rs.err_alloc.procedure != nil {
		delete(rs.nf_err, rs.err_alloc)
	}
	delete(rs.frames)
	delete(rs.tasks)
	delete(rs.children)
	delete(rs.num_buf)
	rs^ = {}
}

@(private)
make_write_opts :: proc(o: ^Options, sp: engine.Spec, indent_val: i8) -> engine.Write_Options {
	if sp == nil {
		return {}
	}
	e, ok := engine.entry_of_spec(sp)
	if !ok { return {} }
	ind := u8(0) if o.compact else u8(max(indent_val, 0))
	tab := o.tab && !o.compact
	switch e.family {
	case .Json:
		fr := engine.Write_Record_Framing.Seq if (o.seq || o.to_framing == .Seq) else (.Lines if o.to_framing == .Lines else .None)
		jcs := o.to_jcs && e.id == .Json
		return {indent = 0 if (fr == .Lines || jcs) else ind, tab = false if (fr == .Lines || jcs) else tab, sort_keys = o.sort_keys || jcs, ascii = false if jcs else o.ascii, framing = fr, jcs = jcs, non_finite = !jcs && .Non_Finite in o.json_tolerate}
	case .Toml, .Ini: return {indent = ind if (o.indent_set || o.tab) else 0, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii}
	case .Xml:
		if o.xml_root != "" || o.xml_mixed_allow {
			return {indent = ind, tab = tab, ascii = o.ascii, format = tape.Xml_Options{root = o.xml_root, allow_mixed = o.xml_mixed_allow}}
		}
		return {indent = ind, tab = tab, ascii = o.ascii}
	case .Dsv:
		if o.dsv_out_set || o.infer {
			dout := o.dsv_out
			if o.infer { dout.infer = true }
			return {sort_keys = o.sort_keys, grow_header = o.grow_header, format = dout}
		}
		return {sort_keys = o.sort_keys, grow_header = o.grow_header}
	case .Cbor, .Msgpack, .Arrow, .Parquet, .Bstury: return {sort_keys = o.sort_keys}
	case .Sheet:
		sh_name := o.out_sheet
		if sh_name == "" && o.sheet_in.selector == .Sheet && o.sheet_in.sheet != "" && !is_pure_ascii_digits(o.sheet_in.sheet) {
			sh_name = o.sheet_in.sheet
		}
		so := tape.Sheet_Options{sheet = sh_name, no_header = o.dsv_out.no_header, flags = o.sheet_out_flags}
		if so.sheet != "" || so.no_header || so.flags != {} {
			return {sort_keys = o.sort_keys, format = so}
		}
		return {sort_keys = o.sort_keys}
	case .Yaml:
		out_ydialect, out_yset := effective_out_yaml_schema(o)
		return {indent = ind, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii, format = tape.Yaml_Options{dialect = out_ydialect} if out_yset else nil}
	case .Html:        return {indent = ind, tab = tab, ascii = o.ascii}
	case .Hcl:        return {indent = ind, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii}
	case .Dotenv:     return {sort_keys = o.sort_keys, ascii = o.ascii}
	case .Properties: return {sort_keys = o.sort_keys, ascii = o.ascii}
	case .Lua:        return {indent = ind, tab = tab, sort_keys = o.sort_keys, ascii = o.ascii}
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

@(private)
cli_render_opts :: proc(o: ^Options) -> engine.Render_Options {
	mw := o.max_width
	if mw <= 0 && o.stdout_is_tty && o.to_render == .Table {
		mw = stdout_terminal_width()
	}
	return {
		node      = tape.ROOT,
		sort_keys = o.sort_keys,
		compact   = o.compact,
		no_header = o.dsv_out.no_header,
		max_width = mw,
		color     = o.color_mode == .Always && o.to_render == .Table,
	}
}

@(private)
write_doc_render_to :: proc(sink_w: io.Writer, doc: ^tape.Document, kind: Output_Render, opts: engine.Render_Options, alloc: runtime.Allocator) -> engine.Write_Error {
	switch kind {
	case .Table:    return engine.render_to(sink_w, doc, .Table, opts, alloc)
	case .Markdown: return engine.render_to(sink_w, doc, .Markdown, opts, alloc)
	case .None:
	}
	return tape.Bad_Option{"to"}
}

@(private)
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

@(private)
where_prefix :: proc(b: ^strings.Builder, file: string, p: tape.Place, computed := false, rec_index := u64(0), is_framed := false) {
	if computed && !p.ok {
		if file != "" {
			strings.write_string(b, file)
			strings.write_byte(b, ' ')
		}
		strings.write_string(b, "(computed): ")
		return
	}
	if file != "" {
		strings.write_string(b, file)
		strings.write_byte(b, ':')
	}
	suffix := " (computed): " if computed else ": "
	if p.line > 0 {
		fmt.sbprintf(b, "%d:%d%s", p.line, p.col, suffix)
	} else if computed && p.byte == 0 && is_framed {
		fmt.sbprintf(b, "record %d%s", rec_index + 1, suffix)
	} else {
		fmt.sbprintf(b, "byte %d%s", p.byte, suffix)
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
value_is_non_finite_guarded :: #force_inline proc(h: ^query.Heap, v: query.Value, cfg: ^Render_Config) -> bool {
	if !cfg.guard_non_finite || v.kind == .Int || v.kind == .Double { return false }
	if v.kind == .Node {
		db := (^query.Doc_Block)(v.p)
		if db == nil { return false }
		doc := &db.doc
		if doc.format != nil && doc.format.id == tape.FORMAT_ID_JSON {
			return false
		}
		at := tape.Node_Index(v.n)
		if uint(at) >= uint(len(doc.nodes)) { return false }
		node := doc.nodes[at]
		if node.kind != .Number { return false }
		if (doc.format == nil || .Binary not_in doc.format.caps) && .Held not_in doc.flags && node.n > 0 && node.lo <= u64(len(doc.src)) && u64(node.n) <= u64(len(doc.src)) - node.lo {
			s := doc.src[node.lo:][:node.n]
			b0 := s[0]
			if (b0 == '-' || b0 == '+') && len(s) > 1 {
				b0 = s[1]
			}
			if b0 >= '0' && b0 <= '9' {
				return false
			}
		}
		if n, ok := tape.node_number(doc, at); ok && n.kind == .Float {
			f := transmute(f64)n.bits
			return math.is_nan(f) || math.is_inf(f)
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

@(private = "file", cold, optimization_mode = "favor_size")
render_stack_pointer :: #force_no_inline proc(h: ^query.Heap, stack: []Render_Frame, alloc: runtime.Allocator) -> (ptr: string, owned: bool) {
	if len(stack) == 0 {
		return "/", false
	}
	sb := strings.builder_make(alloc)
	for f in stack {
		idx := max(f.i - 1, 0)
		if !f.object {
			fmt.sbprintf(&sb, "/%d", idx)
		} else if f.sorted != nil {
			if idx < len(f.sorted) {
				_ = tape.append_pointer_seg(&sb.buf, query.text_of(f.sorted[idx].k))
			}
		} else if c, cs := query.cursor_open(h, f.v); cs == .Ok {
			defer query.cursor_close(&c)
			step := 0
			for {
				ck, cx, more, ns := query.cursor_next(h, &c)
				if ns != .Ok || !more { break }
				if step == idx {
					_ = tape.append_pointer_seg(&sb.buf, query.text_of(ck))
					query.release(h, ck)
					query.release(h, cx)
					break
				}
				query.release(h, ck)
				query.release(h, cx)
				step += 1
			}
		}
	}
	if strings.builder_len(sb) == 0 {
		strings.builder_destroy(&sb)
		return "/", false
	}
	return strings.to_string(sb), true
}

@(private = "file", cold, optimization_mode = "favor_size")
clear_nf_err :: #force_no_inline proc(h: ^query.Heap, rs: ^Render_Scratch) {
	ea := rs.err_alloc if rs.err_alloc.procedure != nil else h.allocator
	delete(rs.nf_err, ea)
	rs.nf_err = ""
}

@(private = "file", cold, optimization_mode = "favor_size")
record_non_finite_error :: #force_no_inline proc(h: ^query.Heap, rs: ^Render_Scratch) {
	if rs.nf_err != "" { clear_nf_err(h, rs) }
	ea := rs.err_alloc if rs.err_alloc.procedure != nil else h.allocator
	ptr, owned := render_stack_pointer(h, rs.frames[:], ea)
	rs.nf_err = format_non_finite_json_error(ptr, ea)
	if owned { delete(ptr, ea) }
}

@(private = "file")
write_json_scalar :: proc(
	h: ^query.Heap,
	out: ^[dynamic]u8,
	v: query.Value,
	cfg: ^Render_Config,
	rs: ^Render_Scratch,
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
			record_non_finite_error(h, rs)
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

@(private)
Count_Only_Emitter :: struct {
	count:    u64,
	limit:    u64,
	exceeded: bool,
}

@(private)
count_only_emitter :: proc(ce: ^Count_Only_Emitter) -> engine.Emitter {
	cb :: proc(data: rawptr, b: []u8) -> bool {
		c := (^Count_Only_Emitter)(data)
		if c.exceeded || u64(len(b)) > c.limit - min(c.count, c.limit) {
			c.exceeded = true
			return false
		}
		c.count += u64(len(b))
		return true
	}
	return {fn = cb, data = ce}
}

@(private)
render_value_to_emitter :: proc(
	h: ^query.Heap,
	v: query.Value,
	cfg: ^Render_Config,
	prefix: []u8,
	scratch: ^[dynamic]u8,
	emit: engine.Emitter,
	stream_chunks: bool,
	nul_err: ^bool,
	rs: ^Render_Scratch,
	cap_room: u64 = 0,
	cap_active := false,
	cap_exceeded: ^bool = nil,
) -> (st: query.Status, stopped: bool) {
	clear(scratch)
	if h.tainted { return .Error, false }
	if rs.nf_err != "" { clear_nf_err(h, rs) }
	clear(&rs.frames)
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
			if st = write_json_scalar(h, scratch, v, cfg, rs); st != .Ok { return st, false }
		} else if v.kind == .Node && v.p != nil && !cfg.no_fast_json && !cfg.sort_keys && !cfg.ascii && !cfg.color && (cfg.compact || (!cfg.tab && cfg.indent == 2)) &&
		          engine.append_fast_json_node(scratch, &(^query.Doc_Block)(v.p).doc, int(v.n), .Compact if cfg.compact else .Pretty2, false, &(^query.Doc_Block)(v.p).index, h.allocator) {
			// Rendered directly from strict JSON tape in a single pass.
		} else {
			if rs.frames.allocator.procedure == nil { rs.frames.allocator = h.allocator }
			stack := &rs.frames
			defer {
				for &f in stack^ { drop_render_frame(h, &f) }
				clear(stack)
			}
			if st = open_render_container(h, scratch, stack, query.retain(v), cfg); st != .Ok { return st, false }
			depth_cap := query.depth_limit(h)
			cap_checked := false
			for len(stack^) > 0 {
				if stream_chunks && !query.value_has_partial(v) && emit.fn != nil && len(scratch) >= STREAM_CHUNK_FLUSH {
					if !cap_checked && cap_active {
						cap_checked = true
						ce := Count_Only_Emitter{limit = cap_room}
						c_scratch := make([dynamic]u8, 0, min(STREAM_CHUNK_FLUSH, 4096), h.allocator)
						defer delete(c_scratch)
						c_rs: Render_Scratch
						render_scratch_init(&c_rs, h.allocator)
						defer render_scratch_destroy(&c_rs)
						c_nul := false
						c_st, _ := render_value_to_emitter(h, v, cfg, prefix, &c_scratch, count_only_emitter(&ce), true, &c_nul, &c_rs)
						if ce.exceeded {
							if cap_exceeded != nil { cap_exceeded^ = true }
							return .Ok, true
						}
						if c_st != .Ok {
							if c_nul { nul_err^ = true }
							if c_rs.nf_err != "" {
								rs.nf_err = c_rs.nf_err
								c_rs.nf_err = ""
							}
							return c_st, false
						}
					}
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
					if more { f.i += 1 }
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
					if len(stack^) >= depth_cap {
						query.release(h, x)
						return query.fail(h, .Depth, .To_Text, detail = "output exceeds maximum nesting depth"), false
					}
					if st = open_render_container(h, scratch, stack, x, cfg); st != .Ok { return st, false }
					continue
				}
				st = write_json_scalar(h, scratch, x, cfg, rs)
				query.release(h, x)
				if st != .Ok { return st, false }
			}
		}
	}
	if h.tainted {
		return .Error, false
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
	n := query.length_of(h, v)
	if h.tainted {
		query.release(h, v)
		return .Error
	}
	if n == 0 {
		query.release(h, v)
		append_colored(out, cfg, cslot, "{}" if object else "[]")
		return .Ok
	}
	append_colored(out, cfg, cslot, "{" if object else "[")
	f := Render_Frame{v = v, first = true, object = object}
	c, cs := query.cursor_open(h, v)
	if cs != .Ok {
		drop_render_frame(h, &f)
		return cs
	}
	if object && cfg.sort_keys {
		defer query.cursor_close(&c)
		f.sorted = make([dynamic]Key_Val, 0, max(n, 0), h.allocator)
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
		base_sort.by(f.sorted[:], proc(a, b: Key_Val) -> bool { return query.text_of(a.k) < query.text_of(b.k) })
	} else {
		f.c = c
	}
	if _, aerr := append(stack, f); aerr != nil {
		drop_render_frame(h, &f)
		return .Error
	}
	return .Ok
}
