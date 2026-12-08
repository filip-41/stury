// Stream/dump field table finalization and lazy format-specific encoded fast-key slab builder.
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:slice"
import "core:sync"
import "stury:lib/core/hook"

// Whether `name` is a clean printable ASCII wire key (1..=252 bytes) safe to copy verbatim
// into format-agnostic wire key emitters (CBOR, MessagePack).
@(private = "file")
clean_wire_key :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || len(name) > 252 { return false }
	for c in transmute([]u8)name {
		if c < 0x20 || c >= 0x7f { return false }
	}
	return true
}

@(private = "file", rodata)
EMPTY_ENCODED_KEYS := [16]u8{}

// Lazily populates `p.encoded_keys_ptr` and `si.encoded_fields` into `p.arena` on first use by a format
// providing `encode` (e.g. JSON `"name":`), thread-safely under `p.encoded_keys_mu`.
// Invariant: only one `.Encoded` key encoding (JSON) uses this slab per `Type_Plan`.
@(private, cold)
build_encoded_keys :: #force_no_inline proc(p: ^Type_Plan, encode: Key_Encoder) -> [^]u8 {
	sync.mutex_guard(&p.encoded_keys_mu)
	if ptr := intrinsics.atomic_load_explicit(&p.encoded_keys_ptr, .Acquire); ptr != nil {
		return ptr
	}
	if p.encoded_keys_bad || encode == nil || !p.arena_ready {
		p.encoded_keys_bad = true
		return nil
	}
	arena := mem.dynamic_arena_allocator(&p.arena)
	total_fields := 0
	for &si in p.structs { total_fields += len(si.dump_fields) }
	est := len(p.wire_keys) + total_fields * 4 + 16
	ekeys, eerr := make([dynamic]u8, 0, est, arena)
	ok := eerr == nil
	if ok {
		for &si in p.structs {
			efs, ferr := make([]Dump_Field, len(si.dump_fields), arena)
			if ferr != nil { ok = false; break }
			copy(efs, si.dump_fields)
			for &df in efs {
				if df.kind == .Invalid { break }
				df.key_off, df.key_size = 0, 0
				if len(ekeys) > int(max(u16)) { continue }
				off := len(ekeys)
				sz, kerr := encode(&ekeys, si.fields[df.field_idx].name)
				if kerr != nil { ok = false; break }
				if sz > 0 {
					df.key_off, df.key_size = u16(off), sz
				} else {
					resize(&ekeys, off)
				}
			}
			if !ok { break }
			si.encoded_fields = efs
		}
	}
	if ok && len(ekeys) > 0 {
		pad: [16]u8
		if _, perr := append(&ekeys, ..pad[:]); perr != nil { ok = false }
	}
	if !ok {
		for &si in p.structs { si.encoded_fields = nil }
		p.encoded_keys_bad = true
		return nil
	}
	ptr := raw_data(ekeys) if len(ekeys) > 0 else raw_data(EMPTY_ENCODED_KEYS[:])
	intrinsics.atomic_store_explicit(&p.encoded_keys_ptr, ptr, .Release)
	return ptr
}

@(private)
finalize_stream_plan :: proc(p: ^Type_Plan, arena, scratch: runtime.Allocator) -> runtime.Allocator_Error {
	p.can_stream = true
	elem_buf := make([dynamic]Stream_Field, 0, 16, scratch) or_return
	wkeys := make([dynamic]u8, 0, 256, scratch) or_return

	for &tn in p.nodes {
		if tn.kind == .Union || tn.kind == .Value || tn.kind == .Custom || tn.kind == .Bit_Set || tn.kind == .Raw || tn.has_unique { p.can_stream = false }
		if len(tn.named_validators) > 0 { p.has_named_validators, p.has_validators, p.can_stream = true, true, false }
		if tn.child >= 0 {
			ctn := &p.nodes[tn.child]; tn.elem_field_idx = i32(len(elem_buf))
			append(&elem_buf, Stream_Field{expected = {word = NO_KEY}, node = tn.child, rule_idx = ctn.rule_idx, struct_idx = ctn.struct_idx, flags = {.Is_Elem}, kind = ctn.kind}) or_return
		}
	}

	for &si in p.structs {
		if si.capture_idx >= 0 { p.can_stream = false; p.has_capture = true }
		if len(si.validators) > 0 { p.has_validators = true }
		sfs := make([]Stream_Field, len(si.fields) + 1, arena) or_return
		dump_count := 0
		for &f in si.fields {
			if .Write_Only not_in f.flags { dump_count += 1 }
		}
		dfs := make([]Dump_Field, dump_count + 1, arena) or_return
		di := 0
		for &f, fi in si.fields {
			ftn := &p.nodes[f.node]
			if (.Has_Before in f.flags) || (.Has_Unique in f.flags) { p.can_stream = false }
			if .Has_After in f.flags { p.has_validators = true }
			if len(f.named_validators) > 0 { p.has_named_validators = true }
			if .Secret in f.flags { p.has_secrets = true }

			sf := Stream_Field{expected = {word = NO_KEY}, node = f.node, rule_idx = f.rule_idx if f.rule_idx > 0 else ftn.rule_idx, offset = u32(f.offset), struct_idx = ftn.struct_idx, field_idx = u16(fi), flags = f.flags, kind = ftn.kind}
			if .Nonzero_Default in f.flags { if fi < 64 { si.def_mask0 |= u64(1) << uint(fi) } else { si.has_def_hi = true } }
			if .Required in f.flags { if fi < 64 { si.req_mask0 |= u64(1) << uint(fi) } else { si.has_req_hi = true } }
			if .Read_Only not_in f.flags { sf.expected = hook.expected_key(f.name) }
			if .Has_After not_in f.flags && leaf_node(p, f.node) != nil { sf.flags += {.Plain_Leaf} }
			sfs[fi] = sf

			if .Write_Only not_in f.flags {
				dflags: Dump_Field_Flags
				if .Omit_Empty in f.flags { dflags += {.Omit_Empty}; si.has_dump_omit, p.has_dump_omit = true, true }
				if .Omit_Unset in f.flags { dflags += {.Omit_Unset}; si.has_dump_omit, p.has_dump_omit = true, true }
				if .Optional in f.flags   { dflags += {.Optional};   si.has_optional, p.has_optional = true, true }
				if .Secret in f.flags     { dflags += {.Secret};     si.has_secret = true }
				if .Read_Only in f.flags  { dflags += {.Read_Only} }

				koff, ksize := u16(0), u8(0)
				if clean_wire_key(f.name) && len(wkeys) <= int(max(u16)) {
					off := len(wkeys)
					non_zero_resize(&wkeys, off + len(f.name)) or_return
					copy(wkeys[off:], f.name)
					koff, ksize = u16(off), u8(len(f.name))
				}
				dfs[di] = Dump_Field{
					offset    = u32(f.offset),
					node      = f.node,
					field_idx = u16(fi),
					key_off   = koff,
					kind      = ftn.kind,
					key_size  = ksize,
					flags     = dflags,
				}
				di += 1
			}
		}
		sfs[len(si.fields)] = {expected = {word = NO_KEY}, node = -1, struct_idx = -1, kind = .Invalid}
		si.stream_fields = sfs
		dfs[di] = {node = -1, kind = .Invalid}
		si.dump_fields = dfs
	}

	if len(wkeys) > 0 {
		pad: [16]u8
		append(&wkeys, ..pad[:]) or_return
		p.wire_keys = slice.clone(wkeys[:], arena) or_return
	}
	if len(elem_buf) > 0 { append(&elem_buf, Stream_Field{expected = {word = NO_KEY}, node = -1, struct_idx = -1, kind = .Invalid}) or_return }
	p.elem_fields = slice.clone(elem_buf[:], arena) or_return
	rtn := &p.nodes[p.root]
	p.root_field = {expected = {word = NO_KEY}, node = p.root, rule_idx = rtn.rule_idx, struct_idx = rtn.struct_idx, flags = {.Is_Root}, kind = rtn.kind}
	return nil
}
