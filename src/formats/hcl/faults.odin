package hcl

import "stury:lib/core/hook"
import "stury:lib/core/tape"

// HCL2 fault detail codes stored in `tape.Fault.detail`.
@(private)
Detail :: enum u8 {
	None,
	Cut_Utf8,
	Invalid_Utf8,
	Control_Char,
	Open_String,
	Line_End_In_String,
	Bad_Escape,
	Unterminated_Comment,
	Unterminated_Template,
	Unterminated_Heredoc,
	Bad_Heredoc,
	Bad_Number,
	Expected_Ident,
	Expected_Equals,
	Expected_Value,
	Expected_Line_End,
	Expected_Comma,
	Expected_Close,
	Expected_Colon,
	Expected_Operator,
	Invalid_Operator,
	Duplicate_Key,
	Label_Arity,
	Unexpected_Close,
	Unterminated_Block,
	Expected_Key,
	Expected_Separator,
}

// HCL2 `tape.Rules`, one rule per `Detail` in enum order.
@(private, rodata)
RULES := tape.Rules{"hcl", {
	{},
	{"cut_utf8", "Unfinished UTF-8 sequence"},
	{"invalid_utf8", "Invalid UTF-8"},
	{"control_char", "Control character in string"},
	{"open_string", "Unfinished string"},
	{"line_end_in_string", "Line end inside quoted string"},
	{"bad_escape", "Invalid escape sequence"},
	{"unterminated_comment", "Unterminated block comment"},
	{"unterminated_template", "Unterminated template expression"},
	{"unterminated_heredoc", "Unterminated heredoc"},
	{"bad_heredoc", "Invalid heredoc opener"},
	{"bad_number", "Invalid number"},
	{"expected_ident", "Expected an identifier"},
	{"expected_equals", "Expected = or block body"},
	{"expected_value", "Expected an expression"},
	{"expected_line_end", "Unexpected token after statement"},
	{"expected_comma", "Expected a comma or closing bracket"},
	{"expected_close", "Expected a closing delimiter"},
	{"expected_colon", "Expected : in conditional expression"},
	{"expected_operator", "Expected an operator or delimiter"},
	{"invalid_operator", "Invalid operator"},
	{"duplicate_key", "Key defined twice"},
	{"label_arity", "Block label count does not match earlier block"},
	{"unexpected_close", "Unexpected closing brace"},
	{"unterminated_block", "Unterminated block"},
	{"expected_key", "Expected an object key"},
	{"expected_separator", "Expected = or : after object key"},
}}

@(private)
Verdict :: hook.Walk_Result

@(private)
bad :: #force_inline proc "contextless" (at: int, kind: tape.Fault_Kind, detail: Detail) -> Verdict {
	return hook.walk_result(u64(at), u8(kind), u8(detail))
}
