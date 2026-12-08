// The resolution of `$ref` against `$id`, seen through the URI a loader is asked for (RFC 3986 section 5.4).
package schema_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/schema/schema"
import "stury:testkit/util"

@(private = "file")
Asked :: struct {
	uri: string,
}

@(private = "file")
record_uri :: proc(data: rawptr, uri: string, allocator: runtime.Allocator) -> (bytes: []u8, owned: bool, found: bool) {
	asked := (^Asked)(data)
	asked.uri = strings.clone(uri, context.temp_allocator)
	return transmute([]u8)string("true"), false, true
}

@(private = "file", rodata)
RESOLUTIONS := [?]struct { ref, want: string } {
	{"g:h", "g:h"}, {"g", "http://a/b/c/g"}, {"./g", "http://a/b/c/g"}, {"g/", "http://a/b/c/g/"}, {"/g", "http://a/g"},
	{"//g", "http://g"}, {"?y", "http://a/b/c/d;p?y"}, {"g?y", "http://a/b/c/g?y"}, {"g#s", "http://a/b/c/g"},
	{";x", "http://a/b/c/;x"}, {"g;x", "http://a/b/c/g;x"}, {".", "http://a/b/c/"}, {"./", "http://a/b/c/"},
	{"..", "http://a/b/"}, {"../", "http://a/b/"}, {"../g", "http://a/b/g"}, {"../..", "http://a/"}, {"../../", "http://a/"},
	{"../../g", "http://a/g"}, {"../../../g", "http://a/g"}, {"../../../../g", "http://a/g"}, {"/./g", "http://a/g"},
	{"/../g", "http://a/g"}, {"g.", "http://a/b/c/g."}, {".g", "http://a/b/c/.g"}, {"g..", "http://a/b/c/g.."},
	{"..g", "http://a/b/c/..g"}, {"./../g", "http://a/b/g"}, {"./g/.", "http://a/b/c/g/"}, {"g/./h", "http://a/b/c/g/h"},
	{"g/../h", "http://a/b/c/h"}, {"g;x=1/./y", "http://a/b/c/g;x=1/y"}, {"g;x=1/../y", "http://a/b/c/y"},
	{"g?y/./x", "http://a/b/c/g?y/./x"}, {"g?y/../x", "http://a/b/c/g?y/../x"}, {"http:g", "http:g"},
	{"HTTP://a/b", "http://a/b"}, {"http://EX%c3.com/s", "http://ex%C3.com/s"}, {"g%7Eh", "http://a/b/c/g~h"},
	{"g%2fh", "http://a/b/c/g%2Fh"},
}

@(test)
references_resolve_against_the_id_as_rfc_3986_says :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	for r in RESOLUTIONS {
		asked: Asked
		text := strings.concatenate({`{"$id": "http://a/b/c/d;p?q", "$ref": "`, r.ref, `"}`}, context.temp_allocator)
		c, err := schema.compile_text(transmute([]u8)text, {reader = reader(), loader = {load_bytes = record_uri, data = &asked}})
		if c != nil { schema.destroy(c) }
		schema.error_destroy(&err)
		testing.expectf(t, asked.uri == r.want, "%q resolved to %q, want %q", r.ref, asked.uri, r.want)
	}
}

@(test)
anchor_names_follow_the_grammar_of_their_draft :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// 2019-09 allows a colon and no leading underscore, 2020-12 the reverse.
	for c in ([?]struct { draft, name: string, ok: bool } {
		{"2019-09", "a:b", true}, {"2019-09", "_a", false}, {"2020-12", "a:b", false}, {"2020-12", "_a", true},
		{"2020-12", "a-b.c_d", true}, {"2020-12", "1a", false}, {"2019-09", "", false},
	}) {
		text := strings.concatenate({`{"$schema": "https://json-schema.org/draft/`, c.draft, `/schema", "$anchor": "`, c.name, `"}`}, context.temp_allocator)
		err := compile_error(text)
		testing.expectf(t, (err.kind == .None) == c.ok, "%s anchor %q: %v", c.draft, c.name, err.kind)
		e := err
		schema.error_destroy(&e)
	}
}

@(test)
relative_base_dot_dot_stays_relative :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	cases := [?]struct {
		base, ref, want: string,
	}{
		{"sub/rel.json", "int.json", "sub/int.json"},
		{"sub/up.json", "../int.json", "int.json"},
		{"sub/a/up.json", "../../int.json", "int.json"},
		{"sub/a/up.json", "../int.json", "sub/int.json"},
		{"/sub/up.json", "../int.json", "/int.json"},
	}
	for tc in cases {
		asked: Asked
		text := strings.concatenate({`{"$ref": "`, tc.ref, `"}`}, context.temp_allocator)
		c, err := schema.compile_text(transmute([]u8)text, {reader = reader(), base = tc.base, loader = {load_bytes = record_uri, data = &asked}})
		if c != nil { schema.destroy(c) }
		schema.error_destroy(&err)
		testing.expectf(t, asked.uri == tc.want, "base=%q ref=%q resolved to %q, want %q", tc.base, tc.ref, asked.uri, tc.want)
	}
}
