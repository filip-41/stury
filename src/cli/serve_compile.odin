package cli

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"
import "stury:stury"

// Compile and cache acquisition for `stury serve`.

@(private = "file", optimization_mode = "favor_size")
build_jq_opts_key :: proc(var_names: []string, allow_files: bool, root_dir: string, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 64, alloc)
	strings.write_string(&sb, "jq:")
	if allow_files {
		strings.write_string(&sb, "f=1:")
		strings.write_string(&sb, root_dir)
	} else {
		strings.write_string(&sb, "f=0")
	}
	if len(var_names) > 0 {
		strings.write_string(&sb, ":v=")
		for v, i in var_names {
			if i > 0 { strings.write_byte(&sb, 0) }
			strings.write_string(&sb, v)
		}
	}
	return strings.to_string(sb)
}

@(private = "file", optimization_mode = "favor_size")
build_schema_opts_key :: proc(
	sfmt: Serve_Schema_Fmt,
	draft: Maybe(schema.Draft),
	format_assert: bool,
	skip_formats: rules.String_Formats,
	dups: tape.Duplicates,
	budget: tape.Budget,
	allow_files: bool,
	root_dir: string,
	alloc: runtime.Allocator,
) -> string {
	sb := strings.builder_make(0, 80, alloc)
	sf_bits := transmute(u32)skip_formats
	switch sfmt {
	case .Json, .Yaml:
		d_int := -1
		if dv, has_d := draft.?; has_d { d_int = int(dv) }
		fmt.sbprintf(&sb, "sc:%d:%d:%d:%x:%d:%d:%d:%d:%d:%d:%d", int(sfmt), d_int, 1 if format_assert else 0, sf_bits, int(dups), budget.depth, budget.nodes, budget.memory, budget.steps, budget.expansion, 1 if allow_files else 0)
		if allow_files {
			strings.write_byte(&sb, ':')
			strings.write_string(&sb, root_dir)
		}
	case .Ddl:
		fmt.sbprintf(&sb, "sc:%d:%d:%x", int(sfmt), 1 if format_assert else 0, sf_bits)
	case .Xsd, .Dtd:
		fmt.sbprintf(&sb, "sc:%d:%d:%x:%d:%d:%d:%d:%d", int(sfmt), 1 if format_assert else 0, sf_bits, budget.depth, budget.nodes, budget.memory, budget.steps, budget.expansion)
	}
	return strings.to_string(sb)
}

// Allocates and populates a `Serve_Cache_Entry`, cloning keys with OOM cleanup, and inserts into `srv.cache`.
@(private = "file", optimization_mode = "favor_size")
serve_cache_finish_entry :: proc(
	srv: ^Serve_State,
	proto: Serve_Cache_Entry,
	opts_key, source: string,
	req_alloc: runtime.Allocator,
) -> (entry: ^Serve_Cache_Entry, cached: bool, err_code, err_msg: string, err_line, err_col: u64) {
	ca := srv.cache.s3.alloc
	ne, aerr := new(Serve_Cache_Entry, ca)
	if aerr != nil || ne == nil {
		tmp := proto
		tmp.allocator = ca
		serve_cache_entry_destroy_fields(&tmp)
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc), 0, 0
	}
	kh := fnv1a_u64(proto.kind, opts_key, source)
	ne^ = proto
	ne.key_hash = kh
	ne.key_hex = format_hex_u64(kh)
	ne.refcount = 1
	ne.allocator = ca
	ok_key, kerr := strings.clone(opts_key, ca)
	if kerr != nil {
		serve_cache_entry_destroy(ne)
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc), 0, 0
	}
	ne.opts_key = ok_key
	ok_src, serr := strings.clone(source, ca)
	if serr != nil {
		serve_cache_entry_destroy(ne)
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc), 0, 0
	}
	ne.source = ok_src
	return serve_cache_put(&srv.cache, ne), false, "", "", 0, 0
}

@(private = "file", optimization_mode = "favor_size")
serve_compile_offset_err :: proc(
	has_err: bool,
	source: string,
	offset: int,
	msg, fallback_msg, oom_msg: string,
	req_alloc: runtime.Allocator,
) -> (entry: ^Serve_Cache_Entry, cached: bool, err_code, err_msg: string, err_line, err_col: u64) {
	if !has_err {
		return nil, false, "INTERNAL_ERROR", strings.clone(oom_msg, req_alloc), 0, 0
	}
	pl := tape.offset_place(transmute([]u8)source, nil, u64(max(offset, 0)))
	return nil, false, "COMPILE_ERROR", strings.clone(msg if msg != "" else fallback_msg, req_alloc), pl.line, pl.col
}

@(private, optimization_mode = "favor_size")
serve_compile_or_get_jq :: proc(
	srv: ^Serve_State,
	source: string,
	sorted_vars: []string,
	req_alloc: runtime.Allocator,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	opts_key := build_jq_opts_key(sorted_vars, srv.allow_files, srv.root_dir, req_alloc)
	defer delete(opts_key, req_alloc)
	if hit, ok := serve_cache_get(&srv.cache, .Jq, opts_key, source); ok {
		if len(hit.deps) == 0 || serve_deps_fresh(hit.deps, req_alloc) {
			return hit, true, "", "", 0, 0
		}
		serve_cache_remove(&srv.cache, hit)
		serve_cache_entry_release(hit)
	}

	ca := srv.cache.s3.alloc
	// G218-F03: jq.compile stores opts.variables without cloning; own variable names in cache allocator `ca`.
	owned_vars := make([dynamic]string, 0, len(sorted_vars), ca)
	keep_owned := false
	defer if !keep_owned {
		for ov in owned_vars { delete(ov, ca) }
		delete(owned_vars)
	}
	all_vars := make([dynamic]string, 0, len(sorted_vars) + 2, req_alloc)
	defer delete(all_vars)
	append(&all_vars, "ARGS", "JQ_BUILD_CONFIGURATION")
	for v in sorted_vars {
		if !slice.contains(all_vars[:], v) {
			cv, cerr := strings.clone(v, ca)
			if cerr != nil {
				return nil, false, "INTERNAL_ERROR", strings.clone("out of memory compiling jq filter", req_alloc), 0, 0
			}
			append(&owned_vars, cv)
			append(&all_vars, cv)
		}
	}

	mod_ctx := Serve_Mod_Compile_Ctx{srv = srv, dep_alloc = ca}
	mod_ctx.deps.allocator = ca
	defer if !keep_owned {
		for d in mod_ctx.deps { delete(d.canon_path, ca) }
		delete(mod_ctx.deps)
	}
	deny_search := [1]string{"."}
	compile_search := srv.mod_search_dirs[:] if srv.allow_files else deny_search[:]
	mods := jq.Modules{
		loader = {data = &mod_ctx, read = serve_jq_mod_read_compile, parse_json = engine.parse_json_hook},
		search = compile_search,
		origin = srv.root_dir if srv.allow_files else ".",
	}
	embed_reg := stury.embed_registry()
	prog, errs := stury.jq_compile(source, {variables = all_vars[:], modules = mods, embed = &embed_reg}, ca)
	if len(errs) > 0 || prog == nil {
		defer stury.jq_destroy(prog)
		if mod_ctx.budget_exceeded {
			return nil, false, "BUDGET_EXCEEDED", strings.clone("jq module file exceeds memory budget", req_alloc), 0, 0
		}
		if mod_ctx.denied {
			msg := "jq module file access is disabled (start server with --allow-files)" if !srv.allow_files else "jq module file access denied outside allowed directories"
			return nil, false, "FORBIDDEN_IO", strings.clone(msg, req_alloc), 0, 0
		}
		if len(errs) > 0 {
			e0 := errs[0]
			if e0.kind == .Located && len(e0.src) > 0 {
				pl := tape.offset_place(transmute([]u8)e0.src, nil, u64(max(e0.loc.start, 0)))
				err_line, err_col = pl.line, pl.col
			}
			msg := stury.jq_compile_error_message(errs, req_alloc)
			return nil, false, "COMPILE_ERROR", msg, err_line, err_col
		}
		return nil, false, "INTERNAL_ERROR", strings.clone("out of memory compiling jq filter", req_alloc), 0, 0
	}

	// Replace stack-bound compile-time module context with server-lifetime state before caching
	// so runtime `modulemeta` never dereferences a dead stack frame or races across workers.
	if srv.allow_files {
		prog.prog.modules = {
			loader = {data = srv, read = serve_jq_mod_read_runtime, parse_json = engine.parse_json_hook},
			search = srv.mod_search_dirs[:],
			origin = srv.root_dir,
		}
	} else {
		prog.prog.modules = {}
	}

	keep_owned = true
	return serve_cache_finish_entry(srv, {kind = .Jq, jq_prog = prog, owned_vars = owned_vars[:], deps = mod_ctx.deps[:]}, opts_key, source, req_alloc)
}

@(private, optimization_mode = "favor_size")
serve_compile_or_get_jsonpath :: proc(
	srv: ^Serve_State,
	source: string,
	req_alloc: runtime.Allocator,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	opts_key := "jp"
	if hit, ok := serve_cache_get(&srv.cache, .Jsonpath, opts_key, source); ok {
		return hit, true, "", "", 0, 0
	}

	ca := srv.cache.s3.alloc
	prog, jerr := stury.jsonpath_compile(source, {}, ca)
	if jerr.kind != .None || prog == nil {
		if prog != nil { stury.jsonpath_destroy(prog) }
		return serve_compile_offset_err(jerr.kind != .None, source, jerr.offset, jerr.message, "invalid JSONPath expression", "out of memory compiling JSONPath query", req_alloc)
	}

	return serve_cache_finish_entry(srv, {kind = .Jsonpath, jp_prog = prog}, opts_key, source, req_alloc)
}


@(private = "file", optimization_mode = "favor_size")
build_sq_opts_key :: proc(allow_files: bool, root_dir: string, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 32, alloc)
	strings.write_string(&sb, "sq:")
	if allow_files {
		strings.write_string(&sb, "f=1:")
		strings.write_string(&sb, root_dir)
	} else {
		strings.write_string(&sb, "f=0")
	}
	return strings.to_string(sb)
}

@(private, optimization_mode = "favor_size")
serve_compile_or_get_sq :: proc(
	srv: ^Serve_State,
	source: string,
	req_alloc: runtime.Allocator,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	opts_key := build_sq_opts_key(srv.allow_files, srv.root_dir, req_alloc)
	defer delete(opts_key, req_alloc)
	if hit, ok := serve_cache_get(&srv.cache, .Sq, opts_key, source); ok {
		if len(hit.deps) == 0 || serve_deps_fresh(hit.deps, req_alloc) {
			return hit, true, "", "", 0, 0
		}
		serve_cache_remove(&srv.cache, hit)
		serve_cache_entry_release(hit)
	}
	ca := srv.cache.s3.alloc
	mod_ctx := Serve_Mod_Compile_Ctx{srv = srv, dep_alloc = ca}
	mod_ctx.deps.allocator = ca
	keep_owned := false
	defer if !keep_owned {
		for d in mod_ctx.deps { delete(d.canon_path, ca) }
		delete(mod_ctx.deps)
	}
	sq_span: stury.Sq_Span
	sq_err_file := ""
	sq_err_src := ""
	prog, cerr, cmsg := stury.sq_compile(source, {
		resolver = {user = &mod_ctx, resolve = serve_sq_resolve_compile},
	}, ca, err_span = &sq_span, err_file = &sq_err_file, err_src = &sq_err_src)
	if cerr != .None || prog == nil {
		if prog != nil { stury.sq_destroy(prog) }
		defer {
			if cmsg != "" { delete(cmsg, ca) }
			if sq_err_file != "" { delete(sq_err_file, ca) }
			if sq_err_src != "" { delete(sq_err_src, ca) }
		}
		if mod_ctx.budget_exceeded {
			return nil, false, "BUDGET_EXCEEDED", strings.clone("included sq file exceeds memory budget", req_alloc), 0, 0
		}
		if mod_ctx.denied {
			msg := "sq include file access is disabled (start server with --allow-files)" if !srv.allow_files else "sq include file access denied outside allowed directories"
			return nil, false, "FORBIDDEN_IO", strings.clone(msg, req_alloc), 0, 0
		}
		err_text := sq_err_src if len(sq_err_src) > 0 else source
		return serve_compile_offset_err(cerr != .None, err_text, sq_span.lo, cmsg, "invalid sq program", "out of memory compiling sq program", req_alloc)
	}
	keep_owned = true
	return serve_cache_finish_entry(srv, {kind = .Sq, sq_prog = prog, deps = mod_ctx.deps[:]}, opts_key, source, req_alloc)
}

@(private, optimization_mode = "favor_size")
serve_compile_or_get_sql :: proc(
	srv: ^Serve_State,
	source: string,
	req_alloc: runtime.Allocator,
	null_missing_columns := false,
	var_names: []string = nil,
	aux_names: []string = nil,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	sb := strings.builder_make(0, 32, req_alloc)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "sql:nmc" if null_missing_columns else "sql")
	if len(var_names) > 0 {
		strings.write_string(&sb, "|v:")
		for vn, i in var_names {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, vn)
		}
	}
	if len(aux_names) > 0 {
		strings.write_string(&sb, "|a:")
		for an, i in aux_names {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, an)
		}
	}
	opts_key := strings.to_string(sb)
	if hit, ok := serve_cache_get(&srv.cache, .Sql, opts_key, source); ok {
		return hit, true, "", "", 0, 0
	}

	ca := srv.cache.s3.alloc
	prog, serr := stury.sql_compile(source, {
		permissive   = null_missing_columns,
		visible_vars = var_names,
		aux_names    = aux_names,
	}, ca)
	if serr.kind != .None || prog == nil {
		defer query.destroy_compile_error(&serr)
		if prog != nil { stury.sql_destroy(prog) }
		return serve_compile_offset_err(serr.kind != .None, source, serr.offset, serr.message, "invalid SQL query", "out of memory compiling SQL query", req_alloc)
	}

	return serve_cache_finish_entry(srv, {kind = .Sql, sql_prog = prog}, opts_key, source, req_alloc)
}

@(private, optimization_mode = "favor_size")
serve_compile_or_get_schema :: proc(
	srv: ^Serve_State,
	source: string,
	sfmt: Serve_Schema_Fmt,
	draft: Maybe(schema.Draft),
	format_assert: bool,
	dups: tape.Duplicates,
	budget: tape.Budget,
	req_alloc: runtime.Allocator,
) -> (
	entry: ^Serve_Cache_Entry,
	cached: bool,
	err_code, err_msg: string,
	err_line, err_col: u64,
) {
	opts_key := build_schema_opts_key(sfmt, draft, format_assert, srv.o.no_formats, dups, budget, srv.allow_files, srv.root_dir, req_alloc)
	defer delete(opts_key, req_alloc)
	if hit, ok := serve_cache_get(&srv.cache, .Schema, opts_key, source); ok {
		return hit, true, "", "", 0, 0
	}

	ca := srv.cache.s3.alloc
	src_bytes := transmute([]u8)source
	sc: ^schema.Compiled

	switch sfmt {
	case .Json, .Yaml:
		fmt_id := engine.Format_Id.Yaml if sfmt == .Yaml else .Json
		deny_ctx := Serve_Ref_Deny_Ctx{}
		rc: Ref_Ctx
		loader: schema.Ref_Loader
		if srv.allow_files {
			rc = {
				dir          = srv.root_dir,
				mounts       = srv.o.schema_ref_maps[:],
				index        = &srv.ref_index,
				index_lock   = &srv.ref_index_lock,
				index_budget = srv.budget,
				default_id   = fmt_id,
				dups         = dups,
				budget       = budget,
				alloc        = ca,
			}
			loader = {data = &rc, load_doc = schema_vfs_load_doc}
		} else {
			loader = {data = &deny_ctx, load_doc = serve_ref_deny_doc}
		}
		sopts := schema.Options{
			format_assert = format_assert,
			skip_formats  = srv.o.no_formats,
			reader        = engine.schema_reader(fmt_id),
			meta          = engine.schema_reader(.Json),
			loader        = loader,
			draft         = draft,
			dups          = dups,
			budget        = budget,
		}
		cerr: schema.Error
		sc, cerr = schema.compile_text(src_bytes, sopts, ca)
		if cerr.kind != .None || sc == nil {
			defer schema.error_destroy(&cerr)
			if sc != nil { stury.schema_destroy(sc) }
			if deny_ctx.denied {
				return nil, false, "FORBIDDEN_IO", strings.clone("external $ref file access is disabled (start server with --allow-files)", req_alloc), 0, 0
			}
			if cerr.kind == .No_Memory || (cerr.tape_err != nil && is_tape_exceeded(cerr.tape_err)) {
				return nil, false, "BUDGET_EXCEEDED", strings.clone(cerr.message if cerr.message != "" else "schema compilation budget exceeded", req_alloc), 0, 0
			}
			if cerr.at != tape.NO_BYTE && len(src_bytes) > 0 {
				pl := tape.offset_place(src_bytes, nil, min(cerr.at, u64(len(src_bytes))))
				err_line, err_col = pl.line, pl.col
			}
			msg := strings.clone(cerr.message if cerr.message != "" else "invalid schema", req_alloc)
			return nil, false, "COMPILE_ERROR", msg, err_line, err_col
		}

	case .Ddl:
		derr: ddl.Error
		sc, derr = stury.schema_compile_ddl(src_bytes, {assert_format = format_assert}, ca)
		if derr.kind != .None || sc == nil {
			defer ddl.error_destroy(&derr)
			if sc != nil { stury.schema_destroy(sc) }
			code := "BUDGET_EXCEEDED" if derr.kind == .No_Memory else "COMPILE_ERROR"
			msg := strings.clone(derr.message if derr.message != "" else "invalid SQL DDL schema", req_alloc)
			return nil, false, code, msg, u64(derr.line), u64(derr.col)
		}

	case .Xsd, .Dtd:
		xerr: xsd.Error
		if sfmt == .Xsd {
			sc, xerr = stury.schema_compile_xsd(src_bytes, {assert_format = format_assert, budget = budget}, ca)
		} else {
			sc, xerr = stury.schema_compile_dtd(src_bytes, {budget = budget}, ca)
		}
		if xerr.kind != .None || sc == nil {
			defer xsd.error_destroy(&xerr)
			if sc != nil { stury.schema_destroy(sc) }
			code := "BUDGET_EXCEEDED" if (xerr.kind == .Budget_Exceeded || xerr.kind == .No_Memory) else "COMPILE_ERROR"
			fallback := "invalid XSD schema" if sfmt == .Xsd else "invalid DTD schema"
			return nil, false, code, strings.clone(xerr.message if xerr.message != "" else fallback, req_alloc), u64(xerr.line), u64(xerr.col)
		}
	}

	return serve_cache_finish_entry(srv, {kind = .Schema, schema_prog = sc}, opts_key, source, req_alloc)
}
