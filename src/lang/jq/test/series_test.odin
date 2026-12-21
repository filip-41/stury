package jq_tests

import "core:testing"
import "stury:testkit"

@(private, rodata)
SERIES_CASES := [?][3]string {
	// Array forms: windows/1, moving_avg/1, deltas/0.
	{`windows(2)`, `[1,2,3,4]`, `[[1,2],[2,3],[3,4]]`},
	{`windows(1)`, `[1,2]`, `[[1],[2]]`},
	{`windows(5)`, `[1,2,3]`, `[]`},
	{`windows(3)`, `[]`, `[]`},

	{`moving_avg(3)`, `[1,2,3,4,5]`, `[2,3,4]`},
	{`moving_avg(2)`, `[1,2,3,4]`, `[1.5,2.5,3.5]`},
	{`moving_avg(1)`, `[10,20]`, `[10,20]`},
	{`moving_avg(4)`, `[1,2]`, `[]`},
	{`moving_avg(2)`, `[1.5,2.5,3.5]`, `[2,3]`},

	{`deltas`, `[10,13,12,20]`, `[3,-1,8]`},
	{`deltas`, `[5]`, `[]`},
	{`deltas`, `[]`, `[]`},
	{`deltas`, `[1.5,2.0,1.25]`, `[0.5,-0.75]`},

	// Exact large integer preservation past 2^53 & Int->Float->Int transitions.
	{`deltas`, `[9007199254740993,9007199254740996]`, `[3]`},
	{`moving_avg(2)`, `[9007199254740992,9007199254740994]`, `[9007199254740993]`},
	{`moving_avg(2)`, `[9223372036854775295,1,1.5]`, `[4611686018427387648,1.25]`},
	{`[moving_avg(2; 9223372036854775295, 1, 1.5)]`, `null`, `[4611686018427387648,1.25]`},
	{`moving_avg(1)`, `[1.5,9007199254740993]`, `[1.5,9007199254740993]`},
	{`moving_avg(2) | .[1]`, `[1.5,9007199254740992,9007199254740994]`, `9007199254740993`},
	{`[99999999999999999999, 1e308, 1e308, 1, 2] | moving_avg(2) | .[-1]`, `null`, `1.5`},
	{`[moving_avg(2; 99999999999999999999, 1e308, 1e308, 1, 2)] | .[-1]`, `null`, `1.5`},
	{`[{"a":1}] | [path(windows(5; (.[] | {x: .a}) | .x))]`, `null`, `[]`},

	// Stream generator forms: windows/2, moving_avg/2, deltas/1.
	{`[windows(2; .[])]`, `[1,2,3,4]`, `[[1,2],[2,3],[3,4]]`},
	{`[windows(3; range(5))]`, `null`, `[[0,1,2],[1,2,3],[2,3,4]]`},
	{`[windows(4; 1, 2)]`, `null`, `[]`},
	{`[windows(1000000000; 1, 2)]`, `null`, `[]`},

	{`[moving_avg(3; range(1; 6))]`, `null`, `[2,3,4]`},
	{`[moving_avg(2; 1, 2, 3, 4)]`, `null`, `[1.5,2.5,3.5]`},
	{`[moving_avg(5; 1, 2)]`, `null`, `[]`},

	{`[deltas(10, 13, 12, 20)]`, `null`, `[3,-1,8]`},
	{`[deltas(5)]`, `null`, `[]`},
	{`[deltas(empty)]`, `null`, `[]`},

	// Early termination (limit) unwinds frames cleanly with zero leaks.
	{`[limit(2; windows(2; range(100)))]`, `null`, `[[0,1],[1,2]]`},
	{`[limit(2; moving_avg(3; range(100)))]`, `null`, `[1,2]`},
	{`[limit(2; deltas(range(100) | . * .))]`, `null`, `[1,3]`},

	// Non-finite float entering and leaving window does not poison subsequent finite windows.
	{`[moving_avg(2; infinite, 2, 4, 6) | if isinfinite then "inf" else . end]`, `null`, `["inf",3,5]`},
	{`[infinite, 1, 2, 4] | moving_avg(2) | map(if isinfinite then "inf" else . end)`, `null`, `["inf",1.5,3]`},

	// Error cases.
	{`try ([1,2] | windows(0)) catch (type == "string")`, `null`, `true`},
	{`try ([1,2] | windows(0)) catch .`, `null`, `"windows width must be a positive integer"`},
	{`[moving_avg(2; 9223372036854775295, 1, 9223372036854775295, 1)]`, `null`, `[4611686018427387648,4611686018427387648,4611686018427387648]`},
	{`try ([1,2] | windows(-1)) catch (type == "string")`, `null`, `true`},
	{`try ([1,2] | windows(1.5)) catch (type == "string")`, `null`, `true`},
	{`try ([windows(0; range(5))]) catch (type == "string")`, `null`, `true`},
	{`try ([moving_avg(0; range(5))]) catch (type == "string")`, `null`, `true`},
	{`try ([moving_avg(2; 1, "x", 3)]) catch (type == "string")`, `null`, `true`},
	{`try ([deltas(1, "x", 3)]) catch (type == "string")`, `null`, `true`},
	{`try ([1, "x"] | deltas) catch (type == "string")`, `null`, `true`},

	// Registered in builtins/0.
	{`[builtins | index("windows/1"), index("windows/2"), index("moving_avg/1"), index("moving_avg/2"), index("deltas/0"), index("deltas/1")] | all(. != null)`, `null`, `true`},
}

@(test)
series_windows_moving_avg_deltas :: proc(t: ^testing.T) {
	testkit.deadline(t)
	run_case_table(t, "series", SERIES_CASES[:])
}
