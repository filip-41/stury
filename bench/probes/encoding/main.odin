package encoding_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:lib/base/encoding"

// Self-contained probe for `stury:lib/base/encoding`: transcoding to and from UTF-8
// across UTF-16LE, UTF-16BE, UTF-32LE, Latin-1, and Windows-1252.

ROWS :: 12_000

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
fnv1a :: proc "contextless" (b: []u8) -> u64 #no_bounds_check {
	h := u64(14695981039346656037)
	for c in b {
		h = (h ~ u64(c)) * 1099511628211
	}
	return h
}

@(private = "file")
bytes_checksum :: proc "contextless" (b: []u8) -> u64 #no_bounds_check {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) / 2]) * 7 + u64(b[len(b) - 1]) + 1
}

@(private = "file")
build_utf8_payload :: proc(unicode_heavy: bool) -> []u8 {
	sb := strings.builder_make(0, ROWS * 96)
	for i in 0 ..< ROWS {
		if unicode_heavy {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"city\":\"Zürich-München-Café\",\"price\":\"€%d.50\",\"note\":\"naïve résumé — ok\"}}\n", i, i % 999)
		} else {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"service\":\"checkout-api\",\"region\":\"us-east-1\",\"status\":200,\"msg\":\"handled-%d\"}}\n", i, i)
		}
	}
	return transmute([]u8)strings.to_string(sb)
}

Decode_Case :: struct {
	src: []u8,
	enc: encoding.Encoding,
}

@(private = "file")
bench_to_utf8 :: proc(c: ^Decode_Case) -> u64 {
	out, _, owned, _, err := encoding.transcode_to_utf8(c.src, c.enc, {}, context.allocator)
	if err.kind != .None {
		probe_fail("encoding probe: transcode_to_utf8(%v) failed: %v", c.enc, err)
	}
	defer if owned {
		delete(out)
	}
	return bytes_checksum(out)
}

@(private = "file")
parity_to_utf8 :: proc(c: ^Decode_Case) -> string {
	out, _, owned, _, err := encoding.transcode_to_utf8(c.src, c.enc, {}, context.allocator)
	if err.kind != .None {
		return fmt.tprintf("err=%v", err.kind)
	}
	defer if owned {
		delete(out)
	}
	return fmt.tprintf("bytes=%d hash=%016x", len(out), fnv1a(out))
}

Encode_Case :: struct {
	utf8: []u8,
	enc:  encoding.Encoding,
}

@(private = "file")
bench_from_utf8 :: proc(c: ^Encode_Case) -> u64 {
	out, err := encoding.transcode_from_utf8(c.utf8, c.enc, false, context.allocator)
	if err.kind != .None {
		probe_fail("encoding probe: transcode_from_utf8(%v) failed: %v", c.enc, err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_from_utf8 :: proc(c: ^Encode_Case) -> string {
	out, err := encoding.transcode_from_utf8(c.utf8, c.enc, false, context.allocator)
	if err.kind != .None {
		return fmt.tprintf("err=%v", err.kind)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d hash=%016x", len(out), fnv1a(out))
}

run_pair :: proc(name_dec, name_enc: string, utf8: []u8, enc: encoding.Encoding) {
	if !bench.selected(name_dec, name_enc) {
		return
	}
	encoded, err := encoding.transcode_from_utf8(utf8, enc, false, context.allocator)
	if err.kind != .None {
		probe_fail("encoding probe setup failed for %v: %v", enc, err)
	}
	defer delete(encoded)
	if bench.selected(name_dec) {
		c := Decode_Case{src = encoded, enc = enc}
		bench.run_with(name_dec, len(encoded), &c, bench_to_utf8, parity_to_utf8)
	}
	if bench.selected(name_enc) {
		c := Encode_Case{utf8 = utf8, enc = enc}
		bench.run_with(name_enc, len(utf8), &c, bench_from_utf8, parity_from_utf8)
	}
}

main :: proc() {
	if bench.selected("utf16le_ascii_to_utf8", "utf8_to_utf16le_ascii", "utf16be_ascii_to_utf8", "utf8_to_utf16be_ascii", "utf32le_ascii_to_utf8", "utf8_to_utf32le_ascii", "latin1_ascii_to_utf8", "utf8_to_latin1_ascii") {
		ascii := build_utf8_payload(false)
		defer delete(ascii)
		run_pair("utf16le_ascii_to_utf8", "utf8_to_utf16le_ascii", ascii, .Utf_16_Le)
		run_pair("utf16be_ascii_to_utf8", "utf8_to_utf16be_ascii", ascii, .Utf_16_Be)
		run_pair("utf32le_ascii_to_utf8", "utf8_to_utf32le_ascii", ascii, .Utf_32_Le)
		run_pair("latin1_ascii_to_utf8", "utf8_to_latin1_ascii", ascii, .Latin1)
	}

	if bench.selected("utf16le_mixed_to_utf8", "utf8_to_utf16le_mixed", "win1252_mixed_to_utf8", "utf8_to_win1252_mixed") {
		mixed := build_utf8_payload(true)
		defer delete(mixed)
		run_pair("utf16le_mixed_to_utf8", "utf8_to_utf16le_mixed", mixed, .Utf_16_Le)
		run_pair("win1252_mixed_to_utf8", "utf8_to_win1252_mixed", mixed, .Windows_1252)
	}
}
