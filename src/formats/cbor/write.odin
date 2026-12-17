package cbor

import "base:runtime"
import "core:io"
import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// CBOR's writer: the layout of a document's values as an item of `spec`, and the spelling of its scalars. `.Cbor`
// copies a whole CBOR document verbatim where it can; `.Preferred`, `.Deterministic` and `.Length_First` write every
// head in its shortest form, every float in its narrowest form (RFC 8949 section 4.1), and every container with a
// definite length. `.Deterministic` and `.Length_First` write each map's members in the order of their keys'
// encodings (length-first, then byte order for text keys) and refuse repeated keys. A number past 64 bits with an
// integer value is a bignum, a byte string is a byte string, and every other scalar is the text of its value. A tag of
// a CBOR document is kept on its value.

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Refused :: write.Refused

// Writes value `opts.node` of `doc`, a document of any format, as an item of `spec` in a buffer from `allocator` that
// the caller owns. Returns the kinds of the facts `doc` holds that the item does not: every kind but `.Tag`, and the
// tags of a document that is no CBOR's. A value with no CBOR spelling is `Refused` with its node: a number that is no
// integer past 64 bits, and under `.Deterministic` and `.Length_First` a key that is no text or a repeated key. A
// partial container is `Refused{.Partial}`.
write :: proc(doc: ^tape.Document, spec := Spec.Cbor, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// `write` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. A sink with no procedure is
// `Bad_Option{"sink"}`. On a refusal or a failed sink the sink may hold a prefix of the item.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Cbor, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private)
check_cbor_write_opts :: #force_inline proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	return write.check_options(spec, u8(max(Spec)), opts, {.Sort_Keys, .Node})
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if err := check_cbor_write_opts(spec, opts); err != nil {
		return {}, err
	}
	target := Spec(spec)
	strict := target != .Cbor
	if text, whole := verbatim_item(doc, target, opts); whole {
		write.put(out, text)
		return doc.present - {.Tag_Number}, out.err
	}
	ordered := target == .Deterministic || target == .Length_First
	is_cbor := read_as_cbor(doc)
	tabular := doc.ext != nil && doc.ext.format != nil
	has_facts := doc.present & {.Tag_Number, .Tag} != {}
	// Plain non-tabular, non-held writes with no tags to emit bypass `write.Tree` completely:
	// unsorted writes stream `doc.nodes` linearly in preorder; sorted writes sort objects in-place on stack.
	if !tabular && !has_facts && .Held not_in doc.flags && (opts.node == tape.ROOT || doc.present == {}) && (is_cbor || (doc.format != nil && doc.format.number != nil)) {
		if !ordered && !opts.sort_keys {
			switch {
			case is_cbor && strict:  return write_preorder_plain(out, doc, opts.node, true, true, allocator)
			case is_cbor && !strict: return write_preorder_plain(out, doc, opts.node, false, true, allocator)
			case strict:             return write_preorder_plain(out, doc, opts.node, true, false, allocator)
			case:                    return write_preorder_plain(out, doc, opts.node, false, false, allocator)
			}
		}
		if ordered {
			if is_cbor {
				return write_sorted_plain(out, doc, opts.node, true, true, true, allocator)
			}
			return write_sorted_plain(out, doc, opts.node, true, true, false, allocator)
		}
		switch {
		case is_cbor && strict:  return write_sorted_plain(out, doc, opts.node, true, false, true, allocator)
		case is_cbor && !strict: return write_sorted_plain(out, doc, opts.node, false, false, true, allocator)
		case strict:             return write_sorted_plain(out, doc, opts.node, true, false, false, allocator)
		case:                    return write_sorted_plain(out, doc, opts.node, false, false, false, allocator)
		}
	}
	w: write.Tree
	frames: write.Tree_Frames = ---
	if e := write.tree_start(&w, doc, opts, {.Tag_Number, .Tag}, allocator, frames[:]); e != nil {
		return {}, e
	}
	w.sort_keys, w.length_first, w.no_dups = w.sort_keys || ordered, ordered, ordered
	facts, tables := write.tree_facts(&w), write.tree_tables(&w)
	lost: tape.Facts
	switch {
	case facts && tables: write_steps(out, &w, strict, ordered, is_cbor, &lost, true, true)
	case facts: write_steps(out, &w, strict, ordered, is_cbor, &lost, true, false)
	case tables: write_steps(out, &w, strict, ordered, is_cbor, &lost, false, true)
	case: write_steps(out, &w, strict, ordered, is_cbor, &lost, false, false)
	}
	dropped := write.tree_end(&w) + lost
	if w.err == nil {
		w.err = out.err
	}
	return dropped, w.err
}

// The source of a document read whole from CBOR when its source spec already satisfies `target`: `.Cbor` accepts any
// CBOR spec, any spec accepts itself, and `.Preferred` accepts both deterministic specs. False for partial, tabular,
// held, dropped, subtree, or sorted writes.
@(private = "file")
verbatim_item :: proc "contextless" (doc: ^tape.Document, target: Spec, opts: Write_Options) -> (text: []u8, whole: bool) {
	if !read_as_cbor(doc) || opts.node != tape.ROOT || opts.sort_keys || len(doc.nodes) == 0 {
		return nil, false
	}
	src_spec := Spec(doc.format.id - ID)
	if !(target == .Cbor || src_spec == target || (target == .Preferred && src_spec > .Preferred)) {
		return nil, false
	}
	root := doc.nodes[0]
	needs_root_tag := root.kind == .Number && (root.spelling & tape.NUMBER_KIND) >= NUMBER_BIG
	return binary.verbatim_root(doc, {.Owns_Src, .Mapped_Nodes}, needs_root_tag, bounds)
}

@(private)
write_steps :: proc(out: ^write.Out, w: ^write.Tree, strict, ordered, is_cbor: bool, lost: ^tape.Facts, $FACTS, $TABLES: bool) {
	for {
		s := write.tree_next(w, FACTS, TABLES)
		if s.kind == .Done {
			return
		}
		if s.kind == .Close {
			continue
		}
		when TABLES {
			if s.cell {
				k, ok := write.step_key_text(w, s)
				if !ok {
					return
				}
				put_head(out, 3, u64(len(k)))
				write.put(out, transmute([]u8)k)
			}
		}
		if s.key != tape.NO_NODE {
			if (!is_cbor && !valid_cbor_key(w.doc, s.key, ordered)) || (ordered && w.nodes[s.key].kind != .String && w.nodes[s.key].kind != .Plain) {
				w.err = write.Refused{s.key, .No_Spelling}
				return
			}
			if !put_scalar(out, w, s.key, strict, false) {
				return
			}
		}
		norm_buf: [128]u8 = ---
		norm_n := 0
		folded_tag_emitted := false
		when FACTS {
			norm_n, folded_tag_emitted = put_node_tags(out, w, s, strict, is_cbor, lost, norm_buf[:])
		}
		if s.kind == .Open {
			node := w.nodes[s.node]
			count := write.tree_open_count(w, s.node, node)
			if count < 0 {
				w.err = write.Refused{s.node, .Partial}
				return
			}
			put_head(out, 5 if node.kind == .Object else 4, u64(count))
		} else if norm_n > 0 {
			put_head(out, 3, u64(norm_n))
			write.put(out, norm_buf[:norm_n])
		} else if !put_scalar(out, w, s.node, strict, folded_tag_emitted) {
			return
		}
	}
}

// Reports whether `at` can be spelled as a valid CBOR map key (64-bit integer, byte string, or text string; text only when `ordered`).
@(private)
valid_cbor_key :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, ordered: bool) -> bool #no_bounds_check {
	n := doc.nodes[at]
	if n.kind == .String || n.kind == .Plain {
		return true
	}
	if ordered {
		return false
	}
	if n.kind == .Bytes {
		return true
	}
	if n.kind == .Number {
		nv, ok := tape.node_number(doc, at)
		return ok && (nv.kind == .Int || nv.kind == .Uint)
	}
	return false
}

// Reports whether non-CBOR `.Tag_Number` `tag` fits the CBOR encoding of `at` without violating `tags.odin` or folding non-CBOR data.
@(private = "file")
foreign_tag_fits :: proc(w: ^write.Tree, at: tape.Node_Index, tag: u64, innermost: bool, text: ^string, have_text: ^bool) -> bool {
	k := w.nodes[at].kind
	switch tag {
	case 0:
		if !innermost || (k != .String && k != .Plain) {
			return false
		}
		if !have_text^ {
			have_text^ = true
			text^, _ = write.text_of(w, at)
		}
		return spell.is_date_time(text^)
	case 1:
		if !innermost || k != .Number {
			return false
		}
		nv, ok := tape.node_number(w.doc, at)
		return ok && nv.kind != .Wide
	case 2, 3, 4, 5:
		return false
	case 24:
		return innermost && k == .Bytes
	}
	return true
}

// Writes the tags of node `s`: spelled dates (`.Dates`), `.Tag_Number` facts (via `tape.fact_number`), and text `.Tag`
// facts CBOR spells. Under `strict` on a CBOR-read folded number (tags 2..5), the innermost `.Tag_Number` is skipped
// because `put_cbor_folded` writes its preferred tag or collapses it to an integer. Records dropped kinds in `lost`.
// `folded_tag_emitted` reports whether a `.Tag_Number` fact was emitted for a non-strict CBOR folded number.
@(private = "file")
put_node_tags :: proc(out: ^write.Out, w: ^write.Tree, s: write.Step, strict, is_cbor: bool, lost: ^tape.Facts, norm_buf: []u8) -> (norm_n: int, folded_tag_emitted: bool) {
	doc := w.doc
	d := tape.date_kind(doc, s.node)
	if d == .None && len(s.facts) == 0 {
		return 0, false
	}
	text: string
	have_text := false
	node_text_lazy :: #force_inline proc(w: ^write.Tree, at: tape.Node_Index, text: ^string, have: ^bool) -> string {
		if !have^ {
			have^ = true
			if w.nodes[at].kind <= .Plain && w.nodes[at].kind != .Null {
				text^, _ = write.text_of(w, at)
			}
		}
		return text^
	}
	date_emitted := false
	if d != .None {
		if tt, ok := text_tag_of(tape.DATE_NAMES[d]); ok {
			tarr := [1]Text_Tag{tt}
			txt := node_text_lazy(w, s.node, &text, &have_text)
			if put_text_tags(out, tarr[:], txt) >= 1 {
				date_emitted = true
			} else if nn, ht, ho, nok := spell.normalize_yaml_timestamp(norm_buf, txt); nok && ((d == .Datetime && ht && ho) || (d == .Local_Date && !ht)) {
				put_head(out, 6, 0 if d == .Datetime else FULL_DATE_TAG)
				norm_n = nn
				date_emitted = true
			} else {
				lost^ += {.Tag}
			}
		} else {
			lost^ += {.Tag}
		}
	}
	folded_node := is_cbor && is_cbor_folded(w.nodes[s.node])
	skip := -1
	if folded_node && strict {
		for i := len(s.facts) - 1; i >= 0; i -= 1 {
			if s.facts[i].kind == .Tag_Number {
				skip = i
				break
			}
		}
	}
	for f, i in s.facts {
		#partial switch f.kind {
		case .Tag_Number:
			if i == skip {
				continue
			}
			num, ok := tape.fact_number(doc, f)
			if !ok {
				lost^ += {.Tag_Number}
				continue
			}
			switch num.kind {
			case .Int:
				if i64(num.bits) < 0 {
					if date_emitted && i64(num.bits) == -1 {
						date_emitted = false
					} else {
						lost^ += {.Tag_Number}
					}
				} else {
					if !is_cbor {
						innermost := !date_emitted
						for j := i + 1; innermost && j < len(s.facts); j += 1 {
							if s.facts[j].kind == .Tag_Number || s.facts[j].kind == .Tag {
								innermost = false
							}
						}
						if !foreign_tag_fits(w, s.node, num.bits, innermost, &text, &have_text) {
							if innermost && (num.bits == 2 || num.bits == 3) && w.nodes[s.node].kind == .Number {
								t_num := node_text_lazy(w, s.node, &text, &have_text)
								if n_val, nok := tape.node_number(doc, s.node); nok {
									if is_bn, bok := classify_bignum(n_val, t_num); bok && is_bn {
										neg := len(t_num) > 0 && t_num[0] == '-'
										if (num.bits == 3) == neg {
											continue
										}
									}
								}
							}
							lost^ += {.Tag_Number}
							continue
						}
					}
					put_head(out, 6, num.bits)
					if folded_node {
						folded_tag_emitted = true
					}
				}
			case .Uint:
				if !is_cbor {
					innermost := !date_emitted
					for j := i + 1; innermost && j < len(s.facts); j += 1 {
						if s.facts[j].kind == .Tag_Number || s.facts[j].kind == .Tag {
							innermost = false
						}
					}
					if !foreign_tag_fits(w, s.node, num.bits, innermost, &text, &have_text) {
						lost^ += {.Tag_Number}
						continue
					}
				}
				put_head(out, 6, num.bits)
				if folded_node {
					folded_tag_emitted = true
				}
			case .Float, .Wide:
				lost^ += {.Tag_Number}
			}
		case .Tag:
			if f.n == 0 {
				continue
			}
			if tt, ok := text_tag_of(string(tape.span_bytes(doc, f.lo, f.n))); ok {
				if date_emitted && tt.kind == .Timestamp {
					continue
				}
				tarr := [1]Text_Tag{tt}
				txt := node_text_lazy(w, s.node, &text, &have_text)
				if put_text_tags(out, tarr[:], txt) < 1 {
					if tt.kind == .Timestamp && norm_n == 0 {
						if nn, ht, ho, nok := spell.normalize_yaml_timestamp(norm_buf, txt); nok && (!ht || ho) {
							put_head(out, 6, 0 if ht else FULL_DATE_TAG)
							norm_n = nn
							continue
						}
					}
					lost^ += {.Tag}
				}
			} else {
				lost^ += {.Tag}
			}
		}
	}
	return norm_n, folded_tag_emitted
}

// Whether CBOR number node `t` is a tag-folded number (bignum, decimal fraction or bigfloat).
@(private = "file")
is_cbor_folded :: #force_inline proc "contextless" (t: tape.Node) -> bool {
	if t.kind != .Number || t.n == 0 {
		return false
	}
	switch t.spelling & tape.NUMBER_KIND {
	case NUMBER_BIG, NUMBER_BIG_NEGATIVE, NUMBER_DECIMAL, NUMBER_BIGFLOAT:
		return true
	}
	return false
}

// Whether `doc` was read from CBOR, so its tag facts and number bytes are CBOR heads.
@(private)
read_as_cbor :: #force_inline proc "contextless" (doc: ^tape.Document) -> bool {
	return doc.format != nil && doc.format.id >= ID && doc.format.id < ID + tape.Format_Id(len(Spec))
}
