// Model dumping: iteratively marshals an Odin value respecting model tags, roles, defaults,
// carriers, tagged union discriminators, and omit options into a `tape.Document`, `write.Token_Tape`,
// or any format's `write` / `write_to`. Backed by `mem.Dynamic_Arena`.
package model

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"

// `exclude_unset` acts on structs that carry a `Fields_Set`. `exclude_defaults` omits an optional field equal to its
// registered default, and an optional field with no registered default is equal to its zero value, so `count: int`
// tagged optional is omitted at 0. `check` validates the value first, which walks it twice. `redact_paths` are JSON
// pointers.
Dump_Opts :: struct {
	exclude_unset, exclude_none, exclude_defaults, check, redact: bool,
	redact_mask:  string,
	redact_paths: []string,
}

@(private)
exclude_any :: #force_inline proc "contextless" (opts: Dump_Opts) -> bool {
	return opts.exclude_none || opts.exclude_unset || opts.exclude_defaults
}

@(private)
plan_needs_omit :: #force_inline proc "contextless" (plan: ^Type_Plan, opts: Dump_Opts) -> bool {
	return plan.has_dump_omit || (plan.has_optional && exclude_any(opts))
}

@(require_results)
dump_document :: proc(m: ^Model($T), v: ^T, opts := Dump_Opts{}, sink: ^Sink = nil, allocator := context.allocator) -> (doc: tape.Document, err: Error) {
	if m == nil || v == nil || len(m.plan.nodes) == 0 { return {}, Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	tt: write.Token_Tape
	write.token_tape_start(&tt, false, 0, allocator) or_return
	if derr := dump_tokens_raw(&m.plan, m.judging, rawptr(v), &tt, opts, sink, allocator); derr != nil {
		write.token_tape_drop(&tt)
		return {}, derr
	}
	view, rerr := write.token_tape_release(&tt)
	if rerr != nil {
		write.token_tape_drop(&tt)
		return {}, rerr
	}
	return view, nil
}

@(private = "file", cold, require_results)
dump_tokens_raw_checked :: #force_no_inline proc(plan: ^Type_Plan, judging: ^Applied, v: rawptr, tt: ^write.Token_Tape, opts: Dump_Opts, sink: ^Sink, allocator, scr: runtime.Allocator, need_omit: bool) -> Error {
	omit_state := Dump_Omit{plan = plan, opts = opts, scratch = scr}
	defer dump_omit_destroy(&omit_state)
	omit_hook := Omit_Hook{fn = dump_field_omitted, ctx = &omit_state}
	if opts.check {
		cerr := dump_check_run(plan, judging, v, opts, sink, allocator, scr, &omit_hook)
		if omit_state.oom { return runtime.Allocator_Error.Out_Of_Memory }
		if cerr != nil { return cerr }
	}
	eerr := emit_node(plan, tt, plan.root, v, &omit_hook if need_omit else nil, sink, allocator, scr, false, opts.redact, opts.redact_mask, opts.redact_paths)
	if omit_state.oom { return runtime.Allocator_Error.Out_Of_Memory }
	return eerr
}

@(private, require_results)
dump_tokens_raw :: proc(plan: ^Type_Plan, judging: ^Applied, v: rawptr, tt: ^write.Token_Tape, opts: Dump_Opts, sink: ^Sink, allocator: runtime.Allocator) -> Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator, block_size = 16 * 1024); defer mem.dynamic_arena_destroy(&arena)
	room: [SCRATCH_ROOM]u8 = ---; spill: hook.Spill_Arena = ---
	hook.spill_arena_init(&spill, room[:], mem.dynamic_arena_allocator(&arena))
	scr := hook.spill_allocator(&spill)
	need_omit := plan_needs_omit(plan, opts)
	if !need_omit && !opts.check {
		return emit_node(plan, tt, plan.root, v, nil, sink, allocator, scr, false, opts.redact, opts.redact_mask, opts.redact_paths)
	}
	return dump_tokens_raw_checked(plan, judging, v, tt, opts, sink, allocator, scr, need_omit)
}

@(private, require_results)
dump_check_run :: proc(plan: ^Type_Plan, judging: ^Applied, v: rawptr, opts: Dump_Opts, sink: ^Sink, allocator, scr: runtime.Allocator, omit_hook: ^Omit_Hook = nil) -> Error {
	if omit_hook != nil {
		return dump_check_with_omit(plan, judging, v, sink, omit_hook, allocator, scr)
	}
	omit_state := Dump_Omit{plan = plan, opts = opts, scratch = scr}
	defer dump_omit_destroy(&omit_state)
	hook := Omit_Hook{fn = dump_field_omitted, ctx = &omit_state}
	cerr := dump_check_with_omit(plan, judging, v, sink, &hook, allocator, scr)
	if omit_state.oom { return runtime.Allocator_Error.Out_Of_Memory }
	return cerr
}

@(private)
Dump_Omit :: struct { plan: ^Type_Plan, opts: Dump_Opts, scratch: runtime.Allocator, defaults: mem.Dynamic_Arena, defaults_ready, oom: bool, made: map[rawptr]rawptr, zero: rawptr, zero_size, zero_align: int }

@(private)
dump_omit_destroy :: proc(o: ^Dump_Omit) {
	if o.defaults_ready { mem.dynamic_arena_destroy(&o.defaults); o.defaults_ready = false }
}

@(private)
field_omitted_non_default :: #force_inline proc(
	plan: ^Type_Plan, si: ^Struct_Info, fi: int, fflags: $F, ftn: ^Type_Node, struct_ptr, field_ptr: rawptr, opts: Dump_Opts,
) -> (omitted, check_default: bool) {
	if fflags & {.Omit_Unset, .Omit_Empty, .Optional} == {} { return false, false }
	if .Omit_Unset in fflags && holds_null_value(plan, ftn, field_ptr) { return true, false }
	if .Omit_Empty in fflags && is_empty_value(plan, ftn, field_ptr) { return true, false }
	// Omit_Unset and Omit_Empty apply to any field, the rest only to optional ones.
	if .Optional not_in fflags { return false, false }
	if opts.exclude_none && holds_null_value(plan, ftn, field_ptr) { return true, false }
	if opts.exclude_unset && si.has_fields_set && .Read_Only not_in fflags && !fields_set_has((^Fields_Set)(uintptr(struct_ptr) + si.fields_set_offset)^, fi) { return true, false }
	return false, opts.exclude_defaults
}

@(private)
dump_field_omitted :: proc(ctx: rawptr, si: ^Struct_Info, fi: int, struct_ptr: rawptr) -> bool {
	o := (^Dump_Omit)(ctx); f := &si.fields[fi]; field_ptr := rawptr(uintptr(struct_ptr) + f.offset); ftn := &o.plan.nodes[f.node]
	omitted, check_default := field_omitted_non_default(o.plan, si, fi, f.flags, ftn, struct_ptr, field_ptr, o.opts)
	return omitted || (check_default && dump_field_equals_default(o, f, ftn, field_ptr))
}

@(private)
dump_field_equals_default :: proc(o: ^Dump_Omit, f: ^Field_Info, ftn: ^Type_Node, field_ptr: rawptr) -> bool {
	def_ptr := default_value_for(o, f, ftn)
	if def_ptr == nil { return false }
	#partial switch ftn.kind {
	case .String, .Email: return (^string)(field_ptr)^ == (^string)(def_ptr)^
	case .F32:            return (^f32)(field_ptr)^ == (^f32)(def_ptr)^
	case .F64:            return (^f64)(field_ptr)^ == (^f64)(def_ptr)^
	}
	if plain(ftn.ti, true) { return mem.compare_ptrs(field_ptr, def_ptr, ftn.size) == 0 }
	same, err := values(.Equal, field_ptr, def_ptr, ftn.ti, {}, mem.dynamic_arena_allocator(&o.defaults))
	if err != nil { o.oom = true; return false }
	return same
}

@(private = "file")
default_value_for :: proc(o: ^Dump_Omit, f: ^Field_Info, ftn: ^Type_Node) -> rawptr {
	if !o.defaults_ready {
		mem.dynamic_arena_init(&o.defaults, o.scratch, o.scratch, block_size = 1024)
		o.defaults_ready = true
	}
	memory := mem.dynamic_arena_allocator(&o.defaults)
	if .Nonzero_Default not_in f.flags {
		need_align := max(ftn.align, 16)
		if o.zero == nil || o.zero_size < ftn.size || o.zero_align < need_align {
			sz := max(ftn.size, 64); z, err := mem.alloc(sz, need_align, memory); if err != nil { o.oom = true; return nil }
			o.zero, o.zero_size, o.zero_align = z, sz, need_align
		}
		return o.zero
	}
	if cached, found := o.made[rawptr(f)]; found { return cached }
	if o.made.allocator.procedure == nil { o.made.allocator = memory }
	held, err := mem.alloc(max(ftn.size, 1), ftn.align, memory)
	if err != nil || f.make_default(held, f.default_data, memory) != nil { o.oom = true; return nil }
	_, _ = map_insert(&o.made, rawptr(f), held)
	return held
}

@(private = "file", cold)
holds_null_value_deep :: #force_no_inline proc(plan: ^Type_Plan, tn: ^Type_Node, ptr: rawptr) -> bool {
	tn, ptr := tn, ptr
	for _ in 0 ..< tape.DEFAULT_DEPTH - 1 {
		#partial switch tn.kind {
		case .Maybe:
			if !maybe_is_set(tn, ptr) { return true }
			tn = &plan.nodes[tn.child]
		case .Ptr:
			inner := (^rawptr)(ptr)^
			if inner == nil { return true }
			ptr = inner
			tn = &plan.nodes[tn.child]
		case .Cstring:     return (^cstring)(ptr)^ == nil
		case .Number_Text: return (^Number_Text)(ptr)^.text == ""
		case .Union:       u := &plan.unions[tn.union_idx]; return !u.no_nil && read_union_tag(ptr, u.tag_offset, u.tag_size) == 0
		case .Value:       _, is_null := (^rules.Value)(ptr)^.(rules.Null); return is_null || (^rules.Value)(ptr)^ == nil
		case:              return false
		}
	}
	return false
}

@(private = "file")
holds_null_value :: proc(plan: ^Type_Plan, tn: ^Type_Node, ptr: rawptr) -> bool {
	#partial switch tn.kind {
	case .Maybe:
		if !maybe_is_set(tn, ptr) { return true }
		ctn := &plan.nodes[tn.child]
		return ctn.kind >= .Maybe && holds_null_value_deep(plan, ctn, ptr)
	case .Ptr:
		inner := (^rawptr)(ptr)^
		if inner == nil { return true }
		ctn := &plan.nodes[tn.child]
		return ctn.kind >= .Maybe && holds_null_value_deep(plan, ctn, inner)
	case .Cstring:     return (^cstring)(ptr)^ == nil
	case .Number_Text: return (^Number_Text)(ptr)^.text == ""
	case .Union:       u := &plan.unions[tn.union_idx]; return !u.no_nil && read_union_tag(ptr, u.tag_offset, u.tag_size) == 0
	case .Value:       _, is_null := (^rules.Value)(ptr)^.(rules.Null); return is_null || (^rules.Value)(ptr)^ == nil
	}
	return false
}

@(private = "file", cold)
is_empty_cold :: #force_no_inline proc(plan: ^Type_Plan, tn: ^Type_Node, ptr: rawptr) -> bool {
	#partial switch tn.kind {
	case .Bit_Set:
		if tn.enum_idx < 0 { return mem.check_zero_ptr(ptr, tn.size) }
		when ODIN_ENDIAN != .Little { #panic("bit_set byte indexing requires little-endian") }
		bytes := ([^]u8)(ptr)[:tn.size]
		ei := &plan.enums[tn.enum_idx]
		for bit in 0 ..< tn.count {
			if (bytes[bit / 8] >> uint(bit % 8)) & 1 == 0 { continue }
			val := tn.bit_lower + i64(bit)
			for ev in ei.values {
				if ev == val { return false }
			}
		}
		return true
	case .Array:
		if plain(tn.ti, true) { return mem.check_zero_ptr(ptr, tn.size) }
		ctn := &plan.nodes[tn.child]
		for i in 0 ..< tn.count {
			if !is_empty_value(plan, ctn, rawptr(uintptr(ptr) + uintptr(i * ctn.size))) { return false }
		}
		return true
	case .Decimal:
		d := (^Decimal)(ptr)^
		if d.text == "" { return true }
		parsed, ok := spell.decimal_parse(d.text)
		return ok && parsed.head == ""
	}
	return false
}

@(private = "file")
is_empty_value :: proc(plan: ^Type_Plan, tn: ^Type_Node, ptr: rawptr) -> bool {
	if holds_null_value(plan, tn, ptr) { return true }
	#partial switch tn.kind {
	case .String, .Email:               return len((^string)(ptr)^) == 0
	case .Cstring:                      return len(string((^cstring)(ptr)^)) == 0
	case .Bytes, .Base64, .Hex:         return len((^[]u8)(ptr)^) == 0
	case .Bool:                         return !(^bool)(ptr)^
	case .Bool_Wide:                    return !read_wide_bool(ptr, tn.size)
	case .I8 ..= .I64:                  return read_signed_int(ptr, tn.kind) == 0
	case .U8 ..= .U64:                  return read_unsigned_int(ptr, tn.kind) == 0
	case .F32:                          return (^f32)(ptr)^ == 0
	case .F64:                          return (^f64)(ptr)^ == 0
	case .Enum, .Time:                  return typed.read_size(uintptr(ptr), tn.size) == 0
	case .Slice, .Dynamic, .Fixed_List: _, n := list_span(tn, ptr); return n == 0
	case .Map:                          return typed.raw_map_len((^runtime.Raw_Map)(ptr)^) == 0
	case .Bit_Set, .Array, .Decimal:    return is_empty_cold(plan, tn, ptr)
	}
	return false
}

@(private)
dump_check_with_omit :: proc(plan: ^Type_Plan, judging: ^Applied, val_ptr: rawptr, sink: ^Sink, omit_hook: ^Omit_Hook, allocator, scratch: runtime.Allocator) -> Error {
	verr := validate_inner(plan, judging, val_ptr, sink, {scratch = scratch}, omit_hook, allocator)
	if verr == nil { return nil }
	me, is_me := verr.(Model_Error); if !is_me { return verr }
	// Failures of the check itself keep their kind, a refused value becomes `.Check_Failed` with its code as the text.
	#partial switch me.kind {
	case .Bad_Option, .Unsupported, .Exceeded, .Walk, .No_Memory: return verr
	}
	code := error_code(me.kind)
	if me.owned {
		delete(me.operand, allocator); delete(me.want.text, allocator)
		wt, cerr := strings.clone(code, allocator)
		if cerr != nil { delete(me.pointer, allocator); return cerr }
		return Model_Error{kind = .Check_Failed, at = me.at, pointer = me.pointer, want = {text = wt}, owned = true, secret = me.secret}
	}
	return Model_Error{kind = .Check_Failed, at = me.at, pointer = me.pointer, want = {text = code}, secret = me.secret}
}
