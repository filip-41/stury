// Reflects a compiled `Model(T)` into a `rules.Description` consumable by `check.compile` and schema writers.
package model

import "base:runtime"
import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/schema/gen"
import "stury:lib/schema/rules"

Direction :: enum u8 { Load, Dump }

Fragment_Token :: gen.Fragment_Token

default_package_name :: gen.default_package_name

// Delegates to `gen.write_odin`, converting `gen.Gen_Error` into `Model_Error`.
@(require_results)
write_odin :: proc(d: ^rules.Description, package_name: string, format_assert := false, allocator := context.allocator) -> (string, Error) {
	src, err := gen.write_odin(d, package_name, format_assert, allocator)
	if err == nil {
		return src, nil
	}
	switch e in err {
	case gen.Gen_Error:
		kind: Error_Kind = .Bad_Option if e.kind == .Bad_Option else .Unsupported if e.kind == .Unsupported else .None
		return src, Model_Error{kind = kind, pointer = e.pointer, operand = e.operand, want = {text = e.message}, owned = e.owned}
	case runtime.Allocator_Error:
		return src, e
	}
	return src, nil
}

@(require_results)
schema :: proc(m: ^Model($T), direction: Direction, allocator := context.allocator) -> (rules.Description, Error) {
	return describe(&m.plan, direction, allocator, m.judging)
}

@(private)
describe :: proc(plan: ^Type_Plan, direction: Direction, allocator: runtime.Allocator, judging: ^Applied = nil) -> (d: rules.Description, err: Error) {
	if plan == nil || plan.root < 0 || int(plan.root) >= len(plan.nodes) { return d, Model_Error{kind = .Bad_Option, want = {text = "plan"}} }
	init_desc(&d, allocator) or_return
	if rerr := reserve(&d.nodes, len(plan.nodes) + len(plan.rule_sets)); rerr != nil {
		rules.description_destroy(&d)
		return {}, rerr
	}
	r: Reading
	reading_init(&r, plan, &d, direction, judging, allocator)
	defer if r.scratch_owned { mem.dynamic_arena_destroy(&r.scratch_arena) }
	d.root = desc_node_of(&r, plan.root, -1, false, {})
	if r.failed {
		rules.description_destroy(&d)
		if r.refusal.kind != .None { return {}, r.refusal }
		return {}, runtime.Allocator_Error.Out_Of_Memory
	}
	return d, nil
}

// The scratch arena's block, sized for the two lookup maps of a small model rather than the arena's default.
@(private)
DESCRIBE_BLOCK :: 4 << 10

@(private = "file")
Ruled_Cache :: struct { at: i32, idx: rules.Node_Index }

@(private)
Reading :: struct {
	plan:          ^Type_Plan,
	d:             ^rules.Description,
	plain_nodes:   [32]rules.Node_Index,
	ruled_cache:   [32]Ruled_Cache,
	struct_shapes: [16]i32,
	node_shapes:   [32]i32,
	nodes:         map[Desc_Use]rules.Node_Index,
	shapes:        map[i32]i32,
	scratch_arena: mem.Dynamic_Arena,
	scratch_owned: bool,
	failed:        bool,
	refusal:       Model_Error,
	direction:     Direction,
	judging:       ^Applied,
	allocator:     runtime.Allocator,
	scratch:       runtime.Allocator,
}

@(private)
reading_init :: proc(r: ^Reading, plan: ^Type_Plan, d: ^rules.Description, direction: Direction, judging: ^Applied, allocator: runtime.Allocator, scratch: runtime.Allocator = {}) {
	r.plan, r.d, r.direction, r.judging, r.allocator, r.scratch = plan, d, direction, judging, allocator, scratch
	for i in 0 ..< min(len(plan.nodes), len(r.plain_nodes)) { r.plain_nodes[i] = rules.NONE }
	for i in 0 ..< min(len(plan.rule_sets), len(r.ruled_cache)) { r.ruled_cache[i].idx = rules.NONE }
	for i in 0 ..< min(len(plan.structs), len(r.struct_shapes)) { r.struct_shapes[i] = -1 }
	for i in 0 ..< min(len(plan.nodes), len(r.node_shapes)) { r.node_shapes[i] = -1 }
}

@(private = "file")
reading_scratch :: proc(r: ^Reading) -> runtime.Allocator {
	if r.scratch.procedure == nil {
		mem.dynamic_arena_init(&r.scratch_arena, r.allocator, r.allocator, DESCRIBE_BLOCK)
		r.scratch = mem.dynamic_arena_allocator(&r.scratch_arena)
		r.scratch_owned = true
	}
	return r.scratch
}
@(private)
Desc_Use :: struct { node: i32, rule_idx: i32, flags: u8 }
@(private)
Arm_Tag :: struct { member, name: string }

@(private, rodata)
INT_SCALARS := [8]rules.Scalar_Kind{.Int8, .Int16, .Int32, .Int64, .UInt8, .UInt16, .UInt32, .UInt64}
@(private, rodata)
INT_MIN_VAL := [8]i64{-128, -32768, -2147483648, -9223372036854775808, 0, 0, 0, 0}
@(private, rodata)
INT_MAX_VAL := [8]i64{127, 32767, 2147483647, 9223372036854775807, 255, 65535, 4294967295, 9223372036854775807}

@(private, rodata)
LIMITS := [8][2]string{
	{"-128", "127"}, {"-32768", "32767"}, {"-2147483648", "2147483647"}, {"-9223372036854775808", "9223372036854775807"},
	{"0", "255"}, {"0", "65535"}, {"0", "4294967295"}, {"0", "18446744073709551615"},
}
@(private)
F32_PAST :: "340282356779733661637539395458142568448"
@(private)
F64_PAST :: "179769313486231580793728971405303415079934132710037826936173778980444968292764750946649017977587207096330286416692887910946555547851940402630657488671505820681908902000708383676273854845817711531764475730270069855571366959622842914819860834936475292719074168444365510704342711559699508093042880177904174497792"

@(private = "file")
float_strictly_inside :: proc "contextless" (text: string, f32_kind: bool) -> bool {
	if len(text) == 0 { return false }
	s := text[1:] if text[0] == '-' || text[0] == '+' else text
	int_digits := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == 'e' || c == 'E' { return false }
		if c == '.' { break }
		if c < '0' || c > '9' { return false }
		int_digits += 1
	}
	return int_digits <= (35 if f32_kind else 300)
}

@(private = "file")
apply_desc_rules :: proc(r: ^Reading, n: ^rules.Node, tn: ^Type_Node, ridx: i32) {
	edge := r.plan.rule_sets[ridx - 1]
	if n.rules == {} {
		n.rules = edge
		return
	}
	#partial switch tn.kind {
	case .I8 ..= .U64:
		slot := int(tn.kind) - int(Type_Kind.I8)
		leaf := &r.plan.leaves[ridx - 1]
		ok_min := edge.minimum == "" || (leaf.minimum.set && leaf.minimum.whole)
		ok_max := edge.maximum == "" || (leaf.maximum.set && leaf.maximum.whole)
		if ok_min && ok_max {
			out := edge
			if edge.minimum == "" || leaf.minimum.int < INT_MIN_VAL[slot] {
				out.minimum, out.exclusive_minimum = n.rules.minimum, false
			}
			if edge.maximum == "" || (slot < 7 && leaf.maximum.int > INT_MAX_VAL[slot]) {
				out.maximum, out.exclusive_maximum = n.rules.maximum, false
			}
			n.rules = out
			return
		}
	case .F32, .F64:
		is_f32 := tn.kind == .F32
		ok_min := edge.minimum == "" || float_strictly_inside(edge.minimum, is_f32)
		ok_max := edge.maximum == "" || float_strictly_inside(edge.maximum, is_f32)
		if ok_min && ok_max {
			out := edge
			if edge.minimum == "" {
				out.minimum, out.exclusive_minimum = n.rules.minimum, true
			}
			if edge.maximum == "" {
				out.maximum, out.exclusive_maximum = n.rules.maximum, true
			}
			n.rules = out
			return
		}
	}
	merged, refused := rules.merged(n, edge)
	if refused != "" { r.failed, r.refusal = true, Model_Error{kind = .Bad_Tag, want = {tn.type, refused}} } else { n.rules = merged }
}

@(private)
unwrap_node :: proc(plan: ^Type_Plan, idx: i32, not_null: bool) -> (target: i32, nullable: bool) {
	cur := idx
	for cur >= 0 {
		tn := &plan.nodes[cur]
		if tn.kind == .Maybe || tn.kind == .Ptr { nullable ||= !not_null; cur = tn.child; continue }
		break
	}
	return cur, nullable
}

@(private)
desc_node_of :: proc(r: ^Reading, idx: i32, rule_idx: i32, arm: bool, tag: Arm_Tag, not_null := false, read_only := false, write_only := false) -> rules.Node_Index {
	at, nullable := unwrap_node(r.plan, idx, not_null); nullable &&= !arm
	tn := &r.plan.nodes[at]; takes_null := nullable || (tn.kind == .Union && !tn.no_nil)
	ridx := tn.rule_idx if rule_idx < 0 else rule_idx
	uflags := u8(takes_null) | (u8(not_null) << 1) | (u8(read_only) << 2) | (u8(write_only) << 3)
	use := Desc_Use{at, ridx, uflags}
	if tag.member == "" {
		if uflags == 0 {
			if ridx == 0 && int(at) < len(r.plain_nodes) {
				if idx_hit := r.plain_nodes[at]; idx_hit != rules.NONE { return idx_hit }
			} else if ridx > 0 && int(ridx) <= len(r.ruled_cache) {
				e := r.ruled_cache[ridx - 1]
				if e.idx != rules.NONE && e.at == at { return e.idx }
			}
		}
		if len(r.nodes) > 0 {
			if found, ok := r.nodes[use]; ok { return found }
		}
	}

	index := desc_add_node(r)
	if r.failed { return 0 }
	if tag.member == "" {
		stored := false
		if uflags == 0 {
			if ridx == 0 && int(at) < len(r.plain_nodes) {
				r.plain_nodes[at] = index
				stored = true
			} else if ridx > 0 && int(ridx) <= len(r.ruled_cache) && r.ruled_cache[ridx - 1].idx == rules.NONE {
				r.ruled_cache[ridx - 1] = {at, index}
				stored = true
			}
		}
		if !stored {
			if r.nodes.allocator.procedure == nil {
				sc := reading_scratch(r)
				nm, nerr := make(map[Desc_Use]rules.Node_Index, 16, sc)
				if nerr != nil { r.failed = true; return 0 }
				r.nodes = nm
			}
			if _, ferr := map_insert(&r.nodes, use, index); ferr != nil { r.failed = true; return 0 }
		}
	}

	// Fast in-place path for non-recursive scalar leaves (avoids 456-byte stack zero/copy).
	is_simple_leaf := r.judging == nil && tn.kind != .Slice && tn.kind != .Dynamic && tn.kind != .Array && tn.kind != .Fixed_List && tn.kind != .Bit_Set && tn.kind != .Map && tn.kind != .Struct && tn.kind != .Union && tn.kind != .Custom && tn.kind != .Bytes
	if is_simple_leaf {
		n := &r.d.nodes[index]
		fill_desc_leaf(r, n, tn, not_null)
		if nullable { n.kinds += {.Null} }
		if ridx > 0 { apply_desc_rules(r, n, tn, ridx) }
		n.rules.read_only ||= read_only
		n.rules.write_only ||= write_only
		return index
	}

	n := rules.Node{array = -1, object = -1}
	#partial switch tn.kind {
	case .Slice, .Dynamic, .Array, .Fixed_List, .Bit_Set:
		n.kinds, n.array = {.Array}, desc_array_of(r, at)
		if tn.kind == .Array { n.rules.min_items, n.rules.max_items = u64(tn.count), u64(tn.count) } else if tn.kind == .Fixed_List { n.rules.max_items = u64(tn.count) }
	case .Map:    n.kinds, n.object = {.Object}, desc_map_of(r, at)
	case .Struct: n.kinds, n.object = {.Object}, desc_struct_of(r, tn.struct_idx, tag)
	case .Union:
		n.kinds = rules.EVERY_KIND; u := &r.plan.unions[tn.union_idx]; arms := desc_arms_of(r, u, takes_null)
		if len(arms) == 1 { n.ref = arms[0]; delete(arms, r.allocator) } else if u.mode == .One_Match || one_match(r.judging, tn.type) { n.one_of = arms } else { n.any_of = arms }
	case .Custom:
		cidx := desc_node_of(r, tn.child, -1, false, {})
		if !r.failed {
			n = r.d.nodes[cidx]
			for s in ([?]^[]rules.Node_Index{&n.any_of, &n.all_of, &n.one_of}) { if len(s^) > 0 { s^ = clone_slice(s^, r.allocator, &r.failed) } }
			for s in ([?]^[]rules.Value{&n.enum_of, &n.examples}) { if len(s^) > 0 { s^ = clone_slice(s^, r.allocator, &r.failed) } }
		}
	case: fill_desc_leaf(r, &n, tn, not_null)
	}
	// A byte list is read and written as base64 text or native binary bytes. Its pattern sits apart so a tag's own pattern does not clash.
	if tn.kind == .Bytes {
		text := desc_add(r, &r.d.nodes, rules.Node{kinds = rules.EVERY_KIND, rules = {pattern = BASE64_PATTERN}, array = -1, object = -1})
		n.all_of = clone_slice([]rules.Node_Index{text}, r.allocator, &r.failed)
	}

	if nullable { n.kinds += {.Null} }
	if ridx > 0 { apply_desc_rules(r, &n, tn, ridx) }
	n.rules.read_only ||= read_only
	n.rules.write_only ||= write_only
	if r.judging != nil {
		fragments, ferr := fragments_of(r.judging, r.d, tn.type, own = true, scratch = reading_scratch(r)); r.failed ||= ferr != nil
		if len(fragments) > 0 {
			if len(n.all_of) > 0 {
				combined, cerr := make([]rules.Node_Index, len(n.all_of) + len(fragments), r.allocator)
				if cerr != nil { r.failed = true } else { copy(combined, n.all_of); copy(combined[len(n.all_of):], fragments); delete(n.all_of, r.allocator); delete(fragments, r.allocator); n.all_of = combined }
			} else { n.all_of = fragments }
		}
	}
	r.d.nodes[index] = n
	if tn.kind == .Struct && tn.struct_idx >= 0 {
		if sname := r.plan.structs[tn.struct_idx].name; len(sname) > 0 { if _, merr := map_insert(&r.d.names, index, desc_keep(r, sname)); merr != nil { r.failed = true } }
	}
	return index
}

@(private = "file")
fill_desc_leaf :: proc(r: ^Reading, n: ^rules.Node, tn: ^Type_Node, not_null: bool) {
	#partial switch tn.kind {
	case .String, .Email, .Uuid:                n.kinds = {.String}
	case .Time:                                 n.kinds, n.scalar = {.String, .Number}, {kind = .Timestamp, with_tz = true} // a number is seconds since the Unix epoch
	case .Cstring:                              n.kinds = {.String} if not_null else {.String, .Null}
	case .Bool, .Bool_Wide:                     n.kinds = {.Bool}
	case .I8 ..= .U64:
		slot := int(tn.kind) - int(Type_Kind.I8)
		lim := LIMITS[slot]
		n.kinds, n.rules.minimum, n.rules.maximum, n.scalar = {.Integer}, lim[0], lim[1], {kind = INT_SCALARS[slot]}
	case .F32:         n.kinds, n.rules, n.scalar = {.Number}, {minimum = "-" + F32_PAST, maximum = F32_PAST, exclusive_minimum = true, exclusive_maximum = true}, {kind = .F32}
	case .F64:         n.kinds, n.rules, n.scalar = {.Number}, {minimum = "-" + F64_PAST, maximum = F64_PAST, exclusive_minimum = true, exclusive_maximum = true}, {kind = .F64}
	case .Number_Text: n.kinds = {.Number} if not_null else {.Number, .Null}
	case .Bytes:       n.kinds, n.content_encoding = {.Bytes, .String}, "base64"
	case .Base64:      n.kinds, n.content_encoding = {.String}, "base64"
	case .Hex:         n.kinds, n.content_encoding = {.String}, "base16"
	case .Decimal:     n.kinds, n.scalar = {.Number, .String}, {kind = .Decimal}
	case .Enum:
		if ei := &r.plan.enums[tn.enum_idx]; len(ei.values) == 0 { n.kinds = {} } else { n.kinds, n.enum_of, n.has_enum = {.String} if ei.by_name else {.Integer}, desc_enum_operands(r, ei), true }
	case: n.kinds = rules.EVERY_KIND
	}
}

@(private = "file")
desc_array_of :: proc(r: ^Reading, idx: i32) -> i32 {
	at, fresh := desc_shape(r, idx, &r.d.arrays, rules.Array{items = rules.NONE}); if !fresh { return at }
	tn := &r.plan.nodes[idx]; items: rules.Node_Index
	if tn.kind == .Bit_Set {
		elem := rules.Node{array = -1, object = -1}
		if tn.enum_idx >= 0 {
			if ei := &r.plan.enums[tn.enum_idx]; len(ei.values) > 0 { elem.kinds, elem.enum_of, elem.has_enum = {.String} if ei.by_name else {.Integer}, desc_enum_operands(r, ei), true }
		} else { elem.kinds, elem.rules.minimum, elem.rules.maximum = {.Integer}, desc_decimal(r, tn.bit_lower), desc_decimal(r, tn.bit_lower + i64(tn.count) - 1) }
		items = desc_add(r, &r.d.nodes, elem)
	} else { items = desc_node_of(r, tn.child, -1, false, {}) }
	if !r.failed { r.d.arrays[at].items = items }
	return at
}

@(private)
desc_map_of :: proc(r: ^Reading, idx: i32) -> i32 {
	at, fresh := desc_shape(r, idx, &r.d.objects, rules.Object{additional = rules.NONE, keys = rules.NONE}); if !fresh { return at }
	tn := &r.plan.nodes[idx]; additional := desc_node_of(r, tn.child, -1, false, {}); keys := rules.NONE
	if ktn := &r.plan.nodes[tn.key_node]; ktn.kind != .String && ktn.kind != .Cstring { keys = desc_add(r, &r.d.nodes, desc_key_node(r, ktn)) }
	if !r.failed { r.d.objects[at].additional, r.d.objects[at].keys = additional, keys }
	return at
}

@(private)
desc_struct_of :: proc(r: ^Reading, sidx: i32, tag: Arm_Tag) -> i32 {
	empty := rules.Object{additional = rules.NONE, keys = rules.NONE}
	at, fresh := i32(0), false
	if tag.member == "" { at, fresh = desc_shape(r, -1000 - sidx, &r.d.objects, empty) } else { at, fresh = i32(desc_add(r, &r.d.objects, empty)), !r.failed }
	if !fresh { return at }
	si := &r.plan.structs[sidx]
	members, merr := make([dynamic]rules.Member, 0, len(si.fields) + (1 if tag.member != "" else 0), r.allocator)
	if merr != nil { r.failed = true; return at }
	if tag.member != "" {
		named := desc_add(r, &r.d.nodes, rules.Node{kinds = rules.EVERY_KIND, const_of = rules.Value(tag.name), array = -1, object = -1})
		if _, aerr := append(&members, rules.Member{name = tag.member, node = named, required = true}); aerr != nil { r.failed = true }
	}
	for f in si.fields {
		if .Write_Only in f.flags && r.direction == .Dump { continue }
		x := rules.Member{name = f.name}
		if .Read_Only in f.flags && r.direction == .Load {
			x.node = desc_add(r, &r.d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
			if si.forbid_extra {
				x.node = desc_add(r, &r.d.nodes, rules.Node{kinds = rules.EVERY_KIND, rules = {read_only = true}, not = x.node, array = -1, object = -1})
			} else if !r.failed {
				r.d.nodes[x.node].rules.read_only = true
			}
		} else {
			x.node = desc_node_of(r, f.node, f.rule_idx, false, {}, .Not_Null in f.flags, .Read_Only in f.flags, .Write_Only in f.flags)
			x.required = .Required in f.flags
		}
		if r.direction == .Dump { x.required = f.flags & {.Omit_Empty, .Omit_Unset} == {} }
		if _, aerr := append(&members, x); aerr != nil { r.failed = true }
	}
	r.d.objects[at].members = members[:]
	if si.capture_idx >= 0 { r.d.objects[at].additional = desc_node_of(r, r.plan.nodes[si.capture_node].child, -1, false, {}) } else if si.forbid_extra && r.direction == .Load { r.d.objects[at].additional = desc_add(r, &r.d.nodes, rules.Node{array = -1, object = -1}) }
	return at
}

@(private)
desc_arms_of :: proc(r: ^Reading, u: ^Union_Info, takes_null: bool) -> []rules.Node_Index {
	arms, aerr := make([]rules.Node_Index, len(u.arms) + (1 if takes_null else 0), r.allocator)
	if aerr != nil { r.failed = true; return nil }
	for arm, k in u.arms { arms[k] = desc_node_of(r, arm.node, -1, true, {u.tag_key, arm.name} if u.mode == .Tag && u.tag_key != "" && arm.is_struct && arm.name != "" else {}) }
	if takes_null && !r.failed { arms[len(u.arms)] = desc_add(r, &r.d.nodes, rules.Node{kinds = {.Null}, array = -1, object = -1}) }
	return arms
}

@(private)
desc_shape :: proc(r: ^Reading, key: i32, list: ^[dynamic]$T, empty: T) -> (at: i32, fresh: bool) {
	if key <= -1000 {
		if sidx := -1000 - key; sidx >= 0 && int(sidx) < len(r.struct_shapes) {
			if found := r.struct_shapes[sidx]; found >= 0 { return found, false }
			at = i32(desc_add(r, list, empty))
			if !r.failed { r.struct_shapes[sidx] = at }
			return at, !r.failed
		}
	} else if key >= 0 && int(key) < len(r.node_shapes) {
		if found := r.node_shapes[key]; found >= 0 { return found, false }
		at = i32(desc_add(r, list, empty))
		if !r.failed { r.node_shapes[key] = at }
		return at, !r.failed
	}
	if len(r.shapes) > 0 {
		if found, ok := r.shapes[key]; ok { return found, false }
	}
	at = i32(desc_add(r, list, empty))
	if r.failed { return at, false }
	if r.shapes.allocator.procedure == nil {
		sc := reading_scratch(r)
		sm, serr := make(map[i32]i32, 16, sc)
		if serr != nil { r.failed = true; return at, false }
		r.shapes = sm
	}
	if _, ferr := map_insert(&r.shapes, key, at); ferr != nil { r.failed = true }
	return at, !r.failed
}
@(private)
desc_enum_operands :: proc(r: ^Reading, ei: ^Enum_Info) -> []rules.Value {
	out, aerr := make([]rules.Value, len(ei.values), r.allocator); if aerr != nil { r.failed = true; return nil }
	for &o, k in out { o = rules.Value(ei.names[k]) if ei.by_name else (rules.Value(u64(ei.values[k])) if ei.is_unsigned else rules.Value(ei.values[k])) }
	return out
}
@(private)
desc_decimal :: proc(r: ^Reading, n: i64) -> string { buf: [24]u8 = ---; return desc_keep(r, strconv.write_int(buf[:], n, 10)) }
@(private)
desc_keep :: proc(r: ^Reading, s: string) -> string {
	text, err := strings.clone(s, r.allocator); if err != nil { r.failed = true; return "" }
	if _, aerr := append(&r.d.texts, text); aerr != nil { delete(text, r.allocator); r.failed = true; return "" }
	return text
}
@(private)
desc_add_node :: proc(r: ^Reading) -> rules.Node_Index {
	n := len(r.d.nodes)
	if resize(&r.d.nodes, n + 1) != nil { r.failed = true; return 0 }
	r.d.nodes[n].array = -1
	r.d.nodes[n].object = -1
	return rules.Node_Index(n)
}
@(private)
desc_add :: proc(r: ^Reading, list: ^[dynamic]$T, x: T) -> rules.Node_Index {
	if _, err := append(list, x); err != nil { r.failed = true; return 0 }
	return rules.Node_Index(len(list) - 1)
}
@(private)
clone_slice :: proc(xs: []$T, a: runtime.Allocator, failed: ^bool) -> []T {
	out, err := make([]T, len(xs), a); if err != nil { failed^ = true; return nil }; copy(out, xs); return out
}

@(private = "file")
desc_key_node :: proc(r: ^Reading, ktn: ^Type_Node) -> (n: rules.Node) {
	n.array, n.object = -1, -1
	fill_desc_leaf(r, &n, ktn, false)
	if n.kinds != {.Integer} { return }
	b, berr := strings.builder_make(0, 64, reading_scratch(r)); if berr != nil { r.failed = true; return }
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "^(?:")
	if n.has_enum {
		buf: [24]u8 = ---
		for v, i in n.enum_of {
			if i > 0 { strings.write_byte(&b, '|') }
			#partial switch num in v {
			case i64: strings.write_string(&b, strconv.write_int(buf[:], num, 10))
			case u64: strings.write_string(&b, strconv.write_uint(buf[:], num, 10))
			}
		}
		delete(n.enum_of, r.allocator); n.enum_of, n.has_enum = nil, false
	} else {
		lo, _ := strconv.parse_i128(n.rules.minimum); hi, _ := strconv.parse_i128(n.rules.maximum)
		if lo < 0 { strings.write_string(&b, "-(?:"); magnitudes(&b, u64(max(1, -hi)), u64(-lo)); strings.write_byte(&b, ')') }
		if hi >= 0 { if lo < 0 { strings.write_byte(&b, '|') }; magnitudes(&b, u64(max(lo, 0)), u64(hi)) }
	}
	strings.write_string(&b, ")$")
	n.kinds, n.rules = {.String}, {pattern = desc_keep(r, strings.to_string(b))}
	return
}

@(private)
magnitudes :: proc(b: ^strings.Builder, lo, hi: u64) {
	low, high: [20]u8 = ---, ---
	lo_text, hi_text := strconv.write_uint(low[:], lo, 10), strconv.write_uint(high[:], hi, 10)
	for width in len(lo_text) ..= len(hi_text) {
		if width > len(lo_text) { strings.write_byte(b, '|') }
		digit_range(b, lo_text if width == len(lo_text) else ONES_THEN_ZEROS[:width], hi_text if width == len(hi_text) else NINES[:width])
	}
}

@(private)
digit_range :: proc(b: ^strings.Builder, lo, hi: string) {
	if lo == hi { strings.write_string(b, lo); return }
	n := len(lo) - 1
	if lo[0] == hi[0] { strings.write_byte(b, lo[0]); digit_range(b, lo[1:], hi[1:]); return }
	from_z, to_9 := lo[1:] == ZEROS[:n], hi[1:] == NINES[:n]
	first, last := lo[0] + (0 if from_z else 1), hi[0] - (0 if to_9 else 1)
	strings.write_string(b, "(?:")
	if !from_z { strings.write_byte(b, lo[0]); digit_range(b, lo[1:], NINES[:n]) }
	if first <= last {
		if !from_z { strings.write_byte(b, '|') }
		strings.write_byte(b, '['); strings.write_byte(b, first); strings.write_byte(b, '-'); strings.write_byte(b, last); strings.write_byte(b, ']')
		for _ in 0 ..< n { strings.write_string(b, "[0-9]") }
	}
	if !to_9 { strings.write_byte(b, '|'); strings.write_byte(b, hi[0]); digit_range(b, ZEROS[:n], hi[1:]) }
	strings.write_byte(b, ')')
}

@(private, rodata)
NINES := "99999999999999999999"
@(private, rodata)
ZEROS := "00000000000000000000"
@(private, rodata)
ONES_THEN_ZEROS := "10000000000000000000"
