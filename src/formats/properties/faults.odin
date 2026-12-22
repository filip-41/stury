package properties

import "stury:lib/core/tape"

// Java `.properties` fault details, stored in `tape.Fault.detail`.
@(private)
Detail :: enum u8 {
	None,
	Cut_Utf8,     // `Truncated`: the text ends inside a UTF-8 sequence
	Invalid_Utf8, // `Bad_Char`: at the lead byte of an ill-formed UTF-8 sequence
	Bad_Escape,   // `Bad_Escape`: a malformed `\uXXXX` escape sequence or lone surrogate
	Cut_Escape,   // `Truncated`: an incomplete `\uXXXX` escape at EOF
}

// Java `.properties`'s `tape.Rules`, one rule per `Detail` in its order.
@(private, rodata)
RULES := tape.Rules{"properties", {
	{},
	tape.RULE_CUT_UTF8,
	tape.RULE_INVALID_UTF8,
	{"bad_escape", "Invalid \\u escape sequence"},
	{"cut_escape", "Incomplete \\u escape sequence"},
}}
