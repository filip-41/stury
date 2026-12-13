package engine

import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:formats/parquet"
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
	Concat_Promote,          // single-doc framing promotes to `.Concatenated` for multi-item streams (JSON, YAML, CBOR, MessagePack)
	Single_Doc_Write,        // writer accepts only a single top-level document per output stream (TOML, XML, HTML)
	Columnar_Buffered_Write, // columnar format whose streaming output buffers rows into one file (Arrow, Parquet)
	Magic_Decomp_Collide,    // binary payloads can collide with gzip/zstd magic bytes without a filename suffix (CBOR, MessagePack)
	Json_Tag_Framing,        // format name/extension aliases select JSON `.Lines` / `.Seq` framing (strict JSON)
	Xml_Arrays,              // supports XML array normalization (`--xml-arrays`) and XML tolerances (XML only, not HTML)
	Multi_Doc_Edit,          // supports multi-document `edit` over `.Concatenated` spans (YAML, CBOR, MessagePack)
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

@(private = "file")
Format_Meta :: struct {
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
}

@(private, rodata)
FORMAT_META := [Format_Id]Format_Meta {
	.Json               = {.Json, .Json, json.Spec.Json, tape.FORMAT_ID_JSON + 0, "json", "JSON", {"ndjson", "jsonl", "ldjson", "jsonlines", "jsonseq", "json-seq", "rfc7464"}, {"json", "ndjson", "jsonl", "ldjson", "jsonlines", "jsonseq"}, .Single, true, false, false, false, {.Parallel_Lines, .Parallel_Seq, .Parallel_Check_Lines, .Spine_Parallel, .Coarse_Spine_Json, .Fast_Json_Emit, .Concat_Promote, .Json_Tag_Framing}},
	.Jsonc              = {.Jsonc, .Json, json.Spec.Jsonc, tape.FORMAT_ID_JSON + 1, "jsonc", "JSON with comments", {"json-c", "json_c", "json+comments"}, {"jsonc"}, .Single, true, false, false, false, {.Parallel_Lines, .Parallel_Seq, .Spine_Parallel, .Coarse_Spine_Json}},
	.Json5              = {.Json5, .Json, json.Spec.Json5, tape.FORMAT_ID_JSON + 2, "json5", "JSON5", {"json-5", "json_5"}, {"json5"}, .Single, true, false, false, false, {.Parallel_Lines, .Parallel_Seq, .Spine_Parallel, .Coarse_Spine_Json}},
	.Toml_1_0           = {.Toml_1_0, .Toml, toml.Spec.Toml_1_0, tape.FORMAT_ID_TOML + 0, "toml1.0", "TOML 1.0", {"toml1.0", "toml-1.0", "toml1_0", "toml:1.0", "toml_1_0"}, nil, .Single, false, false, false, false, {.Single_Doc_Write}},
	.Toml_1_1           = {.Toml_1_1, .Toml, toml.Spec.Toml_1_1, tape.FORMAT_ID_TOML + 1, "toml", "TOML 1.1", {"toml1.1", "toml-1.1", "toml1_1", "toml:1.1", "toml_1_1"}, {"toml"}, .Single, false, false, false, false, {.Single_Doc_Write}},
	.Xml                = {.Xml, .Xml, xml.Spec.Xml, tape.FORMAT_ID_XML, "xml", "XML", {"xml1.0", "xml-1.0"}, {"xml", "xhtml", "svg", "rss", "atom", "plist"}, .Single, true, false, false, true, {.Clark_Namespaces, .Single_Doc_Write, .Xml_Arrays}},
	.Csv                = {.Csv, .Dsv, dsv.Spec.Csv, tape.FORMAT_ID_DSV + 0, "csv", "CSV", nil, {"csv"}, .Lines, true, false, true, false, {.Parallel_Lines, .Tabular_Header}},
	.Tsv                = {.Tsv, .Dsv, dsv.Spec.Tsv, tape.FORMAT_ID_DSV + 1, "tsv", "TSV", nil, {"tsv", "tab"}, .Lines, true, false, true, false, {.Parallel_Lines, .Tabular_Header}},
	.Plain              = {.Plain, .Dsv, dsv.Spec.Plain, tape.FORMAT_ID_DSV + 2, "plain", "DSV (plain)", {"dsv", "dsv:plain", "dsv_plain"}, {"dsv"}, .Lines, true, false, true, false, {.Parallel_Lines, .Tabular_Header}},
	.Cbor               = {.Cbor, .Cbor, cbor.Spec.Cbor, tape.FORMAT_ID_CBOR + 0, "cbor", "CBOR", nil, {"cbor"}, .Concatenated, true, true, false, false, {.Spine_Parallel, .Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}},
	.Cbor_Preferred     = {.Cbor_Preferred, .Cbor, cbor.Spec.Preferred, tape.FORMAT_ID_CBOR + 1, "cbor:preferred", "CBOR (preferred)", {"cbor:preferred", "cbor-preferred", "cbor_preferred"}, nil, .Concatenated, true, true, false, false, {.Spine_Parallel, .Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}},
	.Cbor_Deterministic = {.Cbor_Deterministic, .Cbor, cbor.Spec.Deterministic, tape.FORMAT_ID_CBOR + 2, "cbor:deterministic", "CBOR (deterministic)", {"cbor:deterministic", "cbor-deterministic", "cbor_deterministic"}, nil, .Concatenated, true, true, false, false, {.Spine_Parallel, .Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}},
	.Cbor_Length_First  = {.Cbor_Length_First, .Cbor, cbor.Spec.Length_First, tape.FORMAT_ID_CBOR + 3, "cbor:length_first", "CBOR (length-first)", {"cbor:length_first", "cbor:length-first", "cbor-length-first", "cbor_length_first"}, nil, .Concatenated, true, true, false, false, {.Spine_Parallel, .Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}},
	.Yaml               = {.Yaml, .Yaml, yaml.Spec.Yaml_1_2, tape.FORMAT_ID_YAML + 0, "yaml", "YAML 1.2", {"yml", "yaml:1.2", "yaml1.2", "yaml-1.2", "yaml_1_2"}, {"yaml", "yml"}, .Single, true, false, false, false, {.Concat_Promote, .Multi_Doc_Edit}},
	.Yaml_Merge         = {.Yaml_Merge, .Yaml, yaml.Spec.Yaml_Merge, tape.FORMAT_ID_YAML + 1, "yaml:merge", "YAML 1.2 (merge)", {"yaml-merge", "yaml_merge"}, nil, .Single, true, false, false, false, {.Concat_Promote, .Multi_Doc_Edit}},
	.Html               = {.Html, .Html, html.Spec.Html, tape.FORMAT_ID_HTML + 0, "html", "HTML5", {"htm", "html5"}, {"html", "htm"}, .Single, false, false, false, true, {.Single_Doc_Write}},
	.Html_Fragment      = {.Html_Fragment, .Html, html.Spec.Fragment, tape.FORMAT_ID_HTML + 1, "html:fragment", "HTML5 (fragment)", {"html-fragment", "html_fragment"}, nil, .Single, false, false, false, true, {.Single_Doc_Write}},
	.Msgpack            = {.Msgpack, .Msgpack, msgpack.Spec.Msgpack, tape.FORMAT_ID_MSGPACK + 0, "msgpack", "MessagePack", {"mpk", "msgpk"}, {"msgpack", "mpk"}, .Concatenated, true, true, false, false, {.Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}},
	.Msgpack_Compact    = {.Msgpack_Compact, .Msgpack, msgpack.Spec.Compact, tape.FORMAT_ID_MSGPACK + 1, "msgpack:compact", "MessagePack (compact)", {"msgpack-compact", "msgpack_compact", "mpk:compact"}, nil, .Concatenated, true, true, false, false, {.Concat_Promote, .Magic_Decomp_Collide, .Multi_Doc_Edit}},
	.Arrow              = {.Arrow, .Arrow, arrow.Spec.File, tape.FORMAT_ID_ARROW + 0, "arrow", "Apache Arrow IPC", {"feather", "ipc", "arrow:file", "arrow-file", "arrow_file"}, {"arrow", "feather", "ipc"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write, .Parallel_Elements}},
	.Arrow_Stream       = {.Arrow_Stream, .Arrow, arrow.Spec.Stream, tape.FORMAT_ID_ARROW + 1, "arrow:stream", "Apache Arrow IPC Stream", {"arrow-stream", "arrow_stream", "arrows"}, {"arrows"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write, .Parallel_Elements}},
	.Parquet            = {.Parquet, .Parquet, parquet.Spec.Parquet, tape.FORMAT_ID_PARQUET + 0, "parquet", "Apache Parquet", {"pq", "parq"}, {"parquet", "pq", "parq"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write, .Parallel_Elements}},
	.Xlsx               = {.Xlsx, .Sheet, sheet.Spec.Xlsx, tape.FORMAT_ID_SHEET + 0, "xlsx", "Excel (XLSX)", {"excel", "xlsm"}, {"xlsx", "xlsm"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write}},
	.Ods                = {.Ods, .Sheet, sheet.Spec.Ods, tape.FORMAT_ID_SHEET + 1, "ods", "OpenDocument Spreadsheet (ODS)", {"opendocument", "odf"}, {"ods"}, .Elements, true, true, false, false, {.Columnar_Buffered_Write}},
	.Dotenv             = {.Dotenv, .Dotenv, dotenv.Spec.Dotenv, tape.FORMAT_ID_DOTENV, "dotenv", "dotenv", {"env"}, {"env"}, .Single, true, false, false, false, {.Single_Doc_Write}},
	.Ini                = {.Ini, .Ini, ini.Spec.Ini, tape.FORMAT_ID_INI, "ini", "INI", {"cfg"}, {"ini", "cfg"}, .Single, true, false, false, false, {.Single_Doc_Write}},
	.Hcl                = {.Hcl, .Hcl, hcl.Spec.Hcl, tape.FORMAT_ID_HCL, "hcl", "HCL", {"tf", "tfvars", "hcl2"}, {"hcl", "tf", "tfvars"}, .Single, true, false, false, false, {.Single_Doc_Write}},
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

id_of_spec :: proc "contextless" (spec: Spec) -> (id: Format_Id, ok: bool) {
	if spec == nil {
		return {}, false
	}
	for m in FORMAT_META {
		if m.spec == spec {
			return m.id, true
		}
	}
	return {}, false
}

spec_of_id :: proc "contextless" (id: Format_Id) -> Spec {
	return FORMAT_META[id].spec
}

format_handle_of_id :: proc "contextless" (id: Format_Id) -> ^tape.Format {
	switch id {
	case .Json:               return json.as(.Json)
	case .Jsonc:              return json.as(.Jsonc)
	case .Json5:              return json.as(.Json5)
	case .Toml_1_0:           return toml.as(.Toml_1_0)
	case .Toml_1_1:           return toml.as(.Toml_1_1)
	case .Xml:                return xml.as(.Xml)
	case .Csv:                return dsv.as(.Csv)
	case .Tsv:                return dsv.as(.Tsv)
	case .Plain:              return dsv.as(.Plain)
	case .Cbor:               return cbor.as(.Cbor)
	case .Cbor_Preferred:     return cbor.as(.Preferred)
	case .Cbor_Deterministic: return cbor.as(.Deterministic)
	case .Cbor_Length_First:  return cbor.as(.Length_First)
	case .Yaml:               return yaml.as(.Yaml_1_2)
	case .Yaml_Merge:         return yaml.as(.Yaml_Merge)
	case .Html:               return html.as(.Html)
	case .Html_Fragment:      return html.as(.Fragment)
	case .Msgpack:            return msgpack.as(.Msgpack)
	case .Msgpack_Compact:    return msgpack.as(.Compact)
	case .Arrow:              return arrow.as(.File)
	case .Arrow_Stream:       return arrow.as(.Stream)
	case .Parquet:            return parquet.as(.Parquet)
	case .Xlsx:               return sheet.as(.Xlsx)
	case .Ods:                return sheet.as(.Ods)
	case .Dotenv:             return dotenv.as(.Dotenv)
	case .Ini:                return ini.as(.Ini)
	case .Hcl:                return hcl.as(.Hcl)
	}
	return nil
}

@(private)
reads_of_id :: proc "contextless" (id: Format_Id) -> ^tape.Reads {
	switch id {
	case .Json:               return json.reads(.Json)
	case .Jsonc:              return json.reads(.Jsonc)
	case .Json5:              return json.reads(.Json5)
	case .Toml_1_0:           return toml.reads(.Toml_1_0)
	case .Toml_1_1:           return toml.reads(.Toml_1_1)
	case .Xml:                return xml.reads(.Xml)
	case .Csv:                return dsv.reads(.Csv)
	case .Tsv:                return dsv.reads(.Tsv)
	case .Plain:              return dsv.reads(.Plain)
	case .Cbor:               return cbor.reads(.Cbor)
	case .Cbor_Preferred:     return cbor.reads(.Preferred)
	case .Cbor_Deterministic: return cbor.reads(.Deterministic)
	case .Cbor_Length_First:  return cbor.reads(.Length_First)
	case .Yaml:               return yaml.reads(.Yaml_1_2)
	case .Yaml_Merge:         return yaml.reads(.Yaml_Merge)
	case .Html:               return html.reads(.Html)
	case .Html_Fragment:      return html.reads(.Fragment)
	case .Msgpack:            return msgpack.reads(.Msgpack)
	case .Msgpack_Compact:    return msgpack.reads(.Compact)
	case .Arrow:              return arrow.reads(.File)
	case .Arrow_Stream:       return arrow.reads(.Stream)
	case .Parquet:            return parquet.reads(.Parquet)
	case .Xlsx:               return sheet.reads(.Xlsx)
	case .Ods:                return sheet.reads(.Ods)
	case .Dotenv:             return dotenv.reads(.Dotenv)
	case .Ini:                return ini.reads(.Ini)
	case .Hcl:                return hcl.reads(.Hcl)
	}
	return nil
}

format_of :: proc "contextless" (spec: Spec) -> ^tape.Format {
	id, ok := id_of_spec(spec)
	return format_handle_of_id(id) if ok else nil
}

reads_of :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	id, ok := id_of_spec(spec)
	return reads_of_id(id) if ok else nil
}

entry_of_id :: proc "contextless" (id: Format_Id) -> (entry: Format_Entry, ok: bool) {
	if int(id) >= len(FORMAT_META) {
		return {}, false
	}
	m := FORMAT_META[id]
	return {
		id              = m.id,
		family          = m.family,
		spec            = m.spec,
		tape_id         = m.tape_id,
		name            = m.name,
		title           = m.title,
		aliases         = m.aliases,
		extensions      = m.extensions,
		default_framing = m.default_framing,
		supports_scan   = m.supports_scan,
		binary          = m.binary,
		tabular         = m.tabular,
		groups_dups     = m.groups_dups,
		caps            = m.caps,
		format          = format_handle_of_id(id),
		reads           = reads_of_id(id),
	}, true
}

entry_of_spec :: proc "contextless" (spec: Spec) -> (entry: Format_Entry, ok: bool) {
	id, found := id_of_spec(spec)
	if !found {
		return {}, false
	}
	return entry_of_id(id)
}

entry_of_tape_id :: proc "contextless" (tid: tape.Format_Id) -> (entry: Format_Entry, ok: bool) {
	for m in FORMAT_META {
		if m.tape_id == tid {
			return entry_of_id(m.id)
		}
	}
	return {}, false
}

entry_of_format :: proc "contextless" (fmt_handle: ^tape.Format) -> (entry: Format_Entry, ok: bool) {
	if fmt_handle == nil {
		return {}, false
	}
	return entry_of_tape_id(fmt_handle.id)
}

entry_of :: proc {
	entry_of_id,
	entry_of_spec,
	entry_of_tape_id,
	entry_of_format,
}

spec_of :: proc "contextless" (fmt_handle: ^tape.Format) -> (spec: Spec, ok: bool) {
	e, found := entry_of_format(fmt_handle)
	return e.spec if found else nil, found
}

supports_scan :: proc "contextless" (spec: Spec) -> bool {
	e, ok := entry_of_spec(spec)
	return ok && e.supports_scan
}

@(private)
ascii_eq_fold :: #force_inline proc "contextless" (a, b: string) -> bool {
	return spell.ascii_eq_fold(a, b)
}

@(private)
json_framing_for_tag :: proc "contextless" (tag: string, base: Framing) -> Framing {
	switch {
	case ascii_eq_fold(tag, "ndjson"), ascii_eq_fold(tag, "jsonl"), ascii_eq_fold(tag, "ldjson"), ascii_eq_fold(tag, "jsonlines"):
		return .Lines
	case ascii_eq_fold(tag, "jsonseq"), ascii_eq_fold(tag, "json-seq"), ascii_eq_fold(tag, "rfc7464"):
		return .Seq
	}
	return base
}

format_by_name :: proc "contextless" (name: string) -> (entry: Format_Entry, ok: bool) {
	if len(name) == 0 {
		return {}, false
	}
	for m in FORMAT_META {
		if ascii_eq_fold(name, m.name) {
			return entry_of_id(m.id)
		}
		for alias in m.aliases {
			if ascii_eq_fold(name, alias) {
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
	framing = json_framing_for_tag(name, entry.default_framing) if .Json_Tag_Framing in entry.caps else entry.default_framing
	return entry, framing, true
}
