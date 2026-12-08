// Official JSON-Schema-Test-Suite conformance runner across drafts 4, 6, 7, 2019-09, and 2020-12.
// Each compiled schema is verified across streaming verdict (`json.check`), streaming all-errors
// (`json.check` with `check.Sink`), and built-document validation (`schema.check_document`).
package schema_test

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/schema"
import "stury:testkit/util"

@(private = "file") SUITE_ROOT    :: #directory + "conformance/JSON-Schema-Test-Suite/tests/"
@(private = "file") REMOTES_ROOT  :: #directory + "conformance/JSON-Schema-Test-Suite/remotes/"
@(private = "file") REMOTE_PREFIX :: "http://localhost:1234/"

@(private = "file", rodata)
SUITE_DRAFTS := [?]struct {
	dir:   string,
	draft: schema.Draft,
}{
	{"draft2020-12", .D2020_12},
	{"draft2019-09", .D2019_09},
	{"draft7", .D07},
	{"draft6", .D06},
	{"draft4", .D04},
}

@(private = "file")
Suite_Kind :: enum u8 {
	Req,
	Opt,
	Fmt,
}

@(private = "file")
Suite_Bucket :: struct {
	groups, compiled, cases, passed, excluded, wrong: int,
}

@(private = "file")
remotes_load_bytes :: proc(_: rawptr, uri: string, allocator: runtime.Allocator) -> (bytes: []u8, owned: bool, found: bool) {
	if !strings.has_prefix(uri, REMOTE_PREFIX) { return nil, false, false }
	rel := uri[len(REMOTE_PREFIX):]
	if len(rel) == 0 || rel[0] == '/' || rel[0] == '\\' || strings.contains(rel, "..") {
		return nil, false, false
	}
	full, aerr := strings.concatenate({REMOTES_ROOT, rel}, allocator)
	if aerr != nil { return nil, false, false }
	defer delete(full, allocator)
	data, rerr := os.read_entire_file_from_path(full, allocator)
	if rerr != nil { return nil, false, false }
	return data, true, true
}

@(private = "file")
collect_json_files :: proc(dir: string, out: ^[dynamic]string, allocator: runtime.Allocator) {
	w := os.walker_create_path(dir)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		if info.type != .Regular || !strings.has_suffix(info.name, ".json") { continue }
		p, _ := strings.clone(info.fullpath, allocator)
		append(out, p)
	}
	slice.sort(out[:])
}

@(test)
json_schema_test_suite_conformance :: proc(t: ^testing.T) {
	util.deadline(t)

	json_reader := schema.Schema_Reader{format = json.as(.Json), reads = json.reads(.Json)}
	root_norm, root_alloc := strings.replace_all(SUITE_ROOT, "\\", "/")
	defer if root_alloc { delete(root_norm) }

	matrix_env, has_matrix := os.lookup_env("STURY_SCHEMA_MATRIX", context.allocator)
	defer if has_matrix { delete(matrix_env) }
	print_matrix := has_matrix && len(matrix_env) > 0

	if print_matrix {
		fmt.println("| Draft | Required Groups (Compiled) | Required Cases (Pass) | Optional Cases (Pass / Excluded) | Format Cases (Pass) | Wrong |")
		fmt.println("| :--- | ---: | ---: | ---: | ---: | ---: |")
	}

	totals: [Suite_Kind]Suite_Bucket
	for entry in SUITE_DRAFTS {
		ds: [Suite_Kind]Suite_Bucket
		files := make([dynamic]string)
		defer {
			for f in files { delete(f) }
			delete(files)
		}
		draft_dir, _ := strings.concatenate({SUITE_ROOT, entry.dir})
		defer delete(draft_dir)
		collect_json_files(draft_dir, &files, context.allocator)
		testing.expectf(t, len(files) > 0, "no suite files found in %s", draft_dir)

		for fpath in files {
			arena: mem.Dynamic_Arena
			mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
			defer mem.dynamic_arena_destroy(&arena)
			a := mem.dynamic_arena_allocator(&arena)

			norm, _ := strings.replace_all(fpath, "\\", "/", a)
			rel := strings.trim_prefix(norm, root_norm)
			kind := Suite_Kind.Fmt if strings.contains(rel, "/optional/format/") else (Suite_Kind.Opt if strings.contains(rel, "/optional/") else Suite_Kind.Req)
			optional_out := strings.has_suffix(rel, "/optional/content.json") || strings.has_suffix(rel, "/optional/dependencies-compatibility.json")

			src, rerr := os.read_entire_file_from_path(fpath, a)
			testing.expectf(t, rerr == nil, "read %s: %v", rel, rerr)
			if rerr != nil { continue }

			doc, berr := json.build(src, .Json, {}, a)
			testing.expectf(t, berr == nil, "build %s: %v", rel, berr)
			if berr != nil { continue }
			defer tape.destroy_document(&doc)

			r := tape.Reader{doc = &doc}
			git, _, gcerr := tape.children(r, tape.ROOT, a)
			testing.expectf(t, gcerr == nil, "children %s: %v", rel, gcerr)
			if gcerr != nil { continue }
			defer tape.destroy_children(&git)

			for {
				_, grp, gp := tape.next_child(r, &git, .All)
				if gp != .Found { break }
				s_node, sp := tape.member(r, grp, "schema")
				t_node, tp_mem := tape.member(r, grp, "tests")
				testing.expectf(t, sp == .Found && tp_mem == .Found, "%s: missing schema/tests", rel)
				if sp != .Found || tp_mem != .Found { continue }

				ds[kind].groups += 1
				c, cerr := schema.compile_document(&doc, s_node, {
					format_assert = kind == .Fmt,
					draft         = entry.draft,
					reader        = json_reader,
					loader        = {load_bytes = remotes_load_bytes},
				}, a)
				testing.expectf(t, cerr.kind == .None, "%s: compile failed: kind=%v kw=%q msg=%q", rel, cerr.kind, cerr.keyword, cerr.message)
				if cerr.kind != .None {
					schema.error_destroy(&cerr)
					continue
				}
				defer schema.destroy(c)
				ds[kind].compiled += 1

				tit, _, tcerr := tape.children(r, t_node, a)
				testing.expectf(t, tcerr == nil, "tests %s: %v", rel, tcerr)
				if tcerr != nil { continue }
				defer tape.destroy_children(&tit)

				for {
					_, tc, tp := tape.next_child(r, &tit, .All)
					if tp != .Found { break }
					d_node, dp := tape.member(r, tc, "data")
					v_node, vp := tape.member(r, tc, "valid")
					testing.expectf(t, dp == .Found && vp == .Found, "%s: missing data/valid", rel)
					if dp != .Found || vp != .Found { continue }

					want := doc.nodes[v_node].kind == .True
					d_bytes, _, werr := json.write(&doc, .Json, {node = d_node}, a)
					testing.expectf(t, werr == nil, "%s: write data: %v", rel, werr)
					if werr != nil { ds[kind].wrong += 1; continue }

					r_stream := json.check(d_bytes, &c.plan, .Json, c.opts, nil, a)
					from_stream := r_stream.valid
					check.result_destroy(&r_stream)

					sink: check.Sink
					r_sink := json.check(d_bytes, &c.plan, .Json, c.opts, &sink, a)
					from_sink := r_sink.valid && len(sink.entries) == 0
					check.sink_destroy(&sink)
					check.result_destroy(&r_sink)

					d_doc, dberr := json.build(d_bytes, .Json, {}, a)
					testing.expectf(t, dberr == nil, "%s: rebuild data: %v", rel, dberr)
					if dberr != nil { ds[kind].wrong += 1; continue }
					r_doc := schema.check_document(c, &d_doc, nil, a)
					from_doc := r_doc.valid
					check.result_destroy(&r_doc)
					tape.destroy_document(&d_doc)

					ds[kind].cases += 1
					if from_stream == want && from_sink == want && from_doc == want {
						ds[kind].passed += 1
					} else if optional_out {
						ds[kind].excluded += 1
					} else {
						ds[kind].wrong += 1
						desc_str := ""
						if dn, ok := tape.member(r, tc, "description"); ok == .Found {
							dbuf := make([]u8, max(tape.text_room(&doc, dn), 1), a)
							if dt, dok := tape.node_text(&doc, dn, dbuf); dok { desc_str = dt }
						}
						log.warnf("%s: %s: want=%v stream=%v sink=%v doc=%v", rel, desc_str, want, from_stream, from_sink, from_doc)
					}
				}
			}
		}

		for k in Suite_Kind {
			totals[k].groups   += ds[k].groups
			totals[k].compiled += ds[k].compiled
			totals[k].cases    += ds[k].cases
			totals[k].passed   += ds[k].passed
			totals[k].excluded += ds[k].excluded
			totals[k].wrong    += ds[k].wrong
		}
		wrong := ds[.Req].wrong + ds[.Opt].wrong + ds[.Fmt].wrong
		log.infof(
			"schema-suite %s: req %d/%d groups, %d/%d cases; opt %d/%d (%d excluded); fmt %d/%d; wrong=%d",
			entry.dir, ds[.Req].compiled, ds[.Req].groups, ds[.Req].passed, ds[.Req].cases,
			ds[.Opt].passed, ds[.Opt].cases, ds[.Opt].excluded, ds[.Fmt].passed, ds[.Fmt].cases, wrong,
		)
		if print_matrix {
			fmt.printf(
				"| `%s` | %d / %d | %d / %d | %d / %d (%d) | %d / %d | %d |\n",
				entry.dir, ds[.Req].compiled, ds[.Req].groups, ds[.Req].passed, ds[.Req].cases,
				ds[.Opt].passed, ds[.Opt].cases, ds[.Opt].excluded, ds[.Fmt].passed, ds[.Fmt].cases, wrong,
			)
		}
	}

	// Assert exact counts for the pinned vendored JSON-Schema-Test-Suite so truncated fixtures cannot silently pass.
	testing.expect_value(t, totals[.Req].groups, 1413)
	testing.expect_value(t, totals[.Req].cases, 4941)
	testing.expect_value(t, totals[.Req].passed, 4941)
	testing.expect_value(t, totals[.Opt].cases, 654)
	testing.expect_value(t, totals[.Opt].passed, 622)
	testing.expect_value(t, totals[.Opt].excluded, 32)
	testing.expect_value(t, totals[.Fmt].cases, 3361)
	testing.expect_value(t, totals[.Fmt].passed, 3361)
	for k in Suite_Kind {
		testing.expect_value(t, totals[k].compiled, totals[k].groups)
		testing.expect_value(t, totals[k].wrong, 0)
	}
}
