package typed

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Struct-block compilation (`fill_struct`, `gather_members`, `member_tag`) and final plan assembly
// (`plan_finish`, `preencode_keys`).

// A member of a struct as its block reads it: its key, its Odin name, its type and its offset in the outermost struct.
@(private = "file")
Member :: struct {
	name:       string,
	field:      string,
	type:       ^runtime.Type_Info,
	offset:     uintptr,
	lo:         int,
	required:   bool,
	omit_empty: bool,
	omit_unset: bool,
	spelled:    bool, // `name` is a span of `Builder.strings`, which `plan_finish` places
}

// Fills record `at` to read a struct. Each struct type has one block, whose `End` record's meta holds what a read of
// the struct needs: its member count, its last `required` member and its member table. A record of a struct still
// being filled, as a struct that holds itself through a pointer or a list, takes its kind in `plan_finish`.
@(private)
fill_struct :: proc(b: ^Builder, at: int, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Struct) {
	b.records[at].kind = .Struct
	if block, made := find_block(b, ti.id); made {
		b.records[at].first = (^Record)(uintptr(block))
		return
	}
	members, merr := make([dynamic]Member, 0, int(v.field_count), b.allocator)
	if merr != nil {
		b.err = merr
		return
	}
	defer delete(members)
	gather_members(b, v, 0, &members)
	if b.err != nil {
		return
	}
	block := plan_block(b, len(members), ti.id)
	if b.err != nil {
		return
	}
	b.records[at].first = (^Record)(uintptr(block))
	if !b_push(b, &b.ends, Struct_End{block, block + len(members)}) {
		return
	}
	end := &b.meta[b.records[block + len(members)].meta]
	n := 4
	for n < 2 * len(members) {
		n *= 2
	}
	end.type, end.count, end.slots, end.slots_n = ti.id, u32(len(members)), u32(len(b.slots)), u32(n)
	if err := resize(&b.slots, len(b.slots) + n); err != nil || len(b.slots) < int(end.slots) + n {
		b.err = err if err != nil else .Out_Of_Memory
		return
	}
	for &member, i in members {
		r := block + i
		m := &b.meta[b.records[r].meta]
		m.field = member.field
		if member.required {
			m.flags += {.Must}
			b.meta[b.records[block + len(members)].meta].required = u32(i + 1)
		}
		if member.omit_empty {
			m.flags += {.Omit_Empty}
		}
		if member.omit_unset {
			m.flags += {.Omit_Unset}
		}
		if member.offset > uintptr(max(u32)) {
			b.err = tape.Bad_Option{member.field}
			return
		}
		b.records[r].offset = u32(member.offset)
		if member.spelled {
			if !b_push(b, &b.spelled, Spelled{int(b.records[r].meta), member.lo, len(member.name)}) {
				return
			}
		} else {
			m.name = member.name
		}
		fill(b, r, member.type, member.field)
		if b.err != nil {
			return
		}
	}
}

// Walks the non-skipped members of struct `v` at `base`, recursively flattening plain `using` structs
// unless skipped with `"-"`. Stops immediately on the first non-zero error returned by `on_member`.
struct_each_member :: proc(
	v: ^runtime.Type_Info_Struct,
	tag_key: string,
	base: uintptr,
	ctx: ^$C,
	$on_member: proc(ctx: ^C, name: string, type: ^runtime.Type_Info, offset: uintptr, info: Tag_Info, tag_ok: bool) -> $E,
) -> E {
	zero: E
	for i in 0 ..< int(v.field_count) {
		name, tag, type, offset := v.names[i], v.tags[i], v.types[i], base + v.offsets[i]
		if inner, ok := using_embedded_struct(v, i); ok {
			if info, pok := tag_parse(tag, tag_key); pok && info.skip {
				continue
			}
			if err := struct_each_member(inner, tag_key, offset, ctx, on_member); err != zero {
				return err
			}
			continue
		}
		if name == "_" {
			continue
		}
		info, tag_ok := tag_parse(tag, tag_key)
		if tag_ok && info.skip {
			continue
		}
		if err := on_member(ctx, name, type, offset, info, tag_ok); err != zero {
			return err
		}
	}
	return zero
}

// Appends the members of struct `v` at `base` to `out`, flattening plain `using` structs unless skipped with `"-"`.
@(private = "file")
gather_members :: proc(b: ^Builder, v: ^runtime.Type_Info_Struct, base: uintptr, out: ^[dynamic]Member) {
	Ctx :: struct {
		b:   ^Builder,
		out: ^[dynamic]Member,
	}
	ctx := Ctx{b = b, out = out}
	_ = struct_each_member(v, b.tag, base, &ctx, proc(c: ^Ctx, name: string, type: ^runtime.Type_Info, offset: uintptr, info: Tag_Info, tag_ok: bool) -> bool {
		if !tag_ok {
			if c.b.err == nil {
				c.b.err = tape.Bad_Option{name}
			}
			return true
		}
		member, ok := member_from_tag(c.b, name, type, offset, info)
		if !ok {
			return true
		}
		return !b_push(c.b, c.out, member)
	})
}

// Builds a `Member` from a pre-parsed non-skipped `Tag_Info`. Returns false on OOM (with `b.err` set).
@(private = "file")
member_from_tag :: proc(b: ^Builder, name: string, type: ^runtime.Type_Info, offset: uintptr, info: Tag_Info) -> (m: Member, ok: bool) {
	m.field, m.type, m.offset = name, type, offset
	if len(info.head) > 0 {
		if !info.escaped {
			m.name = info.head
		} else {
			m.lo, m.spelled = len(b.strings), true
			if rerr := resize(&b.strings, m.lo + len(info.head)); rerr != nil {
				b.err = rerr
				return {}, false
			}
			n := tag_unescape(b.strings[m.lo:], info.head)
			_ = resize(&b.strings, m.lo + n)
			m.name = string(b.strings[m.lo:])
		}
	} else if b.options.rename != .None {
		m.lo, m.spelled = len(b.strings), true
		if err := rename_member(&b.strings, name, b.options.rename); err != nil {
			b.err = err
			return {}, false
		}
		m.name = string(b.strings[m.lo:])
	} else {
		m.name = name
	}
	m.required, m.omit_empty, m.omit_unset = info.required, info.omit_empty, info.omit_unset
	return m, true
}

// Validates member uniqueness, builds struct hash tables and expected keys, pre-encodes keys through
// `b.options.keys`, appends solo pairs for out-of-order key matching, shrinks buffers into `p`, and resolves block
// indices into record pointers.
// Returns the linear-probing table slot matching `name` or the first empty slot (`empty`), over `tape.text_hash`.
// `len(slots)` must be a power of two.
slot_probe :: #force_inline proc "contextless" (
	slots: []$S, name: string, empty: S, ctx: $C,
	$key_of: proc "contextless" (ctx: C, slot_val: S) -> string,
) -> (slot: u32, found: bool) #no_bounds_check {
	mask := u32(len(slots) - 1)
	at := tape.text_hash(transmute([]u8)name) & mask
	for {
		cur := slots[at]
		if cur == empty { return at, false }
		if key_of(ctx, cur) == name { return at, true }
		at = (at + 1) & mask
	}
}

@(private)
plan_finish :: proc(b: ^Builder, p: ^Plan) -> tape.Error {
	for s in b.spelled {
		b.meta[s.at].name = string(b.strings[s.lo:][:s.n])
	}
	for se in b.ends {
		block, end := se.block, se.end
		m := &b.meta[b.records[end].meta]
		table := b.slots[m.slots:][:m.slots_n]
		len_mask := u64(0)
		unspelled := false
		has_omit := false
		for k in 0 ..< int(m.count) {
			member := &b.records[block + k]
			mm := &b.meta[member.meta]
			name := mm.name
			member.expected = hook.expected_key(name)
			len_mask |= u64(1) << min(u64(len(name)), 63)
			unspelled = unspelled || member.word == NO_KEY
			if mm.flags & {.Omit_Empty, .Omit_Unset} != {} {
				has_omit = true
			}
			Probe_Ctx :: struct { b: ^Builder, block: int }
			at, dup := slot_probe(table, name, u32(0), Probe_Ctx{b, block}, proc "contextless" (c: Probe_Ctx, v: u32) -> string {
				return c.b.meta[c.b.records[c.block + int(v) - 1].meta].name
			})
			if dup {
				return tape.Bad_Option{mm.field}
			}
			table[at] = u32(k + 1)
		}
		m.len_mask = len_mask
		if unspelled {
			m.flags += {.Unspelled}
		}
		if has_omit {
			m.flags += {.Has_Omit}
		}
	}
	if b.options.keys != nil {
		if err := preencode_keys(b); err != nil {
			return err
		}
	}
	solo_add := 0
	for se in b.ends {
		solo_add += int(b.meta[b.records[se.end].meta].count) * 2
	}
	if solo_add > 0 {
		want := len(b.records) + solo_add
		if rerr := reserve(&b.records, want); rerr != nil || cap(b.records) < want {
			return rerr if rerr != nil else .Out_Of_Memory
		}
	}
	for se in b.ends {
		block, end := se.block, se.end
		for k in 0 ..< int(b.meta[b.records[end].meta].count) {
			b.meta[b.records[block + k].meta].solo = u32(len(b.records) + 1)
			if added, err := append(&b.records, b.records[block + k], Record{word = NO_KEY, meta = b.records[end].meta}); err != nil || added < 2 {
				return err if err != nil else .Out_Of_Memory
			}
		}
	}
	shrink(&b.records)
	shrink(&b.meta)
	shrink(&b.slots)
	shrink(&b.arms)
	shrink(&b.strings)
	p.records, p.meta, p.slots, p.arms, p.strings = b.records[:], b.meta[:], b.slots[:], b.arms[:], b.strings[:]
	for s in b.spelled {
		p.meta[s.at].name = string(p.strings[s.lo:][:s.n])
	}
	for &r in p.records {
		if r.kind == .Struct {
			end := p.meta[p.records[find_end(b, int(uintptr(r.first)))].meta]
			m := &p.meta[r.meta]
			m.count, m.required, m.slots, m.slots_n, m.len_mask = end.count, end.required, end.slots, end.slots_n, end.len_mask
			if .Unspelled in end.flags {
				m.flags += {.Unspelled}
			}
			if .Has_Omit in end.flags {
				m.flags += {.Has_Omit}
			}
			r.kind = .Required if end.required > 0 else .Struct
		}
		if r.first != nil {
			r.first = &p.records[int(uintptr(r.first))]
		}
	}
	return nil
}

// Spells the non-omittable struct member keys that `b.options.keys` takes into `b.strings` for fast marshaling,
// reserving upfront so `b.strings` does not move while `b.spelled` spans are read from it.
@(private = "file")
preencode_keys :: proc(b: ^Builder) -> runtime.Allocator_Error {
	encode := b.options.keys
	extra := 0
	for se in b.ends {
		block, end := se.block, se.end
		count := int(b.meta[b.records[end].meta].count)
		for k in 0 ..< count {
			member := &b.records[block + k]
			if b.meta[member.meta].flags & {.Omit_Empty, .Omit_Unset} == {} {
				size := encode(b.meta[member.meta].name, nil)
				member.key_size = u8(size) if size > 0 && size <= int(max(u8)) else 0
				extra += int(member.key_size)
			}
		}
	}
	if extra == 0 {
		return nil
	}
	want := len(b.strings) + extra + 16
	if err := reserve(&b.strings, want); err != nil || cap(b.strings) < want {
		return err if err != nil else .Out_Of_Memory
	}
	for s in b.spelled {
		b.meta[s.at].name = string(b.strings[s.lo:][:s.n])
	}
	any_key := false
	for se in b.ends {
		block, end := se.block, se.end
		count := int(b.meta[b.records[end].meta].count)
		for k in 0 ..< count {
			member := &b.records[block + k]
			m := &b.meta[member.meta]
			size := int(member.key_size)
			if size == 0 {
				continue
			}
			if len(b.strings) > int(max(u16)) {
				member.key_size = 0
				continue
			}
			off := len(b.strings)
			resize(&b.strings, off + size) or_return
			encode(m.name, b.strings[off:][:size])
			member.key_off = u16(off)
			any_key = true
		}
	}
	if any_key {
		pad: [16]u8
		append(&b.strings, ..pad[:]) or_return
	}
	return nil
}
