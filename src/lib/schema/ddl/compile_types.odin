// SQL column type -> `rules.Node` compilation, literal conversion, and `Table_Meta` extraction.
package ddl

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/schema/rules"

@(private = "file")
clone_s :: proc(s: string, a: runtime.Allocator) -> (string, bool) {
	if s == "" {
		return "", true
	}
	cp, err := strings.clone(s, a)
	return cp, err == nil && len(cp) == len(s)
}

@(private = "file")
clone_ss :: proc(xs: []string, a: runtime.Allocator) -> ([]string, bool) {
	if len(xs) == 0 {
		return nil, true
	}
	out, err := make([]string, len(xs), a)
	if err != nil || len(out) < len(xs) {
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
	out.match_full = fk.match_full
	return out, ok1 && ok2 && ok3 && ok4
}

// The primary-key columns of the table `ref` names in this DDL file, when
// that table is declared here (an empty ref schema, or a table declared
// without one, matches any spelling). The slice is allocated with `a`
// (borrowed names); nil when the referenced table or its key is unknown here.
@(private)
ref_pk_columns :: proc(parsed: ^Parsed, ref: string, a: runtime.Allocator) -> []string {
	rs, rt := fk_ref_parts(ref)
	best, loose: ^Table_Def
	for &t in parsed.tables {
		if !ascii_eq_fold(t.name, rt) { continue }
		if rs == "" || ascii_eq_fold(t.schema_name, rs) {
			best = &t
			break
		}
		if t.schema_name == "" && loose == nil { loose = &t }
	}
	tbl := best if best != nil else loose
	if tbl == nil { return nil }
	if len(tbl.primary_key) > 0 {
		out, err := slice.clone(tbl.primary_key, a)
		if err != nil || len(out) < len(tbl.primary_key) {
			delete(out, a)
			return nil
		}
		return out
	}
	dyn := make([dynamic]string, a)
	for col in tbl.columns {
		if col.primary_key {
			if _, err := append(&dyn, col.name); err != nil {
				delete(dyn)
				return nil
			}
		}
	}
	if len(dyn) == 0 {
		delete(dyn)
		return nil
	}
	return dyn[:]
}

// `Table_Meta` clones the ext's key facts, so meta and ext cannot drift:
// same primary key, same non-primary unique groups, same resolved and
// de-duplicated foreign keys.
@(private)
populate_meta :: proc(c: ^Compiler, meta: ^Table_Meta, a: runtime.Allocator) -> bool {
	ext, is_sql := c.d.ext.(rules.Sql_Table_Ext)
	if !is_sql {
		return false
	}
	ok1, ok2, ok3: bool
	meta.schema_name, ok1 = clone_s(ext.schema_name, a)
	meta.table_name, ok2 = clone_s(ext.table_name, a)
	meta.primary_key, ok3 = clone_ss(ext.primary_key, a)
	if !ok1 || !ok2 || !ok3 {
		return false
	}
	meta.uncompiled_checks = c.uncompiled
	meta.table_count = len(c.parsed.tables)

	if len(ext.unique_columns) > 0 {
		ug := make([dynamic][]string, a)
		for grp in ext.unique_columns {
			cloned, ok := clone_ss(grp, a)
			if !ok {
				return false
			}
			if _, err := append(&ug, cloned); err != nil {
				return false
			}
		}
		meta.unique_columns = ug[:]
	}
	if len(ext.foreign_keys) > 0 {
		fks := make([dynamic]Foreign_Key, a)
		for fk in ext.foreign_keys {
			cp, ok := clone_fk(fk, a)
			if !ok {
				return false
			}
			if _, err := append(&fks, cp); err != nil {
				return false
			}
		}
		meta.foreign_keys = fks[:]
	}
	return true
}

// The ext key/FK slices for `c.tbl`, with names the members spell. Strings
// are kept in the description (`c_keep`), slices allocated plainly; a group
// naming an unknown column is dropped (matching `build_array_keys`). On OOM
// the completed slices return with `c.oom` set for the caller to assign and
// free through the description.
@(private)
ext_keys_and_fks :: proc(c: ^Compiler, members: []rules.Member) -> (pk: []string, uniq: [][]string, fks: []rules.Sql_Foreign_Key) {
	canon :: proc(c: ^Compiler, members: []rules.Member, name: string) -> (string, bool) {
		idx := c_find_col(c, name)
		if idx >= 0 {
			return members[idx].name, true
		}
		return name, false
	}
	keep_cols :: proc(c: ^Compiler, names: []string) -> []string {
		out, err := make([]string, len(names), c.allocator)
		if err != nil || len(out) < len(names) {
			c.oom = true
			return nil
		}
		for n, i in names {
			out[i] = c_keep(c, n)
			if c.oom {
				delete(out, c.allocator)
				return nil
			}
		}
		return out
	}
	canon_cols :: proc(c: ^Compiler, members: []rules.Member, names: []string, drop_unknown: bool) -> ([]string, bool) {
		out, err := make([]string, len(names), c.allocator)
		if err != nil || len(out) < len(names) {
			c.oom = true
			return nil, false
		}
		for n, i in names {
			name, found := canon(c, members, n)
			if !found && drop_unknown {
				delete(out, c.allocator)
				return nil, false
			}
			out[i] = c_keep(c, name)
			if c.oom {
				delete(out, c.allocator)
				return nil, false
			}
		}
		return out, true
	}

	// Primary key: the table-level list when present, else the column-level
	// marks in declaration order.
	if len(c.tbl.primary_key) > 0 {
		pk, _ = canon_cols(c, members, c.tbl.primary_key, true)
	} else {
		names_dyn := make([dynamic]string, c.scratch)
		for col, i in c.tbl.columns {
			if col.primary_key {
				_ = c_push(c, &names_dyn, members[i].name)
			}
		}
		if len(names_dyn) > 0 && !c.oom {
			pk, _ = canon_cols(c, members, names_dyn[:], false)
		}
	}
	if c.oom { return }

	uniq_dyn := make([dynamic][]string, c.scratch)
	push_unique :: proc(c: ^Compiler, out: ^[dynamic][]string, g: []string) {
		for prev in out^ {
			if fk_cols_eq_fold(prev, g) {
				delete(g, c.allocator)
				return
			}
		}
		if !c_push(c, out, g) { delete(g, c.allocator) }
	}
	for col, i in c.tbl.columns {
		if c.oom { break }
		if col.unique && !col.primary_key {
			if g, ok := canon_cols(c, members, {members[i].name}, false); ok {
				push_unique(c, &uniq_dyn, g)
			}
		}
	}
	for u in c.tbl.uniques {
		if c.oom || u.primary || len(u.columns) == 0 { continue }
		if g, ok := canon_cols(c, members, u.columns, true); ok {
			push_unique(c, &uniq_dyn, g)
		}
	}
	if !c.oom && len(uniq_dyn) > 0 {
		if sl, serr := slice.clone(uniq_dyn[:], c.allocator); serr != nil || len(sl) < len(uniq_dyn) {
			delete(sl, c.allocator)
			for g in uniq_dyn { delete(g, c.allocator) }
			c.oom = true
		} else {
			uniq = sl
		}
	} else if c.oom {
		for g in uniq_dyn { delete(g, c.allocator) }
	}

	fk_dyn := make([dynamic]rules.Sql_Foreign_Key, c.scratch)
	push_fk :: proc(c: ^Compiler, out: ^[dynamic]rules.Sql_Foreign_Key, fk: Foreign_Key, members: []rules.Member) {
		if c_failed(c) { return }
		cols, ok := canon_cols(c, members, fk.columns, false)
		if !ok { return }
		ref_source := fk.ref_columns
		resolved_ref: []string
		if len(ref_source) == 0 {
			resolved_ref = ref_pk_columns(c.parsed, fk.ref_table, c.scratch)
			if len(resolved_ref) > 0 {
				if len(resolved_ref) != len(fk.columns) {
					delete(resolved_ref, c.scratch)
					delete(cols, c.allocator)
					if c.err.kind == .None {
						c.err = make_error(
							.Syntax,
							"foreign key column count mismatch: referenced table primary key has a different number of columns than the local columns",
							c.allocator,
							table = c.tbl.name,
							column = fk.columns[0] if len(fk.columns) > 0 else "",
						)
					}
					return
				}
				ref_source = resolved_ref
			}
		}
		rcols := keep_cols(c, ref_source)
		if len(resolved_ref) > 0 { delete(resolved_ref, c.scratch) }
		if c.oom {
			delete(cols, c.allocator)
			return
		}
		entry := rules.Sql_Foreign_Key{
			name        = c_keep(c, fk.name),
			columns     = cols,
			ref_table   = c_keep(c, fk.ref_table),
			ref_columns = rcols,
			match_full  = fk.match_full,
		}
		if c.oom {
			delete(cols, c.allocator)
			delete(rcols, c.allocator)
			return
		}
		for prev in out^ {
			if prev.match_full == entry.match_full && ascii_eq_fold(prev.ref_table, entry.ref_table) && fk_cols_eq_fold(prev.columns, entry.columns) && fk_cols_eq_fold(prev.ref_columns, entry.ref_columns) {
				delete(cols, c.allocator)
				delete(rcols, c.allocator)
				return
			}
		}
		if !c_push(c, out, entry) {
			delete(cols, c.allocator)
			delete(rcols, c.allocator)
		}
	}
	for col in c.tbl.columns {
		if c_failed(c) { break }
		if ref, has := col.references.?; has {
			push_fk(c, &fk_dyn, ref, members)
		}
	}
	for fk in c.tbl.foreign_keys {
		if c_failed(c) { break }
		push_fk(c, &fk_dyn, fk, members)
	}
	if !c_failed(c) && len(fk_dyn) > 0 {
		if sl, serr := slice.clone(fk_dyn[:], c.allocator); serr != nil || len(sl) < len(fk_dyn) {
			delete(sl, c.allocator)
			for fk in fk_dyn {
				delete(fk.columns, c.allocator)
				delete(fk.ref_columns, c.allocator)
			}
			c.oom = true
		} else {
			fks = sl
		}
	} else if c_failed(c) {
		for fk in fk_dyn {
			delete(fk.columns, c.allocator)
			delete(fk.ref_columns, c.allocator)
		}
	}
	return
}

@(private)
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

// A timestamp without a zone: valid Gregorian calendar date plus required clock time (`T`/`t`/` ` separator) and optional offset.
@(private = "file")
LOCAL_TIMESTAMP :: "^" + rules.DATE_PATTERN_BODY + `[Tt ]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?([Zz]|[+-]([01][0-9]|2[0-3])(:?[0-5][0-9])?)?$`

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

	// Build `buf`: `-999...` (if s == 0) or `-999.999` (or `-0.999` if p == s).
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
	if !t.unsigned {
		// `maximum` slices the owned `minimum` text in `d.texts` to avoid a second allocation.
		min_s := c_keep(c, string(buf[:pos]))
		n.rules.minimum = min_s
		n.rules.maximum = min_s[1:] if len(min_s) > 1 else ""
	} else {
		n.rules.maximum = c_keep(c, string(buf[1:pos]))
	}
}

@(private = "file")
build_string_enum :: proc(c: ^Compiler, vals: []string, not_null: bool, n: ^rules.Node) {
	extra := 0 if not_null else 1
	total := len(vals) + extra
	out, err := make([]rules.Value, total, c.allocator)
	if err != nil || len(out) < total {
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
			return rules.integral(rules.decimal_of(x.text))
		}
	}
	return false
}
