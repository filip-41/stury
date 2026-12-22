// Thread-safe compiled schema check plan (`Plan`, read-only except for its mutex-guarded lazy regex automaton cache)
// and its compiler (`compile`).
package check

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:sync"
import "stury:lib/base/regex"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
Record_Kind :: enum u8 {
	End,
	Checked,
}

// Hot per-record flags packed into `Record` so the hot streaming path rarely touches cold `Meta`/`Use`.
@(private = "file")
Record_Flag :: enum u8 {
	Step,           // prefixItems record: moves cursor on to next element's record
	Held,           // has `Use.applies` (non-trivial applicators/arms/unique/container-enum)
	Factored,       // has `Use.factor` or `Use.arr_factor`
	Counted,        // object leaf bounds `minProperties` or `maxProperties`
	Required,       // object has `required` members or `dependentRequired`
	Inside,         // array has `prefixItems` or `items`
	Has_Keys,       // object has `propertyNames` leaf
	Has_Additional, // object has `additionalProperties` or inline `patternProperties`
}

@(private = "file")
Record_Flags :: bit_set[Record_Flag; u8]

@(private = "file")
Record_Fast_Flag :: enum u8 {
	Pure_String,    // string check needs only `.String in leaf_kinds`
	Pure_Number,    // number check needs only `.Number`/`.Integer` in `leaf_kinds`
	Pure_Scalar,    // null/bool check needs only `.Null`/`.Bool` in `leaf_kinds`
	Pure_Array,     // array check needs only `.Array in leaf_kinds`
	Trivial_Object, // object can `.Skip` immediately
	Trivial_Array,  // array can `.Skip` immediately
	Has_Deps,       // object has `dependentRequired`
	Has_Attrs,      // element validates XML `.Attribute` facts via `Plan.attr_blocks`
}

@(private = "file")
Record_Fast_Flags :: bit_set[Record_Fast_Flag; u8]

// One record in a compiled check plan. Exactly `hook.EXPECTED_STRIDE` (48) bytes so `.Expects` walks
// match member keys in schema order directly against `expected` without calling the hook.
@(private)
Record :: struct {
	using expected: hook.Expected_Key,
	first:          ^Record,
	meta:           u32,
	rule_set:       i32, // 1 + index in `Plan.leaves`, 0 for none
	kind:           Record_Kind,
	flags:          Record_Flags,
	leaf_kinds:     rules.Kinds,
	fast_flags:     Record_Fast_Flags,
	members_u16:    u16,
	req_end_u16:    u16,
}

#assert(size_of(Record) == hook.EXPECTED_STRIDE)

@(private)
NO_KEY :: hook.NO_EXPECTED_KEY

@(private)
Meta :: struct {
	name:          string,
	block:         i32,   // first member record of an object's block, -1 for none
	members:       i32,   // count of named members in the object's block
	slots:         u32,   // offset in `Plan.slots` of this block's hash table
	slots_n:       u32,   // power-of-two capacity of this block's hash table (0 if none)
	name_bits:     u64,   // 64-bit bloom mask over named member keys for O(1) unknown-key rejection
	required:      []i32, // on the block's `End` record: member indices that are required
	required_mask: u64,   // bitmask of required members when `members <= 64`
	required_end:  i32,   // 1 + max required member index
}

@(private)
Use :: struct {
	items:       i32, // `b` offset (1 past first record) for array elements, 0 for none
	additional:  i32, // `b` offset (1 past record) for `additionalProperties`, 0 for none
	keys:        i32, // 1 + leaf index for `propertyNames`, 0 for none
	pattern:     i32, // `b` offset (1 past record) for inlined single `patternProperties`, 0 for none
	verdict_rec: i32, // single conjoined record index (`1 + idx`) for verdict-only streaming (`0` for none)
	obj_arm:     i32, // for single `.One`/`.Any`: `1 + idx` if unique arm accepts `.Object`, `-1` if none, `0` if 2+
	arr_arm:     i32, // for single `.One`/`.Any`: `1 + idx` if unique arm accepts `.Array`, `-1` if none, `0` if 2+
	add_false:   bool,
	regex:       ^regex.Regex,
	site:        []tape.Step,
	keys_site:   []tape.Step, // replacement site relative to parent Factor when `propertyNames` came from merged `patternProperties`
	applies:     []Apply,
	requires:    []Requires,
	factor:      ^Factor,
	arr_factor:  ^Factor,
	member:      ^Factor_Member,
}
#assert(size_of(rawptr) != 8 || size_of(Use) == 128)

@(private)
factor_for_token :: #force_inline proc "contextless" (u: ^Use, k: tape.Kind) -> ^Factor {
	if k == .Object { return u.factor }
	return u.arr_factor if k == .Array else nil
}

@(private)
Requires :: struct {
	trigger: i32,
	wants:   []i32,
	keyword: string,
}

@(private)
Xml_Global_Rec :: struct {
	name:    string,
	rec_idx: i32,
}

@(private)
Xml_Type_Info :: struct {
	name:         string,
	rec_idx:      i32,
	base_idx:     i32,
	base_builtin: u8,
	bt_id:        u8,
	deriv:        rules.Xml_Deriv_Kind,
	flags:        rules.Xsd_Type_Flags,
}

@(private)
Xml_Rec_Info :: struct {
	declared_type: i32, // 1 + index in `Plan.xml_types`, 0 for none
	declared_bt:   u8,
	nillable:      bool,
	flags:         rules.Xsd_Type_Flags,
}
#assert(size_of(Xml_Rec_Info) == 8)

// A self-contained, thread-safe compiled schema check plan. Read-only after `compile` except for the mutex-guarded
// lazy regex automaton cache in `arena`.
Plan :: struct {
	records:     []Record,
	solo:        []Record, // 2 records per record: `[copy, End{NO_KEY}]`
	meta:        []Meta,
	uses:        []Use,
	leaves:      []rules.Leaf,
	slots:       []u32,
	root:        ^Record, // `&records[1]`: `root[-1]` is the root record, `root[0]` is `.End{NO_KEY}`
	nothing:     i32,     // `b` offset (1 past record) of the trivial accept-everything record
	target_ns:        string,                    // XML Schema `targetNamespace` (empty for JSON Schema / DDL / no-namespace XSD)
	attr_blocks:      []i32,                     // per-record `1 + rec_idx` of compiled XML attribute object block (`nil` when plan has no attrs)
	attr_ns_qual:     []bool,                    // per-record: true when an XML attribute member requires namespace qualification (`nil` when none)
	content_models:   []rules.Xml_Content_Model, // arena-owned ordered XML content models (`nil` on JSON/DDL/YAML)
	cm_blocks:        []i32,                     // per-record `1 + cm_idx` into `content_models` (`nil` when plan has no ordered models)
	attr_wildcards:   []rules.Xml_Wildcard,      // arena-owned constrained XML `anyAttribute` wildcards (`nil` when absent)
	attr_wc_blocks:   []i32,                     // per-attr-record `1 + wc_idx` into `attr_wildcards` (`nil` when absent)
	xml_global_elems: []Xml_Global_Rec,          // arena-owned global XML element declarations for strict/lax wildcards
	xml_global_attrs: []Xml_Global_Rec,          // arena-owned global XML attribute declarations for strict/lax wildcards
	xml_types:        []Xml_Type_Info,           // arena-owned XSD named types & reachable built-ins for `xsi:type`
	xml_rec_info:     []Xml_Rec_Info,            // per-record XSD metadata (`nil` when no XSD type/nillable info present)
	xml_leaf_info:    []Xml_Rec_Info,            // per-leaf XSD metadata (`nil` when no XSD factored-leaf metadata present)
	sql_checks:       []Sql_Check_Plan,          // arena-owned cross-column DDL CHECK rules (`nil` when absent)
	sql_cols:         []string,                  // deduplicated top-level column names referenced by `sql_checks`
	sql_row_depth:    u8,                        // 0 for single-row object, 1 for `as_array` of rows
	has_attrs:        bool,                      // true when any record in this plan carries compiled XML `attributes`
	has_cms:          bool,                      // true when any record or factor in this plan carries an XML content model
	has_nillable:     bool,                      // true when any record in this plan permits `xsi:nil="true"`
	has_xml_ids:      bool,                      // true when any attribute or element record uses XML ID/IDREF/IDREFS
	has_xml_elem_ids: bool,                      // true when any element/content record (not just attrs) uses ID/IDREF/IDREFS
	has_xml_abstract: bool,                      // true when any element or named type in this plan is `abstract="true"`
	has_xml_rules:    bool,                      // true when XML-specific post-parse validation rules apply
	arena:       mem.Dynamic_Arena,
	arena_ready: bool,
	allocator:   runtime.Allocator,
	automata:    sync.Mutex, // held while a pattern's automaton is built into `arena`
}

// Builds `re`'s automaton into the plan's arena on its first search, once per plan whatever the threads checking
// with it, under `p.automata`. Working memory comes from `p.allocator` and is freed before returning so a caller's
// tight scratch budget never aborts or leaks into `p.arena`. On `p.allocator` failure `re.dfa` stays nil (running
// the compiled NFA) and `automaton_tried` is still marked so repeated checks never leak into `p.arena`.
@(private)
ready_automaton :: proc(p: ^Plan, re: ^regex.Regex) {
	if intrinsics.atomic_load_explicit(&re.automaton_tried, .Acquire) { return }
	sync.mutex_guard(&p.automata)
	if re.automaton_tried { return }
	built := re^
	if regex.build_automaton(&built, mem.dynamic_arena_allocator(&p.arena), p.allocator) {
		re.dfa = built.dfa
	}
	intrinsics.atomic_store_explicit(&re.automaton_tried, true, .Release)
}

plan_destroy :: proc(p: ^Plan) {
	if p == nil { return }
	if p.allocator.procedure != nil {
		delete(p.records, p.allocator)
		delete(p.solo, p.allocator)
		delete(p.meta, p.allocator)
		delete(p.uses, p.allocator)
		delete(p.leaves, p.allocator)
		delete(p.slots, p.allocator)
		delete(p.attr_blocks, p.allocator)
		delete(p.attr_ns_qual, p.allocator)
		delete(p.cm_blocks, p.allocator)
		delete(p.attr_wc_blocks, p.allocator)
		delete(p.xml_rec_info, p.allocator)
		delete(p.xml_leaf_info, p.allocator)
	}
	if p.arena_ready { mem.dynamic_arena_destroy(&p.arena) }
	p^ = {}
}

// Compiles `d` into a self-contained, thread-safe `Plan` allocated from `allocator`. A check builds the automaton of
// each pattern it searches with on its first search, from `allocator` under the plan's lock, so `allocator` must stay
// usable from the checking threads while the plan lives.
@(require_results)
compile :: proc(d: ^rules.Description, allocator := context.allocator) -> (p: Plan, err: Compile_Error) {
	if d == nil || d.root < 0 || int(d.root) >= len(d.nodes) {
		return {}, {kind = .Bad_Option, keyword = "root"}
	}
	p.allocator = allocator
	mem.dynamic_arena_init(&p.arena, allocator, allocator, block_size = 32768)
	p.arena_ready = true
	arena := mem.dynamic_arena_allocator(&p.arena)

	tables_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&tables_arena, allocator, allocator)
	tables_alive := true
	defer if tables_alive { mem.dynamic_arena_destroy(&tables_arena) }
	tables := mem.dynamic_arena_allocator(&tables_arena)

	// A plan typically holds around 1.25 records per node and member once held nodes are shared, a few distinct leaves,
	// and block/arm/end/nothing tables up to half as many entries. Each element is written as it is appended, so the
	// arrays' room is not zeroed.
	hint := len(d.nodes)
	for o in d.objects { hint += len(o.members) }
	rec_cap := hint + hint / 4
	b := Builder{
		p = &p,
		records = non_zero_make([dynamic]Record, 0, rec_cap, allocator),
		meta = non_zero_make([dynamic]Meta, 0, rec_cap, allocator),
		uses = non_zero_make([dynamic]Use, 0, rec_cap, allocator),
		leaves = non_zero_make([dynamic]rules.Leaf, 0, min(64, 16 + hint / 16), allocator),
		leaf_index = make(map[string]i32, 16 + hint / 4, tables),
		node_leaves = make(map[Node_Leaf]i32, max(32, hint / 2), tables),
		leaf_key = make([dynamic]u8, tables),
		arena = arena,
		tables = tables,
		blocks = make(map[Block_Key]i32, max(32, hint / 2), tables),
		arm_cache = make(map[Arm_Key]i32, max(32, hint / 2), tables),
		held = make(map[Block_Key]Held_Compiled, 0, tables),
		ends = make(map[i32]i32, max(32, hint / 2), tables),
		scopes = make([dynamic]Scope, tables),
		entered = make(map[[2]i32]i32, 16, tables),
		anchor_nodes = make(map[Anchor_Key]rules.Node_Index, 16, tables),
		anchor_names = make(map[rules.Node_Index]string, 16, tables),
		evaluated = make(map[Block_Key]^Evaluates, 16, tables),
		statics = make([dynamic]^Static_Eval, tables),
		conjoined = make(map[Block_Key]Conjoined, 16, tables),
		pairs = make(map[[2]rules.Node_Index]rules.Node_Index, 16, tables),
		keys_sites = make(map[rules.Node_Index][]tape.Step, 8, tables),
		inline = make(map[i32]Inline_Pattern, 8, tables),
		programs = make(rules.Programs, 16, tables),
		unevaluated = make(map[[2]i32]bool, 8, tables),
		nothing = make(map[[2]i32]Nothing, max(32, hint / 2), tables),
		closure_sets = make(map[rules.Node_Index]Static_Set, 16, tables),
		overflowing = make(map[[2]i32]bool, 8, tables),
		fills = make([dynamic]Fill, tables),
		resolve_words = make([dynamic]string, tables),
		nothing_stack = make([dynamic]Nothing_Frame, tables),
		eval_queue = make([dynamic]Eval_Work, tables),
		attr_blocks = make(map[i32]i32, 0, tables),
		attr_ns_qual = make(map[i32]bool, 0, tables),
		xml_rec_info = make(map[i32]Xml_Rec_Info, 0, tables),
		xml_leaf_info = make(map[i32]Xml_Rec_Info, 0, tables),
	}

	member_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&member_arena, allocator, allocator, block_size = 8192)
	member_alive := true
	defer {
		factor_lists_destroy(&b.factor_lists)
		if member_alive { mem.dynamic_arena_destroy(&member_arena) }
	}
	b.member, b.member_arena = mem.dynamic_arena_allocator(&member_arena), &member_arena

	if at, _ := block_of(&b, 2, {}); at >= 0 {
		never(&b, 1)
		xext, is_xml_ext := d.ext.(rules.Xml_Schema_Ext)
		if is_xml_ext {
			b.is_xml_ext = true
			if len(xext.target_namespace) > 0 {
				p.target_ns = clone_str(&b, arena, xext.target_namespace)
			}
			if len(xext.content_models) > 0 {
				init_plan_content_models(&b, arena, xext.content_models)
			}
			if len(xext.attr_wildcards) > 0 {
				init_plan_attr_wildcards(&b, arena, xext.attr_wildcards)
			}
		} else if sext, is_sql_ext := d.ext.(rules.Sql_Table_Ext); is_sql_ext && len(sext.checks) > 0 {
			init_plan_sql_checks(&b, arena, sext.checks, d.nodes[d.root].array >= 0)
		}
		if b.err.kind == .None {
			work := conjoin_description(&b, d, arena, tables, allocator)
			if b.err.kind == .None {
				p.nothing = checked_block(&b, &work, arena, block_key(typeid_of(rules.Array), -1, 0), nil, rules.NONE, ITEMS[:])
				if is_xml_ext && len(xext.types) > 0 && b.err.kind == .None {
					compile_xml_type_registry(&b, &work, arena, xext.types)
				}
				if b.err.kind == .None {
					fill_checked(&b, &work, arena, 0, work.root, "", nil)
					fill_pending(&b, &work, arena)
				}
				if is_xml_ext && b.err.kind == .None {
					if len(xext.global_elements) > 0 {
						compile_xml_global_decls(&b, &work, arena, xext.global_elements, &p.xml_global_elems)
					}
					if len(xext.global_attrs) > 0 && b.err.kind == .None {
						compile_xml_global_decls(&b, &work, arena, xext.global_attrs, &p.xml_global_attrs)
					}
					if b.err.kind == .None {
						fill_pending(&b, &work, arena)
					}
				}
			}
			rules.description_destroy_shallow(&work, free_meta = false)
		}
	}
	factor_lists_destroy(&b.factor_lists)
	mem.dynamic_arena_destroy(&member_arena)
	member_alive = false
	if b.err.kind == .None { plan_finish(&b, &tables_arena, &tables_alive) }
	if b.err.kind != .None {
		delete(b.records)
		delete(b.meta)
		delete(b.uses)
		delete(b.leaves)
		p.records, p.meta, p.uses, p.leaves = nil, nil, nil, nil
		plan_destroy(&p)
		return {}, b.err
	}
	return p, {}
}

// Members the conjoined objects of one compile may hold in all. Past it a conjunction is refused and judged conjunct by conjunct.
@(private)
MAX_MERGED_MEMBERS :: 1 << 15

@(private)
MAX_FILL :: 2 * int(tape.DEFAULT_DEPTH)

@(private)
Block_Key :: struct {
	type: typeid,
	of:   i64,
}

@(private)
block_key :: #force_inline proc "contextless" (type: typeid, of, scope: i32) -> Block_Key {
	return {type, i64(u32(of)) | i64(scope) << 32}
}

@(private)
Inline_Pattern :: struct {
	expression: string,
	node:       rules.Node_Index,
	regex:      ^regex.Regex,
}

@(private)
Scope :: struct {
	outer:    i32,
	resource: rules.Node_Index,
}

@(private)
Anchor_Key :: struct {
	name:     string,
	resource: rules.Node_Index,
}

@(private)
Fill :: struct {
	at:        i32,
	use:       rules.Node_Index,
	node:      rules.Node_Index,
	end_scope: i32,
	name:      string,
	steps:     []tape.Step,
	nest:      i32,
	bare:      bool,
	step:      bool,
}

@(private)
Arm_Key :: struct {
	node:     rules.Node_Index,
	scope:    i32,
	bare:     bool,
	site_tag: u64,
}

@(private)
Held_Compiled :: struct {
	applies:     []Apply,
	verdict_rec: i32, // record index of conjoined node, or -1 for none
	factor:      ^Factor,
	arr_factor:  ^Factor,
}

@(private)
Builder :: struct {
	p:            ^Plan,
	arena:        runtime.Allocator,
	tables:       runtime.Allocator,
	records:      [dynamic]Record,
	meta:         [dynamic]Meta,
	uses:         [dynamic]Use,
	leaves:       [dynamic]rules.Leaf,
	leaf_index:   map[string]i32, // a leaf's `leaf_bytes` to its index in `leaves`, so equal leaves are kept once
	leaf_key:     [dynamic]u8,
	node_leaves:  map[Node_Leaf]i32, // the leaf a node judges, 0 for a trivial one
	blocks:       map[Block_Key]i32,
	arm_cache:    map[Arm_Key]i32,
	held:         map[Block_Key]Held_Compiled,
	ends:         map[i32]i32,
	scope:        i32,
	scopes:       [dynamic]Scope,
	entered:      map[[2]i32]i32, // (scope, resource) to the scope that entering the resource gives
	anchor_nodes:   map[Anchor_Key]rules.Node_Index,
	anchor_names:   map[rules.Node_Index]string, // the first anchor name of a node
	anchors_by_res: map[rules.Node_Index][]string, // anchor names grouped by resource
	evaluated:    map[Block_Key]^Evaluates,
	statics:      [dynamic]^Static_Eval,
	conjoined:    map[Block_Key]Conjoined,
	pairs:        map[[2]rules.Node_Index]rules.Node_Index,
	keys_sites:   map[rules.Node_Index][]tape.Step,
	inline:       map[i32]Inline_Pattern,
	programs:     rules.Programs,
	unevaluated:  map[[2]i32]bool,
	nothing:      map[[2]i32]Nothing,
	closure_sets:  map[rules.Node_Index]Static_Set,
	overflowing:   map[[2]i32]bool, // (node, scope) whose object factor gathers past `MAX_FACTOR_PARTS`
	factor_lists:  Factor_Build,
	member:        runtime.Allocator, // temporary gather & factor-member scratch, reset between builds/members
	member_arena:  ^mem.Dynamic_Arena,
	fills:         [dynamic]Fill,
	resolve_words: [dynamic]string,
	nothing_stack: [dynamic]Nothing_Frame,
	eval_queue:    [dynamic]Eval_Work,
	attr_blocks:    map[i32]i32, // record index -> 1 + attribute object block record index (empty on JSON/DDL)
	attr_ns_qual:   map[i32]bool, // attribute member record index -> true when namespace-qualified (empty on JSON/DDL)
	obj_cms:        map[i32]i32, // `Description.objects` index -> 1 + content model index (empty on JSON/DDL)
	cm_blocks:      map[i32]i32, // record index -> 1 + content model index (empty on JSON/DDL)
	obj_attr_wcs:   map[i32]i32, // `Description.objects` index -> 1 + attr wildcard index (empty on JSON/DDL)
	attr_wc_blocks:       map[i32]i32, // attr-block record index -> 1 + attr wildcard index (empty on JSON/DDL)
	in_xml_type_registry: bool,
	node_xml_type:  map[rules.Node_Index]i32, // XSD named type/built-in `Node_Index` -> 1 + index in `Plan.xml_types`
	xml_rec_info:   map[i32]Xml_Rec_Info,     // record index -> XSD metadata (`nillable`, `block`, `abstract`, declared type)
	xml_leaf_info:  map[i32]Xml_Rec_Info,     // leaf index -> XSD metadata (`nillable`, `block`, `abstract`, declared type)
	is_xml_ext:     bool,
	nest:           int,
	merged:       int, // members held by the objects `conjoin_objects` made
	err:          Compile_Error,
}


// The member hash table size for `count` members: a power of two of at least twice as many slots, and at least 4.
@(private = "file")
slot_capacity :: proc "contextless" (count: int) -> (u32, bool) {
	if count < 0 || count > (1 << 29) { return 0, false }
	cap_n := u32(4)
	for int(cap_n) < count * 2 {
		cap_n <<= 1
	}
	return cap_n, true
}

@(private = "file")
scatter_map :: proc(b: ^Builder, m: map[i32]$T, n: int, dst: ^[]T) -> bool {
	if len(m) == 0 || n == 0 { return false }
	out, err := make([]T, n, b.p.allocator)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return false
	}
	for k, v in m {
		if k >= 0 && int(k) < n { out[k] = v }
	}
	dst^ = out
	return true
}

@(private = "file")
shrink_slack :: proc(s: ^[dynamic]$T) {
	if cap(s^) > len(s^) + len(s^) / 4 { shrink(s) }
}

@(private = "file")
plan_finish :: proc(b: ^Builder, tables_arena: ^mem.Dynamic_Arena, tables_alive: ^bool) {
	p := b.p
	finish_static_evals(b)
	if b.err.kind != .None { return }
	slot_total := 0
	for block, end in b.ends {
		if end > block {
			cap_n, cok := slot_capacity(int(end - block))
			if !cok || slot_total > max(int) - int(cap_n) {
				refuse_plan(b, .No_Memory)
				return
			}
			slot_total += int(cap_n)
		}
	}
	slots, slerr := make([]u32, slot_total, p.allocator)
	if slerr != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	p.slots = slots
	off := u32(0)
	for block, end in b.ends {
		count := int(end - block)
		if count <= 0 { continue }
		cap_n, _ := slot_capacity(count)
		table := slots[off:][:cap_n]
		bits := u64(0)
		for k in 0 ..< count {
			name := b.meta[int(block) + k].name
			if len(name) > 0 { bits |= name_bit(name) }
			at := member_hash(name) & (cap_n - 1)
			for table[at] != 0 {
				at = (at + 1) & (cap_n - 1)
			}
			table[at] = u32(k + 1)
		}
		b.meta[end].block, b.meta[end].slots, b.meta[end].slots_n, b.meta[end].name_bits = block, off, cap_n, bits
		off += cap_n
	}
	for &m in b.meta {
		if m.block >= 0 && m.members > 0 {
			em := &b.meta[m.block + m.members]
			m.slots, m.slots_n, m.name_bits = em.slots, em.slots_n, em.name_bits
		}
	}
	p.has_attrs = scatter_map(b, b.attr_blocks, len(b.records), &p.attr_blocks)
	if b.err.kind != .None { return }
	_ = scatter_map(b, b.attr_ns_qual, len(b.records), &p.attr_ns_qual)
	if b.err.kind != .None { return }
	p.has_cms = scatter_map(b, b.cm_blocks, len(b.records), &p.cm_blocks)
	if b.err.kind != .None { return }
	_ = scatter_map(b, b.attr_wc_blocks, len(b.records), &p.attr_wc_blocks)
	if b.err.kind != .None { return }
	_ = scatter_map(b, b.xml_rec_info, len(b.records), &p.xml_rec_info)
	if b.err.kind != .None { return }
	_ = scatter_map(b, b.xml_leaf_info, len(b.leaves), &p.xml_leaf_info)
	if b.err.kind != .None { return }
	// Release all compile-only tables before shrinking plan slices and allocating `solo`, keeping peak memory low.
	mem.dynamic_arena_destroy(tables_arena)
	tables_alive^ = false
	// The room was sized for the whole description, which a plan of a node inside it seldom fills. Only shrink when
	// excess slack exceeds 25%, avoiding large realloc+memmove churn on full-schema compiles.
	shrink_slack(&b.records)
	shrink_slack(&b.meta)
	shrink_slack(&b.uses)
	shrink_slack(&b.leaves)
	solo, serr := non_zero_make([]Record, len(b.records) * 2, p.allocator)
	if serr != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	p.records, p.solo, p.meta, p.uses, p.leaves = b.records[:], solo, b.meta[:], b.uses[:], b.leaves[:]

	has_xml_cms := len(p.content_models) > 0
	for &r, i in p.records {
		m := &p.meta[i]
		u := &p.uses[i]
		if r.kind == .Checked {
			if m.block >= 0 { r.first = &p.records[m.block] }
			r.members_u16 = u16(min(m.members, 65535)) if m.members > 0 else 0
			r.req_end_u16 = u16(min(m.required_end, 65535)) if m.required_end > 0 else 0
			ff: Record_Fast_Flags
			is_xml_id := false
			if r.rule_set == 0 {
				r.leaf_kinds = rules.EVERY_KIND
				ff += {.Pure_String, .Pure_Number, .Pure_Scalar, .Pure_Array}
			} else {
				l := &p.leaves[r.rule_set - 1]
				r.leaf_kinds = l.kinds
				if .Has_Enum not_in l.flags {
					ff += {.Pure_Scalar}
					if l.min_length == 0 && l.max_length == max(u64) && l.pattern == nil && l.formats == {} && .Xsd_Calendar not_in l.flags {
						ff += {.Pure_String}
					}
					if !l.minimum.set && !l.maximum.set && !l.multiple_of.set && .Integer_Spelled not_in l.flags && .Xsd_Decimal not_in l.flags {
						ff += {.Pure_Number}
					}
					if l.min_items == 0 && l.max_items == max(u64) {
						ff += {.Pure_Array}
					}
				}
				if rules.leaf_id_role(l) != .None {
					is_xml_id = true
					ff -= {.Pure_String, .Pure_Number, .Pure_Scalar, .Pure_Array}
				}
			}
			if len(u.requires) > 0 {
				ff += {.Has_Deps}
			}
			if m.members == 0 && u.additional == 0 && u.pattern == 0 && u.keys == 0 && .Counted not_in r.flags && len(u.requires) == 0 && len(p.sql_checks) == 0 {
				if !has_xml_cms || len(p.cm_blocks) == 0 || p.cm_blocks[i] == 0 {
					ff += {.Trivial_Object}
				}
			}
			if .Inside not_in r.flags && .Pure_Array in ff {
				ff += {.Trivial_Array}
			}
			if len(p.attr_blocks) > 0 && p.attr_blocks[i] > 0 {
				ff += {.Has_Attrs}
			} else if u.factor != nil && u.factor.attrs > 0 {
				p.has_attrs = true
			}
			if has_xml_cms && u.factor != nil && u.factor.cm > 0 {
				p.has_cms = true
			}
			if is_xml_id {
				ff -= {.Trivial_Object, .Trivial_Array}
			}
			if len(p.xml_rec_info) > 0 {
				xri := p.xml_rec_info[i]
				if .Abstract in xri.flags { p.has_xml_abstract = true }
				if xri.nillable || .Abstract in xri.flags || .Any_Type in xri.flags {
					ff -= {.Pure_String, .Pure_Number, .Pure_Scalar, .Trivial_Object, .Trivial_Array}
				}
			}
			r.fast_flags = ff
		}
		solo[2 * i] = r
		solo[2 * i].word = NO_KEY
		solo[2 * i + 1] = Record{word = NO_KEY, meta = u32(i), kind = .End}
	}
	for &xt in p.xml_types {
		if .Abstract in xt.flags {
			p.has_xml_abstract = true
			break
		}
	}
	p.has_xml_rules = len(p.target_ns) > 0 || p.has_cms || len(p.attr_wildcards) > 0 || p.has_nillable || p.has_xml_ids || p.has_xml_abstract || len(p.xml_types) > 0 || len(p.xml_leaf_info) > 0
	memo, merr := make([]u8, 2 * len(p.records), p.allocator)
	if merr != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	defer delete(memo, p.allocator)
	for &r, i in p.records {
		if .Held not_in r.flags { continue }
		u := &p.uses[i]
		if u.verdict_rec == 0 && len(u.applies) == 1 && (u.applies[0].kind == .One || u.applies[0].kind == .Any) {
			u.obj_arm = unique_kind_arm(p, u.applies[0].extra.arms, .Object, memo)
			u.arr_arm = unique_kind_arm(p, u.applies[0].extra.arms, .Array, memo)
		}
	}
	p.root = &p.records[1]
}

@(private = "file")
name_bit :: #force_inline proc "contextless" (name: string) -> u64 #no_bounds_check {
	return u64(1) << ((u32(name[0]) * 31 + u32(name[len(name) - 1]) * 5 + u32(len(name))) & 63)
}

@(private)
member_hash64 :: #force_inline proc "contextless" (name: string, seed: u64 = 0) -> u64 #no_bounds_check {
	p, n := raw_data(name), len(name)
	h := (u64(0x9E3779B97F4A7C15) ~ seed) ~ u64(n)
	if n >= 8 {
		if n <= 16 {
			a := intrinsics.unaligned_load((^u64)(p))
			b := intrinsics.unaligned_load((^u64)(p[n - 8:]))
			h = (h ~ a) * 0xBF58476D1CE4E5B9
			h = (h ~ b) * 0x94D049BB133111EB
			return h
		}
		i := 0
		for ; i + 8 <= n; i += 8 {
			h = (h ~ intrinsics.unaligned_load((^u64)(p[i:]))) * 0xBF58476D1CE4E5B9
		}
		if i < n { h = (h ~ intrinsics.unaligned_load((^u64)(p[n - 8:]))) * 0x94D049BB133111EB }
		return h
	}
	if n >= 4 {
		a := u64(intrinsics.unaligned_load((^u32)(p)))
		b := u64(intrinsics.unaligned_load((^u32)(p[n - 4:])))
		h = (h ~ a ~ (b << 32)) * 0xBF58476D1CE4E5B9
		return h
	}
	tail := u64(0)
	for j in 0 ..< n {
		tail |= u64(p[j]) << (8 * uint(j))
	}
	h = (h ~ tail) * 0xBF58476D1CE4E5B9
	return h
}

@(private)
member_hash :: #force_inline proc "contextless" (name: string) -> u32 #no_bounds_check {
	h := member_hash64(name)
	return u32(h ~ (h >> 32))
}

@(private)
member_find :: #force_inline proc "contextless" (p: ^Plan, m: ^Meta, name: string) -> i32 #no_bounds_check {
	if m.slots_n == 0 { return -1 }
	if len(name) > 0 && (m.name_bits & name_bit(name)) == 0 { return -1 }
	mask := m.slots_n - 1
	table := p.slots[m.slots:]
	at := member_hash(name) & mask
	for {
		slot := table[at]
		if slot == 0 { return -1 }
		idx := i32(slot - 1)
		if p.meta[m.block + idx].name == name { return idx }
		at = (at + 1) & mask
	}
}
