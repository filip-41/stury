package tape

import "base:runtime"
import "stury:lib/base/spell"

// A path is a sequence of steps from a root value to target values, followed during a streaming read or document query.

// Selects an object member by its decoded key name.
Name :: distinct string

// Selects an array element by position; negative indices count from the end.
Index :: distinct int

// Selects every member of an object or element of an array, or the first `limit` children in source order.
// Under `.Last`, an object member is not final until the object closes, so `limit` only truncates objects under `.First`.
// Whole-path answer limits (like jq's `first(f)`) are configured on `demand_of` instead.
All :: struct {
	limit: i32, // <= 0 means no limit
}

// Selects array elements in `[lo, hi)` (either end may be negative to count from the end; `hi == nil` runs to the end),
// capped at the first `limit` elements. Indices are 32-bit to match kept-child indices and keep `Step` compact.
Slice :: struct {
	lo:    i32,
	hi:    Maybe(i32),
	limit: i32, // <= 0 means no limit
}

#assert(size_of(Slice) == 16)

// Recursive descent (`..` in jq and JSONPath): visits the value and every descendant in document order.
// Object members are visited as written (like `All`), and a following `Name` matches every occurrence (like `.Group`).
// Values that subsequent steps cannot enter produce no answer. `scan` refuses from-end steps after `Descend`
// (handled by `query`), and `find` refuses any step after `Descend`.
Descend :: struct {}

Step :: union #no_nil {
	Name,
	Index,
	All,
	Slice,
	Descend,
}

#assert(size_of(Step) == (24 when size_of(rawptr) == 8 else 20))

pointer_split :: spell.pointer_split
pointer_destroy :: spell.pointer_destroy
array_index :: spell.array_index

// Formats an RFC 6901 pointer for `steps` (`""` when empty), owned by the caller.
// Escapes `~` and `/` in `Name`, formats `Index` as signed decimal, and emits an empty `"/"` segment for other steps.
@(require_results)
pointer_of :: proc(steps: []Step, allocator: runtime.Allocator) -> (ptr: string, err: runtime.Allocator_Error) {
	if len(steps) == 0 {
		return "", nil
	}
	ibuf: [24]u8 = ---
	total: u64
	has_escapes := false
	for s in steps {
		total += 1
		#partial switch v in s {
		case Name:
			e := spell.token_escaped_len(string(v))
			if e < len(v) {
				return "", .Out_Of_Memory
			}
			total += u64(e)
			has_escapes |= e != len(v)
		case Index:
			total += u64(spell.put_i64(&ibuf[0], i64(v)))
		}
		if total > u64(max(int)) {
			return "", .Out_Of_Memory
		}
	}
	buf := alloc_exact(int(total), 1, allocator) or_return
	w := 0
	for s in steps {
		buf[w] = '/'
		w += 1
		#partial switch v in s {
		case Name:  w += copy(buf[w:], string(v)) if !has_escapes else spell.token_escape(buf[w:], string(v))
		case Index: w += copy(buf[w:], ibuf[:spell.put_i64(&ibuf[0], i64(v))])
		}
	}
	return string(buf[:w]), nil
}

// Appends an RFC 6901 escaped reference token (`~` -> `~0`, `/` -> `~1`) without a leading '/'.
append_pointer_token :: proc(dst: ^[dynamic]u8, seg: string) -> runtime.Allocator_Error {
	if len(seg) == 0 { return nil }
	esc_len := spell.token_escaped_len(seg)
	if esc_len < len(seg) { return .Out_Of_Memory }
	old_len := len(dst)
	if esc_len > max(int) - old_len { return .Out_Of_Memory }
	resize(dst, old_len + esc_len) or_return
	_ = spell.token_escape(dst[old_len:], seg)
	return nil
}

// Appends `/` followed by an RFC 6901 escaped reference token to `dst`.
append_pointer_seg :: proc(dst: ^[dynamic]u8, seg: string) -> runtime.Allocator_Error {
	append(dst, '/') or_return
	return append_pointer_token(dst, seg)
}

// Appends an RFC 6901 pointer for `steps` onto `dst` (writing nothing when `steps` is empty).
append_pointer :: proc(dst: ^[dynamic]u8, steps: []Step) -> runtime.Allocator_Error {
	ibuf: [24]u8 = ---
	for s in steps {
		#partial switch v in s {
		case Name:
			append_pointer_seg(dst, string(v)) or_return
		case Index:
			append(dst, '/') or_return
			n := spell.put_i64(&ibuf[0], i64(v))
			append(dst, ..ibuf[:n]) or_return
		}
	}
	return nil
}

// Deep-copies `steps` (cloning every `Name` string) using `allocator`, rolling back partial allocations on OOM.
@(require_results)
clone_steps :: proc(steps: []Step, allocator: runtime.Allocator) -> ([]Step, runtime.Allocator_Error) {
	if len(steps) == 0 {
		return nil, nil
	}
	out, err := make([]Step, len(steps), allocator)
	if err != nil || len(out) < len(steps) {
		return nil, err if err != nil else .Out_Of_Memory
	}
	for s, i in steps {
		if nm, ok := s.(Name); ok {
			if len(nm) == 0 {
				out[i] = Name("")
				continue
			}
			buf, cerr := alloc_exact(len(nm), 1, allocator)
			if cerr != nil {
				destroy_steps(out[:i], allocator, free_slice = false)
				delete(out, allocator)
				return nil, cerr
			}
			copy(buf, string(nm))
			out[i] = Name(string(buf))
		} else {
			out[i] = s
		}
	}
	return out, nil
}

// Frees every `Name` string owned by `steps`, and (when `free_slice` is true) the `steps` slice itself.
destroy_steps :: proc(steps: []Step, allocator: runtime.Allocator, free_slice := true) {
	for s in steps {
		if nm, ok := s.(Name); ok {
			delete(string(nm), allocator)
		}
	}
	if free_slice {
		delete(steps, allocator)
	}
}

// How much of a matched value a partial read retains. Scalars are always kept whole.
Grain :: enum u8 {
	Whole,
	Keys,   // keeps object keys (with container values left unread) or an array's length
	Exists, // keeps only existence and value kind (enough for truthiness checks)
}

// Policy for duplicate keys within one object:
// - `.Default`: use the format's own policy (`Format.dups`, e.g. `.Last` for JSON).
// - `.First` / `.Last`: builds keep one member per key; path reads select the first or last occurrence.
// - `.All`: builds keep every member; path reads refuse `.All`; document readers treat `.All` as `.Last`.
// - `.Refuse`: builds fail on the second occurrence; path reads refuse `.Refuse` unless `.Names_Ahead`; document readers treat `.Refuse` as `.Last`.
// - `.Group`: builds keep every member; path reads yield every occurrence in document order (e.g. repeated XML elements).
// Tabular rows follow the same rules via their header names: dropped cells stay stored in the row but are skipped by readers,
// and under `.Last` the header name resolves to its final column.
Duplicates :: enum u8 {
	Default,
	Last,
	First,
	All,
	Refuse,
	Group,
}

// Extra options specific to path reads (`find` and `scan`).
Read_Options :: struct {
	stop_early:   bool, // stop walking once the answer is settled, without validating remaining bytes
	keep_origins: bool, // retain per-record coordinate metadata (e.g. spreadsheet Sheet_Map for `--where`)
}

// Result of a document-free `find` query: the matched value's source span, or why no value was reached.
Span_Answer :: struct {
	lo, hi:    u64, // authored source span; zero when `.Missing`
	kind:      Kind,
	outcome:   Presence, // `.Found`, `.Wrong_Kind` (step could not enter), or `.Missing`
	spelling:  u16,
	head:      u8, // leading syntax bytes before the value payload (e.g. opening quote)
	tail:      u8, // trailing syntax bytes after the value payload
	tolerated: bool, // true if input broke a tolerated rule within the bytes inspected
}

#assert(size_of(Span_Answer) == 24)

// Builds a scalar `Node` from a `.Found` scalar `Span_Answer` (`a.kind <= .Plain`, payload <= `max(u32)`) so format
// readers (`node_text`, `node_number`) can decode it directly. Returns a zero `Node` if `a` is not `.Found` or its
// delimiters exceed `a.hi - a.lo`.
@(require_results)
answer_node :: proc "contextless" (a: Span_Answer) -> Node {
	delims := u64(a.head) + u64(a.tail)
	if a.outcome != .Found || a.hi < a.lo || a.hi - a.lo < delims {
		return {}
	}
	return {lo = a.lo + u64(a.head), n = u32(a.hi - a.lo - delims), kind = a.kind, role = .Value, spelling = a.spelling}
}

// Reports whether path `prefix` is the first steps of `full`.
@(require_results)
steps_prefix :: proc "contextless" (prefix, full: []Step) -> bool {
	return len(prefix) <= len(full) && steps_equal(prefix, full[:len(prefix)])
}

// Reports whether two paths contain identical steps.
@(require_results)
steps_equal :: proc "contextless" (a, b: []Step) -> bool {
	if len(a) != len(b) {
		return false
	}
	for s, i in a {
		if s != b[i] {
			return false
		}
	}
	return true
}

// Kind of one reconstructed structural step from `ROOT` to a target node or attribute fact.
Node_Path_Kind :: enum u8 {
	Key,
	Index,
	Text,
	Attribute,
}

// One step along a reconstructed path in a `Document`.
// `key_lo` and `key_len` slice `Node_Path.text` for `.Key`, `.Text`, and `.Attribute` steps.
Node_Path_Seg :: struct {
	kind:           Node_Path_Kind,
	key_lo:         u32,
	key_len:        u32,
	index:          int, // 0-based array index for `.Index`
	same_key_index: int, // 1-based position among same-key siblings in parent object (for `.Key`)
	same_key_total: int, // total count of same-key siblings in parent object (for `.Key`)
}

// Reusable buffer holding a reconstructed root-to-node structural path.
Node_Path :: struct {
	segs:              [dynamic]Node_Path_Seg,
	text:              [dynamic]u8,
	same_keys_grouped: bool, // repeated keys read as arrays (`.Group`), so a positional index selects one
	allocator:         runtime.Allocator,
}

// Releases buffers owned by `p` and resets it to zero.
destroy_node_path :: proc(p: ^Node_Path) {
	if p == nil {
		return
	}
	delete(p.segs)
	delete(p.text)
	p^ = {}
}

// Returns the decoded key/attribute name of `seg` inside `p`.
@(require_results)
node_path_seg_key :: #force_inline proc "contextless" (p: ^Node_Path, seg: Node_Path_Seg) -> string {
	if p == nil || u64(seg.key_lo) + u64(seg.key_len) > u64(len(p.text)) {
		return ""
	}
	return string(p.text[seg.key_lo:seg.key_lo + seg.key_len])
}

@(private = "file", require_results)
append_token_key_text :: proc(doc: ^Document, t: Token, text: ^[dynamic]u8, alloc: runtime.Allocator) -> (lo, n: u32, ok: bool, err: runtime.Allocator_Error) {
	lo = u32(len(text^))
	if (t.kind == .String || t.kind == .Plain) && !text_decodes(t) {
		if src, tok := node_src(doc, t); src != nil && tok.lo <= u64(len(src)) && u64(tok.n) <= u64(len(src)) - tok.lo {
			raw := src[tok.lo:][:tok.n]
			append(text, ..raw) or_return
			return lo, u32(len(raw)), true, nil
		}
	}
	buf: [256]u8 = ---
	if s, sok := node_text_token(doc, t, buf[:]); sok {
		append(text, s) or_return
		return lo, u32(len(s)), true, nil
	}
	room := text_room_token(doc, t)
	if room <= 0 {
		return lo, 0, false, nil
	}
	tmp := alloc_exact(room, 1, alloc) or_return
	defer free(raw_data(tmp), alloc)
	s, sok := node_text_token(doc, t, tmp)
	if !sok {
		return lo, 0, false, nil
	}
	append(text, s) or_return
	return lo, u32(len(s)), true, nil
}

// Reconstructs the structural path from `ROOT` to `target` in `doc` into `out` (cleared first).
// Handles full and partial containers, tabular rows/tables, markup `#text` keys, and optional repeated-key sibling counts.
// Returns `ok = false` when `target` is out of bounds or unreachable from `ROOT`.
@(require_results)
node_path :: proc(doc: ^Document, target: Node_Index, out: ^Node_Path, allocator := context.allocator, count_siblings := false, group_same_keys := false, root := ROOT) -> (ok: bool, err: runtime.Allocator_Error) {
	if out == nil {
		return false, nil
	}
	alloc := out.allocator if out.allocator.procedure != nil else allocator
	if out.allocator.procedure == nil {
		out.allocator = alloc
		out.segs.allocator = alloc
		out.text.allocator = alloc
	}
	clear(&out.segs)
	clear(&out.text)
	out.same_keys_grouped = group_same_keys
	if doc == nil || uint(target) >= uint(len(doc.nodes)) || uint(root) >= uint(len(doc.nodes)) {
		return false, nil
	}

	cur := root
	for cur != target {
		node := doc.nodes[cur]
		if node.kind < .Array {
			return false, nil
		}
		end := cur + Node_Index(node.n)
		if target >= end {
			return false, nil
		}

		if node.kind == .Array {
			found := false
			if node.spelling & CONTAINER_PARTIAL != 0 {
				if doc.partial == nil {
					return false, nil
				}
				kept := doc.partial.kept
				kidx := kept_from(doc.partial, cur)
				fallback_idx := 0
				for elem := cur + 1; elem < end; {
					elem_end := node_after(doc, elem)
					for int(kidx) < len(kept) && kept[kidx].node < elem {
						kidx += 1
					}
					arr_idx := fallback_idx
					if int(kidx) < len(kept) && kept[kidx].node == elem {
						arr_idx = int(kept[kidx].index)
						kidx += 1
					}
					if target >= elem && target < elem_end {
						append(&out.segs, Node_Path_Seg{kind = .Index, index = arr_idx}) or_return
						cur = elem
						found = true
						break
					}
					elem = elem_end
					fallback_idx += 1
				}
			} else {
				elem := cur + 1
				if t, is_tbl := table_of(doc, cur); is_tbl {
					elem = t.first_row
				}
				arr_idx := 0
				for elem < end {
					elem_end := node_after(doc, elem)
					if target >= elem && target < elem_end {
						append(&out.segs, Node_Path_Seg{kind = .Index, index = arr_idx}) or_return
						cur = elem
						found = true
						break
					}
					elem = elem_end
					arr_idx += 1
				}
			}
			if !found {
				return false, nil
			}
			continue
		}

		// `.Object`
		found := false
		if keys, is_row := row_table_keys(doc, cur); is_row && len(keys) > 0 {
			j := u32(0)
			for elem := cur + 1; elem < end; j += 1 {
				elem_end := node_after(doc, elem)
				if target >= elem && target < elem_end {
					kt := keys[j] if j < u32(len(keys)) else Token{
						lo       = u64(j + 1),
						kind     = .String,
						role     = .Key,
						spelling = SPELLING_DECODE | SPELLING_PLACED,
					}
					lo, n, kok := append_token_key_text(doc, kt, &out.text, alloc) or_return
					if !kok {
						return false, nil
					}
					append(&out.segs, Node_Path_Seg{
						kind           = .Key,
						key_lo         = lo,
						key_len        = n,
						same_key_index = 1,
						same_key_total = 1,
					}) or_return
					cur = elem
					found = true
					break
				}
				elem = elem_end
			}
		} else {
			for k := cur + 1; k < end; {
				v := k + 1
				if v >= end {
					break
				}
				v_end := node_after(doc, v)
				if target == k || (target >= v && target < v_end) {
					if is_doc_text_key(doc, doc.nodes[k]) {
						lo := u32(len(out.text))
						append(&out.text, TEXT_KEY) or_return
						append(&out.segs, Node_Path_Seg{
							kind    = .Text,
							key_lo  = lo,
							key_len = u32(len(TEXT_KEY)),
						}) or_return
					} else {
						lo, n, kok := append_token_key_text(doc, doc.nodes[k], &out.text, alloc) or_return
						if !kok {
							return false, nil
						}
						same_idx, same_tot := 1, 1
						if count_siblings {
							same_idx, same_tot = 0, 0
							for sk := cur + 1; sk < end; {
								sv := sk + 1
								if sv >= end {
									break
								}
								if sk == k {
									same_tot += 1
									same_idx = same_tot
								} else if doc_same_keys(doc, doc.nodes[sk], doc.nodes[k]) {
									same_tot += 1
								}
								sk = node_after(doc, sv)
							}
						}
						append(&out.segs, Node_Path_Seg{
							kind           = .Key,
							key_lo         = lo,
							key_len        = n,
							same_key_index = same_idx,
							same_key_total = same_tot,
						}) or_return
					}
					cur = target if target == k else v
					found = true
					break
				}
				k = v_end
			}
		}
		if !found {
			return false, nil
		}
	}
	return true, nil
}

// Appends an `.Attribute` step for attribute fact `fact_idx` of `doc` onto `out`.
@(require_results)
node_path_append_attr :: proc(doc: ^Document, fact_idx: u32, out: ^Node_Path, allocator := context.allocator) -> (ok: bool, err: runtime.Allocator_Error) {
	if doc == nil || out == nil || u64(fact_idx) >= u64(len(doc.facts)) {
		return false, nil
	}
	f := doc.facts[fact_idx]
	if f.kind != .Attribute {
		return false, nil
	}
	alloc := out.allocator if out.allocator.procedure != nil else allocator
	if out.allocator.procedure == nil {
		out.allocator = alloc
		out.segs.allocator = alloc
		out.text.allocator = alloc
	}
	kt, _ := attribute(doc, f)
	lo, n, kok := append_token_key_text(doc, kt, &out.text, alloc) or_return
	if !kok {
		return false, nil
	}
	append(&out.segs, Node_Path_Seg{
		kind    = .Attribute,
		key_lo  = lo,
		key_len = n,
	}) or_return
	return true, nil
}
