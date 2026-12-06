// Single Odin compiler/runtime-ABI adapter for `lib/ops/typed`, `lib/schema/model`, and format marshalers.
// Centralizes `Type_Info_Struct.field_flags`, string/int/float RTTI predicates, `time.Time._nsec`, and
// `runtime.__dynamic_map_*` / `Raw_Map` primitives so future Odin toolchain upgrades only touch this file.
package typed

import "base:runtime"
import "core:time"

#assert(size_of(time.Time) == size_of(i64) && offset_of(time.Time, _nsec) == 0)

// Returns whether field `i` of struct `st` is marked `using`.
struct_field_is_using :: #force_inline proc "contextless" (st: ^runtime.Type_Info_Struct, i: int) -> bool {
	return .Using in st.field_flags[i]
}

// Whether `v` is a plain non-SOA, non-raw_union struct.
is_plain_struct :: #force_inline proc "contextless" (v: ^runtime.Type_Info_Struct) -> bool {
	return v.soa_kind == .None && .raw_union not_in v.flags
}

// Returns the embedded plain non-`time.Time` struct type if field `i` of `st` is a `using` struct embedding.
using_embedded_struct :: #force_inline proc "contextless" (st: ^runtime.Type_Info_Struct, i: int) -> (^runtime.Type_Info_Struct, bool) {
	if !struct_field_is_using(st, i) || st.types[i].id == time.Time { return nil, false }
	inner, ok := runtime.type_info_base(st.types[i]).variant.(^runtime.Type_Info_Struct)
	return inner, ok && is_plain_struct(inner)
}

// Whether `v` is a UTF-8 Odin `string` (not `cstring`, `string16`, or `cstring16`).
is_utf8_string :: #force_inline proc "contextless" (v: ^runtime.Type_Info_String) -> bool {
	return !v.is_cstring && v.encoding == .UTF_8
}

// Whether `v` is a UTF-8 `cstring`.
is_utf8_cstring :: #force_inline proc "contextless" (v: ^runtime.Type_Info_String) -> bool {
	return v.is_cstring && v.encoding == .UTF_8
}

// Whether `v` is an integer with platform-matching byte order (accepting `i32le`/`u64le` on little-endian, etc.).
is_platform_int :: #force_inline proc "contextless" (v: ^runtime.Type_Info_Integer) -> bool {
	return v.endianness == .Platform || v.endianness == (.Little if ODIN_ENDIAN == .Little else .Big)
}

// Whether `v` is a float with platform-matching byte order (accepting `f32le`/`f64le` on little-endian, etc.).
is_platform_float :: #force_inline proc "contextless" (v: ^runtime.Type_Info_Float) -> bool {
	return v.endianness == .Platform || v.endianness == (.Little if ODIN_ENDIAN == .Little else .Big)
}

// Returns the internal nanosecond timestamp of `time.Time`.
time_nsec :: #force_inline proc "contextless" (t: time.Time) -> i64 {
	return t._nsec
}

// Returns the internal nanosecond timestamp of a `time.Time` stored at `at`.
@(private)
time_nsec_ptr :: #force_inline proc "contextless" (at: uintptr) -> i64 {
	return (^time.Time)(at)^._nsec
}

// Constructs a `time.Time` from an internal nanosecond timestamp.
make_time_from_nsec :: #force_inline proc "contextless" (nsec: i64) -> time.Time {
	return time.Time{_nsec = nsec}
}

// Runtime `Raw_Map` / dynamic-map ABI wrappers.

raw_map_len :: #force_inline proc "contextless" (m: runtime.Raw_Map) -> int {
	return runtime.map_len(m)
}

@(private)
raw_map_cap :: #force_inline proc "contextless" (m: runtime.Raw_Map) -> int {
	return runtime.map_cap(m)
}

@(private)
raw_map_data :: #force_inline proc "contextless" (m: runtime.Raw_Map) -> uintptr {
	return runtime.map_data(m)
}

@(private)
raw_map_seed :: #force_inline proc "contextless" (m: runtime.Raw_Map) -> uintptr {
	return runtime.map_seed(m)
}

@(private)
raw_map_log2_cap :: #force_inline proc "contextless" (m: runtime.Raw_Map) -> uintptr {
	return runtime.map_log2_cap(m)
}

@(private)
raw_map_kvh_data :: #force_inline proc "contextless" (m: runtime.Raw_Map, info: ^runtime.Map_Info) -> (ks, vs: uintptr, hs: [^]runtime.Map_Hash, il, ih: uintptr) {
	return runtime.map_kvh_data_dynamic(m, info)
}

@(private)
raw_map_hash_valid :: #force_inline proc "contextless" (h: runtime.Map_Hash) -> bool {
	return runtime.map_hash_is_valid(h)
}

@(private)
raw_map_cell_index :: #force_inline proc "contextless" (base: uintptr, cell_info: ^runtime.Map_Cell_Info, idx: uintptr) -> uintptr {
	return runtime.map_cell_index_dynamic(base, cell_info, idx)
}

raw_map_get :: #force_inline proc "contextless" (m: ^runtime.Raw_Map, info: ^runtime.Map_Info, key: rawptr) -> rawptr {
	return runtime.__dynamic_map_get(m, info, info.key_hasher(key, runtime.map_seed(m^)), key) if m.len > 0 else nil
}

@(private)
raw_map_get_hashed :: #force_inline proc "contextless" (m: ^runtime.Raw_Map, info: ^runtime.Map_Info, hash: uintptr, key: rawptr) -> rawptr {
	return runtime.__dynamic_map_get(m, info, hash, key)
}

raw_map_set :: #force_inline proc(m: ^runtime.Raw_Map, info: ^runtime.Map_Info, key, value: rawptr) -> (rawptr, runtime.Allocator_Error) {
	return runtime.__dynamic_map_set_without_hash(m, info, key, value)
}

@(private)
raw_map_entry :: #force_inline proc(m: ^runtime.Raw_Map, info: ^runtime.Map_Info, key, zero_val: rawptr) -> (rawptr, rawptr, bool, runtime.Allocator_Error) {
	return runtime.__dynamic_map_entry(m, info, key, zero_val)
}

@(private)
raw_map_erase :: #force_inline proc "contextless" (m: ^runtime.Raw_Map, info: ^runtime.Map_Info, key: uintptr) -> (uintptr, uintptr, bool) {
	return runtime.map_erase_dynamic(m, info, key)
}

@(private)
raw_map_alloc :: #force_inline proc(info: ^runtime.Map_Info, log2_cap: uintptr, allocator: runtime.Allocator) -> (runtime.Raw_Map, runtime.Allocator_Error) {
	return runtime.map_alloc_dynamic(info, log2_cap, allocator)
}

@(private)
raw_map_rehash :: #force_inline proc(old: runtime.Raw_Map, new: ^runtime.Raw_Map, info: ^runtime.Map_Info) {
	runtime.map_rehash_dynamic(old, new, info)
}

raw_map_free :: #force_inline proc(m: runtime.Raw_Map, info: ^runtime.Map_Info) -> runtime.Allocator_Error {
	return runtime.map_free_dynamic(m, info)
}
