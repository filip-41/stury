// Model dumping: iteratively marshals an Odin value respecting model tags, roles, defaults,
// carriers, tagged union discriminators, and omit options into a `tape.Document`, `write.Token_Tape`,
// or any format's `write` / `write_to`. Backed by `mem.Dynamic_Arena` (WASM-clean, O(1) native stack).
package model

import "base:runtime"
import "core:io"
import "core:mem"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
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
	validators:   ^Validator_Registry,
}

Format_Write_Proc :: proc(doc: ^tape.Document, opts: write.Options, allocator: runtime.Allocator) -> ([]u8, tape.Facts, write.Error)
Format_Write_To_Proc :: proc(w: io.Writer, doc: ^tape.Document, opts: write.Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error)

@(require_results)
dump_document :: proc(m: ^Model($T), v: ^T, opts := Dump_Opts{}, sink: ^Sink = nil, allocator := context.allocator) -> (doc: tape.Document, err: Error) {
	if m == nil || v == nil || len(m.plan.nodes) == 0 { return {}, Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	tt: write.Token_Tape
	write.token_tape_start(&tt, false, 0, allocator) or_return; defer write.token_tape_drop(&tt)
	dump_tokens(m, v, &tt, opts, sink, allocator) or_return
	view := write.token_tape_document(&tt) or_return
	// The document takes over exactly the three buffers `token_tape_drop` would free.
	view.flags += {.Owns_Src}; tt.nodes, tt.texts, tt.counts = {}, {}, {}
	return view, nil
}

@(require_results)
dump_tokens :: proc(m: ^Model($T), v: ^T, tt: ^write.Token_Tape, opts := Dump_Opts{}, sink: ^Sink = nil, allocator := context.allocator) -> Error {
	if m == nil || v == nil || tt == nil || len(m.plan.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	return dump_tokens_raw(&m.plan, m.judging, rawptr(v), tt, opts, sink, allocator)
}

@(private, require_results)
dump_tokens_raw :: proc(plan: ^Type_Plan, judging: ^Applied, v: rawptr, tt: ^write.Token_Tape, opts: Dump_Opts, sink: ^Sink, allocator: runtime.Allocator) -> Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator, block_size = 16 * 1024); defer mem.dynamic_arena_destroy(&arena)
	room: [SCRATCH_ROOM]u8 = ---; spill: regex.Spill_Arena = ---
	regex.spill_arena_init(&spill, room[:], mem.dynamic_arena_allocator(&arena))
	scr := regex.spill_allocator(&spill)
	need_omit := plan.has_dump_omit || (plan.has_optional && (opts.exclude_none || opts.exclude_unset || opts.exclude_defaults))
	if !need_omit && !opts.check {
		return emit_node(plan, tt, plan.root, v, nil, sink, allocator, scr, false, opts.redact, opts.redact_mask, opts.redact_paths)
	}
	omit_state := Dump_Omit{plan = plan, opts = opts, scratch = scr}
	defer dump_omit_destroy(&omit_state)
	omit_hook := Omit_Hook{fn = dump_field_omitted, ctx = &omit_state}
	if opts.check { dump_check_with_omit(plan, judging, v, sink, &omit_hook, opts.validators, allocator, scr) or_return }
	return emit_node(plan, tt, plan.root, v, &omit_hook if need_omit else nil, sink, allocator, scr, false, opts.redact, opts.redact_mask, opts.redact_paths)
}

@(require_results)
dump :: proc(m: ^Model($T), v: ^T, format_write: Format_Write_Proc, opts := Dump_Opts{}, wopts := write.Options{}, sink: ^Sink = nil, allocator := context.allocator) -> (text: []u8, err: Error) {
	if format_write == nil { return nil, Model_Error{kind = .Bad_Option, want = {text = "format_write"}} }
	doc := dump_document(m, v, opts, sink, allocator) or_return; defer tape.destroy(&doc)
	bytes, _, werr := format_write(&doc, wopts, allocator)
	return bytes, lift_write_error(werr) if werr != nil else nil
}

// Builds the whole document before the writer streams its bytes.
@(require_results)
dump_stream :: proc(w: io.Writer, m: ^Model($T), v: ^T, format_write_to: Format_Write_To_Proc, opts := Dump_Opts{}, wopts := write.Options{}, sink: ^Sink = nil, allocator := context.allocator) -> Error {
	if format_write_to == nil { return Model_Error{kind = .Bad_Option, want = {text = "format_write_to"}} }
	doc := dump_document(m, v, opts, sink, allocator) or_return; defer tape.destroy(&doc)
	_, werr := format_write_to(w, &doc, wopts, allocator)
	return lift_write_error(werr) if werr != nil else nil
}

@(private)
Dump_Omit :: struct { plan: ^Type_Plan, opts: Dump_Opts, scratch: runtime.Allocator, defaults: mem.Dynamic_Arena, defaults_ready: bool, made: map[rawptr]rawptr, zero: rawptr, zero_size, zero_align: int }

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
	case .String: return (^string)(field_ptr)^ == (^string)(def_ptr)^
	case .F32:    return (^f32)(field_ptr)^ == (^f32)(def_ptr)^
	case .F64:    return (^f64)(field_ptr)^ == (^f64)(def_ptr)^
	}
	if plain(ftn.ti, true) { return mem.compare_ptrs(field_ptr, def_ptr, ftn.size) == 0 }
	return equal_values(field_ptr, def_ptr, ftn.ti, mem.dynamic_arena_allocator(&o.defaults))
}

@(private)
default_value_for :: proc(o: ^Dump_Omit, f: ^Field_Info, ftn: ^Type_Node) -> rawptr {
	if !o.defaults_ready {
		mem.dynamic_arena_init(&o.defaults, o.scratch, o.scratch, block_size = 1024)
		o.defaults_ready = true
	}
	memory := mem.dynamic_arena_allocator(&o.defaults)
	if .Nonzero_Default not_in f.flags {
		need_align := max(ftn.align, 16)
		if o.zero == nil || o.zero_size < ftn.size || o.zero_align < need_align {
			sz := max(ftn.size, 64); z, err := mem.alloc(sz, need_align, memory); if err != nil { return nil }
			o.zero, o.zero_size, o.zero_align = z, sz, need_align
		}
		return o.zero
	}
	if cached, found := o.made[rawptr(f)]; found { return cached }
	if o.made.allocator.procedure == nil { o.made.allocator = memory }
	held, err := mem.alloc(max(ftn.size, 1), ftn.align, memory)
	if err != nil || f.make_default(held, f.default_data, memory) != nil { return nil }
	_, _ = map_insert(&o.made, rawptr(f), held)
	return held
}

@(private)
holds_null_value :: proc(plan: ^Type_Plan, tn: ^Type_Node, ptr: rawptr) -> bool {
	#partial switch tn.kind {
	case .Maybe:       return !maybe_is_set(tn, ptr)
	case .Ptr:         return (^rawptr)(ptr)^ == nil
	case .Cstring:     return (^cstring)(ptr)^ == nil
	case .Number_Text: return (^Number_Text)(ptr)^.text == ""
	case .Union:       u := &plan.unions[tn.union_idx]; return !u.no_nil && read_union_tag(ptr, u.tag_offset, u.tag_size) == 0
	case .Value:       _, is_null := (^rules.Value)(ptr)^.(rules.Null); return is_null || (^rules.Value)(ptr)^ == nil
	}
	return false
}

@(private)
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
	case .Slice, .Dynamic, .Fixed_List: _, n := list_span(tn, ptr); return n == 0
	case .Map:                          return (^runtime.Raw_Map)(ptr).len == 0
	case .Bit_Set, .Array:              return bytes_all_zero(ptr, tn.size)
	case .Decimal:                      d := (^Decimal)(ptr)^; return d.text == "" || (rules.valid_decimal_text(d.text) && rules.decimal_of(d.text).head == "")
	}
	return false
}

@(private)
dump_check_with_omit :: proc(plan: ^Type_Plan, judging: ^Applied, val_ptr: rawptr, sink: ^Sink, omit_hook: ^Omit_Hook, validators: ^Validator_Registry, allocator, scratch: runtime.Allocator) -> Error {
	verr := validate_inner(plan, judging, val_ptr, sink, {scratch = scratch, validators = validators}, omit_hook, allocator)
	if verr == nil { return nil }
	me, is_me := verr.(Model_Error); if !is_me { return verr }
	// Failures of the check itself keep their kind, a refused value becomes `.Check_Failed` with its code as the text.
	#partial switch me.kind {
	case .Bad_Option, .Unsupported, .Missing_Validator, .Exceeded, .Walk, .No_Memory: return verr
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
