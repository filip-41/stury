package capi

import "base:runtime"
import "core:c"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import schema_pkg "stury:lib/schema/schema"

// Incremental streaming partial-document C ABI (`stury_partial_*`):
// O(N) resumable chunked feeding over piece-capable formats, optional open-spine schema validation,
// RFC 6901 open-path reporting, and compact JSON / owned `stury_doc_t` snapshots.

STURY_PARTIAL_INCOMPLETE :: u32(0)
STURY_PARTIAL_COMPLETE   :: u32(1)
STURY_PARTIAL_ERROR      :: u32(2)

DEFAULT_PARTIAL_MAX_BUF :: u64(64 * 1024 * 1024) // 64 MiB safe default cap
PARTIAL_SCHEMA_MAX_ERRS :: 4096

Partial_State_C :: struct {
	status:         u32,
	_pad:           u32,
	consumed_bytes: u64,
	open_path:      cstring,
	open_path_len:  c.size_t,
}

when size_of(rawptr) == 8 {
	#assert(size_of(Partial_State_C) == 32)
	#assert(offset_of(Partial_State_C, status) == 0)
	#assert(offset_of(Partial_State_C, _pad) == 4)
	#assert(offset_of(Partial_State_C, consumed_bytes) == 8)
	#assert(offset_of(Partial_State_C, open_path) == 16)
	#assert(offset_of(Partial_State_C, open_path_len) == 24)
}

Partial_Handle :: struct {
	fmt_id:        engine.Format_Id,
	fmt_handle:    ^tape.Format,
	reads:         ^tape.Reads,
	schema:        ^schema_pkg.Compiled, // optional borrowed schema
	base_opts:     tape.Options,
	max_buf_bytes: u64,
	buf:           [dynamic]u8,
	pieces:        tape.Pieces,
	doc:           tape.Document,
	has_doc:       bool,
	fed:           bool,
	status:        u32,
	consumed:      u64,
	open_path_buf: [dynamic]u8, // fallback NUL-terminated buffer when `a == nil`
	allocator:     runtime.Allocator,
}

@(private = "file")
partial_format_supported :: proc "contextless" (id: engine.Format_Id) -> bool {
	#partial switch id {
	case .Json, .Jsonc, .Json5, .Toml_1_0, .Toml_1_1, .Xml, .Html, .Html_Fragment, .Csv, .Tsv, .Plain:
		return true
	}
	return false
}

@(private = "file")
partial_format_tracks_opened :: proc "contextless" (id: engine.Format_Id) -> bool {
	#partial switch id {
	case .Json, .Jsonc, .Json5, .Csv, .Tsv, .Plain:
		return true
	}
	return false
}

@(private = "file")
partial_clear_doc :: proc(ps: ^Partial_Handle) {
	if ps.has_doc {
		tape.destroy_document(&ps.doc)
		ps.has_doc = false
	}
}

// Formats `steps` as an RFC 6901 JSON Pointer (`""` when empty, `"/a/0/b~1c"` with `~` -> `~0`, `/` -> `~1`),
// replacing embedded NUL bytes with `?` so C callers never observe silent truncation.
@(private = "file")
append_rfc6901_step :: proc(dst: ^[dynamic]u8, step: tape.Step) -> runtime.Allocator_Error {
	append(dst, '/') or_return
	#partial switch v in step {
	case tape.Name:
		s := string(v)
		for i in 0 ..< len(s) {
			ch := s[i]
			if ch == '~' {
				append(dst, '~', '0') or_return
			} else if ch == '/' {
				append(dst, '~', '1') or_return
			} else if ch == 0 {
				append(dst, '?') or_return
			} else {
				append(dst, ch) or_return
			}
		}
	case tape.Index:
		nbuf: [32]u8 = ---
		ns := strconv.write_int(nbuf[:], i64(v), 10)
		append(dst, ..transmute([]u8)ns) or_return
	}
	return nil
}

@(private = "file")
format_open_path :: proc(dst: ^[dynamic]u8, steps: []tape.Step) -> runtime.Allocator_Error {
	clear(dst)
	for st in steps {
		append_rfc6901_step(dst, st) or_return
	}
	return nil
}

@(private = "file")
Open_Spine_Entry :: struct {
	loc: string,
	at:  u64,
}

@(private = "file")
is_open_spine_deferred_error :: proc "contextless" (e: schema_check.Check_Error) -> bool {
	if e.kind == .Missing_Field && e.keyword == "sequence" {
		return true
	}
	switch e.keyword {
	case "required", "minProperties", "minItems", "dependentRequired", "dependencies",
	     "contains", "minContains", "anyOf", "oneOf", "not", "const", "enum", "dependentSchemas",
	     "check":
		return true
	}
	return false
}

@(private = "file")
kw_skips_map_key :: proc "contextless" (seg: string) -> (skips_key: bool, descends_inst: bool) {
	switch seg {
	case "properties", "patternProperties", "attributes":
		return true, true
	case "$defs", "definitions", "dependentSchemas", "dependencies":
		return true, false
	case "additionalProperties", "unevaluatedProperties", "items", "prefixItems",
	     "additionalItems", "unevaluatedItems", "contains":
		return false, true
	}
	return false, false
}

@(private = "file")
rfc6901_prefix_at_depth :: proc "contextless" (eff: string, depth: int) -> (string, bool) {
	if depth <= 0 {
		return "", true
	}
	if len(eff) == 0 || eff[0] != '/' {
		return "", false
	}
	seen := 0
	for i := 0; i < len(eff); i += 1 {
		if eff[i] == '/' {
			if seen == depth {
				return eff[:i], true
			}
			seen += 1
		}
	}
	if seen == depth {
		return eff, true
	}
	return "", false
}

@(private = "file")
loc_on_open_spine :: proc "contextless" (loc: string, err_at: u64, spine: []Open_Spine_Entry) -> bool {
	for sp in spine {
		if sp.loc == loc && (err_at == tape.NO_BYTE || err_at >= sp.at) {
			return true
		}
	}
	return false
}

// Returns true iff `e` originates from an actual schema `"then"` / `"else"` keyword
// (skipping map keys under `"properties"`, `"$defs"`, `"definitions"`, `"dependentSchemas"`,
// `"patternProperties"`, `"dependencies"`, and `"attributes"`) whose owning container is on `spine`.
@(private = "file")
then_else_on_open_spine :: proc "contextless" (e: schema_check.Check_Error, spine: []Open_Spine_Entry) -> bool {
	eff := "" if e.instance_location == "/" else e.instance_location
	inst_depth := 0
	if len(e.keyword_path) > 0 {
		skip_next := false
		for st in e.keyword_path {
			if skip_next {
				skip_next = false
				continue
			}
			nm, ok := st.(tape.Name)
			if !ok { continue }
			s := string(nm)
			if s == "then" || s == "else" {
				if cond_loc, pok := rfc6901_prefix_at_depth(eff, inst_depth); pok && loc_on_open_spine(cond_loc, e.at, spine) {
					return true
				}
				continue
			}
			skips_key, descends := kw_skips_map_key(s)
			if skips_key { skip_next = true }
			if descends { inst_depth += 1 }
		}
		return false
	}
	loc := e.keyword_location
	skip_next := false
	for i := 0; i < len(loc); {
		if loc[i] != '/' {
			i += 1
			continue
		}
		j := i + 1
		for j < len(loc) && loc[j] != '/' { j += 1 }
		seg := loc[i + 1 : j]
		i = j
		if skip_next {
			skip_next = false
			continue
		}
		if seg == "then" || seg == "else" {
			if cond_loc, pok := rfc6901_prefix_at_depth(eff, inst_depth); pok && loc_on_open_spine(cond_loc, e.at, spine) {
				return true
			}
			continue
		}
		skips_key, descends := kw_skips_map_key(seg)
		if skips_key { skip_next = true }
		if descends { inst_depth += 1 }
	}
	return false
}

// Resolves only truly open containers extending to the end of `doc` along `open_steps`,
// bounded by `open_depth` so closed sibling duplicate keys or next-slot indices are never deferred.
@(private = "file")
resolve_open_spine_entries :: proc(
	doc: ^tape.Document,
	open_steps: []tape.Step,
	open_depth: int,
	out: ^[dynamic]Open_Spine_Entry,
	alloc: runtime.Allocator,
) -> runtime.Allocator_Error {
	if len(doc.nodes) == 0 || doc.nodes[0].kind < .Array || open_depth <= 0 {
		return nil
	}
	doc_len := u64(len(doc.nodes))
	append(out, Open_Spine_Entry{loc = "", at = doc.nodes[tape.ROOT].lo}) or_return

	pbuf := make([dynamic]u8, 0, 64, alloc) or_return
	defer delete(pbuf)
	kbuf: [128]u8 = ---
	r := tape.Reader{doc = doc}
	cur := tape.ROOT
	step_i := 0
	for len(out^) < open_depth && step_i < len(open_steps) {
		cn := doc.nodes[cur]
		next_node := tape.NO_NODE
		if cn.kind == .Object {
			nm, is_nm := open_steps[step_i].(tape.Name)
			if !is_nm { break }
			ch, p, cerr := tape.children(r, cur, alloc, .Group)
			if cerr != nil { return cerr }
			defer tape.destroy_children(&ch)
			if p != .Found { break }
			for {
				kn, vn, np := tape.next_child(r, &ch, .Group)
				if np != .Found { break }
				if u64(vn) + u64(doc.nodes[vn].n) != doc_len || doc.nodes[vn].kind < .Array {
					continue
				}
				ktok := doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, ch)
				ks, kown, kst := tape.decode_text(doc, ktok, kbuf[:], alloc)
				if kst == .Out_Of_Memory { return .Out_Of_Memory }
				matched := kst == .Ok && ks == string(nm)
				if kown != nil { delete(kown, alloc) }
				if matched { next_node = vn }
			}
		} else if cn.kind == .Array {
			want_idx, is_idx := open_steps[step_i].(tape.Index)
			if !is_idx { break }
			vn, ep := tape.element(r, cur, int(want_idx))
			if ep == .Found && u64(vn) + u64(doc.nodes[vn].n) == doc_len && doc.nodes[vn].kind >= .Array {
				next_node = vn
			}
		} else {
			break
		}
		if next_node == tape.NO_NODE { break }
		append_rfc6901_step(&pbuf, open_steps[step_i]) or_return
		cl := strings.clone(string(pbuf[:]), alloc) or_return
		if _, aerr := append(out, Open_Spine_Entry{loc = cl, at = doc.nodes[next_node].lo}); aerr != nil {
			delete(cl, alloc)
			return aerr
		}
		cur = next_node
		step_i += 1
	}
	return nil
}

@(private = "file")
err_on_open_spine :: proc "contextless" (e: schema_check.Check_Error, spine: []Open_Spine_Entry) -> bool {
	eff := "" if e.instance_location == "/" else e.instance_location
	for sp in spine {
		if sp.loc == eff && (e.at == tape.NO_BYTE || e.at == sp.at) {
			return true
		}
	}
	return false
}

@(private = "file")
partial_schema_opts :: proc "contextless" (ps: ^Partial_Handle) -> schema_check.Options {
	copts := ps.schema.opts
	if ps.base_opts.budget != {} {
		copts.budget = ps.base_opts.budget
	}
	if ps.base_opts.dups != .Default {
		copts.dups = ps.base_opts.dups
	}
	return copts
}

@(private = "file")
partial_open_depth :: proc(ps: ^Partial_Handle, doc: ^tape.Document, open_steps: []tape.Step, is_cut: bool) -> int {
	if !is_cut || len(doc.nodes) == 0 {
		return 0
	}
	if partial_format_tracks_opened(ps.fmt_id) {
		if ps.pieces.state == nil {
			return 0
		}
		return len((^hook.Piece_State)(ps.pieces.state).opened)
	}
	if doc.nodes[0].kind < .Array {
		return 0
	}
	if ps.fmt_id == .Xml && len(open_steps) == 0 {
		return 0
	}
	return len(open_steps) + 1
}

@(private = "file")
validate_partial_schema :: proc(
	a: ^Arena,
	ps: ^Partial_Handle,
	doc: ^tape.Document,
	open_steps: []tape.Step,
	is_cut: bool,
	alloc: runtime.Allocator,
) -> Err {
	if ps.schema == nil || len(doc.nodes) == 0 {
		return err_ok()
	}

	copts := partial_schema_opts(ps)
	open_depth := partial_open_depth(ps, doc, open_steps, is_cut)

	// When the root value is already closed (`!is_cut` or `open_depth == 0`), enforce the full schema immediately.
	if open_depth <= 0 {
		res := schema_check.check_document(doc, &ps.schema.plan, copts, nil, alloc)
		defer schema_check.result_destroy(&res)
		if res.valid {
			return err_ok()
		}
		if res.err.kind == .No_Memory {
			return err_static(.No_Memory, "out of memory")
		}
		if res.err.kind == .Exceeded {
			return err_static(.Budget, "budget exceeded", res.err.at)
		}
		return Err{code = .Schema_Invalid, at = res.err.at, message = partial_schema_err_msg(a, res.err, alloc)}
	}

	// Open-spine partial validation: collect errors with a bounded `Sink` and defer close-only
	// and whole-container combinator keywords strictly on truly open containers.
	sink: schema_check.Sink
	schema_check.sink_init(&sink, alloc)
	sink.max_errors = PARTIAL_SCHEMA_MAX_ERRS
	defer schema_check.sink_destroy(&sink)

	res := schema_check.check_document(doc, &ps.schema.plan, copts, &sink, alloc)
	defer schema_check.result_destroy(&res)
	if res.valid {
		return err_ok()
	}
	if sink.oom || res.err.kind == .No_Memory {
		return err_static(.No_Memory, "out of memory")
	}
	if res.err.kind == .Exceeded {
		return err_static(.Budget, "budget exceeded", res.err.at)
	}

	spine := make([dynamic]Open_Spine_Entry, 0, min(open_depth, 32), alloc)
	defer {
		for sp in spine {
			if len(sp.loc) > 0 { delete(sp.loc, alloc) }
		}
		delete(spine)
	}
	if rerr := resolve_open_spine_entries(doc, open_steps, open_depth, &spine, alloc); rerr != nil {
		return err_static(.No_Memory, "out of memory")
	}

	entries: []schema_check.Check_Error
	single: [1]schema_check.Check_Error
	if len(sink.entries) > 0 {
		entries = sink.entries[:]
	} else {
		single[0] = res.err
		entries = single[:]
	}

	for e in entries {
		if is_open_spine_deferred_error(e) && err_on_open_spine(e, spine[:]) {
			continue
		}
		if then_else_on_open_spine(e, spine[:]) {
			continue
		}
		return Err{code = .Schema_Invalid, at = e.at, message = partial_schema_err_msg(a, e, alloc)}
	}
	return err_ok()
}

@(private = "file")
partial_schema_err_msg :: proc(a: ^Arena, e: schema_check.Check_Error, alloc: runtime.Allocator) -> cstring {
	if a == nil {
		return "schema validation failed"
	}
	loc := e.instance_location if len(e.instance_location) > 0 else "/"
	detail, derr := schema_pkg.error_message(e, alloc)
	defer if derr == nil { delete(detail, alloc) }
	eff := detail if (derr == nil && len(detail) > 0) else e.expected
	parts: [5]string
	n := 0
	parts[n] = loc
	n += 1
	if len(e.keyword) > 0 {
		parts[n] = ": "
		parts[n + 1] = e.keyword
		n += 2
	}
	if len(eff) > 0 {
		parts[n] = ": "
		parts[n + 1] = eff
		n += 2
	}
	return arena_cstring_parts(a, parts[:n], "schema validation failed")
}

@(private = "file", require_results)
set_partial_state_out :: proc(
	a: ^Arena,
	ps: ^Partial_Handle,
	out_state: ^Partial_State_C,
	status: u32,
	consumed: u64,
	open_path: string,
) -> bool {
	if out_state == nil {
		return true
	}
	path_c: cstring = ""
	path_n := c.size_t(0)
	if len(open_path) > 0 {
		if a != nil {
			buf, aerr := make([]u8, len(open_path) + 1, arena_allocator(a))
			if aerr != nil || len(buf) < len(open_path) + 1 {
				return false
			}
			copy(buf, open_path)
			for i in 0 ..< len(open_path) {
				if buf[i] == 0 { buf[i] = '?' }
			}
			buf[len(open_path)] = 0
			path_c = cstring(raw_data(buf))
			path_n = c.size_t(len(open_path))
		} else {
			clear(&ps.open_path_buf)
			if _, aerr := append(&ps.open_path_buf, ..transmute([]u8)open_path); aerr != nil {
				return false
			}
			if _, zerr := append(&ps.open_path_buf, 0); zerr != nil {
				return false
			}
			for i in 0 ..< len(open_path) {
				if ps.open_path_buf[i] == 0 { ps.open_path_buf[i] = '?' }
			}
			path_c = cstring(raw_data(ps.open_path_buf))
			path_n = c.size_t(len(open_path))
		}
	}
	out_state^ = {
		status         = status,
		_pad           = 0,
		consumed_bytes = consumed,
		open_path      = path_c,
		open_path_len  = path_n,
	}
	return true
}

@(private = "file")
set_partial_error_state :: proc(out_state: ^Partial_State_C, status: u32, consumed: u64) {
	if out_state == nil {
		return
	}
	out_state^ = {
		status         = status,
		_pad           = 0,
		consumed_bytes = consumed,
		open_path      = "",
		open_path_len  = 0,
	}
}

@(private = "file")
partial_ensure_snapshot :: proc(a: ^Arena, ps: ^Partial_Handle) -> Err {
	if ps == nil {
		return err_static(.Invalid_Arg, "null partial handle")
	}
	if ps.status == STURY_PARTIAL_ERROR {
		return err_static(.Invalid_Arg, "partial stream is in error state")
	}
	if !ps.has_doc {
		if ps.status != STURY_PARTIAL_INCOMPLETE || !ps.fed || !ps.pieces.more || ps.pieces.state == nil {
			return err_static(.Invalid_Arg, "no partial document snapshot available yet")
		}
		// Build the snapshot using a fresh temporary `tape.Pieces` so a tight-budget snapshot failure
		// never corrupts `ps.pieces` or transitions `ps` to `STURY_PARTIAL_ERROR`.
		tmp_pieces := tape.Pieces{from = 0, last = false, so_far = true, allocator = ps.allocator}
		defer tape.destroy(&tmp_pieces)
		opts := ps.base_opts
		opts.pieces = &tmp_pieces
		opts.scratch = ps.allocator
		doc, berr := ps.reads.build(ps.fmt_handle, ps.buf[:], opts, ps.allocator)
		if berr != nil {
			return err_from_tape(a, berr, ps.buf[:], ps.fmt_id)
		}
		if len(doc.nodes) == 0 {
			tape.destroy_document(&doc)
			return err_static(.Invalid_Arg, "no partial document snapshot available yet")
		}
		ps.doc = doc
		ps.has_doc = true
	}
	if len(ps.doc.nodes) == 0 {
		return err_static(.Invalid_Arg, "no partial document snapshot available yet")
	}
	return err_ok()
}

@(export)
stury_partial_new :: proc "c" (
	a: ^Arena,
	fmt_id: u32,
	schema_opt: ^schema_pkg.Compiled,
	opts_opt: ^Build_Opts,
	out_partial: ^^Partial_Handle,
) -> Err {
	context = runtime.default_context()
	if out_partial == nil {
		return err_static(.Invalid_Arg, "null output partial pointer")
	}
	out_partial^ = nil
	id, fmt_ok := format_id_from_c(fmt_id)
	if !fmt_ok {
		return err_static(.Invalid_Arg, "unknown format id")
	}
	if !partial_format_supported(id) {
		return err_static(.Unsupported, "format does not support incremental partial streaming")
	}
	fe, eok := engine.entry_of_id(id)
	if !eok || fe.format == nil || fe.reads == nil || fe.reads.build == nil {
		return err_static(.Unsupported, "format does not support incremental partial streaming")
	}

	alloc := runtime.default_allocator()
	tape_opts, oerr := parse_build_opts(opts_opt, id, alloc)
	if oerr.code != .Ok {
		return oerr
	}

	ps, aerr := new(Partial_Handle, alloc)
	if aerr != nil || ps == nil {
		return err_static(.No_Memory, "out of memory")
	}
	max_buf := tape_opts.budget.memory if tape_opts.budget.memory > 0 else DEFAULT_PARTIAL_MAX_BUF
	ps^ = {
		fmt_id        = id,
		fmt_handle    = fe.format,
		reads         = fe.reads,
		schema        = schema_opt,
		base_opts     = tape_opts,
		max_buf_bytes = max_buf,
		pieces        = {from = 0, allocator = alloc},
		status        = STURY_PARTIAL_INCOMPLETE,
		allocator     = alloc,
	}
	ps.buf.allocator = alloc
	ps.open_path_buf.allocator = alloc
	_ = a
	out_partial^ = ps
	return err_ok()
}

@(export)
stury_partial_free :: proc "c" (ps: ^Partial_Handle) {
	if ps == nil {
		return
	}
	context = runtime.default_context()
	alloc := ps.allocator
	partial_clear_doc(ps)
	tape.destroy(&ps.pieces)
	delete(ps.buf)
	delete(ps.open_path_buf)
	free(ps, alloc)
}

@(export)
stury_partial_feed :: proc "c" (
	a: ^Arena,
	ps: ^Partial_Handle,
	chunk: [^]u8,
	chunk_len: c.size_t,
	is_last: bool,
	out_state: ^Partial_State_C,
) -> Err {
	context = runtime.default_context()
	if out_state != nil {
		out_state^ = {}
	}
	if ps == nil {
		return err_static(.Invalid_Arg, "null partial handle")
	}
	chunk_bytes, ok := c_bytes(chunk, chunk_len, allow_null = true)
	if !ok {
		return err_static(.Invalid_Arg, "invalid chunk buffer or length")
	}
	if ps.status == STURY_PARTIAL_ERROR {
		set_partial_error_state(out_state, STURY_PARTIAL_ERROR, ps.consumed)
		return err_static(.Invalid_Arg, "partial stream is in error state")
	}
	if ps.status == STURY_PARTIAL_COMPLETE {
		set_partial_error_state(out_state, STURY_PARTIAL_COMPLETE, ps.consumed)
		return err_static(.Invalid_Arg, "partial stream is already complete")
	}

	// Always release any cached `so_far` document BEFORE mutating `ps.buf` so `ps.doc.src` can never dangle.
	partial_clear_doc(ps)

	alloc := ps.allocator
	if u64(len(chunk_bytes)) > ps.max_buf_bytes || u64(len(ps.buf)) > ps.max_buf_bytes - u64(len(chunk_bytes)) {
		tape.destroy(&ps.pieces)
		ps.status = STURY_PARTIAL_ERROR
		set_partial_error_state(out_state, STURY_PARTIAL_ERROR, ps.consumed)
		return err_static(.Budget, "partial stream buffer exceeded memory limit", u64(len(ps.buf)))
	}
	if len(chunk_bytes) > 0 {
		if _, aerr := append(&ps.buf, ..chunk_bytes); aerr != nil {
			tape.destroy(&ps.pieces)
			ps.status = STURY_PARTIAL_ERROR
			set_partial_error_state(out_state, STURY_PARTIAL_ERROR, ps.consumed)
			return err_static(.No_Memory, "out of memory")
		}
	}

	ps.pieces.from = 0
	ps.pieces.last = is_last
	ps.pieces.so_far = ps.schema != nil

	opts := ps.base_opts
	opts.pieces = &ps.pieces
	opts.scratch = alloc

	doc, berr := ps.reads.build(ps.fmt_handle, ps.buf[:], opts, alloc)
	if berr != nil {
		ps.consumed = ps.pieces.at
		tape.destroy(&ps.pieces)
		ps.status = STURY_PARTIAL_ERROR
		set_partial_error_state(out_state, STURY_PARTIAL_ERROR, ps.consumed)
		return err_from_tape(a, berr, ps.buf[:], ps.fmt_id)
	}
	ps.fed = true

	is_cut := ps.pieces.more || .Cut in doc.flags

	// Optional open-spine schema validation.
	if ps.schema != nil {
		if serr := validate_partial_schema(a, ps, &doc, ps.pieces.open, is_cut, alloc); serr.code != .Ok {
			tape.destroy_document(&doc)
			ps.consumed = ps.pieces.at
			tape.destroy(&ps.pieces)
			ps.status = STURY_PARTIAL_ERROR
			set_partial_error_state(out_state, STURY_PARTIAL_ERROR, ps.consumed)
			return serr
		}
	}

	path_tmp := make([dynamic]u8, 0, 64, alloc)
	defer delete(path_tmp)
	if is_cut && len(ps.pieces.open) > 0 {
		if ferr := format_open_path(&path_tmp, ps.pieces.open); ferr != nil {
			tape.destroy_document(&doc)
			ps.consumed = ps.pieces.at
			tape.destroy(&ps.pieces)
			ps.status = STURY_PARTIAL_ERROR
			set_partial_error_state(out_state, STURY_PARTIAL_ERROR, ps.consumed)
			return err_static(.No_Memory, "out of memory")
		}
	}

	ps.consumed = ps.pieces.at
	next_status := STURY_PARTIAL_INCOMPLETE if is_cut else STURY_PARTIAL_COMPLETE
	if !set_partial_state_out(a, ps, out_state, next_status, ps.consumed, string(path_tmp[:]) if is_cut else "") {
		tape.destroy_document(&doc)
		tape.destroy(&ps.pieces)
		ps.status = STURY_PARTIAL_ERROR
		set_partial_error_state(out_state, STURY_PARTIAL_ERROR, ps.consumed)
		return err_static(.No_Memory, "out of memory")
	}

	if len(doc.nodes) > 0 {
		ps.doc = doc
		ps.has_doc = true
	} else {
		tape.destroy_document(&doc)
	}
	if !is_cut {
		tape.destroy(&ps.pieces)
	}
	ps.status = next_status
	return err_ok()
}

@(export)
stury_partial_snapshot_json :: proc "c" (
	a: ^Arena,
	ps: ^Partial_Handle,
	out_json: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_len, nil); perr.code != .Ok {
		return perr
	}
	if serr := partial_ensure_snapshot(a, ps); serr.code != .Ok {
		return serr
	}
	heap_alloc := runtime.default_allocator()
	snap := ps.doc
	if .Cut in snap.flags {
		snap.flags -= {.Cut}
		snap.flags += {.Synthetic_Src}
	}
	wopts := engine.Write_Options{
		non_finite = ps.fmt_id == .Json5 || ps.fmt_id == .Toml_1_0 || ps.fmt_id == .Toml_1_1 || .Non_Finite in ps.base_opts.tolerate,
	}
	text, _, werr := engine.write(&snap, engine.spec_of_id(.Json), wopts, heap_alloc)
	if werr != nil {
		return err_from_write(a, werr, &snap, engine.spec_of_id(.Json))
	}
	defer delete(text, heap_alloc)
	return finish_arena_out(a, text, {}, out_json, out_len, nil)
}

@(export)
stury_partial_snapshot_doc :: proc "c" (
	a: ^Arena,
	ps: ^Partial_Handle,
	out_doc: ^^tape.Document,
) -> Err {
	context = runtime.default_context()
	if out_doc == nil {
		return err_static(.Invalid_Arg, "null output document pointer")
	}
	out_doc^ = nil
	if serr := partial_ensure_snapshot(a, ps); serr.code != .Ok {
		return serr
	}

	heap_alloc := runtime.default_allocator()
	// For `.Cut` documents, materialize via compact JSON (or JSON5 when non-finite floats are permitted)
	// so `doc.src` is complete and valid for every downstream consumer.
	if .Cut in ps.doc.flags {
		snap := ps.doc
		snap.flags -= {.Cut}
		snap.flags += {.Synthetic_Src}
		use_json5 := ps.fmt_id == .Json5 || ps.fmt_id == .Toml_1_0 || ps.fmt_id == .Toml_1_1 || .Non_Finite in ps.base_opts.tolerate
		mat_id := engine.Format_Id.Json5 if use_json5 else engine.Format_Id.Json
		mat_spec := engine.spec_of_id(mat_id)
		text, _, werr := engine.write(&snap, mat_spec, {}, heap_alloc)
		if werr != nil {
			return err_from_write(a, werr, &snap, mat_spec)
		}
		built, berr := engine.build(text, mat_spec, {dups = ps.base_opts.dups, scratch = heap_alloc}, heap_alloc)
		if berr != nil {
			delete(text, heap_alloc)
			return err_from_tape(a, berr, nil, mat_id)
		}
		if .Owns_Src not_in built.flags {
			built.flags += {.Owns_Src}
		} else {
			delete(text, heap_alloc)
		}
		doc_ptr, nerr := new(tape.Document, heap_alloc)
		if nerr != nil || doc_ptr == nil {
			tape.destroy_document(&built)
			return err_static(.No_Memory, "out of memory")
		}
		doc_ptr^ = built
		out_doc^ = doc_ptr
		return err_ok()
	}

	cloned, cerr := tape.clone_document(&ps.doc, heap_alloc)
	if cerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	ok := false
	defer if !ok {
		tape.destroy_document(&cloned)
	}
	// Ensure the materialized document owns its own copy of `src` so it outlives `ps`.
	if .Borrowed not_in cloned.flags && .Owns_Src not_in cloned.flags && len(cloned.src) > 0 {
		src_copy, serr := make([]u8, len(cloned.src), heap_alloc)
		if serr != nil {
			return err_static(.No_Memory, "out of memory")
		}
		copy(src_copy, cloned.src)
		cloned.src = src_copy
		cloned.flags += {.Owns_Src}
	}
	doc_ptr, nerr := new(tape.Document, heap_alloc)
	if nerr != nil || doc_ptr == nil {
		return err_static(.No_Memory, "out of memory")
	}
	doc_ptr^ = cloned
	out_doc^ = doc_ptr
	ok = true
	return err_ok()
}
