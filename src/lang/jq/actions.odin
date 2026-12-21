package jq

// The rule actions of jq's parser.y, numbered as its rules, and the node builders they fold constants with.

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/query"

@(private)
act :: proc(p: ^Parser, rule: int, v: []Sem, l: []Loc, at: Loc) -> (r: Sem) {
	if len(v) > 1 {
		r = v[1]
	}
	switch rule {
	case 2: p.prog = {body = v[3].node, meta = v[1].value, deps = dep_values(v[2].nodes[:])}
	case 3: p.prog = {defs = v[3].node, meta = v[1].value, deps = dep_values(v[2].nodes[:])}
	case 4, 6, 8, 54, 59, 153: r = {}
	case 5:
		r = {}
		if !meta_error(p, v[2].node, l[2]) {
			r.value = v[2].node.value
		}
	case 7: append(&r.nodes, ..v[2].nodes[:])
	case 9, 10: r = {node = mk(p, Node{kind = .Def, a = v[2].node, fn = v[1].fn, loc = at})}
	case 11:
		pats := v[3].pats[:]
		r = {node = mk(p, Node{kind = .Bind, a = v[1].node, b = v[5].node, patterns = pats, keys = pattern_keys(pats), loc = at})}
	case 12: r = {node = mk(p, Node{kind = .Label, a = v[4].node, name = v[2].text, loc = at})}
	case 13, 14, 16, 18, 19, 167:
		kind: Node_Kind = .Comma if rule == 14 else (.Alt if rule == 16 else (.Or if rule == 18 else (.And if rule == 19 else .Pipe)))
		r = {node = node(p, kind, v[1].node, v[3].node, at = at)}
	case 17, 20, 21, 23, 25, 27, 30, 31:
		r = {node = mk(p, Node{kind = .Update, a = v[1].node, b = v[3].node, op = UPDATE_OPS[rule], loc = at})}
	case 22, 24, 26, 28, 29, 32, 33, 34, 35, 36, 37:
		r = {node = binop(p, BINARY_OPS[rule], v[1].node, v[3].node, at)}
	case 39: r = {nodes = list(literal(p, v[1].value, at))}
	case 40:
		r = {}
		if !meta_error(p, v[2].node, l[2]) {
			append(&r.nodes, literal(p, merge_constants(p, v[2].node.value, v[1].value, at), at))
		}
	case 41, 42, 43:
		dep := query.make_object(&p.unit.heap, 4) or_else query.NULL
		if rule != 43 {
			put_constant(p, &dep, "as", query.text_borrowed(v[4].text))
		}
		put_constant(p, &dep, "is_data", query.bool_value(rule == 41))
		put_constant(p, &dep, "relpath", query.text_borrowed(v[2].text))
		r = {value = frozen(p, dep, at)}
	case 44:
		r = {}
		if s, ok := literal_string(v[1].node); ok {
			r.text = s
		} else {
			report(p, l[1], "Import path must be constant")
		}
	case 45:
		check_no_tilde_ident(p, v[2].text, l[2], "function")
		r = {fn = new_clone(Func{name = v[2].text, body = v[4].node, loc = at})}
	case 46:
		check_no_tilde_ident(p, v[2].text, l[2], "function")
		r = {fn = new_clone(Func{name = v[2].text, params = v[4].names[:], body = v[7].node, loc = at})}
	case 47:
		check_no_tilde_ident(p, v[1].text, l[1], "parameter")
		r = {names = list(v[1].text)}
	case 48:
		check_no_tilde_ident(p, v[3].text, l[3], "parameter")
		append(&r.names, v[3].text)
	case 49: r = {text = strings.concatenate({"$", v[1].text})}
	case 51: r = {text = v[1].text}
	case 52: r = {text = "text"}
	case 53: r = {node = string_node(p, v[2].nodes[:], at)}
	case 55:
		if v[2].value.kind == .String {
			parts := len(r.nodes)
			if parts > 0 && r.nodes[parts - 1].kind == .Literal {
				joined := strings.concatenate({query.text_of(r.nodes[parts - 1].value), query.text_of(v[2].value)})
				r.nodes[parts - 1] = literal(p, query.text_borrowed(joined), at)
			} else {
				append(&r.nodes, literal(p, v[2].value, l[2]))
			}
		}
	case 56: append(&r.nodes, mk(p, Node{kind = .Format, a = v[3].node, name = v[0].text, loc = l[3]}))
	case 57, 100: r = {node = node(p, .If, v[2].node, v[4].node, v[5].node, at = at)}
	case 58, 93: r = v[2]
	case 60, 110, 111, 113: r = {node = node(p, .Identity, at = at)}
	case 61: r = {node = mk(p, Node{kind = .Call, name = "recurse", loc = at})}
	case 62: r = {node = mk(p, Node{kind = .Break, name = v[2].text, loc = at})}
	case 63, 72, 73:
		report(p, at, "break requires a label to break to" if rule == 63 else `try .["field"] instead of .field for unusually named fields`)
		r = {node = node(p, .Identity, at = at)}
	case 64, 65, 68, 69:
		opt := rule <= 65
		has_t := rule == 64 || rule == 68
		tgt := v[1].node if has_t else node(p, .Identity, at = at)
		r = {node = field(p, tgt, v[2 if has_t else 1].text, l[2 if has_t else 1], opt, at)}
	case 66, 67, 70, 71:
		opt := rule <= 67
		has_t := rule == 66 || rule == 70
		tgt := v[1].node if has_t else node(p, .Identity, at = at)
		r = {node = index(p, tgt, v[3 if has_t else 2].node, opt, at)}
	case 74, 75, 76, 77:
		off := 0 if rule <= 75 else 1
		r = {node = index(p, v[1].node, dynamic_step(p, v[3 + off].node, l[2 + off]), rule == 74 || rule == 76, at)}
	case 78, 79, 80, 81:
		bracket := l[2] if rule <= 79 else l[3]
		if p.computed[bracket.start] != .None {
			report(p, at, "expected a fact or attribute name")
		}
		r = {node = mk(p, Node{kind = .Iterate, a = v[1].node, flags = {.Opt} if (rule == 78 || rule == 80) else {}, loc = at})}
	case 82, 83, 84, 85, 86, 87:
		if p.computed[l[2].start] != .None {
			report(p, at, "a fact or attribute step cannot be a slice")
		}
		b := v[3].node if (rule != 84 && rule != 87) else nil
		c := v[5].node if (rule == 82 || rule == 85) else (v[4].node if (rule == 84 || rule == 87) else nil)
		r = {node = mk(p, Node{kind = .Slice, a = v[1].node, b = b, c = c, flags = {.Opt} if rule <= 84 else {}, loc = at})}
	case 88, 102, 104:
		r = {node = node(p, .Try, v[1 if rule == 88 else 2].node, v[4].node if rule == 102 else nil, at = at)}
	case 89:
		ln := literal(p, v[1].value, at)
		if v[1].value.kind == .String {
			ln.flags += {.Raw_Embed}
		}
		r = {node = ln}
	case 91: r = {node = mk(p, Node{kind = .Format, name = v[1].text, loc = at})}
	case 92: r = {node = node(p, .Neg, v[2].node, at = at)}
	case 94: r = {node = array_node(p, v[2].node, at)}
	case 95: r = {node = literal(p, frozen(p, query.make_array(&p.unit.heap, 0) or_else query.NULL, at), at)}
	case 96: r = {node = object_node(p, v[2].nodes[:], at)}
	case 97, 98, 99:
		kind: Node_Kind = .Reduce if rule == 97 else .Foreach
		r = {node = mk(p, Node{kind = kind, a = v[2].node, b = v[6].node, c = v[8].node, d = v[10].node if rule == 98 else nil, patterns = v[4].pats[:], keys = pattern_keys(v[4].pats[:]), loc = at})}
	case 101, 103:
		report(p, at, "Possibly unterminated 'if' statement" if rule == 101 else "Possibly unterminated 'try' statement")
		r = v[2]
	case 105, 106: r = {node = var_node(p, v[4 if rule == 105 else 1].text, at)}
	case 107: r = {node = loc_literal(p, at)}
	case 108:
		switch v[1].text {
		case "true", "false": r = {node = literal(p, query.bool_value(v[1].text == "true"), at)}
		case "null":          r = {node = literal(p, query.NULL, at)}
		case:                 r = {node = mk(p, Node{kind = .Call, name = v[1].text, loc = at})}
		}
	case 109: r = {node = mk(p, Node{kind = .Call, name = v[1].text, args = v[3].nodes[:], loc = l[1]})}
	case 114: r = {nodes = list(v[1].node)}
	case 115: append(&r.nodes, v[3].node)
	case 117, 119, 125: append(&r.pats, v[3].pat)
	case 118, 120, 124: r = {pats = list(v[1].pat)}
	case 121: r = {pat = new_clone(Pattern{kind = .Var, name = v[1].text})}
	case 122: r = {pat = new_clone(Pattern{kind = .Array, elems = v[2].pats[:]})}
	case 123: r = {pat = new_clone(Pattern{kind = .Object, members = v[2].members[:]})}
	case 127: append(&r.members, ..v[3].members[:])
	case 128, 129, 130, 131:
		if rule >= 130 {
			check_no_tilde_ident(p, v[1].text, l[1], "object key")
		}
		r = {members = list(Pattern_Member{
			key     = literal(p, query.text_borrowed(v[1].text), l[1]),
			var     = v[1].text if rule <= 129 else "",
			pattern = v[3].pat if rule != 128 else nil,
		})}
	case 132: r = {members = list(Pattern_Member{key = v[1].node, pattern = v[3].pat})}
	case 133:
		check_object_key(p, v[2].node, l[2])
		r = {members = list(Pattern_Member{key = v[2].node, pattern = v[5].pat})}
	case 134, 166:
		report(p, at if rule == 134 else l[1], "May need parentheses around object key expression")
		r = {}
	case 155: append(&r.nodes, ..v[3].nodes[:])
	case 156, 157:
		check_no_tilde_ident(p, v[1].text, l[1], "object key")
		r = {nodes = list(literal(p, query.text_borrowed(v[1].text), l[1]), v[3].node)}
	case 158: r = {nodes = list(v[1].node, v[3].node)}
	case 159:
		val := index(p, node(p, .Identity, at = at), v[1].node, false, at) if v[1].node.kind == .Literal else nil
		r = {nodes = list(v[1].node, val)}
	case 160: r = {nodes = list(var_node(p, v[1].text, at), v[3].node)}
	case 161: r = {nodes = list(literal(p, query.text_borrowed(v[1].text), l[1]), var_node(p, v[1].text, at))}
	case 162, 164:
		check_no_tilde_ident(p, v[1].text, l[1], "object key")
		k := literal(p, query.text_borrowed(v[1].text), l[1])
		r = {nodes = list(k, index(p, node(p, .Identity, at = at), literal(p, query.text_borrowed(v[1].text), l[1]), false, at))}
	case 163: r = {nodes = list(literal(p, query.text_borrowed("__loc__"), at), loc_literal(p, at))}
	case 165:
		check_object_key(p, v[2].node, l[2])
		r = {nodes = list(v[2].node, v[5].node)}
	}
	return
}

@(private = "file", rodata)
UPDATE_OPS := [32]Op{17 = .Assign, 20 = .Alt, 21 = .Modify, 23 = .Add, 25 = .Sub, 27 = .Mul, 30 = .Div, 31 = .Mod}

@(private = "file", rodata)
BINARY_OPS := [38]Op{22 = .Add, 24 = .Sub, 26 = .Mul, 28 = .Div, 29 = .Mod, 32 = .Eq, 33 = .Ne, 34 = .Lt, 35 = .Gt, 36 = .Le, 37 = .Ge}

@(private = "file")
check_no_tilde_ident :: #force_inline proc(p: ^Parser, name: string, at: Loc, role: string) {
	if intrinsics.expect(p.unit.has_tilde, false) && len(name) > 0 && name[0] == '~' {
		report_tilde_ident(p, name, at, role)
	}
}

@(private = "file", cold)
report_tilde_ident :: proc(p: ^Parser, name: string, at: Loc, role: string) {
	report(p, at, fmt.aprintf("cannot use %s as %s: leading '~' is reserved for embedded query languages", name, role))
}

@(private = "file")
list :: proc(first: $T, rest: ..T) -> [dynamic]T {
	l := make([dynamic]T, 0, 1 + len(rest))
	append(&l, first)
	append(&l, ..rest)
	return l
}

@(private)
mk :: proc(p: ^Parser, n: Node) -> ^Node {
	x := new_clone(n)
	append(&p.unit.order, x)
	return x
}

@(private = "file")
node :: proc(p: ^Parser, kind: Node_Kind, a: ^Node = nil, b: ^Node = nil, c: ^Node = nil, at := Loc{}) -> ^Node {
	return mk(p, Node{kind = kind, a = a, b = b, c = c, loc = at})
}

@(private = "file")
literal :: proc(p: ^Parser, v: query.Value, at: Loc) -> ^Node {
	return mk(p, Node{kind = .Literal, value = v, loc = at})
}

@(private = "file")
var_node :: proc(p: ^Parser, name: string, at: Loc) -> ^Node {
	return mk(p, Node{kind = .Var, name = name, loc = at})
}

@(private = "file")
is_literal :: proc(n: ^Node) -> bool { return n != nil && n.kind == .Literal }

@(private = "file")
literal_string :: proc(n: ^Node) -> (string, bool) {
	if !is_literal(n) || n.value.kind != .String {
		return "", false
	}
	return query.text_of(n.value), true
}

@(private = "file")
index :: proc(p: ^Parser, target, key: ^Node, opt: bool, at: Loc) -> ^Node {
	flags := Node_Flags{.Opt} if opt else {}
	if name, ok := literal_string(key); ok {
		return mk(p, Node{kind = .Field, a = target, name = name, value = key.value, flags = flags, loc = at})
	}
	return mk(p, Node{kind = .Index, a = target, b = key, flags = flags, loc = at})
}

@(private = "file")
dynamic_step :: proc(p: ^Parser, key: ^Node, bracket: Loc) -> ^Node {
	step := p.computed[bracket.start]
	if step == .None {
		return key
	}
	args := make([]^Node, 1)
	args[0] = key
	return mk(p, Node{kind = .Call, name = "_fact_step" if step == .Fact else "_attribute_step", args = args, loc = key.loc})
}

@(private = "file")
field :: proc(p: ^Parser, target: ^Node, name: string, name_at: Loc, opt: bool, at: Loc) -> ^Node {
	if len(name) > 0 && (name[0] == '&' || name[0] == '@') {
		k: query.Value
		if name[0] == '&' {
			k, _ = query.attribute_key(&p.unit.heap, name[1:])
		} else {
			kind, _ := query.fact_named(name[1:])
			k, _ = query.fact_key(&p.unit.heap, kind)
		}
		return index(p, target, literal(p, frozen(p, k, name_at), name_at), opt, at)
	}
	return index(p, target, literal(p, query.text_borrowed(name), name_at), opt, at)
}

@(private = "file")
binop :: proc(p: ^Parser, op: Op, a, b: ^Node, at: Loc) -> ^Node {
	if is_literal(a) && is_literal(b) && can_fold_binop(op, a.value, b.value) {
		h := &p.unit.heap
		if v, s := binary_value(h, op, a.value, b.value); s == .Ok {
			return literal(p, frozen(p, v, at), at)
		}
		query.clear_error(h)
	}
	return mk(p, Node{kind = .Binary, op = op, a = a, b = b, loc = at})
}

@(private = "file")
can_fold_binop :: proc(op: Op, a, b: query.Value) -> bool {
	ta, tb := query.type_of(a), query.type_of(b)
	if ta == .Array || ta == .Object || tb == .Array || tb == .Object {
		return false
	}
	if op == .Add && ta == .String && tb == .String {
		return len(query.text_of(a)) + len(query.text_of(b)) <= 256
	}
	if op == .Mul && (ta == .String || tb == .String) {
		return false
	}
	return true
}

@(private = "file")
string_node :: proc(p: ^Parser, parts: []^Node, at: Loc) -> ^Node {
	if len(parts) == 0 {
		return literal(p, query.text_borrowed(""), at)
	}
	if len(parts) == 1 && parts[0].kind == .Literal {
		return literal(p, parts[0].value, at)
	}
	return mk(p, Node{kind = .String, args = parts, loc = at})
}

@(private = "file")
array_node :: proc(p: ^Parser, q: ^Node, at: Loc) -> ^Node {
	n := 0
	for k := q; ; k = k.a {
		n += 1
		if is_literal(k) {
			break
		}
		if k.kind != .Comma || !is_literal(k.b) {
			return node(p, .Array, q, at = at)
		}
	}
	a := query.make_array(&p.unit.heap, n) or_else query.NULL
	items := make([]query.Value, n)
	k := q
	for i := n - 1; i >= 0; i -= 1 {
		items[i] = k.b.value if k.kind == .Comma else k.value
		if k.kind == .Comma {
			k = k.a
		}
	}
	for x in items {
		_ = query.append_owned(&p.unit.heap, &a, x)
	}
	return literal(p, frozen(p, a, at), at)
}

@(private = "file")
object_node :: proc(p: ^Parser, entries: []^Node, at: Loc) -> ^Node {
	for i := 0; i < len(entries); i += 2 {
		if _, ok := literal_string(entries[i]); !ok || !is_literal(entries[i + 1]) {
			return mk(p, Node{kind = .Object, args = entries, loc = at})
		}
	}
	o := query.make_object(&p.unit.heap, 4) or_else query.NULL
	for i := 0; i < len(entries); i += 2 {
		k, _ := literal_string(entries[i])
		put_constant(p, &o, k, entries[i + 1].value)
	}
	return literal(p, frozen(p, o, at), at)
}

@(private = "file")
loc_literal :: proc(p: ^Parser, at: Loc) -> ^Node {
	o := query.make_object(&p.unit.heap, 4) or_else query.NULL
	put_constant(p, &o, "file", query.text_borrowed(p.file if p.file != "" else "<top-level>"))
	put_constant(p, &o, "line", query.int_value(i64(kernel.count_byte(transmute([]u8)p.src[:at.start], '\n') + 1)))
	return literal(p, frozen(p, o, at), at)
}

@(private = "file")
check_object_key :: proc(p: ^Parser, key: ^Node, at: Loc) {
	if is_literal(key) && query.type_of(key.value) != .String {
		out := make([dynamic]u8, p.unit.heap.allocator)
		defer delete(out)
		write_brief(&p.unit.heap, &out, key.value)
		report(p, at, fmt.aprintf("Cannot use %s (%s) as object key", type_name(key.value), string(out[:])))
	}
}

@(private = "file")
meta_error :: proc(p: ^Parser, meta: ^Node, at: Loc) -> bool {
	if !is_literal(meta) {
		report(p, at, "Module metadata must be constant")
		return true
	}
	if query.type_of(meta.value) != .Object {
		report(p, at, "Module metadata must be an object")
		return true
	}
	return false
}

@(private = "file")
dep_values :: proc(nodes: []^Node) -> []query.Value {
	if len(nodes) == 0 {
		return nil
	}
	deps := make([]query.Value, len(nodes))
	for n, i in nodes {
		deps[i] = n.value
	}
	return deps
}

@(private = "file")
pattern_keys :: proc(pats: []^Pattern) -> []^Node {
	keys: [dynamic]^Node
	stack: [dynamic]^Pattern
	#reverse for x in pats {
		append(&stack, x)
	}
	for len(stack) > 0 {
		x := pop(&stack)
		switch x.kind {
		case .Var:
		case .Array:
			#reverse for e in x.elems {
				append(&stack, e)
			}
		case .Object:
			for m in x.members {
				append(&keys, m.key)
			}
			#reverse for m in x.members {
				if m.pattern != nil {
					append(&stack, m.pattern)
				}
			}
		}
	}
	return keys[:]
}

@(private = "file")
put_constant :: proc(p: ^Parser, o: ^query.Value, key: string, v: query.Value) {
	_ = query.object_put(&p.unit.heap, o, query.text_borrowed(key), query.retain(v))
}

@(private = "file")
merge_constants :: proc(p: ^Parser, meta, over: query.Value, at: Loc) -> query.Value {
	o := query.make_object(&p.unit.heap, 4) or_else query.NULL
	for src in ([2]query.Value{meta, over}) {
		if src.kind == .Object {
			for e in query.entries_of(src) {
				put_constant(p, &o, query.text_of(e.key), e.value)
			}
		}
	}
	return frozen(p, o, at)
}
