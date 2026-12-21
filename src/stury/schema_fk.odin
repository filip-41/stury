// The foreign-key pass over a whole-table document, for CLI tabular checks:
// the main checker judges rows alone, so self-referencing keys are verified
// here against the rows of the same document.
package stury

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"

// Whether `desc` is a SQL DDL table compiled as an array of rows with a
// self-referencing foreign key -- the shape the FK pass below enforces.
ddl_has_self_fk :: proc(desc: ^rules.Description) -> bool {
	if desc == nil || desc.root < 0 || int(desc.root) >= len(desc.nodes) || desc.nodes[desc.root].array < 0 {
		return false
	}
	sext, is_sql := desc.ext.(rules.Sql_Table_Ext)
	if !is_sql {
		return false
	}
	for fk in sext.foreign_keys {
		if !ddl.is_self_reference(fk.ref_table, sext.schema_name, sext.table_name) { continue }
		ref_cols := fk.ref_columns if len(fk.ref_columns) > 0 else sext.primary_key
		if len(fk.columns) > 0 && len(fk.columns) == len(ref_cols) { return true }
	}
	return false
}

@(private = "file")
canonical_decimal_text :: proc(txt: string, buf: []u8, ta: runtime.Allocator) -> (out: string, owned, ok, oom: bool) {
	d, valid := spell.decimal_parse(txt)
	if !valid { return "", false, false, false }
	if d.head == "" { return "0", false, true, false }
	nd := len(d.head) + len(d.tail)
	use_plain := d.wide == "" && nd <= 32 && d.point >= -8 && d.point <= 32 && (d.point >= 0 || nd - int(d.point) <= 32)
	need := int(d.neg) + nd + 48 + len(d.wide)
	sb := strings.builder_from_bytes(buf)
	dyn_sb: strings.Builder
	dst := &sb
	if need > len(buf) {
		dyn_sb = strings.builder_make(0, need, ta)
		dst = &dyn_sb
	}
	if d.neg { strings.write_byte(dst, '-') }
	if use_plain {
		pt := int(d.point)
		if pt <= 0 {
			strings.write_string(dst, "0.")
			for _ in 0 ..< -pt { strings.write_byte(dst, '0') }
		}
		for s, si in ([2]string{d.head, d.tail}) {
			base := 0 if si == 0 else len(d.head)
			for i in 0 ..< len(s) {
				if pt > 0 && base + i == pt { strings.write_byte(dst, '.') }
				strings.write_byte(dst, s[i])
			}
		}
		for _ in nd ..< pt { strings.write_byte(dst, '0') }
	} else {
		strings.write_byte(dst, d.head[0])
		if nd > 1 {
			strings.write_byte(dst, '.')
			strings.write_string(dst, d.head[1:])
			strings.write_string(dst, d.tail)
		}
		strings.write_byte(dst, 'e')
		if d.wide != "" {
			if d.wide_neg { strings.write_byte(dst, '-') }
			ebuf, eerr := make([]u8, len(d.wide) + 1, ta)
			if eerr != nil { return "", false, false, true }
			ebuf[0] = '0'
			copy(ebuf[1:], d.wide)
			if add := d.point - 1; add != 0 {
				same_sign := (add > 0) != d.wide_neg
				mag := u128(-add if add < 0 else add)
				for i := len(ebuf) - 1; i >= 0 && mag > 0; i -= 1 {
					dig, step := i128(ebuf[i] - '0'), i128(mag % 10)
					mag /= 10
					if same_sign {
						sum := dig + step; ebuf[i] = u8('0' + sum % 10); mag += u128(sum / 10)
					} else {
						diff := dig - step; if diff < 0 { diff += 10; mag += 1 }; ebuf[i] = u8('0' + diff)
					}
				}
			}
			es := string(ebuf)
			for len(es) > 1 && es[0] == '0' { es = es[1:] }
			strings.write_string(dst, es)
		} else {
			exp := d.point - 1
			if exp < 0 { strings.write_byte(dst, '-'); exp = -exp }
			u, ebuf, p := u128(exp), [40]u8{}, 40
			for u > 0 || p == 40 { p -= 1; ebuf[p] = u8('0' + u % 10); u /= 10 }
			strings.write_string(dst, string(ebuf[p:]))
		}
	}
	return strings.to_string(dst^), dst == &dyn_sb, true, false
}

// The foreign-key pass over a whole-table document (`doc` root an array):
// extracts each row object into a flat arena-backed table (NULL/missing cells
// `nil`, numbers normalized, strings verbatim), then reports every
// self-referencing foreign key whose tuple is absent from the table itself
// through `sink`. Foreign keys to other tables are skipped: a single input file
// holds no rows for them (uses `ddl.check_self_foreign_keys_flat`).
check_ddl_foreign_keys :: proc(doc: ^tape.Document, desc: ^rules.Description, sink: ^schema_check.Sink, alloc: runtime.Allocator) -> (violations: int, oom: bool) {
	if desc == nil { return 0, false }
	sext, is_sql := desc.ext.(rules.Sql_Table_Ext)
	if !is_sql || doc == nil || len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Array {
		return 0, false
	}

	table_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&table_arena, alloc, alloc)
	defer mem.dynamic_arena_destroy(&table_arena)
	ta := mem.dynamic_arena_allocator(&table_arena)

	// Collect only columns participating in checkable self-referencing FKs so
	// wide tables skip unrelated columns and keys fold case-insensitively.
	col_names := make([dynamic]string, ta)
	add_wanted_col :: proc(names: ^[dynamic]string, col: string) -> bool {
		if len(col) == 0 { return true }
		for existing in names^ {
			if spell.ascii_eq_fold(existing, col) { return true }
		}
		_, aerr := append(names, col)
		return aerr == nil
	}
	for fk in sext.foreign_keys {
		if !ddl.is_self_reference(fk.ref_table, sext.schema_name, sext.table_name) { continue }
		ref_cols := fk.ref_columns if len(fk.ref_columns) > 0 else sext.primary_key
		if len(fk.columns) == 0 || len(fk.columns) != len(ref_cols) { continue }
		for c in fk.columns {
			if !add_wanted_col(&col_names, c) { return 0, true }
		}
		for c in ref_cols {
			if !add_wanted_col(&col_names, c) { return 0, true }
		}
	}
	ncols := len(col_names)
	if ncols == 0 { return 0, false }

	r := tape.Reader{doc = doc}
	it, p, cerr := tape.children(r, tape.ROOT, alloc)
	if cerr != nil { return 0, true }
	defer tape.destroy_children(&it)
	if p != .Found { return 0, false }

	cells_dyn := make([dynamic]Maybe(string), alloc)
	offs_dyn := make([dynamic]u64, alloc)
	kscratch := make([dynamic]u8, alloc)
	vscratch := make([dynamic]u8, alloc)
	defer {
		delete(cells_dyn)
		delete(offs_dyn)
		delete(kscratch)
		delete(vscratch)
	}

	nbuf: [128]u8 = ---
	for {
		_, row_node, cp := tape.next_child(r, &it, .Last)
		if cp != .Found { break }
		row_base := len(cells_dyn)
		if sink != nil {
			if _, aerr := append(&offs_dyn, doc.nodes[row_node].lo); aerr != nil { return 0, true }
		}
		if resize(&cells_dyn, row_base + ncols) != nil { return 0, true }
		if doc.nodes[row_node].kind != .Object { continue }

		rit, rp, rcerr := tape.children(r, row_node, alloc)
		if rcerr != nil { return 0, true }
		if rp != .Found {
			tape.destroy_children(&rit)
			continue
		}
		for {
			kn, vn, pres := tape.next_child(r, &rit, .Last)
			if pres != .Found { break }
			ktok: tape.Token
			if kn != tape.NO_NODE {
				ktok = doc.nodes[kn]
			} else if rit.keys_n != 0 {
				ktok = tape.cell_key(r, rit)
			} else {
				continue
			}
			ks, kst := tape.decode_text_into(doc, ktok, &kscratch)
			if kst != .Ok {
				if kst == .Out_Of_Memory {
					tape.destroy_children(&rit)
					return 0, true
				}
				continue
			}
			col_idx := -1
			for cname, idx in col_names {
				if spell.ascii_eq_fold(cname, ks) { col_idx = idx; break }
			}
			if col_idx < 0 { continue }

			vn_node := doc.nodes[vn]
			cell: Maybe(string)
			#partial switch vn_node.kind {
			case .Null, .Object, .Array:
			case .True:
				cell = "true"
			case .False:
				cell = "false"
			case:
				txt, vst := tape.decode_text_into(doc, vn_node, &vscratch)
				if vst != .Ok {
					if vst == .Out_Of_Memory {
						tape.destroy_children(&rit)
						return 0, true
					}
				} else {
					val := txt
					need_clone := tape.aliases_buf(txt, vscratch[:])
					if vn_node.kind == .Number {
						norm, nown, nok, noom := canonical_decimal_text(txt, nbuf[:], ta)
						if noom {
							tape.destroy_children(&rit)
							return 0, true
						}
						if nok {
							val = norm
							need_clone = !nown && norm != "0"
						}
					}
					if need_clone {
						cl, clerr := strings.clone(val, ta)
						if clerr != nil || len(cl) < len(val) {
							tape.destroy_children(&rit)
							return 0, true
						}
						val = cl
					}
					cell = val
				}
			}
			// Last wins, matching the checker's key semantics.
			cells_dyn[row_base + col_idx] = cell
		}
		tape.destroy_children(&rit)
	}

	vs, verr := ddl.check_self_foreign_keys_flat(sext.foreign_keys, sext.schema_name, sext.table_name, sext.primary_key, col_names[:], cells_dyn[:], alloc)
	if verr != nil { return 0, true }
	defer ddl.fk_violations_destroy(vs, alloc)

	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	for v in vs {
		if sink != nil {
			steps := [2]tape.Step{tape.Index(v.row), tape.Name(v.columns[0])}
			ptr, perr := tape.pointer_of(steps[:], alloc)
			if perr != nil { return violations, true }
			strings.builder_reset(&sb)
			ok := true
			for item, i in v.columns {
				if i > 0 { _, we := strings.write_byte(&sb, ','); ok = ok && we == nil }
				_, we := strings.write_string(&sb, item); ok = ok && we == nil
			}
			_, we := strings.write_string(&sb, " -> "); ok = ok && we == nil
			_, we = strings.write_string(&sb, v.ref_table); ok = ok && we == nil
			_, we = strings.write_byte(&sb, '('); ok = ok && we == nil
			for item, i in v.ref_columns {
				if i > 0 { _, we = strings.write_byte(&sb, ','); ok = ok && we == nil }
				_, we = strings.write_string(&sb, item); ok = ok && we == nil
			}
			_, we = strings.write_string(&sb, "): "); ok = ok && we == nil
			for item, i in v.values {
				if i > 0 { _, we = strings.write_byte(&sb, ','); ok = ok && we == nil }
				_, we = strings.write_string(&sb, item.? or_else "NULL"); ok = ok && we == nil
			}
			pushed := ok && schema_check.sink_push_error(sink, schema_check.Check_Error{
				kind              = rules.Error_Kind.Foreign_Key,
				at                = offs_dyn[v.row],
				instance_location = ptr,
				keyword_location  = "/foreignKey",
				keyword           = "foreignKey",
				expected          = strings.to_string(sb),
				path              = steps[:],
			})
			delete(ptr, alloc)
			if !pushed { return violations, true }
		}
		violations += 1
	}
	return violations, false
}
