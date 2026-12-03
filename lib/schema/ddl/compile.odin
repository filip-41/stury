// Compiles SQL `CREATE TABLE` DDL into a `stury:lib/schema/rules.Description`, keeping table metadata
// (primary key, unique column groups, foreign keys, uncompiled cross-column checks).
// Zero `core:os`, zero `core:mem/virtual`, zero `context.temp_allocator`, WASM-clean, OOM-safe.
package ddl

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/schema/rules"

Compile_Options :: struct {
	table_name:       string,
	as_array:         bool,
	strict_columns:   Maybe(bool),
	default_optional: Maybe(bool),
	assert_format:    Maybe(bool),
	strict_checks:    bool,
}

Table_Meta :: struct {
	schema_name:       string,
	table_name:        string,
	primary_key:       []string,
	unique_columns:    [][]string,
	foreign_keys:      []Foreign_Key,
	uncompiled_checks: int,
	arena:             mem.Dynamic_Arena, // holds the strings and lists above
}

// Compiles the table `opts.table_name` names, or the first, into the description of its rows. With `meta`, it also
// gives the table's keys and foreign keys, which `table_meta_destroy` frees.
@(require_results)
compile_description :: proc(
	src: []u8,
	opts := Compile_Options{},
	allocator := context.allocator,
	meta: ^Table_Meta = nil,
) -> (
	desc: rules.Description,
	err: Error,
) {
	parsed: Parsed
	perr := parse_ddl(&parsed, src, allocator)
	if perr.kind != .None {
		return {}, perr
	}
	defer parsed_destroy(&parsed)

	tbl, terr := select_table(&parsed, opts.table_name, allocator)
	if terr.kind != .None {
		return {}, terr
	}
	if meta == nil {
		return compile_table_description(&parsed, tbl, opts, nil, {}, allocator)
	}
	meta^ = {}
	mem.dynamic_arena_init(&meta.arena, allocator, allocator)
	desc, err = compile_table_description(&parsed, tbl, opts, meta, mem.dynamic_arena_allocator(&meta.arena), allocator)
	if err.kind != .None {
		table_meta_destroy(meta)
	}
	return
}

table_meta_destroy :: proc(m: ^Table_Meta) {
	if m == nil { return }
	mem.dynamic_arena_destroy(&m.arena)
	m^ = {}
}

// ============================================================================
// Table selection, compiler helpers, and metadata extraction
// ============================================================================

@(private = "file")
select_table :: proc(parsed: ^Parsed, want: string, err_alloc: runtime.Allocator) -> (^Table_Def, Error) {
	if len(parsed.tables) == 0 {
		return nil, make_error(.No_Table, "no CREATE TABLE statement found in SQL DDL", err_alloc)
	}
	if want == "" {
		return &parsed.tables[0], {}
	}
	dot := strings.index_byte(want, '.')
	want_schema := want[:dot] if dot >= 0 else ""
	want_name := want[dot + 1:] if dot >= 0 else want
	for &t in parsed.tables {
		if ascii_eq_fold(t.name, want_name) && (want_schema == "" || ascii_eq_fold(t.schema_name, want_schema)) {
			return &t, {}
		}
	}
	return nil, make_error(.No_Table, "requested table not found in SQL DDL", err_alloc, table = want)
}

@(private)
Compiler :: struct {
	parsed:           ^Parsed,
	tbl:              ^Table_Def,
	d:                ^rules.Description,
	opts:             Compile_Options,
	strict_columns:   bool,
	default_optional: bool,
	assert_format:    bool,
	col_not_null:     []bool,
	col_non_null_k:   []rules.Kinds,
	allocator:        runtime.Allocator,
	scratch:          runtime.Allocator,
	uncompiled:       int,
	err:              Error,
	oom:              bool,
}

@(private)
c_failed :: proc "contextless" (c: ^Compiler) -> bool {
	return c.oom || c.err.kind != .None
}

@(private)
c_push :: proc(c: ^Compiler, arr: ^[dynamic]$T, vals: ..T) -> bool {
	if _, err := append(arr, ..vals); err != nil {
		c.oom = true
		return false
	}
	return true
}

@(private)
c_keep :: proc(c: ^Compiler, s: string) -> string {
	if c.oom || s == "" {
		return ""
	}
	cp, err := strings.clone(s, c.allocator)
	if err != nil {
		c.oom = true
		return ""
	}
	if !c_push(c, &c.d.texts, cp) {
		delete(cp, c.allocator)
		return ""
	}
	return cp
}

@(private = "file")
destroy_node_slices :: proc(n: ^rules.Node, a: runtime.Allocator) {
	delete(n.any_of, a)
	delete(n.enum_of, a)
	delete(n.examples, a)
	delete(n.all_of, a)
	delete(n.one_of, a)
	n.any_of, n.enum_of, n.examples, n.all_of, n.one_of = nil, nil, nil, nil, nil
}

@(private)
c_add_node :: proc(c: ^Compiler, n: rules.Node) -> rules.Node_Index {
	n := n
	if c.oom || !c_push(c, &c.d.nodes, n) {
		destroy_node_slices(&n, c.allocator)
		return rules.NONE
	}
	return rules.Node_Index(len(c.d.nodes) - 1)
}

@(private)
c_scalar :: proc(c: ^Compiler, n: rules.Node) -> rules.Node_Index {
	n := n
	n.array = -1
	n.object = -1
	return c_add_node(c, n)
}

@(private)
c_not :: proc(c: ^Compiler, inner: rules.Node_Index, kinds: rules.Kinds = rules.EVERY_KIND) -> rules.Node_Index {
	return c_scalar(c, rules.Node{kinds = kinds, not = inner})
}

@(private)
c_maybe_not :: proc(c: ^Compiler, inner: rules.Node_Index, negated: bool) -> (rules.Node_Index, bool, Null_Eval) {
	if c.oom || !negated {
		return inner, !c.oom, .Unknown
	}
	return c_not(c, inner), !c.oom, .Unknown
}

@(private)
c_add_object :: proc(c: ^Compiler, o: rules.Object) -> i32 {
	if c.oom || !c_push(c, &c.d.objects, o) {
		delete(o.members, c.allocator)
		delete(o.patterns, c.allocator)
		for x in o.dependents {
			delete(x.required, c.allocator)
		}
		delete(o.dependents, c.allocator)
		return -1
	}
	return i32(len(c.d.objects) - 1)
}

@(private = "file")
c_add_array :: proc(c: ^Compiler, a: rules.Array) -> i32 {
	if c.oom || !c_push(c, &c.d.arrays, a) {
		delete(a.prefix, c.allocator)
		for k in a.keys {
			delete(k.members, c.allocator)
		}
		delete(a.keys, c.allocator)
		return -1
	}
	return i32(len(c.d.arrays) - 1)
}

@(private)
c_find_col :: proc(c: ^Compiler, name: string) -> int {
	return column_index(c.tbl, name)
}


@(private)
flatten_and :: proc(c: ^Compiler, root: Expr_Index, work, out: ^[dynamic]Expr_Index) {
	clear(work)
	clear(out)
	_ = c_push(c, work, root)
	for len(work) > 0 && !c.oom {
		idx := pop(work)
		if idx == NO_EXPR {
			continue
		}
		e := c.parsed.exprs[idx]
		if e.kind == .And {
			_ = c_push(c, work, e.rhs, e.lhs)
		} else {
			_ = c_push(c, out, idx)
		}
	}
}

@(private = "file")
compile_table_description :: proc(
	parsed: ^Parsed,
	tbl: ^Table_Def,
	opts: Compile_Options,
	meta: ^Table_Meta,
	meta_alloc: runtime.Allocator,
	allocator: runtime.Allocator,
) -> (rules.Description, Error) {
	d := rules.Description {
		allocator = allocator,
		root      = rules.NONE,
	}
	d.nodes.allocator = allocator
	d.arrays.allocator = allocator
	d.objects.allocator = allocator
	d.texts.allocator = allocator
	d.anchors.allocator = allocator
	d.roots.allocator = allocator
	d.bases.allocator = allocator
	d.owned_values.allocator = allocator

	ok := false
	members: []rules.Member
	members_owned := false
	defer if !ok {
		if members_owned {
			delete(members, allocator)
		}
		rules.description_destroy(&d)
	}

	oom_err :: proc(a: runtime.Allocator) -> Error {
		return make_error(.No_Memory, "out of memory", a)
	}

	nm, nm_err := make(map[rules.Node_Index]string, 4, allocator)
	if nm_err != nil {
		return {}, oom_err(allocator)
	}
	d.names = nm
	// A column takes a node and its name a text, and the row and the array of rows a node each.
	if reserve(&d.nodes, len(tbl.columns) + 2) != nil || reserve(&d.texts, len(tbl.columns)) != nil {
		return {}, oom_err(allocator)
	}

	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)

	col_nn, e1 := make([]bool, len(tbl.columns), scratch)
	col_kinds, e2 := make([]rules.Kinds, len(tbl.columns), scratch)
	col_extras, e3 := make([][dynamic]rules.Node_Index, len(tbl.columns), scratch)
	col_node_ids, e4 := make([]rules.Node_Index, len(tbl.columns), scratch)
	mem_err: runtime.Allocator_Error
	members, mem_err = make([]rules.Member, len(tbl.columns), allocator)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || mem_err != nil {
		delete(members, allocator)
		return {}, oom_err(allocator)
	}
	members_owned = true
	for i in 0 ..< len(tbl.columns) {
		col_extras[i].allocator = scratch
	}

	c := Compiler {
		parsed           = parsed,
		tbl              = tbl,
		d                = &d,
		opts             = opts,
		strict_columns   = opts.strict_columns.? or_else true,
		default_optional = opts.default_optional.? or_else true,
		assert_format    = opts.assert_format.? or_else true,
		col_not_null     = col_nn,
		col_non_null_k   = col_kinds,
		allocator        = allocator,
		scratch          = scratch,
	}

	for col, i in tbl.columns {
		c.col_not_null[i] = col.not_null || col.primary_key
	}
	for pk_col in tbl.primary_key {
		if idx := c_find_col(&c, pk_col); idx >= 0 {
			c.col_not_null[idx] = true
		}
	}

	for &col, i in tbl.columns {
		node_idx := build_column_node(&c, i, &col)
		if c_failed(&c) {
			return {}, c_final_error(&c)
		}
		col_node_ids[i] = node_idx
		c.col_non_null_k[i] = d.nodes[node_idx].kinds - {.Null}

		for chk in col.checks {
			apply_column_check(&c, i, node_idx, chk, &col_extras[i])
			if c_failed(&c) {
				return {}, c_final_error(&c)
			}
		}

		members[i] = {name = c_keep(&c, col.name), node = node_idx}
		if c.oom {
			return {}, oom_err(allocator)
		}
	}

	row_all_of := make([dynamic]rules.Node_Index, scratch)
	tbl_work := make([dynamic]Expr_Index, scratch)
	tbl_conjuncts := make([dynamic]Expr_Index, scratch)
	for chk in tbl.checks {
		flatten_and(&c, chk, &tbl_work, &tbl_conjuncts)
		for conj in tbl_conjuncts {
			if c_failed(&c) {
				break
			}
			if target_col, is_single := check_single_column(&c, conj); is_single {
				apply_column_check(&c, target_col, col_node_ids[target_col], conj, &col_extras[target_col])
			} else if obj_chk, compiled, _ := compile_bool_expr(&c, conj, -1, {}); compiled && obj_chk != rules.NONE {
				_ = c_push(&c, &row_all_of, obj_chk)
			}
		}
		if c_failed(&c) {
			return {}, c_final_error(&c)
		}
	}

	// A table check may make a column not null, so `required` waits for every check.
	for &m, i in members {
		m.required = c.col_not_null[i] && !(c.default_optional && tbl.columns[i].has_default)
	}
	for i in 0 ..< len(tbl.columns) {
		if len(col_extras[i]) == 0 {
			continue
		}
		n := &d.nodes[col_node_ids[i]]
		if len(col_extras[i]) == 1 && can_inline_single_all_of(n, &d.nodes[col_extras[i][0]]) {
			inline_into(n, &d.nodes[col_extras[i][0]], allocator, &c.oom)
		} else if sl, serr := slice.clone(col_extras[i][:], allocator); serr != nil {
			c.oom = true
		} else {
			n.all_of = sl
		}
		if c.oom {
			return {}, oom_err(allocator)
		}
	}

	add_node := c_scalar(&c, rules.Node{kinds = {}}) if c.strict_columns else rules.NONE
	members_owned = false
	obj_idx := c_add_object(&c, rules.Object{members = members, additional = add_node, keys = rules.NONE})
	if c.oom {
		return {}, oom_err(allocator)
	}

	row_node := rules.Node{kinds = {.Object}, array = -1, object = obj_idx, title = c_keep(&c, tbl.name)}
	if len(row_all_of) > 0 {
		if sl, serr := slice.clone(row_all_of[:], allocator); serr != nil {
			c.oom = true
		} else {
			row_node.all_of = sl
		}
	}
	row_idx := c_add_node(&c, row_node)
	if !c.oom {
		if _, merr := map_insert(&d.names, row_idx, row_node.title); merr != nil {
			c.oom = true
		}
		d.ext = rules.Sql_Table_Ext{
			schema_name = c_keep(&c, tbl.schema_name),
			table_name  = row_node.title,
		}
	}
	if c.oom {
		return {}, oom_err(allocator)
	}

	if opts.as_array {
		keys_dyn := make([dynamic]rules.Key_Constraint, scratch)
		add_key :: proc(c: ^Compiler, out: ^[dynamic]rules.Key_Constraint, cols: []string, primary: bool) {
			if c.oom || len(cols) == 0 { return }
			if _, err := append(out, rules.Key_Constraint{members = cols, primary = primary}); err != nil {
				delete(cols, c.allocator)
				c.oom = true
			}
		}
		for col, i in tbl.columns {
			if col.primary_key || col.unique {
				cols, cerr := make([]string, 1, allocator)
				if cerr != nil {
					c.oom = true
					break
				}
				cols[0] = members[i].name
				add_key(&c, &keys_dyn, cols, col.primary_key)
			}
		}
		for u in tbl.uniques {
			if c.oom || len(u.columns) == 0 { continue }
			all_valid := true
			for name in u.columns {
				if c_find_col(&c, name) < 0 {
					all_valid = false
					break
				}
			}
			if !all_valid { continue }
			cols, cerr := make([]string, len(u.columns), allocator)
			if cerr != nil {
				c.oom = true
				break
			}
			for name, k in u.columns {
				cols[k] = members[c_find_col(&c, name)].name
			}
			add_key(&c, &keys_dyn, cols, u.primary)
		}
		keys_slice: []rules.Key_Constraint
		if !c.oom && len(keys_dyn) > 0 {
			ks, kerr := slice.clone(keys_dyn[:], allocator)
			if kerr != nil {
				c.oom = true
			} else {
				keys_slice = ks
			}
		}
		if c.oom {
			for k in keys_dyn {
				delete(k.members, allocator)
			}
			delete(keys_slice, allocator)
			return {}, oom_err(allocator)
		}
		arr_idx := c_add_array(&c, rules.Array{items = row_idx, keys = keys_slice})
		d.root = c_add_node(&c, rules.Node{kinds = {.Array}, array = arr_idx, object = -1})
		if c.oom {
			return {}, oom_err(allocator)
		}
	} else {
		d.root = row_idx
	}

	if meta != nil && !populate_meta(&c, meta, meta_alloc) {
		return {}, oom_err(allocator)
	}

	ok = true
	return d, {}
}

@(private = "file")
c_final_error :: proc(c: ^Compiler) -> Error {
	if c.err.kind != .None {
		return c.err
	}
	return make_error(.No_Memory, "out of memory", c.allocator)
}

@(private = "file")
clone_s :: proc(s: string, a: runtime.Allocator) -> (string, bool) {
	if s == "" {
		return "", true
	}
	cp, err := strings.clone(s, a)
	return cp, err == nil
}

@(private = "file")
clone_ss :: proc(xs: []string, a: runtime.Allocator) -> ([]string, bool) {
	if len(xs) == 0 {
		return nil, true
	}
	out, err := make([]string, len(xs), a)
	if err != nil {
		return nil, false
	}
	for s, i in xs {
		cp, ok := clone_s(s, a)
		if !ok {
			return nil, false
		}
		out[i] = cp
	}
	return out, true
}

@(private = "file")
clone_fk :: proc(fk: Foreign_Key, a: runtime.Allocator) -> (out: Foreign_Key, ok: bool) {
	ok1, ok2, ok3, ok4: bool
	out.name, ok1 = clone_s(fk.name, a)
	out.ref_table, ok2 = clone_s(fk.ref_table, a)
	out.columns, ok3 = clone_ss(fk.columns, a)
	out.ref_columns, ok4 = clone_ss(fk.ref_columns, a)
	return out, ok1 && ok2 && ok3 && ok4
}

@(private = "file")
populate_meta :: proc(c: ^Compiler, meta: ^Table_Meta, a: runtime.Allocator) -> bool {
	ok1, ok2: bool
	meta.schema_name, ok1 = clone_s(c.tbl.schema_name, a)
	meta.table_name, ok2 = clone_s(c.tbl.name, a)
	if !ok1 || !ok2 {
		return false
	}
	meta.uncompiled_checks = c.uncompiled

	if len(c.tbl.primary_key) > 0 {
		pk, ok := clone_ss(c.tbl.primary_key, a)
		if !ok {
			return false
		}
		meta.primary_key = pk
	} else {
		pk_list := make([dynamic]string, a)
		for col in c.tbl.columns {
			if col.primary_key {
				cp, ok := clone_s(col.name, a)
				if !ok {
					return false
				}
				if _, err := append(&pk_list, cp); err != nil {
					return false
				}
			}
		}
		meta.primary_key = pk_list[:]
	}

	ug := make([dynamic][]string, a)
	for col in c.tbl.columns {
		if col.primary_key || col.unique {
			one, ok := clone_ss({col.name}, a)
			if !ok {
				return false
			}
			if _, err := append(&ug, one); err != nil {
				return false
			}
		}
	}
	for u in c.tbl.uniques {
		grp, ok := clone_ss(u.columns, a)
		if !ok {
			return false
		}
		if _, err := append(&ug, grp); err != nil {
			return false
		}
	}
	meta.unique_columns = ug[:]

	fks := make([dynamic]Foreign_Key, a)
	for col in c.tbl.columns {
		if fk, has := col.references.?; has {
			cp, ok := clone_fk(fk, a)
			if !ok {
				return false
			}
			if _, err := append(&fks, cp); err != nil {
				return false
			}
		}
	}
	for fk in c.tbl.foreign_keys {
		cp, ok := clone_fk(fk, a)
		if !ok {
			return false
		}
		if _, err := append(&fks, cp); err != nil {
			return false
		}
	}
	meta.foreign_keys = fks[:]
	return true
}

// ============================================================================
// SQL column type -> rules.Node compilation
// ============================================================================

@(private = "file")
build_column_node :: proc(c: ^Compiler, col_idx: int, col: ^Column_Def) -> rules.Node_Index {
	not_null := c.col_not_null[col_idx]
	elem := build_scalar_type_node(c, col.type, not_null && !col.type.is_array)
	if c.oom {
		destroy_node_slices(&elem, c.allocator)
		return rules.NONE
	}

	n := elem
	if col.type.is_array {
		elem_idx := c_add_node(c, elem)
		arr_idx := c_add_array(c, rules.Array{items = elem_idx})
		n = {kinds = {.Array} if not_null else {.Array, .Null}, array = arr_idx, object = -1}
	}
	if col.has_default_lit {
		if val, vok := literal_to_value(c, col.default_lit); vok && value_matches_kinds(val, n.kinds) {
			n.default_of = val
		}
	}
	return c_add_node(c, n)
}

// A time or timestamp without a zone as exports spell it: RFC 3339 with or without the offset, a space for `T`, or a
// date alone, which the database reads as midnight.
@(private = "file")
LOCAL_TIMESTAMP :: `^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])([Tt ]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?)?([Zz]|[+-]([01][0-9]|2[0-3])(:?[0-5][0-9])?)?$`

@(private = "file")
LOCAL_TIME :: `^([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?([Zz]|[+-]([01][0-9]|2[0-3])(:?[0-5][0-9])?)?$`

@(private = "file")
Int_Bounds :: struct { smin, smax, umax: string, skind, ukind: rules.Scalar_Kind }

@(private = "file", rodata)
INT_BOUNDS := #partial [Sql_Type_Kind]Int_Bounds {
	.TinyInt     = {"-128", "127", "255", .Int8, .UInt8},
	.SmallInt    = {"-32768", "32767", "65535", .Int16, .UInt16},
	.SmallSerial = {"-32768", "32767", "65535", .Int16, .UInt16},
	.MediumInt   = {"-8388608", "8388607", "16777215", .Int32, .UInt32},
	.Int         = {"-2147483648", "2147483647", "4294967295", .Int32, .UInt32},
	.Serial      = {"-2147483648", "2147483647", "4294967295", .Int32, .UInt32},
	.BigInt      = {"-9223372036854775808", "9223372036854775807", "18446744073709551615", .Int64, .UInt64},
	.BigSerial   = {"-9223372036854775808", "9223372036854775807", "18446744073709551615", .Int64, .UInt64},
}

@(private = "file")
build_scalar_type_node :: proc(c: ^Compiler, t: Sql_Type, not_null: bool) -> (n: rules.Node) {
	n = {array = -1, object = -1}

	switch t.kind {
	case .TinyInt, .SmallInt, .SmallSerial, .MediumInt, .Int, .Serial, .BigInt, .BigSerial:
		n.kinds = {.Integer}
		b := INT_BOUNDS[t.kind]
		n.rules.minimum = "0" if t.unsigned else b.smin
		n.rules.maximum = b.umax if t.unsigned else b.smax
		n.scalar = {kind = b.ukind if t.unsigned else b.skind}
	case .Float, .Double:
		n.kinds = {.Number}
		n.scalar = {kind = .F32 if t.kind == .Float else .F64}
		if t.unsigned {
			n.rules.minimum = "0"
		}
	case .Numeric:
		build_numeric_type(c, t, &n)
	case .Bool:
		n.kinds = {.Bool}
	case .Text, .Varchar, .Char:
		n.kinds = {.String}
		if t.has_len && (t.kind != .Text || t.len > 0) {
			n.rules.max_length = t.len
		}
	case .Uuid, .Date, .Time, .Timestamp:
		n.kinds = {.String}
		n.rules.assert_format = c.assert_format
		#partial switch t.kind {
		case .Uuid: n.rules.format = "uuid"
		case .Date:
			n.rules.format = "date"
			n.scalar = {kind = .Date}
		case .Time:
			n.scalar = {kind = .Time, with_tz = t.zoned}
			if t.zoned {
				n.rules.format = "time"
			} else if c.assert_format {
				n.rules.pattern = LOCAL_TIME
			}
		case .Timestamp:
			n.scalar = {kind = .Timestamp, with_tz = t.zoned}
			if t.zoned {
				n.rules.format = "date-time"
			} else if c.assert_format {
				n.rules.pattern = LOCAL_TIMESTAMP
			}
		}
	case .Bytes:
		n.kinds = {.Bytes, .String}
		n.content_encoding = "base64"
	case .Enum:
		n.kinds = {.String}
		build_string_enum(c, t.enum_values, not_null, &n)
	case .Named:
		if vals, found := find_enum(c.parsed, t.named_schema, t.named); found {
			n.kinds = {.String}
			build_string_enum(c, vals, not_null, &n)
		} else {
			n.kinds = rules.EVERY_KIND - {.Null}
		}
	case .Json, .Unknown:
		n.kinds = rules.EVERY_KIND - {.Null}
	}

	if !not_null {
		n.kinds += {.Null}
	}
	return
}

@(private = "file")
build_numeric_type :: proc(c: ^Compiler, t: Sql_Type, n: ^rules.Node) {
	n.kinds = {.Number}
	n.scalar = {
		kind      = .Decimal,
		precision = u8(t.len) if (t.has_len && t.len <= 255) else 0,
		scale     = u8(t.scale) if (t.has_scale && t.scale <= 255) else 0,
	}
	if t.unsigned {
		n.rules.minimum = "0"
	}
	if !t.has_len || t.len == 0 || t.len > 38 {
		return
	}
	scale_u := t.scale if t.has_scale else 0
	if scale_u > t.len {
		return
	}
	p, s := int(t.len), int(scale_u)
	int_digits := p - s

	// Build `max_buf`: `999...` (if s == 0) or `999.999` (or `0.999` if p == s).
	buf: [65]u8 = ---
	buf[0] = '-'
	pos := 1
	if s == 0 {
		n.kinds = {.Integer}
		for _ in 0 ..< p {
			buf[pos] = '9'
			pos += 1
		}
	} else {
		if int_digits == 0 {
			buf[pos] = '0'
			pos += 1
		} else {
			for _ in 0 ..< int_digits {
				buf[pos] = '9'
				pos += 1
			}
		}
		buf[pos] = '.'
		pos += 1
		for _ in 0 ..< s {
			buf[pos] = '9'
			pos += 1
		}
		step: [64]u8 = ---
		step[0], step[1] = '0', '.'
		for i in 0 ..< s - 1 {
			step[2 + i] = '0'
		}
		step[2 + s - 1] = '1'
		n.rules.multiple_of = c_keep(c, string(step[:2 + s]))
	}
	n.rules.maximum = c_keep(c, string(buf[1:pos]))
	if !t.unsigned {
		n.rules.minimum = c_keep(c, string(buf[:pos]))
	}
}

@(private = "file")
build_string_enum :: proc(c: ^Compiler, vals: []string, not_null: bool, n: ^rules.Node) {
	extra := 0 if not_null else 1
	out, err := make([]rules.Value, len(vals) + extra, c.allocator)
	if err != nil {
		c.oom = true
		return
	}
	for v, i in vals {
		out[i] = rules.Value(c_keep(c, v))
		if c.oom {
			delete(out, c.allocator)
			return
		}
	}
	if !not_null {
		out[len(vals)] = rules.Null{}
	}
	n.enum_of = out
	n.has_enum = true
}

@(private)
literal_to_value :: proc(c: ^Compiler, lit: Literal) -> (rules.Value, bool) {
	switch lit.kind {
	case .Null:    return rules.Null{}, true
	case .Bool:    return lit.bool_val, true
	case .Integer: return lit.int_val, true
	case .Decimal:
		txt := c_keep(c, lit.text)
		return rules.Number_Text{text = txt}, !c.oom
	case .String:
		txt := c_keep(c, lit.text)
		return txt, !c.oom
	}
	return nil, false
}

@(private = "file")
value_matches_kinds :: proc "contextless" (v: rules.Value, kinds: rules.Kinds) -> bool {
	#partial switch x in v {
	case rules.Null:   return .Null in kinds
	case bool:         return .Bool in kinds
	case i64, u64:     return .Integer in kinds || .Number in kinds
	case f64:          return .Number in kinds
	case string:       return .String in kinds
	case rules.Number_Text:
		if .Number in kinds {
			return true
		}
		if .Integer in kinds && rules.valid_decimal_text(x.text) {
			d := rules.decimal_of(x.text)
			return d.head == "" || (d.wide == "" && d.point >= i128(len(d.head) + len(d.tail)))
		}
	}
	return false
}

@(private)
expr_matches_col :: proc "contextless" (c: ^Compiler, e: Expr, col_name: string) -> bool {
	return (e.table_qual == "" || ascii_eq_fold(e.table_qual, c.tbl.name)) && ascii_eq_fold(e.ident, col_name)
}

