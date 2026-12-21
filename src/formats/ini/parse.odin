// `simd` is unused when `kernel.NO_SIMD` is true.
#+vet !unused-imports
package ini

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Single-pass SIMD/SWAR INI parser building a compact flat `Ini_Tree` with zero per-key string copies.
// Reopened `[section]` blocks merge into their original section in first-seen order via a packed hash index.

@(private)
NIL :: max(u32)

// Private spelling bit set on unquoted `.String` values known to need no quoting under `ini.write` (`ascii == false`).
@(private)
SPELLING_CLEAN_PLAIN :: u16(1) << 14
#assert(SPELLING_CLEAN_PLAIN & (tape.SPELLING_SHARED | tape.TEXT_STYLE) == 0)

@(private = "file")
HASH_THRESHOLD :: 32

@(private = "file")
ENTRY_BYTES :: 16
@(private = "file")
SECTION_BYTES :: 128
@(private = "file")
MAX_PRESIZE_ENTRIES :: 1 << 20
@(private = "file")
MAX_PRESIZE_SECTIONS :: 1 << 17

// Special lead-byte table for line starts: hws, controls, `#`, `;`, `[`, `=`, `:`, DEL, or `>= 0x80`.
@(private = "file", rodata)
KEY_LEAD_STOP: [256]bool = {
	0x00 ..= 0x20 = true,
	'#'           = true,
	':'           = true,
	';'           = true,
	'='           = true,
	'['           = true,
	0x7F ..= 0xFF = true,
}

// Stop table for INI bare keys: `=`, `:`, controls `< 0x20` (except `\t`), `0x7F`, or `>= 0x80`.
@(private = "file", rodata)
KEY_STOP: [256]bool = {
	0x00 ..< 0x09 = true,
	0x0A ..< 0x20 = true,
	'='           = true,
	':'           = true,
	0x7F ..= 0xFF = true,
}

// Stop table for INI `[section]` bodies: `]`, controls `< 0x20` (except `\t`), `0x7F`, or `>= 0x80`.
@(private = "file", rodata)
SEC_STOP: [256]bool = {
	0x00 ..< 0x09 = true,
	0x0A ..< 0x20 = true,
	']'           = true,
	0x7F ..= 0xFF = true,
}

// Stop table for INI single-quoted bodies: `'`, controls `< 0x20` (except `\t`), `0x7F`, or `>= 0x80`.
@(private = "file", rodata)
SINGLE_STOP: [256]bool = {
	0x00 ..< 0x09 = true,
	0x0A ..< 0x20 = true,
	'\''          = true,
	0x7F ..= 0xFF = true,
}

// Stop table for INI unquoted value segments during `validate`: `#`, `;`, controls `< 0x20` (except `\t`), `0x7F`, or `>= 0x80`.
@(private = "file", rodata)
UNQUOTED_STOP: [256]bool = {
	0x00 ..< 0x09 = true,
	0x0A ..< 0x20 = true,
	'#'           = true,
	';'           = true,
	0x7F ..= 0xFF = true,
}

// Stop table for INI unquoted value segments during build/walk: also stops on `\t`, `"`, `'`, `\` to track `SPELLING_CLEAN_PLAIN`.
@(private = "file", rodata)
UNQUOTED_BUILD_STOP: [256]bool = {
	0x00 ..< 0x20 = true,
	'"'           = true,
	'#'           = true,
	'\''          = true,
	';'           = true,
	'\\'          = true,
	0x7F ..= 0xFF = true,
}

@(private = "file")
single_hits16 :: #force_inline proc "contextless" (v: config.V16) -> bool {
	return kernel.any_lane16(simd.bit_or(kernel.control_or_high(v, true), simd.lanes_eq(v, config.V16('\''))))
}

@(private = "file")
single_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & kernel.SWAR_HIGH) != 0 || kernel.swar_has_less(w, 0x20) || kernel.swar_has_byte(w, 0x7F) || kernel.swar_has_byte(w, '\'')
}

@(private = "file")
unquoted_hits16 :: #force_inline proc "contextless" (v: config.V16) -> bool {
	sep := simd.bit_or(simd.lanes_eq(v, config.V16('#')), simd.lanes_eq(v, config.V16(';')))
	return kernel.any_lane16(simd.bit_or(kernel.control_or_high(v, true), sep))
}

@(private = "file")
unquoted_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & kernel.SWAR_HIGH) != 0 || kernel.swar_has_less(w, 0x20) || kernel.swar_has_byte(w, 0x7F) || kernel.swar_has_byte(w, '#') || kernel.swar_has_byte(w, ';')
}

@(private = "file")
unquoted_build_hits16 :: #force_inline proc "contextless" (v: config.V16) -> bool {
	m1 := simd.bit_or(simd.lanes_eq(v, config.V16('#')), simd.lanes_eq(v, config.V16(';')))
	m2 := simd.bit_or(simd.lanes_eq(v, config.V16('"')), simd.bit_or(simd.lanes_eq(v, config.V16('\'')), simd.lanes_eq(v, config.V16('\\'))))
	return kernel.any_lane16(simd.bit_or(kernel.control_or_high(v, true), simd.bit_or(m1, m2)))
}

@(private = "file")
unquoted_build_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & kernel.SWAR_HIGH) != 0 ||
		kernel.swar_has_less(w, 0x20) ||
		kernel.swar_has_byte(w, 0x7F) ||
		kernel.swar_has_byte(w, '#') ||
		kernel.swar_has_byte(w, ';') ||
		kernel.swar_has_byte(w, '"') ||
		kernel.swar_has_byte(w, '\'') ||
		kernel.swar_has_byte(w, '\\')
}

@(private)
Comment :: struct {
	lo: u32,
	n:  u32,
}

@(private)
Notes :: struct {
	head:   u32,
	heads:  u32,
	inline: Comment,
}

@(private)
Entry :: struct {
	key:   tape.Token,
	val:   tape.Token,
	next:  u32,
	notes: u32, // 0 = none, else `notes[notes - 1]`
}

@(private)
Section :: struct {
	key:      tape.Token,
	open_lo:  u32,
	close_hi: u32,
	bloom:    u64, // 64-bit bloom filter (2 hash bits per key) to avoid 3rd-pass `builder_finish_dups` on unique sections
	first:    u32,
	last:     u32,
	count:    u32,
	notes:    u32, // 0 = none, else `notes[notes - 1]`
}

@(private)
Root_Kind :: enum u8 {
	Global  = 0,
	Section = 1,
}

@(private = "file")
Sec_Key_Slot :: struct {
	sec:   u32,
	hash:  u32,
	entry: u32, // 0 = empty, else `entry_idx + 1`
}

// Compact flat representation of a parsed INI document.
@(private)
Ini_Tree :: struct {
	src:             []u8,
	allocator:       runtime.Allocator,
	budget:          hook.Memory_Budget,
	seed:            u64,
	entries:         [dynamic]Entry,
	sections:        [dynamic]Section,
	comments:        [dynamic]Comment,
	notes:           [dynamic]Notes,
	root_first:      u32,
	root_last:       u32,
	root_count:      u32,
	root_notes:      u32, // 0 = none, else `notes[root_notes - 1]`
	root_foot_lo:    u32,
	root_foot_n:     u32,
	maybe_dups:      bool,
	wide_sec:        bool, // true if any section reached `tape.MAX_CHILDREN` entries
	validate_inline: bool,
	val_global_n:    u32,
	val_global_keys: [HASH_THRESHOLD][2]u32, // {lo, n} inline spans for zero-alloc VALIDATE
	// Adaptive packed root name index: `(u64(hash) << 32) | (u64(idx + 1) << 1) | u64(kind)`.
	// Fits inline in `root_small` up to `HASH_THRESHOLD` entries (0 heap allocs), then spills to `root_slots`.
	root_n:          u32,
	root_slots:      []u64,
	root_small:      [HASH_THRESHOLD]u64,
	// Flat open-addressed table for per-section `.Refuse` duplicate checking (allocated only under `.Refuse`).
	sec_key_slots:   []Sec_Key_Slot,
	sec_key_count:   int,
}

@(private)
tree_init :: proc(t: ^Ini_Tree, src: []u8, allocator: runtime.Allocator, pre_size := false) {
	t^ = {
		src        = src,
		allocator  = allocator,
		root_first = NIL,
		root_last  = NIL,
	}
	t.entries.allocator = allocator
	t.sections.allocator = allocator
	t.comments.allocator = allocator
	t.notes.allocator = allocator
	if pre_size && len(src) >= 256 {
		cap_entries := clamp(len(src) / ENTRY_BYTES, 16, MAX_PRESIZE_ENTRIES)
		if e, err := runtime.non_zero_make_dynamic_array_len_cap([dynamic]Entry, 0, cap_entries, allocator); err == nil {
			t.entries = e
		}
		cap_sections := clamp(len(src) / SECTION_BYTES, 8, MAX_PRESIZE_SECTIONS)
		if s, err := runtime.non_zero_make_dynamic_array_len_cap([dynamic]Section, 0, cap_sections, allocator); err == nil {
			t.sections = s
		}
		if cap_sections >= HASH_THRESHOLD {
			slot_cap := 64
			for slot_cap < cap_sections * 2 && slot_cap < MAX_PRESIZE_SECTIONS * 2 {
				slot_cap *= 2
			}
			if slots, err := make([]u64, slot_cap, allocator); err == nil && len(slots) == slot_cap {
				t.root_slots = slots
			} else {
				delete(slots, allocator)
			}
		}
	}
}

@(private)
tree_destroy :: proc(t: ^Ini_Tree) {
	delete(t.entries)
	delete(t.sections)
	delete(t.comments)
	delete(t.notes)
	delete(t.root_slots, t.allocator)
	delete(t.sec_key_slots, t.allocator)
	t^ = {}
}

@(private = "file")
ensure_notes :: proc(t: ^Ini_Tree, slot: ^u32) -> (n: ^Notes, ok: bool) {
	if slot^ == 0 {
		if tape.try_append(&t.notes, Notes{}) != nil {
			return nil, false
		}
		slot^ = u32(len(t.notes))
	}
	return &t.notes[slot^ - 1], true
}

@(private = "file")
attach_heads :: proc(t: ^Ini_Tree, slot: ^u32, head_lo, head_n: u32) -> bool {
	if head_n == 0 {
		return true
	}
	n := ensure_notes(t, slot) or_return
	if n.heads == 0 {
		n.head = head_lo
		n.heads = head_n
	}
	return true
}

@(private = "file")
attach_inline :: proc(t: ^Ini_Tree, slot: ^u32, c: Comment) -> bool {
	if c.n == 0 {
		return true
	}
	n := ensure_notes(t, slot) or_return
	if n.inline.n == 0 {
		n.inline = c
	}
	return true
}

@(private = "file")
pack_root_slot :: #force_inline proc "contextless" (hash: u32, idx: u32, kind: Root_Kind) -> u64 {
	return (u64(hash) << 32) | (u64(idx + 1) << 1) | u64(kind)
}

@(private = "file")
root_slot_key :: #force_inline proc "contextless" (t: ^Ini_Tree, packed: u64) -> tape.Token #no_bounds_check {
	idx := u32((packed & 0xFFFF_FFFF) >> 1) - 1
	if Root_Kind(packed & 1) == .Global {
		if t.validate_inline && idx < t.val_global_n {
			sp := t.val_global_keys[idx]
			return {lo = u64(sp[0]), n = sp[1], kind = .String, role = .Key}
		}
		return t.entries[idx].key
	}
	return t.sections[idx].key
}

@(private = "file")
spill_val_globals :: proc(t: ^Ini_Tree) -> bool #no_bounds_check {
	for i in 0 ..< t.val_global_n {
		sp := t.val_global_keys[i]
		kt := tape.Token{lo = u64(sp[0]), n = sp[1], kind = .String, role = .Key}
		if tape.try_append(&t.entries, Entry{key = kt, next = NIL}) != nil {
			return false
		}
	}
	t.validate_inline = false
	return true
}

@(private = "file")
bump_nodes :: #force_inline proc "contextless" (nodes_used: ^u64, max_nodes: u64, check_nodes: bool) -> bool {
	if !check_nodes {
		return true
	}
	nodes_used^ += 2
	return nodes_used^ <= max_nodes
}

@(private = "file")
append_entry_list :: #force_inline proc "contextless" (t: ^Ini_Tree, first, last: ^u32, idx: u32) #no_bounds_check {
	if first^ == NIL {
		first^ = idx
	} else {
		t.entries[last^].next = idx
	}
	last^ = idx
}

@(private)
token_eq_bytes :: #force_inline proc "contextless" (src: []u8, tok: tape.Token, name: []u8) -> bool #no_bounds_check {
	if int(tok.n) != len(name) {
		return false
	}
	return string(src[tok.lo:][:tok.n]) == string(name)
}

@(private)
root_lookup :: proc "contextless" (t: ^Ini_Tree, name: []u8, hash: u32) -> (idx: u32, kind: Root_Kind, found: bool) #no_bounds_check {
	if len(t.root_slots) == 0 {
		for i in 0 ..< t.root_n {
			packed := t.root_small[i]
			if u32(packed >> 32) == hash && token_eq_bytes(t.src, root_slot_key(t, packed), name) {
				return u32((packed & 0xFFFF_FFFF) >> 1) - 1, Root_Kind(packed & 1), true
			}
		}
		return 0, .Global, false
	}
	mask := u32(len(t.root_slots) - 1)
	slot := hash & mask
	for {
		packed := t.root_slots[slot]
		if packed == 0 {
			return 0, .Global, false
		}
		if u32(packed >> 32) == hash && token_eq_bytes(t.src, root_slot_key(t, packed), name) {
			return u32((packed & 0xFFFF_FFFF) >> 1) - 1, Root_Kind(packed & 1), true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
root_grow_slots :: proc(t: ^Ini_Tree, min_slots: int) -> bool #no_bounds_check {
	if min_slots <= 0 || min_slots > max(int) / 16 {
		return false
	}
	size := max(64, len(t.root_slots) * 2)
	for size < min_slots {
		if size > max(int) / 2 {
			return false
		}
		size *= 2
	}
	slots, err := make([]u64, size, t.allocator)
	if err != nil || len(slots) < size {
		delete(slots, t.allocator)
		return false
	}
	mask := u32(size - 1)
	if len(t.root_slots) == 0 {
		for i in 0 ..< t.root_n {
			packed := t.root_small[i]
			s := u32(packed >> 32) & mask
			for slots[s] != 0 {
				s = (s + 1) & mask
			}
			slots[s] = packed
		}
	} else {
		for packed in t.root_slots {
			if packed == 0 {
				continue
			}
			s := u32(packed >> 32) & mask
			for slots[s] != 0 {
				s = (s + 1) & mask
			}
			slots[s] = packed
		}
		delete(t.root_slots, t.allocator)
	}
	t.root_slots = slots
	return true
}

@(private = "file")
root_insert :: proc(t: ^Ini_Tree, hash: u32, idx: u32, kind: Root_Kind) -> bool #no_bounds_check {
	if idx >= 0x7FFF_FFFF {
		return false
	}
	packed := pack_root_slot(hash, idx, kind)
	if len(t.root_slots) == 0 {
		if int(t.root_n) < HASH_THRESHOLD {
			t.root_small[t.root_n] = packed
			t.root_n += 1
			return true
		}
		if !root_grow_slots(t, HASH_THRESHOLD * 2) {
			return false
		}
	} else if int(t.root_n + 1) * 2 >= len(t.root_slots) {
		if !root_grow_slots(t, len(t.root_slots) * 2) {
			return false
		}
	}
	mask := u32(len(t.root_slots) - 1)
	s := hash & mask
	for t.root_slots[s] != 0 {
		s = (s + 1) & mask
	}
	t.root_slots[s] = packed
	t.root_n += 1
	return true
}

@(private = "file")
sec_key_mix :: #force_inline proc "contextless" (sec: u32, hash: u32) -> u32 {
	return hash ~ (sec * 0x9E3779B9)
}

@(private = "file")
sec_key_grow :: proc(t: ^Ini_Tree, min_slots: int) -> bool #no_bounds_check {
	if min_slots <= 0 || min_slots > max(int) / 16 {
		return false
	}
	size := max(64, len(t.sec_key_slots) * 2)
	for size < min_slots {
		if size > max(int) / 2 {
			return false
		}
		size *= 2
	}
	slots, err := make([]Sec_Key_Slot, size, t.allocator)
	if err != nil || len(slots) < size {
		delete(slots, t.allocator)
		return false
	}
	mask := u32(size - 1)
	if len(t.sec_key_slots) == 0 {
		// Populate from all existing section entries.
		count := 0
		for &sec, sec_i in t.sections {
			for e := sec.first; e != NIL; e = t.entries[e].next {
				kt := t.entries[e].key
				h := tape.text_hash(t.src[kt.lo:][:kt.n], t.seed)
				s := sec_key_mix(u32(sec_i), h) & mask
				for slots[s].entry != 0 {
					s = (s + 1) & mask
				}
				slots[s] = {sec = u32(sec_i), hash = h, entry = e + 1}
				count += 1
			}
		}
		t.sec_key_slots = slots
		t.sec_key_count = count
		return true
	}
	for old in t.sec_key_slots {
		if old.entry == 0 {
			continue
		}
		s := sec_key_mix(old.sec, old.hash) & mask
		for slots[s].entry != 0 {
			s = (s + 1) & mask
		}
		slots[s] = old
	}
	delete(t.sec_key_slots, t.allocator)
	t.sec_key_slots = slots
	return true
}

// Checks whether `name` already exists in section `sec_idx`, and records `entry_idx` if not.
// Returns `(dup, oom)`.
@(private = "file")
sec_key_check_and_insert :: proc(t: ^Ini_Tree, sec_idx: u32, name: []u8, entry_idx: u32) -> (dup: bool, oom: bool) #no_bounds_check {
	sec := &t.sections[sec_idx]
	if len(t.sec_key_slots) == 0 {
		if sec.count < HASH_THRESHOLD {
			for e := sec.first; e != NIL; e = t.entries[e].next {
				if token_eq_bytes(t.src, t.entries[e].key, name) {
					return true, false
				}
			}
			return false, false
		}
		if !sec_key_grow(t, max(HASH_THRESHOLD * 2, len(t.entries) * 2)) {
			return false, true
		}
	}
	h := tape.text_hash(name, t.seed)
	mask := u32(len(t.sec_key_slots) - 1)
	s := sec_key_mix(sec_idx, h) & mask
	for {
		slot := t.sec_key_slots[s]
		if slot.entry == 0 {
			break
		}
		if slot.sec == sec_idx && slot.hash == h && token_eq_bytes(t.src, t.entries[slot.entry - 1].key, name) {
			return true, false
		}
		s = (s + 1) & mask
	}
	if (t.sec_key_count + 1) * 2 >= len(t.sec_key_slots) {
		if !sec_key_grow(t, len(t.sec_key_slots) * 2) {
			return false, true
		}
		mask = u32(len(t.sec_key_slots) - 1)
		s = sec_key_mix(sec_idx, h) & mask
		for t.sec_key_slots[s].entry != 0 {
			s = (s + 1) & mask
		}
	}
	t.sec_key_slots[s] = {sec = sec_idx, hash = h, entry = entry_idx + 1}
	t.sec_key_count += 1
	return false, false
}

@(private = "file")
scan_line_tail :: #force_inline proc "contextless" (src: []u8, from: int, after_reason: Detail, $VALIDATE: bool) -> (line_end: int, inline_c: Comment, v: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	after := config.skip_hws(src, from, n)
	if after < n && src[after] != '\n' && src[after] != '\r' {
		if src[after] == '#' || src[after] == ';' {
			cend, bad_at, trunc, _, cok := config.scan_comment_line(src, after, false)
			if !cok {
				return bad_at, {}, hook.bad(bad_at, .Truncated if trunc else .Bad_Char, Detail.Cut_Utf8 if trunc else Detail.Invalid_Utf8)
			}
			when !VALIDATE {
				inline_c = Comment{lo = u32(after), n = u32(cend - after)}
			}
			return cend, inline_c, 0
		}
		c := src[after]
		return after, {}, hook.bad(after, .Bad_Char, Detail.Control_Char if (c < 0x20 || c == 0x7F) else after_reason)
	}
	return after, {}, 0
}

@(private = "file")
ini_text_hash :: #force_no_inline proc "contextless" (b: []u8, seed: u64) -> u32 {
	return tape.text_hash(b, seed)
}

// Parses `src` into `t`, validating UTF-8, escapes, section headers, separators, global/section collisions,
// `.Refuse` duplicates, and `opts.budget` (`depth`, `steps`, `nodes`, `memory`).
// Under `$VALIDATE == true`, skips comment/note recording and scalar inference, and avoids allocating
// section/entry storage whenever `opts.dups != .Refuse && opts.budget.nodes == 0`.
@(private)
parse_ini :: proc(t: ^Ini_Tree, src: []u8, opts: Options, $VALIDATE: bool) -> hook.Walk_Result #no_bounds_check {
	when size_of(int) > size_of(u32) {
		if len(src) > int(max(u32)) {
			return hook.walk_result(u64(max(u32)), hook.WALK_NO_MEMORY)
		}
	}
	n := len(src)
	pos := spell.bom_length(src)
	t.seed = opts.seed
	t.validate_inline = VALIDATE
	refuse_dups := opts.dups == .Refuse
	check_bloom := !VALIDATE && (opts.dups == .Last || opts.dups == .First)
	max_depth := tape.read_depth(opts)
	max_nodes := u64(opts.budget.nodes) // 0 = unlimited
	check_nodes := max_nodes != 0
	// Root `.Object` takes 1 node and 1 container step.
	nodes_used := u64(1)
	if check_nodes && nodes_used > max_nodes {
		return hook.walk_result(u64(pos), hook.WALK_NODES)
	}
	steps_left := tape.read_steps(opts)
	steps_left -= 1
	if steps_left == 0 {
		return hook.walk_result(u64(pos), hook.WALK_STEPS)
	}

	// Under `VALIDATE`, section tables are only needed when checking `.Refuse` duplicates or `budget.nodes`
	// (reopened sections do not add nodes, whereas every `[section]` decrements `steps_left`).
	track_sections := !VALIDATE || refuse_dups || check_nodes

	cur_sec := NIL
	has_any_item := false
	pending_lo := u32(0)
	pending_n := u32(0)
	when VALIDATE {
		_ = check_bloom
		_ = pending_lo
		_ = pending_n
	}
	base := raw_data(src)
	end_ptr := base[n:]

	for pos < n {
		p := config.skip_hws(src, pos, n)
		if p >= n {
			break
		}
		c := src[p]
		// Blank line
		if c == '\n' || c == '\r' {
			when !VALIDATE {
				// Comments before the first item followed by a blank line belong to root's head comments.
				if pending_n > 0 && !has_any_item && t.root_notes == 0 {
					if !attach_heads(t, &t.root_notes, pending_lo, pending_n) {
						return hook.walk_result(u64(p), hook.WALK_NO_MEMORY)
					}
					pending_n = 0
				}
			}
			pos = config.step_eol(src, p)
			continue
		}
		// Full-line comment (`#` or `;`)
		if c == '#' || c == ';' {
			line_end, bad_at, trunc, _, ok := config.scan_comment_line(src, p, false)
			if !ok {
				return hook.bad(bad_at, .Truncated if trunc else .Bad_Char, Detail.Cut_Utf8 if trunc else Detail.Invalid_Utf8)
			}
			when !VALIDATE {
				if pending_n == 0 {
					pending_lo = u32(len(t.comments))
				}
				if tape.try_append(&t.comments, Comment{lo = u32(p), n = u32(line_end - p)}) != nil {
					return hook.walk_result(u64(p), hook.WALK_NO_MEMORY)
				}
				pending_n += 1
			}
			pos = config.step_eol(src, line_end)
			continue
		}
		// Section header `[section]`
		if c == '[' {
			sec_open := p
			p += 1
			name_lo := p
			is_ascii := true
			close_pos := -1
			for p < n {
				for p < n && !SEC_STOP[src[p]] {
					p += 1
				}
				if p >= n {
					return hook.bad(n, .Truncated, Detail.Open_Section)
				}
				ch := src[p]
				if ch == ']' {
					close_pos = p
					break
				}
				if ch == '\n' || ch == '\r' {
					return hook.bad(p, .Bad_Char, Detail.Open_Section)
				}
				if ch < 0x20 || ch == 0x7F {
					return hook.bad(p, .Bad_Char, Detail.Control_Char)
				}
				// ch >= 0x80
				is_ascii = false
				next_p, uv := config.step_utf8_verdict(base, end_ptr, p, 0, false, nil, Detail.Cut_Utf8, Detail.Invalid_Utf8, false)
				if uv != 0 {
					return uv
				}
				p = next_p
			}
			if close_pos < 0 {
				return hook.bad(n, .Truncated, Detail.Open_Section)
			}
			trimmed_lo := config.skip_hws(src, name_lo, close_pos)
			trimmed_hi := config.trim_right_hws(src, trimmed_lo, close_pos)
			if trimmed_hi <= trimmed_lo {
				return hook.bad(close_pos, .Bad_Char, Detail.Empty_Section)
			}
			// Check trailing text after `]`
			line_end, inline_c, tv := scan_line_tail(src, close_pos + 1, .After_Section, VALIDATE)
			if tv != 0 {
				return tv
			}
			when VALIDATE {
				_ = inline_c
			}
			pos = config.step_eol(src, line_end)

			sec_name := src[trimmed_lo:trimmed_hi]
			sec_hash := u32(0)
			if track_sections || t.root_n > 0 {
				sec_hash = ini_text_hash(sec_name, t.seed)
				if ex_idx, ex_kind, found := root_lookup(t, sec_name, sec_hash); found {
					if ex_kind == .Global {
						return hook.bad(sec_open, .Duplicate_Key, Detail.Duplicate_Key)
					}
					// Reopened section still consumes a container step.
					steps_left -= 1
					if steps_left == 0 {
						return hook.walk_result(u64(sec_open), hook.WALK_STEPS)
					}
					cur_sec = ex_idx
					when !VALIDATE {
						if inline_c.n > 0 {
							sn := t.sections[cur_sec].notes
							if sn != 0 && t.notes[sn - 1].inline.n != 0 {
								if pending_n == 0 {
									pending_lo = u32(len(t.comments))
								}
								if tape.try_append(&t.comments, inline_c) != nil {
									return hook.walk_result(u64(sec_open), hook.WALK_NO_MEMORY)
								}
								pending_n += 1
							} else if !attach_inline(t, &t.sections[cur_sec].notes, inline_c) {
								return hook.walk_result(u64(sec_open), hook.WALK_NO_MEMORY)
							}
						}
					}
					has_any_item = true
					continue
				}
			}

			// New section: depth 2, +1 container step, +2 nodes (key + object)
			if max_depth < 2 {
				return hook.walk_result(u64(sec_open), hook.WALK_TOO_DEEP)
			}
			steps_left -= 1
			if steps_left == 0 {
				return hook.walk_result(u64(sec_open), hook.WALK_STEPS)
			}
			if !bump_nodes(&nodes_used, max_nodes, check_nodes) {
				return hook.walk_result(u64(sec_open), hook.WALK_NODES)
			}

			if track_sections {
				sec_idx := u32(len(t.sections))
				key_tok := tape.Token{
					lo       = u64(trimmed_lo),
					n        = u32(trimmed_hi - trimmed_lo),
					kind     = .String,
					role     = .Key,
					spelling = tape.SPELLING_ASCII if is_ascii else 0,
				}
				sec := Section{
					key      = key_tok,
					open_lo  = u32(sec_open),
					close_hi = u32(close_pos + 1),
					first    = NIL,
					last     = NIL,
				}
				if tape.try_append(&t.sections, sec) != nil {
					return hook.walk_result(u64(sec_open), hook.WALK_NO_MEMORY)
				}
				if !root_insert(t, sec_hash, sec_idx, .Section) {
					return hook.walk_result(u64(sec_open), hook.WALK_NO_MEMORY)
				}
				when !VALIDATE {
					if pending_n > 0 {
						if !attach_heads(t, &t.sections[sec_idx].notes, pending_lo, pending_n) {
							return hook.walk_result(u64(sec_open), hook.WALK_NO_MEMORY)
						}
						pending_n = 0
					}
					if inline_c.n > 0 {
						if !attach_inline(t, &t.sections[sec_idx].notes, inline_c) {
							return hook.walk_result(u64(sec_open), hook.WALK_NO_MEMORY)
						}
					}
				}
				cur_sec = sec_idx
			} else {
				cur_sec = 0
			}
			has_any_item = true
			continue
		}

		// Control character (or DEL) at start of line
		if c < 0x20 || c == 0x7F {
			return hook.bad(p, .Bad_Char, Detail.Control_Char)
		}

		// Key-value line: scan bare key up to first `=` or `:`
		key_lo := p
		key_ascii := true
		sep_pos := -1
		for p < n {
			for p < n && !KEY_STOP[src[p]] {
				p += 1
			}
			if p >= n {
				return hook.bad(n, .Truncated, Detail.Expected_Separator)
			}
			ch := src[p]
			if ch == '=' || ch == ':' {
				sep_pos = p
				break
			}
			if ch == '\n' || ch == '\r' {
				return hook.bad(p, .Bad_Char, Detail.Expected_Separator)
			}
			if ch < 0x20 || ch == 0x7F {
				return hook.bad(p, .Bad_Char, Detail.Control_Char)
			}
			// ch >= 0x80
			key_ascii = false
			next_p, uv := config.step_utf8_verdict(base, end_ptr, p, 0, false, nil, Detail.Cut_Utf8, Detail.Invalid_Utf8, false)
			if uv != 0 {
				return uv
			}
			p = next_p
		}
		if sep_pos < 0 {
			return hook.bad(n, .Truncated, Detail.Expected_Separator)
		}
		key_hi := config.trim_right_hws(src, key_lo, sep_pos)
		if key_hi <= key_lo {
			return hook.bad(sep_pos, .Bad_Char, Detail.Empty_Key)
		}

		// Scan value after separator
		val_lo := config.skip_hws(src, sep_pos + 1, n)
		preceded_by_ws := val_lo > sep_pos + 1
		val_tok: tape.Token
		inline_c := Comment{}
		val_end_pos: int

		if val_lo < n && (src[val_lo] == '"' || src[val_lo] == '\'') {
			if src[val_lo] == '"' {
				tok, ic, next_pos, v := scan_quoted(src, val_lo, true, VALIDATE)
				if v != 0 {
					return v
				}
				val_tok, inline_c, val_end_pos = tok, ic, next_pos
			} else {
				tok, ic, next_pos, v := scan_quoted(src, val_lo, false, VALIDATE)
				if v != 0 {
					return v
				}
				val_tok, inline_c, val_end_pos = tok, ic, next_pos
			}
		} else {
			// Inlined common single-line unquoted ASCII fast path: tight 32-byte scalar prefix avoids SIMD setup
			// on short values, falling back to SIMD `clean_prefix` only on long runs and `scan_unquoted_value_slow`
			// only on comments, quotes, continuations, controls, or non-ASCII bytes.
			p_val := val_lo
			stop_lim := min(val_lo + 32, n)
			when VALIDATE {
				for p_val < stop_lim && !UNQUOTED_STOP[src[p_val]] {
					p_val += 1
				}
				if p_val == stop_lim && p_val < n {
					p_val += config.clean_prefix_simd(src[p_val:n], &UNQUOTED_STOP, unquoted_hits16, unquoted_hits8)
				}
				if p_val >= n || ((src[p_val] == '\n' || src[p_val] == '\r') && (p_val == val_lo || src[p_val - 1] != '\\')) {
					val_end_pos = config.step_eol(src, p_val)
				} else {
					tok, ic, next_pos, v := scan_unquoted_value_slow(src, val_lo, p_val, preceded_by_ws, true)
					if v != 0 {
						return v
					}
					val_tok, inline_c, val_end_pos = tok, ic, next_pos
				}
			} else {
				for p_val < stop_lim && !UNQUOTED_BUILD_STOP[src[p_val]] {
					p_val += 1
				}
				if p_val == stop_lim && p_val < n {
					p_val += config.clean_prefix_simd(src[p_val:n], &UNQUOTED_BUILD_STOP, unquoted_build_hits16, unquoted_build_hits8)
				}
				if p_val >= n || src[p_val] == '\n' || src[p_val] == '\r' {
					val_hi := config.trim_right_hws(src, val_lo, p_val)
					val_end_pos = config.step_eol(src, p_val)
					if val_hi <= val_lo {
						val_tok = {
							lo       = u64(val_lo),
							n        = 0,
							kind     = .String,
							role     = .Value,
							spelling = tape.SPELLING_ASCII | tape.text_style_bits(.Plain),
						}
					} else {
						val_tok = infer_ini_scalar(src[val_lo:val_hi], u64(val_lo), true, true)
					}
				} else {
					tok, ic, next_pos, v := scan_unquoted_value_slow(src, val_lo, p_val, preceded_by_ws, false)
					if v != 0 {
						return v
					}
					val_tok, inline_c, val_end_pos = tok, ic, next_pos
				}
			}
		}
		pos = val_end_pos

		when VALIDATE {
			if cur_sec == NIL {
				// Global key: record so later `[section]` collisions (and `.Refuse` global dups) are caught.
				key_bytes := src[key_lo:key_hi]
				kh := ini_text_hash(key_bytes, t.seed)
				if _, ex_kind, found := root_lookup(t, key_bytes, kh); found {
					if ex_kind == .Section || refuse_dups {
						return hook.bad(key_lo, .Duplicate_Key, Detail.Duplicate_Key)
					}
					if !bump_nodes(&nodes_used, max_nodes, check_nodes) {
						return hook.walk_result(u64(key_lo), hook.WALK_NODES)
					}
				} else {
					if !bump_nodes(&nodes_used, max_nodes, check_nodes) {
						return hook.walk_result(u64(key_lo), hook.WALK_NODES)
					}
					if t.validate_inline && t.val_global_n < HASH_THRESHOLD {
						entry_idx := t.val_global_n
						t.val_global_keys[entry_idx] = {u32(key_lo), u32(key_hi - key_lo)}
						t.val_global_n = entry_idx + 1
						if !root_insert(t, kh, entry_idx, .Global) {
							return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
						}
					} else {
						if t.validate_inline && !spill_val_globals(t) {
							return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
						}
						entry_idx := u32(len(t.entries))
						key_tok := tape.Token{lo = u64(key_lo), n = u32(key_hi - key_lo), kind = .String, role = .Key}
						if tape.try_append(&t.entries, Entry{key = key_tok, next = NIL}) != nil {
							return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
						}
						if !root_insert(t, kh, entry_idx, .Global) {
							return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
						}
					}
					t.root_count += 1
				}
			} else if refuse_dups {
				if t.validate_inline && !spill_val_globals(t) {
					return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
				}
				key_bytes := src[key_lo:key_hi]
				entry_idx := u32(len(t.entries))
				dup, oom := sec_key_check_and_insert(t, cur_sec, key_bytes, entry_idx)
				if oom {
					return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
				}
				if dup {
					return hook.bad(key_lo, .Duplicate_Key, Detail.Duplicate_Key)
				}
				if !bump_nodes(&nodes_used, max_nodes, check_nodes) {
					return hook.walk_result(u64(key_lo), hook.WALK_NODES)
				}
				key_tok := tape.Token{lo = u64(key_lo), n = u32(key_hi - key_lo), kind = .String, role = .Key}
				if tape.try_append(&t.entries, Entry{key = key_tok, next = NIL}) != nil {
					return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
				}
				sec := &t.sections[cur_sec]
				append_entry_list(t, &sec.first, &sec.last, entry_idx)
				sec.count += 1
			} else if !bump_nodes(&nodes_used, max_nodes, check_nodes) {
				return hook.walk_result(u64(key_lo), hook.WALK_NODES)
			}
			has_any_item = true
			continue
		} else {
			key_tok := tape.Token{
				lo       = u64(key_lo),
				n        = u32(key_hi - key_lo),
				kind     = .String,
				role     = .Key,
				spelling = tape.SPELLING_ASCII if key_ascii else 0,
			}
			key_bytes := src[key_lo:key_hi]
			entry_idx := u32(len(t.entries))
			if cur_sec == NIL {
				// Global key
				kh := ini_text_hash(key_bytes, t.seed)
				if _, ex_kind, found := root_lookup(t, key_bytes, kh); found {
					if ex_kind == .Section || refuse_dups {
						return hook.bad(key_lo, .Duplicate_Key, Detail.Duplicate_Key)
					}
					if check_bloom {
						t.maybe_dups = true
					}
					if !bump_nodes(&nodes_used, max_nodes, check_nodes) {
						return hook.walk_result(u64(key_lo), hook.WALK_NODES)
					}
				} else {
					if !bump_nodes(&nodes_used, max_nodes, check_nodes) {
						return hook.walk_result(u64(key_lo), hook.WALK_NODES)
					}
					if !root_insert(t, kh, entry_idx, .Global) {
						return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
					}
				}
				if tape.try_append(&t.entries, Entry{key = key_tok, val = val_tok, next = NIL}) != nil {
					return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
				}
				append_entry_list(t, &t.root_first, &t.root_last, entry_idx)
				t.root_count += 1
			} else {
				// Section key
				if refuse_dups {
					dup, oom := sec_key_check_and_insert(t, cur_sec, key_bytes, entry_idx)
					if oom {
						return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
					}
					if dup {
						return hook.bad(key_lo, .Duplicate_Key, Detail.Duplicate_Key)
					}
				} else if check_bloom && !t.maybe_dups {
					sec := &t.sections[cur_sec]
					kh := ini_text_hash(key_bytes, t.seed)
					bits := (u64(1) << (kh & 63)) | (u64(1) << ((kh >> 6) & 63))
					if sec.bloom & bits == bits {
						// Confirm against existing entries in small sections to avoid false-positive 3rd pass.
						if sec.count <= 24 {
							for e := sec.first; e != NIL; e = t.entries[e].next {
								if token_eq_bytes(src, t.entries[e].key, key_bytes) {
									t.maybe_dups = true
									break
								}
							}
						} else {
							t.maybe_dups = true
						}
					} else {
						sec.bloom |= bits
					}
				}
				if !bump_nodes(&nodes_used, max_nodes, check_nodes) {
					return hook.walk_result(u64(key_lo), hook.WALK_NODES)
				}
				if tape.try_append(&t.entries, Entry{key = key_tok, val = val_tok, next = NIL}) != nil {
					return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
				}
				sec := &t.sections[cur_sec]
				append_entry_list(t, &sec.first, &sec.last, entry_idx)
				sec.count += 1
				if sec.count >= u32(tape.MAX_CHILDREN) {
					t.wide_sec = true
				}
				tail := u32(1) if val_tok.kind == .String && val_tok.spelling & tape.SPELLING_QUOTED != 0 else u32(0)
				end_off := u32(val_tok.lo) + val_tok.n + tail
				if end_off > sec.close_hi {
					sec.close_hi = end_off
				}
			}

			if pending_n > 0 {
				if !attach_heads(t, &t.entries[entry_idx].notes, pending_lo, pending_n) {
					return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
				}
				pending_n = 0
			}
			if inline_c.n > 0 {
				if !attach_inline(t, &t.entries[entry_idx].notes, inline_c) {
					return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY)
				}
			}
			has_any_item = true
		}
	}

	when !VALIDATE {
		// Trailing comments at EOF become root foot comments.
		if pending_n > 0 {
			t.root_foot_lo = pending_lo
			t.root_foot_n = pending_n
		}
	}
	return 0
}

@(private = "file")
scan_quoted :: proc "contextless" (src: []u8, quote_lo: int, $DOUBLE, $VALIDATE: bool) -> (tok: tape.Token, inline_c: Comment, next_pos: int, verdict: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	base := raw_data(src)
	end_ptr := base[n:]
	body_lo := quote_lo + 1
	p := body_lo
	has_escape := false
	is_ascii := true
	close_pos := -1
	quote: u8 : '"' when DOUBLE else '\''

	for p < n {
		when DOUBLE {
			p += config.clean_quoted_ascii(src[p:n])
		} else {
			p += config.clean_prefix_simd(src[p:n], &SINGLE_STOP, single_hits16, single_hits8)
		}
		if p >= n {
			return {}, {}, n, hook.bad(n, .Truncated, Detail.Open_String)
		}
		ch := src[p]
		if ch == quote {
			close_pos = p
			break
		}
		when DOUBLE {
			if ch == '\\' {
				has_escape = true
				if p + 1 >= n {
					return {}, {}, n, hook.bad(n, .Truncated, Detail.Open_String)
				}
				_, step := config.decode_escape(base[p:], n - p, .Ini)
				if step == 0 {
					return {}, {}, p, hook.bad(p, .Bad_Escape, Detail.Bad_Escape)
				}
				p += step
				continue
			}
		}
		if ch < 0x20 || ch == 0x7F {
			when DOUBLE {
				if ch == '\t' {
					p += 1
					continue
				}
			}
			if ch == '\n' || ch == '\r' {
				return {}, {}, p, hook.bad(p, .Bad_Char, Detail.Line_End_In_String)
			}
			return {}, {}, p, hook.bad(p, .Bad_Char, Detail.Control_Char)
		}
		// ch >= 0x80
		is_ascii = false
		next_p, uv := config.step_utf8_verdict(base, end_ptr, p, 0, false, nil, Detail.Cut_Utf8, Detail.Invalid_Utf8, false)
		if uv != 0 {
			return {}, {}, p, uv
		}
		p = next_p
	}
	if close_pos < 0 {
		return {}, {}, n, hook.bad(n, .Truncated, Detail.Open_String)
	}

	line_end, ic, tv := scan_line_tail(src, close_pos + 1, .After_Value, VALIDATE)
	if tv != 0 {
		return {}, {}, line_end, tv
	}
	inline_c = ic

	when VALIDATE {
		_ = has_escape
		return {}, {}, config.step_eol(src, line_end), 0
	} else {
		sp := tape.SPELLING_QUOTED | tape.text_style_bits(.Double if DOUBLE else .Single)
		when DOUBLE {
			if has_escape {
				sp |= tape.SPELLING_DECODE
			} else if is_ascii {
				sp |= tape.SPELLING_ASCII
			}
		} else {
			_ = has_escape
			if is_ascii {
				sp |= tape.SPELLING_ASCII
			}
		}
		tok = tape.Token{
			lo       = u64(body_lo),
			n        = u32(close_pos - body_lo),
			kind     = .String,
			role     = .Value,
			spelling = sp,
		}
		return tok, inline_c, config.step_eol(src, line_end), 0
	}
}

@(private = "file", cold)
scan_unquoted_value_slow :: #force_no_inline proc "contextless" (src: []u8, val_lo, start_p: int, preceded_by_ws: bool, $VALIDATE: bool) -> (tok: tape.Token, inline_c: Comment, next_pos: int, verdict: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	base := raw_data(src)
	end_ptr := base[n:]
	cur_line_start := val_lo
	seg_start := val_lo
	p := start_p
	continued := false
	has_prior := false
	is_ascii := true
	clean_plain := true
	val_hi := val_lo
	when VALIDATE {
		_ = val_hi
	}
	line_end := val_lo
	hit_comment := false
	seg_prec_ws := preceded_by_ws

	for {
		for p < n {
			when VALIDATE {
				if !UNQUOTED_STOP[src[p]] {
					p += config.clean_prefix_simd(src[p:n], &UNQUOTED_STOP, unquoted_hits16, unquoted_hits8)
				}
			} else {
				if !UNQUOTED_BUILD_STOP[src[p]] {
					p += config.clean_prefix_simd(src[p:n], &UNQUOTED_BUILD_STOP, unquoted_build_hits16, unquoted_build_hits8)
				}
			}
			if p >= n {
				break
			}
			ch := src[p]
			if ch == '\n' || ch == '\r' {
				break
			}
			if ch == ';' || ch == '#' {
				after_ws := config.is_hws(src[p - 1]) if p > seg_start else seg_prec_ws
				has_content := has_prior || p > seg_start
				is_comment := false
				if ch == ';' {
					is_comment = after_ws || (!has_prior && p == seg_start)
				} else {
					next_is_ws_or_eol := p + 1 >= n || config.is_hws(src[p + 1]) || src[p + 1] == '\n' || src[p + 1] == '\r'
					is_comment = after_ws && (has_content || next_is_ws_or_eol)
				}
				if is_comment {
					cend, bad_at, trunc, _, cok := config.scan_comment_line(src, p, false)
					if !cok {
						return {}, {}, bad_at, hook.bad(bad_at, .Truncated if trunc else .Bad_Char, Detail.Cut_Utf8 if trunc else Detail.Invalid_Utf8)
					}
					when !VALIDATE {
						inline_c = Comment{lo = u32(p), n = u32(cend - p)}
						val_hi = config.trim_right_hws(src, cur_line_start, p)
					}
					line_end = cend
					hit_comment = true
					break
				}
				clean_plain = false
				p += 1
				continue
			}
			when !VALIDATE {
				if ch == '"' || ch == '\'' || ch == '\\' {
					clean_plain = false
					p += 1
					continue
				}
			}
			if ch < 0x20 || ch == 0x7F {
				when !VALIDATE {
					if ch == '\t' {
						clean_plain = false
						p += 1
						continue
					}
				}
				return {}, {}, p, hook.bad(p, .Bad_Char, Detail.Control_Char)
			}
			// ch >= 0x80
			is_ascii = false
			next_p, uv := config.step_utf8_verdict(base, end_ptr, p, 0, false, nil, Detail.Cut_Utf8, Detail.Invalid_Utf8, false)
			if uv != 0 {
				return {}, {}, p, uv
			}
			p = next_p
		}

		if hit_comment {
			break
		}

		// Line ended at EOL or EOF without inline comment.
		// Check for `\` line continuation immediately before `\n` or `\r`.
		if p < n && (src[p] == '\n' || src[p] == '\r') && p > seg_start && src[p - 1] == '\\' {
			continued = true
			has_prior = has_prior || (p - 1 > seg_start)
			next_line_start := config.step_eol(src, p)
			cur_line_start = next_line_start
			seg_start = config.skip_hws(src, next_line_start, n)
			seg_prec_ws = seg_start > next_line_start
			p = seg_start
			continue
		}

		when !VALIDATE {
			val_hi = config.trim_right_hws(src, cur_line_start, p)
		}
		line_end = p
		break
	}

	next_pos = config.step_eol(src, line_end)

	when VALIDATE {
		return {}, {}, next_pos, 0
	} else {
		if continued {
			// Multi-line continuation value: decoded on demand by `Format.decode`.
			raw_hi := max(val_hi, val_lo)
			tok = tape.Token{
				lo       = u64(val_lo),
				n        = u32(raw_hi - val_lo),
				kind     = .String,
				role     = .Value,
				spelling = tape.SPELLING_DECODE | tape.text_style_bits(.Plain),
			}
			return tok, inline_c, next_pos, 0
		}

		if val_hi <= val_lo {
			// Empty unquoted value -> `.String` of length 0.
			tok = tape.Token{
				lo       = u64(val_lo),
				n        = 0,
				kind     = .String,
				role     = .Value,
				spelling = tape.SPELLING_ASCII | tape.text_style_bits(.Plain),
			}
			return tok, inline_c, next_pos, 0
		}

		val_bytes := src[val_lo:val_hi]
		tok = infer_ini_scalar(val_bytes, u64(val_lo), is_ascii, clean_plain)
		return tok, inline_c, next_pos, 0
	}
}

// Infers lossless canonical INI scalars: `true` -> `.True`, `false` -> `.False`,
// canonical JSON integer/float (excluding `-0`) -> `.Number`, everything else -> `.String` (style `.Plain`).
@(private = "file")
infer_ini_scalar :: #force_inline proc "contextless" (b: []u8, lo: u64, is_ascii, clean_plain: bool) -> tape.Token #no_bounds_check {
	n := u32(len(b))
	c0 := b[0]
	if c0 == 't' && n == 4 && string(b) == "true" {
		return {lo = lo, n = 4, kind = .True, role = .Value}
	}
	if c0 == 'f' && n == 5 && string(b) == "false" {
		return {lo = lo, n = 5, kind = .False, role = .Value}
	}
	if c0 == '-' || (c0 >= '0' && c0 <= '9') {
		if !(n == 2 && c0 == '-' && b[1] == '0') {
			if sp, ok := tape.scan_json_number(b, true); ok {
				return {lo = lo, n = n, kind = .Number, role = .Value, spelling = sp}
			}
		}
	}
	sp := tape.text_style_bits(.Plain)
	if is_ascii {
		sp |= tape.SPELLING_ASCII
	}
	if clean_plain {
		sp |= SPELLING_CLEAN_PLAIN
	}
	return {
		lo       = lo,
		n        = n,
		kind     = .String,
		role     = .Value,
		spelling = sp,
	}
}

// Computes the effective end of a raw continuation span after stripping trailing horizontal whitespace
// and any trailing `\<eol>` continuation chains (e.g. `foo \\\n  # comment` -> `"foo"`).
@(private)
continuation_trimmed_end :: proc "contextless" (raw: []u8) -> int #no_bounds_check {
	e := len(raw)
	for e > 0 {
		for e > 0 && config.is_hws(raw[e - 1]) {
			e -= 1
		}
		if e >= 2 && raw[e - 1] == '\n' {
			if e >= 3 && raw[e - 2] == '\r' && raw[e - 3] == '\\' {
				e -= 3
				continue
			}
			if raw[e - 2] == '\\' {
				e -= 2
				continue
			}
		} else if e >= 2 && raw[e - 1] == '\r' && raw[e - 2] == '\\' {
			e -= 2
			continue
		}
		break
	}
	return e
}

// Decodes an unquoted `\` line-continuation value into `buf` without allocating.
@(private)
decode_continuation_into :: proc "contextless" (raw: []u8, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	trimmed := raw[:continuation_trimmed_end(raw)]
	pos, w := 0, 0
	for {
		piece, more := next_continuation_piece(trimmed, &pos)
		if !more {
			break
		}
		if len(piece) > len(buf) - w {
			return "", false
		}
		intrinsics.mem_copy_non_overlapping(&buf[w], raw_data(piece), len(piece))
		w += len(piece)
	}
	return string(buf[:w]), true
}

@(private = "file")
direct_root_lookup :: #force_inline proc "contextless" (
	src: []u8,
	dst: [^]tape.Node,
	slots: []u64,
	small: ^[HASH_THRESHOLD]u64,
	root_n: u32,
	name: []u8,
	hash: u32,
) -> (kind: Root_Kind, found: bool) #no_bounds_check {
	if len(slots) == 0 {
		for i in 0 ..< root_n {
			packed := small[i]
			if u32(packed >> 32) == hash && token_eq_bytes(src, dst[u32((packed & 0xFFFF_FFFF) >> 1)], name) {
				return Root_Kind(packed & 1), true
			}
		}
		return .Global, false
	}
	mask := u32(len(slots) - 1)
	slot := hash & mask
	for {
		packed := slots[slot]
		if packed == 0 {
			return .Global, false
		}
		if u32(packed >> 32) == hash && token_eq_bytes(src, dst[u32((packed & 0xFFFF_FFFF) >> 1)], name) {
			return Root_Kind(packed & 1), true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
direct_root_insert :: proc(
	slots: ^[]u64,
	small: ^[HASH_THRESHOLD]u64,
	root_n: ^u32,
	hash: u32,
	key_node: u32,
	kind: Root_Kind,
	allocator: runtime.Allocator,
) -> bool #no_bounds_check {
	packed := (u64(hash) << 32) | (u64(key_node) << 1) | u64(kind)
	if len(slots^) == 0 {
		if int(root_n^) < HASH_THRESHOLD {
			small[root_n^] = packed
			root_n^ += 1
			return true
		}
		ns, err := make([]u64, HASH_THRESHOLD * 2, allocator)
		if err != nil || len(ns) < HASH_THRESHOLD * 2 {
			delete(ns, allocator)
			return false
		}
		mask := u32(len(ns) - 1)
		for i in 0 ..< root_n^ {
			old := small[i]
			s := u32(old >> 32) & mask
			for ns[s] != 0 {
				s = (s + 1) & mask
			}
			ns[s] = old
		}
		slots^ = ns
	} else if int(root_n^ + 1) * 2 >= len(slots^) {
		new_size := len(slots^) * 2
		if new_size <= 0 || new_size > max(int) / 16 {
			return false
		}
		ns, err := make([]u64, new_size, allocator)
		if err != nil || len(ns) < new_size {
			delete(ns, allocator)
			return false
		}
		mask := u32(new_size - 1)
		for old in slots^ {
			if old == 0 {
				continue
			}
			s := u32(old >> 32) & mask
			for ns[s] != 0 {
				s = (s + 1) & mask
			}
			ns[s] = old
		}
		delete(slots^, allocator)
		slots^ = ns
	}
	mask := u32(len(slots^) - 1)
	s := hash & mask
	for slots^[s] != 0 {
		s = (s + 1) & mask
	}
	slots^[s] = packed
	root_n^ += 1
	return true
}

@(private = "file")
direct_push_count :: #force_inline proc(
	h: ^build.Builder,
	open: u32,
	count: u32,
) -> bool #no_bounds_check {
	if len(h.counts) >= cap(h.counts) {
		return false
	}
	rc := (^runtime.Raw_Dynamic_Array)(&h.counts)
	cn := rc.len
	([^]tape.Child_Count)(rc.data)[cn] = {tape.Node_Index(open), count}
	rc.len = cn + 1
	return true
}

// Single-pass direct-to-tape builder for comment-free, non-reopened INI documents.
// Writes `tape.Node` entries directly into `h.doc.nodes`, avoiding `Ini_Tree` entry/section scratch
// allocations and the second copy pass. Returns `fallback = true` on comments or reopened sections
// so the caller falls back cleanly to `Ini_Tree`.
@(private)
parse_ini_direct :: proc(
	h: ^build.Builder,
	hs: ^hook.Regs,
	src: []u8,
	opts: Options,
	tree_alloc: runtime.Allocator,
	$CHECK_BLOOM: bool,
) -> (verdict: hook.Walk_Result, maybe_dups: bool, fallback: bool) #no_bounds_check {
	n := len(src)
	pos := spell.bom_length(src)
	max_depth := tape.read_depth(opts)
	steps_left := tape.read_steps(opts)
	steps_left -= 1
	if steps_left == 0 {
		return hook.walk_result(u64(pos), hook.WALK_STEPS), false, false
	}
	for pos < n {
		p0 := config.skip_hws(src, pos, n)
		if p0 >= n {
			break
		}
		if src[p0] == '\n' || src[p0] == '\r' {
			pos = config.step_eol(src, p0)
			continue
		}
		if src[p0] == '#' || src[p0] == ';' {
			return 0, false, true
		}
		break
	}

	init_cap := min(max(16, n / 10 + 16), 1 << 20)
	s := build.builder_room(h, hs^, init_cap)
	if h.err != nil || len(h.doc.nodes) < 1 {
		return hook.walk_result(u64(pos), hook.WALK_NO_MEMORY), false, false
	}
	dst := raw_data(h.doc.nodes)
	cap_nodes := len(h.doc.nodes)

	dst[0] = tape.Node{lo = 0, kind = .Object, role = .Value}
	di := 1

	root_small: [HASH_THRESHOLD]u64 = ---
	root_slots: []u64
	if n >= 256 {
		cap_sections := clamp(n / SECTION_BYTES, 8, MAX_PRESIZE_SECTIONS)
		if cap_sections >= HASH_THRESHOLD {
			slot_cap := 64
			for slot_cap < cap_sections * 2 && slot_cap < MAX_PRESIZE_SECTIONS * 2 {
				slot_cap *= 2
			}
			if slots, serr := make([]u64, slot_cap, tree_alloc); serr == nil && len(slots) == slot_cap {
				root_slots = slots
			} else {
				delete(slots, tree_alloc)
			}
		}
	}
	defer delete(root_slots, tree_alloc)
	root_n := u32(0)

	root_count := u32(0)
	cur_sec_node := u32(0)
	cur_sec_count := u32(0)
	cur_sec_bloom := u64(0)
	when !CHECK_BLOOM {
		_ = cur_sec_bloom
	}

	base := raw_data(src)
	end_ptr := base[n:]

	for pos < n {
		p := pos
		if intrinsics.expect(KEY_LEAD_STOP[src[p]], false) {
			p = config.skip_hws(src, p, n)
			if p >= n {
				break
			}
			c := src[p]
			if c == '\n' || c == '\r' {
				pos = config.step_eol(src, p)
				continue
			}
			if c == '#' || c == ';' {
				return 0, false, true
			}
			if c == '[' {
				sec_open := p
				p += 1
				name_lo := p
				is_ascii := true
				close_pos := -1
				for p < n {
					for p < n && !SEC_STOP[src[p]] {
						p += 1
					}
					if p >= n {
						return hook.bad(n, .Truncated, Detail.Open_Section), false, false
					}
					ch := src[p]
					if ch == ']' {
						close_pos = p
						break
					}
					if ch == '\n' || ch == '\r' {
						return hook.bad(p, .Bad_Char, Detail.Open_Section), false, false
					}
					if ch < 0x20 || ch == 0x7F {
						if ch == '\t' {
							p += 1
							continue
						}
						return hook.bad(p, .Bad_Char, Detail.Control_Char), false, false
					}
					is_ascii = false
					next_p, uv := config.step_utf8_verdict(base, end_ptr, p, 0, false, nil, Detail.Cut_Utf8, Detail.Invalid_Utf8, false)
					if uv != 0 {
						return uv, false, false
					}
					p = next_p
				}
				if close_pos < 0 {
					return hook.bad(n, .Truncated, Detail.Open_Section), false, false
				}
				trimmed_lo := config.skip_hws(src, name_lo, close_pos)
				trimmed_hi := config.trim_right_hws(src, trimmed_lo, close_pos)
				if trimmed_hi <= trimmed_lo {
					return hook.bad(close_pos, .Bad_Char, Detail.Empty_Section), false, false
				}
				after := config.skip_hws(src, close_pos + 1, n)
				if after < n && src[after] != '\n' && src[after] != '\r' {
					if src[after] == '#' || src[after] == ';' {
						return 0, false, true
					}
					return hook.bad(after, .Bad_Char, Detail.After_Section), false, false
				}
				pos = config.step_eol(src, after)

				sec_name := src[trimmed_lo:trimmed_hi]
				sec_hash := tape.text_hash(sec_name, opts.seed)
				if ex_kind, found := direct_root_lookup(src, dst, root_slots, &root_small, root_n, sec_name, sec_hash); found {
					if ex_kind == .Global {
						return hook.bad(sec_open, .Duplicate_Key, Detail.Duplicate_Key), false, false
					}
					return 0, false, true
				}

				if max_depth < 2 {
					return hook.walk_result(u64(sec_open), hook.WALK_TOO_DEEP), false, false
				}
				steps_left -= 1
				if steps_left == 0 {
					return hook.walk_result(u64(sec_open), hook.WALK_STEPS), false, false
				}

				if cur_sec_node != 0 {
					dst[cur_sec_node].n = 1 + 2 * cur_sec_count
					dst[cur_sec_node].spelling = u16(min(cur_sec_count, u32(tape.MAX_CHILDREN)))
					if cur_sec_count >= u32(tape.MAX_CHILDREN) {
						if !direct_push_count(h, cur_sec_node, cur_sec_count) {
							return 0, false, true
						}
					}
				}

				if intrinsics.expect(di + 2 > cap_nodes, false) {
					s.a = u64(uintptr(dst[di:]))
					s = build.builder_room(h, s, max(cap_nodes * 2, di + 64))
					if h.err != nil || len(h.doc.nodes) < di + 2 {
						return hook.walk_result(u64(sec_open), hook.WALK_NO_MEMORY), false, false
					}
					dst = raw_data(h.doc.nodes)
					cap_nodes = len(h.doc.nodes)
				}

				key_idx := u32(di)
				dst[di] = tape.Node{
					lo       = u64(trimmed_lo),
					n        = u32(trimmed_hi - trimmed_lo),
					kind     = .String,
					role     = .Key,
					spelling = tape.SPELLING_ASCII if is_ascii else 0,
				}
				dst[di + 1] = tape.Node{
					lo   = u64(sec_open),
					kind = .Object,
					role = .Value,
				}
				if !direct_root_insert(&root_slots, &root_small, &root_n, sec_hash, key_idx, .Section, tree_alloc) {
					return hook.walk_result(u64(sec_open), hook.WALK_NO_MEMORY), false, false
				}
				cur_sec_node = u32(di + 1)
				cur_sec_count = 0
				when CHECK_BLOOM {
					cur_sec_bloom = 0
				}
				di += 2
				root_count += 1
				continue
			}
			if c < 0x20 || c == 0x7F {
				return hook.bad(p, .Bad_Char, Detail.Control_Char), false, false
			}
		}

		key_lo := p
		key_ascii := true
		sep_pos := -1
		for p < n {
			for p < n && !KEY_STOP[src[p]] {
				p += 1
			}
			if p >= n {
				return hook.bad(n, .Truncated, Detail.Expected_Separator), false, false
			}
			ch := src[p]
			if ch == '=' || ch == ':' {
				sep_pos = p
				break
			}
			if ch == '\n' || ch == '\r' {
				return hook.bad(p, .Bad_Char, Detail.Expected_Separator), false, false
			}
			if ch < 0x20 || ch == 0x7F {
				if ch == '\t' {
					p += 1
					continue
				}
				return hook.bad(p, .Bad_Char, Detail.Control_Char), false, false
			}
			key_ascii = false
			next_p, uv := config.step_utf8_verdict(base, end_ptr, p, 0, false, nil, Detail.Cut_Utf8, Detail.Invalid_Utf8, false)
			if uv != 0 {
				return uv, false, false
			}
			p = next_p
		}
		if sep_pos < 0 {
			return hook.bad(n, .Truncated, Detail.Expected_Separator), false, false
		}
		key_hi := config.trim_right_hws(src, key_lo, sep_pos)
		if key_hi <= key_lo {
			return hook.bad(sep_pos, .Bad_Char, Detail.Empty_Key), false, false
		}

		val_lo := config.skip_hws(src, sep_pos + 1, n)
		val_tok: tape.Token
		p_val := val_lo
		stop_lim := min(val_lo + 32, n)
		for p_val < stop_lim && !UNQUOTED_BUILD_STOP[src[p_val]] {
			p_val += 1
		}
		if intrinsics.expect(p_val == stop_lim && p_val < n, false) {
			p_val += config.clean_prefix_simd(src[p_val:n], &UNQUOTED_BUILD_STOP, unquoted_build_hits16, unquoted_build_hits8)
		}
		if intrinsics.expect(p_val >= n || src[p_val] == '\n' || src[p_val] == '\r', true) {
			val_hi := config.trim_right_hws(src, val_lo, p_val)
			pos = p_val + 1 if (p_val < n && src[p_val] == '\n') else config.step_eol(src, p_val)
			if intrinsics.expect(val_hi > val_lo, true) {
				val_tok = infer_ini_scalar(src[val_lo:val_hi], u64(val_lo), true, true)
			} else {
				val_tok = {
					lo       = u64(val_lo),
					n        = 0,
					kind     = .String,
					role     = .Value,
					spelling = tape.SPELLING_ASCII | tape.text_style_bits(.Plain),
				}
			}
		} else {
			ic: Comment
			next_pos: int
			v: hook.Walk_Result
			if p_val == val_lo && (src[val_lo] == '"' || src[val_lo] == '\'') {
				if src[val_lo] == '"' {
					val_tok, ic, next_pos, v = scan_quoted(src, val_lo, true, false)
				} else {
					val_tok, ic, next_pos, v = scan_quoted(src, val_lo, false, false)
				}
			} else {
				val_tok, ic, next_pos, v = scan_unquoted_value_slow(src, val_lo, p_val, val_lo > sep_pos + 1, false)
			}
			if v != 0 {
				return v, false, false
			}
			if ic.n != 0 {
				return 0, false, true
			}
			pos = next_pos
		}

		if intrinsics.expect(di + 2 > cap_nodes, false) {
			s.a = u64(uintptr(dst[di:]))
			s = build.builder_room(h, s, max(cap_nodes * 2, di + 64))
			if h.err != nil || len(h.doc.nodes) < di + 2 {
				return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY), false, false
			}
			dst = raw_data(h.doc.nodes)
			cap_nodes = len(h.doc.nodes)
		}

		key_tok := tape.Node{
			lo       = u64(key_lo),
			n        = u32(key_hi - key_lo),
			kind     = .String,
			role     = .Key,
			spelling = tape.SPELLING_ASCII if key_ascii else 0,
		}
		if intrinsics.expect(cur_sec_node != 0, true) {
			when CHECK_BLOOM {
				if !maybe_dups {
					key_bytes := src[key_lo:key_hi]
					kh := tape.text_hash(key_bytes, opts.seed)
					bits := (u64(1) << (kh & 63)) | (u64(1) << ((kh >> 6) & 63))
					if cur_sec_bloom & bits == bits {
						if cur_sec_count <= 24 {
							for k := int(cur_sec_node) + 1; k < di; k += 2 {
								if token_eq_bytes(src, dst[k], key_bytes) {
									maybe_dups = true
									break
								}
							}
						} else {
							maybe_dups = true
						}
					} else {
						cur_sec_bloom |= bits
					}
				}
			}
			dst[di] = key_tok
			dst[di + 1] = val_tok
			di += 2
			cur_sec_count += 1
		} else {
			key_bytes := src[key_lo:key_hi]
			kh := tape.text_hash(key_bytes, opts.seed)
			if ex_kind, found := direct_root_lookup(src, dst, root_slots, &root_small, root_n, key_bytes, kh); found {
				if ex_kind == .Section {
					return hook.bad(key_lo, .Duplicate_Key, Detail.Duplicate_Key), false, false
				}
				when CHECK_BLOOM {
					maybe_dups = true
				}
			} else {
				if !direct_root_insert(&root_slots, &root_small, &root_n, kh, u32(di), .Global, tree_alloc) {
					return hook.walk_result(u64(key_lo), hook.WALK_NO_MEMORY), false, false
				}
			}
			dst[di] = key_tok
			dst[di + 1] = val_tok
			di += 2
			root_count += 1
		}
	}

	if cur_sec_node != 0 {
		dst[cur_sec_node].n = 1 + 2 * cur_sec_count
		dst[cur_sec_node].spelling = u16(min(cur_sec_count, u32(tape.MAX_CHILDREN)))
		if cur_sec_count >= u32(tape.MAX_CHILDREN) {
			if !direct_push_count(h, cur_sec_node, cur_sec_count) {
				return 0, false, true
			}
		}
	}
	dst[0].n = u32(di)
	dst[0].spelling = u16(min(root_count, u32(tape.MAX_CHILDREN)))
	if root_count >= u32(tape.MAX_CHILDREN) {
		if !direct_push_count(h, u32(tape.ROOT), root_count) {
			return 0, false, true
		}
	}
	s.a = u64(uintptr(dst[di:]))
	hs^ = s
	return 0, maybe_dups, false
}
