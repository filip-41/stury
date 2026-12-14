package ini

import "base:runtime"
import "core:io"
import base_sort "stury:lib/base/sort"
import "core:unicode/utf8"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// INI document writer (`write`, `write_to`) and streaming token writer (`Writer`).
// Emits top-level scalars first, then `[section]` blocks separated by a blank line, preserving
// comments (`.Comment`, `.Comment_Inline`, `.Comment_Foot`), optional key sorting, and minimal quoting.

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error
Token_Kind :: ops_write.Token_Kind
Refused :: ops_write.Refused

@(private)
HELD :: tape.COMMENTS + {.Style}

// Writes `opts.node` of `doc` as INI into a caller-owned buffer from `allocator`.
@(require_results)
write :: proc(doc: ^tape.Document, spec := Spec.Ini, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return ops_write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// Writes `opts.node` of `doc` as INI into `sink`.
@(require_results)
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Ini, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return ops_write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

// Streaming token writer backed by `ops_write.Tape_Writer` (since root scalars precede `[section]` blocks).
Writer :: struct {
	tw: ops_write.Tape_Writer,
}

@(require_results)
writer_start :: proc(w: ^Writer, spec := Spec.Ini, opts := Write_Options{}, sink := io.Writer{}, allocator := context.allocator) -> Write_Error {
	write_check(u8(spec), opts) or_return
	return ops_write.tape_writer_start(&w.tw, u8(spec), opts, sink, allocator, write_out)
}

@(require_results)
token :: proc(w: ^Writer, kind: Token_Kind, text := "") -> Write_Error {
	return ops_write.token_tape_take(&w.tw.tokens, kind, text)
}

@(require_results)
writer_end :: proc(w: ^Writer) -> (text: []u8, err: Write_Error) {
	return ops_write.tape_writer_end(&w.tw)
}

writer_drop :: proc(w: ^Writer) {
	ops_write.tape_writer_drop(&w.tw)
}

@(private)
write_check :: proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	return ops_write.check_options(spec, u8(max(Spec)), opts, {.Indent, .Sort_Keys, .Ascii, .Node})
}

@(private = "file")
Member :: struct {
	key_node: tape.Node_Index,
	val_node: tape.Node_Index,
	name:     string, // borrowed directly from `doc.src` when `name_lo < 0`
	name_lo:  int,    // `>= 0` indexes `names[name_lo : name_lo + name_len]` (scratch-decoded keys only)
	name_len: int,
	hash:     u32,
}

@(private = "file")
member_name :: #force_inline proc "contextless" (m: Member, names: []u8) -> string #no_bounds_check {
	return m.name if m.name_lo < 0 else string(names[m.name_lo : m.name_lo + m.name_len])
}

@(private = "file")
put_str :: #force_inline proc(out: ^ops_write.Out, s: string) {
	ops_write.put(out, transmute([]u8)s)
}

// Validates whether `key` is a valid INI key name (non-empty UTF-8, no `=`, `:`, controls other than internal `\t`,
// `0x7F`, outer hws, leading UTF-8 BOM, or `[`/`#`/`;` lead).
@(private)
is_valid_ini_key :: proc "contextless" (key: string) -> bool #no_bounds_check {
	n := len(key)
	if n == 0 {
		return false
	}
	b := transmute([]u8)key
	if config.is_hws(b[0]) || config.is_hws(b[n - 1]) {
		return false
	}
	if b[0] == '[' || b[0] == '#' || b[0] == ';' {
		return false
	}
	if n >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF {
		return false
	}
	for ch in b {
		if (ch < 0x20 && ch != '\t') || ch == 0x7F || ch == '=' || ch == ':' {
			return false
		}
	}
	return utf8.valid_string(key)
}

// Validates whether `name` is a valid INI section header name (non-empty UTF-8, no `]`, controls other than internal `\t`,
// `0x7F`, or outer hws).
@(private)
is_valid_ini_section :: proc "contextless" (name: string) -> bool #no_bounds_check {
	n := len(name)
	if n == 0 {
		return false
	}
	b := transmute([]u8)name
	if config.is_hws(b[0]) || config.is_hws(b[n - 1]) {
		return false
	}
	for ch in b {
		if (ch < 0x20 && ch != '\t') || ch == 0x7F || ch == ']' {
			return false
		}
	}
	return utf8.valid_string(name)
}

// Reports whether non-empty string `s` must be double-quoted to round-trip losslessly as an INI string.
@(private)
needs_ini_quoting :: proc "contextless" (s: string, ascii: bool) -> bool #no_bounds_check {
	n := len(s)
	if n == 0 {
		return false
	}
	b := transmute([]u8)s
	if config.is_hws(b[0]) || config.is_hws(b[n - 1]) {
		return true
	}
	if b[0] == '"' || b[0] == '\'' {
		return true
	}
	for ch in b {
		if ch < 0x20 || ch == 0x7F || ch == '#' || ch == ';' || ch == '"' || ch == '\'' || ch == '\\' {
			return true
		}
		if ascii && ch >= 0x80 {
			return true
		}
	}
	if s == "true" || s == "false" {
		return true
	}
	if (b[0] == '-' || (b[0] >= '0' && b[0] <= '9')) && !(n == 2 && b[0] == '-' && b[1] == '0') {
		if tape.is_json_number(b) {
			return true
		}
	}
	return false
}

// Reports whether `s` can be written as a single-quoted INI literal `'...'`.
@(private)
can_single_quote_ini :: proc "contextless" (s: string, ascii: bool) -> bool #no_bounds_check {
	b := transmute([]u8)s
	for ch in b {
		if ch == '\'' || ch == '\r' || ch == '\n' || ch == 0x7F || (ch < 0x20 && ch != '\t') {
			return false
		}
		if ascii && ch >= 0x80 {
			return false
		}
	}
	return true
}

// Writes ` = ...` (or ` =` for unquoted empty strings) honoring `.Single` / `.Double` / `.Plain` styles.
@(private)
write_ini_string_styled :: proc(out: ^ops_write.Out, stxt: string, st: tape.Style, ascii: bool) {
	if st == .Single && can_single_quote_ini(stxt, ascii) {
		put_str(out, " = '")
		put_str(out, stxt)
		ops_write.put_byte(out, '\'')
		return
	}
	if st == .Double {
		put_str(out, " = ")
		config.write_double_quoted(out, stxt, ascii)
		return
	}
	if len(stxt) == 0 {
		put_str(out, " =")
		return
	}
	put_str(out, " = ")
	if needs_ini_quoting(stxt, ascii) {
		config.write_double_quoted(out, stxt, ascii)
	} else {
		put_str(out, stxt)
	}
}

@(private = "file")
Section_Slot :: struct {
	hash: u32,
	idx:  u32, // 1-based index into `sections`
}

// Rejects duplicate `[section]` names and any global scalar key sharing a name with a `[section]`.
// Duplicate scalar keys are permitted (INI's native `.Last` duplicate policy).
@(private = "file")
check_section_collisions :: proc(
	scalars, sections: []Member,
	names: []u8,
	allocator: runtime.Allocator,
) -> Write_Error #no_bounds_check {
	ns := len(sections)
	if ns == 0 {
		return nil
	}
	if ns < 32 {
		for i in 1 ..< ns {
			si := sections[i]
			ni := member_name(si, names)
			for j in 0 ..< i {
				sj := sections[j]
				if si.hash == sj.hash && si.name_len == sj.name_len && ni == member_name(sj, names) {
					return Refused{si.key_node, .No_Spelling}
				}
			}
		}
		for g in scalars {
			ng := member_name(g, names)
			for s in sections {
				if g.hash == s.hash && g.name_len == s.name_len && ng == member_name(s, names) {
					return Refused{s.key_node, .No_Spelling}
				}
			}
		}
		return nil
	}
	if ns > max(int) / 4 {
		return .Out_Of_Memory
	}
	size := 64
	for size < ns * 2 {
		size *= 2
	}
	slots, aerr := make([]Section_Slot, size, allocator)
	if aerr != nil || len(slots) < size {
		delete(slots, allocator)
		return aerr if aerr != nil else .Out_Of_Memory
	}
	defer delete(slots, allocator)
	mask := u32(size - 1)
	for sec, i in sections {
		ns_name := member_name(sec, names)
		p := sec.hash & mask
		for slots[p].idx != 0 {
			prev := sections[slots[p].idx - 1]
			if prev.hash == sec.hash && prev.name_len == sec.name_len && ns_name == member_name(prev, names) {
				return Refused{sec.key_node, .No_Spelling}
			}
			p = (p + 1) & mask
		}
		slots[p] = {hash = sec.hash, idx = u32(i + 1)}
	}
	for g in scalars {
		ng := member_name(g, names)
		p := g.hash & mask
		for slots[p].idx != 0 {
			sec := sections[slots[p].idx - 1]
			if sec.hash == g.hash && sec.name_len == g.name_len && ng == member_name(sec, names) {
				return Refused{sec.key_node, .No_Spelling}
			}
			p = (p + 1) & mask
		}
	}
	return nil
}

@(private = "file")
collect_object :: proc(
	w: ^ops_write.Tree,
	obj: tape.Node_Index,
	scalars: ^[dynamic]Member,
	sections: ^[dynamic]Member, // nil when collecting a section body (objects refused)
	names: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Write_Error {
	node := w.doc.nodes[obj]
	if node.spelling & tape.CONTAINER_PARTIAL != 0 {
		return Refused{obj, .Partial}
	}
	c, p, cerr := tape.children(w.reader, obj, allocator, .Group)
	if cerr != nil {
		return cerr
	}
	if p != .Found {
		return Refused{obj, .Partial}
	}
	defer tape.destroy_children(&c)

	clear(scalars)
	if sections != nil {
		clear(sections)
	}
	clear(names)

	for {
		kn, vn, np := tape.next_child(w.reader, &c, .Group)
		if np != .Found {
			break
		}
		vkind := w.doc.nodes[vn].kind
		if vkind == .Null || vkind == .Array || vkind == .End {
			return Refused{vn, .No_Spelling}
		}
		if vkind == .Object && sections == nil {
			return Refused{vn, .No_Spelling}
		}
		ref_node := kn if kn != tape.NO_NODE else obj
		ktxt: string
		kok: bool
		if kn == tape.NO_NODE {
			ktxt, kok = ops_write.text_of_token(w, tape.cell_key(w.reader, c))
		} else {
			if w.doc.nodes[kn].kind > .Plain {
				return Refused{kn, .No_Spelling}
			}
			ktxt, kok = ops_write.text_of(w, kn)
		}
		if !kok {
			return w.err if w.err != nil else Refused{ref_node, .No_Spelling}
		}
		if vkind == .Object {
			if !is_valid_ini_section(ktxt) {
				return Refused{ref_node, .No_Spelling}
			}
		} else {
			if !is_valid_ini_key(ktxt) {
				return Refused{ref_node, .No_Spelling}
			}
		}
		lo := -1
		if ops_write.in_scratch(w, ktxt) {
			lo = len(names)
			if _, aerr := append(names, ktxt); aerr != nil {
				return aerr
			}
		}
		m := Member{
			key_node = ref_node,
			val_node = vn,
			name     = ktxt if lo < 0 else "",
			name_lo  = lo,
			name_len = len(ktxt),
			hash     = tape.text_hash(transmute([]u8)ktxt),
		}
		dst := sections if vkind == .Object else scalars
		if _, aerr := append(dst, m); aerr != nil {
			return aerr
		}
	}
	return nil
}

@(private = "file")
sort_members :: proc(list: []Member, names: []u8) {
	if len(list) <= 1 {
		return
	}
	names_ref := names
	base_sort.by_with_data(list, proc(a, b: Member, data: rawptr) -> bool {
		pool := (^[]u8)(data)^
		na := member_name(a, pool)
		nb := member_name(b, pool)
		if na != nb {
			return na < nb
		}
		return a.val_node < b.val_node
	}, &names_ref)
}

@(private = "file")
write_scalar_entry :: proc(
	w: ^ops_write.Tree,
	out: ^ops_write.Out,
	m: Member,
	names: []u8,
	indent: string,
	ascii: bool,
) -> Write_Error {
	_ = config.write_comments_before(w, out, m.val_node, indent)
	if len(indent) > 0 {
		put_str(out, indent)
	}
	put_str(out, member_name(m, names))

	vn := m.val_node
	vkind := w.doc.nodes[vn].kind
	switch vkind {
	case .True:
		put_str(out, " = true")
	case .False:
		put_str(out, " = false")
	case .Number:
		nbuf: [ops_write.NUMBER_ROOM]u8 = ---
		ntxt, ok := ops_write.number_text(w, vn, &nbuf)
		if !ok {
			return w.err if w.err != nil else Refused{vn, .No_Spelling}
		}
		if ntxt == "-0" {
			ntxt = "0"
		}
		put_str(out, " = ")
		put_str(out, ntxt)
	case .String, .Plain:
		stxt, ok := ops_write.text_of(w, vn)
		if !ok {
			return w.err if w.err != nil else Refused{vn, .No_Spelling}
		}
		if !utf8.valid_string(stxt) {
			return Refused{vn, .No_Spelling}
		}
		st := tape.style(w.doc, vn) if .Style in w.doc.present else tape.Style.None
		write_ini_string_styled(out, stxt, st, ascii)
	case .Bytes:
		b64, ok := ops_write.bytes_base64(w, vn)
		if !ok {
			return w.err if w.err != nil else Refused{vn, .No_Spelling}
		}
		if len(b64) == 0 {
			put_str(out, " =")
		} else {
			put_str(out, " = ")
			if needs_ini_quoting(b64, false) {
				config.write_double_quoted(out, b64, false)
			} else {
				put_str(out, b64)
			}
		}
	case .Null, .Array, .Object, .End:
		return Refused{vn, .No_Spelling}
	}

	_ = config.write_inline_comment(w, out, vn)
	ops_write.put_byte(out, '\n')
	return out.err
}

@(private)
write_out :: proc(out: ^ops_write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	if e := write_check(spec, opts); e != nil {
		return {}, e
	}
	if e := ops_write.tree_check_root(doc, opts.node); e != nil {
		return {}, e
	}
	root := opts.node
	if doc.nodes[root].kind != .Object {
		return {}, Refused{root, .No_Spelling}
	}

	styled := .Style in doc.present

	// Fast path for native un-held, un-sorted, un-indented, comment-free INI documents.
	if doc.format == &FORMATS[.Ini] &&
	   .Held not_in doc.flags &&
	   .Tolerated not_in doc.flags &&
	   .Cut not_in doc.flags &&
	   doc.partial == nil &&
	   !opts.sort_keys &&
	   !opts.ascii &&
	   opts.indent == 0 &&
	   !opts.tab &&
	   doc.present & tape.COMMENTS == {} &&
	   doc.nodes[root].spelling & tape.CONTAINER_PARTIAL == 0 {
		return write_ini_fast(out, doc, root, styled, allocator)
	}

	w: ops_write.Tree
	if e := ops_write.tree_start(&w, doc, opts, HELD, allocator); e != nil {
		return {}, e
	}
	tree_ended := false
	defer if !tree_ended {
		w.fact = len(w.facts)
		_ = ops_write.tree_end(&w)
	}

	scalars := make([dynamic]Member, allocator)
	defer delete(scalars)
	sections := make([dynamic]Member, allocator)
	defer delete(sections)
	root_names := make([dynamic]u8, allocator)
	defer delete(root_names)

	if err := collect_object(&w, root, &scalars, &sections, &root_names, allocator); err != nil {
		return {}, err
	}
	if err := check_section_collisions(scalars[:], sections[:], root_names[:], allocator); err != nil {
		return {}, err
	}

	if opts.sort_keys {
		sort_members(scalars[:], root_names[:])
		sort_members(sections[:], root_names[:])
	}

	// Build section-member indent string (empty by default).
	indent_buf: [256]u8 = ---
	sec_indent := ""
	if opts.tab {
		indent_buf[0] = '\t'
		sec_indent = string(indent_buf[:1])
	} else if opts.indent > 0 {
		n_sp := int(opts.indent)
		for i in 0 ..< n_sp {
			indent_buf[i] = ' '
		}
		sec_indent = string(indent_buf[:n_sp])
	}

	// Emit root leading comments.
	if config.write_comments_before(&w, out, root, "") && (len(scalars) > 0 || len(sections) > 0) {
		ops_write.put_byte(out, '\n')
	}

	wrote := false
	for m in scalars {
		if err := write_scalar_entry(&w, out, m, root_names[:], "", opts.ascii); err != nil {
			return {}, err
		}
		wrote = true
	}

	sec_members := make([dynamic]Member, allocator)
	defer delete(sec_members)
	sec_names := make([dynamic]u8, allocator)
	defer delete(sec_names)

	for s in sections {
		if err := collect_object(&w, s.val_node, &sec_members, nil, &sec_names, allocator); err != nil {
			return {}, err
		}
		if opts.sort_keys {
			sort_members(sec_members[:], sec_names[:])
		}
		if wrote {
			ops_write.put_byte(out, '\n')
		}
		_ = config.write_comments_before(&w, out, s.val_node, "")
		ops_write.put_byte(out, '[')
		put_str(out, member_name(s, root_names[:]))
		ops_write.put_byte(out, ']')
		_ = config.write_inline_comment(&w, out, s.val_node)
		ops_write.put_byte(out, '\n')

		for m in sec_members {
			if err := write_scalar_entry(&w, out, m, sec_names[:], sec_indent, opts.ascii); err != nil {
				return {}, err
			}
		}
		_ = config.write_foot_comments(&w, out, s.val_node, sec_indent)
		wrote = true
	}

	_ = config.write_foot_comments(&w, out, root, "")

	// Report key-attached comments and any unemitted comment placements as dropped.
	if ops_write.tree_facts(&w) {
		for k := w.first; k < len(w.facts) && w.facts[k].node < w.end; k += 1 {
			f := w.facts[k]
			if f.kind not_in w.holds {
				continue
			}
			nd := w.nodes[f.node]
			if nd.role == .Key {
				w.dropped += {f.kind}
			} else if f.node == root && f.kind == .Comment_Inline {
				w.dropped += {.Comment_Inline}
			} else if nd.kind < .Array && f.kind == .Comment_Foot {
				w.dropped += {.Comment_Foot}
			}
		}
	}

	w.fact = len(w.facts)
	dropped := ops_write.tree_end(&w)
	tree_ended = true
	if out.err != nil {
		return {}, out.err
	}
	return dropped, nil
}
