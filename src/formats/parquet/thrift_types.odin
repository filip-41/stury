package parquet

import "base:runtime"

// Apache Parquet Thrift metadata types (`parquet.thrift`) and cleanup helpers.

@(private)
MAGIC :: "PAR1"

@(private)
Footer_Flag :: enum u8 {
	Kv_Meta,   // key_value_metadata, created_by
	Encodings, // ColumnMetaData.encodings
	Stats,     // statistics, column_orders
	Skip_RGs,  // validate row_groups/column_chunks without allocating arrays
}

@(private)
Footer_Flags :: bit_set[Footer_Flag; u8]

Physical_Type :: enum i32 {
	Boolean              = 0,
	Int32                = 1,
	Int64                = 2,
	Int96                = 3,
	Float                = 4,
	Double               = 5,
	Byte_Array           = 6,
	Fixed_Len_Byte_Array = 7,
}

Converted_Type :: enum i32 {
	None             = -1,
	Utf8             = 0,
	Map              = 1,
	Map_Key_Value    = 2,
	List             = 3,
	Enum             = 4,
	Decimal          = 5,
	Date             = 6,
	Time_Millis      = 7,
	Time_Micros      = 8,
	Timestamp_Millis = 9,
	Timestamp_Micros = 10,
	Uint_8           = 11,
	Uint_16          = 12,
	Uint_32          = 13,
	Uint_64          = 14,
	Int_8            = 15,
	Int_16           = 16,
	Int_32           = 17,
	Int_64           = 18,
	Json             = 19,
	Bson             = 20,
	Interval         = 21,
}

Repetition_Type :: enum i32 {
	None     = -1,
	Required = 0,
	Optional = 1,
	Repeated = 2,
}

Encoding :: enum i32 {
	Plain                   = 0,
	Plain_Dictionary        = 2,
	Rle                     = 3,
	Bit_Packed              = 4,
	Delta_Binary_Packed     = 5,
	Delta_Length_Byte_Array = 6,
	Delta_Byte_Array        = 7,
	Rle_Dictionary          = 8,
	Byte_Stream_Split       = 9,
}

Compression_Codec :: enum i32 {
	Uncompressed = 0,
	Snappy       = 1,
	Gzip         = 2,
	Lzo          = 3,
	Brotli       = 4,
	Lz4          = 5,
	Zstd         = 6,
	Lz4_Raw      = 7,
}

@(private)
Page_Type :: enum i32 {
	Data_Page       = 0,
	Index_Page      = 1,
	Dictionary_Page = 2,
	Data_Page_V2    = 3,
}

Logical_Kind :: enum u8 {
	None,
	String,
	Map,
	List,
	Enum,
	Decimal,
	Date,
	Time,
	Timestamp,
	Integer,
	Null,
	Json,
	Bson,
	Uuid,
}

Time_Unit :: enum u8 {
	Millis,
	Micros,
	Nanos,
}

Logical_Type :: struct {
	kind:       Logical_Kind,
	bit_width:  i8,        // Integer (8/16/32/64)
	is_signed:  bool,      // Integer
	precision:  i32,       // Decimal
	scale:      i32,       // Decimal
	is_utc:     bool,      // Time / Timestamp
	time_unit:  Time_Unit, // Time / Timestamp
}

@(private)
Column_Order :: enum u8 {
	Unknown,
	Type_Defined,
}

Schema_Element :: struct {
	name:         string,
	has_type:     bool,
	phys_type:    Physical_Type,
	type_length:  i32,
	repetition:   Repetition_Type,
	num_children: i32,
	has_children: bool,
	converted:    Converted_Type,
	scale:        i32,
	precision:    i32,
	logical:      Logical_Type,
}

@(private)
Statistics :: struct {
	has_min:        bool,
	has_max:        bool,
	has_null_count: bool,
	has_distinct:   bool,
	is_legacy:      bool, // reader flag: true when populated from deprecated `min`/`max` (fields 2/1) rather than `min_value`/`max_value` (6/5)
	legacy_minmax:  bool, // writer flag: also emit legacy `max`/`min` (fields 1/2) alongside `max_value`/`min_value` (omitted for unsigned ints)
	min_value:      []u8,
	max_value:      []u8,
	null_count:     i64,
	distinct_count: i64,
}

@(private)
Column_Meta_Data :: struct {
	phys_type:               Physical_Type,
	encodings:               []Encoding,
	path_in_schema:          []string,
	codec:                   Compression_Codec,
	num_values:              i64,
	total_uncompressed_size: i64,
	total_compressed_size:   i64,
	data_page_offset:        i64,
	dictionary_page_offset:  i64,
	has_dictionary_page:     bool,
	statistics:              Statistics,
	has_statistics:          bool,
}

@(private)
Column_Chunk :: struct {
	file_path:   string,
	file_offset: i64,
	meta_data:   Column_Meta_Data,
	has_meta:    bool,
}

@(private)
Row_Group :: struct {
	columns:               []Column_Chunk,
	total_byte_size:       i64,
	num_rows:              i64,
	file_offset:           i64,
	total_compressed_size: i64,
}

Key_Value :: struct {
	key:   string,
	value: string,
}

@(private)
File_Meta_Data :: struct {
	version:            i32,
	schema:             []Schema_Element,
	num_rows:           i64,
	row_groups:         []Row_Group,
	rg_count:           int,
	rg_row_sum:         i64,
	rg_col_count:       int,
	rg_meta_invalid:    bool,
	key_value_metadata: []Key_Value,
	created_by:         string,
	column_orders:      []Column_Order,
	allocator:          runtime.Allocator,
}

@(private)
Data_Page_Header :: struct {
	num_values:                i32,
	encoding:                  Encoding,
	definition_level_encoding: Encoding,
	repetition_level_encoding: Encoding,
}

@(private)
Dictionary_Page_Header :: struct {
	num_values: i32,
	encoding:   Encoding,
}

@(private)
Data_Page_Header_V2 :: struct {
	num_values:                    i32,
	num_nulls:                     i32,
	num_rows:                      i32,
	encoding:                      Encoding,
	definition_levels_byte_length: i32,
	repetition_levels_byte_length: i32,
	is_compressed:                 bool,
}

@(private)
Page_Header :: struct {
	type:                   Page_Type,
	uncompressed_page_size: i32,
	compressed_page_size:   i32,
	crc:                    i32,
	has_crc:                bool,
	data_v1:                Data_Page_Header,
	has_data_v1:            bool,
	dict:                   Dictionary_Page_Header,
	has_dict:               bool,
	data_v2:                Data_Page_Header_V2,
	has_data_v2:            bool,
}

// Thrift Compact Protocol type IDs.
@(private) CT_STOP       :: u8(0)
@(private) CT_BOOL_TRUE  :: u8(1)
@(private) CT_BOOL_FALSE :: u8(2)
@(private) CT_BYTE       :: u8(3)
@(private) CT_I16        :: u8(4)
@(private) CT_I32        :: u8(5)
@(private) CT_I64        :: u8(6)
@(private) CT_DOUBLE     :: u8(7)
@(private) CT_BINARY     :: u8(8)
@(private) CT_LIST       :: u8(9)
@(private) CT_SET        :: u8(10)
@(private) CT_MAP        :: u8(11)
@(private) CT_STRUCT     :: u8(12)
@(private) CT_UUID       :: u8(13)

@(private)
destroy_column_meta_data :: proc(cm: ^Column_Meta_Data, a: runtime.Allocator) {
	delete(cm.encodings, a)
	delete(cm.path_in_schema, a)
	cm^ = {}
}

@(private)
destroy_column_chunk :: proc(cc: ^Column_Chunk, a: runtime.Allocator) {
	destroy_column_meta_data(&cc.meta_data, a)
	cc^ = {}
}

@(private)
destroy_row_group :: proc(rg: ^Row_Group, a: runtime.Allocator) {
	for &cc in rg.columns {
		destroy_column_chunk(&cc, a)
	}
	delete(rg.columns, a)
	rg^ = {}
}

destroy_key_value_metadata :: proc(kvs: []Key_Value, allocator := context.allocator) {
	for kv in kvs {
		delete(kv.key, allocator)
		delete(kv.value, allocator)
	}
	delete(kvs, allocator)
}

@(private)
destroy_file_meta :: proc(m: ^File_Meta_Data) {
	if m == nil {
		return
	}
	a := m.allocator
	delete(m.schema, a)
	for &rg in m.row_groups {
		destroy_row_group(&rg, a)
	}
	delete(m.row_groups, a)
	delete(m.key_value_metadata, a)
	delete(m.column_orders, a)
	m^ = {}
}

@(private, require_results)
schema_element_is_utf8 :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.phys_type == .Byte_Array && (se.logical.kind == .String || se.logical.kind == .Json || se.logical.kind == .Enum || se.converted == .Utf8 || se.converted == .Json || se.converted == .Enum)
}

@(private, require_results)
clone_bytes :: proc(b: []u8, a: runtime.Allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	if len(b) == 0 {
		return nil, nil
	}
	out = make([]u8, len(b), a) or_return
	copy(out, b)
	return out, nil
}
