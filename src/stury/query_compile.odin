package stury

import "base:runtime"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/jsonpath"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:lang/xpath"

// Compiled query program lifecycle (`jq`, RFC 9535 `jsonpath`, stateless `sql`),
// standard 4-language `embed_registry`, relational hash-join helpers, and multi-source auxiliary forwards.

// Cached analyzed `jq.Plan` lets `jq_run` avoid re-analyzing the AST per invocation
// and safely share a single `^Jq_Program` concurrently across threads.
Jq_Program :: struct {
	prog:      ^jq.Program,
	plan:      jq.Plan,
	has_plan:  bool,
	allocator: runtime.Allocator,
}

@(private = "file", rodata)
OOM_JQ_ERRORS := [1]jq.Compile_Error{{msg = "out of memory", kind = .Unlocated}}

@(private = "file")
wrap_jq_program :: proc(inner: ^jq.Program, errors: []jq.Compile_Error, allocator: runtime.Allocator) -> (prog: ^Jq_Program, out_errors: []jq.Compile_Error) {
	if inner == nil {
		return nil, errors
	}
	w, err := new(Jq_Program, allocator)
	if err != nil || w == nil {
		jq.destroy_program(inner)
		return nil, OOM_JQ_ERRORS[:]
	}
	w.prog = inner
	w.allocator = allocator
	if len(errors) == 0 {
		w.plan = jq.analyze(inner, {materialize_each = true}, allocator)
		w.has_plan = true
	}
	return w, errors
}

// Builds the standard 5-language `query.Embed_Registry` (`~jq`, `~sql`, `~jsonpath`, `~css`, `~xpath`).
embed_registry :: proc "contextless" () -> query.Embed_Registry {
	reg: query.Embed_Registry
	reg.providers[.Jq] = jq.embed_provider()
	reg.providers[.Sql] = sql.embed_provider()
	reg.providers[.Jsonpath] = jsonpath.embed_provider()
	reg.providers[.Css] = engine.css_embed_provider()
	reg.providers[.Xpath] = xpath.embed_provider()
	return reg
}

@(private = "file")
jq_compile_inner :: proc(src: string, opts: jq.Compile_Options, with_joins: bool, allocator: runtime.Allocator) -> (prog: ^Jq_Program, errors: []jq.Compile_Error) {
	eff := opts
	reg: query.Embed_Registry
	if eff.embed == nil {
		reg = embed_registry()
		eff.embed = &reg
	}
	inner: ^jq.Program
	errs: []jq.Compile_Error
	if with_joins {
		inner, errs = jq.compile_with_joins(src, eff, allocator)
	} else {
		inner, errs = jq.compile(src, eff, allocator)
	}
	return wrap_jq_program(inner, errs, allocator)
}

jq_compile :: proc(src: string, opts: jq.Compile_Options = {}, allocator := context.allocator) -> (prog: ^Jq_Program, errors: []jq.Compile_Error) {
	return jq_compile_inner(src, opts, false, allocator)
}

jq_compile_with_joins :: proc(src: string, opts: jq.Compile_Options = {}, allocator := context.allocator) -> (prog: ^Jq_Program, errors: []jq.Compile_Error) {
	return jq_compile_inner(src, opts, true, allocator)
}

jq_destroy :: proc(prog: ^Jq_Program) {
	if prog == nil {
		return
	}
	if prog.has_plan {
		jq.destroy_plan(&prog.plan)
	}
	jq.destroy_program(prog.prog)
	free(prog, prog.allocator)
}

// Formats compile errors from `jq_compile` into a single diagnostic string owned by `allocator`.
jq_compile_error_message :: proc(errors: []jq.Compile_Error, allocator := context.allocator) -> string {
	if len(errors) == 0 {
		return ""
	}
	total := 0
	for e, i in errors {
		add := len(e.msg) + (2 if i > 0 else 0)
		if add > max(int) - total {
			return ""
		}
		total += add
	}
	if total == 0 {
		return ""
	}
	b, berr := strings.builder_make_len_cap(0, total, allocator)
	if berr != nil || cap(b.buf) < total {
		strings.builder_destroy(&b)
		return ""
	}
	for e, i in errors {
		if i > 0 {
			strings.write_string(&b, "; ")
		}
		strings.write_string(&b, e.msg)
	}
	return strings.to_string(b)
}

// Native jq and query-heap relational hash-join helpers.
Join_Index_Mode :: jq.Join_Index_Mode

jq_join_lookup_object :: proc(
	h: ^query.Heap,
	right_collection: query.Value,
	key_prog: ^Jq_Program,
	mode := Join_Index_Mode.Last,
	hooks: ^jq.Hooks = nil,
	globals: []query.Value = nil,
	steps := 0,
) -> (res: query.Value, status: query.Status) {
	return jq.join_lookup_object(h, right_collection, key_prog.prog if key_prog != nil else nil, mode, hooks, globals, steps)
}

jq_join_hash_eval :: proc(
	h: ^query.Heap,
	left_collection: query.Value,
	right_idx: ^query.Hash_Index,
	left_key_prog: ^Jq_Program,
	kind := query.Join_Kind.Inner,
	combine := query.Join_Combine.Pair,
	hooks: ^jq.Hooks = nil,
	globals: []query.Value = nil,
	steps := 0,
) -> (res: query.Value, status: query.Status) {
	return jq.join_hash_eval(h, left_collection, right_idx, left_key_prog.prog if left_key_prog != nil else nil, kind, combine, hooks, globals, steps)
}

hash_join_fields :: query.hash_join_fields

// Multi-source auxiliary loading and streaming join execution over any format spec.
Aux_Source :: engine.Aux_Source
Aux_Set :: engine.Aux_Set
load_aux_sources :: engine.load_aux_sources
aux_binding_for :: engine.aux_binding_for
aux_binding_to_value :: engine.aux_binding_to_value
aux_binding_hash_index :: engine.aux_binding_hash_index
execute_with_sources :: engine.execute_with_sources

// JSONPath frontend compile/destroy entry points.
Jsonpath_Program :: jsonpath.Program
jsonpath_compile :: jsonpath.compile
jsonpath_destroy :: jsonpath.destroy_program

// XPath 1.0 frontend compile/destroy entry points.
Xpath_Program :: xpath.Program
Xpath_Compile_Options :: xpath.Compile_Options
Xpath_Compile_Error :: xpath.Compile_Error
Xpath_Ns_Binding :: xpath.Ns_Binding
xpath_compile :: xpath.compile
xpath_destroy :: xpath.destroy_program

// Stateless SQL frontend compile/destroy entry points.
Sql_Program :: sql.Program
Sql_Compile_Options :: sql.Compile_Options
Sql_Compile_Error :: sql.Compile_Error
sql_destroy :: sql.destroy_program
sql_destroy_compile_error :: sql.destroy_compile_error

sql_compile :: proc(src: string, opts := Sql_Compile_Options{}, allocator := context.allocator) -> (prog: ^Sql_Program, err: Sql_Compile_Error) {
	eff := opts
	reg: query.Embed_Registry
	if eff.embed == nil {
		reg = embed_registry()
		eff.embed = &reg
	}
	return sql.compile(src, eff, allocator)
}
