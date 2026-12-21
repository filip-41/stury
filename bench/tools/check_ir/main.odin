// Writes the `rules.Description` that `schema.compile_text` reads from a JSON Schema as an IR text, one JSON object
// whose fields are the description's own: node, array and object indices stay indices. The root check probe and
// tests load it without a schema compiler.
//
//	odin run bench/tools/check_ir -collection:stury=src -- <schema.json> <out.ir.json>
package check_ir

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"

main :: proc() {
	if len(os.args) != 3 && len(os.args) != 4 {
		fmt.eprintln("usage: check_ir <schema.json> <out.ir.json> [d07]")
		os.exit(2)
	}
	opts := schema.Options{reader = {format = json.as(.Json), reads = json.reads(.Json)}}
	if len(os.args) == 4 && os.args[3] == "d07" {
		opts.draft = .D07
	}
	src, rerr := os.read_entire_file_from_path(os.args[1], context.allocator)
	if rerr != nil {
		fmt.eprintln("cannot read", os.args[1])
		os.exit(1)
	}
	c, err := schema.compile_text(src, opts)
	if err.kind != .None {
		fmt.eprintln("compile failed:", err.kind, err.keyword)
		os.exit(1)
	}
	b := strings.builder_make()
	write_description(&b, c.description)
	if os.write_entire_file(os.args[2], b.buf[:]) != nil {
		fmt.eprintln("cannot write", os.args[2])
		os.exit(1)
	}
}

write_description :: proc(b: ^strings.Builder, d: ^rules.Description) {
	fmt.sbprintf(b, `{{"root":%d,"uri":`, d.root)
	write_string(b, d.uri)
	strings.write_string(b, ",\n\"nodes\":[")
	for &n, i in d.nodes {
		if i > 0 { strings.write_string(b, ",\n") }
		write_node(b, &n)
	}
	strings.write_string(b, "],\n\"arrays\":[")
	for a, i in d.arrays {
		if i > 0 { strings.write_string(b, ",\n") }
		write_array(b, a)
	}
	strings.write_string(b, "],\n\"objects\":[")
	for o, i in d.objects {
		if i > 0 { strings.write_string(b, ",\n") }
		write_object(b, o)
	}
	strings.write_string(b, "],\n\"anchors\":[")
	for a, i in d.anchors {
		if i > 0 { strings.write_byte(b, ',') }
		strings.write_byte(b, '[')
		write_string(b, a.name)
		fmt.sbprintf(b, ",%d,%d]", a.resource, a.node)
	}
	strings.write_string(b, "],\n\"names\":[")
	named := make([dynamic]rules.Node_Index)
	for node in d.names { append(&named, node) }
	slice.sort(named[:])
	for node, i in named {
		if i > 0 { strings.write_byte(b, ',') }
		fmt.sbprintf(b, "[%d,", node)
		write_string(b, d.names[node])
		strings.write_byte(b, ']')
	}
	strings.write_string(b, "],\n\"bases\":[")
	for base, i in d.bases {
		if i > 0 { strings.write_byte(b, ',') }
		strings.write_string(b, `{"steps":[`)
		for s, j in base.steps {
			if j > 0 { strings.write_byte(b, ',') }
			#partial switch v in s {
			case tape.Name:  write_string(b, string(v))
			case tape.Index: fmt.sbprintf(b, "%d", int(v))
			}
		}
		strings.write_string(b, `],"uri":`)
		write_string(b, base.uri)
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}\n")
}

KIND_LETTERS :: [rules.Kind]u8{.Null = 'n', .Bool = 'b', .Integer = 'i', .Number = 'f', .String = 's', .Bytes = 'y', .Array = 'a', .Object = 'o'}

write_node :: proc(b: ^strings.Builder, n: ^rules.Node) {
	strings.write_string(b, `{"k":"`)
	letters := KIND_LETTERS
	for k in rules.Kind {
		if k in n.kinds { strings.write_byte(b, letters[k]) }
	}
	strings.write_byte(b, '"')
	write_rules(b, n.rules)
	write_ids(b, "any_of", n.any_of)
	write_ids(b, "all_of", n.all_of)
	write_ids(b, "one_of", n.one_of)
	if n.has_enum || len(n.enum_of) > 0 {
		strings.write_string(b, `,"enum":[`)
		for v, i in n.enum_of {
			if i > 0 { strings.write_byte(b, ',') }
			write_value(b, v)
		}
		strings.write_byte(b, ']')
	}
	if n.const_of != nil {
		strings.write_string(b, `,"const":`)
		write_value(b, n.const_of)
	}
	if n.cond != {} {
		fmt.sbprintf(b, `,"cond":[%d,%d,%d]`, opt(n.cond.test), opt(n.cond.then), opt(n.cond.other))
	}
	write_opt(b, "not", n.not)
	write_opt(b, "ref", n.ref)
	write_opt(b, "dynamic_ref", n.dynamic_ref)
	write_opt(b, "unevaluated_items", n.unevaluated_items)
	write_opt(b, "unevaluated_properties", n.unevaluated_properties)
	if n.array >= 0 { fmt.sbprintf(b, `,"array":%d`, n.array) }
	if n.object >= 0 { fmt.sbprintf(b, `,"object":%d`, n.object) }
	fmt.sbprintf(b, `,"resource":%d`, n.resource)
	if n.spelled != {} { fmt.sbprintf(b, `,"spelled":%d`, transmute(u8)n.spelled) }
	if n.integer_spelled { strings.write_string(b, `,"integer_spelled":true`) }
	if n.has_enum { strings.write_string(b, `,"has_enum":true`) }
	strings.write_byte(b, '}')
}

write_rules :: proc(b: ^strings.Builder, r: rules.Rules) {
	write_text(b, "minimum", r.minimum)
	write_text(b, "maximum", r.maximum)
	write_text(b, "multiple_of", r.multiple_of)
	write_text(b, "pattern", r.pattern)
	write_text(b, "format", r.format)
	if r.min_length > 0 { fmt.sbprintf(b, `,"min_length":%d`, r.min_length) }
	if r.min_items > 0 { fmt.sbprintf(b, `,"min_items":%d`, r.min_items) }
	if r.min_members > 0 { fmt.sbprintf(b, `,"min_members":%d`, r.min_members) }
	if v, ok := r.max_length.?; ok { fmt.sbprintf(b, `,"max_length":%d`, v) }
	if v, ok := r.max_items.?; ok { fmt.sbprintf(b, `,"max_items":%d`, v) }
	if v, ok := r.max_members.?; ok { fmt.sbprintf(b, `,"max_members":%d`, v) }
	write_flag(b, "unique", r.unique)
	write_flag(b, "assert_format", r.assert_format)
	write_flag(b, "format_foreign", r.format_foreign)
	write_flag(b, "exclusive_minimum", r.exclusive_minimum)
	write_flag(b, "exclusive_maximum", r.exclusive_maximum)
	write_flag(b, "read_only", r.read_only)
	write_flag(b, "write_only", r.write_only)
	if r.markup != .Any { fmt.sbprintf(b, `,"markup":%d`, int(r.markup)) }
}

write_array :: proc(b: ^strings.Builder, a: rules.Array) {
	fmt.sbprintf(b, `{{"items":%d`, a.items)
	write_ids(b, "prefix", a.prefix)
	write_opt(b, "contains", a.contains)
	if v, ok := a.min_contains.?; ok { fmt.sbprintf(b, `,"min_contains":%d`, v) }
	if v, ok := a.max_contains.?; ok { fmt.sbprintf(b, `,"max_contains":%d`, v) }
	write_flag(b, "tuple", a.tuple)
	write_flag(b, "evaluates_contains", a.evaluates_contains)
	strings.write_byte(b, '}')
}

write_object :: proc(b: ^strings.Builder, o: rules.Object) {
	fmt.sbprintf(b, `{{"additional":%d,"keys":%d`, o.additional, o.keys)
	if len(o.members) > 0 {
		strings.write_string(b, `,"members":[`)
		for m, i in o.members {
			if i > 0 { strings.write_byte(b, ',') }
			strings.write_string(b, `{"name":`)
			write_string(b, m.name)
			fmt.sbprintf(b, `,"node":%d`, m.node)
			write_flag(b, "required", m.required)
			write_flag(b, "only_required", m.only_required)
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, ']')
	}
	if len(o.patterns) > 0 {
		strings.write_string(b, `,"patterns":[`)
		for p, i in o.patterns {
			if i > 0 { strings.write_byte(b, ',') }
			strings.write_byte(b, '[')
			write_string(b, p.expression)
			fmt.sbprintf(b, ",%d]", p.node)
		}
		strings.write_byte(b, ']')
	}
	if len(o.dependents) > 0 {
		strings.write_string(b, `,"dependents":[`)
		for x, i in o.dependents {
			if i > 0 { strings.write_byte(b, ',') }
			strings.write_string(b, `{"name":`)
			write_string(b, x.name)
			strings.write_string(b, `,"required":[`)
			for r, j in x.required {
				if j > 0 { strings.write_byte(b, ',') }
				write_string(b, r)
			}
			strings.write_byte(b, ']')
			write_opt(b, "node", x.node)
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, ']')
	}
	write_flag(b, "dependencies", o.dependencies)
	strings.write_byte(b, '}')
}

write_value :: proc(b: ^strings.Builder, v: rules.Value) {
	buf: [128]u8
	switch rules.value_kind(v) {
	case .Null:  strings.write_string(b, "null")
	case .True:  strings.write_string(b, "true")
	case .False: strings.write_string(b, "false")
	case .Number:
		s, _, ok := rules.value_number_text(v, buf[:])
		strings.write_string(b, s if ok else "0")
	case .String, .Bytes:
		s, _, ok := rules.value_string(v, buf[:])
		write_string(b, s if ok else "")
	case .Array, .Object:
		write_container(b, v)
	}
}

write_container :: proc(b: ^strings.Builder, v: rules.Value) {
	#partial switch x in v {
	case []rules.Value:
		strings.write_byte(b, '[')
		for e, i in x {
			if i > 0 { strings.write_byte(b, ',') }
			write_value(b, e)
		}
		strings.write_byte(b, ']')
	case []rules.Member_Value:
		strings.write_byte(b, '{')
		for m, i in x {
			if i > 0 { strings.write_byte(b, ',') }
			write_string(b, m.key)
			strings.write_byte(b, ':')
			write_value(b, m.value)
		}
		strings.write_byte(b, '}')
	case rules.Node_Ref:
		r := tape.Reader{doc = x.doc}
		is_object := x.doc.nodes[x.node].kind == .Object
		strings.write_byte(b, '{' if is_object else '[')
		it, _, _ := tape.children(r, x.node, context.allocator, .All)
		defer tape.destroy_children(&it)
		for i := 0; ; i += 1 {
			key, val, p := tape.next_child(r, &it, .All)
			if p != .Found { break }
			if i > 0 { strings.write_byte(b, ',') }
			if is_object {
				buf: [256]u8
				s, _, _ := rules.value_string(rules.Node_Ref{doc = x.doc, node = key}, buf[:])
				write_string(b, s)
				strings.write_byte(b, ':')
			}
			write_value(b, rules.Node_Ref{doc = x.doc, node = val})
		}
		strings.write_byte(b, '}' if is_object else ']')
	}
}

write_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in transmute([]u8)s {
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\t': strings.write_string(b, `\t`)
		case '\r': strings.write_string(b, `\r`)
		case:
			if c < 0x20 {
				fmt.sbprintf(b, `\u%04x`, c)
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

write_text :: proc(b: ^strings.Builder, name, s: string) {
	if len(s) == 0 { return }
	fmt.sbprintf(b, `,"%s":`, name)
	write_string(b, s)
}

write_flag :: proc(b: ^strings.Builder, name: string, on: bool) {
	if on { fmt.sbprintf(b, `,"%s":true`, name) }
}

write_ids :: proc(b: ^strings.Builder, name: string, ids: []rules.Node_Index) {
	if len(ids) == 0 { return }
	fmt.sbprintf(b, `,"%s":[`, name)
	for id, i in ids {
		if i > 0 { strings.write_byte(b, ',') }
		fmt.sbprintf(b, "%d", id)
	}
	strings.write_byte(b, ']')
}

write_opt :: proc(b: ^strings.Builder, name: string, v: Maybe(rules.Node_Index)) {
	if x, ok := v.?; ok { fmt.sbprintf(b, `,"%s":%d`, name, x) }
}

opt :: proc(v: Maybe(rules.Node_Index)) -> int {
	if x, ok := v.?; ok { return int(x) }
	return -1
}
