package tape

import "base:runtime"
import "stury:lib/base/spell"

// Resource limits for a single read, schema check, or query. Zero means unlimited,
// except `depth` and `expansion` which fall back to `DEFAULT_DEPTH` and `default_expansion`.
Budget :: struct {
	depth:     u32, // maximum nesting depth (0 = `DEFAULT_DEPTH`)
	nodes:     u32, // maximum nodes a build may retain
	// Memory cap counted per allocator block. Parallel builds (`Options.runner`) account for each worker's
	// allocations separately, so a parallel build may fit under a cap that a single-threaded build exceeds.
	memory:    u64,
	steps:     u64, // work counter (containers opened, regex backtracks, schema branches, evaluator steps)
	// Maximum expanded bytes from references (XML entities, YAML aliases), including nested expansions
	// (0 = `default_expansion(len(src))`).
	expansion: u64,
}
#assert(size_of(Budget) == 32)

// Identifies which `Budget` limit an `Exceeded` error hit.
Budget_Kind :: enum u8 {
	None,
	Depth,
	Nodes,
	Memory,
	Steps,
	Expansion,
}

// Default maximum nesting depth when `Budget.depth` is 0.
DEFAULT_DEPTH :: 10_000

// Default ceiling for uncompressed columnar/codec payloads when `Budget.memory` is 0.
@(private)
DEFAULT_MAX_DECOMP_BYTES :: u64(256 * 1024 * 1024)

// Default metadata allocation cap when `Budget.memory` is 0 (64 MiB).
@(private)
DEFAULT_MAX_META_BYTES :: u64(64 * 1024 * 1024)

// Returns `budget.memory` when non-zero, else `DEFAULT_MAX_DECOMP_BYTES`.
@(require_results)
effective_decomp_limit :: #force_inline proc "contextless" (budget: Budget) -> u64 {
	return budget.memory if budget.memory > 0 else DEFAULT_MAX_DECOMP_BYTES
}

// Charges `add` bytes of metadata memory against `budget.memory` (or `DEFAULT_MAX_META_BYTES`).
@(require_results)
charge_meta_mem :: #force_inline proc "contextless" (used: ^u64, add: u64, budget: Budget, at: u64) -> Error {
	lim := budget.memory if budget.memory > 0 else DEFAULT_MAX_META_BYTES
	if add > max(u64) - used^ || used^ + add > lim {
		return Exceeded{at = at, kind = .Memory}
	}
	used^ += add
	return nil
}

// Default reference-expansion cap for an `n`-byte input: `max(1 MiB, 100 * n)` (saturating).
@(require_results)
default_expansion :: proc "contextless" (n: u64) -> u64 {
	return max(1 << 20, n * 100 if n <= max(u64) / 100 else max(u64))
}

// Returns `base` with each non-zero limit from `override` applied on top.
@(require_results)
merge_budget :: proc "contextless" (base, override: Budget) -> Budget {
	b := base
	if override.depth != 0     { b.depth = override.depth }
	if override.nodes != 0     { b.nodes = override.nodes }
	if override.memory != 0    { b.memory = override.memory }
	if override.steps != 0     { b.steps = override.steps }
	if override.expansion != 0 { b.expansion = override.expansion }
	return b
}

// Sentinel byte offset for errors not tied to a specific input position.
NO_BYTE :: max(u64)

// Error returned when a `Budget` limit is exceeded.
Exceeded :: struct {
	at:   u64, // offending byte offset, or `NO_BYTE` when no single offset applies (e.g. memory)
	kind: Budget_Kind,
}

// Why a text failed to parse. Exceeded budget limits and failed allocations are not faults.
// Packed into the low byte of `hook.Walk_Result` (`0` = `.None`, high values `0xFA..0xFF` reserved for walk sentinels).
Fault_Kind :: enum u8 {
	None,
	Truncated, // the text ends inside a construct, or a quoted cell never closes
	Bad_Char, // a byte that cannot continue the text, or invalid UTF-8
	Bad_Escape, // an undefined escape, or a lone surrogate half
	Bad_Number, // the byte that breaks a number
	Too_Wide, // a token wider than 32 bits, or a record past its size limit
	Bad_Width, // a record wider or narrower than the first
	Duplicate_Key, // a repeated key under a refusing duplicate policy
	Refused, // a value a typed read's type does not take, which its detail names
}

// Syntax or semantic parse error with its source byte offset and format-specific rule detail.
Fault :: struct {
	at:     u64,
	rules:  ^Rules,
	kind:   Fault_Kind,
	detail: u8, // index into `rules.details` (0 = use generic `Fault_Kind` rule)
}

// Static table of fault rules for one format. `details[0]` is unused; `details[d]` describes detail code `d`.
Rules :: struct {
	format:  string,
	details: []Rule,
}

Rule :: struct {
	code:    string, // stable identifier for programmatic matching
	message: string, // human-readable description (subject to wording changes)
}

// Error returned when a caller passes an unsupported option name.
Bad_Option :: struct {
	option: string,
}

// Top-level library error union.
Error :: union {
	Fault,
	runtime.Allocator_Error,
	Exceeded,
	Piece_Gap,
	Bad_Option,
}

// Plain-data byte copy that breaks stack-provenance tracking for errors flowing from callback/sink paths.
// Required on pinned Odin bf8d7f893: removing it triggers escape-analysis errors in engine/exec*.odin,
// stury/{query,sq,driver}.odin, and cli/query_fast.odin (`may refer to the stack memory of ...`).
@(require_results)
error_detached :: #force_no_inline proc "contextless" (e: Error) -> Error {
	buf := transmute([size_of(Error)]u8)e
	return transmute(Error)buf
}
when size_of(uintptr) == 8 {
	#assert(size_of(Exceeded) == 16)
	#assert(size_of(Fault) == 24)
	#assert(size_of(Error) == 40)
}

@(private = "file", rodata)
KIND_RULES := [Fault_Kind]Rule {
	.None          = {"none", "No fault"},
	.Truncated     = {"truncated", "Unfinished input"},
	.Bad_Char      = {"bad_char", "Unexpected character"},
	.Bad_Escape    = {"bad_escape", "Invalid escape"},
	.Bad_Number    = {"bad_number", "Invalid number"},
	.Too_Wide      = {"too_wide", "Token is longer than 4 GiB"},
	.Bad_Width     = {"bad_width", "Record width differs from the first record"},
	.Duplicate_Key = {"duplicate_key", "Duplicate key"},
	.Refused       = {"refused", "Value not taken by the type"},
}

// Shared fault rules reused across format rule tables.
RULE_INVALID_UTF8 :: Rule{"invalid_utf8", "Invalid UTF-8"}
RULE_CUT_UTF8     :: Rule{"cut_utf8", "Unfinished UTF-8 sequence"}
RULE_LONE_CR      :: Rule{"lone_cr", "Carriage return not before a line feed"}

@(private = "file", rodata)
BUDGET_MESSAGES := [Budget_Kind]string {
	.None      = "Exceeds limit",
	.Depth     = "Exceeds the depth limit",
	.Nodes     = "Exceeds the node limit",
	.Memory    = "Exceeds the memory limit",
	.Steps     = "Exceeds the step limit",
	.Expansion = "Exceeds the expansion limit",
}

@(private = "file", rodata)
ALLOCATOR_MESSAGES := [runtime.Allocator_Error]string {
	.None                 = "",
	.Out_Of_Memory        = "Out of memory",
	.Invalid_Pointer      = "Invalid pointer",
	.Invalid_Argument     = "Invalid allocator argument",
	.Mode_Not_Implemented = "Allocator mode not implemented",
}

// Returns the format-specific rule for fault `f`, falling back to its generic `Fault_Kind` rule.
@(cold, require_results)
fault_rule :: proc "contextless" (f: Fault) -> Rule {
	if f.detail != 0 && f.rules != nil && int(f.detail) < len(f.rules.details) {
		return f.rules.details[f.detail]
	}
	return KIND_RULES[f.kind if f.kind <= max(Fault_Kind) else .None]
}

// Formats `err` into `buf` (truncated to `len(buf)`) for an input `src` of `format`.
// Positioned errors are prefixed with 1-based `line:col: ` (UTF-8 scalar column after LF), or 0-based `byte N: ` for `.Binary`
// formats, unless `include_place` is false. Returns `""` when `err == nil`.
@(cold, require_results)
error_message :: #force_no_inline proc "contextless" (buf: []u8, err: Error, src: []u8, format: ^Format = nil, include_place := true) -> string {
	m := Message{buf = buf}
	binary := format != nil && .Binary in format.caps
	switch e in err {
	case Fault:
		if include_place && e.at != NO_BYTE {
			message_place(&m, src, e.at, binary)
		}
		r := fault_rule(e)
		message_text(&m, r.message)
		if e.at < u64(len(src)) && (r.code == "control_char" || r.code == "invalid_utf8") {
			b := src[e.at]
			message_text(&m, " U+00" if r.code == "control_char" && b < 0x80 else " byte 0x")
			pair := [2]u8{spell.HEX_UPPER[b >> 4], spell.HEX_UPPER[b & 15]}
			message_text(&m, string(pair[:]))
		}
	case Exceeded:
		if include_place && e.at != NO_BYTE {
			message_place(&m, src, e.at, binary)
		}
		message_text(&m, BUDGET_MESSAGES[e.kind if e.kind <= max(Budget_Kind) else .None])
	case runtime.Allocator_Error:
		message_text(&m, ALLOCATOR_MESSAGES[e if e <= max(runtime.Allocator_Error) else .None])
	case Piece_Gap:
		message_text(&m, "The window holds bytes ")
		message_number(&m, e.from)
		message_text(&m, " to ")
		message_number(&m, e.to)
		message_text(&m, ", the read needs ")
		message_number(&m, e.keep)
		message_text(&m, " to ")
		message_number(&m, e.at)
	case Bad_Option:
		message_text(&m, "Option not taken: ")
		message_text(&m, e.option)
	}
	return string(m.buf[:m.n])
}

@(private = "file")
Message :: struct {
	buf: []u8,
	n:   int,
}

@(private = "file", cold)
message_text :: #force_no_inline proc "contextless" (m: ^Message, s: string) {
	k := copy(m.buf[m.n:], s)
	m.n += k
}

@(private = "file", cold)
message_number :: proc "contextless" (m: ^Message, v: u64) {
	digits: [24]u8 = ---
	n := spell.put_u64(&digits[0], v)
	message_text(m, string(digits[:n]))
}

// Writes `line:col: ` for byte `at` of `src` (clamped to `len(src)`), or `byte at: ` when `binary` is true.
@(private = "file", cold)
message_place :: proc "contextless" (m: ^Message, src: []u8, at: u64, binary: bool) {
	if binary {
		message_text(m, "byte ")
		message_number(m, at)
		message_text(m, ": ")
		return
	}
	pl := stateless_place(src, nil, min(at, u64(len(src))), at, 0, 1)
	message_number(m, pl.line)
	message_text(m, ":")
	message_number(m, pl.col)
	message_text(m, ": ")
}
