// Foreign-key checking over row values already extracted as canonical text.
//
// A row is a map from column name to the value's canonical text; a column
// absent from the map stands for NULL (or a missing cell). The checker
// follows SQL MATCH SIMPLE: a row whose foreign key holds a NULL/missing
// component passes. A foreign key is checked only when its referenced rows
// are supplied -- the rows of the table itself for a self-reference, or
// `referenced[table]` for another table (`table` may be spelled qualified
// `schema.table` or bare; lookup tries both). A foreign key whose referenced
// rows are not supplied (the referenced table is absent, or this dataset
// holds only the referring table) is skipped, never a violation, so a DDL
// file may freely reference tables outside the dataset being checked. An
// empty `ref_columns` resolves to the referenced primary key for a
// self-reference (`self_pk`); for another table it cannot be resolved here
// and the key is skipped. A local/ref column-count mismatch also skips here
// (the DDL compiler rejects such a declaration outright, so this is only the
// direct-API fallback). Identical duplicate declarations are checked once.
//
// Value equality is textual on the canonical forms the caller supplies
// (callers normalize numbers, so `1` and `01` spelled as numbers compare
// equal, while the strings `"1"` and `"01"` stay distinct).
package ddl

import "base:runtime"
import "core:slice"
import "core:strings"

Fk_Violation :: struct {
	fk_index:    int, // index into the `fks` slice the checker was given
	name:        string, // borrowed from the foreign key
	ref_table:   string, // borrowed from the foreign key
	row:         int, // 0-based index of the offending row
	columns:     []string, // borrowed from the foreign key
	ref_columns: []string, // borrowed: the foreign key's, or `self_pk` when resolved
	values:      []string, // owned: the offending tuple, freed by `fk_violations_destroy`
}

fk_violations_destroy :: proc(vs: []Fk_Violation, allocator := context.allocator) {
	for v in vs {
		delete(v.values, allocator)
	}
	delete(vs, allocator)
}

// The value `row` holds for `col` (case-insensitive), or ""/false when the
// row holds no such column.
@(private = "file")
fk_row_value :: proc(row: map[string]string, col: string) -> (string, bool) {
	if v, ok := row[col]; ok {
		return v, true
	}
	for k, v in row {
		if ascii_eq_fold(k, col) {
			return v, true
		}
	}
	return "", false
}

// `ref` split into its schema and table parts (either may be "").
@(private, require_results)
fk_ref_parts :: proc "contextless" (ref: string) -> (schema_name, table_name: string) {
	if dot := strings.index_byte(ref, '.'); dot >= 0 {
		return ref[:dot], ref[dot + 1:]
	}
	return "", ref
}

// Whether `ref` names the table `schema_name.table_name` itself. An
// unqualified reference matches the table name in any schema, and a qualified
// reference matches a table declared without a schema (`schema_name == ""`):
// such a table lives in the default schema, so `public.employees` naming a
// bare `CREATE TABLE employees` is a self-reference.
@(require_results)
is_self_reference :: proc "contextless" (ref, schema_name, table_name: string) -> bool {
	rs, rt := fk_ref_parts(ref)
	if !ascii_eq_fold(rt, table_name) {
		return false
	}
	return rs == "" || schema_name == "" || ascii_eq_fold(rs, schema_name)
}

@(private, require_results)
fk_cols_eq_fold :: proc "contextless" (a, b: []string) -> bool {
	if len(a) != len(b) { return false }
	for x, i in a {
		if !ascii_eq_fold(x, b[i]) { return false }
	}
	return true
}

@(private = "file")
Fk_Seen_Key :: struct {
	ref_table:   string,
	columns:     []string,
	ref_columns: []string,
	match_full:  bool,
}

// `referenced` rows for `ref`: the qualified spelling first, then a bare
// key/ref match (never matching two distinct explicit schemas), all
// case-insensitively.
@(private = "file")
fk_referenced_rows :: proc(referenced: map[string][]map[string]string, ref: string) -> ([]map[string]string, bool) {
	rs, rt := fk_ref_parts(ref)
	if rs != "" {
		for k, rows in referenced {
			ks, kt := fk_ref_parts(k)
			if ks != "" && ascii_eq_fold(ks, rs) && ascii_eq_fold(kt, rt) {
				return rows, true
			}
		}
	}
	for k, rows in referenced {
		ks, kt := fk_ref_parts(k)
		if (rs == "" || ks == "") && ascii_eq_fold(kt, rt) {
			return rows, true
		}
	}
	return nil, false
}

@(private = "file")
Fk_Rows :: struct {
	maps:    []map[string]string,
	flat:    []Maybe(string),
	stride:  int,
	nrows:   int,
	cols:    []string, // used when `stride == 0`
	col_idx: []int,    // used when `stride > 0`
}

@(private = "file", require_results)
fk_format_key :: proc(sb: ^strings.Builder, vals: []string) -> (string, runtime.Allocator_Error) {
	if len(vals) == 1 { return vals[0], nil }
	strings.builder_reset(sb)
	for v in vals {
		if _, err := strings.write_u64(sb, u64(len(v))); err != nil { return "", err }
		if _, err := strings.write_byte(sb, ':'); err != nil { return "", err }
		if _, err := strings.write_string(sb, v); err != nil { return "", err }
	}
	return strings.to_string(sb^), nil
}

// Fills `vals` with the row's tuple over `src`, clearing absent slots so `vals` can be reused across rows.
@(private = "file")
fk_fill_tuple :: proc(src: Fk_Rows, row_idx: int, vals: []string) -> (complete, any_present: bool) {
	complete = true
	if src.stride > 0 {
		base := row_idx * src.stride
		for ci, j in src.col_idx {
			if ci >= 0 {
				if v, ok := src.flat[base + ci].?; ok {
					vals[j] = v
					any_present = true
					continue
				}
			}
			vals[j] = ""
			complete = false
		}
		return
	}
	row := src.maps[row_idx]
	for col, j in src.cols {
		if v, ok := fk_row_value(row, col); ok {
			vals[j] = v
			any_present = true
		} else {
			vals[j] = ""
			complete = false
		}
	}
	return
}

// Checks one foreign key, appending violations to `out`.
@(private = "file")
fk_check_one :: proc(
	out: ^[dynamic]Fk_Violation,
	fk: Foreign_Key,
	fk_idx: int,
	ref_src: Fk_Rows,
	ref_cols: []string,
	row_src: Fk_Rows,
	allocator: runtime.Allocator,
) -> runtime.Allocator_Error {
	n_cols := len(fk.columns)
	vals, verr := make([]string, n_cols, allocator)
	if verr != nil || len(vals) < n_cols {
		delete(vals, allocator)
		return .Out_Of_Memory
	}
	defer delete(vals, allocator)

	ref_set, rerr := make(map[string]struct{}, ref_src.nrows, allocator)
	if rerr != nil { return rerr }
	// Single-column keys borrow directly from the rows; composite keys are owned by `ref_set`.
	defer {
		if n_cols > 1 {
			for k in ref_set { delete(k, allocator) }
		}
		delete(ref_set)
	}

	sb: strings.Builder
	if n_cols > 1 { sb = strings.builder_make(allocator) }
	defer strings.builder_destroy(&sb)

	for row_idx in 0 ..< ref_src.nrows {
		complete, _ := fk_fill_tuple(ref_src, row_idx, vals)
		if !complete { continue }
		key, kerr := fk_format_key(&sb, vals)
		if kerr != nil { return kerr }
		if _, present := ref_set[key]; present { continue }
		stored := key
		if n_cols > 1 {
			cl, cerr := strings.clone(key, allocator)
			if cerr != nil || len(cl) < len(key) {
				delete(cl, allocator)
				return .Out_Of_Memory
			}
			stored = cl
		}
		if _, ierr := map_insert(&ref_set, stored, {}); ierr != nil {
			if n_cols > 1 { delete(stored, allocator) }
			return ierr
		}
	}

	for row_idx in 0 ..< row_src.nrows {
		complete, any_present := fk_fill_tuple(row_src, row_idx, vals)
		if !complete {
			if !fk.match_full || !any_present {
				// MATCH SIMPLE: any NULL/missing component passes.
				// MATCH FULL: all-NULL/missing passes; partial NULL fails.
				continue
			}
		} else {
			key, kerr := fk_format_key(&sb, vals)
			if kerr != nil { return kerr }
			if _, present := ref_set[key]; present { continue }
		}
		v_copy, cerr := slice.clone(vals, allocator)
		if cerr != nil || len(v_copy) < len(vals) {
			delete(v_copy, allocator)
			return .Out_Of_Memory
		}
		if _, aerr := append(out, Fk_Violation{
			fk_index    = fk_idx,
			name        = fk.name,
			ref_table   = fk.ref_table,
			row         = row_idx,
			columns     = fk.columns,
			ref_columns = ref_cols,
			values      = v_copy,
		}); aerr != nil {
			delete(v_copy, allocator)
			return aerr
		}
	}
	return nil
}

@(private = "file")
fk_destroy_out :: proc(out: ^[dynamic]Fk_Violation, a: runtime.Allocator) {
	for v in out^ { delete(v.values, a) }
	delete(out^)
}

@(private = "file")
fk_finish_out :: proc(out: ^[dynamic]Fk_Violation) -> []Fk_Violation {
	if len(out^) == 0 {
		delete(out^)
		return nil
	}
	shrink(out)
	return out[:]
}

@(private = "file")
fk_seen_add :: proc(seen: ^[dynamic]Fk_Seen_Key, fk: Foreign_Key, ref_cols: []string) -> (dup: bool, err: runtime.Allocator_Error) {
	for s in seen^ {
		if s.match_full == fk.match_full && ascii_eq_fold(s.ref_table, fk.ref_table) && fk_cols_eq_fold(s.columns, fk.columns) && fk_cols_eq_fold(s.ref_columns, ref_cols) {
			return true, nil
		}
	}
	_, err = append(seen, Fk_Seen_Key{ref_table = fk.ref_table, columns = fk.columns, ref_columns = ref_cols, match_full = fk.match_full})
	return false, err
}

// Checks every foreign key in `fks` against `rows` of the table
// `schema_name.table_name`, whose primary key is `self_pk`. `referenced`
// supplies other tables' rows by qualified or bare table name and may be
// nil. Violations are owned by the caller (`fk_violations_destroy`); on
// allocation failure no violations are returned.
@(require_results)
check_foreign_keys :: proc(
	fks: []Foreign_Key,
	schema_name: string,
	table_name: string,
	self_pk: []string,
	rows: []map[string]string,
	referenced: map[string][]map[string]string,
	allocator := context.allocator,
) -> ([]Fk_Violation, runtime.Allocator_Error) {
	out_dyn := make([dynamic]Fk_Violation, allocator)
	seen_dyn := make([dynamic]Fk_Seen_Key, allocator)
	defer delete(seen_dyn)

	for fk, fk_idx in fks {
		self_ref := is_self_reference(fk.ref_table, schema_name, table_name)
		ref_rows: []map[string]string
		ref_cols := fk.ref_columns
		if self_ref {
			ref_rows = rows
			if len(ref_cols) == 0 {
				ref_cols = self_pk
			}
		} else {
			found := false
			if referenced != nil {
				ref_rows, found = fk_referenced_rows(referenced, fk.ref_table)
			}
			if !found {
				continue // referenced data not supplied: skip, never a violation
			}
		}
		if len(ref_cols) == 0 || len(fk.columns) != len(ref_cols) {
			continue
		}
		dup, serr := fk_seen_add(&seen_dyn, fk, ref_cols)
		if serr != nil {
			fk_destroy_out(&out_dyn, allocator)
			return nil, serr
		}
		if dup { continue }
		ref_src := Fk_Rows{maps = ref_rows, nrows = len(ref_rows), cols = ref_cols}
		row_src := Fk_Rows{maps = rows, nrows = len(rows), cols = fk.columns}
		if err := fk_check_one(&out_dyn, fk, fk_idx, ref_src, ref_cols, row_src, allocator); err != nil {
			fk_destroy_out(&out_dyn, allocator)
			return nil, err
		}
	}
	return fk_finish_out(&out_dyn), nil
}

// Checks self-referencing foreign keys in `fks` over a flat row-major table (`cells` of stride `len(col_names)`),
// avoiding per-row maps. `nil` cells stand for NULL/missing; violations borrow cell strings and are freed by
// `fk_violations_destroy`.
@(require_results)
check_self_foreign_keys_flat :: proc(
	fks: []Foreign_Key,
	schema_name: string,
	table_name: string,
	self_pk: []string,
	col_names: []string,
	cells: []Maybe(string),
	allocator := context.allocator,
) -> ([]Fk_Violation, runtime.Allocator_Error) {
	stride := len(col_names)
	if stride == 0 || len(cells) < stride { return nil, nil }
	nrows := len(cells) / stride

	out_dyn := make([dynamic]Fk_Violation, allocator)
	seen_dyn := make([dynamic]Fk_Seen_Key, allocator)
	local_idx := make([dynamic]int, allocator)
	ref_idx := make([dynamic]int, allocator)
	defer {
		delete(seen_dyn)
		delete(local_idx)
		delete(ref_idx)
	}

	resolve_cols :: proc(dst: ^[dynamic]int, col_names, want: []string) -> runtime.Allocator_Error {
		clear(dst)
		for w in want {
			idx := -1
			for name, i in col_names {
				if ascii_eq_fold(name, w) {
					idx = i
					break
				}
			}
			if _, err := append(dst, idx); err != nil { return err }
		}
		return nil
	}

	for fk, fk_idx in fks {
		if !is_self_reference(fk.ref_table, schema_name, table_name) { continue }
		ref_cols := fk.ref_columns if len(fk.ref_columns) > 0 else self_pk
		if len(ref_cols) == 0 || len(fk.columns) != len(ref_cols) { continue }
		dup, serr := fk_seen_add(&seen_dyn, fk, ref_cols)
		if serr != nil {
			fk_destroy_out(&out_dyn, allocator)
			return nil, serr
		}
		if dup { continue }
		if rerr := resolve_cols(&ref_idx, col_names, ref_cols); rerr != nil {
			fk_destroy_out(&out_dyn, allocator)
			return nil, rerr
		}
		if lerr := resolve_cols(&local_idx, col_names, fk.columns); lerr != nil {
			fk_destroy_out(&out_dyn, allocator)
			return nil, lerr
		}
		ref_src := Fk_Rows{flat = cells, stride = stride, nrows = nrows, col_idx = ref_idx[:]}
		row_src := Fk_Rows{flat = cells, stride = stride, nrows = nrows, col_idx = local_idx[:]}
		if err := fk_check_one(&out_dyn, fk, fk_idx, ref_src, ref_cols, row_src, allocator); err != nil {
			fk_destroy_out(&out_dyn, allocator)
			return nil, err
		}
	}
	return fk_finish_out(&out_dyn), nil
}
