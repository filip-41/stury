package parquet

import "stury:lib/core/tape"

// Apache Parquet format descriptor (`Spec.Parquet`), capability metadata, fault rules,
// and zero-copy decoded-slab numeric/text readers.

Spec :: enum u8 {
	Parquet,
}

Options :: tape.Options

@(private)
Detail :: enum u8 {
	None                    = 0,
	Bad_Magic               = 1,
	Bad_Footer              = 2,
	Bad_Thrift              = 3,
	Bad_Schema              = 4,
	Bad_Page                = 5,
	Bad_Compression         = 6,
	Unsupported_Compression = 7,
	Unsupported_Encoding    = 8,
	Unsupported_Type        = 9,
	Bad_Rle                 = 10,
	Bad_Data                = 11,
	Invalid_Utf8            = 12,
	Duplicate_Column        = 13,
	Not_Addressable         = 14,
	Truncated               = 15,
}

@(private, rodata)
RULES := tape.Rules{"parquet", {
	{},
	{"bad_magic", "Invalid Parquet PAR1 magic header or trailer"},
	{"bad_footer", "Invalid Parquet footer length or bounds"},
	{"bad_thrift", "Malformed Thrift Compact Protocol structure"},
	{"bad_schema", "Invalid or malformed Parquet schema"},
	{"bad_page", "Malformed Parquet page header or page bounds"},
	{"bad_compression", "Failed to decompress Parquet page payload"},
	{"unsupported_compression", "Unsupported Parquet compression codec"},
	{"unsupported_encoding", "Unsupported Parquet page encoding"},
	{"unsupported_type", "Unsupported Parquet physical or logical type"},
	{"bad_rle", "Malformed Parquet RLE/Bit-Packed level or index stream"},
	{"bad_data", "Truncated or malformed Parquet column values"},
	{"invalid_utf8", "Invalid UTF-8 in Parquet UTF8 column"},
	{"duplicate_column", "Duplicate column name in Parquet schema"},
	{"not_addressable", "Compressed or encoded Parquet page cannot return a zero-copy source span"},
	{"truncated", "Truncated Parquet input"},
}}

@(private)
fault_at :: #force_inline proc "contextless" (at: u64, d: Detail) -> tape.Fault {
	kind := tape.Fault_Kind.Truncated if d == .Truncated else .Duplicate_Key if d == .Duplicate_Column else .Bad_Char
	return {at = at, rules = &RULES, kind = kind, detail = u8(d)}
}

@(private)
CAPS :: tape.Caps{.Names_Ahead, .Binary}

@(private = "file")
ID :: tape.FORMAT_ID_PARQUET

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Parquet = {
		name      = "parquet",
		id        = ID,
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
as :: proc "contextless" (spec := Spec.Parquet) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the runtime `^tape.Reads` dispatch table for `spec`.
reads :: proc "contextless" (spec := Spec.Parquet) -> ^tape.Reads {
	return tape.format_reads(
		Spec, ID,
		validate, build, scan,
		Records, records_open, records_validate, records_next, records_scan,
	) if spec <= max(Spec) else nil
}
