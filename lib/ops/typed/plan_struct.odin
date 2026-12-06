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

// Appends the members of struct `v` at `base` to `out`, flattening plain `using` structs unless skipped with `"-"`.
@(private = "file")
gather_members :: proc(b: ^Builder, v: ^runtime.Type_Info_Struct, base: uintptr, out: ^[dynamic]Member) {
	for i in 0 ..< int(v.field_count) {
		name, tag, type, offset := v.names[i], v.tags[i], v.types[i], base + v.offsets[i]
		if inner, ok := using_embedded_struct(v, i); ok {
			if is_skip_tag(b.tag, tag) {
				continue
			}
			gather_members(b, inner, offset, out)
			if b.err != nil {
				return
			}
			continue
		}
		if name == "_" {
			continue
		}
		t, ok := member_tag(b, name, tag)
		if !ok {
			if b.err == nil {
				b.err = tape.Bad_Option{name}
			}
			return
		}
		if t.skip {
			continue
		}
		member := Member{name = t.name, field = name, type = type, offset = offset, lo = t.lo, required = t.required, omit_empty = t.omit_empty, omit_unset = t.omit_unset, spelled = t.spelled}
		if !b_push(b, out, member) {
			return
		}
	}
}

@(private = "file")
Member_Tag :: struct {
	name:       string,
	lo:         int,
	spelled:    bool, // `name` is `Builder.strings[lo:][:len(name)]`
	skip:       bool,
	required:   bool,
	omit_empty: bool,
	omit_unset: bool,
}

// Reads the tag of member `name`: the value under the plan's tag key, or else under `stury`, is `name,flag,flag`, or `-`
// to leave the member out. An empty name keeps the member's own, renamed by `Plan_Options.rename`. In the name a
// backslash makes the byte after it literal. The flags are `required`, and `omitempty` and `omitunset`, which only a
// write reads. False for any other flag (or OOM, with `b.err` set).
@(private = "file")
member_tag :: proc(b: ^Builder, name, tag: string) -> (t: Member_Tag, ok: bool) {
	info, pok := tag_parse(tag, b.tag)
	if !pok {
		return {}, false
	}
	if info.skip {
		return {skip = true}, true
	}
	if len(info.head) > 0 {
		if !info.escaped {
			t.name = info.head
		} else {
			t.lo, t.spelled = len(b.strings), true
			for k := 0; k < len(info.head); k += 1 {
				if info.head[k] == '\\' && k + 1 < len(info.head) {
					k += 1
				}
				if !b_push(b, &b.strings, info.head[k]) {
					return {}, false
				}
			}
			t.name = string(b.strings[t.lo:])
		}
	} else if b.options.rename != .None {
		t.lo, t.spelled = len(b.strings), true
		if err := rename_member(&b.strings, name, b.options.rename); err != nil {
			b.err = err
			return {}, false
		}
		t.name = string(b.strings[t.lo:])
	} else {
		t.name = name
	}
	t.required, t.omit_empty, t.omit_unset = info.required, info.omit_empty, info.omit_unset
	return t, true
}

// Validates member uniqueness, builds struct hash tables and expected keys, pre-encodes keys through
// `b.options.keys`, appends solo pairs for out-of-order key matching, shrinks buffers into `p`, and resolves block
// indices into record pointers.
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
			at := tape.text_hash(transmute([]u8)name) & (m.slots_n - 1)
			for table[at] != 0 {
				if b.meta[b.records[block + int(table[at]) - 1].meta].name == name {
					return tape.Bad_Option{mm.field}
				}
				at = (at + 1) & (m.slots_n - 1)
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
