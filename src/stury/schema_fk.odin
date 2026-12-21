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

@(private = "file")
fold_ascii_buf :: proc "contextless" (s: string, dst: []u8) -> string {
	for c, i in transmute([]u8)s {
		dst[i] = c + 32 if c >= 'A' && c <= 'Z' else c
	}
	return string(dst[:len(s)])
}

// Whether `desc` is a SQL DDL table compiled as an array of rows with a
// self-referencing foreign key -- the shape the FK pass below enforces.
ddl_has_self_fk :: proc(desc: ^rules.Description) -> bool {
	if desc == nil || desc.root < 0 || int(desc.root) >= len(desc.nodes) {
		return false
	}
	if desc.nodes[desc.root].array < 0 {
		return false
	}
	sext, is_sql := desc.ext.(rules.Sql_Table_Ext)
	if !is_sql {
		return false
	}
	for fk in sext.foreign_keys {
		if ddl.is_self_reference(fk.ref_table, sext.schema_name, sext.table_name) {
			return true
		}
	}
	return false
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
	col_index := make(map[string]int, ta)
	max_col_len := 0
	add_wanted_col :: proc(names: ^[dynamic]string, index: ^map[string]int, max_len: ^int, col: string, ta: runtime.Allocator) -> bool {
		if len(col) == 0 { return true }
		low_buf, berr := make([]u8, len(col), ta)
		if berr != nil || len(low_buf) < len(col) { return false }
		low := fold_ascii_buf(col, low_buf)
		if low in index^ { return true }
		idx := len(names^)
		if _, aerr := append(names, col); aerr != nil { return false }
		if _, merr := map_insert(index, low, idx); merr != nil { return false }
		if len(col) > max_len^ { max_len^ = len(col) }
		return true
	}
	for fk in sext.foreign_keys {
		if !ddl.is_self_reference(fk.ref_table, sext.schema_name, sext.table_name) { continue }
		ref_cols := fk.ref_columns if len(fk.ref_columns) > 0 else sext.primary_key
		if len(fk.columns) == 0 || len(fk.columns) != len(ref_cols) { continue }
		for c in fk.columns {
			if !add_wanted_col(&col_names, &col_index, &max_col_len, c, ta) { return 0, true }
		}
		for c in ref_cols {
			if !add_wanted_col(&col_names, &col_index, &max_col_len, c, ta) { return 0, true }
		}
	}
	ncols := len(col_names)
	if ncols == 0 { return 0, false }

	r := tape.Reader{doc = doc}
	it, p, cerr := tape.children(r, tape.ROOT, alloc)
	if cerr != nil { return 0, true }
	defer tape.destroy_children(&it)
	if p != .Found { return 0, false }

	fstack: [256]u8 = ---
	fbuf := fstack[:]
	if max_col_len > len(fstack) {
		fb, ferr := make([]u8, max_col_len, ta)
		if ferr != nil || len(fb) < max_col_len { return 0, true }
		fbuf = fb
	}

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
		if _, aerr := append(&offs_dyn, doc.nodes[row_node].lo); aerr != nil { return 0, true }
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
			if len(ks) == 0 || len(ks) > max_col_len { continue }
			col_idx, needed := col_index[fold_ascii_buf(ks, fbuf)]
			if !needed { continue }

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
					if vn_node.kind == .Number && spell.valid_decimal_text(txt) {
						norm, nown, nst := spell.normalize_decimal_text(txt, nbuf[:], ta)
						if nst == .Out_Of_Memory {
							tape.destroy_children(&rit)
							return 0, true
						}
						if nst == .Ok && norm != "" {
							if nown {
								val = norm
								need_clone = false
							} else if norm != txt {
								val = norm
								need_clone = true
							}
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

	write_str :: proc(sb: ^strings.Builder, s: string) -> bool {
		_, werr := strings.write_string(sb, s)
		return werr == nil
	}
	write_joined :: proc(sb: ^strings.Builder, items: []string) -> bool {
		for item, i in items {
			if i > 0 {
				if _, werr := strings.write_byte(sb, ','); werr != nil { return false }
			}
			if _, werr := strings.write_string(sb, item); werr != nil { return false }
		}
		return true
	}

	write_joined_opt :: proc(sb: ^strings.Builder, items: []Maybe(string)) -> bool {
		for item, i in items {
			if i > 0 {
				if _, werr := strings.write_byte(sb, ','); werr != nil { return false }
			}
			if _, werr := strings.write_string(sb, item.? or_else "NULL"); werr != nil { return false }
		}
		return true
	}

	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	for v in vs {
		if sink != nil {
			steps := [2]tape.Step{tape.Index(v.row), tape.Name(v.columns[0])}
			ptr, perr := tape.pointer_of(steps[:], alloc)
			if perr != nil { return violations, true }
			strings.builder_reset(&sb)
			ok := write_joined(&sb, v.columns) &&
				write_str(&sb, " -> ") &&
				write_str(&sb, v.ref_table) &&
				write_str(&sb, "(") &&
				write_joined(&sb, v.ref_columns) &&
				write_str(&sb, "): ") &&
				write_joined_opt(&sb, v.values)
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
