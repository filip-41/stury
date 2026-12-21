// SQL column type -> `rules.Node` compilation, literal conversion, and table key/foreign-key extraction.
package ddl

import "base:runtime"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/schema/rules"

// The primary-key columns of the table `ref` names in this DDL file, when
// that table is declared here (an empty ref schema, or a table declared
// without one, matches any spelling). The slice is allocated with `a`
// (borrowed names); nil when the referenced table or its key is unknown here.
@(private = "file")
ref_pk_columns :: proc(parsed: ^Parsed, ref, src_schema: string, a: runtime.Allocator, oom: ^bool) -> []string {
	rs, rt := fk_ref_parts(ref)
	best, loose: ^Table_Def
	for &t in parsed.tables {
		if !ascii_eq_fold(t.name, rt) { continue }
		if rs == "" {
			if ascii_eq_fold(t.schema_name, src_schema) {
				best = &t
				break
			}
			if loose == nil { loose = &t }
		} else if ascii_eq_fold(t.schema_name, rs) {
			best = &t
			break
		} else if t.schema_name == "" && loose == nil {
			loose = &t
		}
	}
	tbl := best if best != nil else loose
	if tbl == nil { return nil }
	if len(tbl.primary_key) > 0 {
		out, err := slice.clone(tbl.primary_key, a)
		if err != nil || len(out) < len(tbl.primary_key) {
			delete(out, a)
			oom^ = true
			return nil
		}
		return out
	}
	dyn := make([dynamic]string, a)
	for col in tbl.columns {
		if col.primary_key {
			if _, err := append(&dyn, col.name); err != nil {
				delete(dyn)
				oom^ = true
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

// The ext key/FK slices for `c.tbl`, with names the members spell. Strings
// are kept in the description (`c_keep`), slices allocated plainly; a group
// naming an unknown column is dropped (matching `build_array_keys`). On OOM
// the completed slices return with `c.oom` set for the caller to assign and
// free through the description.
@(private)
ext_keys_and_fks :: proc(c: ^Compiler, members: []rules.Member) -> (pk: []string, uniq: [][]string, fks: []rules.Sql_Foreign_Key) {
	canon_cols :: proc(c: ^Compiler, names: []string, members: []rules.Member = nil, drop_unknown := false) -> ([]string, bool) {
		out, err := make([]string, len(names), c.allocator)
		if err != nil || len(out) < len(names) {
			delete(out, c.allocator)
			c.oom = true
			return nil, false
		}
		for n, i in names {
			name := n
			if members != nil {
				if idx := column_index(c.tbl, n); idx >= 0 {
					name = members[idx].name
				} else if drop_unknown {
					delete(out, c.allocator)
					return nil, false
				}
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
		pk, _ = canon_cols(c, c.tbl.primary_key, members, true)
	} else {
		names_dyn := make([dynamic]string, c.scratch)
		for col, i in c.tbl.columns {
			if col.primary_key {
				_ = c_push(c, &names_dyn, members[i].name)
			}
		}
		if len(names_dyn) > 0 && !c.oom {
			pk, _ = canon_cols(c, names_dyn[:], members, false)
		}
	}
	if c.oom { return }

	uniq_dyn := make([dynamic][]string, c.scratch)
	push_unique :: proc(c: ^Compiler, out: ^[dynamic][]string, pk, g: []string) {
		if len(pk) > 0 && fk_cols_eq_fold(pk, g) {
			delete(g, c.allocator)
			return
		}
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
			if g, ok := canon_cols(c, {members[i].name}, members, false); ok {
				push_unique(c, &uniq_dyn, pk, g)
			}
		}
	}
	for u in c.tbl.uniques {
		if c.oom || u.primary || len(u.columns) == 0 { continue }
		if g, ok := canon_cols(c, u.columns, members, true); ok {
			push_unique(c, &uniq_dyn, pk, g)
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
		cols, ok := canon_cols(c, fk.columns, members, true)
		if !ok { return }
		ref_source := fk.ref_columns
		if len(ref_source) == 0 {
			resolved_ref := ref_pk_columns(c.parsed, fk.ref_table, c.tbl.schema_name, c.scratch, &c.oom)
			if c.oom {
				delete(cols, c.allocator)
				return
			}
			if len(resolved_ref) > 0 {
				if len(resolved_ref) != len(fk.columns) {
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
		rcols, _ := canon_cols(c, ref_source)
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
			if fk_same(prev.ref_table, prev.columns, prev.ref_columns, prev.match_full, entry.ref_table, entry.columns, entry.ref_columns, entry.match_full, c.tbl.schema_name, c.tbl.name) {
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
		rules.node_destroy_slices(&elem, c.allocator)
		return rules.NONE
	}

	n := elem
	if col.type.is_array {
		elem_idx := c_add_node(c, elem)
		arr_idx := c_add_array(c, rules.Array{items = elem_idx})
		n = {kinds = {.Array} if not_null else {.Array, .Null}, array = arr_idx, object = -1}
	}
	if col.has_default_lit && literal_matches_kinds(col.default_lit, n.kinds) {
		if val, vok := literal_to_value(c, col.default_lit); vok {
			n.default_of = val
		}
	}
	return c_add_node(c, n)
}

// A timestamp without a zone: valid Gregorian calendar date plus required clock time (`T`/`t`/` ` separator) and optional offset.
@(private = "file")
LOCAL_TIME_BODY :: `([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?([Zz]|[+-]([01][0-9]|2[0-3])(:?[0-5][0-9])?)?$`

@(private = "file")
LOCAL_TIMESTAMP :: "^" + rules.DATE_PATTERN_BODY + `[Tt ]` + LOCAL_TIME_BODY

@(private = "file")
LOCAL_TIME :: "^" + LOCAL_TIME_BODY

@(private = "file")
Int_Bounds :: struct { smin, smax, umax: string, skind, ukind: rules.Scalar_Kind }

@(private = "file", rodata)
INT_BOUNDS := #partial [Sql_Type_Kind]Int_Bounds {
	.TinyInt   = {"-128", "127", "255", .Int8, .UInt8},
	.SmallInt  = {"-32768", "32767", "65535", .Int16, .UInt16},
	.MediumInt = {"-8388608", "8388607", "16777215", .Int32, .UInt32},
	.Int       = {"-2147483648", "2147483647", "4294967295", .Int32, .UInt32},
	.BigInt    = {"-9223372036854775808", "9223372036854775807", "18446744073709551615", .Int64, .UInt64},
}

@(private = "file")
build_scalar_type_node :: proc(c: ^Compiler, t: Sql_Type, not_null: bool) -> (n: rules.Node) {
	n = {array = -1, object = -1}

	switch t.kind {
	case .TinyInt, .SmallInt, .SmallSerial, .MediumInt, .Int, .Serial, .BigInt, .BigSerial:
		n.kinds = {.Integer}
		k := Sql_Type_Kind.SmallInt if t.kind == .SmallSerial else (.Int if t.kind == .Serial else (.BigInt if t.kind == .BigSerial else t.kind))
		b := INT_BOUNDS[k]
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
		// Precision/scale > 255 cannot fit in `u8` and are recorded as 0 (unbounded metadata).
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
	if s == 0 { n.kinds = {.Integer} } else {
		step_buf: [64]u8 = ---
		n.rules.multiple_of = c_keep(c, rules.decimal_step(&step_buf, s))
	}
	buf: [65]u8 = ---
	neg_s := rules.decimal_nines(&buf, p if s == 0 else int_digits, s)
	if !t.unsigned {
		// `maximum` slices the owned `minimum` text in `d.texts` to avoid a second allocation.
		min_s := c_keep(c, neg_s)
		n.rules.minimum = min_s
		n.rules.maximum = min_s[1:] if len(min_s) > 1 else ""
	} else {
		n.rules.maximum = c_keep(c, neg_s[1:])
	}
}

@(private)
build_value_slice :: proc(c: ^Compiler, strs: []string, lits: []Literal, add_null: bool) -> ([]rules.Value, bool) {
	src_len := len(strs) if strs != nil else len(lits)
	total := src_len + (1 if add_null else 0)
	out, err := make([]rules.Value, total, c.allocator)
	if err != nil || len(out) < total {
		delete(out, c.allocator)
		c.oom = true
		return nil, false
	}
	for i in 0 ..< src_len {
		if strs != nil {
			out[i] = rules.Value(c_keep(c, strs[i]))
			if c.oom {
				delete(out, c.allocator)
				return nil, false
			}
		} else {
			v, vok := literal_to_value(c, lits[i])
			if !vok {
				delete(out, c.allocator)
				return nil, false
			}
			out[i] = v
		}
	}
	if add_null {
		out[src_len] = rules.Null{}
	}
	return out, true
}

@(private = "file")
build_string_enum :: proc(c: ^Compiler, vals: []string, not_null: bool, n: ^rules.Node) {
	if out, ok := build_value_slice(c, vals, nil, !not_null); ok {
		n.enum_of = out
		n.has_enum = true
	}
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
literal_matches_kinds :: proc "contextless" (lit: Literal, kinds: rules.Kinds) -> bool {
	switch lit.kind {
	case .Null:    return .Null in kinds
	case .Bool:    return .Bool in kinds
	case .Integer: return .Integer in kinds || .Number in kinds
	case .String:  return .String in kinds
	case .Decimal:
		if .Number in kinds {
			return true
		}
		if .Integer in kinds && spell.valid_decimal_text(lit.text) {
			return spell.decimal_integral(spell.decimal_parse(lit.text))
		}
	}
	return false
}
