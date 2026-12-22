package lua

import "stury:lib/core/tape"

// Data-only Lua 5.4 config fault details, stored in `tape.Fault.detail`.
@(private)
Detail :: enum u8 {
	None,
	Cut_Utf8,           // `Truncated`: the text ends inside a UTF-8 sequence
	Invalid_Utf8,       // `Bad_Char`: ill-formed UTF-8 byte sequence
	Open_String,        // `Truncated`: unterminated string literal
	Open_Comment,       // `Truncated`: unterminated `--[=[...]=]` block comment
	Open_Table,         // `Truncated`: unterminated `{` table constructor
	Bad_Escape,         // `Bad_Escape`: malformed escape sequence in quoted string
	Cut_Escape,         // `Truncated`: incomplete escape sequence at EOF
	Bad_Number,         // `Bad_Number`: malformed decimal or hex numeric literal
	Bad_Syntax,         // `Bad_Char`: unexpected token or syntax error
	Code_Construct,     // `Bad_Char`: refused non-data Lua code construct (function, call, control flow, op, ref)
	Mixed_Top_Level,    // `Bad_Char`: cannot mix bare top-level assignments with `return`
	Expected_Equals,    // `Bad_Char`: expected `=` after key
	Expected_RBracket,  // `Bad_Char`: expected `]` closing computed table key
	Bad_Table_Key,      // `Bad_Char`: computed table key must be a string or integer literal
	Duplicate_Key,      // `Duplicate_Key`: duplicate key under `dups = .Refuse`
	Trailing_Tokens,    // `Bad_Char`: unexpected tokens after `return <expr>`
	Expected_Separator, // `Bad_Char`: expected `,`, `;`, or `}` between table entries
}

// Lua's `tape.Rules`, one rule per `Detail` in its order.
@(private, rodata)
RULES := tape.Rules{"lua", {
	{},
	tape.RULE_CUT_UTF8,
	tape.RULE_INVALID_UTF8,
	{"open_string", "Unfinished string literal"},
	{"open_comment", "Unfinished block comment"},
	{"open_table", "Unfinished table constructor"},
	{"bad_escape", "Invalid escape sequence"},
	{"cut_escape", "Incomplete escape sequence"},
	{"bad_number", "Invalid numeric literal"},
	{"bad_syntax", "Unexpected token in Lua config"},
	{"code_construct", "Only data-only Lua tables and literals are allowed"},
	{"mixed_top_level", "Cannot mix top-level assignments with return"},
	{"expected_equals", "Expected ="},
	{"expected_rbracket", "Expected ]"},
	{"bad_table_key", "Table key must be an identifier, string literal, or integer literal"},
	{"duplicate_key", "Duplicate table key"},
	{"trailing_tokens", "Unexpected token after return expression"},
	{"expected_separator", "Expected , or ; or }"},
}}
