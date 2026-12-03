// Custom per-field (`after`), per-struct (`validator`), and declarative named validators (`x-stury-validators`).
package model

import "base:runtime"
import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

X_STURY_VALIDATORS_KEY :: "x-stury-validators"

@(private)
Report_Failure :: struct { field, message: string, missing: bool }
Report :: struct { failures: [dynamic]Report_Failure, allocator: runtime.Allocator, failed, oom: bool }

fail :: proc(r: ^Report, message: string) { fail_at(r, "", message) }
fail_at :: proc(r: ^Report, field, message: string) {
	if r == nil { return }
	r.failed = true; if _, err := append(&r.failures, Report_Failure{field, message, false}); err != nil { r.oom = true }
}
// A named validator that no registry holds fails the value as `Missing_Validator`, beside the failures of the others.
@(private)
fail_missing :: proc(r: ^Report, name: string) {
	r.failed = true; if _, err := append(&r.failures, Report_Failure{message = name, missing = true}); err != nil { r.oom = true }
}

@(private)
report_init :: proc(r: ^Report, scratch: runtime.Allocator) { r^ = {allocator = scratch}; r.failures.allocator = scratch }
@(private)
report_reset :: proc(r: ^Report) { r.failed, r.oom = false, false; clear(&r.failures) }
@(private)
report_destroy :: proc(r: ^Report) { delete(r.failures); r^ = {} }

@(private)
Validator_Call :: proc(value, fn: rawptr, r: ^Report)
@(private)
Validator :: struct { call: Validator_Call, fn: rawptr }
@(private)
Validator_Of :: struct { type: typeid, field: string, v: Validator }

register_after :: proc(reg: ^Registry, $T: typeid, field: string, check_fn: proc(value: $V, r: ^Report)) -> runtime.Allocator_Error {
	if has_member(T, field, nil) && !has_member(T, field, V) { return .Invalid_Argument }
	call :: proc(value, fn: rawptr, r: ^Report) { (proc(value: V, r: ^Report))(fn)((^V)(value)^, r) }
	return add_hook(reg, &reg.validators, Validator_Of{T, field, {call, rawptr(check_fn)}}, false)
}

register_validator :: proc(reg: ^Registry, $T: typeid, check_fn: proc(value: T, r: ^Report)) -> runtime.Allocator_Error {
	call :: proc(value, fn: rawptr, r: ^Report) { (proc(value: T, r: ^Report))(fn)((^T)(value)^, r) }
	return add_hook(reg, &reg.validators, Validator_Of{T, "", {call, rawptr(check_fn)}}, false)
}

// Declarative Named Validators (`Validator_Registry`, `x-stury-validators`)
Named_Validator_Fn :: proc(value: any, r: ^Report, data: rawptr)
Value_Validator_Fn :: proc(value: rules.Value, r: ^Report, data: rawptr)
Named_Validator :: struct { name: string, fn: Named_Validator_Fn, vfn: Value_Validator_Fn, data: rawptr }

@(private)
Named_Validator_Ref :: struct { name: string, v: Named_Validator, has_v: bool }

Validator_Registry :: struct { entries: map[string]Named_Validator, arena: mem.Dynamic_Arena, arena_ready: bool, allocator: runtime.Allocator }

validator_registry_init :: proc(vr: ^Validator_Registry, allocator := context.allocator) {
	if vr == nil { return }
	vr^ = {allocator = allocator}
	_ = vr_ensure(vr)
}

validator_registry_destroy :: proc(vr: ^Validator_Registry) {
	if vr == nil { return }
	delete(vr.entries)
	if vr.arena_ready { mem.dynamic_arena_destroy(&vr.arena) }
	vr^ = {}
}

@(private)
vr_ensure :: proc(vr: ^Validator_Registry) -> runtime.Allocator {
	if !vr.arena_ready {
		alloc := vr.allocator if vr.allocator.procedure != nil else context.allocator
		vr.allocator, vr.arena_ready = alloc, true
		mem.dynamic_arena_init(&vr.arena, alloc, alloc)
		vr.entries.allocator = alloc
	}
	return mem.dynamic_arena_allocator(&vr.arena)
}

register_named_validator :: proc {
	register_named_validator_any, register_named_validator_typed, register_named_validator_value,
	register_reg_named_validator_any, register_reg_named_validator_typed, register_reg_named_validator_value,
}

register_named_validator_any :: proc(vr: ^Validator_Registry, name: string, fn: Named_Validator_Fn, data: rawptr = nil, vfn: Value_Validator_Fn = nil) -> runtime.Allocator_Error {
	if vr == nil || !valid_validator_name(name) || (fn == nil && vfn == nil) { return .Invalid_Argument }
	key := strings.clone(name, vr_ensure(vr)) or_return
	_, err := map_insert(&vr.entries, key, Named_Validator{key, fn, vfn, data})
	return err
}

register_named_validator_value :: proc(vr: ^Validator_Registry, name: string, vfn: Value_Validator_Fn, data: rawptr = nil) -> runtime.Allocator_Error {
	return register_named_validator_any(vr, name, nil, data, vfn)
}

@(private)
unwrap_any_to_type :: proc(value: any, target: typeid) -> (rawptr, ^runtime.Type_Info, bool) {
	if value.data == nil || value.id == nil { return nil, nil, false }
	if value.id == target { return value.data, type_info_of(value.id), true }
	cur_data, cur_ti := value.data, type_info_of(value.id)
	for cur_ti != nil {
		base := runtime.type_info_base(cur_ti)
		if p, is_ptr := base.variant.(^runtime.Type_Info_Pointer); is_ptr && p.elem != nil {
			inner := (^rawptr)(cur_data)^
			if inner == nil { return nil, nil, false }
			cur_data, cur_ti = inner, p.elem
		} else if u, is_u := base.variant.(^runtime.Type_Info_Union); is_u && len(u.variants) == 1 && !u.no_nil {
			if u.tag_type == nil {
				if (^rawptr)(cur_data)^ == nil { return nil, nil, false }
			} else {
				tag := u64(0); mem.copy(&tag, rawptr(uintptr(cur_data) + u.tag_offset), u.tag_type.size)
				if tag == 0 { return nil, nil, false }
			}
			cur_ti = u.variants[0]
		} else { break }
		if cur_ti.id == target { return cur_data, cur_ti, true }
	}
	return cur_data, cur_ti, false
}

@(private)
validator_num_text :: proc(val: rules.Value, r: ^Report, buf: []u8) -> (s: string, owned, ok: bool) {
	s, owned, ok = rules.value_number_text(val, buf, r.allocator)
	if !ok {
		if ref, is_ref := val.(rules.Node_Ref); is_ref && ref.doc != nil && tape.text_room(ref.doc, ref.node) > len(buf) { r.oom = true }
	}
	return
}

// The scalar types a value-form validator reads and a typed validator is called with on a document.
@(private)
Scalar :: enum u8 { None, String, Bool, Signed, Unsigned, Float }

@(private)
scalar_of :: proc(ti: ^runtime.Type_Info) -> Scalar {
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_String:  return .String if typed.is_utf8_string(v) else .None
	case ^runtime.Type_Info_Boolean: return .Bool if ti.size == 1 else .None
	case ^runtime.Type_Info_Integer: return (.Signed if v.signed else .Unsigned) if typed.is_platform_int(v) && ti.size <= 8 else .None
	case ^runtime.Type_Info_Float:   return .Float if typed.is_platform_float(v) && (ti.size == 4 || ti.size == 8) else .None
	}
	return .None
}

// The typed scalar at `ptr` as a value, for the value form of a validator.
@(private)
scalar_value :: proc(ptr: rawptr, ti: ^runtime.Type_Info) -> (v: rules.Value, ok: bool) {
	switch scalar_of(ti) {
	case .None:   return nil, false
	case .String: return (^string)(ptr)^, true
	case .Bool:   return (^bool)(ptr)^, true
	case .Signed:
		switch ti.size {
		case 1: return i64((^i8)(ptr)^), true
		case 2: return i64((^i16)(ptr)^), true
		case 4: return i64((^i32)(ptr)^), true
		}
		return (^i64)(ptr)^, true
	case .Unsigned:
		switch ti.size {
		case 1: return u64((^u8)(ptr)^), true
		case 2: return u64((^u16)(ptr)^), true
		case 4: return u64((^u32)(ptr)^), true
		}
		return (^u64)(ptr)^, true
	case .Float:
		return f64((^f32)(ptr)^) if ti.size == 4 else (^f64)(ptr)^, true
	}
	return nil, false
}

// Reads the scalar `val` into `dst` of type `ti`. False when `val` is not of that kind or does not fit, which other
// rules report. A string that needed a copy comes back as `owned`, for the caller to free from `r.allocator`.
@(private)
value_into :: proc(val: rules.Value, dst: rawptr, ti: ^runtime.Type_Info, r: ^Report, buf: []u8) -> (owned: string, ok: bool) {
	kind := rules.value_kind(val)
	scalar := scalar_of(ti)
	switch scalar {
	case .None:
	case .String:
		if kind != .String { return }
		s, copied, sok := rules.value_string(val, buf, r.allocator)
		if !sok { r.oom = true; return }
		(^string)(dst)^ = s
		return s if copied else "", true
	case .Bool:
		if kind != .True && kind != .False { return }
		(^bool)(dst)^ = kind == .True
		return "", true
	case .Float:
		if kind != .Number { return }
		x: f64
		if fv, is_f := val.(f64); is_f { x = fv } else {
			s, copied, nok := validator_num_text(val, r, buf); if !nok { return }
			defer if copied { delete(s, r.allocator) }
			x = parse_f64_approx(s)
		}
		if ti.size == 4 { (^f32)(dst)^ = f32(x) } else { (^f64)(dst)^ = x }
		return "", true
	case .Signed, .Unsigned:
		if kind != .Number { return }
		s, copied, nok := validator_num_text(val, r, buf); if !nok { return }
		defer if copied { delete(s, r.allocator) }
		d := rules.decimal_of(s)
		if !rules.integral(d) { return }
		iv, fits := rules.decimal_i64(d)
		bits := uint(ti.size * 8)
		if scalar == .Signed {
			if !fits || (bits < 64 && (iv < -(i64(1) << (bits - 1)) || iv >= i64(1) << (bits - 1))) { return }
			switch ti.size {
			case 1: (^i8)(dst)^ = i8(iv)
			case 2: (^i16)(dst)^ = i16(iv)
			case 4: (^i32)(dst)^ = i32(iv)
			case:   (^i64)(dst)^ = iv
			}
			return "", true
		}
		uv: u64
		if fits && iv >= 0 { uv = u64(iv) } else if !fits && !d.neg { u, uok := strconv.parse_u64(s); if !uok { return }; uv = u } else { return }
		if bits < 64 && uv >= u64(1) << bits { return }
		switch ti.size {
		case 1: (^u8)(dst)^ = u8(uv)
		case 2: (^u16)(dst)^ = u16(uv)
		case 4: (^u32)(dst)^ = u32(uv)
		case:   (^u64)(dst)^ = uv
		}
		return "", true
	}
	return
}

@(private)
register_named_validator_typed :: proc(vr: ^Validator_Registry, name: string, $V: typeid, check_fn: proc(value: V, r: ^Report)) -> runtime.Allocator_Error {
	if vr == nil || !valid_validator_name(name) || check_fn == nil { return .Invalid_Argument }
	call :: proc(value: any, r: ^Report, data: rawptr) {
		fn := (proc(value: V, r: ^Report))(data)
		ptr, ti, exact := unwrap_any_to_type(value, V)
		if exact { fn((^V)(ptr)^, r); return }
		if ti == nil { return }
		when V == string {
			if str_ti, is_str := runtime.type_info_base(ti).variant.(^runtime.Type_Info_String); is_str && typed.is_utf8_string(str_ti) {
				fn((^string)(ptr)^, r); return
			}
		}
		fail(r, "validator type mismatch")
	}
	vcall: Value_Validator_Fn = nil
	if scalar_of(type_info_of(V)) != .None {
		vcall = proc(val: rules.Value, r: ^Report, data: rawptr) {
			v: V
			buf: [256]u8 = ---
			owned, ok := value_into(val, &v, type_info_of(V), r, buf[:])
			if !ok { return }
			defer delete(owned, r.allocator)
			(proc(value: V, r: ^Report))(data)(v, r)
		}
	}
	return register_named_validator_any(vr, name, call, rawptr(check_fn), vcall)
}

@(private)
register_reg_named_validator_any :: proc(reg: ^Registry, name: string, fn: Named_Validator_Fn, data: rawptr = nil, vfn: Value_Validator_Fn = nil) -> runtime.Allocator_Error {
	return .Invalid_Argument if reg == nil else register_named_validator_any(&reg.named_validators, name, fn, data, vfn)
}
@(private)
register_reg_named_validator_value :: proc(reg: ^Registry, name: string, vfn: Value_Validator_Fn, data: rawptr = nil) -> runtime.Allocator_Error {
	return .Invalid_Argument if reg == nil else register_named_validator_value(&reg.named_validators, name, vfn, data)
}
@(private)
register_reg_named_validator_typed :: proc(reg: ^Registry, name: string, $V: typeid, check_fn: proc(value: V, r: ^Report)) -> runtime.Allocator_Error {
	return .Invalid_Argument if reg == nil else register_named_validator_typed(&reg.named_validators, name, V, check_fn)
}

@(private)
lookup_named_validator :: proc(vr: ^Validator_Registry, name: string) -> (v: Named_Validator, ok: bool) {
	if vr == nil || len(vr.entries) == 0 { return {}, false }
	return vr.entries[name]
}

@(private)
resolve_named_validator :: proc(primary, secondary: ^Validator_Registry, name: string) -> (v: Named_Validator, ok: bool) {
	if v, ok = lookup_named_validator(primary, name); ok { return }
	return lookup_named_validator(secondary, name)
}

// Runs the after-validators and then the named validators of one value into `rep`. A validator in the load's registry
// overrides the one the plan resolved at compile time. `fn` takes the typed value, `vfn` its
// scalar as a value.
@(private)
run_field_validators :: proc(afters: []Validator, named: []Named_Validator_Ref, val_ptr: rawptr, ti: ^runtime.Type_Info, runtime_vr: ^Validator_Registry, rep: ^Report) {
	for av in afters { av.call(val_ptr, av.fn, rep) }
	if len(named) == 0 || ti == nil { return }
	val := any{val_ptr, ti.id}
	for ref in named {
		nv, found := lookup_named_validator(runtime_vr, ref.name)
		if !found { nv, found = ref.v, ref.has_v }
		if !found { fail_missing(rep, ref.name); continue }
		if nv.fn != nil { nv.fn(val, rep, nv.data) } else if v, ok := scalar_value(val_ptr, ti); ok { nv.vfn(v, rep, nv.data) } else { fail(rep, "validator type mismatch") }
	}
}

@(private)
emit_report :: proc(r: ^Report, base_steps: []tape.Step, at: u64, si: ^Struct_Info, sink: ^Sink, first: ^Model_Error, oom: ^bool, allocator, scratch: runtime.Allocator, silent := false, secret := false) -> bool {
	if r.oom { if oom != nil { oom^ = true }; return false }
	if !r.failed { return true }
	steps, serr := make([dynamic]tape.Step, 0, len(base_steps) + 1, scratch)
	if serr != nil { if oom != nil { oom^ = true }; return false }
	defer delete(steps)
	for f in r.failures {
		if f.missing {
			if !record_failure(sink, first, oom, allocator, .Missing_Validator, at, base_steps, "", {text = f.message}, silent, secret) { return false }
			continue
		}
		clear(&steps); if _, aerr := append(&steps, ..base_steps); aerr != nil { if oom != nil { oom^ = true }; return false }
		field_secret := secret
		if f.field != "" {
			wire := f.field
			if si != nil {
				for fld in si.fields {
					if fld.odin_name == f.field || fld.name == f.field { wire = fld.name; field_secret ||= .Secret in fld.flags; break }
				}
			}
			if _, aerr := append(&steps, tape.Name(wire)); aerr != nil { if oom != nil { oom^ = true }; return false }
		}
		if !record_failure(sink, first, oom, allocator, .Custom, at, steps[:], "", {text = f.message}, silent, field_secret) { return false }
	}
	return true
}
