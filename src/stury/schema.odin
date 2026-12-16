package stury

import "base:runtime"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import schema_check "stury:lib/schema/check"
import ddl_pkg "stury:lib/schema/ddl"
import model_pkg "stury:lib/schema/model"
import "stury:lib/schema/rules"
import schema_pkg "stury:lib/schema/schema"
import xsd_pkg "stury:lib/schema/xsd"
import "stury:lang/sql"

// Schema compilation (JSON Schema, SQL DDL, XSD, DTD), streaming/document schema checking,
// static filter-against-schema checking (jq, JSONPath, SQL), and typed model/migration/validator forwards.

Table_Meta :: ddl_pkg.Table_Meta
Xsd_Meta :: xsd_pkg.Schema_Meta

schema_destroy :: schema_pkg.destroy
schema_error_destroy :: schema_pkg.error_destroy
destroy_check_result :: schema_check.result_destroy

// Streaming schema validation accepting `^schema_check.Plan` or compiled `^schema.Compiled`.
check_schema :: proc {
	check_schema_plan,
	check_schema_compiled,
}

// Document schema validation accepting `^schema_check.Plan` or compiled `^schema.Compiled`.
check_document :: proc {
	engine.check_document,
	check_document_compiled,
}

@(private = "file", require_results)
check_schema_plan :: proc(
	src: []u8,
	spec: Spec,
	plan: ^schema_check.Plan,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
	dsv_opts := tape.Dsv_Options{},
	yaml_opts := tape.Yaml_Options{},
	xml_opts := tape.Xml_Options{},
	sheet_opts := tape.Sheet_Options{},
) -> schema_check.Result {
	if spec == nil {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	eff, _, owned, derr := engine.maybe_decompress(src, spec, engine.decompress_opts_for_budget(opts.budget), allocator)
	if derr != .None {
		switch derr {
		case .None:
		case .Limit_Exceeded: return {valid = false, err = {kind = .Exceeded, at = tape.NO_BYTE, expected = "memory"}}
		case .Out_Of_Memory:  return {valid = false, err = {kind = .No_Memory}}
		case .Unsupported:    return {valid = false, err = {kind = .Bad_Option, keyword = "compression"}}
		case .Invalid:        return {valid = false, err = {kind = .Walk, walk_err = tape.Fault{at = 0, kind = .Bad_Char}}}
		}
	}
	defer if owned { delete(eff, allocator) }
	return engine.check_schema(eff, spec, plan, opts, sink, allocator, dsv_opts, yaml_opts, xml_opts, sheet_opts)
}

@(private = "file", require_results)
check_schema_compiled :: proc(
	src: []u8,
	spec: Spec,
	compiled: ^schema_pkg.Compiled,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
	dsv_opts := tape.Dsv_Options{},
	yaml_opts := tape.Yaml_Options{},
	xml_opts := tape.Xml_Options{},
	sheet_opts := tape.Sheet_Options{},
) -> schema_check.Result {
	if compiled == nil {
		return {valid = false, err = {kind = .Bad_Option, keyword = "schema"}}
	}
	return check_schema_plan(src, spec, &compiled.plan, opts, sink, allocator, dsv_opts, yaml_opts, xml_opts, sheet_opts)
}

@(private = "file", require_results)
check_document_compiled :: proc(
	doc: ^Document,
	compiled: ^schema_pkg.Compiled,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
) -> schema_check.Result {
	if compiled == nil {
		return {valid = false, err = {kind = .Bad_Option, keyword = "schema"}}
	}
	return engine.check_document(doc, &compiled.plan, opts, sink, allocator)
}

// Compiles JSON Schema text, read as JSON unless `opts.reader` names another format.
schema_compile :: proc(src: []u8, opts := schema_pkg.Options{}, allocator := context.allocator) -> (^schema_pkg.Compiled, schema_pkg.Error) {
	o := opts
	if o.reader.reads == nil {
		o.reader = engine.schema_reader(.Json)
	}
	return schema_pkg.compile_text(src, o, allocator)
}

// Allocates a heap `rules.Description` from `desc` (taking ownership on both success and failure)
// and compiles it into a `schema.Compiled` plan.
@(private = "file")
compile_desc_to_compiled :: proc(desc: rules.Description, allocator: runtime.Allocator, budget := tape.Budget{}) -> (c: ^schema_pkg.Compiled, no_mem: bool, ok: bool) {
	d, aerr := new(rules.Description, allocator)
	if aerr != nil || d == nil {
		tmp := desc
		rules.description_destroy(&tmp)
		return nil, true, false
	}
	d^ = desc
	cerr: schema_pkg.Error
	c, cerr = schema_pkg.compile_description(d, {budget = budget}, allocator)
	if cerr.kind != .None {
		nm := cerr.kind == .No_Memory
		schema_pkg.error_destroy(&cerr)
		rules.description_destroy(d)
		free(d, allocator)
		return nil, nm, false
	}
	c.owns_description = true
	return c, false, true
}

@(private = "file")
schema_compile_ddl_inner :: proc(
	src: []u8,
	opts: ddl_pkg.Compile_Options,
	allocator: runtime.Allocator,
	meta: ^Table_Meta,
) -> (
	^schema_pkg.Compiled,
	ddl_pkg.Error,
) {
	d, derr := ddl_pkg.compile_description(src, opts, allocator, meta)
	if derr.kind != .None { return nil, derr }
	c, nm, ok := compile_desc_to_compiled(d, allocator)
	if !ok {
		if meta != nil { ddl_pkg.table_meta_destroy(meta) }
		return nil, {kind = .No_Memory if nm else .Bad_Check}
	}
	return c, {}
}

schema_compile_ddl :: proc(src: []u8, opts := ddl_pkg.Compile_Options{}, allocator := context.allocator) -> (^schema_pkg.Compiled, ddl_pkg.Error) {
	return schema_compile_ddl_inner(src, opts, allocator, nil)
}

@(require_results)
schema_compile_ddl_with_meta :: proc(
	src: []u8,
	opts := ddl_pkg.Compile_Options{},
	allocator := context.allocator,
) -> (
	compiled: ^schema_pkg.Compiled,
	meta: Table_Meta,
	err: ddl_pkg.Error,
) {
	compiled, err = schema_compile_ddl_inner(src, opts, allocator, &meta)
	return compiled, meta, err
}

@(private = "file", require_results)
finish_xsd_compile :: proc(
	d: rules.Description,
	xerr: xsd_pkg.Error,
	budget: tape.Budget,
	allocator: runtime.Allocator,
	meta: ^Xsd_Meta,
) -> (^schema_pkg.Compiled, xsd_pkg.Error) {
	if xerr.kind != .None { return nil, xerr }
	c, nm, ok := compile_desc_to_compiled(d, allocator, budget)
	if !ok {
		if meta != nil { xsd_pkg.schema_meta_destroy(meta) }
		return nil, {kind = .No_Memory if nm else .Bad_Check, message = "failed to compile checking plan"}
	}
	return c, {}
}

// Compiles a pre-built XML `Document` containing an XSD 1.0/1.1 `<xs:schema>` into a reusable `schema.Compiled` plan.
@(private = "file", require_results)
schema_compile_xsd_document :: proc(
	doc: ^Document,
	opts := xsd_pkg.Compile_Options{},
	allocator := context.allocator,
	meta: ^Xsd_Meta = nil,
) -> (
	^schema_pkg.Compiled,
	xsd_pkg.Error,
) {
	d, xerr := xsd_pkg.compile_xsd(doc, opts, allocator, meta)
	return finish_xsd_compile(d, xerr, opts.budget, allocator, meta)
}

// Compiles XSD 1.0/1.1 XML bytes into a reusable `schema.Compiled` plan.
@(private = "file", require_results)
schema_compile_xsd_bytes :: proc(
	src: []u8,
	opts := xsd_pkg.Compile_Options{},
	allocator := context.allocator,
	meta: ^Xsd_Meta = nil,
) -> (
	^schema_pkg.Compiled,
	xsd_pkg.Error,
) {
	doc, berr := engine.build(src, engine.spec_of_id(.Xml), {budget = opts.budget, dups = .Group}, allocator)
	if berr != nil {
		#partial switch e in berr {
		case runtime.Allocator_Error:
			return nil, {kind = .No_Memory, message = "out of memory"}
		case tape.Exceeded:
			return nil, {kind = .Budget_Exceeded, message = "XSD XML parse budget exceeded", offset = e.at if e.at != tape.NO_BYTE else 0}
		case tape.Fault:
			off := e.at if e.at != tape.NO_BYTE else 0
			pl := tape.offset_place(src, nil, min(off, u64(len(src))))
			return nil, {
				kind    = .Syntax,
				offset  = off,
				line    = u32(min(pl.line, u64(max(u32)))),
				col     = u32(min(pl.col, u64(max(u32)))),
				message = "malformed XSD XML document",
			}
		}
		return nil, {kind = .Syntax, message = "malformed XSD XML document"}
	}
	defer tape.destroy_document(&doc)
	return schema_compile_xsd_document(&doc, opts, allocator, meta)
}

schema_compile_xsd :: proc {
	schema_compile_xsd_bytes,
	schema_compile_xsd_document,
}

// Compiles DTD bytes (external `.dtd` or internal `<!DOCTYPE ... [...]>` subset) into a reusable `schema.Compiled` plan.
@(require_results)
schema_compile_dtd :: proc(
	src: []u8,
	opts := xsd_pkg.Compile_Options{},
	allocator := context.allocator,
	meta: ^Xsd_Meta = nil,
) -> (
	^schema_pkg.Compiled,
	xsd_pkg.Error,
) {
	d, xerr := xsd_pkg.compile_dtd(src, opts, allocator, meta)
	return finish_xsd_compile(d, xerr, opts.budget, allocator, meta)
}

// Static filter-against-schema checking (jq, RFC 9535 JSONPath, and SQL over JSON Schema and SQL DDL).
Filter_Lang :: engine.Filter_Lang
Filter_Check_Options :: engine.Filter_Check_Options
Filter_Check_Result :: engine.Filter_Check_Result

check_filter_error_message :: engine.check_filter_error_message
filter_check_result_destroy :: engine.filter_check_result_destroy

@(private = "file", require_results)
finish_check_filter_paths :: proc(
	paths: []query.Demand_Path,
	trunc: bool,
	desc: ^rules.Description,
	lang: Filter_Lang,
	opts: Filter_Check_Options,
	allocator: runtime.Allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	defer query.destroy_demand_paths(paths, allocator)
	o := opts
	o.lang = lang
	res, err = engine.check_filter_paths(paths, desc, o, allocator)
	if err == nil && trunc {
		res.truncated = true
	}
	return res, err
}

// Statically checks compiled jq program `prog` against compiled schema `compiled`.
@(require_results)
check_jq_filter :: proc(prog: ^Jq_Program, compiled: ^schema_pkg.Compiled, opts := Filter_Check_Options{}, allocator := context.allocator) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil || prog.prog == nil || compiled == nil {
		return {valid = true, allocator = allocator}, nil
	}
	return check_jq_filter_description(prog, compiled.description, opts, allocator)
}

// Statically checks compiled JSONPath program `prog` against compiled schema `compiled`.
@(require_results)
check_jsonpath_filter :: proc(prog: ^Jsonpath_Program, compiled: ^schema_pkg.Compiled, opts := Filter_Check_Options{}, allocator := context.allocator) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil || compiled == nil {
		return {valid = true, allocator = allocator}, nil
	}
	return check_jsonpath_filter_description(prog, compiled.description, opts, allocator)
}

// Statically checks compiled jq program `prog` against a raw `rules.Description`.
@(require_results)
check_jq_filter_description :: proc(prog: ^Jq_Program, desc: ^rules.Description, opts := Filter_Check_Options{}, allocator := context.allocator) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil || prog.prog == nil {
		return {valid = true, allocator = allocator}, nil
	}
	trunc := false
	paths := jq.static_paths(prog.prog, allocator, &trunc) or_return
	return finish_check_filter_paths(paths, trunc, desc, .Jq, opts, allocator)
}

// Statically checks compiled JSONPath program `prog` against a raw `rules.Description`.
@(require_results)
check_jsonpath_filter_description :: proc(prog: ^Jsonpath_Program, desc: ^rules.Description, opts := Filter_Check_Options{}, allocator := context.allocator) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil {
		return {valid = true, allocator = allocator}, nil
	}
	trunc := false
	paths := jsonpath.static_paths(prog, allocator, &trunc) or_return
	return finish_check_filter_paths(paths, trunc, desc, .Jsonpath, opts, allocator)
}

// Statically checks compiled SQL program `prog` against compiled schema `compiled`.
@(require_results)
check_sql_filter :: proc(prog: ^Sql_Program, compiled: ^schema_pkg.Compiled, opts := Filter_Check_Options{}, allocator := context.allocator) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil || compiled == nil {
		return {valid = true, allocator = allocator}, nil
	}
	return check_sql_filter_description(prog, compiled.description, opts, allocator)
}

// Statically checks compiled SQL program `prog` against a raw `rules.Description` (JSON Schema or SQL DDL).
@(require_results)
check_sql_filter_description :: proc(prog: ^Sql_Program, desc: ^rules.Description, opts := Filter_Check_Options{}, allocator := context.allocator) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil {
		return {valid = true, allocator = allocator}, nil
	}
	paths := sql.static_paths(prog, allocator) or_return
	return finish_check_filter_paths(paths, false, desc, .Sql, opts, allocator)
}

// Typed model compilation, versioned document migrations, schema compatibility checks,
// and declarative named schema validators (`x-stury-validators`) backed by `stury:lib/schema/model`.
Model :: model_pkg.Model
Model_Registry :: model_pkg.Registry
Model_Error :: model_pkg.Error
model_compile :: model_pkg.compile
model_compile_with_opts :: model_pkg.compile_with_opts
model_load_document :: model_pkg.load_document

Migration_Plan :: model_pkg.Migration_Plan
Versioned_Model :: model_pkg.Versioned_Model
migration_plan_init :: model_pkg.migration_plan_init
set_version_extractor :: model_pkg.set_version_extractor
register_migration :: model_pkg.register_migration
register_version_model :: model_pkg.register_version_model
migrate_document :: model_pkg.migrate_document
versioned_load_document :: model_pkg.versioned_load_document
check_schema_compat :: model_pkg.check_schema_compat
check_version_compat :: model_pkg.check_version_compat
verify_migration_plan_compat :: model_pkg.verify_migration_plan_compat

Validator_Registry :: model_pkg.Validator_Registry
Validator_Report :: model_pkg.Report
validator_registry_init :: model_pkg.validator_registry_init
register_named_validator :: model_pkg.register_named_validator
validator_fail :: model_pkg.fail
model_validators :: model_pkg.model_validators
schema_document :: model_pkg.schema_document
extract_schema_validators :: model_pkg.extract_schema_validators
register_schema_validators :: model_pkg.register_schema_validators
validate_schema_validators :: model_pkg.validate_schema_validators

@(private)
destroy_model_impl :: proc(m: ^Model($T)) {
	model_pkg.destroy(m)
}
