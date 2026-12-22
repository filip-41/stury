package engine

import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/lua"
import "stury:lib/base/spell"
import "stury:formats/bstury"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/properties"
import "stury:formats/sheet"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

// Format registry: single source of truth mapping between `Format_Id`, `Spec`, `tape.Format_Id`,
// runtime `^tape.Format` handles, `^tape.Reads` dispatch tables, names/aliases, and extensions.

Family :: enum u8 {
	Json,
	Toml,
	Xml,
	Dsv,
	Cbor,
	Yaml,
	Html,
	Msgpack,
	Arrow,
	Parquet,
	Sheet,
	Dotenv,
	Ini,
	Hcl,
	Bstury,
	Properties,
	Lua,
}

Format_Id :: enum u8 {
	Json,
	Jsonc,
	Json5,
	Toml_1_0,
	Toml_1_1,
	Xml,
	Csv,
	Tsv,
	Plain,
	Cbor,
	Cbor_Preferred,
	Cbor_Deterministic,
	Cbor_Length_First,
	Yaml,
	Yaml_Merge,
	Html,
	Html_Fragment,
	Msgpack,
	Msgpack_Compact,
	Arrow,
	Arrow_Stream,
	Parquet,
	Xlsx,
	Ods,
	Dotenv,
	Ini,
	Hcl,
	Bstury,
	Properties,
	Lua,
}

Spec :: union {
	json.Spec,
	toml.Spec,
	xml.Spec,
	dsv.Spec,
	cbor.Spec,
	yaml.Spec,
	html.Spec,
	msgpack.Spec,
	arrow.Spec,
	parquet.Spec,
	sheet.Spec,
	dotenv.Spec,
	ini.Spec,
	hcl.Spec,
	bstury.Spec,
	properties.Spec,
	lua.Spec,
}

Framing :: enum u8 {
	Single,
	Lines,
	Seq,
	Elements,
	Members,
	Concatenated,
}

Format_Cap :: enum u8 {
	Parallel_Lines,          // supports parallel `.Lines` record splitting (JSON family, DSV)
	Parallel_Seq,            // supports parallel `.Seq` record splitting (JSON family)
	Parallel_Elements,       // supports parallel `.Elements` columnar execution across RowGroups/RecordBatches (Parquet, Arrow)
	Parallel_Check_Lines,    // supports parallel `.Lines` validation in `check` (strict JSON)
	Spine_Parallel,          // supports `.Spine_Parallel` array element splitting (JSON family, CBOR)
	Coarse_Spine_Json,       // supports 3-wave coarse JSON/JSONC/JSON5 spine splitting
	Fast_Json_Emit,          // supports zero-alloc canonical JSON byte pass-through (strict JSON)
	Tabular_Header,          // tabular header line precedes rows and is prepended when rebuilding a row (DSV)
	Clark_Namespaces,        // Clark notation `{uri}local` requires a built document for namespace resolution (XML)
	Concat_Promote,          // single-doc framing promotes to `.Concatenated` for multi-item streams (JSON, JSONC, JSON5, YAML, CBOR, MessagePack)
	Concat_Try_Single,       // try `.Single` first before `.Concatenated` fallback so root comments stay intact and comment-only input fails (JSONC, JSON5)
	Single_Doc_Write,        // writer accepts only a single top-level document per output stream (TOML, XML, HTML)
	Columnar_Buffered_Write, // columnar format whose streaming output buffers rows into one file (Arrow, Parquet)
	Magic_Decomp_Collide,    // binary payloads can collide with gzip/zstd magic bytes without a filename suffix (CBOR, MessagePack)
	Json_Tag_Framing,        // format name/extension aliases select JSON `.Lines` / `.Seq` framing (strict JSON)
	Xml_Arrays,              // supports XML array normalization (`--xml-arrays`) and XML tolerances (XML only, not HTML)
	Multi_Doc_Edit,          // supports multi-document `edit` over `.Concatenated` spans (YAML, CBOR, MessagePack)
	Cross_Record_Refs,       // records can reference anchors/definitions outside their own byte span, so a record cannot be rebuilt from an isolated slice (YAML)
	Stream_Json_Values,      // supports incremental whitespace-delimited top-level JSON value framing on pipes (strict JSON)
	Container_Records,       // records live inside a binary container with header/directory and cannot be re-parsed by slicing `src[lo:hi]`
}

Format_Caps :: bit_set[Format_Cap; u32]

Format_Entry :: struct {
	id:              Format_Id,
	family:          Family,
	spec:            Spec,
	tape_id:         tape.Format_Id,
	name:            string,
	title:           string,
	aliases:         []string,
	extensions:      []string,
	default_framing: Framing,
	supports_scan:   bool,
	binary:          bool,
	tabular:         bool,
	groups_dups:     bool,
	caps:            Format_Caps,
	format:          ^tape.Format,
	reads:           ^tape.Reads,
}

@(private = "file", rodata)
FORMATS := [Format_Id]Format_Entry {
	.Json               = {.Json, .Json, json.Spec.Json, tape.FORMAT_ID_JSON + 0, "json", "JSON", {"ndjson", "jsonl", "ldjson", "jsonlines", "jsonseq", "json-seq", "rfc7464"}, {"json", "ndjson", "jsonl", "ldjson", "jsonlines", "jsonseq"}, .Single, true, false, false, false, {.Parallel_Lines, .Parallel_Seq, .Parallel_Check_Lines, .Spine_Parallel, .Coarse_Spine_Json, .Fast_Json_Emit, .Concat_Promote, .Json_Tag_Framing, .Stream_Json_Values}, nil, nil},
	.Jsonc              = {.Jsonc, .Json, json.Spec.Jsonc, tape.FORMAT_ID_JSON + 1, "jsonc", "JSON with comments", {"json-c", "json_c", "json+comments"}, {"jsonc"}, .Single, true, false, false, false, {.Parallel_Lines, .Parallel_Seq, .Spine_Parallel, .Coarse_Spine_Json, .Concat_Promote, .Concat_Try_Single}, nil, nil},
	.Json5              = {.Json5, .Json, json.Spec.Json5, tape.FORMAT_ID_JSON + 2, "json5", "JSON5", {"json-5", "json_5"}, {"json5"}, .Single, true, false, false, false, {.Parallel_Lines, .Parallel_Seq, .Spine_Parallel, .Coarse_Spine_Json, .Concat_Promote, .Concat_Try_Single}, nil, nil},
	.Toml_1_0           = {.Toml_1_0, .Toml, toml.Spec.Toml_1_0, tape.FORMAT_ID_TOML + 0, "toml1.0", "TOML 1.0", {"toml1.0", "toml-1.0", "toml1_0", "toml:1.0", "toml_1_0"}, nil, .Single, false, false, false, false, {.Single_Doc_Write}, nil, nil},
	.Toml_1_1           = {.Toml_1_1, .Toml, toml.Spec.Toml_1_1, tape.FORMAT_ID_TOML + 1, "toml", "TOML 1.1", {"toml1.1", "toml-1.1", "toml1_1", "toml:1.1", "toml_1_1"}, {"toml"}, .Single, false, false, false, false, {.Single_Doc_Write}, nil, nil},
	.Xml                = {.Xml, .Xml, xml.Spec.Xml, tape.FORMAT_ID_XML, "xml", "XML", {"xml1.0", "xml-1.0"}, {"xml", "xhtml", "svg", "rss", "atom", "plist"}, .Single, true, false, false, true, {.Clark_Namespaces, .Single_Doc_Write, .Xml_Arrays}, nil, nil},
	.Csv                = {.Csv, .Dsv, dsv.Spec.Csv, tape.FORMAT_ID_DSV + 0, "csv", "CSV", nil, {"csv"}, .Lines, true, false, true, false, {.Parallel_Lines, .Tabular_Header}, nil, nil},
	.Tsv                = {.Tsv, .Dsv, dsv.Spec.Tsv, tape.FORMAT_ID_DSV + 1, "tsv", "TSV", nil, {"tsv", "tab"}, .Lines, true, false, true, false, {.Parallel_Lines, .Tabular_Header}, nil, nil},
	.Plain              = {.Plain, .Dsv, dsv.Spec.Plain, tape.FORMAT_ID_DSV + 2, "plain", "DSV (plain)", {"dsv", "dsv:plain", "dsv_plain"}, {"dsv"}, .Lines, true, false, true, false, {.Parallel_Lines, .Tabular_Header}, nil, nil},
	.Cbor               = {.Cbor, .Cbor, cbor.Spec.Cbor, tape.FORMAT_ID_CBOR + 0, "cbor", "CBOR", nil, {"cbor"}, .Concatenated, true, true, false, false, {.Spine_Parallel, .Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}, nil, nil},
	.Cbor_Preferred     = {.Cbor_Preferred, .Cbor, cbor.Spec.Preferred, tape.FORMAT_ID_CBOR + 1, "cbor:preferred", "CBOR (preferred)", {"cbor:preferred", "cbor-preferred", "cbor_preferred"}, nil, .Concatenated, true, true, false, false, {.Spine_Parallel, .Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}, nil, nil},
	.Cbor_Deterministic = {.Cbor_Deterministic, .Cbor, cbor.Spec.Deterministic, tape.FORMAT_ID_CBOR + 2, "cbor:deterministic", "CBOR (deterministic)", {"cbor:deterministic", "cbor-deterministic", "cbor_deterministic"}, nil, .Concatenated, true, true, false, false, {.Spine_Parallel, .Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}, nil, nil},
	.Cbor_Length_First  = {.Cbor_Length_First, .Cbor, cbor.Spec.Length_First, tape.FORMAT_ID_CBOR + 3, "cbor:length_first", "CBOR (length-first)", {"cbor:length_first", "cbor:length-first", "cbor-length-first", "cbor_length_first"}, nil, .Concatenated, true, true, false, false, {.Spine_Parallel, .Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}, nil, nil},
	.Yaml               = {.Yaml, .Yaml, yaml.Spec.Yaml_1_2, tape.FORMAT_ID_YAML + 0, "yaml", "YAML 1.2", {"yml", "yaml:1.2", "yaml1.2", "yaml-1.2", "yaml_1_2"}, {"yaml", "yml"}, .Single, true, false, false, false, {.Concat_Promote, .Multi_Doc_Edit, .Cross_Record_Refs}, nil, nil},
	.Yaml_Merge         = {.Yaml_Merge, .Yaml, yaml.Spec.Yaml_Merge, tape.FORMAT_ID_YAML + 1, "yaml:merge", "YAML 1.2 (merge)", {"yaml-merge", "yaml_merge"}, nil, .Single, true, false, false, false, {.Concat_Promote, .Multi_Doc_Edit, .Cross_Record_Refs}, nil, nil},
	.Html               = {.Html, .Html, html.Spec.Html, tape.FORMAT_ID_HTML + 0, "html", "HTML5", {"htm", "html5"}, {"html", "htm"}, .Single, false, false, false, true, {.Single_Doc_Write}, nil, nil},
	.Html_Fragment      = {.Html_Fragment, .Html, html.Spec.Fragment, tape.FORMAT_ID_HTML + 1, "html:fragment", "HTML5 (fragment)", {"html-fragment", "html_fragment"}, nil, .Single, false, false, false, true, {.Single_Doc_Write}, nil, nil},
	.Msgpack            = {.Msgpack, .Msgpack, msgpack.Spec.Msgpack, tape.FORMAT_ID_MSGPACK + 0, "msgpack", "MessagePack", {"mpk", "msgpk"}, {"msgpack", "mpk"}, .Concatenated, true, true, false, false, {.Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}, nil, nil},
	.Msgpack_Compact    = {.Msgpack_Compact, .Msgpack, msgpack.Spec.Compact, tape.FORMAT_ID_MSGPACK + 1, "msgpack:compact", "MessagePack (compact)", {"msgpack-compact", "msgpack_compact", "mpk:compact"}, nil, .Concatenated, true, true, false, false, {.Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}, nil, nil},
	.Arrow              = {.Arrow, .Arrow, arrow.Spec.File, tape.FORMAT_ID_ARROW + 0, "arrow", "Apache Arrow IPC", {"feather", "ipc", "arrow:file", "arrow-file", "arrow_file"}, {"arrow", "feather", "ipc"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write, .Parallel_Elements, .Container_Records}, nil, nil},
	.Arrow_Stream       = {.Arrow_Stream, .Arrow, arrow.Spec.Stream, tape.FORMAT_ID_ARROW + 1, "arrow:stream", "Apache Arrow IPC Stream", {"arrow-stream", "arrow_stream", "arrows"}, {"arrows"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write, .Parallel_Elements, .Container_Records}, nil, nil},
	.Parquet            = {.Parquet, .Parquet, parquet.Spec.Parquet, tape.FORMAT_ID_PARQUET + 0, "parquet", "Apache Parquet", {"pq", "parq"}, {"parquet", "pq", "parq"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write, .Parallel_Elements, .Container_Records}, nil, nil},
	.Xlsx               = {.Xlsx, .Sheet, sheet.Spec.Xlsx, tape.FORMAT_ID_SHEET + 0, "xlsx", "Excel (XLSX)", {"excel", "xlsm"}, {"xlsx", "xlsm"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write, .Container_Records}, nil, nil},
	.Ods                = {.Ods, .Sheet, sheet.Spec.Ods, tape.FORMAT_ID_SHEET + 1, "ods", "OpenDocument Spreadsheet (ODS)", {"opendocument", "odf"}, {"ods"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write, .Container_Records}, nil, nil},
	.Dotenv             = {.Dotenv, .Dotenv, dotenv.Spec.Dotenv, tape.FORMAT_ID_DOTENV, "dotenv", "dotenv", {"env"}, {"env"}, .Single, true, false, false, false, {.Single_Doc_Write}, nil, nil},
	.Ini                = {.Ini, .Ini, ini.Spec.Ini, tape.FORMAT_ID_INI, "ini", "INI", {"cfg"}, {"ini", "cfg"}, .Single, true, false, false, false, {.Single_Doc_Write}, nil, nil},
	.Hcl                = {.Hcl, .Hcl, hcl.Spec.Hcl, tape.FORMAT_ID_HCL, "hcl", "HCL", {"tf", "tfvars", "hcl2"}, {"hcl", "tf", "tfvars"}, .Single, true, false, false, false, {.Single_Doc_Write}, nil, nil},
	.Bstury             = {.Bstury, .Bstury, bstury.Spec.Bstury, tape.FORMAT_ID_BSTURY, "bstury", "stury binary (bstury)", nil, {"bstury"}, .Concatenated, true, true, false, false, {.Container_Records}, nil, nil},
	.Properties         = {.Properties, .Properties, properties.Spec.Properties, tape.FORMAT_ID_PROPERTIES, "properties", "Java Properties", {"props", "java-properties"}, {"properties"}, .Single, true, false, false, false, {.Single_Doc_Write}, nil, nil},
	.Lua                = {.Lua, .Lua, lua.Spec.Lua, tape.FORMAT_ID_LUA, "lua", "Lua", {"lua5.4", "lua-config"}, {"lua"}, .Single, true, false, false, false, {.Single_Doc_Write}, nil, nil},
}

to_tape_framing :: proc "contextless" (f: Framing) -> (tf: tape.Framing, framed: bool) {
	switch f {
	case .Single:       return {}, false
	case .Lines:        return .Lines, true
	case .Seq:          return .Seq, true
	case .Elements:     return .Elements, true
	case .Members:      return .Members, true
	case .Concatenated: return .Concatenated, true
	}
	return {}, false
}

// Resolves the runtime format handle and read dispatch table for any `Spec`.
// Exhaustive over every `Spec` family so adding a format family cannot silently produce `nil`.
@(private)
handles_of_spec :: proc "contextless" (spec: Spec) -> (fmt_handle: ^tape.Format, reads: ^tape.Reads) {
	switch s in spec {
	case json.Spec:    return json.as(s), json.reads(s)
	case toml.Spec:    return toml.as(s), toml.reads(s)
	case xml.Spec:     return xml.as(s), xml.reads(s)
	case dsv.Spec:     return dsv.as(s), dsv.reads(s)
	case cbor.Spec:    return cbor.as(s), cbor.reads(s)
	case yaml.Spec:    return yaml.as(s), yaml.reads(s)
	case html.Spec:    return html.as(s), html.reads(s)
	case msgpack.Spec: return msgpack.as(s), msgpack.reads(s)
	case arrow.Spec:   return arrow.as(s), arrow.reads(s)
	case parquet.Spec: return parquet.as(s), parquet.reads(s)
	case sheet.Spec:   return sheet.as(s), sheet.reads(s)
	case dotenv.Spec:  return dotenv.as(s), dotenv.reads(s)
	case ini.Spec:     return ini.as(s), ini.reads(s)
	case hcl.Spec:     return hcl.as(s), hcl.reads(s)
	case bstury.Spec:     return bstury.as(s), bstury.reads(s)
	case properties.Spec: return properties.as(s), properties.reads(s)
	case lua.Spec:        return lua.as(s), lua.reads(s)
	case nil:
	}
	return nil, nil
}

@(private)
handles_of_id :: proc "contextless" (id: Format_Id) -> (^tape.Format, ^tape.Reads) {
	if int(id) >= len(FORMATS) {
		return nil, nil
	}
	return handles_of_spec(FORMATS[id].spec)
}

@(private)
id_of_spec :: proc "contextless" (spec: Spec) -> (id: Format_Id, ok: bool) {
	if spec == nil {
		return {}, false
	}
	for m in FORMATS {
		if m.spec == spec {
			return m.id, true
		}
	}
	return {}, false
}

spec_of_id :: proc "contextless" (id: Format_Id) -> Spec {
	return FORMATS[id].spec if int(id) < len(FORMATS) else nil
}

format_handle_of_id :: proc "contextless" (id: Format_Id) -> ^tape.Format {
	f, _ := handles_of_id(id)
	return f
}

@(private)
format_of :: proc "contextless" (spec: Spec) -> ^tape.Format {
	f, _ := handles_of_spec(spec)
	return f
}

entry_of_id :: proc "contextless" (id: Format_Id) -> (entry: Format_Entry, ok: bool) {
	if int(id) >= len(FORMATS) {
		return {}, false
	}
	entry = FORMATS[id]
	entry.format, entry.reads = handles_of_spec(entry.spec)
	return entry, true
}

entry_of_spec :: proc "contextless" (spec: Spec) -> (entry: Format_Entry, ok: bool) {
	id, found := id_of_spec(spec)
	if !found {
		return {}, false
	}
	return entry_of_id(id)
}

@(private)
entry_of_tape_id :: proc "contextless" (tid: tape.Format_Id) -> (entry: Format_Entry, ok: bool) {
	for m in FORMATS {
		if m.tape_id == tid {
			return entry_of_id(m.id)
		}
	}
	return {}, false
}

@(private)
entry_of_format :: proc "contextless" (fmt_handle: ^tape.Format) -> (entry: Format_Entry, ok: bool) {
	if fmt_handle == nil {
		return {}, false
	}
	return entry_of_tape_id(fmt_handle.id)
}

spec_of :: proc "contextless" (fmt_handle: ^tape.Format) -> (spec: Spec, ok: bool) {
	e, found := entry_of_format(fmt_handle)
	return e.spec if found else nil, found
}

@(private = "file")
framing_for_tag :: proc "contextless" (e: Format_Entry, tag: string) -> Framing {
	if .Json_Tag_Framing not_in e.caps {
		return e.default_framing
	}
	switch {
	case spell.ascii_eq_fold(tag, "ndjson"), spell.ascii_eq_fold(tag, "jsonl"), spell.ascii_eq_fold(tag, "ldjson"), spell.ascii_eq_fold(tag, "jsonlines"):
		return .Lines
	case spell.ascii_eq_fold(tag, "jsonseq"), spell.ascii_eq_fold(tag, "json-seq"), spell.ascii_eq_fold(tag, "rfc7464"):
		return .Seq
	}
	return e.default_framing
}

format_by_name :: proc "contextless" (name: string) -> (entry: Format_Entry, ok: bool) {
	if len(name) == 0 {
		return {}, false
	}
	for m in FORMATS {
		if spell.ascii_eq_fold(name, m.name) {
			return entry_of_id(m.id)
		}
		for alias in m.aliases {
			if spell.ascii_eq_fold(name, alias) {
				return entry_of_id(m.id)
			}
		}
	}
	return {}, false
}

format_and_framing_by_name :: proc "contextless" (name: string) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	entry, ok = format_by_name(name)
	if !ok {
		return {}, .Single, false
	}
	return entry, framing_for_tag(entry, name), true
}

@(private)
format_and_framing_by_ext :: proc "contextless" (ext: string) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	for m in FORMATS {
		for candidate in m.extensions {
			if spell.ascii_eq_fold(ext, candidate) {
				e, found := entry_of_id(m.id)
				if !found {
					return {}, .Single, false
				}
				return e, framing_for_tag(e, ext), true
			}
		}
	}
	return {}, .Single, false
}

@(require_results)
is_binary_spec :: proc "contextless" (spec: Spec) -> bool {
	e, ok := entry_of_spec(spec)
	return ok && e.binary
}

// Effective delimiter byte for a delimited format (`\t` for `.Tsv`, `,` otherwise when `delimiter` is 0).
@(require_results)
dsv_delimiter :: proc "contextless" (id: Format_Id, delimiter: u8) -> u8 {
	return dsv.spec_delimiter(.Tsv if id == .Tsv else .Csv, delimiter)
}
