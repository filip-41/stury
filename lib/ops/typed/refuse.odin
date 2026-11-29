package typed

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// A value the read's type does not take ends the read with `tape.Fault{kind = .Refused}`, whose detail is a `Typed_Refusal`.
// The walk still judges the rest of the text, with no more tokens kept, so a text that is not one of its format fails as
// its validate does, and its fault is the read's error.

// Why a typed read refused a value, the detail of its fault.
Typed_Refusal :: enum u8 {
	None,
	Expected_Integer,
	Expected_Number,
	Expected_String,
	Expected_Bool,
	Expected_Object,
	Expected_Array,
	Expected_Name, // an enum's member by its name
	Expected_Date_Time,
	Above_Maximum, // a number past the largest value its type holds
	Below_Minimum,
	Not_A_Member, // a name or value no member of the enum has
	Too_Few, // a fixed array's elements
	Too_Many,
	Missing_Field, // a `required` member absent from its object, named by the path's last step
	Unknown_Field, // a key the type does not name, under `refuse_unknown`
	No_Arm, // a value no arm of the union takes
	Bad_Date_Time, // a string that is no RFC 3339 date-time with an offset
	Out_Of_Range, // a date-time `time.Time` does not hold
}

// Exhaustive rule table indexed by `Typed_Refusal` so adding an enumerator without a rule is a compile error.
@(private = "file")
RULE_DETAILS :: [Typed_Refusal]tape.Rule{
	.None               = {},
	.Expected_Integer   = {"expected_integer", "Expected an integer"},
	.Expected_Number    = {"expected_number", "Expected a number"},
	.Expected_String    = {"expected_string", "Expected a string"},
	.Expected_Bool      = {"expected_bool", "Expected a boolean"},
	.Expected_Object    = {"expected_object", "Expected an object"},
	.Expected_Array     = {"expected_array", "Expected an array"},
	.Expected_Name      = {"expected_name", "Expected an enum member's name"},
	.Expected_Date_Time = {"expected_date_time", "Expected a date-time"},
	.Above_Maximum      = {"above_maximum", "Number above the type's maximum"},
	.Below_Minimum      = {"below_minimum", "Number below the type's minimum"},
	.Not_A_Member       = {"not_a_member", "Not a member of the enum"},
	.Too_Few            = {"too_few", "Fewer elements than the array holds"},
	.Too_Many           = {"too_many", "More elements than the array holds"},
	.Missing_Field      = {"missing_field", "Required field missing"},
	.Unknown_Field      = {"unknown_field", "Field not in the type"},
	.No_Arm             = {"no_arm", "No union arm takes the value"},
	.Bad_Date_Time      = {"bad_date_time", "Invalid RFC 3339 date-time"},
	.Out_Of_Range       = {"out_of_range", "Date-time out of range"},
}

@(rodata)
RULES := tape.Rules{"typed", {
	int(Typed_Refusal.None)               = RULE_DETAILS[.None],
	int(Typed_Refusal.Expected_Integer)   = RULE_DETAILS[.Expected_Integer],
	int(Typed_Refusal.Expected_Number)    = RULE_DETAILS[.Expected_Number],
	int(Typed_Refusal.Expected_String)    = RULE_DETAILS[.Expected_String],
	int(Typed_Refusal.Expected_Bool)      = RULE_DETAILS[.Expected_Bool],
	int(Typed_Refusal.Expected_Object)    = RULE_DETAILS[.Expected_Object],
	int(Typed_Refusal.Expected_Array)     = RULE_DETAILS[.Expected_Array],
	int(Typed_Refusal.Expected_Name)      = RULE_DETAILS[.Expected_Name],
	int(Typed_Refusal.Expected_Date_Time) = RULE_DETAILS[.Expected_Date_Time],
	int(Typed_Refusal.Above_Maximum)      = RULE_DETAILS[.Above_Maximum],
	int(Typed_Refusal.Below_Minimum)      = RULE_DETAILS[.Below_Minimum],
	int(Typed_Refusal.Not_A_Member)       = RULE_DETAILS[.Not_A_Member],
	int(Typed_Refusal.Too_Few)            = RULE_DETAILS[.Too_Few],
	int(Typed_Refusal.Too_Many)           = RULE_DETAILS[.Too_Many],
	int(Typed_Refusal.Missing_Field)      = RULE_DETAILS[.Missing_Field],
	int(Typed_Refusal.Unknown_Field)      = RULE_DETAILS[.Unknown_Field],
	int(Typed_Refusal.No_Arm)             = RULE_DETAILS[.No_Arm],
	int(Typed_Refusal.Bad_Date_Time)      = RULE_DETAILS[.Bad_Date_Time],
	int(Typed_Refusal.Out_Of_Range)       = RULE_DETAILS[.Out_Of_Range],
}}

// The action a refused read answers token `t` with: a key's member and a container are passed, as the walk judges
// them with no token.
@(private)
dead_action :: #force_inline proc "contextless" (t: tape.Token) -> hook.Action {
	if t.role == .Key {
		return .Skip
	}
	return .Rest if t.kind == .Object || t.kind == .Array else .Next
}

// Byte offset of the first byte of token `t`: subtracts opening delimiter bytes (`Format.bounds`) for scalar tokens
// (`t.kind < .Array`, e.g. quotes or CBOR headers) while container openers already start at `t.lo`.
@(private)
token_start :: #force_inline proc "contextless" (h: ^Reader, t: tape.Token) -> u64 {
	head: u8
	if t.kind < .Array {
		head, _ = h.format.bounds(h.base[:h.len], t)
	}
	return t.lo - min(t.lo, u64(head))
}

// Refuses value token `t` at its opening byte (`token_start`) with `detail`.
@(private, cold)
refuse_value :: #force_no_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, detail: Typed_Refusal) -> (hook.Regs, hook.Action) {
	s := s
	return refuse_at(h, s, t, detail, token_start(h, t), h.sp, &s)
}

// Ends the read with `.Out_Of_Memory` at token `t`.
// Precondition: when `h.outer != nil` (inside `wrapped` / `positional`), `h.sp` must still refer to the container
// frame outside the active wrapper (any half-opened child frame must be popped before calling `refuse_memory`).
@(private, cold)
refuse_memory :: #force_no_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if .Dead not_in h.flags {
		h.err = runtime.Allocator_Error.Out_Of_Memory
		settle_open(h, h.outer^ if h.outer != nil else s, h.sp)
		h.flags += {.Dead}
	}
	h.sp = 1
	return dead_regs(), dead_action(t)
}

// Ends the read with refusal `detail` at byte `at`, the first refusal it meets. `n` frames are open, and the path to the
// value refused steps into each one's child, the last one's by the registers `leaf` when not nil, and then to member
// `name` when `has_name || name != ""`. Same `h.outer` depth precondition as `refuse_memory` when `n == h.sp`.
@(private, cold)
refuse_at :: #force_no_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, detail: Typed_Refusal, at: u64, n: int, leaf: ^hook.Regs, name := "", has_name := false) -> (hook.Regs, hook.Action) {
	if .Dead not_in h.flags {
		h.err = tape.Fault{at = at, rules = &RULES, kind = .Refused, detail = u8(detail)}
		s, leaf := s, leaf
		if h.outer != nil && n == h.sp {
			s = h.outer^
			if leaf != nil {
				leaf = h.outer
			}
		}
		if h.path != nil {
			fill_path(h, n, leaf, name, has_name)
		}
		settle_open(h, s, n)
		h.flags += {.Dead}
	}
	h.sp = 1
	return dead_regs(), dead_action(t)
}

// Fills `Unmarshal_Options.path` with the steps from the target's root through the `n` frames open, as `refuse_at`
// takes them. Returns early on the first allocator failure so `h.path` always holds a valid prefix.
@(private = "file")
fill_path :: proc "contextless" (h: ^Reader, n: int, leaf: ^hook.Regs, name: string, has_name: bool) {
	context = h.ctx
	context.allocator = h.caller
	clear(h.path)
	for k in 1 ..< n {
		child: hook.Regs
		if k + 1 < n {
			f := &h.frames[k + 1]
			child = {f.a, f.b, f.c}
		} else if leaf != nil {
			child = leaf^
		} else {
			break
		}
		f := &h.frames[k]
		owner := frame_owner(f)
		step: tape.Step
		has_step := false
		#partial switch owner.kind {
		case .Struct, .Required:
			// A struct read by position steps to its element by index, as the text holds an array.
			if r := (^Record)(uintptr(child.b) - size_of(Record)); r.kind == .Position {
				step, has_step = tape.Index(f.run - 1), true
			} else {
				step, has_step = tape.Name(member_name(h, &h.plan.meta[r.meta])), true
			}
		case .Slice, .Dynamic, .Array:
			step, has_step = tape.Index((child.c - u64(uintptr(f.data))) / u64(h.plan.meta[owner.meta].size)), true
		case .Bit_Set:
			step, has_step = tape.Index(f.run), true
		case .Map:
			if k < len(h.map_keys) && h.map_keys[k].role == .Key {
				step, has_step = tape.Name(key_span(h, h.map_keys[k])), true
			}
		}
		if has_step {
			if _, err := append(h.path, step); err != nil {
				return
			}
		}
	}
	if has_name || name != "" {
		_, _ = append(h.path, tape.Name(name))
	}
}

// The name a path gives member `m`: its key, or its Odin name when the key is one the plan spelled and the read made
// the plan, which it frees on return.
@(private)
member_name :: proc "contextless" (h: ^Reader, m: ^Meta) -> string {
	lo, n := uintptr(raw_data(h.plan.strings)), uintptr(len(h.plan.strings))
	if .Made in h.flags && uintptr(raw_data(m.name)) - lo < n {
		return m.field
	}
	return m.name
}
