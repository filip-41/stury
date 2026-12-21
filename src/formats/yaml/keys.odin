package yaml

import "base:runtime"
import "stury:lib/core/tape"

// Open mapping key table used during `.Yaml_Merge` (`<<` merge keys) to deduplicate host vs merged member keys using
// `tape.same_keys` and `key_hash`.

@(private)
Key_Table :: struct {
	frames: [dynamic]Key_Frame,
	keys:   [dynamic]Key_Entry,
	heads:  [dynamic]u32,
	seed:   u64,
}

@(private)
Key_Frame :: struct {
	first:   u32,
	runs_lo: u32,
}

@(private = "file")
Key_Entry :: struct {
	tok:  tape.Token,
	hash: u32,
	next: u32,
}

@(private)
NO_KEY :: max(u32)

@(private = "file")
KEY_SLOTS :: 64

@(private)
keys_init :: proc "contextless" (k: ^Key_Table, a: runtime.Allocator, seed: u64 = 0) {
	k.frames.allocator = a
	k.keys.allocator = a
	k.heads.allocator = a
	k.seed = seed
}

@(private)
keys_destroy :: proc(k: ^Key_Table) {
	delete(k.frames)
	delete(k.keys)
	delete(k.heads)
}

@(private)
keys_reset :: proc(k: ^Key_Table) {
	clear(&k.frames)
	clear(&k.keys)
	clear(&k.heads)
}

@(private)
keys_open :: proc(k: ^Key_Table, runs_lo: u32) -> bool {
	n, err := append(&k.frames, Key_Frame{first = u32(len(k.keys)), runs_lo = runs_lo})
	return err == nil && n == 1
}

@(private)
keys_close :: proc(k: ^Key_Table) {
	f := pop(&k.frames)
	if int(f.first) == len(k.keys) {
		return
	}
	mask := u32(len(k.heads) - 1)
	#reverse for entry in k.keys[f.first:] {
		k.heads[entry.hash & mask] = entry.next
	}
	resize(&k.keys, int(f.first))
}

@(private = "file")
keys_grow :: proc(k: ^Key_Table) -> bool {
	n := max(KEY_SLOTS, 2 * len(k.heads))
	alloc := k.heads.allocator
	heads, err := make([dynamic]u32, n, alloc)
	if err != nil || len(heads) < n {
		delete(heads)
		return false
	}
	delete(k.heads)
	k.heads = heads
	for &h in k.heads {
		h = NO_KEY
	}
	mask := u32(len(k.heads) - 1)
	for &entry, i in k.keys {
		entry.next = k.heads[entry.hash & mask]
		k.heads[entry.hash & mask] = u32(i)
	}
	return true
}

// Enters key `t` into the innermost mapping table, returning `(hit, ok)` where `hit == NO_KEY` if newly inserted,
// or the matched entry index in `k.keys` if already present.
@(private)
key_enter :: proc(k: ^Key_Table, t: tape.Token, src: []u8) -> (hit: u32, ok: bool) {
	f := k.frames[len(k.frames) - 1]
	if t.kind > .Plain {
		return NO_KEY, true
	}
	if 2 * (len(k.keys) + 2) > len(k.heads) {
		if !keys_grow(k) {
			return NO_KEY, false
		}
	}
	h := key_hash(src, t, k.seed)
	mask := u32(len(k.heads) - 1)
	for i := k.heads[h & mask]; i != NO_KEY && i >= f.first; i = k.keys[i].next {
		e := k.keys[i]
		if e.hash == h && tape.same_keys(&FORMATS[.Yaml_Merge], src, e.tok, src, t) {
			return i, true
		}
	}
	slot := h & mask
	idx := u32(len(k.keys))
	entry := Key_Entry{tok = t, hash = h, next = k.heads[slot]}
	if n, err := append(&k.keys, entry); err != nil || n != 1 {
		return NO_KEY, false
	}
	k.heads[slot] = idx
	return NO_KEY, true
}
