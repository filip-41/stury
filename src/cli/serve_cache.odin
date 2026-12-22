package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
import "stury:stury"

// Refcounted thread-safe S3-FIFO caches with O(1) per-instance seeded hash indices
// for compiled programs (`Serve_Cache`) and parsed documents (`Serve_Doc_Cache`),
// plus server state lifecycle and contained file/module loading for `stury serve`.

@(private)
SERVE_DOC_CACHE_DEFAULT_MAX_BYTES :: u64(64 << 20)

@(private)
Serve_Cache_Kind :: enum u8 {
	Jq,
	Jsonpath,
	Sql,
	Sq,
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
S3_Link :: struct {
	prev:        ^S3_Link,
	next:        ^S3_Link,
	freq:        u8, // saturated 2-bit access counter (0..3)
	in_main:     bool,
	refcount:    i32,
	seeded_hash: u64,
}

@(private)
S3_Queue_List :: struct {
	head:  ^S3_Link,
	tail:  ^S3_Link,
	count: int,
}

@(private)
S3_Hash_Slot :: struct {
	hash: u64,
	ptr:  rawptr,
}

@(private)
S3_Hash_Table :: struct {
	slots: []S3_Hash_Slot,
	count: int,
	alloc: runtime.Allocator,
}

@(private)
S3_Ghost_Node :: struct {
	hash: u64,
	prev: i32,
	next: i32,
}

@(private)
S3_Ghost :: struct {
	cap_max:   int,
	count:     int,
	head:      i32,
	tail:      i32,
	free_head: i32,
	nodes:     [dynamic]S3_Ghost_Node,
	table:     S3_Hash_Table, // stores ptr = rawptr(uintptr(node_idx + 1))
}

@(private)
S3_State :: struct {
	max_entries: int,
	small_cap:   int,
	main_cap:    int,
	count:       int,
	seed:        u64, // immutable after init (`tape.random_seed()`)
	small:       S3_Queue_List,
	main:        S3_Queue_List,
	ghost:       S3_Ghost,
	by_entry:    S3_Hash_Table,
	alloc:       runtime.Allocator,
}

@(private)
Serve_Dep_Stat :: struct {
	canon_path: string,
	mtime_ns:   i64,
	file_size:  i64,
	fid:        File_Identity,
}

@(private)
Serve_Cache_Entry :: struct {
	using link:  S3_Link,
	kind:        Serve_Cache_Kind,
	key_hash:    u64,
	key_hex:     [16]u8,
	opts_key:    string,
	source:      string,
	owned_vars:  []string,
	deps:        []Serve_Dep_Stat,
	jq_prog:     ^stury.Jq_Program,
	jp_prog:     ^stury.Jsonpath_Program,
	sql_prog:    ^stury.Sql_Program,
	sq_prog:     ^stury.Sq_Program,
	schema_prog: ^schema.Compiled,
	allocator:   runtime.Allocator,
}

#assert(offset_of(Serve_Cache_Entry, link) == 0)

@(private)
Serve_Cache :: struct {
	lock:      sync.Mutex,
	hits:      u64,
	misses:    u64,
	evictions: u64,
	s3:        S3_State,
	by_key:    S3_Hash_Table,
}

@(private)
Serve_Doc_Key_Kind :: enum u8 {
	File,
	Content,
}

@(private)
Serve_Doc_Entry :: struct {
	using link:   S3_Link,
	key_kind:     Serve_Doc_Key_Kind,
	canon_path:   string,
	mtime_ns:     i64,
	file_size:    i64,
	dev:          u64,
	ino:          u64,
	format_id:    engine.Format_Id,
	dups:         tape.Duplicates,
	fmt_opts_key: string,
	doc:          tape.Document,
	raw_src:      []u8, // populated only when `doc.src` / `sheet.archive` did not adopt the backing buffer
	raw_len:      int,
	byte_size:    u64,
	allocator:    runtime.Allocator,
}

#assert(offset_of(Serve_Doc_Entry, link) == 0)

@(private)
Serve_Doc_Cache :: struct {
	lock:      sync.Mutex,
	max_bytes: u64,
	cur_bytes: u64,
	hits:      u64,
	misses:    u64,
	evictions: u64,
	s3:        S3_State,
}

@(private)
Serve_State :: struct {
	o:                 ^Options,
	cache:             Serve_Cache,
	doc_cache:         Serve_Doc_Cache,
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

// ---- Seeded hashing & open-addressed O(1) index tables

@(private = "file", optimization_mode = "favor_size")
serve_u64_seeded_hash :: proc "contextless" (seed, v: u64) -> u64 {
	return spell.mix64(v ~ seed)
}

@(private = "file", optimization_mode = "favor_size")
serve_prog_seeded_hash :: proc "contextless" (seed: u64, kind: Serve_Cache_Kind, opts_key, source: string) -> u64 {
	h := tape.text_hash64(transmute([]u8)opts_key, seed ~ (u64(kind) * 0x9E3779B97F4A7C15))
	h = tape.text_hash64(transmute([]u8)source, h ~ u64(len(opts_key)))
	return spell.mix64(h ~ (u64(len(source)) * 0xBF58476D1CE4E5B9))
}

@(private = "file", optimization_mode = "favor_size")
serve_doc_file_seeded_hash :: proc "contextless" (
	seed: u64,
	canon_path: string,
	mtime_ns, file_size: i64,
	dev, ino: u64,
	format_id: engine.Format_Id,
	dups: tape.Duplicates,
	fmt_opts_key: string,
) -> u64 {
	h := seed ~ (u64(format_id) * 0x9E3779B97F4A7C15) ~ (u64(dups) * 0xBF58476D1CE4E5B9)
	h = spell.mix64(h ~ u64(mtime_ns))
	h = spell.mix64(h ~ u64(file_size))
	h = spell.mix64(h ~ dev)
	h = spell.mix64(h ~ ino)
	h = tape.text_hash64(transmute([]u8)fmt_opts_key, h)
	return spell.mix64(tape.text_hash64(transmute([]u8)canon_path, h))
}

@(private = "file", optimization_mode = "favor_size")
serve_doc_content_seeded_hash :: proc "contextless" (
	seed: u64,
	raw_bytes: []u8,
	format_id: engine.Format_Id,
	dups: tape.Duplicates,
	fmt_opts_key: string,
) -> u64 {
	h := seed ~ (u64(format_id) * 0x9E3779B97F4A7C15) ~ (u64(dups) * 0xBF58476D1CE4E5B9)
	h = tape.text_hash64(transmute([]u8)fmt_opts_key, h ~ u64(len(raw_bytes)))
	return spell.mix64(tape.text_hash64(raw_bytes, h))
}

@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
format_hex_u64 :: proc "contextless" (v: u64) -> [16]u8 {
	out: [16]u8
	x := v
	for i := 15; i >= 0; i -= 1 {
		out[i] = spell.HEX_LOWER[x & 0xf]
		x >>= 4
	}
	return out
}

@(private = "file", optimization_mode = "favor_size")
parse_hex_u64 :: proc "contextless" (s: string) -> (val: u64, ok: bool) {
	if len(s) != 16 { return 0, false }
	v: u64
	for b in transmute([]u8)s {
		d := spell.HEX_NIBBLE[b]
		if d > 15 { return 0, false }
		v = (v << 4) | u64(d)
	}
	return v, true
}

@(private = "file")
S3_Match_Proc :: #type proc(ptr: rawptr, ctx: rawptr) -> bool

@(private = "file", optimization_mode = "favor_size")
s3_table_destroy :: proc(t: ^S3_Hash_Table) {
	if len(t.slots) > 0 && t.alloc.procedure != nil {
		delete(t.slots, t.alloc)
	}
	t.slots = nil
	t.count = 0
}

@(private = "file", optimization_mode = "favor_size")
s3_table_grow :: proc(t: ^S3_Hash_Table) -> bool {
	new_cap := max(16, len(t.slots) * 2)
	nslots, err := make([]S3_Hash_Slot, new_cap, t.alloc)
	if err != nil { return false }
	mask := new_cap - 1
	for s in t.slots {
		if s.ptr == nil { continue }
		idx := int(s.hash) & mask
		for nslots[idx].ptr != nil {
			idx = (idx + 1) & mask
		}
		nslots[idx] = s
	}
	if len(t.slots) > 0 { delete(t.slots, t.alloc) }
	t.slots = nslots
	return true
}

@(private = "file", optimization_mode = "favor_size")
s3_table_find :: proc(t: ^S3_Hash_Table, hash: u64, match: S3_Match_Proc, ctx: rawptr) -> rawptr {
	slots := t.slots
	if len(slots) == 0 { return nil }
	mask := len(slots) - 1
	idx := int(hash) & mask
	for {
		s := slots[idx]
		if s.ptr == nil { return nil }
		if s.hash == hash && (match == nil || match(s.ptr, ctx)) { return s.ptr }
		idx = (idx + 1) & mask
	}
}

@(private = "file", optimization_mode = "favor_size")
s3_table_insert :: proc(t: ^S3_Hash_Table, hash: u64, ptr: rawptr) -> bool {
	if ptr == nil { return false }
	if len(t.slots) == 0 || (t.count + 1) * 2 > len(t.slots) {
		if !s3_table_grow(t) { return false }
	}
	mask := len(t.slots) - 1
	idx := int(hash) & mask
	for t.slots[idx].ptr != nil {
		if t.slots[idx].ptr == ptr {
			t.slots[idx].hash = hash
			return true
		}
		idx = (idx + 1) & mask
	}
	t.slots[idx] = {hash = hash, ptr = ptr}
	t.count += 1
	return true
}

@(private = "file", optimization_mode = "favor_size")
s3_table_remove :: proc(t: ^S3_Hash_Table, hash: u64, ptr: rawptr) {
	if ptr == nil || len(t.slots) == 0 { return }
	mask := len(t.slots) - 1
	i := int(hash) & mask
	for {
		s := t.slots[i]
		if s.ptr == nil { return }
		if s.ptr == ptr { break }
		i = (i + 1) & mask
	}
	// Backward-shift deletion avoids tombstones and preserves O(1) probe chains.
	j := i
	for {
		j = (j + 1) & mask
		if t.slots[j].ptr == nil {
			t.slots[i] = {}
			break
		}
		home := int(t.slots[j].hash) & mask
		if ((j - home) & mask) >= ((j - i) & mask) {
			t.slots[i] = t.slots[j]
			i = j
		}
	}
	t.count -= 1
}

// ---- S3-FIFO Ghost queue (O(1) bounded FIFO reusing `S3_Hash_Table`)

@(private = "file", optimization_mode = "favor_size")
ghost_norm_hash :: proc "contextless" (h: u64) -> u64 {
	return h if h != 0 else 1
}

@(private = "file", optimization_mode = "favor_size")
s3_ghost_init :: proc(g: ^S3_Ghost, cap_max: int, alloc: runtime.Allocator) {
	g^ = {
		cap_max   = max(cap_max, 0),
		head      = -1,
		tail      = -1,
		free_head = -1,
		table     = {alloc = alloc},
	}
	g.nodes.allocator = alloc
}

@(private = "file", optimization_mode = "favor_size")
s3_ghost_destroy :: proc(g: ^S3_Ghost) {
	if g == nil { return }
	delete(g.nodes)
	s3_table_destroy(&g.table)
	g^ = {}
}

@(private = "file", optimization_mode = "favor_size")
s3_ghost_unlink :: proc(g: ^S3_Ghost, idx: i32) {
	n := &g.nodes[idx]
	if n.prev >= 0 {
		g.nodes[n.prev].next = n.next
	} else {
		g.head = n.next
	}
	if n.next >= 0 {
		g.nodes[n.next].prev = n.prev
	} else {
		g.tail = n.prev
	}
	n.prev = -1
	n.next = g.free_head
	g.free_head = idx
	g.count -= 1
}

@(private = "file", optimization_mode = "favor_size")
s3_ghost_take :: proc(g: ^S3_Ghost, raw_hash: u64) -> bool {
	if g.cap_max <= 0 || g.count == 0 { return false }
	nh := ghost_norm_hash(raw_hash)
	ptr := s3_table_find(&g.table, nh, nil, nil)
	if ptr == nil { return false }
	s3_table_remove(&g.table, nh, ptr)
	s3_ghost_unlink(g, i32(uintptr(ptr) - 1))
	return true
}

@(private = "file", optimization_mode = "favor_size")
s3_ghost_push :: proc(g: ^S3_Ghost, raw_hash: u64) {
	if g.cap_max <= 0 { return }
	nh := ghost_norm_hash(raw_hash)
	if s3_table_find(&g.table, nh, nil, nil) != nil { return }
	if g.count >= g.cap_max {
		ev := g.tail
		if ev < 0 { return }
		s3_table_remove(&g.table, g.nodes[ev].hash, rawptr(uintptr(ev + 1)))
		s3_ghost_unlink(g, ev)
	}
	idx: i32
	if g.free_head >= 0 {
		idx = g.free_head
		g.free_head = g.nodes[idx].next
	} else {
		if _, aerr := append(&g.nodes, S3_Ghost_Node{}); aerr != nil { return }
		idx = i32(len(g.nodes) - 1)
	}
	g.nodes[idx] = {hash = nh, prev = -1, next = g.head}
	if !s3_table_insert(&g.table, nh, rawptr(uintptr(idx + 1))) {
		g.nodes[idx] = {next = g.free_head, prev = -1}
		g.free_head = idx
		return
	}
	if g.head >= 0 {
		g.nodes[g.head].prev = idx
	} else {
		g.tail = idx
	}
	g.head = idx
	g.count += 1
}

// ---- S3-FIFO core queues (Small ~10%, Main ~90%, Ghost for Small evictions)

@(private = "file", optimization_mode = "favor_size")
s3_push_head :: proc "contextless" (q: ^S3_Queue_List, n: ^S3_Link) {
	n.prev = nil
	n.next = q.head
	if q.head != nil {
		q.head.prev = n
	} else {
		q.tail = n
	}
	q.head = n
	q.count += 1
}

@(private = "file", optimization_mode = "favor_size")
s3_unlink :: proc "contextless" (q: ^S3_Queue_List, n: ^S3_Link) {
	if n.prev != nil { n.prev.next = n.next } else { q.head = n.next }
	if n.next != nil { n.next.prev = n.prev } else { q.tail = n.prev }
	n.prev = nil
	n.next = nil
	q.count -= 1
}

@(private = "file", optimization_mode = "favor_size")
s3_pop_tail :: proc "contextless" (q: ^S3_Queue_List) -> ^S3_Link {
	t := q.tail
	if t == nil { return nil }
	q.tail = t.prev
	if q.tail != nil {
		q.tail.next = nil
	} else {
		q.head = nil
	}
	t.prev = nil
	t.next = nil
	q.count -= 1
	return t
}

@(private = "file", optimization_mode = "favor_size")
s3_state_init :: proc(s: ^S3_State, max_entries: int, alloc: runtime.Allocator) {
	me := max(max_entries, 0)
	small_cap := max(1, me / 10) if me > 0 else 0
	main_cap := me - small_cap
	s^ = {
		max_entries = me,
		small_cap   = small_cap,
		main_cap    = main_cap,
		seed        = tape.random_seed(),
		by_entry    = {alloc = alloc},
		alloc       = alloc,
	}
	s3_ghost_init(&s.ghost, max(main_cap, 1) if me > 0 else 0, alloc)
}

@(private = "file", optimization_mode = "favor_size")
s3_state_destroy :: proc(s: ^S3_State) {
	s3_table_destroy(&s.by_entry)
	s3_ghost_destroy(&s.ghost)
	s^ = {}
}

@(private = "file", optimization_mode = "favor_size")
s3_cache_hit :: proc "contextless" (link: ^S3_Link, hits: ^u64) -> ^S3_Link {
	if link.freq < 3 {
		link.freq += 1
	}
	sync.atomic_add(&link.refcount, 1)
	if hits != nil { hits^ += 1 }
	return link
}

@(private = "file", optimization_mode = "favor_size")
s3_evict_one :: proc(s: ^S3_State) -> ^S3_Link {
	for s.count > 0 {
		// Scale Small target when byte limits cap live entry count below `max_entries`.
		eff_small_cap := min(s.small_cap, max(1, s.count / 10))
		if s.small.count > 0 && (s.small.count >= eff_small_cap || s.main.count == 0) {
			t := s3_pop_tail(&s.small)
			if t.freq > 0 && s.main_cap > 0 {
				t.freq = 0
				t.in_main = true
				s3_push_head(&s.main, t)
				continue
			}
			s.count -= 1
			s3_table_remove(&s.by_entry, t.seeded_hash, t)
			s3_ghost_push(&s.ghost, t.seeded_hash)
			return t
		}
		if s.main.count > 0 {
			t := s3_pop_tail(&s.main)
			if t.freq > 0 {
				t.freq -= 1
				s3_push_head(&s.main, t)
				continue
			}
			s.count -= 1
			s3_table_remove(&s.by_entry, t.seeded_hash, t)
			return t
		}
		break
	}
	return nil
}

@(private = "file", optimization_mode = "favor_size")
s3_insert :: proc(s: ^S3_State, n: ^S3_Link, seeded_hash: u64) {
	n.seeded_hash = seeded_hash
	n.freq = 0
	from_ghost := s3_ghost_take(&s.ghost, seeded_hash)
	if from_ghost && s.main_cap > 0 {
		n.in_main = true
		s3_push_head(&s.main, n)
	} else {
		n.in_main = false
		s3_push_head(&s.small, n)
	}
	s.count += 1
	_ = s3_table_insert(&s.by_entry, seeded_hash, n)
}

@(private = "file", optimization_mode = "favor_size")
s3_release_list :: proc(head: ^S3_Link, release_fn: proc(^S3_Link)) {
	for cur := head; cur != nil; {
		nxt := cur.next
		cur.prev, cur.next = nil, nil
		release_fn(cur)
		cur = nxt
	}
}

@(private = "file", optimization_mode = "favor_size")
s3_locked_get :: proc(
	lock: ^sync.Mutex,
	table: ^S3_Hash_Table,
	hits, misses: ^u64,
	enabled: bool,
	hash: u64,
	match: S3_Match_Proc,
	ctx: rawptr,
) -> rawptr {
	sync.mutex_guard(lock)
	if enabled {
		if ptr := s3_table_find(table, hash, match, ctx); ptr != nil {
			return s3_cache_hit((^S3_Link)(ptr), hits)
		}
	}
	misses^ += 1
	return nil
}

@(private = "file", optimization_mode = "favor_size")
s3_cache_drain :: proc(s: ^S3_State, lock: ^sync.Mutex, release_fn: proc(^S3_Link), extra_table: ^S3_Hash_Table = nil) {
	sync.mutex_lock(lock)
	small_cur := s.small.head
	main_cur := s.main.head
	s.small = {}
	s.main = {}
	s.count = 0
	if extra_table != nil {
		s3_table_destroy(extra_table)
	}
	s3_state_destroy(s)
	sync.mutex_unlock(lock)

	s3_release_list(small_cur, release_fn)
	s3_release_list(main_cur, release_fn)
}

// ---- Compiled program cache (`Serve_Cache`)

@(private, optimization_mode = "favor_size")
serve_cache_entry_destroy_fields :: proc(e: ^Serve_Cache_Entry) {
	if e == nil { return }
	a := e.allocator
	if e.jq_prog != nil { stury.jq_destroy(e.jq_prog) }
	if e.jp_prog != nil { stury.jsonpath_destroy(e.jp_prog) }
	if e.sql_prog != nil { stury.sql_destroy(e.sql_prog) }
	if e.sq_prog != nil { stury.sq_destroy(e.sq_prog) }
	if e.schema_prog != nil { stury.schema_destroy(e.schema_prog) }
	for v in e.owned_vars { delete(v, a) }
	if len(e.owned_vars) > 0 { delete(e.owned_vars, a) }
	for d in e.deps { delete(d.canon_path, a) }
	if len(e.deps) > 0 { delete(e.deps, a) }
	if len(e.opts_key) > 0 { delete(e.opts_key, a) }
	if len(e.source) > 0 { delete(e.source, a) }
}

@(private, optimization_mode = "favor_size")
serve_cache_entry_destroy :: proc(e: ^Serve_Cache_Entry) {
	if e == nil { return }
	a := e.allocator
	serve_cache_entry_destroy_fields(e)
	free(e, a)
}

@(private, optimization_mode = "favor_size")
serve_cache_entry_release :: proc(e: ^Serve_Cache_Entry) {
	if e != nil && sync.atomic_sub(&e.refcount, 1) == 1 {
		serve_cache_entry_destroy(e)
	}
}

@(private = "file", optimization_mode = "favor_size")
serve_cache_release_link :: proc(l: ^S3_Link) {
	serve_cache_entry_release((^Serve_Cache_Entry)(l))
}

@(private = "file")
Prog_Find_Ctx :: struct {
	kind:     Serve_Cache_Kind,
	opts_key: string,
	source:   string,
}

@(private = "file", optimization_mode = "favor_size")
prog_match_proc :: proc(ptr: rawptr, ctx: rawptr) -> bool {
	e := (^Serve_Cache_Entry)(ptr)
	c := (^Prog_Find_Ctx)(ctx)
	return e.kind == c.kind && e.opts_key == c.opts_key && e.source == c.source
}

@(private, optimization_mode = "favor_size")
serve_deps_fresh :: proc(deps: []Serve_Dep_Stat, alloc: runtime.Allocator) -> bool {
	for d in deps {
		f, oerr := os.open(d.canon_path)
		if oerr != nil { return false }
		fi, serr := os.fstat(f, alloc)
		fid := fd_identity(f)
		_ = os.close(f)
		if serr != nil { return false }
		mtime := time.time_to_unix_nano(fi.modification_time)
		sz := fi.size
		os.file_info_delete(fi, alloc)
		if mtime != d.mtime_ns || sz != d.file_size || fid != d.fid {
			return false
		}
	}
	return true
}

@(private, optimization_mode = "favor_size")
serve_cache_remove :: proc(c: ^Serve_Cache, e: ^Serve_Cache_Entry) {
	removed := false
	{
		sync.mutex_guard(&c.lock)
		if s3_table_find(&c.s3.by_entry, e.seeded_hash, proc(ptr, ctx: rawptr) -> bool { return ptr == ctx }, e) == e {
			s3_table_remove(&c.s3.by_entry, e.seeded_hash, e)
			s3_table_remove(&c.by_key, serve_u64_seeded_hash(c.s3.seed, e.key_hash), e)
			s3_unlink(&c.s3.main if e.in_main else &c.s3.small, &e.link)
			c.s3.count -= 1
			removed = true
		}
	}
	if removed { serve_cache_entry_release(e) }
}

@(private, optimization_mode = "favor_size")
serve_cache_get :: proc(c: ^Serve_Cache, kind: Serve_Cache_Kind, opts_key, source: string) -> (^Serve_Cache_Entry, bool) {
	enabled := c.s3.max_entries > 0
	sh := serve_prog_seeded_hash(c.s3.seed, kind, opts_key, source) if enabled else 0
	fctx := Prog_Find_Ctx{kind = kind, opts_key = opts_key, source = source}
	ptr := s3_locked_get(&c.lock, &c.s3.by_entry, &c.hits, &c.misses, enabled, sh, prog_match_proc, &fctx)
	return (^Serve_Cache_Entry)(ptr), ptr != nil
}

// Looks up a live cached entry by its 16-hex-char handle returned by `op: "compile"`.
@(private, optimization_mode = "favor_size")
serve_cache_get_by_key :: proc(c: ^Serve_Cache, key_hex: string) -> (^Serve_Cache_Entry, bool) {
	key_id, valid_hex := parse_hex_u64(key_hex)
	enabled := c.s3.max_entries > 0 && valid_hex
	// `serve_u64_seeded_hash` is a bijection on `u64`, so hash equality proves `e.key_hash == key_id`.
	kh := serve_u64_seeded_hash(c.s3.seed, key_id) if enabled else 0
	ptr := s3_locked_get(&c.lock, &c.by_key, &c.hits, &c.misses, enabled, kh, nil, nil)
	return (^Serve_Cache_Entry)(ptr), ptr != nil
}

// Inserts `e` (caller holds refcount=1) into `c` when `max_entries > 0`.
// Returns the live entry (caller still holds +1 refcount to release via `serve_cache_entry_release`).
@(private, optimization_mode = "favor_size")
serve_cache_put :: proc(c: ^Serve_Cache, e: ^Serve_Cache_Entry) -> ^Serve_Cache_Entry {
	if c.s3.max_entries <= 0 { return e }
	sh := serve_prog_seeded_hash(c.s3.seed, e.kind, e.opts_key, e.source)
	fctx := Prog_Find_Ctx{kind = e.kind, opts_key = e.opts_key, source = e.source}
	evicted: ^Serve_Cache_Entry
	duplicate: ^Serve_Cache_Entry
	{
		sync.mutex_guard(&c.lock)
		if ptr := s3_table_find(&c.s3.by_entry, sh, prog_match_proc, &fctx); ptr != nil {
			duplicate = (^Serve_Cache_Entry)(s3_cache_hit((^S3_Link)(ptr), nil))
		} else {
			if c.s3.count >= c.s3.max_entries {
				if ev_link := s3_evict_one(&c.s3); ev_link != nil {
					evicted = (^Serve_Cache_Entry)(ev_link)
					s3_table_remove(&c.by_key, serve_u64_seeded_hash(c.s3.seed, evicted.key_hash), evicted)
					c.evictions += 1
				}
			}
			s3_insert(&c.s3, &e.link, sh)
			_ = s3_table_insert(&c.by_key, serve_u64_seeded_hash(c.s3.seed, e.key_hash), e)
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

// ---- Bounded parsed-Document entry cache (`Serve_Doc_Cache`)

@(private, optimization_mode = "favor_size")
serve_doc_entry_raw_bytes :: proc "contextless" (e: ^Serve_Doc_Entry) -> []u8 {
	if e == nil { return nil }
	if len(e.raw_src) > 0 { return e.raw_src }
	if e.doc.ext != nil && e.doc.ext.sheet.archive_mode == .Heap && len(e.doc.ext.sheet.archive) > 0 {
		return e.doc.ext.sheet.archive
	}
	return e.doc.src
}

@(private, optimization_mode = "favor_size")
serve_doc_estimate_bytes :: proc "contextless" (doc: ^tape.Document, raw_src: []u8) -> u64 {
	total := u64(size_of(Serve_Doc_Entry))
	if doc != nil {
		total += u64(len(doc.nodes)) * size_of(tape.Node)
		total += u64(len(doc.facts)) * size_of(tape.Fact)
		total += u64(len(doc.counts)) * size_of(tape.Child_Count)
		if .Owns_Src in doc.flags {
			total += u64(len(doc.src))
		}
		if doc.ext != nil {
			total += u64(size_of(tape.Doc_Ext))
			if doc.ext.sheet.archive_mode == .Heap || doc.ext.sheet.archive_mode == .Inline {
				total += u64(len(doc.ext.sheet.archive))
			}
		}
	}
	total += u64(len(raw_src))
	return total
}

@(private, optimization_mode = "favor_size")
serve_doc_entry_destroy :: proc(e: ^Serve_Doc_Entry) {
	if e == nil { return }
	a := e.allocator
	tape.destroy_document(&e.doc)
	if len(e.raw_src) > 0 { delete(e.raw_src, a) }
	if len(e.canon_path) > 0 { delete(e.canon_path, a) }
	if len(e.fmt_opts_key) > 0 { delete(e.fmt_opts_key, a) }
	free(e, a)
}

@(private, optimization_mode = "favor_size")
serve_doc_entry_release :: proc(e: ^Serve_Doc_Entry) {
	if e != nil && sync.atomic_sub(&e.refcount, 1) == 1 {
		serve_doc_entry_destroy(e)
	}
}

@(private = "file", optimization_mode = "favor_size")
serve_doc_release_link :: proc(l: ^S3_Link) {
	serve_doc_entry_release((^Serve_Doc_Entry)(l))
}

@(private = "file")
Doc_File_Find_Ctx :: struct {
	canon_path:   string,
	mtime_ns:     i64,
	file_size:    i64,
	dev:          u64,
	ino:          u64,
	format_id:    engine.Format_Id,
	dups:         tape.Duplicates,
	fmt_opts_key: string,
}

@(private = "file", optimization_mode = "favor_size")
doc_file_match_proc :: proc(ptr: rawptr, ctx: rawptr) -> bool {
	e := (^Serve_Doc_Entry)(ptr)
	c := (^Doc_File_Find_Ctx)(ctx)
	return e.key_kind == .File &&
	       e.mtime_ns == c.mtime_ns &&
	       e.file_size == c.file_size &&
	       e.dev == c.dev &&
	       e.ino == c.ino &&
	       e.format_id == c.format_id &&
	       e.dups == c.dups &&
	       e.fmt_opts_key == c.fmt_opts_key &&
	       e.canon_path == c.canon_path
}

@(private = "file")
Doc_Content_Find_Ctx :: struct {
	raw_bytes:    []u8,
	format_id:    engine.Format_Id,
	dups:         tape.Duplicates,
	fmt_opts_key: string,
}

@(private = "file", optimization_mode = "favor_size")
doc_content_match_proc :: proc(ptr: rawptr, ctx: rawptr) -> bool {
	e := (^Serve_Doc_Entry)(ptr)
	c := (^Doc_Content_Find_Ctx)(ctx)
	return e.key_kind == .Content &&
	       e.format_id == c.format_id &&
	       e.dups == c.dups &&
	       e.fmt_opts_key == c.fmt_opts_key &&
	       e.raw_len == len(c.raw_bytes) &&
	       bytes.equal(serve_doc_entry_raw_bytes(e), c.raw_bytes)
}

@(private, optimization_mode = "favor_size")
serve_doc_cache_get_file :: proc(
	dc: ^Serve_Doc_Cache,
	canon_path: string,
	mtime_ns, file_size: i64,
	dev, ino: u64,
	format_id: engine.Format_Id,
	dups: tape.Duplicates,
	fmt_opts_key: string,
) -> (^Serve_Doc_Entry, bool) {
	enabled := dc.s3.max_entries > 0 && dc.max_bytes > 0
	sh := serve_doc_file_seeded_hash(dc.s3.seed, canon_path, mtime_ns, file_size, dev, ino, format_id, dups, fmt_opts_key) if enabled else 0
	fctx := Doc_File_Find_Ctx{canon_path, mtime_ns, file_size, dev, ino, format_id, dups, fmt_opts_key}
	ptr := s3_locked_get(&dc.lock, &dc.s3.by_entry, &dc.hits, &dc.misses, enabled, sh, doc_file_match_proc, &fctx)
	return (^Serve_Doc_Entry)(ptr), ptr != nil
}

@(private, optimization_mode = "favor_size")
serve_doc_cache_get_content :: proc(
	dc: ^Serve_Doc_Cache,
	raw_bytes: []u8,
	format_id: engine.Format_Id,
	dups: tape.Duplicates,
	fmt_opts_key: string,
) -> (^Serve_Doc_Entry, bool) {
	enabled := dc.s3.max_entries > 0 && dc.max_bytes > 0
	sh := serve_doc_content_seeded_hash(dc.s3.seed, raw_bytes, format_id, dups, fmt_opts_key) if enabled else 0
	fctx := Doc_Content_Find_Ctx{raw_bytes, format_id, dups, fmt_opts_key}
	ptr := s3_locked_get(&dc.lock, &dc.s3.by_entry, &dc.hits, &dc.misses, enabled, sh, doc_content_match_proc, &fctx)
	return (^Serve_Doc_Entry)(ptr), ptr != nil
}

// Clones `doc` and `raw_in` onto `ca` into an immutable `Serve_Doc_Entry` with refcount=1.
@(private, optimization_mode = "favor_size")
serve_doc_make_entry :: proc(
	doc: ^tape.Document,
	raw_in: []u8,
	key_kind: Serve_Doc_Key_Kind,
	canon_path: string,
	mtime_ns, file_size: i64,
	dev, ino: u64,
	format_id: engine.Format_Id,
	dups: tape.Duplicates,
	fmt_opts_key: string,
	ca: runtime.Allocator,
) -> (ne: ^Serve_Doc_Entry, ok: bool) {
	tmp := doc^
	tmp.partial = nil
	cloned, cerr := tape.clone_document(&tmp, ca)
	if cerr != nil { return nil, false }

	entry, nerr := new(Serve_Doc_Entry, ca)
	if nerr != nil || entry == nil {
		tape.destroy_document(&cloned)
		return nil, false
	}
	entry^ = {
		key_kind  = key_kind,
		mtime_ns  = mtime_ns,
		file_size = file_size,
		dev       = dev,
		ino       = ino,
		format_id = format_id,
		dups      = dups,
		doc       = cloned,
		raw_len   = len(raw_in),
		refcount  = 1,
		allocator = ca,
	}
	defer if !ok { serve_doc_entry_destroy(entry) }

	has_borrowed_sheet := entry.doc.ext != nil && entry.doc.ext.sheet.archive_mode == .Borrowed
	already_owns_exact := .Owns_Src in entry.doc.flags && len(entry.doc.src) == len(raw_in) && bytes.equal(entry.doc.src, raw_in)
	if len(raw_in) > 0 && (has_borrowed_sheet || !already_owns_exact) {
		sc, serr := make([]u8, len(raw_in), ca)
		if serr != nil { return nil, false }
		copy(sc, raw_in)
		src_copy_consumed := false
		if has_borrowed_sheet &&
		   raw_data(entry.doc.ext.sheet.archive) == raw_data(raw_in) && len(entry.doc.ext.sheet.archive) == len(raw_in) {
			entry.doc.ext.sheet.archive = sc
			entry.doc.ext.sheet.archive_mode = .Heap
			src_copy_consumed = true
		}
		if !src_copy_consumed && .Owns_Src not_in entry.doc.flags {
			if raw_data(doc.src) == raw_data(raw_in) && len(doc.src) == len(raw_in) {
				entry.doc.src = sc
				entry.doc.flags += {.Owns_Src}
				src_copy_consumed = true
			} else if len(doc.src) > 0 &&
			   uintptr(raw_data(doc.src)) >= uintptr(raw_data(raw_in)) &&
			   uintptr(raw_data(doc.src)) + uintptr(len(doc.src)) <= uintptr(raw_data(raw_in)) + uintptr(len(raw_in)) {
				off := int(uintptr(raw_data(doc.src)) - uintptr(raw_data(raw_in)))
				entry.doc.src = sc[off:off + len(doc.src)]
			}
		}
		if !src_copy_consumed {
			entry.raw_src = sc
		}
	}

	if key_kind == .File && len(canon_path) > 0 {
		cp, cperr := strings.clone(canon_path, ca)
		if cperr != nil { return nil, false }
		entry.canon_path = cp
	}
	if len(fmt_opts_key) > 0 {
		fo, foerr := strings.clone(fmt_opts_key, ca)
		if foerr != nil { return nil, false }
		entry.fmt_opts_key = fo
	}
	entry.byte_size = serve_doc_estimate_bytes(&entry.doc, entry.raw_src)
	ok = true
	return entry, true
}

// Inserts `e` (caller holds refcount=1) into `dc` when within capacity and byte bounds.
// Returns `(live_entry, cached)` where caller holds +1 refcount to release via `serve_doc_entry_release`.
@(private, optimization_mode = "favor_size")
serve_doc_cache_put :: proc(dc: ^Serve_Doc_Cache, e: ^Serve_Doc_Entry) -> (entry: ^Serve_Doc_Entry, cached: bool) {
	if dc.s3.max_entries <= 0 || dc.max_bytes == 0 || e.byte_size > dc.max_bytes {
		return e, false
	}
	sh: u64
	if e.key_kind == .File {
		sh = serve_doc_file_seeded_hash(dc.s3.seed, e.canon_path, e.mtime_ns, e.file_size, e.dev, e.ino, e.format_id, e.dups, e.fmt_opts_key)
	} else {
		sh = serve_doc_content_seeded_hash(dc.s3.seed, serve_doc_entry_raw_bytes(e), e.format_id, e.dups, e.fmt_opts_key)
	}
	ev_head: ^S3_Link
	duplicate: ^Serve_Doc_Entry
	{
		sync.mutex_guard(&dc.lock)
		ptr: rawptr
		if e.key_kind == .File {
			fctx := Doc_File_Find_Ctx{e.canon_path, e.mtime_ns, e.file_size, e.dev, e.ino, e.format_id, e.dups, e.fmt_opts_key}
			ptr = s3_table_find(&dc.s3.by_entry, sh, doc_file_match_proc, &fctx)
		} else {
			cctx := Doc_Content_Find_Ctx{serve_doc_entry_raw_bytes(e), e.format_id, e.dups, e.fmt_opts_key}
			ptr = s3_table_find(&dc.s3.by_entry, sh, doc_content_match_proc, &cctx)
		}
		if ptr != nil {
			duplicate = (^Serve_Doc_Entry)(s3_cache_hit((^S3_Link)(ptr), nil))
		} else {
			for dc.s3.count >= dc.s3.max_entries ||
			    (dc.s3.count > 0 && e.byte_size > dc.max_bytes - min(dc.cur_bytes, dc.max_bytes)) {
				ev_link := s3_evict_one(&dc.s3)
				if ev_link == nil { break }
				ev := (^Serve_Doc_Entry)(ev_link)
				dc.cur_bytes -= min(dc.cur_bytes, ev.byte_size)
				dc.evictions += 1
				ev_link.next = ev_head
				ev_head = ev_link
			}
			s3_insert(&dc.s3, &e.link, sh)
			dc.cur_bytes += e.byte_size
			sync.atomic_add(&e.refcount, 1) // cache's own reference
		}
	}
	if duplicate != nil {
		serve_doc_entry_release(e)
		return duplicate, true
	}
	s3_release_list(ev_head, serve_doc_release_link)
	return e, true
}

// ---- Serve state lifecycle

@(private, optimization_mode = "favor_size")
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
		eff_budget = tape.merge_budget({nodes = u32(SERVE_DEFAULT_MAX_NODES), memory = SERVE_DEFAULT_MAX_MEMORY, steps = SERVE_DEFAULT_MAX_STEPS, expansion = SERVE_DEFAULT_EXPANSION}, o.budget)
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
	srv.cache = {by_key = {alloc = srv.lalloc}}
	s3_state_init(&srv.cache.s3, o.serve_max_cache, srv.lalloc)
	doc_max_bytes := min(eff_budget.memory, SERVE_DOC_CACHE_DEFAULT_MAX_BYTES) if eff_budget.memory > 0 else SERVE_DOC_CACHE_DEFAULT_MAX_BYTES
	srv.doc_cache = {max_bytes = doc_max_bytes}
	s3_state_init(&srv.doc_cache.s3, o.serve_max_cache, srv.lalloc)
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

@(private, optimization_mode = "favor_size")
serve_state_destroy :: proc(srv: ^Serve_State) {
	if srv == nil { return }
	s3_cache_drain(&srv.cache.s3, &srv.cache.lock, serve_cache_release_link, &srv.cache.by_key)
	s3_cache_drain(&srv.doc_cache.s3, &srv.doc_cache.lock, serve_doc_release_link)
	schema_ref_index_destroy(&srv.ref_index)
	delete(srv.mod_search_dirs)
	if srv.root_dir_owned && srv.root_dir != "" {
		delete(srv.root_dir, srv.lalloc)
	}
	srv^ = {}
}

// ---- Contained file and module loading

@(private)
Serve_Mod_Compile_Ctx :: struct {
	srv:             ^Serve_State,
	deps:            [dynamic]Serve_Dep_Stat,
	dep_alloc:       runtime.Allocator,
	denied:          bool,
	budget_exceeded: bool,
}

@(private, optimization_mode = "favor_size")
serve_read_module_in_dirs :: proc(
	dirs: []string,
	budget: tape.Budget,
	path: string,
	alloc: runtime.Allocator,
	deps: ^[dynamic]Serve_Dep_Stat = nil,
	dep_alloc: runtime.Allocator = {},
	out_canon: ^string = nil,
) -> (text: string, ok, denied, exceeded: bool) {
	for d in dirs {
		if d == "" { continue }
		tf, op, tfi, ost := open_contained_in_dir(d, path, budget.memory, alloc)
		if ost != .Ok {
			if ost == .Too_Large { return "", false, false, true }
			if ost == .Forbidden { denied = true }
			continue
		}
		ex := false
		raw, rok := read_open_file_heap(tf, op, int(tfi.size), {}, alloc, budget.memory, &ex)
		if rok && deps != nil {
			mtime := time.time_to_unix_nano(tfi.modification_time)
			sz := tfi.size
			fid := fd_identity(tf)
			if cp, cerr := strings.clone(op, dep_alloc); cerr == nil {
				if _, aerr := append(deps, Serve_Dep_Stat{canon_path = cp, mtime_ns = mtime, file_size = sz, fid = fid}); aerr != nil {
					delete(cp, dep_alloc)
				}
			}
		}
		os.file_info_delete(tfi, alloc)
		_ = os.close(tf)
		if rok && out_canon != nil {
			out_canon^ = op
		} else {
			delete(op, alloc)
		}
		if rok { return string(raw), true, false, false }
		if ex { return "", false, false, true }
	}
	return "", false, denied, false
}

// Compile-time sq `include` loader (uses `open_contained_in_dir` and records deps/denied/budget).
@(private, optimization_mode = "favor_size")
serve_sq_resolve_compile :: proc(
	data: rawptr,
	from_file: string,
	include_path: string,
	alloc: runtime.Allocator,
) -> (canon_id, disp_name, source_text, err_msg: string, ok: bool) {
	ctx := (^Serve_Mod_Compile_Ctx)(data)
	if ctx == nil || ctx.srv == nil || !ctx.srv.allow_files {
		if ctx != nil { ctx.denied = true }
		return "", "", "", strings.clone("sq include file access is disabled (start server with --allow-files)", alloc), false
	}
	if strings.index_byte(include_path, 0) >= 0 {
		return "", "", "", strings.clone("include path contains NUL byte", alloc), false
	}
	try_path :: proc(ctx: ^Serve_Mod_Compile_Ctx, rel: string, alloc: runtime.Allocator) -> (canon_id, disp_name, source_text: string, found, denied, exceeded: bool) {
		op := ""
		text, rok, den, ex := serve_read_module_in_dirs(
			ctx.srv.mod_search_dirs[:], ctx.srv.budget, rel, alloc,
			&ctx.deps if ctx.dep_alloc.procedure != nil else nil, ctx.dep_alloc, &op,
		)
		if rok {
			return op, strings.clone(rel, alloc), text, true, false, false
		}
		if len(op) > 0 { delete(op, alloc) }
		return "", "", "", false, den, ex
	}
	cands: [4]string
	owned_cands: [4]bool
	nc := 0
	defer for i in 0 ..< nc {
		if owned_cands[i] { delete(cands[i], alloc) }
	}
	need_ext := !strings.has_suffix(include_path, ".sq")
	if len(from_file) > 0 {
		dir := filepath.dir(from_file)
		if len(dir) > 0 && dir != "." {
			if joined, jerr := filepath.join({dir, include_path}, alloc); jerr == nil {
				cands[nc], owned_cands[nc] = joined, true
				nc += 1
				if need_ext {
					if jsq, serr := strings.concatenate({joined, ".sq"}, alloc); serr == nil {
						cands[nc], owned_cands[nc] = jsq, true
						nc += 1
					}
				}
			}
		}
	}
	cands[nc], owned_cands[nc] = include_path, false
	nc += 1
	if need_ext {
		if psq, serr := strings.concatenate({include_path, ".sq"}, alloc); serr == nil {
			cands[nc], owned_cands[nc] = psq, true
			nc += 1
		}
	}
	any_denied := false
	for i in 0 ..< nc {
		cid, disp, text, found, den, ex := try_path(ctx, cands[i], alloc)
		if found { return cid, disp, text, "", true }
		if ex {
			ctx.budget_exceeded = true
			return "", "", "", strings.clone("included sq file exceeds memory budget", alloc), false
		}
		if den { any_denied = true }
	}
	if any_denied {
		ctx.denied = true
		return "", "", "", strings.clone("sq include file access denied outside allowed directories", alloc), false
	}
	return "", "", "", fmt.aprintf("cannot find included sq file '%s'", include_path, allocator = alloc), false
}

// Compile-time jq module loader (records `denied` / `budget_exceeded` on stack context).
// Replaced immediately after `stury.jq_compile` succeeds so cached programs never hold stack pointers.
@(private, optimization_mode = "favor_size")
serve_jq_mod_read_compile :: proc(data: rawptr, path: string, alloc: runtime.Allocator) -> (string, bool) {
	ctx := (^Serve_Mod_Compile_Ctx)(data)
	if ctx == nil || ctx.srv == nil || !ctx.srv.allow_files {
		if ctx != nil { ctx.denied = true }
		return "", false
	}
	text, ok, denied, ex := serve_read_module_in_dirs(ctx.srv.mod_search_dirs[:], ctx.srv.budget, path, alloc, &ctx.deps if ctx.dep_alloc.procedure != nil else nil, ctx.dep_alloc)
	if ok { return text, true }
	if ex { ctx.budget_exceeded = true } else if denied { ctx.denied = true }
	return "", false
}

// Runtime jq module loader attached to cached `^jq.Program` when `--allow-files` is enabled.
// Reads only immutable `Serve_State` fields with no shared mutable state.
@(private, optimization_mode = "favor_size")
serve_jq_mod_read_runtime :: proc(data: rawptr, path: string, alloc: runtime.Allocator) -> (string, bool) {
	srv := (^Serve_State)(data)
	if srv == nil || !srv.allow_files { return "", false }
	text, ok, _, _ := serve_read_module_in_dirs(srv.mod_search_dirs[:], srv.budget, path, alloc)
	return text, ok
}

@(private)
Serve_Ref_Deny_Ctx :: struct {
	denied: bool,
}

@(private, optimization_mode = "favor_size")
serve_ref_deny_doc :: proc(data: rawptr, _: string, _: runtime.Allocator) -> (tape.Document, bool, bool, schema.Error) {
	if ctx := (^Serve_Ref_Deny_Ctx)(data); ctx != nil { ctx.denied = true }
	return {}, false, false, {}
}

@(private, optimization_mode = "favor_size")
serve_contained_io_err :: proc(path: string, exceeded: bool, alloc: runtime.Allocator) -> (err_code, err_msg: string) {
	if exceeded {
		return "BUDGET_EXCEEDED", strings.clone("file size exceeds memory budget", alloc)
	}
	return "FORBIDDEN_IO", fmt.aprintf("cannot read contained file %q", path, allocator = alloc)
}

// Resolves a contained regular file under `srv.root_dir`, opens it non-blockingly, and returns
// its metadata (`canon_path`, `mtime_ns`, `file_size`, `fid`). Caller closes `f` and deletes `canon_path`.
@(private, optimization_mode = "favor_size")
serve_open_contained_file :: proc(
	srv: ^Serve_State,
	path: string,
	budget: tape.Budget,
	alloc: runtime.Allocator,
) -> (
	f: ^os.File,
	canon_path: string,
	mtime_ns: i64,
	file_size: i64,
	fid: File_Identity,
	err_code, err_msg: string,
) {
	if !srv.allow_files {
		return nil, "", 0, 0, {}, "FORBIDDEN_IO", strings.clone("file access is disabled (start server with --allow-files)", alloc)
	}
	if path == "" || strings.contains(path, "://") {
		return nil, "", 0, 0, {}, "FORBIDDEN_IO", strings.clone("invalid or unsupported file path", alloc)
	}
	tf, cp, tfi, ost := open_contained_in_dir(srv.root_dir, path, budget.memory, alloc)
	if ost != .Ok {
		ec, em := serve_contained_io_err(path, ost == .Too_Large, alloc)
		return nil, "", 0, 0, {}, ec, em
	}
	mtime_ns = time.time_to_unix_nano(tfi.modification_time)
	file_size = tfi.size
	fid = fd_identity(tf)
	os.file_info_delete(tfi, alloc)
	return tf, cp, mtime_ns, file_size, fid, "", ""
}

@(private, optimization_mode = "favor_size")
serve_read_contained_file :: proc(srv: ^Serve_State, path: string, budget: tape.Budget, read_alloc, err_alloc: runtime.Allocator) -> (data: []u8, err_code, err_msg: string) {
	tf, cp, _, fsize, _, ec, em := serve_open_contained_file(srv, path, budget, err_alloc)
	if ec != "" { return nil, ec, em }
	defer os.close(tf)
	defer delete(cp, err_alloc)
	exceeded := false
	raw, ok := read_open_file_heap(tf, cp, int(fsize), {}, read_alloc, budget.memory, &exceeded)
	if !ok {
		e_code, e_msg := serve_contained_io_err(path, exceeded, err_alloc)
		return nil, e_code, e_msg
	}
	return raw, "", ""
}
