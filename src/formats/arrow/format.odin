package arrow

import "stury:lib/core/tape"

// Apache Arrow IPC format descriptors (`Spec.File` and `Spec.Stream`), fault rules, and zero-copy
// little-endian numeric/text readers for `tape.Document` nodes.

Spec :: enum u8 {
	File,   // Random-access Arrow IPC File format (`ARROW1` header + footer)
	Stream, // Streaming Arrow IPC format (encapsulated messages + EOS)
}

Options :: tape.Options

@(private)
Detail :: enum u8 {
	None                    = 0,
	Bad_Magic               = 1,
	Bad_Footer              = 2,
	Bad_Flatbuffer          = 3,
	Bad_Message             = 4,
	Missing_Schema          = 5,
	Bad_Batch               = 6,
	Truncated               = 7,
	Big_Endian              = 8,
	Unsupported_Type        = 9,
	Unsupported_Compression = 10,
	Bad_Compression         = 11,
	Bad_Offsets             = 12,
	Invalid_Utf8            = 13,
	Duplicate_Column        = 14,
}

@(private, rodata)
RULES := tape.Rules{"arrow", {
	{},
	{"bad_magic", "Invalid Arrow IPC file magic header or trailer"},
	{"bad_footer", "Invalid Arrow IPC file footer"},
	{"bad_flatbuffer", "Malformed Flatbuffers table or vector"},
	{"bad_message", "Invalid Arrow IPC encapsulated message"},
	{"missing_schema", "Arrow IPC stream has no Schema message"},
	{"bad_batch", "Invalid Arrow IPC RecordBatch layout or buffer bounds"},
	{"truncated", "Truncated Arrow IPC input"},
	{"big_endian", "Big-endian Arrow IPC streams are unsupported"},
	{"unsupported_type", "Unsupported Arrow data type"},
	{"unsupported_compression", "Unsupported Arrow body compression codec"},
	{"bad_compression", "Failed to decompress Arrow IPC buffer"},
	{"bad_offsets", "Invalid or non-monotonic Arrow offsets buffer"},
	{"invalid_utf8", "Invalid UTF-8 in Arrow Utf8 column"},
	{"duplicate_column", "Duplicate column name in Arrow schema"},
}}

@(private)
fault_at :: #force_inline proc "contextless" (at: u64, d: Detail) -> tape.Fault {
	kind := tape.Fault_Kind.Truncated if d == .Truncated else .Duplicate_Key if d == .Duplicate_Column else .Bad_Char
	return {at = at, rules = &RULES, kind = kind, detail = u8(d)}
}

@(private = "file")
CAPS :: tape.Caps{.Names_Ahead, .Binary}

@(private = "file")
ID :: tape.FORMAT_ID_ARROW

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.File = {
		name      = "arrow",
		id        = ID + 0,
		facts     = {.Tag},
		caps      = CAPS,
		dups      = .Last,
		bounds    = tape.zero_bounds,
		decode    = tape.binary_text_decoded,
		room      = tape.binary_decode_room,
		number    = tape.binary_number_value,
		same_text = tape.lax_same_text,
		key_hash  = tape.lax_key_hash,
		close_end = tape.root_close_end,
	},
	.Stream = {
		name      = "arrow:stream",
		id        = ID + 1,
		facts     = {.Tag},
		caps      = CAPS,
		dups      = .Last,
		bounds    = tape.zero_bounds,
		decode    = tape.binary_text_decoded,
		room      = tape.binary_decode_room,
		number    = tape.binary_number_value,
		same_text = tape.lax_same_text,
		key_hash  = tape.lax_key_hash,
		close_end = tape.root_close_end,
	},
}

// Returns the static `^tape.Format` handle for `spec`.
as :: proc "contextless" (spec: Spec) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the runtime `^tape.Reads` dispatch table for `spec`.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(
		Spec, ID,
		validate, build, scan,
		Records, records_open, records_validate, records_next, records_scan,
	) if spec <= max(Spec) else nil
}
