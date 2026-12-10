package dotenv

import "stury:lib/core/hook"
import "stury:lib/core/tape"

// dotenv's detail of a fault, in `tape.Fault.detail`.
@(private)
Detail :: enum u8 {
	None,
	Cut_Utf8,        // `Truncated`: the text ends inside a UTF-8 sequence
	Invalid_Utf8,    // `Bad_Char`: at the lead byte of an ill-formed UTF-8 sequence
	Open_String,     // `Truncated`: a quoted string the text never closes
	Bad_Escape,      // `Bad_Escape`: an invalid `\uXXXX` escape sequence in a double-quoted value
	Expected_Key,    // `Bad_Char`: a variable name was expected at the start of an entry
	Invalid_Key,     // `Bad_Char`: an invalid character inside a variable name
	Expected_Equals, // `Bad_Char`: `=` was expected after a variable name
	After_Value,     // `Bad_Char`: unexpected non-comment text after a closing quote
}

// dotenv's `tape.Rules`, one rule per `Detail` in its order.
@(private, rodata)
RULES := tape.Rules{"dotenv", {
	{},
	{"cut_utf8", "Unfinished UTF-8 sequence"},
	{"invalid_utf8", "Invalid UTF-8"},
	{"open_string", "Unfinished quoted value"},
	{"bad_escape", "Invalid escape sequence"},
	{"expected_key", "Expected a variable name"},
	{"invalid_key", "Invalid character in variable name"},
	{"expected_equals", "Expected ="},
	{"after_value", "Unexpected text after quoted value"},
}}

// A scanner's verdict on what it read, a walk result: 0 for none, else the fault.
@(private)
Verdict :: hook.Walk_Result

@(private)
bad :: #force_inline proc "contextless" (at: int, kind: tape.Fault_Kind, detail: Detail) -> Verdict {
	return hook.walk_result(u64(at), u8(kind), u8(detail))
}
