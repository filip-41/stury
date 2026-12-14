package cli

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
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
	ref_index:         Schema_Ref_Index,
	ref_index_lock:    sync.Mutex,
	mod_search_dirs:   [dynamic]string, // immutable after `serve_state_init`; safe to share across cached `jq.Program`s
	max_request_bytes: u64,
	idle_timeout_ms:    u64,
	conn_timeout_ms:    u64,
	request_timeout_ms: u64,
	max_conns:          int,
	allow_files:       bool,
	budget:            tape.Budget,
	total_requests:    u64,
	active_conns:       i32,
	cancel:             u32,
	ignore_global_stop: bool,
}

@(private)
serve_state_init :: proc(
	srv: ^Serve_State,
	o: ^Options,
	alloc: runtime.Allocator,
	allow_files_override: Maybe(bool) = nil,
	budget_override: Maybe(tape.Budget) = nil,
) {
	eff_budget: tape.Budget
	if bo, has_bo := budget_override.?; has_bo {
		eff_budget = bo
	} else {
		eff_budget = o.budget
		if eff_budget.memory == 0    { eff_budget.memory = SERVE_DEFAULT_MAX_MEMORY }
		if eff_budget.nodes == 0     { eff_budget.nodes = u32(SERVE_DEFAULT_MAX_NODES) }
		if eff_budget.steps == 0     { eff_budget.steps = SERVE_DEFAULT_MAX_STEPS }
		if eff_budget.expansion == 0 { eff_budget.expansion = SERVE_DEFAULT_EXPANSION }
	}
	eff_allow := allow_files_override.? or_else o.serve_allow_files
	srv^ = {
		o                 = o,
		max_request_bytes = o.serve_max_request_bytes,
		idle_timeout_ms    = o.serve_idle_timeout_ms,
		conn_timeout_ms    = o.serve_conn_timeout_ms,
		request_timeout_ms = o.serve_request_timeout_ms,
		max_conns          = o.serve_max_conns,
		allow_files       = eff_allow,
		budget            = eff_budget,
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
	schema_ref_index_init(&srv.ref_index, srv.lalloc)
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
	schema_ref_index_destroy(&srv.ref_index)
	delete(srv.mod_search_dirs)
	if srv.root_dir_owned && srv.root_dir != "" {
		delete(srv.root_dir, srv.lalloc)
	}
	locked_allocator_destroy(&srv.alloc_guard)
	srv^ = {}
}

@(private)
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

@(private)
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

@(private)
serve_cache_entry_destroy_fields :: proc(e: ^Serve_Cache_Entry) {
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
}

@(private)
serve_cache_entry_destroy :: proc(e: ^Serve_Cache_Entry) {
	if e == nil {
		return
	}
	a := e.allocator
	serve_cache_entry_destroy_fields(e)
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
serve_cache_touch_and_retain :: proc(c: ^Serve_Cache, cur: ^Serve_Cache_Entry, count_hit: bool) {
	if cur != c.head {
		serve_cache_unlink(c, cur)
		serve_cache_push_head(c, cur)
	}
	sync.atomic_add(&cur.refcount, 1)
	if count_hit { c.hits += 1 }
}

@(private)
serve_cache_get :: proc(c: ^Serve_Cache, kind: Serve_Cache_Kind, opts_key, source: string, key_hash: u64) -> (^Serve_Cache_Entry, bool) {
	if c.max_entries <= 0 {
		sync.mutex_guard(&c.lock)
		c.misses += 1
		return nil, false
	}
	sync.mutex_guard(&c.lock)
	for cur := c.head; cur != nil; cur = cur.next {
		if cur.key_hash == key_hash && cur.kind == kind && cur.opts_key == opts_key && cur.source == source {
			serve_cache_touch_and_retain(c, cur, true)
			return cur, true
		}
	}
	c.misses += 1
	return nil, false
}

// Looks up a live cached entry by its 16-hex-char handle returned by `op: "compile"`.
@(private)
serve_cache_get_by_key :: proc(c: ^Serve_Cache, key_hex: string) -> (^Serve_Cache_Entry, bool) {
	if c.max_entries <= 0 || len(key_hex) != 16 {
		sync.mutex_guard(&c.lock)
		c.misses += 1
		return nil, false
	}
	sync.mutex_guard(&c.lock)
	for cur := c.head; cur != nil; cur = cur.next {
		if string(cur.key_hex[:]) == key_hex {
			serve_cache_touch_and_retain(c, cur, true)
			return cur, true
		}
	}
	c.misses += 1
	return nil, false
}

// Inserts `e` (caller holds refcount=1) into `c` when `max_entries > 0`.
// Returns the live entry (caller still holds +1 refcount to release via `serve_cache_entry_release`).
@(private)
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
				serve_cache_touch_and_retain(c, cur, false)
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

// ---- Contained file and module loading

@(private)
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
@(private)
serve_jq_mod_read_compile :: proc(data: rawptr, path: string, alloc: runtime.Allocator) -> (string, bool) {
	ctx := (^Serve_Mod_Compile_Ctx)(data)
	if ctx == nil || ctx.srv == nil || !ctx.srv.allow_files {
		if ctx != nil { ctx.denied = true }
		return "", false
	}
	text, ok, ex := serve_read_module_in_dirs(ctx.srv.mod_search_dirs[:], ctx.srv.budget, path, alloc)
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
// Reads only immutable `Serve_State` fields with no shared mutable state.
@(private)
serve_jq_mod_read_runtime :: proc(data: rawptr, path: string, alloc: runtime.Allocator) -> (string, bool) {
	srv := (^Serve_State)(data)
	if srv == nil || !srv.allow_files {
		return "", false
	}
	text, ok, _ := serve_read_module_in_dirs(srv.mod_search_dirs[:], srv.budget, path, alloc)
	return text, ok
}

@(private)
Serve_Ref_Deny_Ctx :: struct {
	denied: bool,
}

@(private)
serve_ref_deny_doc :: proc(data: rawptr, _: string, _: runtime.Allocator) -> (tape.Document, bool, bool, schema.Error) {
	if ctx := (^Serve_Ref_Deny_Ctx)(data); ctx != nil {
		ctx.denied = true
	}
	return {}, false, false, {}
}

@(private)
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
