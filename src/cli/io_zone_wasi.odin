#+build wasi
package cli

import "stury:lang/jq"

// WASI gives a module no timezone database, so local time is UTC.
@(private)
local_zone_at :: proc(data: rawptr, secs: i64) -> (jq.Zone, bool) {
	return {offset = 0, name = "UTC"}, true
}
