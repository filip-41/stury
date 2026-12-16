package testkit

import "core:strings"

// Shared test collector for query emit callbacks across stury, engine, and capi tests.
Emit_Collect :: struct {
	items: [dynamic]string,
	paths: [dynamic]string,
	limit: int,
}

emit_collect_push :: proc(c: ^Emit_Collect, b: []u8, norm_path: string = "") -> bool {
	append(&c.items, strings.clone(string(b)))
	if len(norm_path) > 0 {
		append(&c.paths, strings.clone(norm_path))
	}
	return c.limit <= 0 || len(c.items) < c.limit
}

emit_collect :: proc(ctx: rawptr, b: []u8) -> bool {
	return emit_collect_push((^Emit_Collect)(ctx), b)
}

emit_collect_jp :: proc(ctx: rawptr, b: []u8, norm_path: string) -> bool {
	return emit_collect_push((^Emit_Collect)(ctx), b, norm_path)
}

emit_collect_clear :: proc(c: ^Emit_Collect) {
	for s in c.items {
		delete(s)
	}
	clear(&c.items)
	for p in c.paths {
		delete(p)
	}
	clear(&c.paths)
}

emit_collect_destroy :: proc(c: ^Emit_Collect) {
	emit_collect_clear(c)
	delete(c.items)
	delete(c.paths)
}

emit_noop :: proc(_: rawptr, _: []u8) -> bool {
	return true
}

emit_stop :: proc(_: rawptr, _: []u8) -> bool {
	return false
}
