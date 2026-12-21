package query

import "core:math"
import "stury:lib/base/spell"

// RFC 9562 UUID generation (v4 and v7), freestanding_wasm32-safe via `Embed_Host` callbacks.

@(private = "file")
UUID_V7_MAX_MS :: i64(0xFFFF_FFFF_FFFF)

// An RFC 9562 identifier from 16 random bytes, version 4, or version 7 when `unix_ms` is not negative,
// which takes the first six bytes for the Unix time in milliseconds.
@(private, require_results)
uuid_text :: proc(h: ^Heap, random: [16]u8, unix_ms := i64(-1)) -> (res: Value, status: Status) {
	id := random
	version := u8(0x40)
	if unix_ms >= 0 {
		for i in 0 ..< 6 {
			id[i] = u8(u64(unix_ms) >> uint(40 - 8 * i))
		}
		version = 0x70
	}
	id[6] = id[6] & 0x0F | version
	id[8] = id[8] & 0x3F | 0x80
	v, out := make_text(h, 36) or_return
	digits := spell.HEX_LOWER
	at := 0
	for b, i in id {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[at] = '-'
			at += 1
		}
		out[at], out[at + 1] = digits[b >> 4], digits[b & 15]
		at += 2
	}
	return v, .Ok
}

// Generates an RFC 9562 UUIDv4 using `host.random`.
// Returns `ok = false` (without raising) when the host random hook is unavailable.
@(require_results)
uuid_v4 :: proc(h: ^Heap, host: ^Embed_Host) -> (res: Value, ok: bool, status: Status) {
	if host == nil || host.random == nil {
		return NULL, false, .Ok
	}
	bytes: [16]u8
	host.random(host.data, bytes[:])
	v := uuid_text(h, bytes) or_return
	return v, true, .Ok
}

// Generates an RFC 9562 UUIDv7 using `host.random` and either explicit `unix_ms`
// or `host.now` (when `nil`). Returns `ok = false` (without raising) when required host hooks
// are unavailable; out-of-range, NaN, or infinite timestamps fail with `.Range`.
@(require_results)
uuid_v7 :: proc(h: ^Heap, host: ^Embed_Host, unix_ms: Maybe(i64) = nil) -> (res: Value, ok: bool, status: Status) {
	explicit_ms, has_ms := unix_ms.?
	if host == nil || host.random == nil || (!has_ms && host.now == nil) {
		return NULL, false, .Ok
	}
	ms: i64
	if has_ms {
		ms = explicit_ms
	} else {
		f := host.now(host.data) * 1000
		if math.is_nan(f) || math.is_inf(f, 0) || f < 0 || f > f64(UUID_V7_MAX_MS) {
			return NULL, true, fail(h, .Range, .Encode, detail = "uuid_v7 timestamp must be in [0, 2^48 - 1]")
		}
		ms = i64(f)
	}
	if ms < 0 || ms > UUID_V7_MAX_MS {
		return NULL, true, fail(h, .Range, .Encode, int_value(ms), detail = "uuid_v7 timestamp must be in [0, 2^48 - 1]")
	}
	bytes: [16]u8
	host.random(host.data, bytes[:])
	v := uuid_text(h, bytes, ms) or_return
	return v, true, .Ok
}
