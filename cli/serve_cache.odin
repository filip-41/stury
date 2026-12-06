package cli

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:jq"
import "stury:lib/core/tape"
import "stury:lib/schema/ddl"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"
import "stury:stury"

// Refcounted thread-safe LRU cache, server state lifecycle, contained file/module loading,
// and compilation entry points for `stury serve`.

@(private)
Serve_Cache_Kind :: enum u8 {
	Jq,
	Jsonpath,
	Sql,
	Schema,
}

@(private)
Serve_Schema_Fmt :: enum u8 {
	Json,
	Yaml,
	Ddl,
	Xsd,
	Dtd,
}

@(private)
Serve_Cache_Entry :: struct {
	kind:        Serve_Cache_Kind,
	key_hash:    u64,
	key_hex:     [16]u8,
	opts_key:    string,
	source:      string,
	jq_prog:     ^stury.Jq_Program,
	jp_prog:     ^stury.Jsonpath_Program,
	sql_prog:    ^stury.Sql_Program,
	schema_prog: ^schema.Compiled,
	prev:        ^Serve_Cache_Entry,
	next:        ^Serve_Cache_Entry,
	in_cache:    bool,
	refcount:    i32,
	allocator:   runtime.Allocator,
}

@(private)
Serve_Cache :: struct {
	lock:        sync.Mutex,
	max_entries: int,
	count:       int,
	hits:        u64,
	misses:      u64,
	evictions:   u64,
	head:        ^Serve_Cache_Entry,
	tail:        ^Serve_Cache_Entry,
	alloc:       runtime.Allocator,
}

@(private)
Serve_State :: struct {
	o:                 ^Options,
	cache:             Serve_Cache,
	alloc_guard:       Locked_Allocator,
	lalloc:            runtime.Allocator,
	root_dir:          string,
	root_dir_owned:    bool,
	mod_search_dirs:   [dynamic]string, // immutable after `serve_state_init`; safe to share across cached `jq.Program`s
	max_request_bytes: u64,
	idle_timeout_ms:   u64,
	conn_timeout_ms:   u64,
	max_conns:         int,
	allow_files:       bool,
	total_requests:    u64,
	active_conns:      i32,
	cancel:            u32,
}

@(private)
serve_state_init :: proc(srv: ^Serve_State, o: ^Options, alloc: runtime.Allocator) {
	srv^ = {
		o                 = o,
		max_request_bytes = o.serve_max_request_bytes,
		idle_timeout_ms   = o.serve_idle_timeout_ms,
		conn_timeout_ms   = o.serve_conn_timeout_ms,
		max_conns         = o.serve_max_conns,
		allow_files       = o.serve_allow_files,
	}
	srv.lalloc = locked_allocator_of(&srv.alloc_guard, alloc)
	srv.cache = {
		max_entries = o.serve_max_cache,
		alloc       = srv.lalloc,
	}
	if o.schema_ref != "" {
		srv.root_dir = o.schema_ref
	} else if cwd, cerr := os.get_working_directory(srv.lalloc); cerr == nil && cwd != "" {
		srv.root_dir = cwd
		srv.root_dir_owned = true
	} else {
		srv.root_dir = "."
	}
	srv.mod_search_dirs.allocator = srv.lalloc
	if srv.allow_files {
		for d in o.lib_dirs {
			if d != "" && !slice.contains(srv.mod_search_dirs[:], d) {
				append(&srv.mod_search_dirs, d)
			}
		}
		if srv.root_dir != "" && !slice.contains(srv.mod_search_dirs[:], srv.root_dir) {
			append(&srv.mod_search_dirs, srv.root_dir)
		}
	}
}

@(private)
serve_state_destroy :: proc(srv: ^Serve_State) {
	if srv == nil {
		return
	}
	serve_cache_destroy(&srv.cache)
	delete(srv.mod_search_dirs)
	if srv.root_dir_owned && srv.root_dir != "" {
		delete(srv.root_dir, srv.lalloc)
	}
	locked_allocator_destroy(&srv.alloc_guard)
	srv^ = {}
}

@(private = "file")
fnv1a_u64 :: proc "contextless" (kind: Serve_Cache_Kind, opts_key, source: string) -> u64 {
	h := u64(14695981039346656037)
	FNV_PRIME :: u64(1099511628211)
	h = (h ~ u64(kind)) * FNV_PRIME
	h = (h ~ 0xff) * FNV_PRIME
	for b in transmute([]u8)opts_key {
		h = (h ~ u64(b)) * FNV_PRIME
	}
	h = (h ~ 0xfe) * FNV_PRIME
	for b in transmute([]u8)source {
		h = (h ~ u64(b)) * FNV_PRIME
	}
	return h
}

@(private = "file")
format_hex_u64 :: proc "contextless" (v: u64) -> [16]u8 {
	hex := "0123456789abcdef"
	out: [16]u8
	x := v
	for i := 15; i >= 0; i -= 1 {
		out[i] = hex[x & 0xf]
		x >>= 4
	}
	return out
}

@(private = "file")
serve_cache_unlink :: proc(c: ^Serve_Cache, e: ^Serve_Cache_Entry) {
	if e.prev != nil {
		e.prev.next = e.next
	} else if c.head == e {
		c.head = e.next
	}
	if e.next != nil {
		e.next.prev = e.prev
	} else if c.tail == e {
		c.tail = e.prev
	}
	e.prev = nil
	e.next = nil
	e.in_cache = false
}

@(private = "file")
serve_cache_push_head :: proc(c: ^Serve_Cache, e: ^Serve_Cache_Entry) {
	e.prev = nil
	e.next = c.head
	if c.head != nil {
		c.head.prev = e
	} else {
		c.tail = e
	}
	c.head = e
	e.in_cache = true
}

@(private = "file")
serve_cache_entry_destroy :: proc(e: ^Serve_Cache_Entry) {
	if e == nil {
		return
	}
	a := e.allocator
	if e.jq_prog != nil {
		stury.jq_destroy(e.jq_prog)
	}
	if e.jp_prog != nil {
		stury.jsonpath_destroy(e.jp_prog)
	}
	if e.sql_prog != nil {
		stury.sql_destroy(e.sql_prog)
	}
	if e.schema_prog != nil {
		stury.schema_destroy(e.schema_prog)
	}
	if len(e.opts_key) > 0 {
		delete(e.opts_key, a)
	}
	if len(e.source) > 0 {
		delete(e.source, a)
	}
	free(e, a)
}

@(private)
serve_cache_entry_release :: proc(e: ^Serve_Cache_Entry) {
	if e == nil {
		return
	}
	if sync.atomic_sub(&e.refcount, 1) == 1 {
		serve_cache_entry_destroy(e)
	}
}

@(private = "file")
serve_cache_get :: proc(c: ^Serve_Cache, kind: Serve_Cache_Kind, opts_key, source: string, key_hash: u64) -> (^Serve_Cache_Entry, bool) {
	if c.max_entries <= 0 {
		sync.mutex_guard(&c.lock)
		c.misses += 1
		return nil, false
	}
	sync.mutex_guard(&c.lock)
	for cur := c.head; cur != nil; cur = cur.next {
		if cur.key_hash == key_hash && cur.kind == kind && cur.opts_key == opts_key && cur.source == source {
			if cur != c.head {
				serve_cache_unlink(c, cur)
				serve_cache_push_head(c, cur)
			}
			sync.atomic_add(&cur.refcount, 1)
			c.hits += 1
			return cur, true
		}
	}
	c.misses += 1
	return nil, false
}

// Inserts `e` (caller holds refcount=1) into `c` when `max_entries > 0`.
// Returns the live entry (caller still holds +1 refcount to release via `serve_cache_entry_release`).
@(private = "file")
serve_cache_put :: proc(c: ^Serve_Cache, e: ^Serve_Cache_Entry) -> ^Serve_Cache_Entry {
	if c.max_entries <= 0 {
		return e
	}
	evicted: ^Serve_Cache_Entry
	duplicate: ^Serve_Cache_Entry
	{
		sync.mutex_guard(&c.lock)
		for cur := c.head; cur != nil; cur = cur.next {
			if cur.key_hash == e.key_hash && cur.kind == e.kind && cur.opts_key == e.opts_key && cur.source == e.source {
				if cur != c.head {
					serve_cache_unlink(c, cur)
					serve_cache_push_head(c, cur)
				}
				sync.atomic_add(&cur.refcount, 1)
				duplicate = cur
				break
			}
		}
		if duplicate == nil {
			if c.count >= c.max_entries && c.tail != nil {
				evicted = c.tail
				serve_cache_unlink(c, evicted)
				c.count -= 1
				c.evictions += 1
			}
			serve_cache_push_head(c, e)
			c.count += 1
			sync.atomic_add(&e.refcount, 1) // cache's own reference
		}
	}
	if duplicate != nil {
		serve_cache_entry_release(e)
		return duplicate
	}
	if evicted != nil {
		serve_cache_entry_release(evicted)
	}
	return e
}

@(private = "file")
serve_cache_destroy :: proc(c: ^Serve_Cache) {
	sync.mutex_lock(&c.lock)
	cur := c.head
	c.head = nil
	c.tail = nil
	c.count = 0
	sync.mutex_unlock(&c.lock)
	for cur != nil {
		nxt := cur.next
		cur.prev = nil
		cur.next = nil
		cur.in_cache = false
		serve_cache_entry_release(cur)
		cur = nxt
	}
}

// ---- Contained File & Module Loading ----

@(private = "file")
Serve_Mod_Compile_Ctx :: struct {
	srv:             ^Serve_State,
	denied:          bool,
	budget_exceeded: bool,
}

@(private = "file")
serve_read_module_in_dirs :: proc(dirs: []string, budget: tape.Budget, path: string, alloc: runtime.Allocator) -> (text: string, ok, exceeded: bool) {
	for d in dirs {
		if d == "" { continue }
		rc := Ref_Ctx{dir = d, budget = budget, alloc = alloc}
		ex := false
		if raw, rok := schema_vfs_read_contained(&rc, path, alloc, &ex); rok {
			return string(raw), true, false
		}
		if ex {
			return "", false, true
		}
	}
	return "", false, false
}

// Compile-time jq module loader (records `denied` / `budget_exceeded` on stack context).
// Replaced immediately after `stury.jq_compile` succeeds so cached programs never hold stack pointers.
@(private = "file")
serve_jq_mod_read_compile :: proc(data: rawptr, path: string, alloc: runtime.Allocator) -> (string, bool) {
	ctx := (^Serve_Mod_Compile_Ctx)(data)
	if ctx == nil || ctx.srv == nil || !ctx.srv.allow_files {
		if ctx != nil { ctx.denied = true }
		return "", false
	}
	text, ok, ex := serve_read_module_in_dirs(ctx.srv.mod_search_dirs[:], ctx.srv.o.budget, path, alloc)
	if ok {
		return text, true
	}
	if ex {
		ctx.budget_exceeded = true
	} else {
		ctx.denied = true
	}
	return "", false
}

// Runtime jq module loader attached to cached `^jq.Program` when `--allow-files` is enabled.
// Reads strictly from immutable `Serve_State` fields with zero shared mutable state (TSan-safe).
@(private = "file")
serve_jq_mod_read_runtime :: proc(data: rawptr, path: string, alloc: runtime.Allocator) -> (string, bool) {
	srv := (^Serve_State)(data)
	if srv == nil || !srv.allow_files {
		return "", false
	}
	text, ok, _ := serve_read_module_in_dirs(srv.mod_search_dirs[:], srv.o.budget, path, alloc)
	return text, ok
}

@(private = "file")
Serve_Ref_Deny_Ctx :: struct {
	denied: bool,
}

@(private = "file")
serve_ref_deny_doc :: proc(data: rawptr, _: string, _: runtime.Allocator) -> (tape.Document, bool, bool, schema.Error) {
	if ctx := (^Serve_Ref_Deny_Ctx)(data); ctx != nil {
		ctx.denied = true
	}
	return {}, false, false, {}
}

@(private = "file")
serve_ref_deny_bytes :: proc(data: rawptr, _: string, _: runtime.Allocator) -> ([]u8, bool, bool) {
	if ctx := (^Serve_Ref_Deny_Ctx)(data); ctx != nil {
		ctx.denied = true
	}
	return nil, false, false
}

@(private)
serve_read_contained_file :: proc(srv: ^Serve_State, path: string, budget: tape.Budget, read_alloc, err_alloc: runtime.Allocator) -> (data: []u8, err_code, err_msg: string) {
	if !srv.allow_files {
		return nil, "FORBIDDEN_IO", strings.clone("file access is disabled (start server with --allow-files)", err_alloc)
	}
	if path == "" || strings.contains(path, "://") {
		return nil, "FORBIDDEN_IO", strings.clone("invalid or unsupported file path", err_alloc)
	}
	rc := Ref_Ctx{dir = srv.root_dir, budget = budget, alloc = err_alloc}
	exceeded := false
	raw, ok := schema_vfs_read_contained(&rc, path, read_alloc, &exceeded)
	if !ok {
		if exceeded {
			return nil, "BUDGET_EXCEEDED", strings.clone("file size exceeds memory budget", err_alloc)
		}
		return nil, "FORBIDDEN_IO", fmt.aprintf("cannot read contained file %q", path, allocator = err_alloc)
	}
	return raw, "", ""
}

// ---- Compile & Cache Acquisition ----

@(private = "file")
build_jq_opts_key :: proc(var_names: []string, allow_files: bool, root_dir: string, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 64, alloc)
	strings.write_string(&sb, "jq:")
	if allow_files {
		strings.write_string(&sb, "f=1:")
		strings.write_string(&sb, root_dir)
	} else {
		strings.write_string(&sb, "f=0")
	}
	if len(var_names) > 0 {
		strings.write_string(&sb, ":v=")
		for v, i in var_names {
			if i > 0 { strings.write_byte(&sb, 0) }
			strings.write_string(&sb, v)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
build_schema_opts_key :: proc(
	sfmt: Serve_Schema_Fmt,
	draft: Maybe(schema.Draft),
	format_assert: bool,
	dups: tape.Duplicates,
	allow_files: bool,
	root_dir: string,
	alloc: runtime.Allocator,
) -> string {
	sb := strings.builder_make(0, 64, alloc)
	d_int := -1
	if dv, has_d := draft.?; has_d { d_int = int(dv) }
	fmt.sbprintf(&sb, "sc:%d:%d:%d:%d:%d", int(sfmt), d_int, 1 if format_assert else 0, int(dups), 1 if allow_files else 0)
	if allow_files {
		strings.write_byte(&sb, ':')
		strings.write_string(&sb, root_dir)
	}
	return strings.to_string(sb)
}

@(private)
serve_compile_or_get_jq :: proc(
	srv: ^Serve_State,
	source: string,
	sorted_vars: []string,
	req_alloc: runtime.Allocator,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	opts_key := build_jq_opts_key(sorted_vars, srv.allow_files, srv.root_dir, req_alloc)
	defer delete(opts_key, req_alloc)
	kh := fnv1a_u64(.Jq, opts_key, source)
	if hit, ok := serve_cache_get(&srv.cache, .Jq, opts_key, source, kh); ok {
		return hit, true, "", "", 0, 0
	}

	ca := srv.cache.alloc
	all_vars := make([dynamic]string, 0, len(sorted_vars) + 2, req_alloc)
	defer delete(all_vars)
	append(&all_vars, "ARGS", "JQ_BUILD_CONFIGURATION")
	for v in sorted_vars {
		if !slice.contains(all_vars[:], v) {
			append(&all_vars, v)
		}
	}

	mod_ctx := Serve_Mod_Compile_Ctx{srv = srv}
	deny_search := [1]string{"."}
	compile_search := srv.mod_search_dirs[:] if srv.allow_files else deny_search[:]
	mods := jq.Modules{
		loader = {data = &mod_ctx, read = serve_jq_mod_read_compile, parse_json = engine.parse_json_hook},
		search = compile_search,
		origin = srv.root_dir if srv.allow_files else ".",
	}
	embed_reg := stury.embed_registry()
	prog, errs := stury.jq_compile(source, {variables = all_vars[:], modules = mods, embed = &embed_reg}, ca)
	if len(errs) > 0 || prog == nil {
		defer stury.jq_destroy(prog)
		if mod_ctx.budget_exceeded {
			return nil, false, "BUDGET_EXCEEDED", strings.clone("jq module file exceeds memory budget", req_alloc), 0, 0
		}
		if mod_ctx.denied {
			msg := "jq module file access is disabled (start server with --allow-files)" if !srv.allow_files else "jq module file access denied outside allowed directories"
			return nil, false, "FORBIDDEN_IO", strings.clone(msg, req_alloc), 0, 0
		}
		if len(errs) > 0 {
			e0 := errs[0]
			if e0.kind == .Located && len(e0.src) > 0 {
				pl := tape.offset_place(transmute([]u8)e0.src, nil, u64(max(e0.loc.start, 0)))
				err_line, err_col = pl.line, pl.col
			}
			msg := stury.jq_compile_error_message(errs, req_alloc)
			return nil, false, "COMPILE_ERROR", msg, err_line, err_col
		}
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory compiling jq filter", req_alloc), 0, 0
	}

	// Replace stack-bound compile-time module context with server-lifetime state before caching
	// so runtime `modulemeta` never dereferences a dead stack frame or races across workers.
	if srv.allow_files {
		prog.prog.modules = {
			loader = {data = srv, read = serve_jq_mod_read_runtime, parse_json = engine.parse_json_hook},
			search = srv.mod_search_dirs[:],
			origin = srv.root_dir,
		}
	} else {
		prog.prog.modules = {}
	}

	ne, aerr := new(Serve_Cache_Entry, ca)
	if aerr != nil {
		stury.jq_destroy(prog)
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc), 0, 0
	}
	ne^ = {
		kind      = .Jq,
		key_hash  = kh,
		key_hex   = format_hex_u64(kh),
		opts_key  = strings.clone(opts_key, ca),
		source    = strings.clone(source, ca),
		jq_prog   = prog,
		refcount  = 1,
		allocator = ca,
	}
	return serve_cache_put(&srv.cache, ne), false, "", "", 0, 0
}

@(private)
serve_compile_or_get_jsonpath :: proc(
	srv: ^Serve_State,
	source: string,
	req_alloc: runtime.Allocator,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	opts_key := "jp"
	kh := fnv1a_u64(.Jsonpath, opts_key, source)
	if hit, ok := serve_cache_get(&srv.cache, .Jsonpath, opts_key, source, kh); ok {
		return hit, true, "", "", 0, 0
	}

	ca := srv.cache.alloc
	prog, jerr := stury.jsonpath_compile(source, {}, ca)
	if jerr.kind != .None || prog == nil {
		if prog != nil { stury.jsonpath_destroy(prog) }
		pl := tape.offset_place(transmute([]u8)source, nil, u64(max(jerr.offset, 0)))
		msg := strings.clone(jerr.message if jerr.message != "" else "invalid JSONPath expression", req_alloc)
		return nil, false, "COMPILE_ERROR", msg, pl.line, pl.col
	}

	ne, aerr := new(Serve_Cache_Entry, ca)
	if aerr != nil {
		stury.jsonpath_destroy(prog)
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc), 0, 0
	}
	ne^ = {
		kind      = .Jsonpath,
		key_hash  = kh,
		key_hex   = format_hex_u64(kh),
		opts_key  = strings.clone(opts_key, ca),
		source    = strings.clone(source, ca),
		jp_prog   = prog,
		refcount  = 1,
		allocator = ca,
	}
	return serve_cache_put(&srv.cache, ne), false, "", "", 0, 0
}

@(private)
serve_compile_or_get_sql :: proc(
	srv: ^Serve_State,
	source: string,
	req_alloc: runtime.Allocator,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	opts_key := "sql"
	kh := fnv1a_u64(.Sql, opts_key, source)
	if hit, ok := serve_cache_get(&srv.cache, .Sql, opts_key, source, kh); ok {
		return hit, true, "", "", 0, 0
	}

	ca := srv.cache.alloc
	prog, serr := stury.sql_compile(source, {}, ca)
	if serr.kind != .None || prog == nil {
		defer stury.sql_destroy_compile_error(&serr)
		if prog != nil { stury.sql_destroy(prog) }
		pl := tape.offset_place(transmute([]u8)source, nil, u64(max(serr.offset, 0)))
		msg := strings.clone(serr.message if serr.message != "" else "invalid SQL query", req_alloc)
		return nil, false, "COMPILE_ERROR", msg, pl.line, pl.col
	}

	ne, aerr := new(Serve_Cache_Entry, ca)
	if aerr != nil {
		stury.sql_destroy(prog)
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc), 0, 0
	}
	ne^ = {
		kind      = .Sql,
		key_hash  = kh,
		key_hex   = format_hex_u64(kh),
		opts_key  = strings.clone(opts_key, ca),
		source    = strings.clone(source, ca),
		sql_prog  = prog,
		refcount  = 1,
		allocator = ca,
	}
	return serve_cache_put(&srv.cache, ne), false, "", "", 0, 0
}

@(private)
serve_compile_or_get_schema :: proc(
	srv: ^Serve_State,
	source: string,
	sfmt: Serve_Schema_Fmt,
	draft: Maybe(schema.Draft),
	format_assert: bool,
	dups: tape.Duplicates,
	budget: tape.Budget,
	req_alloc: runtime.Allocator,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	opts_key := build_schema_opts_key(sfmt, draft, format_assert, dups, srv.allow_files, srv.root_dir, req_alloc)
	defer delete(opts_key, req_alloc)
	kh := fnv1a_u64(.Schema, opts_key, source)
	if hit, ok := serve_cache_get(&srv.cache, .Schema, opts_key, source, kh); ok {
		return hit, true, "", "", 0, 0
	}

	ca := srv.cache.alloc
	src_bytes := transmute([]u8)source
	sc: ^schema.Compiled

	switch sfmt {
	case .Json, .Yaml:
		fmt_id := engine.Format_Id.Yaml if sfmt == .Yaml else .Json
		deny_ctx := Serve_Ref_Deny_Ctx{}
		rc := Ref_Ctx{
			dir        = srv.root_dir,
			default_id = fmt_id,
			dups       = dups,
			budget     = budget,
			alloc      = ca,
		}
		loader: schema.Ref_Loader
		if srv.allow_files {
			loader = {data = &rc, load_doc = schema_vfs_load_doc, load_bytes = schema_vfs_load_bytes}
		} else {
			loader = {data = &deny_ctx, load_doc = serve_ref_deny_doc, load_bytes = serve_ref_deny_bytes}
		}
		sopts := schema.Options{
			format_assert = format_assert,
			reader        = engine.schema_reader(fmt_id),
			meta          = engine.schema_reader(.Json),
			loader        = loader,
			draft         = draft,
			dups          = dups,
			budget        = budget,
		}
		cerr: schema.Error
		sc, cerr = schema.compile_text(src_bytes, sopts, ca)
		if cerr.kind != .None || sc == nil {
			defer schema.error_destroy(&cerr)
			if sc != nil { stury.schema_destroy(sc) }
			if deny_ctx.denied {
				return nil, false, "FORBIDDEN_IO", strings.clone("external $ref file access is disabled (start server with --allow-files)", req_alloc), 0, 0
			}
			if cerr.kind == .No_Memory || (cerr.tape_err != nil && is_tape_exceeded(cerr.tape_err)) {
				return nil, false, "BUDGET_EXCEEDED", strings.clone(cerr.message if cerr.message != "" else "schema compilation budget exceeded", req_alloc), 0, 0
			}
			if cerr.at != tape.NO_BYTE && len(src_bytes) > 0 {
				pl := tape.offset_place(src_bytes, nil, min(cerr.at, u64(len(src_bytes))))
				err_line, err_col = pl.line, pl.col
			}
			msg := strings.clone(cerr.message if cerr.message != "" else "invalid schema", req_alloc)
			return nil, false, "COMPILE_ERROR", msg, err_line, err_col
		}

	case .Ddl:
		derr: ddl.Error
		sc, derr = stury.schema_compile_ddl(src_bytes, {}, ca)
		if derr.kind != .None || sc == nil {
			defer ddl.error_destroy(&derr)
			if sc != nil { stury.schema_destroy(sc) }
			code := "BUDGET_EXCEEDED" if derr.kind == .No_Memory else "COMPILE_ERROR"
			msg := strings.clone(derr.message if derr.message != "" else "invalid SQL DDL schema", req_alloc)
			return nil, false, code, msg, u64(derr.line), u64(derr.col)
		}

	case .Xsd:
		xerr: xsd.Error
		sc, xerr = stury.schema_compile_xsd(src_bytes, {budget = budget}, ca)
		if xerr.kind != .None || sc == nil {
			defer xsd.error_destroy(&xerr)
			if sc != nil { stury.schema_destroy(sc) }
			code := "BUDGET_EXCEEDED" if (xerr.kind == .Budget_Exceeded || xerr.kind == .No_Memory) else "COMPILE_ERROR"
			msg := strings.clone(xerr.message if xerr.message != "" else "invalid XSD schema", req_alloc)
			return nil, false, code, msg, u64(xerr.line), u64(xerr.col)
		}

	case .Dtd:
		xerr: xsd.Error
		sc, xerr = stury.schema_compile_dtd(src_bytes, {budget = budget}, ca)
		if xerr.kind != .None || sc == nil {
			defer xsd.error_destroy(&xerr)
			if sc != nil { stury.schema_destroy(sc) }
			code := "BUDGET_EXCEEDED" if (xerr.kind == .Budget_Exceeded || xerr.kind == .No_Memory) else "COMPILE_ERROR"
			msg := strings.clone(xerr.message if xerr.message != "" else "invalid DTD schema", req_alloc)
			return nil, false, code, msg, u64(xerr.line), u64(xerr.col)
		}
	}

	ne, aerr := new(Serve_Cache_Entry, ca)
	if aerr != nil {
		stury.schema_destroy(sc)
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc), 0, 0
	}
	ne^ = {
		kind        = .Schema,
		key_hash    = kh,
		key_hex     = format_hex_u64(kh),
		opts_key    = strings.clone(opts_key, ca),
		source      = strings.clone(source, ca),
		schema_prog = sc,
		refcount    = 1,
		allocator   = ca,
	}
	return serve_cache_put(&srv.cache, ne), false, "", "", 0, 0
}
