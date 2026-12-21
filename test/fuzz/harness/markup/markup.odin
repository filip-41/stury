package fuzz_markup

import "base:runtime"
import "core:c"
import "core:slice"
import "core:strings"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/html"
import "stury:formats/json"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lang/xpath"
import "stury:lib/base/encoding"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Engine-free harness: YAML 1.1/1.2, XML 1.0 + W3C XInclude 1.0 (with xpointer + transcode + sandbox),
// and HTML5/Fragment.

// ---- YAML ----

@(export)
stury_fuzz_yaml :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "yaml", run_yaml)
}

@(private = "file")
run_yaml :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	spec := yaml.Spec.Yaml_Merge if (flags & 0x01) != 0 else yaml.Spec.Yaml_1_2
	dialects := [4]tape.Yaml_Dialect{.Core, .Json, .Failsafe, .Yaml_1_1}
	yopts := tape.Yaml_Options{
		dialect  = dialects[(flags >> 1) & 0x03],
		no_merge = (flags & 0x08) != 0,
	}
	opts := tape.Options{
		budget  = fc.fuzz_budget(flags),
		dups    = fc.cycle_dups(flags >> 4),
		format  = yopts,
		scratch = alloc,
	}
	wopts := write.Options{
		indent    = 2 if (flags & 0x20) != 0 else 0,
		sort_keys = (flags & 0x40) != 0,
		format    = yopts,
	}
	cf := chk.Format_Check_Flags{
		allow_yaml_stream_gap = true,
		check_roundtrip_diff  = yopts.dialect == .Core && spec == .Yaml_1_2,
		skip_secondary        = (flags & 0x08) != 0,
	}
	doc: tape.Document
	if chk.fuzz_format(src, spec, yaml.validate, yaml.build, yaml.write, opts, wopts, cf, "yaml", alloc, &doc) {
		defer tape.destroy(&doc)
		// Cross-format YAML -> JSONC fact conservation check.
		if (flags & 0x10) != 0 {
			chk.check_cross_facts(&doc, json.Spec.Jsonc, json.write, json.validate, json.as(.Jsonc).facts, "yaml->jsonc", alloc)
		}
	}
}

// ---- XML 1.0 + W3C XInclude 1.0 (xpointer + transcode + sandbox security) ----

@(export)
stury_fuzz_xml :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "xml", run_xml)
}

@(private = "file")
Xi_Fuzz_Ctx :: struct {
	saw_forbidden: bool,
}

@(private = "file")
xi_clone_doc :: proc(content, uri: string, alloc: runtime.Allocator) -> ([]u8, string, xml.Xinclude_Load_Status) {
	b, berr := slice.clone(transmute([]u8)content, alloc)
	if berr != nil {
		return nil, "", .Out_Of_Memory
	}
	r, rerr := strings.clone(uri, alloc)
	if rerr != nil {
		delete(b, alloc)
		return nil, "", .Out_Of_Memory
	}
	return b, r, .Ok
}

@(private = "file")
xi_fuzz_loader :: proc(
	ctx: rawptr,
	base_uri: string,
	href: string,
	allocator: runtime.Allocator,
) -> (
	bytes_out: []u8,
	resolved: string,
	status: xml.Xinclude_Load_Status,
) {
	_ = base_uri
	fc_ctx := (^Xi_Fuzz_Ctx)(ctx)
	if strings.contains(href, "..") || strings.contains(href, "://") || strings.has_prefix(href, "/") || href == "secret.xml" {
		fc_ctx.saw_forbidden = true
		return nil, "", .Forbidden
	}
	switch href {
	case "ok.xml":
		return xi_clone_doc(`<inc id="a"><sub k="1">hi</sub><sub k="2">lo</sub></inc>`, "ok.xml", allocator)
	case "text.txt":
		return xi_clone_doc("hello\xE9world", "text.txt", allocator)
	case "cycle.xml":
		return xi_clone_doc(`<a xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="cycle.xml"/></a>`, "cycle.xml", allocator)
	case "nested.xml":
		return xi_clone_doc(`<n xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ok.xml"/></n>`, "nested.xml", allocator)
	}
	return nil, "", .Not_Found
}

@(private = "file")
xi_fuzz_transcode :: proc(
	_: rawptr,
	raw: []u8,
	enc_name: string,
	allocator: runtime.Allocator,
) -> ([]u8, bool) {
	enc, ok := encoding.parse_encoding(enc_name)
	if !ok {
		return nil, false
	}
	out, _, owned, _, err := encoding.transcode_to_utf8(raw, enc, {max_output_bytes = 64 * 1024}, allocator)
	if err.kind != .None {
		if owned {
			delete(out, allocator)
		}
		return nil, false
	}
	if !owned {
		cloned, cerr := slice.clone(out, allocator)
		if cerr != nil {
			return nil, false
		}
		return cloned, true
	}
	return out, true
}

@(private = "file")
xi_fuzz_xpointer :: proc(
	_: rawptr,
	doc: ^tape.Document,
	expr: string,
	allocator: runtime.Allocator,
) -> ([]tape.Node_Index, bool) {
	prog, cerr := xpath.compile(expr, {}, allocator)
	if cerr.kind != .None || prog == nil {
		if prog != nil {
			xpath.destroy_program(prog)
		}
		return nil, false
	}
	defer xpath.destroy_program(prog)
	ns, end, _ := xpath.eval_nodes(prog, doc, tape.ROOT, {}, allocator)
	if end != .Done {
		delete(ns, allocator)
		return nil, false
	}
	return ns, true
}

@(private = "file")
run_xml :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	tol := tape.Tolerances{}
	if (flags & 0x01) != 0 { tol += {.Unread_Entity} }
	xopts := tape.Xml_Options{
		infer  = (flags & 0x02) != 0,
		arrays = .Always if (flags & 0x04) != 0 else .Auto,
	}
	opts := tape.Options{budget = fc.fuzz_budget(flags), tolerate = tol, format = xopts, scratch = alloc}
	wopts := write.Options{indent = 2 if (flags & 0x08) != 0 else 0, ascii = (flags & 0x10) != 0}
	cf := chk.Format_Check_Flags{skip_secondary = (flags & 0x20) != 0}
	chk.fuzz_format(src, xml.Spec.Xml, xml.validate, xml.build, xml.write, opts, wopts, cf, "xml", alloc)

	if len(src) <= 16384 {
		xi_ctx := Xi_Fuzz_Ctx{}
		xi_opts := xml.Xinclude_Options{
			base_uri     = "root.xml",
			load         = xi_fuzz_loader,
			load_ctx     = &xi_ctx,
			transcode    = xi_fuzz_transcode,
			xpointer     = xi_fuzz_xpointer,
			max_depth    = 8,
			max_includes = 16,
			max_bytes    = 64 * 1024,
			no_xml_base  = (flags & 0x40) != 0,
		}
		out, changed, xerr := xml.expand_xinclude(src, xi_opts, alloc)
		if changed {
			delete(out, alloc)
		}
		if xi_ctx.saw_forbidden && xerr.kind != .Security {
			fc.fuzz_abort("xml.expand_xinclude: Forbidden href must fail with Security (got %v)", xerr.kind)
		}
	}
}

// ---- HTML5 & Fragment ----

@(export)
stury_fuzz_html :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "html", run_html)
}

@(private = "file")
run_html :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	spec := html.Spec.Fragment if (flags & 0x01) != 0 else html.Spec.Html
	opts := tape.Options{
		budget  = fc.fuzz_budget(flags),
		format  = tape.Xml_Options{infer = (flags & 0x02) != 0},
		scratch = alloc,
	}
	wopts := write.Options{indent = 2 if (flags & 0x04) != 0 else 0, ascii = (flags & 0x08) != 0}
	cf := chk.Format_Check_Flags{allow_html_recovery = true, skip_secondary = (flags & 0x10) != 0}
	chk.fuzz_format(src, spec, html.validate, html.build, html.write, opts, wopts, cf, "html", alloc)
}
