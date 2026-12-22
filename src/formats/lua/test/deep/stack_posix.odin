package lua_deep

import "core:strings"
import "core:testing"
import "stury:formats/lua"
import "stury:lib/core/tape"
import "stury:testkit"

@(private = "file")
nested_tables :: proc(depth: int, keyed: bool) -> []u8 {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	strings.write_string(&b, "return ")
	for _ in 0 ..< depth {
		strings.write_string(&b, "{a=" if keyed else "{")
	}
	strings.write_string(&b, "1")
	for _ in 0 ..< depth {
		strings.write_string(&b, "}")
	}
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
read_nested :: proc(read: int, text: []u8) -> bool {
	opts := lua.Options{budget = {depth = 20_000}}
	switch read {
	case 0:
		return lua.validate(text, .Lua, opts) == nil
	case 1:
		doc, err := lua.build(text, .Lua, opts)
		defer tape.destroy(&doc)
		if err != nil {
			return false
		}
		out, _, werr := lua.write(&doc, .Lua, {})
		defer delete(out)
		return werr == nil && len(out) > 0
	case:
		steps := [1]tape.Step{tape.Name("a")}
		paths := [1][]tape.Step{steps[:]}
		d, derr := tape.demand_of(paths[:], allocator = context.allocator)
		if derr != nil {
			return false
		}
		defer tape.destroy_demand(&d)
		doc, err := lua.scan(text, &d, .Lua, {}, opts)
		defer tape.destroy(&doc)
		return err == nil
	}
}

@(test)
reads_nest_deep_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for keyed in ([?]bool{false, true}) {
		text := nested_tables(10_000, keyed)
		testkit.expect_reads_on_thread(t, 1 << 20, 3, text, "keyed" if keyed else "array", read_nested)
		free_all(context.temp_allocator)
	}
}
