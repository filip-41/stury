package stury

import "base:runtime"
import "core:fmt"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/jsonpath"
import "stury:lib/query"
import "stury:lang/sq"
import "stury:lang/sql"
import "stury:lang/xpath"

// Compiled query program lifecycle (`jq`, RFC 9535 `jsonpath`, stateless `sql`),
// standard cross-language `embed_registry`, relational hash-join helpers, and multi-source auxiliary forwards.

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
		if w.plan.contract.allocator.procedure == nil {
			jq.destroy_program(inner)
			free(w, allocator)
			return nil, OOM_JQ_ERRORS[:]
		}
		w.has_plan = true
	}
	return w, errors
}

// Builds the standard `query.Embed_Registry` (`~jq`, `~sql`, `~jsonpath`, `~css`, `~xpath`, `~sq`, `~peg`).
embed_registry :: proc "contextless" (sq_shadow_policy: Sq_Shadow_Policy = .Warn) -> query.Embed_Registry {
	reg: query.Embed_Registry
	reg.providers[.Jq] = jq.embed_provider()
	reg.providers[.Sql] = sql.embed_provider()
	reg.providers[.Jsonpath] = jsonpath.embed_provider()
	reg.providers[.Css] = engine.css_embed_provider()
	reg.providers[.Xpath] = xpath.embed_provider()
	reg.providers[.Sq] = sq.embed_provider(sq_shadow_policy)
	reg.providers[.Peg] = query.peg_embed_provider()
	return reg
}

jq_compile :: proc(src: string, opts: jq.Compile_Options = {}, allocator := context.allocator) -> (prog: ^Jq_Program, errors: []jq.Compile_Error) {
	eff := opts
	reg: query.Embed_Registry
	if eff.embed == nil {
		reg = embed_registry()
		eff.embed = &reg
	}
	inner, errs := jq.compile(src, eff, allocator)
	return wrap_jq_program(inner, errs, allocator)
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
// When `src` is provided and an error carries a byte location, prepends `line:col: ` to each located error.
jq_compile_error_message :: proc(errors: []jq.Compile_Error, allocator := context.allocator, src := "") -> string {
	if len(errors) == 0 {
		return ""
	}
	b := strings.builder_make(0, 128, allocator)
	last_src := ""
	last_off, line, col := 0, 1, 1
	for e, i in errors {
		if i > 0 {
			strings.write_string(&b, "; ")
		}
		esrc := e.src if len(e.src) > 0 else src
		if len(esrc) > 0 && e.kind == .Located && e.loc.start >= 0 {
			off := min(e.loc.start, len(esrc))
			if raw_data(esrc) != raw_data(last_src) || len(esrc) != len(last_src) || off < last_off {
				last_src, last_off, line, col = esrc, 0, 1, 1
			}
			for j in last_off ..< off {
				if esrc[j] == '\n' { line += 1; col = 1 } else { col += 1 }
			}
			last_off = off
			if len(e.file) > 0 { fmt.sbprintf(&b, "%s:", e.file) }
			fmt.sbprintf(&b, "%d:%d: ", line, col)
		} else if len(e.file) > 0 {
			fmt.sbprintf(&b, "%s: ", e.file)
		}
		strings.write_string(&b, e.msg)
	}
	return strings.to_string(b)
}

// Multi-source auxiliary loading over any format spec.
Aux_Source :: engine.Aux_Source
Aux_Set :: engine.Aux_Set
load_aux_sources :: engine.load_aux_sources
aux_binding_for :: engine.aux_binding_for
aux_binding_to_value :: engine.aux_binding_to_value

// JSONPath frontend compile/destroy entry points.
Jsonpath_Program :: jsonpath.Program
jsonpath_compile :: jsonpath.compile
jsonpath_destroy :: jsonpath.destroy_program

// XPath 1.0 frontend compile/destroy entry points.
Xpath_Program :: xpath.Program
Xpath_Ns_Binding :: xpath.Ns_Binding
xpath_compile :: xpath.compile
xpath_destroy :: xpath.destroy_program

// Stateless SQL frontend compile/destroy entry points.
Sql_Program :: sql.Program
Sql_Compile_Options :: sql.Compile_Options
sql_destroy :: sql.destroy_program

sql_compile :: proc(src: string, opts := Sql_Compile_Options{}, allocator := context.allocator) -> (prog: ^Sql_Program, err: query.Compile_Error) {
	eff := opts
	reg: query.Embed_Registry
	if eff.embed == nil {
		reg = embed_registry()
		eff.embed = &reg
	}
	return sql.compile(src, eff, allocator)
}
