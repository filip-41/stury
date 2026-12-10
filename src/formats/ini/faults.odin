package ini

import "stury:lib/core/hook"
import "stury:lib/core/tape"

// INI fault details carried in `tape.Fault.detail` and described by `RULES`.

@(private)
Detail :: enum u8 {
	None,
	Cut_Utf8,           // `Truncated`: the text ends inside a UTF-8 sequence
	Invalid_Utf8,       // `Bad_Char`: lead byte of an ill-formed UTF-8 sequence
	Control_Char,       // `Bad_Char`: disallowed ASCII control character
	Open_Section,       // `Truncated` / `Bad_Char`: `[` without a closing `]` on the line
	Empty_Section,      // `Bad_Char`: empty section header `[]`
	After_Section,      // `Bad_Char`: non-comment text after `]`
	Empty_Key,          // `Bad_Char`: empty key before `=` or `:`
	Expected_Separator, // `Bad_Char` / `Truncated`: key without `=` or `:`
	Open_String,        // `Truncated`: quoted string never closed before EOF
	Line_End_In_String, // `Bad_Char`: line end inside a quoted string
	Bad_Escape,         // `Bad_Escape`: invalid escape sequence in double-quoted string
	After_Value,        // `Bad_Char`: unexpected text after a closing quote
	Duplicate_Key,      // `Duplicate_Key`: duplicate key or global/section name collision
}

@(private, rodata)
RULES := tape.Rules{"ini", {
	{},
	{"cut_utf8", "Unfinished UTF-8 sequence"},
	{"invalid_utf8", "Invalid UTF-8"},
	{"control_char", "Control character"},
	{"open_section", "Unclosed section header"},
	{"empty_section", "Empty section name"},
	{"after_section", "Unexpected text after section header"},
	{"empty_key", "Empty key"},
	{"expected_separator", "Expected '=' or ':' after key"},
	{"open_string", "Unfinished quoted string"},
	{"line_end_in_string", "Line end inside quoted string"},
	{"bad_escape", "Invalid escape sequence"},
	{"after_value", "Unexpected text after closing quote"},
	{"duplicate_key", "Duplicate key"},
}}

@(private)
Verdict :: hook.Walk_Result

@(private)
bad :: #force_inline proc "contextless" (at: int, kind: tape.Fault_Kind, detail: Detail) -> Verdict {
	return hook.walk_result(u64(at), u8(kind), u8(detail))
}
