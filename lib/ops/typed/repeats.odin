package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"

// Target rollback and value release: frees read-owned allocations and restores pre-read target bytes on `.Last` key
// repeats and on parallel-read aborts (`undo_target` and `.Direct` worker cleanup).

// Resets record `rec`'s value at `dest` before a repeat reads it again or when rolling back an aborted parallel read:
// frees what this read put in it and restores the target's pre-read bytes (or zeroes when made by this read). `held`
// says the bytes at `dest` may be the target's or a block it held. False when scratch memory for a deep worklist is
// refused.
@(private, cold)
reset :: #force_no_inline proc "contextless" (h: ^Reader, rec: ^Record, dest: uintptr, held: bool) -> bool {
	ok := true
	was := held_bytes(h, dest) if held else 0
	if .Frees in h.plan.meta[rec.meta].flags {
		ok = release(h, rec, dest, was) == nil
	}
	size := type_info_of(h.plan.meta[rec.meta].type).size
	if was != 0 {
		intrinsics.mem_copy_non_overlapping(rawptr(dest), rawptr(was), size)
	} else {
		intrinsics.mem_zero(rawptr(dest), size)
	}
	return ok
}

// Where the bytes at `at` were as the target held them: in `before` for the target's own, in a `Held` for a pointee it
// held, 0 when the read made them.
@(private = "file")
held_bytes :: proc "contextless" (h: ^Reader, at: uintptr) -> uintptr {
	if k := at - h.target; k < uintptr(len(h.before)) {
		return uintptr(raw_data(h.before)) + k
	}
	for b in h.held {
		if k := at - b.at; k < uintptr(len(b.bytes)) {
			return uintptr(raw_data(b.bytes)) + k
		}
	}
	return 0
}

// Finds the `Held` entry at `at` matching `is_map`. A `^map[K]V` can hold both a pointee (`info == nil`) and a map
// (`info != nil`) entry at the same `at` address, so `is_map` disambiguates them.
@(private = "file")
held_of :: proc "contextless" (h: ^Reader, at: uintptr, is_map: bool) -> ^Held {
	for &b in h.held {
		if b.at == at && (b.info != nil) == is_map {
			return &b
		}
	}
	return nil
}

// Keeps the `size` bytes of the pointee at `p` the target held, once, before the read goes into it. False when memory is
// refused.
@(private, cold)
hold_pointee :: proc "contextless" (h: ^Reader, p: uintptr, size: int) -> bool {
	context = h.ctx
	if held_of(h, p, false) != nil {
		return true
	}
	bytes, err := runtime.mem_alloc_non_zeroed(size, 1, h.scratch)
	if hook.took(err, raw_data(bytes), size) != nil || len(bytes) < size {
		if raw_data(bytes) != nil {
			runtime.mem_free_with_size(raw_data(bytes), len(bytes), h.scratch)
		}
		return false
	}
	if size > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(bytes), rawptr(p), size)
	}
	if _, err = append(&h.held, Held{at = p, bytes = bytes}); err != nil {
		runtime.mem_free_with_size(raw_data(bytes), size, h.scratch)
		return false
	}
	return true
}

// Keeps a copy of the entries of the map at `at` the target held, once, before the read goes into it, so a repeat tells
// the target's entries from the read's. False when memory is refused.
@(private, cold)
hold_map :: proc "contextless" (h: ^Reader, at: uintptr, info: ^runtime.Map_Info) -> bool {
	context = h.ctx
	if held_of(h, at, true) != nil {
		return true
	}
	raw := (^runtime.Raw_Map)(at)^
	entries: runtime.Raw_Map
	if raw.len > 0 {
		err: runtime.Allocator_Error
		entries, err = runtime.map_alloc_dynamic(info, runtime.map_log2_cap(raw), h.scratch)
		if err != nil {
			return false
		}
		runtime.map_rehash_dynamic(raw, &entries, info)
		entries.len = raw.len
	}
	if _, err := append(&h.held, Held{at = at, entries = entries, info = info}); err != nil {
		if runtime.map_data(entries) != 0 {
			_ = runtime.map_free_dynamic(entries, info)
		}
		return false
	}
	return true
}

@(private, cold)
held_free :: proc "contextless" (h: ^Reader) {
	context = h.ctx
	for b in h.held {
		if b.info == nil {
			runtime.mem_free_with_size(raw_data(b.bytes), len(b.bytes), h.scratch)
		} else if runtime.map_data(b.entries) != 0 {
			_ = runtime.map_free_dynamic(b.entries, b.info)
		}
	}
	delete(h.held)
}

// Takes out of the target-held map `rec` at `at` what this read put in it: added entries are erased in place before
// releasing their values, and pre-existing entries are always restored from `entries` even if `release_into` hits OOM.
@(private = "file", cold)
held_map_reset :: proc(h: ^Reader, st: ^Release_Stack, rec: ^Record, at: uintptr, entries: ^runtime.Raw_Map) -> runtime.Allocator_Error {
	m := &h.plan.meta[rec.meta]
	info := m.map_info
	raw := (^runtime.Raw_Map)(at)
	value := element_of(rec)
	frees := .Frees in h.plan.meta[value.meta].flags
	ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw^, info)
	seed := runtime.map_seed(entries^)
	first_err: runtime.Allocator_Error
	for i in 0 ..< uintptr(runtime.map_cap(raw^)) {
		if !runtime.map_hash_is_valid(hs[i]) {
			continue
		}
		k, v := runtime.map_cell_index_dynamic(ks, info.ks, i), runtime.map_cell_index_dynamic(vs, info.vs, i)
		if was := runtime.__dynamic_map_get(entries, info, info.key_hasher(rawptr(k), seed), rawptr(k)); was != nil {
			if frees {
				if rerr := release_into(h, st, value, v, uintptr(was)); rerr != nil && first_err == nil {
					first_err = rerr
				}
			}
			intrinsics.mem_copy_non_overlapping(rawptr(v), was, int(info.vs.size_of_type))
			continue
		}
		// Erase before releasing so an OOM mid-release never leaves freed pointers live in `raw`.
		// `map_erase_dynamic` only updates `hs[i]` and `raw.len`; `k` and `v` stay valid in place.
		_, _, erased := runtime.map_erase_dynamic(raw, info, k)
		if erased && m.key_kind == .String {
			release_text(h, k)
		}
		if frees {
			if rerr := release_into(h, st, value, v, 0); rerr != nil && first_err == nil {
				first_err = rerr
			}
		}
	}
	return first_err
}

// A step of `release`: a value to free what it holds, a block or a map's cells to free, or a pointee to set back.
@(private = "file")
Release :: struct {
	rec:  ^Record,
	at:   uintptr,
	was:  uintptr, // the value's bytes as the target held them, 0 for a value the read made
	size: int, // a block's, or the bytes `Back` copies
	step: Release_Step,
}

@(private = "file")
Release_Step :: enum u8 {
	Value,
	Block,
	Cells,
	Back, // copies the bytes at `was` to `at`
}

@(private = "file")
RELEASE_INLINE :: 16

@(private = "file")
Release_Stack :: struct {
	inline: [RELEASE_INLINE]Release,
	data:   [^]Release,
	len:    int,
	cap:    int,
}

@(private = "file")
release_push :: #force_inline proc(st: ^Release_Stack, r: Release, alloc: runtime.Allocator) -> runtime.Allocator_Error #no_bounds_check {
	if st.len == st.cap {
		hook.grow_stack(&st.data, &st.cap, RELEASE_INLINE, alloc) or_return
	}
	st.data[st.len] = r
	st.len += 1
	return nil
}

// Frees what the read allocated in value `rec` at `at`, which held the bytes at `was` before the read, or which the read
// made when `was` is 0: in a value the target held only what differs from its bytes, as a string or list the read
// stored, is the read's. Fails when scratch memory for a deep worklist is refused.
@(private, cold)
release :: proc "contextless" (h: ^Reader, rec: ^Record, at, was: uintptr) -> runtime.Allocator_Error {
	if rec.kind == .String || rec.kind == .Raw {
		if text := (^runtime.Raw_String)(at)^; text.len != 0 && (was == 0 || runtime.memory_compare(rawptr(at), rawptr(was), size_of(string)) != 0) {
			free_block(h, text.data, text.len)
		}
		return nil
	}
	context = h.ctx
	st: Release_Stack
	st.data = raw_data(st.inline[:])
	st.cap = RELEASE_INLINE
	defer hook.free_stack(st.data, st.cap, RELEASE_INLINE, h.scratch)
	return release_into(h, &st, rec, at, was)
}

@(private = "file", cold)
release_into :: proc(h: ^Reader, st: ^Release_Stack, rec: ^Record, at, was: uintptr) -> runtime.Allocator_Error {
	base := st.len
	release_push(st, Release{rec = rec, at = at, was = was}, h.scratch) or_return
	for st.len > base {
		st.len -= 1
		r := st.data[st.len]
		switch r.step {
		case .Block:
			free_block(h, rawptr(r.at), r.size)
		case .Cells:
			raw := (^runtime.Raw_Map)(r.at)^
			raw.allocator = h.allocator
			_ = runtime.map_free_dynamic(raw, h.plan.meta[r.rec.meta].map_info)
		case .Back:
			intrinsics.mem_copy_non_overlapping(rawptr(r.at), rawptr(r.was), r.size)
		case .Value:
			if err := release_value(h, st, r); err != nil {
				// Drain queued `.Back` steps (zero allocations) so caller-held pointees never keep dangling pointers.
				for st.len > base {
					st.len -= 1
					rem := st.data[st.len]
					if rem.step == .Back {
						intrinsics.mem_copy_non_overlapping(rawptr(rem.at), rawptr(rem.was), rem.size)
					}
				}
				return err
			}
		}
	}
	return nil
}

// LIFO push invariant: `.Block`, `.Cells`, and `.Back` steps must be pushed before any child `.Value` steps so
// children release before their backing buffer is freed or overwritten.
@(private = "file")
release_value :: proc(h: ^Reader, st: ^Release_Stack, r: Release) -> runtime.Allocator_Error {
	rec, at, was := r.rec, r.at, r.was
	m := &h.plan.meta[rec.meta]
	same :: proc "contextless" (at, was: uintptr, n: int) -> bool {
		return was != 0 && runtime.memory_compare(rawptr(at), rawptr(was), n) == 0
	}
	#partial switch rec.kind {
	case .String, .Raw:
		if text := (^runtime.Raw_String)(at)^; text.len != 0 && !same(at, was, size_of(string)) {
			free_block(h, text.data, text.len)
		}
	case .Slice, .Dynamic:
		list := (^runtime.Raw_Slice)(at)
		if list.data == nil || same(at, was, size_of(rawptr)) {
			return nil
		}
		// `Raw_Slice` does not store `grow_list`'s doubled capacity, so `.Slice` passes `size = 0` to `mem_free_with_size`
		// (leaving `Memory_Budget.held` uncredited for replaced slices rather than mismatching a size-checking allocator).
		room := (^runtime.Raw_Dynamic_Array)(at).cap if rec.kind == .Dynamic else 0
		release_push(st, Release{at = uintptr(list.data), size = room * int(m.size), step = .Block}, h.scratch) or_return
		elem := element_of(rec)
		if .Frees in h.plan.meta[elem.meta].flags {
			for i in 0 ..< list.len {
				release_push(st, Release{rec = elem, at = uintptr(list.data) + uintptr(i * int(m.size))}, h.scratch) or_return
			}
		}
	case .Map:
		raw := (^runtime.Raw_Map)(at)^
		if runtime.map_data(raw) == 0 {
			return nil
		}
		if b := held_of(h, at, true); b != nil {
			// A map the target held keeps its blocks and the target's entries, and the header it has now, as an insert
			// may have moved its cells.
			err := held_map_reset(h, st, rec, at, &b.entries)
			if was != 0 {
				(^runtime.Raw_Map)(was)^ = (^runtime.Raw_Map)(at)^
			}
			return err
		}
		if was != 0 && runtime.map_data((^runtime.Raw_Map)(was)^) == runtime.map_data(raw) {
			return nil
		}
		release_push(st, Release{rec = rec, at = at, step = .Cells}, h.scratch) or_return
		value := element_of(rec)
		ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(raw, m.map_info)
		// Push child `.Value` steps before freeing string keys so an OOM mid-push never leaves freed keys in the map.
		if .Frees in h.plan.meta[value.meta].flags {
			for i in 0 ..< uintptr(runtime.map_cap(raw)) {
				if runtime.map_hash_is_valid(hs[i]) {
					release_push(st, Release{rec = value, at = runtime.map_cell_index_dynamic(vs, m.map_info.vs, i)}, h.scratch) or_return
				}
			}
		}
		if m.key_kind == .String {
			for i in 0 ..< uintptr(runtime.map_cap(raw)) {
				if runtime.map_hash_is_valid(hs[i]) {
					release_text(h, runtime.map_cell_index_dynamic(ks, m.map_info.ks, i))
				}
			}
		}
	case .Ptr:
		p := (^rawptr)(at)^
		if p == nil {
			return nil
		}
		elem := element_of(rec)
		elem_frees := .Frees in h.plan.meta[elem.meta].flags
		if was != 0 && (^rawptr)(was)^ == p {
			// A pointee the target held is set back once what the read put in it is freed.
			if b := held_of(h, uintptr(p), false); b != nil {
				release_push(st, Release{at = uintptr(p), was = uintptr(raw_data(b.bytes)), size = len(b.bytes), step = .Back}, h.scratch) or_return
				if elem_frees {
					release_push(st, Release{rec = elem, at = uintptr(p), was = uintptr(raw_data(b.bytes))}, h.scratch) or_return
				}
			}
			return nil
		}
		release_push(st, Release{at = uintptr(p), size = max(int(m.size), 1), step = .Block}, h.scratch) or_return
		if elem_frees {
			release_push(st, Release{rec = elem, at = uintptr(p)}, h.scratch) or_return
		}
	case .Struct, .Required:
		members := ([^]Record)(rec.first)[:m.count]
		for &member in members {
			if .Frees in h.plan.meta[member.meta].flags {
				release_push(st, Release{rec = &member, at = at + uintptr(member.offset), was = was + uintptr(member.offset) if was != 0 else 0}, h.scratch) or_return
			}
		}
	case .Array:
		elem := element_of(rec)
		if .Frees in h.plan.meta[elem.meta].flags {
			for i in 0 ..< uintptr(m.count) {
				k := i * uintptr(m.size)
				release_push(st, Release{rec = elem, at = at + k, was = was + k if was != 0 else 0}, h.scratch) or_return
			}
		}
	case .Maybe:
		if !maybe_is_nil(m, at) {
			elem := element_of(rec)
			if .Frees in h.plan.meta[elem.meta].flags {
				// An element the target did not hold was zeroed when the read gave it its tag.
				held := was != 0 && !maybe_is_nil(m, was)
				release_push(st, Release{rec = elem, at = at, was = was if held else 0}, h.scratch) or_return
			}
		}
	case .Union:
		if arm := union_active_arm(h.plan, m, at); arm != nil {
			arm_rec := &h.plan.records[arm.first - 1]
			if .Frees in h.plan.meta[arm_rec.meta].flags {
				// An arm the target did not hold was zeroed when the read picked it.
				held := was != 0 && read_size(was + uintptr(m.tag), int(m.tag_size)) == u64(arm.tag)
				release_push(st, Release{rec = arm_rec, at = at, was = was if held else 0}, h.scratch) or_return
			}
		}
	}
	return nil
}

// Frees block `p` of `n` bytes, which the read allocated unless it lies in the text, as a borrowed span does.
@(private = "file")
free_block :: proc "contextless" (h: ^Reader, p: rawptr, n: int) {
	context = h.ctx
	if p != nil && uintptr(p) - uintptr(h.base) >= uintptr(h.len) {
		runtime.mem_free_with_size(p, n, h.allocator)
	}
}

// Frees a non-borrowed string at `dest` and zeroes `dest^`.
@(private)
release_text :: proc "contextless" (h: ^Reader, dest: uintptr) {
	text := (^runtime.Raw_String)(dest)^
	if text.len != 0 {
		free_block(h, text.data, text.len)
	}
	(^runtime.Raw_String)(dest)^ = {}
}
