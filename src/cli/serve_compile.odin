package cli

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/schema/ddl"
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
	skip_formats: schema.String_Formats,
	dups: tape.Duplicates,
	allow_files: bool,
	root_dir: string,
	alloc: runtime.Allocator,
) -> string {
	sb := strings.builder_make(0, 64, alloc)
	sf_bits := transmute(u32)skip_formats
	switch sfmt {
	case .Json, .Yaml:
		d_int := -1
		if dv, has_d := draft.?; has_d { d_int = int(dv) }
		fmt.sbprintf(&sb, "sc:%d:%d:%d:%x:%d:%d", int(sfmt), d_int, 1 if format_assert else 0, sf_bits, int(dups), 1 if allow_files else 0)
		if allow_files {
			strings.write_byte(&sb, ':')
			strings.write_string(&sb, root_dir)
		}
	case .Ddl, .Xsd:
		fmt.sbprintf(&sb, "sc:%d:%d:%x", int(sfmt), 1 if format_assert else 0, sf_bits)
	case .Dtd:
		fmt.sbprintf(&sb, "sc:%d", int(sfmt))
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
) -> (entry: ^Serve_Cache_Entry, err_code, err_msg: string) {
	ca := srv.cache.s3.alloc
	ne, aerr := new(Serve_Cache_Entry, ca)
	if aerr != nil || ne == nil {
		tmp := proto
		tmp.allocator = ca
		serve_cache_entry_destroy_fields(&tmp)
		return nil, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc)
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
		return nil, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc)
	}
	ne.opts_key = ok_key
	ok_src, serr := strings.clone(source, ca)
	if serr != nil {
		serve_cache_entry_destroy(ne)
		return nil, "INTERNAL_ERROR", strings.clone("out of memory", req_alloc)
	}
	ne.source = ok_src
	return serve_cache_put(&srv.cache, ne), "", ""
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
		return hit, true, "", "", 0, 0
	}

	ca := srv.cache.s3.alloc
	all_vars := make([dynamic]string, 0, len(sorted_vars) + 2, req_alloc)
	defer delete(all_vars)
	append(&all_vars, "ARGS", "JQ_BUILD_CONFIGURATION")
	for v in sorted_vars {
		if !slice.contains(all_vars[:], v) {
			append(&all_vars, v)
		}
	}

	mod_ctx := Serve_Mod_Compile_Ctx{srv = srv}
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

	ne, ec, em := serve_cache_finish_entry(srv, {kind = .Jq, jq_prog = prog}, opts_key, source, req_alloc)
	if ec != "" { return nil, false, ec, em, 0, 0 }
	return ne, false, "", "", 0, 0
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
		if jerr.kind == .None {
			return nil, false, "INTERNAL_ERROR", strings.clone("out of memory compiling JSONPath query", req_alloc), 0, 0
		}
		pl := tape.offset_place(transmute([]u8)source, nil, u64(max(jerr.offset, 0)))
		msg := strings.clone(jerr.message if jerr.message != "" else "invalid JSONPath expression", req_alloc)
		return nil, false, "COMPILE_ERROR", msg, pl.line, pl.col
	}

	ne, ec, em := serve_cache_finish_entry(srv, {kind = .Jsonpath, jp_prog = prog}, opts_key, source, req_alloc)
	if ec != "" { return nil, false, ec, em, 0, 0 }
	return ne, false, "", "", 0, 0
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
		defer stury.sql_destroy_compile_error(&serr)
		if prog != nil { stury.sql_destroy(prog) }
		if serr.kind == .None {
			return nil, false, "INTERNAL_ERROR", strings.clone("out of memory compiling SQL query", req_alloc), 0, 0
		}
		pl := tape.offset_place(transmute([]u8)source, nil, u64(max(serr.offset, 0)))
		msg := strings.clone(serr.message if serr.message != "" else "invalid SQL query", req_alloc)
		return nil, false, "COMPILE_ERROR", msg, pl.line, pl.col
	}

	ne, ec, em := serve_cache_finish_entry(srv, {kind = .Sql, sql_prog = prog}, opts_key, source, req_alloc)
	if ec != "" { return nil, false, ec, em, 0, 0 }
	return ne, false, "", "", 0, 0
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
	opts_key := build_schema_opts_key(sfmt, draft, format_assert, srv.o.no_formats, dups, srv.allow_files, srv.root_dir, req_alloc)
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
		rc := Ref_Ctx{
			dir        = srv.root_dir,
			index      = &srv.ref_index if srv.allow_files else nil,
			index_lock = &srv.ref_index_lock if srv.allow_files else nil,
			default_id = fmt_id,
			dups       = dups,
			budget     = budget,
			alloc      = ca,
		}
		loader: schema.Ref_Loader
		if srv.allow_files {
			loader = {data = &rc, load_doc = schema_vfs_load_doc, load_bytes = schema_vfs_load_bytes}
		} else {
			loader = {data = &deny_ctx, load_doc = serve_ref_deny_doc, load_bytes = serve_ref_deny_bytes}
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

	case .Xsd:
		xerr: xsd.Error
		sc, xerr = stury.schema_compile_xsd(src_bytes, {assert_format = format_assert, budget = budget}, ca)
		if xerr.kind != .None || sc == nil {
			defer xsd.error_destroy(&xerr)
			if sc != nil { stury.schema_destroy(sc) }
			code := "BUDGET_EXCEEDED" if (xerr.kind == .Budget_Exceeded || xerr.kind == .No_Memory) else "COMPILE_ERROR"
			msg := strings.clone(xerr.message if xerr.message != "" else "invalid XSD schema", req_alloc)
			return nil, false, code, msg, u64(xerr.line), u64(xerr.col)
		}

	case .Dtd:
		xerr: xsd.Error
		sc, xerr = stury.schema_compile_dtd(src_bytes, {budget = budget}, ca)
		if xerr.kind != .None || sc == nil {
			defer xsd.error_destroy(&xerr)
			if sc != nil { stury.schema_destroy(sc) }
			code := "BUDGET_EXCEEDED" if (xerr.kind == .Budget_Exceeded || xerr.kind == .No_Memory) else "COMPILE_ERROR"
			msg := strings.clone(xerr.message if xerr.message != "" else "invalid DTD schema", req_alloc)
			return nil, false, code, msg, u64(xerr.line), u64(xerr.col)
		}
	}

	ne, ec, em := serve_cache_finish_entry(srv, {kind = .Schema, schema_prog = sc}, opts_key, source, req_alloc)
	if ec != "" { return nil, false, ec, em, 0, 0 }
	return ne, false, "", "", 0, 0
}
