package hook

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Compile-time protocol connecting format walks to consumers (document builders, typed decoders, schema checkers,
// and the C ABI). Each walk is parameterized on its hook type so hook callbacks inline directly and unused
// capabilities compile away; pure validation uses `No_Hooks`.

// Control signal returned by a hook for each token.
Action :: enum u8 {
	Next,
	// On `.Array` or `.Object`: validate the container up to its matching `.End` without emitting inner tokens.
	// On `.Key`: validate the member's value without emitting value or `.End` tokens (facts between key and value
	// are still delivered). Treated as `.Next` on all other tokens. Requires `.Skips`.
	Skip,
	// On `.Array` or `.Object`: validate this container and the remainder of the input without further tokens.
	// Requires `.Skips`.
	Rest,
	// On `.Array` or `.Object`: record the full subtree through the hook's `Keeps` inner hook, then deliver the
	// container's `.End` to the outer hook. Requires `.Keeps`.
	Keep,
	// On `.Object`: record members through `Keeps` like `.Keep`, storing each nested container value as a single
	// stub node, then deliver `.End` to the outer hook. Requires `.Keeps`.
	Keep_Stubs,
	Stop, // end the walk immediately without reading further input
	// Returned by a `.Rooms` hook when its node buffer is full. The walk grows the buffer and retries the token.
	Grow,
}

// Optional hook capabilities. Walks gate capability-specific code behind `when` checks so unused paths compile out.
Capability :: enum u8 {
	Skips, // may return `.Skip` and `.Rest`
	Unspelled, // ignores number spelling flags, allowing walks to leave plain decimal `.Number` spelling at 0
	Levels, // maintains a per-open-container stack grown by the walk via `Protocol`'s `Levels`
	Rooms, // writes each token's node into a buffer checked and grown by the walk via `Protocol`'s `Rooms`
	Keeps, // may return `.Keep` and `.Keep_Stubs`, delegating inner tokens via `Protocol`'s `Keeps`
	Number_Blocks, // accepts batched numeric arrays from walks that parse numbers in bulk
	Walk, // re-enters the walk during callbacks via its `walk: rawptr` field
	// Inspects transient escape-length credits on escaped keys via `credit: u8`. When a walk scans an escaped key
	// whose decoded byte length is `t.n - u32(credit)` (and `credit > 0`), it sets `h.credit` immediately before
	// delivering the key token and clears `h.credit = 0` immediately after; `0` means no exact credit is known.
	Credits,
	// Skips object keys consistently by column position across rows of an array (e.g., CSV/TSV), allowing a
	// positional walk to drop skipped columns without emitting key tokens once learned from the first row. The walk
	// adds skipped cell counts to `dropped: u64` before `.End`, learns columns only while `alike: bool` is true, and
	// replays subsequent rows through `replay: Replay`.
	Columns,
	// Supports streaming input in windows, storing cross-window state in the walk's `piece` field and counting steps.
	Windows,
	// Omits key nodes from its `.Rooms` buffer (e.g., tabular rows sharing an external header). Requires `.Rooms`.
	Unkeyed,
	// Receives replayed `.Columns` rows as value tokens in column order with no keys (instead of `Replay.cells`),
	// answering `.Next` to each. Requires `.Columns`.
	Cell_Values,
	// Uses `Regs.b` as a pointer to the next `Expected_Key` in an object and advances `b` by `EXPECTED_STRIDE` on
	// match without side effects, allowing walks to match expected keys inline and skip emitting key tokens. Walks
	// may cache matched keys in the `Expected_Memo` referenced by `expected`.
	Expects,
}

Capabilities :: bit_set[Capability; u32]

// Number of leading columns tracked individually in a `.Columns` bitmask; bit 63 covers column 63 and beyond,
// capping the number of columns a replayed record can carry.
COLUMN_BITS :: 63

#assert(COLUMN_BITS + 1 == 8 * size_of(u64))

// State for replaying rows after the first in a `.Columns` walk. Before the first token, the walk sets `fixed` if
// every subsequent row emits the same columns in the same positions (or fails). A hook that reuses the first row's
// structure sets `replays` at row open and clears it at `.End`; between those, the walk writes each kept cell's
// value token into `cells` and tallies them in `given`.
Replay :: struct {
	fixed:   bool,
	replays: bool,
	cells:   []tape.Token,
	given:   int,
}

// Sentinel `Expected_Key.word` indicating no key is expected or the key cannot be matched unescaped.
NO_EXPECTED_KEY :: max(u64)

// Mask over a `tape.Token`'s second word selecting the bits compared by `.Expects` key matching:
// length (`n`), `kind`, `role`, and `SPELLING_DECODE`.
KEY_MASK :: u64(0xFFFF_FFFF) | u64(0xFFFF) << 32 | u64(tape.SPELLING_DECODE) << 48

// Pre-encoded key for `.Expects` fast-path matching: `word` is the unescaped key token's second word (or
// `NO_EXPECTED_KEY`), `head` holds the first up to 8 bytes (little-endian), and `tail` holds the last 8 bytes (or
// the active byte mask when `len <= 8`). Keys longer than 16 bytes still fall back to the hook after prefix/suffix checks.
Expected_Key :: struct {
	word, head, tail: u64,
}

#assert(size_of(Expected_Key) == 24)

// Returns true if any byte in little-endian word `w` requires a JSON escape (`< 0x20`, `'"'`, or `'\\'`).
@(private = "file")
has_escape8 :: #force_inline proc "contextless" (w: u64) -> bool {
	LO :: u64(0x0101010101010101)
	HI :: u64(0x8080808080808080)
	ctrl := (w - LO * 0x20) &~ w
	q := w ~ (LO * '"')
	s := w ~ (LO * '\\')
	return (ctrl | ((q - LO) &~ q) | ((s - LO) &~ s)) & HI != 0
}

// Packs `name` into an `Expected_Key` for fast unescaped key matching during a walk.
// Returns `{word = NO_EXPECTED_KEY}` when `name` exceeds `u32` length, is invalid UTF-8, or contains a byte that
// must be escaped in JSON (`"`, `\`, or control byte `< 0x20`).
expected_key :: proc "contextless" (name: string) -> Expected_Key {
	n := len(name)
	if u64(n) > u64(max(u32)) {
		return {word = NO_EXPECTED_KEY}
	}
	p := raw_data(name)
	HI :: u64(0x8080808080808080)
	if n <= 8 {
		if n == 0 {
			return {word = tape.key_word(0)}
		}
		head: u64
		if n == 8 {
			head = u64(intrinsics.unaligned_load((^u64le)(p)))
		} else {
			off := 0
			if n >= 4 {
				head = u64(intrinsics.unaligned_load((^u32le)(p)))
				off = 4
			}
			if (n & 2) != 0 {
				head |= u64(intrinsics.unaligned_load((^u16le)(p[off:]))) << (8 * uint(off))
				off += 2
			}
			if (n & 1) != 0 {
				head |= u64(p[off]) << (8 * uint(off))
			}
		}
		mask := ~u64(0) >> (64 - 8 * uint(n))
		// Unused high bytes are filled with 0xFF (`~mask`), which never triggers `has_escape8`.
		if has_escape8(head | ~mask) {
			return {word = NO_EXPECTED_KEY}
		}
		if (head & HI) != 0 && !kernel.utf8_valid(transmute([]u8)name) {
			return {word = NO_EXPECTED_KEY}
		}
		return {word = tape.key_word(u64(n)), head = head, tail = mask}
	}
	head := u64(intrinsics.unaligned_load((^u64le)(p)))
	tail := u64(intrinsics.unaligned_load((^u64le)(p[n - 8:])))
	if has_escape8(head) || has_escape8(tail) {
		return {word = NO_EXPECTED_KEY}
	}
	hi := (head | tail) & HI
	end := n - 8
	i := 8
	for i + 8 <= end {
		w := u64(intrinsics.unaligned_load((^u64le)(p[i:])))
		if has_escape8(w) {
			return {word = NO_EXPECTED_KEY}
		}
		hi |= w & HI
		i += 8
	}
	if i < end {
		// Safe because `i < end` implies `end >= 9`, so `[end - 8 : end]` is in bounds and overlaps only verified bytes.
		w := u64(intrinsics.unaligned_load((^u64le)(p[end - 8:])))
		if has_escape8(w) {
			return {word = NO_EXPECTED_KEY}
		}
		hi |= w & HI
	}
	if hi != 0 && !kernel.utf8_valid(transmute([]u8)name) {
		return {word = NO_EXPECTED_KEY}
	}
	return {word = tape.key_word(u64(n)), head = head, tail = tail}
}

// Whether key token `t` of the text at `base` (`n` bytes long) is the key record `k` packs: a plain string key of its
// length, with its bytes. A key of at most eight bytes is one load masked by `tail`, which needs eight bytes of the text
// from the key on, a longer one its first and last eight bytes, and past sixteen `rest` compares the middle out of line.
// Invariant for `#no_bounds_check`: when `KEY_MASK` matches `k.word`, `t` has `SPELLING_DECODE == 0`, so the walk
// guarantees `t.lo + u64(t.n) <= n`.
expected_hit :: #force_inline proc "contextless" (
	h: ^$H, k: ^$K, t: tape.Token, base: [^]u8, n: u64, $rest: proc "contextless" (h: ^H, k: ^K, p: [^]u8, n: u64) -> bool,
) -> bool #no_bounds_check {
	when ODIN_ENDIAN != .Little { #panic("expected_hit assumes little-endian Token layout") }
	if (transmute([2]u64)t)[1] & KEY_MASK != k.word { return false }
	p, kn := base[t.lo:], u64(t.n)
	if kn <= 8 { return t.lo + 8 <= n && (u64(intrinsics.unaligned_load((^u64le)(p))) ~ k.head) & k.tail == 0 }
	if u64(intrinsics.unaligned_load((^u64le)(p))) != k.head || u64(intrinsics.unaligned_load((^u64le)(p[kn - 8:]))) != k.tail { return false }
	return kn <= 16 || rest(h, k, p, kn)
}

// Whether the `n`-byte plain text key at `base[q:]` matches the `Expected_Key` at `b`.
// Pass `BOUND_CHECK = true` unless the caller guarantees 8 readable bytes past `q`.
expected_text_match :: #force_inline proc "contextless" (b: u64, base: [^]u8, src_len, q, n: u64, $BOUND_CHECK: bool) -> bool #no_bounds_check {
	e := (^Expected_Key)(uintptr(b))
	if e.word != tape.key_word(n) { return false }
	when BOUND_CHECK {
		if q + 8 > src_len { return false }
	}
	p := base[q:]
	if n <= 8 {
		return (u64(intrinsics.unaligned_load((^u64le)(p))) ~ e.head) & e.tail == 0
	}
	return n <= 16 && u64(intrinsics.unaligned_load((^u64le)(p))) == e.head && u64(intrinsics.unaligned_load((^u64le)(p[n - 8:]))) == e.tail
}

// Byte stride between consecutive `Expected_Key` entries in a `.Expects` hook's table.
EXPECTED_STRIDE :: 48

// Walk-managed memo table for `.Expects` hooks: each slot stores `(place, b)` so a key known to repeat the bytes
// seen at `place` can be accepted at the same `b` without re-comparing. Walks only read slots they wrote, so the
// table does not need zeroing before use.
Expected_Memo :: distinct [256][2]u64

// Type of every hook's `protocol` field: capability set `C`, plus `Levels`, `Rooms`, and `Keeps` descriptors (or
// `Unused` for capabilities not declared). Verified at compile time by `check`.
Protocol :: struct($C: Capabilities, $L, $R, $K: typeid) {}

// Placeholder type in `Protocol` for an unused `.Levels`, `.Rooms`, or `.Keeps` slot.
Unused :: struct {}

PROTOCOL_FIELD :: "protocol"

// Compile-time check verifying that hook type `H` satisfies every invariant of its declared `Protocol`.
check :: #force_inline proc "contextless" ($H: typeid) {
	#assert(intrinsics.type_has_field(H, PROTOCOL_FIELD), "a hook has a field `protocol: hook.Protocol(...)`")
	P :: intrinsics.type_field_type(H, PROTOCOL_FIELD)
	#assert(intrinsics.type_is_specialization_of(P, Protocol), "a hook's `protocol` field is a `hook.Protocol(...)`")
	C :: intrinsics.type_polymorphic_record_parameter_value(P, 0)
	L :: intrinsics.type_polymorphic_record_parameter_value(P, 1)
	R :: intrinsics.type_polymorphic_record_parameter_value(P, 2)
	K :: intrinsics.type_polymorphic_record_parameter_value(P, 3)
	#assert((.Levels in C) == intrinsics.type_is_specialization_of(L, Levels), "a hook has `.Levels` exactly when its protocol names `hook.Levels(held, grow)`")
	#assert(.Levels in C || L == Unused, "a hook without `.Levels` names `hook.Unused` for it")
	#assert((.Rooms in C) == intrinsics.type_is_specialization_of(R, Rooms), "a hook has `.Rooms` exactly when its protocol names `hook.Rooms(end, grow)`")
	#assert(.Rooms in C || R == Unused, "a hook without `.Rooms` names `hook.Unused` for it")
	#assert((.Keeps in C) == intrinsics.type_is_specialization_of(K, Keeps), "a hook has `.Keeps` exactly when its protocol names `hook.Keeps(Inner, of, whole, stubs)`")
	#assert(.Keeps in C || K == Unused, "a hook without `.Keeps` names `hook.Unused` for it")
	#assert(.Keeps not_in C || .Skips in C, "a hook with `.Keeps` has `.Skips`, as the walk reads its keeps where it reads its skips")
	#assert(.Number_Blocks not_in C || .Skips not_in C, "a hook with `.Number_Blocks` answers only `Next` and `Stop`, so it has no `.Skips`")
	#assert(.Walk not_in C || intrinsics.type_has_field(H, "walk"), "a hook with `.Walk` has a field `walk: rawptr`")
	#assert(.Credits not_in C || intrinsics.type_has_field(H, "credit"), "a hook with `.Credits` has a field `credit: u8`")
	#assert(.Unkeyed not_in C || .Rooms in C, "a hook with `.Unkeyed` has `.Rooms`, whose room it stores the other tokens in")
	#assert(.Columns not_in C || .Skips in C, "a hook with `.Columns` has `.Skips`, as it passes members by `Skip`")
	#assert(.Cell_Values not_in C || .Columns in C, "a hook with `.Cell_Values` has `.Columns`, whose replays it takes")
	when .Expects in C {
		#assert(intrinsics.type_field_type(H, "expected") == ^Expected_Memo, "a hook with `.Expects` has a field `expected: ^hook.Expected_Memo`")
	}
	when .Columns in C {
		when intrinsics.type_has_field(H, "dropped") {
			#assert(intrinsics.type_field_type(H, "dropped") == u64, "a hook with `.Columns` has a field `dropped: u64`")
		}
		when intrinsics.type_has_field(H, "alike") {
			#assert(intrinsics.type_field_type(H, "alike") == bool, "a hook with `.Columns` has a field `alike: bool`")
		}
		#assert(intrinsics.type_field_type(H, "replay") == Replay, "a hook with `.Columns` has a field `replay: Replay`")
	}
	when .Walk in C {
		#assert(intrinsics.type_field_type(H, "walk") == rawptr, "a hook's `walk` field is a `rawptr`")
	}
	when .Credits in C {
		#assert(intrinsics.type_field_type(H, "credit") == u8, "a hook's `credit` field is a `u8`")
	}
	when .Keeps in C {
		check(intrinsics.type_polymorphic_record_parameter_value(K, 0))
	}
}

// Descriptor for `.Levels`: `Held` reports current open-container stack capacity, and `Grow` expands it to at
// least `want` entries (receiving registers `s` and current offset `at` so hooks sharing a slab can grow their node
// buffer first), returning false on allocation failure. Callbacks take `rawptr` because a struct cannot name itself
// in its own protocol field.
Levels :: struct($Held: proc "contextless" (h: rawptr) -> int, $Grow: proc "contextless" (h: rawptr, want: int, s: ^Regs, at: u64) -> bool) {}

// Returns the open-container stack capacity of a `.Levels` hook `h`.
levels_held :: #force_inline proc "contextless" (h: ^$H) -> int {
	L :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 1)
	f := intrinsics.type_polymorphic_record_parameter_value(L, 0)
	return f(h)
}

// Grows the open-container stack of a `.Levels` hook `h` to hold at least `want` levels, returning false on OOM.
levels_grow :: #force_inline proc "contextless" (h: ^$H, want: int, s: ^Regs, at: u64) -> bool {
	L :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 1)
	f := intrinsics.type_polymorphic_record_parameter_value(L, 1)
	return f(h, want, s, at)
}

// Descriptor for `.Rooms`: hooks write each token's node to `Regs.a` inside a buffer ending at `End`. Walks check
// `Regs.a < End` before emitting a node (including inside `.Keeps` inner walks) and call `Grow` to reserve at least
// one more node at byte offset `at`, returning false on allocation or budget failure.
Rooms :: struct($End: proc "contextless" (h: rawptr) -> uintptr, $Grow: proc "contextless" (h: rawptr, s: ^Regs, at: u64) -> bool) {}

// Returns the one-past-the-end address of a `.Rooms` hook's node buffer.
rooms_end :: #force_inline proc "contextless" (h: ^$H) -> uintptr {
	R :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 2)
	f := intrinsics.type_polymorphic_record_parameter_value(R, 0)
	return f(h)
}

// Grows a `.Rooms` hook's node buffer for the token at offset `at`, returning false on failure.
rooms_grow :: #force_inline proc "contextless" (h: ^$H, s: ^Regs, at: u64) -> bool {
	R :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 2)
	f := intrinsics.type_polymorphic_record_parameter_value(R, 1)
	return f(h, s, at)
}

// Descriptor for `.Keeps`: when a hook returns `.Keep` or `.Keep_Stubs`, the walk switches to inner hook `Inner`
// (obtained via `Of`) using `Whole` or `Stubs`, then delivers the closing `.End` back to the outer hook.
Keeps :: struct($Inner: typeid, $Of: proc "contextless" (h: rawptr) -> rawptr, $Whole, $Stubs: proc "contextless" (h: rawptr, s: Regs, t: tape.Token) -> (Regs, Action)) {}

// Delivers token `t` to a `.Keeps` hook's inner hook, dispatching to `Stubs` when `STUBS` is true and `Whole` otherwise.
keeps_give :: #force_inline proc "contextless" (h: ^$H, s: Regs, t: tape.Token, $STUBS: bool) -> (Regs, Action) {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 3)
	IDX :: 3 when STUBS else 2
	f := intrinsics.type_polymorphic_record_parameter_value(K, IDX)
	return f(keeps_inner(h), s, t)
}

// Returns the inner hook pointer for a `.Keeps` hook `h`.
keeps_inner :: #force_inline proc "contextless" (h: ^$H) -> rawptr {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 3)
	f := intrinsics.type_polymorphic_record_parameter_value(K, 1)
	return f(h)
}

// Three registers threaded by value across token callbacks for per-token hot state (cursors, pointers, counts).
Regs :: struct {
	a, b, c: u64,
}

// No-op hook for pure validation; every callback compiles away.
No_Hooks :: struct {
	protocol: Protocol(NO_HOOKS_CAPS, Unused, Unused, Unused),
}

NO_HOOKS_CAPS :: Capabilities{.Number_Blocks}

no_hook :: #force_inline proc "contextless" (h: ^No_Hooks, s: Regs, t: tape.Token) -> (Regs, Action) {
	return s, .Next
}

// Hook used by record framing to capture a single map member key token and stop immediately.
Member_Key :: struct {
	protocol: Protocol(NO_HOOKS_CAPS, Unused, Unused, Unused),
	key:      tape.Token,
}

member_key_hook :: #force_inline proc "contextless" (h: ^Member_Key, s: Regs, t: tape.Token) -> (Regs, Action) {
	h.key = t
	return s, .Stop
}

// Packed walk outcome: bits 16..63 hold the byte offset, bits 8..15 hold fault detail, and bits 0..7 hold either
// 0 (complete), a `tape.Fault_Kind`, or a `WALK_*` code.
Walk_Result :: distinct u64

// Non-fault walk outcome codes above all `tape.Fault_Kind` values.
WALK_NODES :: u8(0xF9) // token/node count exceeded `Budget.nodes` without a `.Rooms` hook
WALK_EXPANSION :: u8(0xFA) // reference expansion exceeded `Budget.expansion`
WALK_MORE :: u8(0xFB) // reached end of current streaming window; more input expected
WALK_STEPS :: u8(0xFC) // container count exceeded `Budget.steps`
WALK_NO_MEMORY :: u8(0xFD) // allocator refused growth
WALK_STOPPED :: u8(0xFE) // hook returned `.Stop`
WALK_TOO_DEEP :: u8(0xFF) // nesting exceeded `Budget.depth`

#assert(int(max(tape.Fault_Kind)) < int(WALK_NODES))

walk_result :: #force_inline proc "contextless" (at: u64, outcome: u8, detail: u8 = 0) -> Walk_Result {
	return Walk_Result(at << 16 | u64(detail) << 8 | u64(outcome))
}

bad :: #force_inline proc "contextless" (at: int, kind: tape.Fault_Kind, detail: $D) -> Walk_Result {
	return walk_result(u64(at), u8(kind), u8(detail))
}

// Dispatches `keeps_give` for a runtime `stubs` flag.
keeps_give_dyn :: #force_inline proc "contextless" (h: ^$H, s: Regs, t: tape.Token, stubs: bool) -> (Regs, Action) {
	if stubs {
		return keeps_give(h, s, t, true)
	}
	return keeps_give(h, s, t, false)
}

// Grows a `.Rooms` hook when `t` needs a node slot and `s.a` reached `end^`, refreshing `end^`.
room_ensure :: #force_inline proc "contextless" (h: ^$H, s: ^Regs, t: tape.Token, end: ^uintptr, skip_key := false) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 0)
	when .Rooms in C {
		if t.kind != .End && t.role <= .Key && (!skip_key || t.role != .Key) && uintptr(s.a) >= end^ {
			grown := s^
			ok := rooms_grow(h, &grown, t.lo)
			s^ = grown
			if !ok {
				return false
			}
			end^ = rooms_end(h)
		}
	}
	return true
}

// Forwards `t` to a `.Keeps` hook's inner hook, growing its `.Rooms` buffer first when needed.
kept_emit :: #force_inline proc "contextless" (h: ^$H, s: ^Regs, t: tape.Token, stubs: bool, inner_end: ^uintptr = nil) -> (act: Action, ok: bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 0)
	when .Keeps in C {
		K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 3)
		Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
		IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, PROTOCOL_FIELD), 0)
		when .Rooms in IC {
			inner := (^Inner)(keeps_inner(h))
			cur_end := inner_end^ if inner_end != nil else rooms_end(inner)
			if !room_ensure(inner, s, t, &cur_end) {
				return .Stop, false
			}
			if inner_end != nil {
				inner_end^ = cur_end
			}
		}
		s^, act = keeps_give_dyn(h, s^, t, stubs)
		return act, act != .Stop
	} else {
		return .Next, true
	}
}

// Converts a `WALK_STOPPED` result to `WALK_STEPS` when `steps` (the remaining `Budget.steps` allowance) reached 0.
steps_result :: #force_inline proc "contextless" (r: Walk_Result, steps: u64) -> Walk_Result {
	if u8(r) == WALK_STOPPED && steps == 0 {
		return walk_result(u64(r) >> 16, WALK_STEPS)
	}
	return r
}

// Finalizes a walk result: applies `steps_result` under `LAX` and promotes `WALK_STOPPED` with `failed` to `WALK_NO_MEMORY`.
walk_finish :: #force_inline proc "contextless" (r: Walk_Result, failed: bool, steps: u64, $LAX: bool) -> Walk_Result {
	r := r
	when LAX {
		r = steps_result(r, steps)
	}
	if u8(r) == WALK_STOPPED && failed {
		return walk_result(u64(r) >> 16, WALK_NO_MEMORY)
	}
	return r
}

// Grows a `.Rooms` hook's node buffer for walk `w` at offset `at` and refreshes `w.rooms`.
@(cold)
rooms_need :: #force_no_inline proc "contextless" (w: ^$W, hs: ^Regs, at: u64) -> bool {
	H :: intrinsics.type_elem_type(intrinsics.type_field_type(W, "hooks"))
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, PROTOCOL_FIELD), 0)
	when .Rooms in C {
		if !rooms_grow(w.hooks, hs, at) {
			return false
		}
		w.rooms = rooms_end(w.hooks)
	}
	return true
}

// Unpacks `r` into its byte offset, error (nil on completion, `WALK_MORE`, or hook `.Stop`), and `stopped` flag.
walk_error :: proc "contextless" (r: Walk_Result, rules: ^tape.Rules) -> (at: u64, err: tape.Error, stopped: bool) {
	at = u64(r) >> 16
	switch u8(r) {
	case 0, WALK_MORE:
	case WALK_STOPPED:
		stopped = true
	case WALK_TOO_DEEP:
		err = tape.Exceeded{at = at, kind = .Depth}
	case WALK_STEPS:
		err = tape.Exceeded{at = at, kind = .Steps}
	case WALK_NODES:
		err = tape.Exceeded{at = at, kind = .Nodes}
	case WALK_EXPANSION:
		err = tape.Exceeded{at = at, kind = .Expansion}
	case WALK_NO_MEMORY:
		err = runtime.Allocator_Error.Out_Of_Memory
	case:
		err = tape.Fault{at = at, rules = rules, kind = tape.Fault_Kind(u8(r)), detail = u8(u64(r) >> 8)}
	}
	return
}
