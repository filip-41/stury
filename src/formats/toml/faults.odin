package toml

import "stury:lib/core/tape"

// TOML's detail of a fault, in `tape.Fault.detail`.
@(private)
Detail :: enum u8 {
	None,
	Cut_Utf8, // `Truncated`: the text ends inside a UTF-8 sequence
	Invalid_Utf8, // `Bad_Char`: at the lead byte of an ill-formed sequence
	Control_Char, // `Bad_Char`: a control character other than a tab in a string or comment
	Lone_Cr, // `Bad_Char`: a carriage return no line feed follows
	Open_String, // `Truncated`: a string the text never closes
	Line_End_In_String, // `Bad_Char`: a line end inside a string on one line
	Bad_Quotes, // `Bad_Char`: more than two quotes before the close of a multi-line string
	Bad_Codepoint, // `Bad_Escape`: an escape of a surrogate or a value past U+10FFFF
	Leading_Zero, // `Bad_Number`: a zero before more digits
	Bad_Underscore, // `Bad_Number`: an underscore not between two digits
	Out_Of_Range, // `Bad_Number`: an integer outside 64 bits
	Bad_Datetime, // `Bad_Char`: a date or time of a field out of range or a missing part
	Expected_Key, // `Bad_Char`: a key was expected
	Expected_Equals, // `Bad_Char`: `=` was expected after a key
	Expected_Value, // `Bad_Char`: a value was expected
	Expected_Line_End, // `Bad_Char`: text after a statement
	After_Value, // `Bad_Char`: text right after a value
	Expected_Comma, // `Bad_Char`: a comma or the close of an array or inline table
	Expected_Close, // `Bad_Char`: a closing bracket was expected
	Trailing_Comma, // `Bad_Char`: a comma before the close of an inline table, which 1.0 refuses
	Redefined_Table, // `Bad_Char`: a table defined twice, or a header over a table a dotted key made
	Duplicate_Key, // `Bad_Char`: a key written twice
	Extends_Inline, // `Bad_Char`: a key or header into an inline table
	Extends_Array, // `Bad_Char`: a header into an array that no header made
	Not_Table, // `Bad_Char`: a header through a value that is no table
}

// TOML's `tape.Rules`, one rule per `Detail` in its order, which names the format whatever the spec.
#assert(len(Detail) == 26)
@(private, rodata)
RULES := tape.Rules{"toml", {
	int(Detail.None)               = {},
	int(Detail.Cut_Utf8)           = tape.RULE_CUT_UTF8,
	int(Detail.Invalid_Utf8)       = tape.RULE_INVALID_UTF8,
	int(Detail.Control_Char)       = {"control_char", "Control character"},
	int(Detail.Lone_Cr)            = tape.RULE_LONE_CR,
	int(Detail.Open_String)        = {"open_string", "Unfinished string"},
	int(Detail.Line_End_In_String) = {"line_end_in_string", "Line end inside a string"},
	int(Detail.Bad_Quotes)         = {"bad_quotes", "Too many quotes before the end of a multi-line string"},
	int(Detail.Bad_Codepoint)      = {"bad_codepoint", "Escape of a value that is no Unicode scalar"},
	int(Detail.Leading_Zero)       = {"leading_zero", "Leading zero in a number"},
	int(Detail.Bad_Underscore)     = {"bad_underscore", "Underscore not between two digits"},
	int(Detail.Out_Of_Range)       = {"out_of_range", "Integer does not fit 64 bits"},
	int(Detail.Bad_Datetime)       = {"bad_datetime", "Invalid date or time"},
	int(Detail.Expected_Key)       = {"expected_key", "Expected a key"},
	int(Detail.Expected_Equals)    = {"expected_equals", "Expected ="},
	int(Detail.Expected_Value)     = {"expected_value", "Expected a value"},
	int(Detail.Expected_Line_End)  = {"expected_line_end", "Expected the end of the line"},
	int(Detail.After_Value)        = {"after_value", "Unexpected text after a value"},
	int(Detail.Expected_Comma)     = {"expected_comma", "Expected a comma or a close"},
	int(Detail.Expected_Close)     = {"expected_close", "Expected a closing bracket"},
	int(Detail.Trailing_Comma)     = {"trailing_comma", "Trailing comma in an inline table"},
	int(Detail.Redefined_Table)    = {"redefined_table", "Table defined twice"},
	int(Detail.Duplicate_Key)      = {"duplicate_key", "Key defined twice"},
	int(Detail.Extends_Inline)     = {"extends_inline", "Inline table cannot be extended"},
	int(Detail.Extends_Array)      = {"extends_array", "Array cannot be extended by a header"},
	int(Detail.Not_Table)          = {"not_table", "Header through a value that is no table"},
}}
