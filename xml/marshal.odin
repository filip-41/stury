// `simd` is unused when `kernel.NO_SIMD` is true, where inline string writes run 8-byte SWAR loops.
#+vet !unused-imports
package xml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:simd"
import "core:strings"
import "core:time"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

Plan :: typed.Plan
plan_destroy :: typed.plan_destroy

@(private)
TAG :: "xml"

// Maximum tag name length pre-encoded as `<name>` in `Plan.strings` (`2 + 240 = 242 <= max(u8)`).
@(private = "file")
XML_FAST_KEY_MAX :: 240
// Maximum clean ASCII string length written inline by `xml_put_string_inline`.
@(private = "file")
XML_INLINE_STR_MAX :: 192
// Maximum nesting depth for the direct marshaler (fits `[64]` `tag_stack` with `depth + 1`).
@(private = "file")
XML_MAX_DIRECT_DEPTH :: 28
// Guaranteed writable bytes ahead of `p` when `uintptr(p) <= uintptr(limit)`:
// `</prev>` (<= 243 B) + `<next>` (<= 242 B) + inline string (<= 192 B) + 16 B copy pad = 693 B <= 768 B.
@(private = "file")
XML_SLOP :: 768

#assert(2 + XML_FAST_KEY_MAX <= int(max(u8)))
#assert((3 + XML_FAST_KEY_MAX) + (2 + XML_FAST_KEY_MAX) + XML_INLINE_STR_MAX + 16 <= XML_SLOP)
#assert(XML_SLOP <= write.ROOM_MAX)
#assert(XML_MAX_DIRECT_DEPTH * 2 + 4 < 64)

// Pre-encodes a valid XML element name (`<= XML_FAST_KEY_MAX` B, not `#text`) as `<name>` into `Plan.strings`.
@(private)
xml_key :: proc "contextless" (name: string, dst: []u8) -> int #no_bounds_check {
	n := len(name)
	if n == 0 || n > XML_FAST_KEY_MAX || name == TEXT_KEY || !is_name(name) {
		return 0
	}
	total := n + 2
	if dst == nil {
		return total
	}
	p := raw_data(dst)
	p[0] = '<'
	intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), n)
	p[1 + n] = '>'
	return total
}

// The plan of `T` for XML reads and writes, as `typed.plan_make` makes it, which `marshal`, `marshal_to`, and
// `unmarshal` take.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	o := opts
	if o.keys == nil {
		o.keys = xml_key
	}
	return typed.plan_make(T, TAG, o, allocator)
}

// Typed writes: an Odin value written as an XML text by the plan `plan_make` makes, so the names, enums and `-` of
// the tags are the ones `marshal` writes by. The plan of a call is made and freed with it when none is given. The
// value must write as an object of one member, the root element, as `write` takes it.

// Writes `value`, of a type the plan takes, as an XML text of `spec` under `opts` in a buffer from `allocator` that
// the caller owns. `plan` is the plan of `T` that `plan_make` made, which a call that writes many values of one type
// makes once, else nil. A `Raw` member or a `time.Time` outside years 0 to 9999 is `Bad_Option` naming it, and a value
// with no XML spelling, a non-finite float or an invalid element name, is `Refused`.
marshal :: proc(value: ^$T, spec := Spec.Xml, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the text.
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Xml, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
Xml_Tag :: struct {
	data:      [^]u8, // `<name>` when `bracketed`, else `name`
	size:      u32,   // `len(name) + 2` when `bracketed`, else `len(name)`
	bracketed: bool,
}

@(private = "file")
Fast_Xml :: struct {
	out:          write.Out,
	oom_scratch:  [^]u8,
	tag_stack:    [64]Xml_Tag,
	leaf_tag:     Xml_Tag,
	has_leaf_tag: bool,
	refused:      bool,
}

@(private)
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = write_check(u8(spec), opts); err != nil {
		return nil, err
	}
	if opts.node != 0 {
		return nil, tape.Bad_Option{"node"}
	}
	if opts.framing != .None {
		return nil, tape.Bad_Option{"framing"}
	}
	if xml_can_direct(T, opts) {
		fx: Fast_Xml
		oom_buf: [XML_SLOP]u8 = ---
		fx.oom_scratch = &oom_buf[0]
		defer fx.oom_scratch = nil
		if e := write.out_start(&fx.out, allocator, sink, 0); e != nil {
			return nil, e
		}
		scratch := context.allocator
		if scratch.procedure == nil {
			scratch = allocator
		}
		if err = marshal_direct_out(&fx, value, T, opts, plan, scratch); err != nil {
			write.out_drop(&fx.out)
			return nil, err
		}
		return write.out_finish(&fx.out)
	}
	w: Writer
	if err = writer_start(&w, spec, opts, sink, allocator); err != nil {
		return nil, err
	}
	if err = marshal_into(&w, value, T, plan, allocator); err != nil {
		writer_drop(&w)
		return nil, err
	}
	return writer_end(&w)
}

@(private)
marshal_into :: proc(w: ^Writer, value: rawptr, T: typeid, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	werr, err := typed.marshal(value, T, TAG, plan, w, token, allocator)
	if werr != nil {
		return werr
	}
	return write.typed_error(err)
}

// Checks whether `T` under `opts` can stream directly through `typed.marshal_direct` without buffering a tape:
// compact output, root struct with one non-omittable non-list member, every struct non-empty (at least one
// non-omittable field), valid non-`#text` field names, and no maps, unions, or nested lists.
@(private = "file")
xml_can_direct :: proc(T: typeid, opts: Write_Options) -> bool {
	if !write.compact(opts) || opts.ascii {
		return false
	}
	root := runtime.type_info_base(type_info_of(T))
	st, is_st := root.variant.(^runtime.Type_Info_Struct)
	if !is_st {
		return false
	}
	root_field := -1
	for i in 0 ..< int(st.field_count) {
		name, skip, omit := xml_tag_meta(st, i)
		if skip {
			continue
		}
		if root_field >= 0 || omit || name == TEXT_KEY || !is_name(name) {
			return false
		}
		root_field = i
	}
	if root_field < 0 {
		return false
	}
	rft := runtime.type_info_base(st.types[root_field])
	#partial switch _ in rft.variant {
	case ^runtime.Type_Info_Slice, ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Array, ^runtime.Type_Info_Enumerated_Array, ^runtime.Type_Info_Bit_Set, ^runtime.Type_Info_Map, ^runtime.Type_Info_Union, ^runtime.Type_Info_Pointer:
		return false
	}
	return xml_type_direct_ok(st.types[root_field], false, 1)
}

@(private = "file")
xml_tag_meta :: proc "contextless" (st: ^runtime.Type_Info_Struct, i: int) -> (name: string, skip, omit: bool) {
	raw, has := typed.tag_lookup(st.tags[i], TAG)
	if !has {
		raw, has = typed.tag_lookup(st.tags[i], "stury")
	}
	if !has {
		return st.names[i], false, false
	}
	if raw == "-" {
		return "", true, false
	}
	comma := strings.index_byte(raw, ',')
	head := raw[:comma] if comma >= 0 else raw
	if comma >= 0 {
		flags := raw[comma + 1:]
		for len(flags) > 0 {
			k := strings.index_byte(flags, ',')
			part := flags[:k] if k >= 0 else flags
			if part == "omitempty" {
				omit = true
				break
			}
			if k < 0 {
				break
			}
			flags = flags[k + 1:]
		}
	}
	return head if len(head) > 0 else st.names[i], false, omit
}

@(private = "file")
xml_type_direct_ok :: proc(ti: ^runtime.Type_Info, in_list: bool, depth: int) -> bool {
	if ti == nil || depth > XML_MAX_DIRECT_DEPTH || ti.id == typed.Raw {
		return false
	}
	if ti.id == time.Time {
		return true
	}
	base := runtime.type_info_base(ti)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Boolean, ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float, ^runtime.Type_Info_String, ^runtime.Type_Info_Enum:
		return true
	case ^runtime.Type_Info_Pointer:
		return v.elem != nil && xml_type_direct_ok(v.elem, in_list, depth + 1)
	case ^runtime.Type_Info_Slice:
		return !in_list && xml_type_direct_ok(v.elem, true, depth + 1)
	case ^runtime.Type_Info_Dynamic_Array:
		return !in_list && xml_type_direct_ok(v.elem, true, depth + 1)
	case ^runtime.Type_Info_Array:
		return !in_list && xml_type_direct_ok(v.elem, true, depth + 1)
	case ^runtime.Type_Info_Enumerated_Array:
		return !in_list && xml_type_direct_ok(v.elem, true, depth + 1)
	case ^runtime.Type_Info_Bit_Set:
		return !in_list
	case ^runtime.Type_Info_Struct:
		always := 0
		for i in 0 ..< int(v.field_count) {
			name, skip, omit := xml_tag_meta(v, i)
			if skip {
				continue
			}
			if name == TEXT_KEY || !is_name(name) {
				return false
			}
			if !omit {
				always += 1
			}
			if !xml_type_direct_ok(v.types[i], false, depth + 1) {
				return false
			}
		}
		return always > 0
	case ^runtime.Type_Info_Union:
		// Allow `Maybe(T)` (1-variant union with nil) only when `T` is a direct scalar or non-empty struct.
		if len(v.variants) == 1 && !v.no_nil {
			return xml_type_direct_ok(v.variants[0], in_list, depth + 1)
		}
		return false
	}
	return false
}

@(private = "file")
marshal_direct_out :: proc(fx: ^Fast_Xml, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	refusal: typed.Marshal_Refusal
	err: tape.Error
	if opts.sort_keys {
		refusal, err = marshal_direct_mode(fx, value, T, plan, true, allocator)
	} else {
		refusal, err = marshal_direct_mode(fx, value, T, plan, false, allocator)
	}
	if fx.out.err != nil {
		return fx.out.err
	}
	if err != nil {
		return write.typed_error(err)
	}
	if fx.refused || refusal != .None {
		why := write.Refusal.No_Spelling if (fx.refused || refusal == .No_Spelling) else write.Refusal.Malformed
		return write.Refused{0, why}
	}
	return nil
}

@(private = "file")
xml_write_open :: #force_inline proc "contextless" (p: [^]u8, tag: Xml_Tag) -> [^]u8 #no_bounds_check {
	if tag.bracketed {
		return p[typed.put_fast_bytes(p, tag.data, int(tag.size)):]
	}
	n := int(tag.size)
	p[0] = '<'
	intrinsics.mem_copy_non_overlapping(p[1:], tag.data, n)
	p[1 + n] = '>'
	return p[2 + n:]
}

@(private = "file")
xml_write_close :: #force_inline proc "contextless" (p: [^]u8, tag: Xml_Tag) -> [^]u8 #no_bounds_check {
	p[0], p[1] = '<', '/'
	if tag.bracketed {
		return p[2 + typed.put_fast_bytes(p[2:], tag.data[1:], int(tag.size) - 1):]
	}
	n := int(tag.size)
	intrinsics.mem_copy_non_overlapping(p[2:], tag.data, n)
	p[2 + n] = '>'
	return p[3 + n:]
}

@(private = "file")
xml_ensure :: #force_inline proc(fx: ^Fast_Xml, buf, p, limit: [^]u8, need: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if uintptr(p) + uintptr(need) <= uintptr(limit) + uintptr(XML_SLOP) {
		return buf, p, limit
	}
	return xml_grow(fx, buf, p, need + XML_SLOP, XML_SLOP)
}

@(private = "file")
marshal_direct_mode :: #force_no_inline proc(
	fx: ^Fast_Xml,
	value: rawptr,
	T: typeid,
	plan: ^Plan,
	$SORT_KEYS: bool,
	allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	ORDER :: typed.Key_Order.Text when SORT_KEYS else typed.Key_Order.None

	close_leaf :: #force_inline proc(fx: ^Fast_Xml, buf, p, limit: [^]u8) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		if !fx.has_leaf_tag {
			return buf, p, limit
		}
		fx.has_leaf_tag = false
		if uintptr(p) > uintptr(buf) && p[-1] == 0 {
			fx.refused = true
			return buf, p, limit
		}
		if uintptr(p) >= uintptr(buf) + 2 && p[-2] == '/' && p[-1] == '>' {
			return buf, p, limit
		}
		tag := fx.leaf_tag
		need := int(tag.size) + 1 if tag.bracketed else int(tag.size) + 3
		nbuf, np, nlimit := xml_ensure(fx, buf, p, limit, need + 16)
		return nbuf, xml_write_close(np, tag), nlimit
	}

	open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
		_ = count
		if !is_obj && empty {
			// Empty arrays have no XML spelling; write a NUL sentinel caught by the next callback.
			p[0] = 0
			return p[1:], 0
		}
		return p, 0
	}

	close_container :: #force_inline proc(fx: ^Fast_Xml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = aux
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = xml_grow(fx, buf, p, XML_SLOP, XML_SLOP)
		}
		buf, p, limit = close_leaf(fx, buf, p, limit)
		if is_obj && depth > 0 {
			tag := fx.tag_stack[depth]
			need := int(tag.size) + 1 if tag.bracketed else int(tag.size) + 3
			buf, p, limit = xml_ensure(fx, buf, p, limit, need + 16)
			p = xml_write_close(p, tag)
		}
		return buf, p, limit
	}

	put_sep :: #force_inline proc(fx: ^Fast_Xml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		if aux^ == 0 {
			aux^ = 1
			return buf, p, limit, false
		}
		nbuf, np, nlimit := close_leaf(fx, buf, p, limit)
		if fx.refused {
			return nbuf, np, nlimit, true
		}
		tag := fx.tag_stack[depth]
		need := int(tag.size) if tag.bracketed else int(tag.size) + 2
		nbuf, np, nlimit = xml_ensure(fx, nbuf, np, nlimit, need + 16)
		np = xml_write_open(np, tag)
		fx.leaf_tag = tag
		fx.has_leaf_tag = true
		return nbuf, np, nlimit, fx.out.err != nil
	}

	put_fast_key :: #force_inline proc(fx: ^Fast_Xml, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		if aux^ == 0 {
			aux^ = 1
			fx.has_leaf_tag = false
		} else {
			buf, p, limit = close_leaf(fx, buf, p, limit)
		}
		p = p[typed.put_fast_bytes(p, src, size):]
		tag := Xml_Tag{data = src, size = u32(size), bracketed = true}
		fx.tag_stack[depth] = tag
		fx.tag_stack[depth + 1] = tag
		fx.leaf_tag = tag
		fx.has_leaf_tag = true
		return buf, p, limit
	}

	put_member_key :: #force_inline proc(fx: ^Fast_Xml, pv: struct{}, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_ = pv
		_ = member_id
		if len(name) == 0 || name == TEXT_KEY || !is_name(name) {
			return buf, p, limit, false
		}
		buf, p, limit := buf, p, limit
		if aux^ == 0 {
			aux^ = 1
			fx.has_leaf_tag = false
		} else {
			buf, p, limit = close_leaf(fx, buf, p, limit)
			if fx.refused {
				return buf, p, limit, false
			}
		}
		tag := Xml_Tag{data = raw_data(name), size = u32(len(name)), bracketed = false}
		buf, p, limit = xml_ensure(fx, buf, p, limit, len(name) + 2 + 16)
		p = xml_write_open(p, tag)
		fx.tag_stack[depth] = tag
		fx.tag_stack[depth + 1] = tag
		fx.leaf_tag = tag
		fx.has_leaf_tag = true
		return buf, p, limit, true
	}

	put_key_lead :: #force_inline proc(fx: ^Fast_Xml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) {
		_ = fx; _ = aux; _ = depth
		return buf, p, limit, false
	}
	put_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 {
		return p
	}
	prep_plan :: #force_inline proc(fx: ^Fast_Xml, plan: ^Plan, allocator: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
		_ = fx; _ = plan; _ = allocator
		return {}, nil, nil
	}
	unprep_plan :: #force_inline proc(fx: ^Fast_Xml) {
		_ = fx
	}
	struct_order_base :: #force_inline proc "contextless" (pv: struct{}, struct_id: u32) -> u32 {
		_ = pv; _ = struct_id
		return 0
	}
	make_sort_key :: #force_inline proc "contextless" (dk: typed.Direct_Key) -> (struct{}, bool) {
		_ = dk
		return {}, false
	}
	sort_key_less :: #force_inline proc "contextless" (a, b: ^struct{}) -> bool {
		_ = a; _ = b
		return false
	}
	put_sort_key :: #force_inline proc(fx: ^Fast_Xml, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^struct{}) -> ([^]u8, [^]u8, [^]u8, bool) {
		_ = fx; _ = aux; _ = depth; _ = k
		return buf, p, limit, false
	}

	return typed.marshal_direct(
		value, T, TAG, plan, fx,
		XML_SLOP, ORDER, false, true, false,
		xml_buf_state, xml_sync_cursor, xml_grow, xml_has_err,
		xml_put_null, xml_put_bool, xml_put_i64, xml_put_f64, xml_put_rare,
		xml_put_string_inline, xml_put_string_sync,
		open_container, close_container, put_sep, put_key_lead, put_key_after,
		put_fast_key, put_member_key,
		prep_plan, unprep_plan, struct_order_base,
		make_sort_key, sort_key_less, put_sort_key,
		allocator, xml_key,
	)
}

@(private = "file")
xml_buf_state :: #force_inline proc "contextless" (fx: ^Fast_Xml, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	if fx.out.err != nil {
		return fx.oom_scratch, fx.oom_scratch, fx.oom_scratch
	}
	buf = fx.out.buf
	p = buf[fx.out.cursor:]
	cap_n := fx.out.size
	limit = buf[cap_n - slop:] if cap_n >= slop else buf
	return
}

@(private = "file")
xml_sync_cursor :: #force_inline proc "contextless" (fx: ^Fast_Xml, buf, p: [^]u8) {
	if fx.out.err == nil {
		fx.out.cursor = intrinsics.ptr_sub(p, buf)
	}
}

@(private = "file", cold)
xml_grow :: #force_no_inline proc(fx: ^Fast_Xml, buf, p: [^]u8, need, slop: int) -> (new_buf, new_p, new_limit: [^]u8) #no_bounds_check {
	if fx.out.err == nil {
		fx.out.cursor = intrinsics.ptr_sub(p, buf)
		_ = write.room(&fx.out, max(need, slop))
	}
	if fx.out.err != nil {
		return fx.oom_scratch, fx.oom_scratch, fx.oom_scratch
	}
	new_buf = fx.out.buf
	new_p = new_buf[fx.out.cursor:]
	cap_n := fx.out.size
	new_limit = new_buf[cap_n - slop:] if cap_n >= slop else new_buf
	return
}

@(private = "file")
xml_has_err :: #force_inline proc "contextless" (fx: ^Fast_Xml) -> bool {
	return fx.out.err != nil || fx.refused
}

// Rewrites the immediately preceding `<tag>` into `<tag/>` for a null value.
@(private = "file")
xml_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	p[-1] = '/'
	p[0] = '>'
	return p[1:]
}

@(private = "file")
XML_TRUE :: u32le('t') | u32le('r') << 8 | u32le('u') << 16 | u32le('e') << 24
@(private = "file")
XML_FALSE :: u64le('f') | u64le('a') << 8 | u64le('l') << 16 | u64le('s') << 24 | u64le('e') << 32

@(private = "file")
xml_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		intrinsics.unaligned_store((^u32le)(p), XML_TRUE)
		return p[4:]
	}
	intrinsics.unaligned_store((^u64le)(p), XML_FALSE)
	return p[5:]
}

@(private = "file")
xml_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

@(private = "file")
xml_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

@(private = "file", cold)
xml_put_rare :: #force_no_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	#partial switch s.kind {
	case .U64:
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		n, ok := spell.put_f32(p, transmute(f32)u32(s.raw))
		return p[n:], ok
	case .Time:
		intrinsics.mem_copy_non_overlapping(p, raw_data(s.text), len(s.text))
		return p[len(s.text):], true
	}
	return p, false
}

when !kernel.NO_SIMD {
	@(private = "file")
	XML_V :: #simd[16]u8
	@(private = "file")
	XML_PAD :: XML_V(' ')

	@(private = "file")
	xml_dirty16 :: #force_inline proc "contextless" (v: XML_V) -> XML_V {
		return kernel.control_or_high16(v, false) | simd.lanes_eq(v, XML_V('&')) | simd.lanes_eq(v, XML_V('<')) | simd.lanes_eq(v, XML_V('>'))
	}
}

@(private = "file")
xml_swar_dirty :: #force_inline proc "contextless" (x: u64) -> bool {
	ONES :: u64(0x0101_0101_0101_0101)
	HIGH :: u64(0x8080_8080_8080_8080)
	has_zero :: #force_inline proc "contextless" (x: u64) -> u64 {
		return (x - ONES) & ~x & HIGH
	}
	small := (x - 0x20 * ONES) & ~x & HIGH
	return small | has_zero(x ~ '&' * ONES) | has_zero(x ~ '<' * ONES) | has_zero(x ~ '>' * ONES) | (x & HIGH) != 0
}

// Writes a clean printable-ASCII XML text (`1 <= len(s) <= XML_INLINE_STR_MAX`) directly into `p` in one pass.
// Returns `len(s)` or `0` to delegate to `xml_put_string_sync`.
@(private = "file", require_results)
xml_put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	n := len(s)
	if n == 0 || n > XML_INLINE_STR_MAX {
		return 0
	}
	src := raw_data(s)
	when !kernel.NO_SIMD && ODIN_ENDIAN == .Little {
		if n < 16 {
			v, live, ok := kernel.head16(src, n)
			if ok {
				v = simd.select(simd.lanes_ne(live, XML_V(0)), v, XML_PAD)
				if !kernel.any_lane16(xml_dirty16(v)) {
					kernel.store16(p, v)
					return n
				}
				return 0
			}
			if n >= 8 {
				a := intrinsics.unaligned_load((^u64)(src))
				b := intrinsics.unaligned_load((^u64)(src[n - 8:]))
				if !xml_swar_dirty(a) && !xml_swar_dirty(b) {
					intrinsics.unaligned_store((^u64)(p), a)
					intrinsics.unaligned_store((^u64)(p[n - 8:]), b)
					return n
				}
				return 0
			}
			for i in 0 ..< n {
				c := src[i]
				if c < 0x20 || c >= 0x80 || c == '&' || c == '<' || c == '>' {
					return 0
				}
				p[i] = c
			}
			return n
		}
		if n <= 32 {
			v0 := kernel.load16(src)
			v1 := kernel.load16(src[n - 16:])
			if !kernel.any_lane16(xml_dirty16(v0) | xml_dirty16(v1)) {
				kernel.store16(p, v0)
				kernel.store16(p[n - 16:], v1)
				return n
			}
			return 0
		}
		dirty := XML_V(0)
		i := 0
		for ; i + 16 < n; i += 16 {
			v := kernel.load16(src[i:])
			kernel.store16(p[i:], v)
			dirty |= xml_dirty16(v)
		}
		tail := kernel.load16(src[n - 16:])
		kernel.store16(p[n - 16:], tail)
		dirty |= xml_dirty16(tail)
		return n if !kernel.any_lane16(dirty) else 0
	} else {
		i := 0
		when ODIN_ENDIAN == .Little {
			for ; i + 8 <= n; i += 8 {
				w := intrinsics.unaligned_load((^u64)(src[i:]))
				if xml_swar_dirty(w) {
					return 0
				}
				intrinsics.unaligned_store((^u64)(p[i:]), w)
			}
		}
		for ; i < n; i += 1 {
			c := src[i]
			if c < 0x20 || c >= 0x80 || c == '&' || c == '<' || c == '>' {
				return 0
			}
			p[i] = c
		}
		return n
	}
}

// Validates UTF-8, rejects forbidden XML 1.0 control chars and U+FFFE/U+FFFF noncharacters, and writes `s` with XML
// text escaping into `fx.out`.
@(private = "file", cold)
xml_put_string_sync :: #force_no_inline proc(fx: ^Fast_Xml, buf, p, limit: [^]u8, s: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool) #no_bounds_check {
	if len(s) == 0 {
		return buf, p, limit, true
	}
	xml_sync_cursor(fx, buf, p)
	out := &fx.out
	b := transmute([]u8)s
	end := intrinsics.ptr_offset(raw_data(b), len(b))
	i := 0
	run_lo := 0
	for i < len(b) {
		c := b[i]
		if c >= 0x80 {
			q, k := spell.utf8_char(raw_data(b)[i:], end)
			if k != .None || (c == 0xef && non_char(raw_data(b)[i:], end)) {
				new_buf, new_p, new_limit = xml_buf_state(fx, slop)
				return new_buf, new_p, new_limit, false
			}
			i = intrinsics.ptr_sub(q, raw_data(b))
			continue
		}
		if c >= 0x20 && c != '&' && c != '<' && c != '>' {
			i += 1
			continue
		}
		if c == '\t' || c == '\n' {
			i += 1
			continue
		}
		if i > run_lo {
			write.put(out, b[run_lo:i])
		}
		ref: string
		switch c {
		case '&':  ref = "&amp;"
		case '<':  ref = "&lt;"
		case '>':  ref = "&gt;"
		case '\r': ref = "&#13;"
		case:
			new_buf, new_p, new_limit = xml_buf_state(fx, slop)
			return new_buf, new_p, new_limit, false
		}
		write.put(out, transmute([]u8)ref)
		i += 1
		run_lo = i
	}
	if len(b) > run_lo {
		write.put(out, b[run_lo:])
	}
	new_buf, new_p, new_limit = xml_buf_state(fx, slop)
	return new_buf, new_p, new_limit, true
}
