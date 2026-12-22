package bstury

import "base:runtime"
import "core:container/handle_map"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_typed "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Format-surface ops for `.bstury` canonical binary containers:
// write/write_to, multi-document write, schema check, typed unmarshal/marshal, and edit commit.

@(private = "file")
TAG :: "bstury"

@(private = "file")
write_err :: proc "contextless" (err: Error) -> ops_write.Error {
	#partial switch err.kind {
	case .None:          return nil
	case .Out_Of_Memory: return runtime.Allocator_Error.Out_Of_Memory
	case .Bad_Option:    return tape.Bad_Option{err.detail if len(err.detail) > 0 else "options"}
	case:                return ops_write.Refused{tape.ROOT, .Partial}
	}
}

@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.Bstury,
	opts := ops_write.Options{},
	sopts := Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (out: []u8, dropped: tape.Facts, err: ops_write.Error) {
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {}); cerr != nil {
		return nil, {}, cerr
	}
	if doc == nil {
		return nil, {}, tape.Bad_Option{"doc"}
	}
	blob, serr := save_document(doc, sopts, allocator)
	if serr.kind != .None {
		return nil, {}, write_err(serr)
	}
	return blob, {}, nil
}

@(require_results)
write_to :: proc(
	sink: io.Writer,
	doc: ^tape.Document,
	spec := Spec.Bstury,
	opts := ops_write.Options{},
	sopts := Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: ops_write.Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	blob, d, werr := write(doc, spec, opts, sopts, allocator)
	if werr != nil {
		return d, werr
	}
	defer delete(blob, allocator)
	_, ferr := io.write_full(sink, blob)
	return d, ferr if ferr != .None else nil
}

@(require_results)
write_documents :: proc(
	docs: []tape.Document,
	sopts := Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> (out: []u8, err: ops_write.Error) {
	blob, serr := save_documents(docs, sopts, allocator)
	if serr.kind != .None {
		return nil, write_err(serr)
	}
	return blob, nil
}

@(require_results)
write_documents_to :: proc(
	sink: io.Writer,
	docs: []tape.Document,
	sopts := Save_Options{preserve_styles = true, preserve_archive = true},
	allocator := context.allocator,
) -> ops_write.Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	blob, werr := write_documents(docs, sopts, allocator)
	if werr != nil {
		return werr
	}
	defer delete(blob, allocator)
	_, ferr := io.write_full(sink, blob)
	return ferr if ferr != .None else nil
}

@(require_results)
check :: proc(
	src: []u8,
	plan: ^schema_check.Plan,
	spec := Spec.Bstury,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
) -> schema_check.Result {
	return schema_check.check_via_build(src, plan, spec, opts, sink, allocator, build)
}

@(require_results)
unmarshal :: proc(
	src: []u8,
	target: ^$T,
	spec := Spec.Bstury,
	read := ops_typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
) -> tape.Error {
	return ops_typed.read_via_build(src, target, T, spec, &SPEC_FORMATS, tape.FORMAT_ID_BSTURY, TAG, read, opts, allocator, build, number_value)
}

@(private = "file")
marshal_emit :: proc(w: ^ops_write.Token_Tape, v: rawptr, Ti: typeid, p: ^ops_typed.Plan, a: runtime.Allocator) -> (ops_write.Error, tape.Error) {
	return ops_typed.marshal(v, Ti, TAG, p, w, ops_write.token_tape_take, a)
}

@(require_results)
marshal :: proc(
	value: ^$T,
	spec := Spec.Bstury,
	opts := ops_write.Options{},
	plan: ^ops_typed.Plan = nil,
	allocator := context.allocator,
) -> (out: []u8, err: ops_write.Error) {
	sopts := Save_Options{preserve_styles = true, preserve_archive = true}
	return ops_write.marshal_via_token_tape({}, false, value, T, spec, opts, {}, sopts, plan, allocator, marshal_emit, write, write_to)
}

@(require_results)
marshal_to :: proc(
	sink: io.Writer,
	value: ^$T,
	spec := Spec.Bstury,
	opts := ops_write.Options{},
	plan: ^ops_typed.Plan = nil,
	allocator := context.allocator,
) -> ops_write.Error {
	sopts := Save_Options{preserve_styles = true, preserve_archive = true}
	_, err := ops_write.marshal_via_token_tape(sink, true, value, T, spec, opts, {}, sopts, plan, allocator, marshal_emit, write, write_to)
	return err
}

@(private = "file")
overlay_has_raw :: proc "contextless" (ov: ^edit.Overlay) -> bool {
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if n.state == .Replaced && n.val.kind == .Raw {
			return true
		}
	}
	return false
}

// Rebuilds valid `Markup_Scope` entries for a materialized XML/HTML document by scanning its
// sorted `.Attribute` (`xmlns` / `xmlns:*`) and `.Namespace` facts.
@(private = "file")
rebuild_markup_scopes :: proc(doc: ^tape.Document, allocator: runtime.Allocator) -> (scopes: [dynamic]tape.Markup_Scope, ok: bool) {
	scopes.allocator = allocator
	if doc == nil || len(doc.facts) == 0 {
		return scopes, true
	}
	stack := make([dynamic]u32, 0, 16, allocator)
	defer delete(stack)
	last_node := tape.NO_NODE
	for f in doc.facts {
		if f.node == tape.NO_NODE || f.node == last_node || int(f.node) >= len(doc.nodes) {
			continue
		}
		declares := f.kind == .Namespace
		if !declares && f.kind == .Attribute {
			aname := string(tape.span_bytes(doc, f.lo, u32(f.spelling)))
			if aname == "xmlns" || (len(aname) > 6 && aname[:6] == "xmlns:") {
				declares = true
			}
		}
		if !declares {
			continue
		}
		last_node = f.node
		for len(stack) > 0 && scopes[stack[len(stack) - 1]].end <= f.node {
			pop(&stack)
		}
		parent := stack[len(stack) - 1] if len(stack) > 0 else tape.NO_SCOPE
		end := tape.node_after(doc, f.node)
		idx := u32(len(scopes))
		if _, aerr := append(&scopes, tape.Markup_Scope{node = f.node, end = end, parent = parent}); aerr != nil {
			delete(scopes)
			return nil, false
		}
		if _, aerr := append(&stack, idx); aerr != nil {
			delete(scopes)
			return nil, false
		}
	}
	return scopes, true
}

@(private = "file")
BSTURY_COMMIT_SEMANTIC_FLAGS :: tape.Doc_Flags {
	.Dates,
	.Templates,
	.Formulas,
	.Missing_Cached_Formulas,
	.Merged_Cells,
	.Styled_Cells,
	.Hidden_Content,
	.Tables,
	.Defined_Names,
	.Auto_Filter,
	.Preserve_Float,
	.Dsv_Text_Coerce,
}

// Folds canonical date `.Tag` facts (and `.Template_Syntax` facts) emitted by
// `edit.materialize_subtree` back into node spellings so `DOC_FLAG_DATES`, `STYLE_DATED`,
// and `DOC_FLAG_TEMPLATES` survive edits without extra synthetic facts.
@(private = "file")
fold_canonical_facts :: proc(doc: ^tape.Document) {
	if doc == nil || len(doc.facts) == 0 {
		return
	}
	w := 0
	folded_date := false
	folded_tmpl := false
	rem_present: tape.Facts
	for f in doc.facts {
		folded := false
		if f.node != tape.NO_NODE && int(f.node) < len(doc.nodes) {
			tok := &doc.nodes[f.node]
			if f.kind == .Tag && tok.kind == .String && tok.role == .Value && tok.spelling & tape.TEXT_STYLE == 0 {
				tag_str := string(tape.fact_body(doc, f))
				dk := tape.date_kind_from_tag(tag_str, aliases = false)
				if dk == .None && tag_str == "date-offset" {
					dk = .Datetime
				}
				if dk != .None {
					tok.spelling |= tape.date_bits(dk)
					doc.flags += {.Dates}
					folded_date = true
					folded = true
				}
			} else if f.kind == .Template_Syntax && f.value_at != 0 && tok.kind == .String && tok.role == .Value {
				tok.spelling |= tape.SPELLING_TEMPLATE
				doc.flags += {.Templates}
				folded_tmpl = true
				folded = true
			}
		}
		if !folded {
			doc.facts[w] = f
			w += 1
			rem_present += {f.kind}
		}
	}
	if w != len(doc.facts) {
		doc.facts = doc.facts[:w]
		doc.present = rem_present
		if folded_date { doc.present += {.Tag} }
		if folded_tmpl { doc.present += {.Template_Syntax} }
	}
}

@(private = "file")
Packed_Tabular_Doc :: struct {
	doc:       tape.Document,
	nodes:     []tape.Node,
	counts:    []tape.Child_Count,
	facts:     []tape.Fact,
	tables:    [1]tape.Table,
	keys:      []tape.Node,
	key_src:   [dynamic]u8,
	ext:       tape.Doc_Ext,
	allocator: runtime.Allocator,
}

@(private = "file")
packed_tabular_destroy :: proc(p: ^Packed_Tabular_Doc) {
	if len(p.nodes) > 0  { delete(p.nodes, p.allocator) }
	if len(p.counts) > 0 { delete(p.counts, p.allocator) }
	if len(p.facts) > 0  { delete(p.facts, p.allocator) }
	if len(p.keys) > 0   { delete(p.keys, p.allocator) }
	delete(p.key_src)
	p^ = {}
}

// Packs a materialized array-of-objects document back into canonical tabular layout (keys moved
// into `Tabular_Ext.keys`, row objects containing only scalar value tokens) when every row is a
// flat object with the same key sequence, or a 0-row array preserving `base_tab` headers.
@(private = "file")
try_pack_materialized_tabular :: proc(
	out: ^Packed_Tabular_Doc,
	mat: ^tape.Document,
	base_doc: ^tape.Document,
	base_tab: tape.Tabular_Ext,
	allocator: runtime.Allocator,
) -> bool {
	out^ = {}
	if mat == nil || len(mat.nodes) == 0 || mat.nodes[0].kind != .Array {
		return false
	}
	out.allocator = allocator
	if len(mat.nodes) == 1 {
		if len(mat.facts) > 0 {
			return false
		}
		if len(base_tab.tables) != 1 || base_tab.tables[0].keys_n == 0 ||
		   u64(base_tab.tables[0].keys_lo) + u64(base_tab.tables[0].keys_n) > u64(len(base_tab.keys)) {
			return false
		}
		tbl := base_tab.tables[0]
		ncols := int(tbl.keys_n)
		nodes, nerr := make([]tape.Node, 1, allocator)
		if nerr != nil { return false }
		keys, kerr := make([]tape.Node, ncols, allocator)
		if kerr != nil { delete(nodes, allocator); return false }
		ksrc := make([dynamic]u8, 0, ncols * 16, allocator)
		scratch := make([dynamic]u8, 0, 64, allocator)
		defer delete(scratch)
		for c in 0 ..< ncols {
			bk := base_tab.keys[int(tbl.keys_lo) + c]
			if bk.spelling & tape.SPELLING_PLACED != 0 {
				keys[c] = bk
			} else {
				ks, st := tape.decode_text_into(base_doc, bk, &scratch)
				if st != .Ok {
					delete(ksrc); delete(keys, allocator); delete(nodes, allocator)
					return false
				}
				lo := u64(len(ksrc))
				if _, aerr := append(&ksrc, ..(transmute([]u8)ks)); aerr != nil {
					delete(ksrc); delete(keys, allocator); delete(nodes, allocator)
					return false
				}
				sp := bk.spelling &~ tape.SPELLING_DECODE
				keys[c] = {lo = lo, n = u32(len(ks)), kind = bk.kind, role = .Key, spelling = sp}
			}
		}
		nodes[0] = {lo = 0, n = 1, kind = .Array, role = .Value, spelling = 0}
		out.nodes = nodes
		out.keys = keys
		out.key_src = ksrc
		out.tables[0] = tape.Table {
			node      = tape.ROOT,
			keys_lo   = 0,
			keys_n    = u32(ncols),
			first_row = 0,
			width     = 0,
		}
		out.ext = tape.Doc_Ext {
			format = tape.Tabular_Ext {
				tables  = out.tables[:],
				keys    = out.keys,
				dups    = base_tab.dups,
				options = base_tab.options,
			},
		}
		out.doc = mat^
		out.doc.src = out.key_src[:]
		out.doc.nodes = out.nodes
		out.doc.counts = nil
		out.doc.root_close = u64(len(out.key_src))
		out.doc.ext = &out.ext
		return true
	}

	// Pass 1: Verify every root element is a flat object with identical key names & count.
	nrows := 0
	ncols := -1
	first_row_start := 0
	idx := u32(1)
	total := u32(len(mat.nodes))
	for idx < total {
		rt := mat.nodes[idx]
		if rt.kind != .Object || rt.role != .Value || rt.n < 1 || idx + rt.n > total {
			return false
		}
		body := int(rt.n) - 1
		if body == 0 || (body & 1) != 0 {
			return false
		}
		row_cols := body / 2
		if ncols < 0 {
			ncols = row_cols
			first_row_start = int(idx) + 1
		} else if row_cols != ncols {
			return false
		}
		p := int(idx) + 1
		for c in 0 ..< row_cols {
			kt := mat.nodes[p]
			vt := mat.nodes[p + 1]
			if kt.role != .Key || vt.role != .Value || vt.kind == .Object || vt.kind == .Array {
				return false
			}
			if nrows > 0 {
				fb, kb: [48]u8 = ---, ---
				fk, fok := key_text_of(mat.src, mat.nodes[first_row_start + c * 2], &fb)
				ck, cok := key_text_of(mat.src, kt, &kb)
				if !fok || !cok || fk != ck {
					return false
				}
			}
			p += 2
		}
		nrows += 1
		idx += rt.n
	}
	if nrows == 0 || ncols <= 0 {
		return false
	}

	// Verify any remaining facts attach only to root, row objects, cell values, or NO_NODE
	// (never to row keys, which are hoisted into `Tabular_Ext.keys`).
	src_stride := 1 + 2 * ncols
	if len(mat.facts) > 0 {
		for f in mat.facts {
			if f.node == tape.NO_NODE || f.node == tape.ROOT {
				continue
			}
			if int(f.node) >= len(mat.nodes) {
				return false
			}
			off := (int(f.node) - 1) % src_stride
			if off > 0 && (off & 1) == 1 {
				return false
			}
		}
	}

	// Pass 2: Build compact tabular nodes array and `Tabular_Ext`.
	stride := ncols + 1
	out_n := 1 + nrows * stride
	nodes, nerr := make([]tape.Node, out_n, allocator)
	if nerr != nil { return false }
	keys, kerr := make([]tape.Node, ncols, allocator)
	if kerr != nil { delete(nodes, allocator); return false }
	want_ov := (1 if u32(nrows) >= u32(tape.MAX_CHILDREN) else 0) + (nrows if u32(ncols) >= u32(tape.MAX_CHILDREN) else 0)
	counts: []tape.Child_Count
	if want_ov > 0 {
		cs, cerr := make([]tape.Child_Count, want_ov, allocator)
		if cerr != nil { delete(keys, allocator); delete(nodes, allocator); return false }
		counts = cs
	}
	facts: []tape.Fact
	if len(mat.facts) > 0 {
		fs, ferr := make([]tape.Fact, len(mat.facts), allocator)
		if ferr != nil {
			if len(counts) > 0 { delete(counts, allocator) }
			delete(keys, allocator); delete(nodes, allocator)
			return false
		}
		for f, fi in mat.facts {
			nf := f
			if f.node != tape.NO_NODE && f.node != tape.ROOT {
				rel := int(f.node) - 1
				r := rel / src_stride
				off := rel % src_stride
				if off == 0 {
					nf.node = tape.Node_Index(1 + r * stride)
				} else {
					c := (off - 2) / 2
					nf.node = tape.Node_Index(1 + r * stride + 1 + c)
				}
			}
			fs[fi] = nf
		}
		facts = fs
	}
	for c in 0 ..< ncols {
		keys[c] = mat.nodes[first_row_start + c * 2]
	}
	nodes[0] = {lo = 0, n = u32(out_n), kind = .Array, role = .Value, spelling = u16(min(u32(nrows), u32(tape.MAX_CHILDREN)))}
	ci := 0
	if u32(nrows) >= u32(tape.MAX_CHILDREN) {
		counts[ci] = {node = tape.ROOT, count = u32(nrows)}
		ci += 1
	}
	row_tok := tape.Node{lo = 0, n = u32(stride), kind = .Object, role = .Value, spelling = u16(min(u32(ncols), u32(tape.MAX_CHILDREN)))}
	idx = 1
	for r in 0 ..< nrows {
		dst_r := 1 + r * stride
		nodes[dst_r] = row_tok
		if u32(ncols) >= u32(tape.MAX_CHILDREN) {
			counts[ci] = {node = tape.Node_Index(dst_r), count = u32(ncols)}
			ci += 1
		}
		p := int(idx) + 1
		for c in 0 ..< ncols {
			nodes[dst_r + 1 + c] = mat.nodes[p + 1]
			p += 2
		}
		idx += mat.nodes[idx].n
	}
	out.nodes = nodes
	out.counts = counts
	out.facts = facts
	out.keys = keys
	out.tables[0] = tape.Table {
		node      = tape.ROOT,
		keys_lo   = 0,
		keys_n    = u32(ncols),
		first_row = 1,
		width     = u32(ncols),
	}
	out.ext = tape.Doc_Ext {
		format = tape.Tabular_Ext {
			tables  = out.tables[:],
			keys    = out.keys,
			dups    = base_tab.dups,
			options = base_tab.options,
		},
	}
	out.doc = mat^
	out.doc.nodes = out.nodes
	out.doc.counts = out.counts
	out.doc.facts = out.facts
	out.doc.ext = &out.ext
	return true
}

// Commits an `edit.Overlay` targeting `.bstury` by materializing the edited document and re-encoding it
// losslessly (preserving styles, facts, `doc.ext`, and provenance metadata).
@(require_results)
commit :: proc(
	want_doc: bool,
	ov: ^edit.Overlay,
	spec: Spec,
	opts: edit.Options,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	if spec != .Bstury {
		return {}, {}, tape.Bad_Option{"spec"}
	}
	if ov == nil || ov.base == nil {
		return {}, {}, tape.Bad_Option{"overlay"}
	}
	if overlay_has_raw(ov) {
		return {}, {}, edit.refuse(.Unsupported, "raw literal edits cannot be committed to binary .bstury")
	}
	root_h, rerr := edit.ensure_root(ov)
	if rerr != nil {
		return {}, {}, rerr
	}
	mopts := edit.Materialize_Options {
		flags          = {.Attributes, .Include_Root_Comments, .Include_Root_Foot},
		preserve_plain = true,
	}
	mat, merr := edit.materialize_subtree(ov, root_h, tape.ROOT, mopts, allocator)
	if merr != nil {
		return {}, {}, merr
	}
	defer tape.destroy_document(&mat)

	// Preserve semantic flags, fold canonical date/template facts back into spellings,
	// and preserve format dups/caps and `doc.ext` across materialization.
	mat.flags |= ov.base.flags & BSTURY_COMMIT_SEMANTIC_FLAGS
	fold_canonical_facts(&mat)
	orig_mat_fmt := mat.format
	mat_fmt: tape.Format
	if orig_mat_fmt != nil && ov.base.format != nil {
		mat_fmt = orig_mat_fmt^
		mat_fmt.dups = ov.base.format.dups
		mat_fmt.caps = ov.base.format.caps - {.Binary}
		mat.format = &mat_fmt
	}
	defer mat.format = orig_mat_fmt

	orig_mat_ext := mat.ext
	rebuilt_scopes: [dynamic]tape.Markup_Scope
	defer delete(rebuilt_scopes)
	tmp_ext: tape.Doc_Ext
	use_tmp_ext := false
	base_tab: tape.Tabular_Ext
	has_base_tab := false
	if orig_mat_ext != nil {
		tmp_ext.tag_numbers = orig_mat_ext.tag_numbers
		use_tmp_ext = true
	}
	if ov.base.ext != nil {
		be := ov.base.ext
		tmp_ext.origin = be.origin
		// Never copy a stale unedited spreadsheet archive onto a dirty direct `.bstury` commit;
		// spreadsheet edits that preserve the archive must go through `sheet.commit`.
		if !ov.dirty {
			tmp_ext.sheet = be.sheet
			tmp_ext.sheet.archive_mode = .Borrowed
		}
		tmp_ext.container_origin_format = be.container_origin_format
		tmp_ext.container_origin_framing = be.container_origin_framing
		tmp_ext.container_compression = be.container_compression
		switch f in be.format {
		case tape.Html_Ext:
			tmp_ext.format = tape.Html_Ext{infer = f.infer, scripting = f.scripting}
		case tape.Tabular_Ext:
			tmp_ext.format = tape.Tabular_Ext{dups = f.dups, options = f.options}
			base_tab = f
			has_base_tab = true
		case tape.Markup_Ext:
			sok: bool
			rebuilt_scopes, sok = rebuild_markup_scopes(&mat, allocator)
			if !sok {
				return {}, {}, runtime.Allocator_Error.Out_Of_Memory
			}
			tmp_ext.format = tape.Markup_Ext{scopes = rebuilt_scopes[:], whole = f.whole}
			if f.whole || len(rebuilt_scopes) > 0 {
				mat.present += {.Namespace}
			}
		case nil:
		}
		use_tmp_ext = true
	}
	if .Namespace in ov.base.present {
		mat.present += {.Namespace}
	}
	if use_tmp_ext {
		mat.ext = &tmp_ext
	}
	defer mat.ext = orig_mat_ext

	sopts := Save_Options {
		preserve_styles  = true,
		preserve_archive = !ov.dirty,
		exact_numbers    = true,
	}
	if ov.base.ext != nil && (ov.base.ext.container_origin_format != 0 || ov.base.ext.container_origin_framing != 0 || ov.base.ext.container_compression != 0) {
		sopts.origin_format_id = ov.base.ext.container_origin_format
		if ov.base.ext.container_origin_framing <= u8(Framing.Concatenated) {
			sopts.origin_framing = Framing(ov.base.ext.container_origin_framing)
		}
		if ov.base.ext.container_compression <= u8(Compression.Zstd) {
			sopts.compression = Compression(ov.base.ext.container_compression)
		}
	} else if .Owns_Src not_in ov.base.flags {
		if info, perr := peek(ov.base.src); perr.kind == .None {
			sopts.origin_format_id = info.origin_format_id
			sopts.origin_framing = info.origin_framing
			sopts.compression = info.codec
		}
	}

	save_target := &mat
	packed_tab: Packed_Tabular_Doc
	has_packed_tab := false
	defer if has_packed_tab { packed_tabular_destroy(&packed_tab) }
	if has_base_tab {
		if try_pack_materialized_tabular(&packed_tab, &mat, ov.base, base_tab, allocator) {
			packed_tab.ext.origin = tmp_ext.origin
			packed_tab.ext.sheet = tmp_ext.sheet
			packed_tab.ext.container_origin_format = tmp_ext.container_origin_format
			packed_tab.ext.container_origin_framing = tmp_ext.container_origin_framing
			packed_tab.ext.container_compression = tmp_ext.container_compression
			packed_tab.doc.ext = &packed_tab.ext
			has_packed_tab = true
			save_target = &packed_tab.doc
		}
	}

	blob, serr := save_document(save_target, sopts, allocator)
	if serr.kind != .None {
		return {}, {}, edit.convert_write_error(write_err(serr), ops_write.Refused, "cannot encode edited .bstury document")
	}
	res = edit.Commit_Result {
		bytes     = blob,
		allocator = allocator,
	}
	if want_doc {
		ld, lerr := load_document(blob, {limits = limits_from_budget(opts.budget), borrow = !opts.own_src}, allocator)
		if lerr.kind != .None {
			edit.destroy_commit_result(&res)
			return {}, {}, edit.refuse(.Invalid_Result, "re-reading committed .bstury document failed")
		}
		return ld.document, res, nil
	}
	return {}, res, nil
}
