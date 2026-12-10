package parquet

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Parquet logical scalar formatters and budget-checked slab append helpers.

@(private)
Buf_Span :: struct {
	lo: u64,
	n:  u32,
}

@(private, require_results)
time_unit_frac_digits :: #force_inline proc "contextless" (unit: Time_Unit) -> int {
	switch unit {
	case .Millis: return 3
	case .Micros: return 6
	case .Nanos:  return 9
	}
	return 6
}

@(private, require_results)
format_uuid :: proc "contextless" (raw16: []u8, buf: []u8) -> (n: int, ok: bool) #no_bounds_check {
	if len(raw16) != 16 || len(buf) < 36 {
		return 0, false
	}
	hex := "0123456789abcdef"
	p := 0
	for b, i in raw16 {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			buf[p] = '-'
			p += 1
		}
		buf[p] = hex[b >> 4]
		buf[p + 1] = hex[b & 0x0F]
		p += 2
	}
	return p, true
}

@(private, require_results)
effective_time_unit :: proc "contextless" (se: ^Schema_Element) -> (unit: Time_Unit, is_utc: bool) {
	if se.logical.kind == .Time || se.logical.kind == .Timestamp {
		return se.logical.time_unit, se.logical.is_utc
	}
	#partial switch se.converted {
	case .Time_Millis, .Timestamp_Millis:
		return .Millis, true
	case .Time_Micros, .Timestamp_Micros:
		return .Micros, true
	}
	return .Micros, false
}

@(private, require_results)
effective_decimal_scale :: proc "contextless" (se: ^Schema_Element) -> i32 {
	return se.logical.scale if se.logical.kind == .Decimal else se.scale
}

@(private, require_results)
effective_decimal_precision :: proc "contextless" (se: ^Schema_Element) -> i32 {
	return se.logical.precision if se.logical.kind == .Decimal else se.precision
}

@(private, require_results)
is_date_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Date || se.converted == .Date
}

@(private, require_results)
is_time_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Time || se.converted == .Time_Millis || se.converted == .Time_Micros
}

@(private, require_results)
is_timestamp_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Timestamp || se.converted == .Timestamp_Millis || se.converted == .Timestamp_Micros
}

@(private, require_results)
is_decimal_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Decimal || se.converted == .Decimal
}

@(private, require_results)
is_uuid_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Uuid && se.phys_type == .Fixed_Len_Byte_Array && se.type_length == 16
}

@(private, require_results)
needs_logical_int_format :: #force_inline proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Null || is_date_col(se) || is_time_col(se) || is_timestamp_col(se) || is_decimal_col(se)
}

@(private, require_results)
is_temporal_col :: #force_inline proc "contextless" (se: ^Schema_Element) -> bool {
	return is_date_col(se) || is_time_col(se) || is_timestamp_col(se)
}

@(private, require_results)
is_dated_col :: #force_inline proc "contextless" (se: ^Schema_Element) -> bool {
	if se.logical.kind == .Null {
		return false
	}
	return (se.phys_type == .Int32 && (is_date_col(se) || is_time_col(se))) ||
		(se.phys_type == .Int64 && (is_timestamp_col(se) || is_time_col(se)))
}

@(private, require_results)
tree_has_dates :: proc "contextless" (tree: ^Schema_Tree) -> bool {
	for &lf in tree.leaves {
		if is_temporal_col(lf.elem) {
			return true
		}
	}
	return false
}

@(private, require_results)
cols_has_dates :: proc "contextless" (cols: []Schema_Element) -> bool {
	for &se in cols {
		if is_temporal_col(&se) {
			return true
		}
	}
	return false
}

@(private)
mark_parquet_dates :: proc "contextless" (doc: ^tape.Document, has_dates: bool, saw_date := false, scan_needed := false) #no_bounds_check {
	if !has_dates {
		return
	}
	doc.flags += {.Dates}
	if saw_date {
		doc.present += {.Tag}
		return
	}
	if !scan_needed {
		return
	}
	for n in doc.nodes {
		if n.kind == .String && n.role == .Value && n.spelling & tape.TEXT_STYLE == tape.STYLE_DATED {
			doc.present += {.Tag}
			break
		}
	}
}

@(private, require_results)
slab_append_checked :: proc(slab: ^[dynamic]u8, bytes: []u8, budget: tape.Budget, at: u64) -> (lo: u64, err: tape.Error) {
	if budget.memory > 0 && (u64(len(slab^)) > budget.memory || u64(len(bytes)) > budget.memory - u64(len(slab^))) {
		return 0, tape.Exceeded{at = at, kind = .Memory}
	}
	lo = u64(len(slab^))
	if len(bytes) > 0 {
		if _, aerr := append(slab, ..bytes); aerr != nil {
			return 0, aerr
		}
	}
	return lo, nil
}

// Emits a single `i32` physical value into `slab` applying logical formatting (`Date`, `Time`, `Decimal`, `Null`, or binary numeric).
@(private, require_results)
emit_int32_node :: proc(val: i32, se: ^Schema_Element, num_sp: u16, slab: ^[dynamic]u8, budget: tape.Budget, at: u64) -> (n: tape.Node, err: tape.Error) {
	if se.logical.kind == .Null {
		return {kind = .Null, role = .Value}, nil
	}
	if is_date_col(se) {
		tmp: [48]u8
		k, ok := spell.format_date_days(i64(val), tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value, spelling = tape.date_bits(.Local_Date)}, nil
	}
	if is_time_col(se) {
		unit, is_utc := effective_time_unit(se)
		tmp: [32]u8
		k, ok := spell.format_time_of_day(i64(val), time_unit_frac_digits(unit), is_utc, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value, spelling = tape.date_bits(.Local_Time)}, nil
	}
	if is_decimal_col(se) {
		tmp: [192]u8
		k, ok := spell.format_decimal_i64(i64(val), effective_decimal_scale(se), tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .Number, role = .Value, spelling = NUM_TEXT | tape.BINARY_NUM_TEXT}, nil
	}
	raw: [4]u8 = ---
	intrinsics.unaligned_store((^i32le)(&raw[0]), i32le(val))
	lo := slab_append_checked(slab, raw[:], budget, at) or_return
	return {lo = lo, n = 4, kind = .Number, role = .Value, spelling = num_sp}, nil
}

// Emits a single `i64` physical value into `slab` applying logical formatting (`Timestamp`, `Time`, `Decimal`, `Null`, or binary numeric).
@(private, require_results)
emit_int64_node :: proc(val: i64, se: ^Schema_Element, num_sp: u16, slab: ^[dynamic]u8, budget: tape.Budget, at: u64) -> (n: tape.Node, err: tape.Error) {
	if se.logical.kind == .Null {
		return {kind = .Null, role = .Value}, nil
	}
	if is_timestamp_col(se) {
		unit, is_utc := effective_time_unit(se)
		tmp: [64]u8
		k, ok := spell.format_timestamp(val, time_unit_frac_digits(unit), is_utc, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		dk := tape.Date_Kind.Datetime if is_utc else .Local_Datetime
		return {lo = lo, n = u32(k), kind = .String, role = .Value, spelling = tape.date_bits(dk)}, nil
	}
	if is_time_col(se) {
		unit, is_utc := effective_time_unit(se)
		tmp: [32]u8
		k, ok := spell.format_time_of_day(val, time_unit_frac_digits(unit), is_utc, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value, spelling = tape.date_bits(.Local_Time)}, nil
	}
	if is_decimal_col(se) {
		tmp: [192]u8
		k, ok := spell.format_decimal_i64(val, effective_decimal_scale(se), tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .Number, role = .Value, spelling = NUM_TEXT | tape.BINARY_NUM_TEXT}, nil
	}
	raw: [8]u8 = ---
	intrinsics.unaligned_store((^i64le)(&raw[0]), i64le(val))
	lo := slab_append_checked(slab, raw[:], budget, at) or_return
	return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = num_sp}, nil
}

@(private, require_results)
emit_byte_array_node :: proc(
	bytes: []u8,
	se: ^Schema_Element,
	is_utf8: bool,
	slab: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
) -> (n: tape.Node, err: tape.Error) {
	if se.logical.kind == .Null {
		return {kind = .Null, role = .Value}, nil
	}
	if is_decimal_col(se) {
		tmp: [256]u8
		k, ok := spell.format_decimal_bytes(bytes, effective_decimal_scale(se), true, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .Number, role = .Value, spelling = NUM_TEXT | tape.BINARY_NUM_TEXT}, nil
	}
	if u64(len(bytes)) > u64(max(u32)) {
		return {}, fault_at(at, .Bad_Data)
	}
	lo := slab_append_checked(slab, bytes, budget, at) or_return
	if is_utf8 {
		sp := u16(0)
		if len(bytes) > 0 && !kernel.utf8_valid(bytes) {
			if !lax_utf8 { return {}, fault_at(at, .Invalid_Utf8) }
			sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
			tolerated^ = true
		}
		return {lo = lo, n = u32(len(bytes)), kind = .String, role = .Value, spelling = sp}, nil
	}
	return {lo = lo, n = u32(len(bytes)), kind = .Bytes, role = .Value}, nil
}

@(private, require_results)
emit_flba_node :: proc(
	bytes: []u8,
	se: ^Schema_Element,
	slab: ^[dynamic]u8,
	budget: tape.Budget,
	at: u64,
) -> (n: tape.Node, err: tape.Error) {
	if se.logical.kind == .Null {
		return {kind = .Null, role = .Value}, nil
	}
	if is_decimal_col(se) {
		tmp: [256]u8
		k, ok := spell.format_decimal_bytes(bytes, effective_decimal_scale(se), true, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .Number, role = .Value, spelling = NUM_TEXT | tape.BINARY_NUM_TEXT}, nil
	}
	if is_uuid_col(se) {
		tmp: [36]u8
		k, ok := format_uuid(bytes, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value}, nil
	}
	if u64(len(bytes)) > u64(max(u32)) {
		return {}, fault_at(at, .Bad_Data)
	}
	lo := slab_append_checked(slab, bytes, budget, at) or_return
	return {lo = lo, n = u32(len(bytes)), kind = .Bytes, role = .Value}, nil
}
