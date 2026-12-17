package rules

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

Kind :: enum u8 { Null, Bool, Integer, Number, String, Bytes, Array, Object }
Kinds :: bit_set[Kind; u8]
EVERY_JSON_KIND :: Kinds{.Null, .Bool, .Integer, .Number, .String, .Array, .Object}
EVERY_KIND :: Kinds{.Null, .Bool, .Integer, .Number, .String, .Bytes, .Array, .Object}
Node_Index :: distinct i32
NONE :: Node_Index(-1)
Markup_Node :: enum u8 { Any, Attribute, Element, Text }

Scalar_Kind :: enum u8 {
	None,
	Int8,
	Int16,
	Int32,
	Int64,
	UInt8,
	UInt16,
	UInt32,
	UInt64,
	F16,
	F32,
	F64,
	Decimal,
	Date,
	Time,
	Timestamp,
}

// Compact optional physical/logical scalar type metadata preserved alongside validation rules.
Scalar_Type :: struct {
	kind:      Scalar_Kind,
	with_tz:   bool,
	precision: u8,
	scale:     u8,
}

Rules :: struct {
	minimum, maximum:                     string,
	multiple_of, pattern, format:         string,
	min_length, min_items, min_members:   u64,
	max_length, max_items, max_members:   Maybe(u64),
	unique:                               bool,
	assert_format, format_foreign:        bool,
	exclusive_minimum, exclusive_maximum: bool,
	read_only, write_only:                bool,
	markup:                               Markup_Node,
}

// XML ID/IDREF/IDREFS identity constraint role on a DTD attribute or XSD simple type/element/attribute.
Xml_Id_Role :: enum u8 {
	None,
	Id,
	Idref,
	Idrefs,
}

// XSD element/type flags needed at runtime for `xsi:type` derivation checks (`abstract`, `block`, `anyType`).
Xsd_Type_Flag :: enum u8 {
	Abstract,
	Block_Extension,
	Block_Restriction,
	Any_Type,
}
Xsd_Type_Flags :: bit_set[Xsd_Type_Flag; u8]

// `array` and `object` are raw indices into `Description.arrays` / `Description.objects`; `-1` means absent.
// `attributes` is a 1-based index (`1 + obj_idx`) into `Description.objects`; `0` means absent (zero-init safe).
Node :: struct {
	rules:                  Rules,
	any_of, all_of, one_of: []Node_Index,
	enum_of, examples:      []Value,
	const_of, default_of:   Maybe(Value),
	description, title:     string,
	content_encoding:       string,
	content_media_type:     string,
	cond:                   Conditional,
	not, ref, dynamic_ref:  Maybe(Node_Index),
	unevaluated_items:      Maybe(Node_Index),
	unevaluated_properties: Maybe(Node_Index),
	array, object:          i32,
	attributes:             i32,
	resource:               Node_Index,
	kinds:                  Kinds,
	spelled:                Ref_Spellings,
	integer_spelled:        bool,
	has_enum:               bool,
	deprecated:             bool,
	xsd_decimal:            bool,           // XSD decimal: reject scientific notation (`1e3`, `NaN`, `INF`)
	xsd_nillable:           bool,           // XSD element declaration permits `xsi:nil="true"`
	xml_id_role:            Xml_Id_Role,
	scalar:                 Scalar_Type,
	xsd_calendar:           bool,           // XSD date/dateTime/dateTimeStamp: check the calendar day beyond the lexical pattern
	xsd_type_flags:         Xsd_Type_Flags,
	xsd_builtin:            u8,             // `xsd.Builtin_Type` ID (`> 0` when node is an XSD built-in type; `0` otherwise)
}

// Error returned when mapping a `Description` to a tabular schema (Arrow, Parquet).
Schema_Map_Error :: enum u8 {
	None,
	Out_Of_Memory,
	Not_A_Table,
	Unsupported_Rule,
}

// Resolves a tabular `Description` (either an object row or an array of object rows) to its row `Object`.
@(require_results)
tabular_row_object :: proc "contextless" (d: ^Description) -> (row_idx: Node_Index, obj: ^Object, ok: bool) {
	if d == nil || d.root == NONE || int(d.root) >= len(d.nodes) {
		return NONE, nil, false
	}
	root_idx, _ := ref_end(d, d.root)
	if root_idx == NONE {
		return NONE, nil, false
	}
	row_idx = root_idx
	rn := &d.nodes[root_idx]
	if .Array in rn.kinds && rn.array >= 0 && int(rn.array) < len(d.arrays) {
		arr := &d.arrays[rn.array]
		if arr.items == NONE {
			return NONE, nil, false
		}
		row_idx, _ = ref_end(d, arr.items)
	}
	if row_idx == NONE || int(row_idx) >= len(d.nodes) {
		return NONE, nil, false
	}
	row_node := &d.nodes[row_idx]
	if row_node.object < 0 || int(row_node.object) >= len(d.objects) {
		return NONE, nil, false
	}
	return row_idx, &d.objects[row_node.object], true
}

// Returns the raw index into `Description.objects` for `n`'s XML attribute object block, if present.
@(require_results)
node_attributes :: #force_inline proc "contextless" (n: ^Node) -> (i32, bool) {
	if n == nil || n.attributes <= 0 { return -1, false }
	return n.attributes - 1, true
}

// Tracks how `$ref` / `$dynamicRef` / `$recursiveRef` were spelled on a node.
// `.Dynamic_Static` means `Node.dynamic_ref` carries a statically-resolved second reference
// alongside `Node.ref`, rather than a dynamically-scoped anchor lookup.
@(private)
Ref_Spelling :: enum u8 { Ref_Dynamic, Ref_Recursive, Dynamic_Recursive, Dynamic_Static }
Ref_Spellings :: bit_set[Ref_Spelling; u8]

@(require_results)
ref_keyword :: proc "contextless" (n: ^Node) -> string {
	if .Ref_Dynamic in n.spelled { return "$dynamicRef" }
	if .Ref_Recursive in n.spelled { return "$recursiveRef" }
	return "$ref"
}

@(require_results)
dynamic_keyword :: proc "contextless" (n: ^Node) -> string {
	return "$recursiveRef" if .Dynamic_Recursive in n.spelled else "$dynamicRef"
}

Conditional :: struct { test, then, other: Maybe(Node_Index) }

// Primary or unique column-tuple key constraint on an array of objects.
Key_Constraint :: struct {
	members: []string,
	primary: bool,
}

Array :: struct {
	prefix:             []Node_Index,
	keys:               []Key_Constraint,
	min_contains:       Maybe(u64),
	max_contains:       Maybe(u64),
	contains:           Maybe(Node_Index),
	items:              Node_Index,
	tuple:              bool,
	evaluates_contains: bool,
}

Object :: struct {
	members:      []Member,
	additional:   Node_Index,
	keys:         Node_Index,
	patterns:     []Pattern,
	dependents:   []Dependent,
	dependencies: bool,
}

Pattern :: struct { expression: string, node: Node_Index }
Dependent :: struct { name: string, required: []string, node: Maybe(Node_Index) }
Base :: struct { steps: []tape.Step, uri: string, owner: string, target: []tape.Step }
Anchor :: struct { name: string, resource, node: Node_Index }
Named_Root :: struct { name: string, node: Node_Index }

Json_Schema_Ext :: struct {
	schema_uri: string,
}

Sql_Cmp_Op :: enum u8 { Eq, Neq, Lt, Lte, Gt, Gte }

Sql_Check :: struct {
	lhs: string,
	rhs: string,
	op:  Sql_Cmp_Op,
}

// A foreign key declared by a SQL DDL table: local `columns` referencing
// `ref_columns` of `ref_table` (schema-qualified when the DDL spells it so).
// An empty `ref_columns` names the referenced table's primary key implicitly.
Sql_Foreign_Key :: struct {
	name:        string,
	columns:     []string,
	ref_table:   string,
	ref_columns: []string,
	match_full:  bool,
}

Sql_Table_Ext :: struct {
	schema_name: string,
	table_name:  string,
	checks:      []Sql_Check,
	// Canonical column names of the table's primary key (empty when none),
	// its non-primary UNIQUE column groups, and its foreign keys. These ride
	// along so schema comparison can report key changes a single row's
	// validity cannot show; strings live in `Description.texts`. The primary
	// key is not repeated in `unique_columns`. An empty `ref_columns` on a
	// foreign key means the referenced table's primary key could not be
	// resolved from the declaring file (a same-file table's key is filled in
	// at compile time); such a key is skipped by foreign-key checking.
	primary_key:       []string,
	unique_columns:    [][]string,
	foreign_keys:      []Sql_Foreign_Key,
	uncompiled_checks: int,
	table_count:       int,
}

Xml_Ns_Rule :: enum u8 {
	Any,   // `##any` (zero-value safe)
	Other, // `##other` (non-empty and != `target_namespace`)
	List,  // explicit allowed namespace URIs (`""` represents `##local`)
}

Xml_Process_Contents :: enum u8 {
	Skip,   // accept if namespace matches (zero-value safe, also DTD `ANY`)
	Lax,    // validate if a matching global declaration exists, else accept
	Strict, // require a matching global declaration and validate against it
}

Xml_Wildcard :: struct {
	ns_rule: Xml_Ns_Rule,
	process: Xml_Process_Contents,
	ns_list: []string,
}

Xml_Global_Decl :: struct {
	name: string,
	node: Node_Index,
}

Xml_Attr_Wildcard :: struct {
	object:   i32, // index into `Description.objects` for the attribute object
	wildcard: Xml_Wildcard,
}

// One symbol position in an ordered XML content model (Glushkov NFA or flat linear sequence).
Xml_Particle :: struct {
	name:        string,       // child element local name (empty when `is_any` is true)
	follow_mask: u64,          // Glushkov mode: bitmask of reachable next positions
	wildcard:    Xml_Wildcard, // Glushkov mode: namespace & processContents when `is_any` is true
	min_occ:     u32,          // Linear mode: minimum consecutive occurrences of this element
	max_occ:     u32,          // Linear mode: maximum consecutive occurrences (`max(u32)` = unbounded)
	prev_req:    i32,          // Linear mode: index of last required element before this slot (`-1` if none)
	is_any:      bool,         // Glushkov mode: true for `xs:any` wildcard position
}

// Ordered child-element content model for one `Description.objects` index.
// Uses a 64-state Glushkov NFA by default (`!linear`), or an O(N) linear sequence automaton (`linear == true`)
// for flat distinct-element sequences that exceed 64 NFA positions (e.g., wide XSDs or large bounded repeats).
Xml_Content_Model :: struct {
	object:      i32,            // index into `Description.objects`
	particles:   []Xml_Particle, // NFA positions (<= 64 when `!linear`) or flat sequence slots (`linear`)
	first_mask:  u64,            // Glushkov mode: valid first-child positions
	accept_mask: u64,            // Glushkov mode: valid last-child positions
	last_req:    i32,            // Linear mode: index of last required slot (`-1` if all optional)
	nullable:    bool,           // true if zero child elements satisfy the content model
	mixed:       bool,           // true if `#text` interleaving is allowed (ignored by element-order NFA)
	linear:      bool,           // true for O(N) flat distinct-element sequence mode
}

Xml_Deriv_Kind :: enum u8 {
	None,
	Extension,
	Restriction,
}

Xml_Type_Decl :: struct {
	name:         string,
	node:         Node_Index,
	base_idx:     i32,            // index into `Xml_Schema_Ext.types`, or `-1`
	bt_id:        u8,             // XSD built-in ID (`> 0`) for built-in entries, else 0
	base_builtin: u8,             // XSD built-in base ID (`> 0`) when base is built-in, else 0
	deriv:        Xml_Deriv_Kind,
	flags:        Xsd_Type_Flags,
}

Xml_Schema_Ext :: struct {
	target_namespace: string,
	root_element:     string,
	root_candidates:  int,
	content_models:   []Xml_Content_Model,
	attr_wildcards:   []Xml_Attr_Wildcard,
	global_elements:  []Xml_Global_Decl,
	global_attrs:     []Xml_Global_Decl,
	types:            []Xml_Type_Decl,
}

@(private, require_results)
xml_wildcard_equal :: proc "contextless" (a, b: Xml_Wildcard) -> bool {
	if a.ns_rule != b.ns_rule || a.process != b.process || len(a.ns_list) != len(b.ns_list) {
		return false
	}
	for s, i in a.ns_list {
		if s != b.ns_list[i] { return false }
	}
	return true
}

// Returns the ordered `Xml_Content_Model` attached to `Description.objects[obj_idx]`, if any.
@(require_results)
xml_content_model_for :: proc "contextless" (d: ^Description, obj_idx: i32) -> (cm: Xml_Content_Model, found: bool) {
	if d == nil || obj_idx < 0 { return {}, false }
	xext, is_xml := d.ext.(Xml_Schema_Ext)
	if !is_xml { return {}, false }
	for m in xext.content_models {
		if m.object == obj_idx { return m, true }
	}
	return {}, false
}

// Whether two `Xml_Content_Model`s define identical child-element ordering constraints (ignoring `object` index).
@(require_results)
xml_content_model_equal :: proc "contextless" (a, b: ^Xml_Content_Model) -> bool {
	if a.linear != b.linear || a.nullable != b.nullable || a.mixed != b.mixed || len(a.particles) != len(b.particles) {
		return false
	}
	if a.linear {
		if a.last_req != b.last_req { return false }
		for pa, i in a.particles {
			pb := b.particles[i]
			if pa.name != pb.name || pa.min_occ != pb.min_occ || pa.max_occ != pb.max_occ || pa.prev_req != pb.prev_req {
				return false
			}
		}
		return true
	}
	if a.first_mask != b.first_mask || a.accept_mask != b.accept_mask { return false }
	for pa, i in a.particles {
		pb := b.particles[i]
		if pa.is_any != pb.is_any || pa.name != pb.name || pa.follow_mask != pb.follow_mask {
			return false
		}
		if pa.is_any && !xml_wildcard_equal(pa.wildcard, pb.wildcard) {
			return false
		}
	}
	return true
}

// Optional typed dialect extension attached to a `Description`.
Dialect_Ext :: union {
	Json_Schema_Ext,
	Sql_Table_Ext,
	Xml_Schema_Ext,
}

Member :: struct {
	name:                    string,
	node:                    Node_Index,
	required, only_required: bool,
}

when size_of(int) == 8 {
	#assert(size_of(Scalar_Type) == 4)
	#assert(size_of(Rules) == 160)
	#assert(size_of(Node) == 464)
	#assert(size_of(Array) == 80)
	#assert(size_of(Member) == 24)
}

// Compiled schema IR. Owned strings live in `texts`, deep-cloned owned `Value` trees live in `owned_values`,
// and child slices are allocated with `allocator`.
Description :: struct {
	nodes:        [dynamic]Node,
	arrays:       [dynamic]Array,
	objects:      [dynamic]Object,
	texts:        [dynamic]string,
	anchors:      [dynamic]Anchor,
	names:        map[Node_Index]string,
	roots:        [dynamic]Named_Root,
	root:         Node_Index,
	uri:          string,
	bases:        [dynamic]Base,
	ext:          Dialect_Ext,
	owned_values: [dynamic]Value,
	allocator:    runtime.Allocator,
}

// Looks up a named root / component by name.
@(require_results)
find_root :: proc "contextless" (d: ^Description, name: string) -> (Node_Index, bool) {
	if d == nil { return NONE, false }
	for r in d.roots {
		if r.name == name { return r.node, true }
	}
	return NONE, false
}

// Rebinds every container allocator in `d` to `allocator`.
description_set_allocator :: proc(d: ^Description, allocator: runtime.Allocator) {
	d.nodes.allocator = allocator
	d.arrays.allocator = allocator
	d.objects.allocator = allocator
	d.texts.allocator = allocator
	d.anchors.allocator = allocator
	d.names.allocator = allocator
	d.roots.allocator = allocator
	d.bases.allocator = allocator
	d.owned_values.allocator = allocator
	d.allocator = allocator
}

// Initializes an empty `Description` bound to `allocator` with `root = NONE`.
@(require_results)
description_init :: proc(allocator := context.allocator) -> (d: Description) {
	d.root = NONE
	description_set_allocator(&d, allocator)
	return d
}

// Clones `s` using `d.allocator` and appends it to `d.texts` so `description_destroy` frees it.
@(private, require_results)
keep_text :: proc(d: ^Description, s: string) -> (out: string, err: runtime.Allocator_Error) {
	if len(s) == 0 {
		return "", nil
	}
	cp, cerr := strings.clone(s, d.allocator)
	if cerr != nil || len(cp) != len(s) || raw_data(cp) == nil {
		delete(cp, d.allocator)
		return "", cerr if cerr != nil else .Out_Of_Memory
	}
	if _, aerr := append(&d.texts, cp); aerr != nil {
		delete(cp, d.allocator)
		return "", aerr
	}
	return cp, nil
}

// Frees owned slice fields on `n` using `allocator` and resets them to `nil`.
node_destroy_slices :: proc(n: ^Node, allocator: runtime.Allocator) {
	if raw_data(n.any_of) != nil { delete(n.any_of, allocator) }
	if raw_data(n.enum_of) != nil { delete(n.enum_of, allocator) }
	if raw_data(n.examples) != nil { delete(n.examples, allocator) }
	if raw_data(n.all_of) != nil { delete(n.all_of, allocator) }
	if raw_data(n.one_of) != nil { delete(n.one_of, allocator) }
	n.any_of, n.enum_of, n.examples, n.all_of, n.one_of = nil, nil, nil, nil, nil
}

description_destroy :: proc(d: ^Description) {
	if d == nil { return }
	a := d.allocator
	for &n in d.nodes {
		node_destroy_slices(&n, a)
	}
	for &arr in d.arrays {
		if raw_data(arr.prefix) != nil { delete(arr.prefix, a) }
		if raw_data(arr.keys) != nil {
			for k in arr.keys { if raw_data(k.members) != nil { delete(k.members, a) } }
			delete(arr.keys, a)
		}
	}
	for &o in d.objects {
		if raw_data(o.members) != nil { delete(o.members, a) }
		if raw_data(o.patterns) != nil { delete(o.patterns, a) }
		if raw_data(o.dependents) != nil {
			for x in o.dependents { if raw_data(x.required) != nil { delete(x.required, a) } }
			delete(o.dependents, a)
		}
	}
	for t in d.texts { if raw_data(t) != nil { delete(t, a) } }
	for x in d.bases {
		if raw_data(x.steps) != nil { delete(x.steps, a) }
		if raw_data(x.target) != nil { delete(x.target, a) }
	}
	for &v in d.owned_values { value_destroy(&v, a) }
	#partial switch ext in d.ext {
	case Sql_Table_Ext:
		if raw_data(ext.checks) != nil { delete(ext.checks, a) }
		if raw_data(ext.primary_key) != nil { delete(ext.primary_key, a) }
		if raw_data(ext.unique_columns) != nil {
			for grp in ext.unique_columns { if raw_data(grp) != nil { delete(grp, a) } }
			delete(ext.unique_columns, a)
		}
		if raw_data(ext.foreign_keys) != nil {
			for fk in ext.foreign_keys {
				if raw_data(fk.columns) != nil { delete(fk.columns, a) }
				if raw_data(fk.ref_columns) != nil { delete(fk.ref_columns, a) }
			}
			delete(ext.foreign_keys, a)
		}
	case Xml_Schema_Ext:
		for cm in ext.content_models {
			for pt in cm.particles {
				if raw_data(pt.wildcard.ns_list) != nil { delete(pt.wildcard.ns_list, a) }
			}
			if raw_data(cm.particles) != nil { delete(cm.particles, a) }
		}
		if raw_data(ext.content_models) != nil { delete(ext.content_models, a) }
		for aw in ext.attr_wildcards {
			if raw_data(aw.wildcard.ns_list) != nil { delete(aw.wildcard.ns_list, a) }
		}
		if raw_data(ext.attr_wildcards) != nil { delete(ext.attr_wildcards, a) }
		if raw_data(ext.global_elements) != nil { delete(ext.global_elements, a) }
		if raw_data(ext.global_attrs) != nil { delete(ext.global_attrs, a) }
		if raw_data(ext.types) != nil { delete(ext.types, a) }
	}
	if cap(d.owned_values) > 0 { delete(d.owned_values) }
	if cap(d.bases) > 0 { delete(d.bases) }
	if cap(d.roots) > 0 { delete(d.roots) }
	if cap(d.nodes) > 0 { delete(d.nodes) }
	if cap(d.arrays) > 0 { delete(d.arrays) }
	if cap(d.objects) > 0 { delete(d.objects) }
	if cap(d.texts) > 0 { delete(d.texts) }
	if cap(d.anchors) > 0 { delete(d.anchors) }
	delete(d.names)
	d^ = {}
}
