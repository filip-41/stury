package hcl_deep

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/hcl"
import "stury:lib/core/tape"
import "stury:testkit"

@(private = "file")
Nesting :: enum {
	Blocks,
	Tuples,
	Objects,
	Parens,
	Templates,
	Label_Chain,
}

@(private = "file")
nested_text :: proc(depth: int, nesting: Nesting) -> []u8 {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	switch nesting {
	case .Blocks:
		for _ in 0 ..< depth {
			strings.write_string(&b, "b {\n")
		}
		strings.write_string(&b, "x = 1\n")
		for _ in 0 ..< depth {
			strings.write_string(&b, "}\n")
		}
	case .Tuples:
		strings.write_string(&b, "a = ")
		for _ in 0 ..< depth {
			strings.write_string(&b, "[")
		}
		strings.write_string(&b, "1")
		for _ in 0 ..< depth {
			strings.write_string(&b, "]")
		}
		strings.write_string(&b, "\n")
	case .Objects:
		strings.write_string(&b, "a = ")
		for _ in 0 ..< depth {
			strings.write_string(&b, "{a = ")
		}
		strings.write_string(&b, "1")
		for _ in 0 ..< depth {
			strings.write_string(&b, "}")
		}
		strings.write_string(&b, "\n")
	case .Parens:
		strings.write_string(&b, "a = ")
		for _ in 0 ..< depth {
			strings.write_string(&b, "(")
		}
		strings.write_string(&b, "1")
		for _ in 0 ..< depth {
			strings.write_string(&b, ")")
		}
		strings.write_string(&b, "\n")
	case .Templates:
		strings.write_string(&b, "a = \"")
		for _ in 0 ..< depth {
			strings.write_string(&b, "${{a=")
		}
		strings.write_string(&b, "1")
		for _ in 0 ..< depth {
			strings.write_string(&b, "}}")
		}
		strings.write_string(&b, "\"\n")
	case .Label_Chain:
		strings.write_string(&b, "blk")
		for _ in 0 ..< depth {
			strings.write_string(&b, " l")
		}
		strings.write_string(&b, " {\n  x = 1\n}\n")
	}
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
read_nested :: proc(read: int, text: []u8) -> bool {
	opts := hcl.Options{budget = {depth = 20_000}}
	switch read {
	case 0:
		return hcl.validate(text, .Hcl, opts) == nil
	case:
		doc, err := hcl.build(text, .Hcl, opts)
		defer tape.destroy(&doc)
		if err != nil {
			return false
		}
		if len(doc.nodes) > 2 {
			_, ok := doc.format.close_end(&doc, 2)
			return ok
		}
		return true
	}
}

@(test)
reads_nest_deep_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for nesting in Nesting {
		depth := 4_900 if nesting == .Templates else 10_000
		text := nested_text(depth, nesting)
		testkit.expect_reads_on_thread(t, 1 << 20, 2, text, fmt.tprint(nesting), read_nested)
		free_all(context.temp_allocator)
	}
}
