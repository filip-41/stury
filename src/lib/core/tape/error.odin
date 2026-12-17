package tape

import "base:runtime"
import "stury:lib/base/kernel"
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
// Positioned errors are prefixed with 1-based `line:col: ` (byte column after LF), or 0-based `byte N: ` for `.Binary`
// formats. Returns `""` when `err == nil`.
@(cold, require_results)
error_message :: #force_no_inline proc "contextless" (buf: []u8, err: Error, src: []u8, format: ^Format = nil) -> string {
	m := Message{buf = buf}
	binary := format != nil && .Binary in format.caps
	switch e in err {
	case Fault:
		if e.at != NO_BYTE {
			message_place(&m, src, e.at, binary)
		}
		r := fault_rule(e)
		message_text(&m, r.message)
		if e.at < u64(len(src)) && (r.code == "control_char" || r.code == "invalid_utf8") {
			hex := "0123456789ABCDEF"
			b := src[e.at]
			message_text(&m, " U+00" if r.code == "control_char" && b < 0x80 else " byte 0x")
			pair := [2]u8{hex[b >> 4], hex[b & 15]}
			message_text(&m, string(pair[:]))
		}
	case Exceeded:
		if e.at != NO_BYTE {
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
	off := int(min(at, u64(len(src))))
	head := src[:off]
	message_number(m, u64(kernel.count_byte(head, '\n')) + 1)
	message_text(m, ":")
	message_number(m, u64(off - (kernel.last_index_byte(head, '\n') + 1)) + 1)
	message_text(m, ": ")
}

@(private = "file")
SNIPPET_TAB_SPACES :: "    "
@(private = "file")
SNIPPET_TAB_WIDTH :: len(SNIPPET_TAB_SPACES)

// Formats a bounded two-line source snippet with a column-aligned `^` caret pointing at byte offset `at` in `src`:
//   <source line>
//   <spaces>^
// Expands tabs to 4 spaces, strips `\r\n`/`\n`, windows long lines around `at` with `...`, handles EOF
// (`at == u64(len(src))`), and returns `ok = false` for empty, binary, or non-UTF8 inputs (or if `buf` is too small).
@(cold, require_results)
error_snippet :: #force_no_inline proc "contextless" (buf: []u8, src: []u8, at: u64, max_cols := 120) -> (snippet: string, ok: bool) {
	if len(src) == 0 || at == NO_BYTE || len(buf) < 7 {
		return "", false
	}
	cap_cols := clamp(max_cols, 16, 4096) if max_cols > 0 else 120
	scan_limit := cap_cols * 4 + 32

	pos := int(min(at, u64(len(src))))
	if pos == len(src) && pos > 0 && src[pos - 1] == '\n' {
		pos -= 1
		if pos > 0 && src[pos - 1] == '\r' {
			pos -= 1
		}
	}

	scan_lo := pos
	for scan_lo > 0 && src[scan_lo - 1] != '\n' && pos - scan_lo < scan_limit {
		scan_lo -= 1
	}
	left_cut := scan_lo > 0 && src[scan_lo - 1] != '\n'
	if left_cut {
		for skipped := 0; skipped < 3 && scan_lo < pos && spell.is_continuation(src[scan_lo]); skipped += 1 {
			scan_lo += 1
		}
	}

	scan_hi := pos
	for scan_hi < len(src) && src[scan_hi] != '\n' && scan_hi - pos < scan_limit {
		scan_hi += 1
	}
	right_cut := scan_hi < len(src) && src[scan_hi] != '\n'
	if right_cut {
		scan_hi = trim_trailing_partial_utf8(src, scan_lo, scan_hi)
	}
	if !right_cut && scan_hi > scan_lo && scan_hi < len(src) && src[scan_hi] == '\n' && src[scan_hi - 1] == '\r' {
		scan_hi -= 1
	}
	if pos > scan_hi {
		pos = scan_hi
	}
	// Snap `pos` onto a UTF-8 codepoint boundary when it falls inside a multi-byte sequence.
	for pos > scan_lo && pos < scan_hi && spell.is_continuation(src[pos]) {
		pos -= 1
	}

	line := src[scan_lo:scan_hi]
	if !kernel.utf8_valid(line) {
		return "", false
	}

	rel_pos := pos - scan_lo
	ctrl_cnt, char_cnt, pre_cols, total_cols := 0, 0, 0, 0
	for i := 0; i < len(line); {
		b := line[i]
		if b == 0 {
			return "", false
		}
		step, w := 1, 1
		if b < 0x80 {
			if b == '\t' {
				w = SNIPPET_TAB_WIDTH
			} else if b < 0x20 || b == 0x7f {
				ctrl_cnt += 1
			}
		} else {
			step = spell.lead_width(b)
		}
		if i < rel_pos {
			pre_cols += w
		}
		total_cols += w
		char_cnt += 1
		i += step
	}
	if ctrl_cnt >= 2 && ctrl_cnt * 4 >= char_cnt {
		return "", false
	}

	has_left := left_cut
	has_right := right_cut
	win_lo := 0
	win_hi := total_cols
	if !left_cut && !right_cut && total_cols <= cap_cols {
		// Entire line fits cleanly within `cap_cols`.
	} else if !left_cut && pre_cols <= cap_cols - 4 {
		has_left = false
		has_right = true
		win_lo = 0
		win_hi = min(total_cols, cap_cols - 3)
	} else if !right_cut && total_cols - pre_cols <= cap_cols - 4 {
		has_left = true
		has_right = false
		win_hi = total_cols
		win_lo = max(0, total_cols - (cap_cols - 3))
	} else {
		has_left = true
		has_right = true
		avail := max(cap_cols - 6, 4)
		win_lo = max(0, pre_cols - avail / 2)
		win_hi = min(total_cols, win_lo + avail)
		if win_hi - win_lo < avail && win_lo > 0 {
			win_lo = max(0, win_hi - avail)
		}
	}

	caret_col := (3 if has_left else 0) + clamp(pre_cols - win_lo, 0, win_hi - win_lo)

	n := 0
	if !buf_put(buf, &n, "  ") || (has_left && !buf_put(buf, &n, "...")) {
		return "", false
	}

	col := 0
	for i := 0; i < len(line); {
		step := spell.lead_width(line[i])
		if line[i] == '\t' {
			lo_k := max(win_lo - col, 0)
			hi_k := min(win_hi - col, SNIPPET_TAB_WIDTH)
			spaces := SNIPPET_TAB_SPACES
			if hi_k > lo_k && !buf_put(buf, &n, spaces[:hi_k - lo_k]) {
				return "", false
			}
			col += SNIPPET_TAB_WIDTH
		} else {
			if col >= win_lo && col < win_hi {
				b := line[i]
				s := "?" if step == 1 && (b < 0x20 || b == 0x7f) else string(line[i:i + step])
				if !buf_put(buf, &n, s) {
					return "", false
				}
			}
			col += 1
		}
		i += step
	}

	if has_right && !buf_put(buf, &n, "...") {
		return "", false
	}
	if caret_col + 5 > len(buf) - n {
		return "", false
	}
	buf[n], buf[n + 1], buf[n + 2] = '\n', ' ', ' '
	n += 3
	for k in 0 ..< caret_col {
		buf[n + k] = ' '
	}
	n += caret_col
	buf[n], buf[n + 1] = '^', '\n'
	n += 2
	return string(buf[:n]), true
}

@(private = "file", cold)
buf_put :: proc "contextless" (buf: []u8, n: ^int, s: string) -> bool {
	if len(s) > len(buf) - n^ {
		return false
	}
	copy(buf[n^:], s)
	n^ += len(s)
	return true
}

@(private = "file", cold)
trim_trailing_partial_utf8 :: proc "contextless" (src: []u8, lo, hi: int) -> int {
	// Walk back at most 3 bytes from `hi` to find any multi-byte leader cut short by the scan cap.
	k := hi
	back := 0
	for k > lo && back < 3 {
		k -= 1
		back += 1
		b := src[k]
		if !spell.is_continuation(b) {
			// A lead byte no character starts with is left in, so the snippet is refused.
			need := spell.lead_width(b) if b >= 0xC2 && b <= 0xF4 else 0
			if need > 0 && k + need > hi {
				return k
			}
			break
		}
	}
	return hi
}
