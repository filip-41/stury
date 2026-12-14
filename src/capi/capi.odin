package capi

import "base:runtime"
import "core:c"
import "core:mem"
import "stury:engine"
import "stury:lib/core/tape"

// C99/C11 ABI core types, layout assertions, error/arena helpers, arena lifecycle, and format registry exports.
// Zero global mutable state, caller-arena-owned outputs and diagnostics, NULL/length-checked at every entry point,
// and never panics across FFI boundaries.

@(private = "file")
VERSION_DEFINE :: #config(STURY_VERSION, "0.4.4")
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
STURY_FORMAT_DOTENV             :: u32(24)
STURY_FORMAT_INI                :: u32(25)
STURY_FORMAT_HCL                :: u32(26)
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
STURY_FACT_TEMPLATE_SYNTAX  :: u32(1) << 17
STURY_FACT_FORMULA          :: u32(1) << 18
STURY_FACT_MERGE            :: u32(1) << 19
STURY_FACT_HIDDEN           :: u32(1) << 20
STURY_FACT_LINK             :: u32(1) << 21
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

#assert(len(engine.Format_Id) == 27)
#assert(len(tape.Cap) == 6)
#assert(len(tape.Fact_Kind) == 22)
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
@(private = "file")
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

@(private)
parse_input_and_format :: proc "contextless" (src: [^]u8, n: c.size_t, fmt_id: u32) -> (bytes: []u8, id: engine.Format_Id, err: Err) {
	ok: bool
	bytes, ok = c_bytes(src, n)
	if !ok {
		return nil, {}, err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	id, ok = format_id_from_c(fmt_id)
	if !ok {
		return nil, {}, err_static(.Invalid_Arg, "unknown format id")
	}
	return bytes, id, err_ok()
}

// Explicit stable mappings between C ABI constants and internal Odin enums/bit_sets so
// reordering internal Odin enum variants can never silently break the C ABI.
@(private = "file", rodata)
C_TO_FORMAT_ID := [27]engine.Format_Id {
	STURY_FORMAT_JSON               = .Json,
	STURY_FORMAT_JSONC              = .Jsonc,
	STURY_FORMAT_JSON5              = .Json5,
	STURY_FORMAT_TOML_1_0           = .Toml_1_0,
	STURY_FORMAT_TOML_1_1           = .Toml_1_1,
	STURY_FORMAT_XML                = .Xml,
	STURY_FORMAT_CSV                = .Csv,
	STURY_FORMAT_TSV                = .Tsv,
	STURY_FORMAT_PLAIN              = .Plain,
	STURY_FORMAT_CBOR               = .Cbor,
	STURY_FORMAT_CBOR_PREFERRED     = .Cbor_Preferred,
	STURY_FORMAT_CBOR_DETERMINISTIC = .Cbor_Deterministic,
	STURY_FORMAT_CBOR_LENGTH_FIRST  = .Cbor_Length_First,
	STURY_FORMAT_YAML               = .Yaml,
	STURY_FORMAT_YAML_MERGE         = .Yaml_Merge,
	STURY_FORMAT_HTML               = .Html,
	STURY_FORMAT_HTML_FRAGMENT      = .Html_Fragment,
	STURY_FORMAT_MSGPACK            = .Msgpack,
	STURY_FORMAT_MSGPACK_COMPACT    = .Msgpack_Compact,
	STURY_FORMAT_ARROW              = .Arrow,
	STURY_FORMAT_ARROW_STREAM       = .Arrow_Stream,
	STURY_FORMAT_PARQUET            = .Parquet,
	STURY_FORMAT_XLSX               = .Xlsx,
	STURY_FORMAT_ODS                = .Ods,
	STURY_FORMAT_DOTENV             = .Dotenv,
	STURY_FORMAT_INI                = .Ini,
	STURY_FORMAT_HCL                = .Hcl,
}

#assert(len(C_TO_FORMAT_ID) == len(engine.Format_Id))

@(private)
format_id_from_c :: #force_inline proc "contextless" (v: u32) -> (id: engine.Format_Id, ok: bool) {
	if v >= u32(len(C_TO_FORMAT_ID)) {
		return {}, false
	}
	return C_TO_FORMAT_ID[v], true
}

@(private = "file")
format_id_to_c :: proc "contextless" (id: engine.Format_Id) -> u32 {
	for mapped, code in C_TO_FORMAT_ID {
		if mapped == id {
			return u32(code)
		}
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
	if .Template_Syntax  in f { mask |= STURY_FACT_TEMPLATE_SYNTAX }
	if .Formula          in f { mask |= STURY_FACT_FORMULA }
	if .Merge            in f { mask |= STURY_FACT_MERGE }
	if .Hidden           in f { mask |= STURY_FACT_HIDDEN }
	if .Link             in f { mask |= STURY_FACT_LINK }
	return mask
}

@(private = "file")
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
prepare_arena_out :: proc "contextless" (a: ^Arena, out: ^[^]u8, out_len: ^c.size_t, dropped: ^u32) -> Err {
	if out != nil {
		out^ = nil
	}
	if out_len != nil {
		out_len^ = 0
	}
	if dropped != nil {
		dropped^ = 0
	}
	if a == nil {
		return err_static(.Invalid_Arg, "null arena")
	}
	if out == nil || out_len == nil {
		return err_static(.Invalid_Arg, "null output pointer")
	}
	return err_ok()
}

@(private)
finish_arena_out :: proc(a: ^Arena, data: []u8, drop: tape.Facts, out: ^[^]u8, out_len: ^c.size_t, dropped: ^u32) -> Err {
	if len(data) > 0 {
		copied, aerr := make([]u8, len(data), arena_allocator(a))
		if aerr != nil || len(copied) < len(data) {
			return err_static(.No_Memory, "out of memory")
		}
		copy(copied, data)
		out^ = raw_data(copied)
		out_len^ = c.size_t(len(copied))
	}
	if dropped != nil {
		dropped^ = facts_to_u32(drop)
	}
	return err_ok()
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
merge_budget :: proc "contextless" (base, override: tape.Budget) -> tape.Budget {
	b := base
	if override.depth != 0     { b.depth = override.depth }
	if override.nodes != 0     { b.nodes = override.nodes }
	if override.memory != 0    { b.memory = override.memory }
	if override.steps != 0     { b.steps = override.steps }
	if override.expansion != 0 { b.expansion = override.expansion }
	return b
}

@(private = "file")
arena_allocator :: #force_inline proc(a: ^Arena) -> runtime.Allocator {
	return mem.dynamic_arena_allocator(&a.dyn)
}

// Copies `parts` into one NUL-terminated string in `a`, replacing any embedded NUL bytes with `?`
// so C callers never observe an empty or silently truncated error diagnostic.
@(private)
arena_cstring_parts :: proc(a: ^Arena, parts: []string, fallback: cstring) -> cstring {
	if a == nil {
		return fallback
	}
	total := 0
	for p in parts {
		total += len(p)
	}
	if total == 0 {
		return fallback
	}
	buf, aerr := make([]u8, total + 1, arena_allocator(a))
	if aerr != nil || len(buf) < total + 1 {
		return fallback
	}
	pos := 0
	for p in parts {
		copy(buf[pos:], p)
		pos += len(p)
	}
	for i in 0 ..< total {
		if buf[i] == 0 {
			buf[i] = '?'
		}
	}
	buf[total] = 0
	return cstring(raw_data(buf))
}

@(private)
arena_cstring :: proc(a: ^Arena, msg: string, fallback: cstring) -> cstring {
	parts := [1]string{msg}
	return arena_cstring_parts(a, parts[:], fallback)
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
	if e, ok := engine.entry_of_id(id); ok && .Magic_Decomp_Collide not_in e.caps && engine.detect_compression(bytes, allow_weak = false) != .None {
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

// ---- Version

@(export)
stury_version :: proc "c" () -> cstring {
	return STURY_VERSION
}

@(export)
stury_abi_version :: proc "c" () -> u32 {
	return STURY_ABI_VERSION
}

// ---- Arena lifecycle

@(export)
stury_arena_new :: proc "c" () -> ^Arena {
	context = runtime.default_context()
	backing := runtime.default_allocator()
	a, err := new(Arena, backing)
	if err != nil || a == nil {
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

// ---- Format lookup, detection, and capabilities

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

@(private = "file")
format_handle_from_c :: proc "contextless" (fmt_id: u32) -> ^tape.Format {
	id, ok := format_id_from_c(fmt_id)
	return engine.format_handle_of_id(id) if ok else nil
}

@(export)
stury_format_caps :: proc "c" (fmt_id: u32) -> u32 {
	h := format_handle_from_c(fmt_id)
	return caps_to_u32(h.caps) if h != nil else 0
}

@(export)
stury_format_facts :: proc "c" (fmt_id: u32) -> u32 {
	h := format_handle_from_c(fmt_id)
	return facts_to_u32(h.facts) if h != nil else 0
}
