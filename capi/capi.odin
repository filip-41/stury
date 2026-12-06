package capi

import "base:runtime"
import "core:c"
import "core:io"
import "core:mem"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// C99/C11 ABI core types, layout assertions, error/arena helpers, arena lifecycle, and format registry exports.
// Zero global mutable state, caller-arena-owned outputs and diagnostics, NULL/length-checked at every entry point,
// and never panics across FFI boundaries.

@(private = "file")
VERSION_DEFINE :: #config(STURY_VERSION, "0.3.0")
STURY_VERSION :: VERSION_DEFINE[1:len(VERSION_DEFINE) - 1] when len(VERSION_DEFINE) >= 2 && ((VERSION_DEFINE[0] == '"' && VERSION_DEFINE[len(VERSION_DEFINE) - 1] == '"') || (VERSION_DEFINE[0] == '\'' && VERSION_DEFINE[len(VERSION_DEFINE) - 1] == '\'')) else VERSION_DEFINE
STURY_ABI_VERSION :: u32(1)

STURY_FORMAT_JSON               :: u32(0)
STURY_FORMAT_JSONC              :: u32(1)
STURY_FORMAT_JSON5              :: u32(2)
STURY_FORMAT_TOML_1_0           :: u32(3)
STURY_FORMAT_TOML_1_1           :: u32(4)
STURY_FORMAT_XML                :: u32(5)
STURY_FORMAT_CSV                :: u32(6)
STURY_FORMAT_TSV                :: u32(7)
STURY_FORMAT_PLAIN              :: u32(8)
STURY_FORMAT_CBOR               :: u32(9)
STURY_FORMAT_CBOR_PREFERRED     :: u32(10)
STURY_FORMAT_CBOR_DETERMINISTIC :: u32(11)
STURY_FORMAT_CBOR_LENGTH_FIRST  :: u32(12)
STURY_FORMAT_YAML               :: u32(13)
STURY_FORMAT_YAML_MERGE         :: u32(14)
STURY_FORMAT_HTML               :: u32(15)
STURY_FORMAT_HTML_FRAGMENT      :: u32(16)
STURY_FORMAT_MSGPACK            :: u32(17)
STURY_FORMAT_MSGPACK_COMPACT    :: u32(18)
STURY_FORMAT_ARROW              :: u32(19)
STURY_FORMAT_ARROW_STREAM       :: u32(20)
STURY_FORMAT_PARQUET            :: u32(21)
STURY_FORMAT_XLSX               :: u32(22)
STURY_FORMAT_ODS                :: u32(23)
FORMAT_UNKNOWN :: u32(255)

STURY_CAP_REWALK       :: u32(1) << 0
STURY_CAP_NAMES_AHEAD  :: u32(1) << 1
STURY_CAP_BINARY       :: u32(1) << 2
STURY_CAP_JSON_NUMBERS :: u32(1) << 3
STURY_CAP_WALKS_ALONE  :: u32(1) << 4
STURY_CAP_FOLD_CSS     :: u32(1) << 5

STURY_FACT_COMMENT          :: u32(1) << 0
STURY_FACT_COMMENT_INLINE   :: u32(1) << 1
STURY_FACT_COMMENT_FOOT     :: u32(1) << 2
STURY_FACT_TAG              :: u32(1) << 3
STURY_FACT_TAG_NUMBER       :: u32(1) << 4
STURY_FACT_ANCHOR           :: u32(1) << 5
STURY_FACT_ALIAS            :: u32(1) << 6
STURY_FACT_INSTRUCTION      :: u32(1) << 7
STURY_FACT_INSTRUCTION_FOOT :: u32(1) << 8
STURY_FACT_DOCTYPE          :: u32(1) << 9
STURY_FACT_DIRECTIVE        :: u32(1) << 10
STURY_FACT_ATTRIBUTE        :: u32(1) << 11
STURY_FACT_NAMESPACE        :: u32(1) << 12
STURY_FACT_STYLE            :: u32(1) << 13
STURY_FACT_NAME             :: u32(1) << 14
STURY_FACT_CONTENT          :: u32(1) << 15
STURY_FACT_ABSENT           :: u32(1) << 16
STURY_FACTS_COMMENTS        :: STURY_FACT_COMMENT | STURY_FACT_COMMENT_INLINE | STURY_FACT_COMMENT_FOOT

Err_Code :: enum u32 {
	Ok             = 0,
	Invalid_Arg    = 1,
	Syntax         = 2,
	Budget         = 3,
	No_Memory      = 4,
	Unspellable    = 5,
	Schema_Invalid = 6,
	Edit_Refused   = 7,
	Query_Runtime  = 8,
	Stopped        = 9,
	Unsupported    = 10,
	Halted         = 11,
}

Err :: struct {
	code:    Err_Code,
	at:      u64,
	message: cstring,
}

Budget :: struct {
	depth:     u32,
	nodes:     u32,
	memory:    u64,
	steps:     u64,
	expansion: u64,
}

Arena :: struct {
	dyn:     mem.Dynamic_Arena,
	backing: runtime.Allocator,
}

Emit_Fn :: #type proc "c" (ctx: rawptr, bytes: [^]u8, n: c.size_t) -> bool
Jsonpath_Emit_Fn :: #type proc "c" (ctx: rawptr, bytes: [^]u8, n: c.size_t, norm_path: [^]u8, norm_path_len: c.size_t) -> bool

#assert(len(engine.Format_Id) == 24)
#assert(len(tape.Cap) == 6)
#assert(len(tape.Fact_Kind) == 17)
#assert(tape.COMMENTS == {.Comment, .Comment_Inline, .Comment_Foot})
#assert(STURY_FACTS_COMMENTS == (STURY_FACT_COMMENT | STURY_FACT_COMMENT_INLINE | STURY_FACT_COMMENT_FOOT))

#assert(size_of(Budget) == size_of(tape.Budget))
when size_of(rawptr) == 8 {
	#assert(size_of(Err) == 24)
	#assert(offset_of(Err, code) == 0)
	#assert(offset_of(Err, at) == 8)
	#assert(offset_of(Err, message) == 16)
}

// Rejects signed-negative-to-size_t wraparound and lengths that cannot fit safely in Odin `int`.
@(private)
MAX_C_LEN :: c.size_t(max(int) >> 1)

@(private)
c_bytes :: proc "contextless" (p: [^]u8, n: c.size_t) -> (out: []u8, ok: bool) {
	if n > MAX_C_LEN {
		return nil, false
	}
	if n == 0 {
		return nil, true
	}
	if p == nil {
		return nil, false
	}
	return p[:int(n)], true
}

@(private)
c_string :: proc "contextless" (p: [^]u8, n: c.size_t) -> (out: string, ok: bool) {
	b, valid := c_bytes(p, n)
	if !valid {
		return "", false
	}
	return string(b), true
}

// Explicit stable mappings between C ABI constants and internal Odin enums/bit_sets so
// reordering internal Odin enum variants can never silently break the C ABI.
@(private)
format_id_from_c :: proc "contextless" (v: u32) -> (id: engine.Format_Id, ok: bool) {
	switch v {
	case STURY_FORMAT_JSON:               return .Json, true
	case STURY_FORMAT_JSONC:              return .Jsonc, true
	case STURY_FORMAT_JSON5:              return .Json5, true
	case STURY_FORMAT_TOML_1_0:           return .Toml_1_0, true
	case STURY_FORMAT_TOML_1_1:           return .Toml_1_1, true
	case STURY_FORMAT_XML:                return .Xml, true
	case STURY_FORMAT_CSV:                return .Csv, true
	case STURY_FORMAT_TSV:                return .Tsv, true
	case STURY_FORMAT_PLAIN:              return .Plain, true
	case STURY_FORMAT_CBOR:               return .Cbor, true
	case STURY_FORMAT_CBOR_PREFERRED:     return .Cbor_Preferred, true
	case STURY_FORMAT_CBOR_DETERMINISTIC: return .Cbor_Deterministic, true
	case STURY_FORMAT_CBOR_LENGTH_FIRST:  return .Cbor_Length_First, true
	case STURY_FORMAT_YAML:               return .Yaml, true
	case STURY_FORMAT_YAML_MERGE:         return .Yaml_Merge, true
	case STURY_FORMAT_HTML:               return .Html, true
	case STURY_FORMAT_HTML_FRAGMENT:      return .Html_Fragment, true
	case STURY_FORMAT_MSGPACK:            return .Msgpack, true
	case STURY_FORMAT_MSGPACK_COMPACT:    return .Msgpack_Compact, true
	case STURY_FORMAT_ARROW:              return .Arrow, true
	case STURY_FORMAT_ARROW_STREAM:       return .Arrow_Stream, true
	case STURY_FORMAT_PARQUET:            return .Parquet, true
	case STURY_FORMAT_XLSX:               return .Xlsx, true
	case STURY_FORMAT_ODS:                return .Ods, true
	}
	return {}, false
}

@(private)
format_id_to_c :: proc "contextless" (id: engine.Format_Id) -> u32 {
	switch id {
	case .Json:               return STURY_FORMAT_JSON
	case .Jsonc:              return STURY_FORMAT_JSONC
	case .Json5:              return STURY_FORMAT_JSON5
	case .Toml_1_0:           return STURY_FORMAT_TOML_1_0
	case .Toml_1_1:           return STURY_FORMAT_TOML_1_1
	case .Xml:                return STURY_FORMAT_XML
	case .Csv:                return STURY_FORMAT_CSV
	case .Tsv:                return STURY_FORMAT_TSV
	case .Plain:              return STURY_FORMAT_PLAIN
	case .Cbor:               return STURY_FORMAT_CBOR
	case .Cbor_Preferred:     return STURY_FORMAT_CBOR_PREFERRED
	case .Cbor_Deterministic: return STURY_FORMAT_CBOR_DETERMINISTIC
	case .Cbor_Length_First:  return STURY_FORMAT_CBOR_LENGTH_FIRST
	case .Yaml:               return STURY_FORMAT_YAML
	case .Yaml_Merge:         return STURY_FORMAT_YAML_MERGE
	case .Html:               return STURY_FORMAT_HTML
	case .Html_Fragment:      return STURY_FORMAT_HTML_FRAGMENT
	case .Msgpack:            return STURY_FORMAT_MSGPACK
	case .Msgpack_Compact:    return STURY_FORMAT_MSGPACK_COMPACT
	case .Arrow:              return STURY_FORMAT_ARROW
	case .Arrow_Stream:       return STURY_FORMAT_ARROW_STREAM
	case .Parquet:            return STURY_FORMAT_PARQUET
	case .Xlsx:               return STURY_FORMAT_XLSX
	case .Ods:                return STURY_FORMAT_ODS
	}
	return FORMAT_UNKNOWN
}

@(private)
facts_to_u32 :: proc "contextless" (f: tape.Facts) -> (mask: u32) {
	if .Comment          in f { mask |= STURY_FACT_COMMENT }
	if .Comment_Inline   in f { mask |= STURY_FACT_COMMENT_INLINE }
	if .Comment_Foot     in f { mask |= STURY_FACT_COMMENT_FOOT }
	if .Tag              in f { mask |= STURY_FACT_TAG }
	if .Tag_Number       in f { mask |= STURY_FACT_TAG_NUMBER }
	if .Anchor           in f { mask |= STURY_FACT_ANCHOR }
	if .Alias            in f { mask |= STURY_FACT_ALIAS }
	if .Instruction      in f { mask |= STURY_FACT_INSTRUCTION }
	if .Instruction_Foot in f { mask |= STURY_FACT_INSTRUCTION_FOOT }
	if .Doctype          in f { mask |= STURY_FACT_DOCTYPE }
	if .Directive        in f { mask |= STURY_FACT_DIRECTIVE }
	if .Attribute        in f { mask |= STURY_FACT_ATTRIBUTE }
	if .Namespace        in f { mask |= STURY_FACT_NAMESPACE }
	if .Style            in f { mask |= STURY_FACT_STYLE }
	if .Name             in f { mask |= STURY_FACT_NAME }
	if .Content          in f { mask |= STURY_FACT_CONTENT }
	if .Absent           in f { mask |= STURY_FACT_ABSENT }
	return mask
}

@(private)
caps_to_u32 :: proc "contextless" (c_val: tape.Caps) -> (mask: u32) {
	if .Rewalk       in c_val { mask |= STURY_CAP_REWALK }
	if .Names_Ahead  in c_val { mask |= STURY_CAP_NAMES_AHEAD }
	if .Binary       in c_val { mask |= STURY_CAP_BINARY }
	if .Json_Numbers in c_val { mask |= STURY_CAP_JSON_NUMBERS }
	if .Walks_Alone  in c_val { mask |= STURY_CAP_WALKS_ALONE }
	if .Fold_Css     in c_val { mask |= STURY_CAP_FOLD_CSS }
	return mask
}

@(private)
copy_to_arena :: proc(a: ^Arena, data: []u8, out: ^[^]u8, out_len: ^c.size_t) -> bool {
	if len(data) == 0 {
		return true
	}
	copied, aerr := make([]u8, len(data), arena_allocator(a))
	if aerr != nil {
		return false
	}
	copy(copied, data)
	out^ = raw_data(copied)
	out_len^ = c.size_t(len(copied))
	return true
}

@(private)
budget_from_c :: proc "contextless" (b: ^Budget) -> tape.Budget {
	if b == nil {
		return {}
	}
	return {
		depth     = b.depth,
		nodes     = b.nodes,
		memory    = b.memory,
		steps     = b.steps,
		expansion = b.expansion,
	}
}

@(private)
arena_allocator :: #force_inline proc(a: ^Arena) -> runtime.Allocator {
	return mem.dynamic_arena_allocator(&a.dyn)
}

@(private)
arena_cstring :: proc(a: ^Arena, msg: string, fallback: cstring) -> cstring {
	if len(msg) == 0 || a == nil {
		return fallback
	}
	buf, aerr := make([]u8, len(msg) + 1, arena_allocator(a))
	if aerr != nil || len(buf) < len(msg) + 1 {
		return fallback
	}
	copy(buf, msg)
	buf[len(msg)] = 0
	return cstring(raw_data(buf))
}

@(private)
err_ok :: #force_inline proc "contextless" () -> Err {
	return {code = .Ok, at = tape.NO_BYTE, message = nil}
}

@(private)
err_static :: #force_inline proc "contextless" (code: Err_Code, msg: cstring, at := tape.NO_BYTE) -> Err {
	return {code = code, at = at, message = msg}
}

@(private)
tape_error_src :: proc "contextless" (bytes: []u8, id: engine.Format_Id) -> []u8 {
	if e, ok := engine.entry_of_id(id); ok && .Magic_Decomp_Collide not_in e.caps && engine.detect_compression(bytes) != .None {
		return nil
	}
	return bytes
}

@(private)
err_from_tape :: proc(a: ^Arena, e: tape.Error, src: []u8, fmt_handle: ^tape.Format) -> Err {
	buf: [256]u8
	msg := tape.error_message(buf[:], e, src, fmt_handle)
	switch v in e {
	case tape.Fault:
		return {code = .Syntax, at = v.at, message = arena_cstring(a, msg, "syntax error")}
	case tape.Exceeded:
		return {code = .Budget, at = v.at, message = arena_cstring(a, msg, "budget exceeded")}
	case runtime.Allocator_Error:
		return err_static(.No_Memory, "out of memory")
	case tape.Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, msg, "invalid option")}
	case tape.Piece_Gap:
		return {code = .Invalid_Arg, at = v.at, message = arena_cstring(a, msg, "piece gap")}
	}
	return err_static(.Syntax, "read error")
}

@(private)
err_from_write :: proc(a: ^Arena, e: ops_write.Error) -> Err {
	switch v in e {
	case ops_write.Refused:
		switch v.why {
		case .No_Spelling:
			return err_static(.Unspellable, "target format cannot spell value")
		case .Not_A_Table:
			return err_static(.Unspellable, "value is not a table")
		case .Row_Keys:
			return err_static(.Unspellable, "row keys do not match header")
		case .Partial:
			return err_static(.Unspellable, "cannot write partial document")
		case .Malformed:
			return err_static(.Unspellable, "malformed token sequence")
		}
		return err_static(.Unspellable, "write refused")
	case runtime.Allocator_Error:
		return err_static(.No_Memory, "out of memory")
	case tape.Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, v.option, "invalid write option")}
	case io.Error:
		return err_static(.Unspellable, "write error")
	}
	return err_static(.Unspellable, "write error")
}

@(private)
err_from_edit :: proc(a: ^Arena, e: edit.Error) -> Err {
	switch v in e {
	case edit.Refusal:
		return {code = .Edit_Refused, at = v.at, message = arena_cstring(a, v.detail, "edit refused")}
	case tape.Fault:
		return {code = .Syntax, at = v.at, message = arena_cstring(a, tape.fault_rule(v).message, "syntax error")}
	case tape.Exceeded:
		return {code = .Budget, at = v.at, message = "budget exceeded"}
	case tape.Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, v.option, "invalid edit option")}
	case runtime.Allocator_Error:
		return err_static(.No_Memory, "out of memory")
	}
	return err_static(.Edit_Refused, "edit refused")
}

// =========================================================================
// Version
// =========================================================================

@(export)
stury_version :: proc "c" () -> cstring {
	return STURY_VERSION
}

@(export)
stury_abi_version :: proc "c" () -> u32 {
	return STURY_ABI_VERSION
}

// =========================================================================
// Arena lifecycle
// =========================================================================

@(export)
stury_arena_new :: proc "c" () -> ^Arena {
	context = runtime.default_context()
	backing := runtime.default_allocator()
	a, err := new(Arena, backing)
	if err != nil {
		return nil
	}
	a.backing = backing
	mem.dynamic_arena_init(&a.dyn, backing, backing)
	return a
}

@(export)
stury_arena_reset :: proc "c" (a: ^Arena) {
	if a == nil {
		return
	}
	context = runtime.default_context()
	mem.dynamic_arena_reset(&a.dyn)
}

@(export)
stury_arena_free :: proc "c" (a: ^Arena) {
	if a == nil {
		return
	}
	context = runtime.default_context()
	backing := a.backing
	mem.dynamic_arena_destroy(&a.dyn)
	free(a, backing)
}

// =========================================================================
// Format lookup, detection, and capabilities
// =========================================================================

@(export)
stury_format_by_name :: proc "c" (name: [^]u8, n: c.size_t) -> u32 {
	s, ok := c_string(name, n)
	if !ok || len(s) == 0 {
		return FORMAT_UNKNOWN
	}
	entry, found := engine.format_by_name(s)
	if !found {
		return FORMAT_UNKNOWN
	}
	return format_id_to_c(entry.id)
}

@(export)
stury_format_of_path :: proc "c" (path: [^]u8, n: c.size_t) -> u32 {
	s, ok := c_string(path, n)
	if !ok || len(s) == 0 {
		return FORMAT_UNKNOWN
	}
	entry, _, found := engine.format_of_path(s)
	if !found {
		return FORMAT_UNKNOWN
	}
	return format_id_to_c(entry.id)
}

@(export)
stury_format_detect :: proc "c" (src: [^]u8, n: c.size_t) -> u32 {
	context = runtime.default_context()
	bytes, ok := c_bytes(src, n)
	if !ok || len(bytes) == 0 {
		return FORMAT_UNKNOWN
	}
	entry, _, found := engine.detect_format(bytes, runtime.default_allocator())
	if !found {
		return FORMAT_UNKNOWN
	}
	return format_id_to_c(entry.id)
}

@(export)
stury_format_caps :: proc "c" (fmt_id: u32) -> u32 {
	id, ok := format_id_from_c(fmt_id)
	if !ok {
		return 0
	}
	h := engine.format_handle_of_id(id)
	if h == nil {
		return 0
	}
	return caps_to_u32(h.caps)
}

@(export)
stury_format_facts :: proc "c" (fmt_id: u32) -> u32 {
	id, ok := format_id_from_c(fmt_id)
	if !ok {
		return 0
	}
	h := engine.format_handle_of_id(id)
	if h == nil {
		return 0
	}
	return facts_to_u32(h.facts)
}
