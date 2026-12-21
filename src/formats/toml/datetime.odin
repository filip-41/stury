package toml

import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The date-times of a TOML text. A date-time is a `String` token whose span is its text and whose spelling holds
// `tape.date_bits(kind)` (with neither `SPELLING_QUOTED` nor `SPELLING_DECODE`).

// Judges the date-time starting at `i` via `spell.scan_toml_datetime_prefix`. Returns the byte past it and its type.
@(private)
scan_datetime :: #force_inline proc "contextless" (src: []u8, i: int, v11: bool) -> (end: int, kind: tape.Date_Kind, v: hook.Walk_Result) {
	e, dk, err_at := spell.scan_toml_datetime_prefix(string(src), i, v11)
	if err_at >= 0 {
		return e, .None, hook.bad(err_at, .Bad_Char, Detail.Bad_Datetime)
	}
	return e, tape.Date_Kind(dk), 0
}
