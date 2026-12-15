#+private
package regex

// Oniguruma's compile-time search optimizer as jq's build runs it (optimize_nodes and set_optimize_info_from_tree in
// regcomp.c). It finds what a match must hold: an exact string or a set of bytes at a distance from the match start,
// chosen by Oniguruma's own weights, and the anchors that bound the start. Distance-0 head extraction (`first_bytes`,
// `literal_prefix`) and runtime prefiltering live in skip.odin.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"

// The most bytes of an exact string kept (OPT_EXACT_MAXLEN).
@(private = "file")
OPT_EXACT_MAXLEN :: 24
// The most bytes of a UTF-8 character, the length a class past ASCII or `.` may match (ONIGENC_MBC_MAXLEN_DIST).
@(private = "file")
MBC_MAXLEN :: 4

@(private = "file")
Mml :: struct {
	min, max: int,
}

@(private = "file")
Opt_Str :: struct {
	mm:        Mml,
	len:       u8,
	reach_end: bool, // the string runs to the node's end, so what follows may extend it
	s:         [OPT_EXACT_MAXLEN]byte,
}

@(private = "file")
Opt_Map :: struct {
	mm:    Mml,
	value: int, // the sum of its bytes' map_position_value, lower is rarer
	set:   [4]u64,
}

@(private = "file")
Anchor :: enum u8 {
	Begin_Buf,
	End_Buf,
	Semi_End_Buf,
}

// Oniguruma's OptNode: the node's length, its anchors at either side, the exact strings at its start (sb), anywhere
// (sm) and read ahead (spr), and the byte map at its start.
@(private = "file")
Opt_Node :: struct {
	len:         Mml,
	left, right: bit_set[Anchor; u8],
	sb, sm, spr: Opt_Str,
	set:         Opt_Map,
}

search_opt :: proc(root: ^Node) -> (out: Search_Opt) {
	opt: Opt_Node
	optimize(root, &opt, {})
	out.anchored = .Begin_Buf in opt.left
	if .End_Buf in opt.right {
		out.end = .End_Buf
	} else if .Semi_End_Buf in opt.right {
		out.end = .Semi_End_Buf
	}
	out.anc_min, out.anc_max = opt.len.min, opt.len.max
	use_map := opt.set.value > 0
	if opt.sb.len > 0 || opt.sm.len > 0 {
		select_exact(&opt.sb, &opt.sm)
		use_map &&= compare_distance(opt.sb.mm, opt.set.mm, 60 * int(opt.sb.len), 200 / opt.set.value) > 0
		if !use_map {
			if cloned, err := strings.clone(string(opt.sb.s[:opt.sb.len])); err == nil && len(cloned) == int(opt.sb.len) {
				out.kind, out.exact = .Exact, cloned
				out.dist_min, out.dist_max = opt.sb.mm.min, opt.sb.mm.max
				out.threshold = distance_add(out.dist_min, int(opt.sb.len))
			}
		}
	}
	if use_map {
		out.kind, out.set = .Map, opt.set.set
		out.dist_min, out.dist_max = opt.set.mm.min, opt.set.mm.max
		out.threshold = distance_add(out.dist_min, 1)
	}
	return
}

@(private = "file")
optimize :: proc(n: ^Node, opt: ^Opt_Node, env: Mml) {
	opt^ = {}
	opt.sb.mm, opt.spr.mm, opt.set.mm = env, env, env
	xo: Opt_Node
	switch n.kind {
	case .Empty, .Keep:
	case .Char, .Str:
		if literal(n) {
			run_string({n}, opt, env)
		} else if n.fold && utf8.valid_rune(n.r) && n.r < 0x80 && !folds_outside(n.r) {
			// A (?i) character Oniguruma takes as the class of its case variants.
			add_variant_leads(&opt.set, n.r)
			opt.len = {1, 1}
		} else {
			opt.len = {1, MBC_MAXLEN}
		}
	case .Any:
		opt.len = {1, MBC_MAXLEN}
	case .Class:
		if !ascii_only(n.class) {
			opt.len = {1, MBC_MAXLEN}
			break
		}
		bits := n.class.ascii
		for r in 0 ..< 0x80 {
			if has_bit(bits[:], r) {
				add_map_byte(&opt.set, byte(r))
			}
		}
		opt.len = {1, 1}
	case .Cat:
		// Runs of literal nodes are optimized as one string, as Oniguruma's parser joins them.
		nenv := env
		for i := 0; i < len(n.kids); {
			if j := literal_run_end(n.kids[:], i); j > i {
				run_string(n.kids[i:j], &xo, nenv)
				i = j
			} else {
				optimize(n.kids[i], &xo, nenv)
				i += 1
			}
			nenv = {distance_add(nenv.min, xo.len.min), distance_add(nenv.max, xo.len.max)}
			concat_left(opt, &xo)
		}
	case .Alt:
		if n.fold {
			fold_strings(n, opt)
			break
		}
		for k, i in n.kids {
			if i == 0 {
				optimize(k, opt, env)
			} else {
				optimize(k, &xo, env)
				alt_merge(opt, &xo)
			}
		}
	case .Group:
		optimize(n.kids[0], opt, env)
	case .Repeat:
		optimize_repeat(n, opt, &xo, env)
	case .Assert:
		#partial switch n.assert {
		case .Begin_Buf:
			opt.left += {.Begin_Buf}
		case .End_Buf:
			opt.right += {.End_Buf}
		case .Semi_End_Buf:
			opt.right += {.Semi_End_Buf}
		}
	case .Look:
		#partial switch n.look {
		case .Atomic:
			optimize(n.kids[0], opt, env)
		case .Ahead:
			optimize(n.kids[0], &xo, env)
			if xo.sb.len > 0 {
				opt.spr = xo.sb
			} else if xo.sm.len > 0 {
				opt.spr = xo.sm
			}
			opt.spr.reach_end = false
			if xo.set.value > 0 {
				opt.set = xo.set
			}
		}
	case .Cond:
		// 1 kid: group assertion `(?(1))`; 2 kids: `[yes, no]`; 3 kids: expression `[cond, yes, no]`.
		switch len(n.kids) {
		case 1:
			optimize(n.kids[0], opt, env)
		case 2:
			optimize(n.kids[0], opt, env)
			optimize(n.kids[1], &xo, env)
			alt_merge(opt, &xo)
		case 3:
			optimize(n.kids[0], opt, env)
			yenv := Mml{distance_add(env.min, opt.len.min), distance_add(env.max, opt.len.max)}
			optimize(n.kids[1], &xo, yenv)
			concat_left(opt, &xo)
			optimize(n.kids[2], &xo, env)
			alt_merge(opt, &xo)
		}
	case .Linebreak:
		opt.len = {1, 3}
	case .Grapheme:
		opt.len = {1, INFINITE_LEN}
	case .Backref, .Call, .Absent:
		opt.len = {0, INFINITE_LEN}
	}
}

@(private = "file")
optimize_repeat :: proc(n: ^Node, opt, body: ^Opt_Node, env: Mml) {
	if n.max == 0 {
		return
	}
	optimize(n.kids[0], body, env)
	if n.min > 0 {
		opt^ = body^
		if body.sb.len > 0 && body.sb.reach_end {
			i := 2
			for ; i <= n.min && opt.sb.len < OPT_EXACT_MAXLEN; i += 1 {
				if concat_exact(&opt.sb, &body.sb) {
					break
				}
			}
			if i <= n.min {
				opt.sb.reach_end = false
			}
		}
		if n.min != n.max {
			opt.sb.reach_end, opt.sm.reach_end = false, false
		}
		if n.min > 1 {
			opt.sm.reach_end = false
		}
	}
	most := (INFINITE_LEN if body.len.max > 0 else 0) if n.max < 0 else distance_multiply(body.len.max, n.max)
	opt.len = {distance_multiply(body.len.min, n.min), most}
}

// Appends whole UTF-8 characters from `text` into `to`. Returns true when `to` filled before `text` ended.
@(private = "file")
append_exact :: proc(to: ^Opt_Str, text: string) -> (full: bool) {
	for p := 0; p < len(text); {
		w := spell.lead_width(text[p])
		if int(to.len) + w > OPT_EXACT_MAXLEN || p + w > len(text) {
			return true
		}
		copy(to.s[to.len:], text[p:p + w])
		to.len += u8(w)
		p += w
	}
	return false
}

// Optimizes a run of literal nodes as one string node.
@(private = "file")
run_string :: proc(run: []^Node, opt: ^Opt_Node, env: Mml) {
	opt^ = {}
	opt.sb.mm, opt.spr.mm, opt.set.mm = env, env, env
	e := &opt.sb
	total := 0
	full := false
	for k in run {
		buf: [4]byte
		text := literal_text(k, &buf)
		if total == 0 {
			add_map_byte(&opt.set, text[0])
		}
		total += len(text)
		if !full {
			full = append_exact(e, text)
		}
	}
	e.reach_end = int(e.len) == total
	opt.len = {total, total}
}

@(private = "file")
fold_strings :: proc(n: ^Node, opt: ^Opt_Node) {
	opt.len = {INFINITE_LEN, 0}
	for k in n.kids {
		runes := k.kids[:] if k.kind == .Cat else []^Node{k}
		add_variant_leads(&opt.set, runes[0].r)
		least, most := 0, 0
		for r in runes {
			// A folded character matches each of its case variants, whose UTF-8 may be longer or shorter (ſ for s).
			x := r.r
			lo, hi := utf8.rune_size(x), utf8.rune_size(x)
			for x = fold_next(x); x != r.r; x = fold_next(x) {
				lo, hi = min(lo, utf8.rune_size(x)), max(hi, utf8.rune_size(x))
			}
			least, most = least + lo, most + hi
		}
		opt.len = {min(opt.len.min, least), max(opt.len.max, most)}
	}
}

// The first byte of `r` and of each of its case variants.
@(private = "file")
add_variant_leads :: proc(m: ^Opt_Map, r: rune) {
	x := r
	for {
		if utf8.valid_rune(x) {
			buf, _ := utf8.encode_rune(x)
			add_map_byte(m, buf[0])
		}
		if x = fold_next(x); x == r {
			return
		}
	}
}

// Oniguruma's concat_left_node_opt_info: `add` follows `to`.
@(private = "file")
concat_left :: proc(to, add: ^Opt_Node) {
	left := to.left + (add.left if to.len.max == 0 else {})
	right := add.right + (to.right if add.len.max == 0 else {})
	to.left, to.right = left, right
	sb_reach, sm_reach := to.sb.reach_end, to.sm.reach_end
	if add.len.max != 0 {
		to.sb.reach_end, to.sm.reach_end = false, false
	}
	if add.sb.len > 0 {
		if to.len.max == 0 && to.sb.len == 0 {
			to.sb = add.sb
			add.sb = {}
		} else if sb_reach {
			concat_exact(&to.sb, &add.sb)
			add.sb = {}
		} else if sm_reach {
			concat_exact(&to.sm, &add.sb)
			add.sb = {}
		}
	}
	select_exact(&to.sm, &add.sb)
	select_exact(&to.sm, &add.sm)
	if to.spr.len > 0 {
		if add.len.max > 0 {
			select_exact(&to.sb if to.spr.mm.max == 0 else &to.sm, &to.spr)
			to.spr = {}
		}
	} else if add.spr.len > 0 {
		select_exact(&to.spr, &add.spr)
	}
	select_map(&to.set, &add.set)
	to.len = {distance_add(to.len.min, add.len.min), distance_add(to.len.max, add.len.max)}
}

// Oniguruma's alt_merge_node_opt_info: `add` is an alternative to `to`.
@(private = "file")
alt_merge :: proc(to, add: ^Opt_Node) {
	to.left &= add.left
	to.right &= add.right
	alt_merge_exact(&to.sb, &add.sb)
	alt_merge_exact(&to.sm, &add.sm)
	alt_merge_exact(&to.spr, &add.spr)
	alt_merge_map(&to.set, &add.set)
	to.len = {min(to.len.min, add.len.min), max(to.len.max, add.len.max)}
}

// Appends `add` to `to` by whole characters. Returns true when `to` filled first.
@(private = "file")
concat_exact :: proc(to, add: ^Opt_Str) -> (full: bool) {
	full = append_exact(to, string(add.s[:add.len]))
	to.reach_end = add.reach_end if !full else false
	return
}

@(private = "file")
alt_merge_exact :: proc(to, add: ^Opt_Str) {
	if add.len == 0 || to.len == 0 || to.mm != add.mm {
		to^ = {}
		return
	}
	i := 0
	bound := int(min(to.len, add.len))
	common: for i < bound {
		w := spell.lead_width(to.s[i])
		if i + w > bound {
			break
		}
		for j in 0 ..< w {
			if to.s[i + j] != add.s[i + j] {
				break common
			}
		}
		i += w
	}
	if !add.reach_end || i < int(add.len) || i < int(to.len) {
		to.reach_end = false
	}
	to.len = u8(i)
}

@(private = "file")
alt_merge_map :: proc(to, add: ^Opt_Map) {
	if to.value == 0 {
		return
	}
	if add.value == 0 || to.mm.max < add.mm.min {
		to^ = {}
		return
	}
	to.mm = {min(to.mm.min, add.mm.min), max(to.mm.max, add.mm.max)}
	for b in 0 ..< 256 {
		if has_bit(add.set[:], b) {
			add_map_byte(to, byte(b))
		}
	}
}

@(private = "file")
add_map_byte :: proc(m: ^Opt_Map, b: byte) {
	if !has_bit(m.set[:], int(b)) {
		add_bit(m.set[:], int(b))
		m.value += map_position_value(b)
	}
}

// Oniguruma's select_opt_exact: `now` becomes `alt` when that is the better string to search for. For two short
// strings Oniguruma weighs each by the other's first byte.
@(private = "file")
select_exact :: proc(now, alt: ^Opt_Str) {
	vn, va := int(now.len), int(alt.len)
	if va == 0 {
		return
	}
	if vn == 0 {
		now^ = alt^
		return
	}
	if vn <= 2 && va <= 2 {
		va = map_position_value(now.s[0])
		vn = map_position_value(alt.s[0])
		if now.len > 1 {
			vn += 5
		}
		if alt.len > 1 {
			va += 5
		}
	}
	if compare_distance(now.mm, alt.mm, vn, va) > 0 {
		now^ = alt^
	}
}

@(private = "file")
select_map :: proc(now, alt: ^Opt_Map) {
	if alt.value == 0 {
		return
	}
	if now.value == 0 {
		now^ = alt^
		return
	}
	if compare_distance(now.mm, alt.mm, 32768 / now.value, 32768 / alt.value) > 0 {
		now^ = alt^
	}
}

// Oniguruma's comp_distance_value. Returns above 0 when (d2, v2) is the better, compared by the value times
// 1000 / (spread + 1) of its distance, then by the smaller least distance.
@(private = "file")
compare_distance :: proc(d1, d2: Mml, v1, v2: int) -> int {
	if v2 <= 0 {
		return -1
	}
	if v1 <= 0 {
		return 1
	}
	w1, w2 := v1 * distance_value(d1), v2 * distance_value(d2)
	switch {
	case w2 > w1:
		return 1
	case w2 < w1:
		return -1
	case d2.min < d1.min:
		return 1
	case d2.min > d1.min:
		return -1
	}
	return 0
}

@(private = "file")
distance_value :: proc(mm: Mml) -> int {
	if mm.max == INFINITE_LEN {
		return 0
	}
	d := mm.max - mm.min
	return (1000 + (d + 1) / 2) / (d + 1) if d < 100 else 1
}

// Returns how common Oniguruma takes byte `b` to be in a text. A byte of a higher value is the worse to search by.
@(private = "file")
map_position_value :: proc(b: byte) -> int {
	@(static, rodata)
	VALS := [128]u8 {
		5, 1, 1, 1, 1, 1, 1, 1, 1, 10, 10, 1, 1, 10, 1, 1,
		1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
		12, 4, 7, 4, 4, 4, 4, 4, 4, 5, 5, 5, 5, 5, 5, 5,
		6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 5, 5, 5, 5, 5, 5,
		5, 6, 6, 6, 6, 7, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6,
		6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 5, 6, 5, 5, 5,
		5, 6, 6, 6, 6, 7, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6,
		6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 5, 5, 5, 5, 1,
	}
	return int(VALS[b]) if b < 0x80 else 4
}

// Saturating sum of non-negative distances (requires a >= 0, b >= 0).
@(private = "file")
distance_add :: proc(a, b: int) -> int {
	if a == INFINITE_LEN || b == INFINITE_LEN || a > INFINITE_LEN - b {
		return INFINITE_LEN
	}
	return a + b
}

@(private = "file")
distance_multiply :: proc(d, m: int) -> int {
	if m == 0 {
		return 0
	}
	return d * m if d < INFINITE_LEN / m else INFINITE_LEN
}

// Fast zero-alloc precheck for `plan_reverse`: returns false for start-anchored patterns (`^`/`\A`/`\G`), and
// returns true only if `root`'s top-level spine has >= 1 non-literal item together with a `>= 2`-byte trailing
// suffix literal or a `>= 3`-byte interior literal run.
@(private = "file", require_results)
has_reverse_candidate :: proc(root: ^Node, called: []bool) -> bool {
	anchored := false
	cur := root
	for cur != nil {
		#partial switch cur.kind {
		case .Assert:
			anchored = cur.assert == .Begin_Buf || cur.assert == .Begin_Line || cur.assert == .Search_Start
			cur = nil
		case .Group:
			if called != nil && called[cur.group] {
				cur = nil
			} else {
				cur = cur.kids[0]
			}
		case .Look:
			cur = cur.kids[0] if cur.look == .Atomic else nil
		case .Cat:
			next: ^Node
			for k in cur.kids {
				if k.kind != .Empty {
					next = k
					break
				}
			}
			cur = next
		case:
			cur = nil
		}
	}
	if anchored {
		return false
	}
	has_non_lit := false
	has_long_lit := false
	trail_lit := 0
	walk :: proc(n: ^Node, called: []bool, has_non_lit, has_long_lit: ^bool, trail_lit: ^int) {
		#partial switch n.kind {
		case .Empty:
		case .Assert:
			if n.assert >= .Fail {
				has_non_lit^ = true
				trail_lit^ = 0
			}
		case .Char, .Str:
			if literal(n) {
				lit_len := len(n.text) if n.kind == .Str else utf8.rune_size(n.r)
				trail_lit^ += lit_len
				if trail_lit^ >= 3 {
					has_long_lit^ = true
				}
			} else {
				has_non_lit^ = true
				trail_lit^ = 0
			}
		case .Group:
			if called == nil || !called[n.group] {
				walk(n.kids[0], called, has_non_lit, has_long_lit, trail_lit)
			} else {
				has_non_lit^ = true
				trail_lit^ = 0
			}
		case .Look:
			if n.look == .Atomic {
				walk(n.kids[0], called, has_non_lit, has_long_lit, trail_lit)
			} else {
				has_non_lit^ = true
				trail_lit^ = 0
			}
		case .Cat:
			for k in n.kids {
				walk(k, called, has_non_lit, has_long_lit, trail_lit)
			}
		case:
			has_non_lit^ = true
			trail_lit^ = 0
		}
	}
	walk(root, called, &has_non_lit, &has_long_lit, &trail_lit)
	return has_non_lit && (trail_lit >= 2 || has_long_lit)
}

// Plans `ReverseSuffix` or `ReverseInner` when `root` has a mandatory suffix literal or mandatory inner literal run
// along its top-level spine. Temporary structures use `tmp_alloc`; the returned literal is cloned into `out_alloc`.
@(require_results)
plan_reverse :: #force_inline proc(
	root: ^Node,
	called: []bool,
	out_alloc, tmp_alloc: mem.Allocator,
) -> (
	kind: Reverse_Kind,
	lit: string,
	inner_target: ^Node,
) {
	if !has_reverse_candidate(root, called) {
		return .None, "", nil
	}
	return plan_reverse_alloc(root, called, out_alloc, tmp_alloc)
}

@(private = "file", require_results)
plan_reverse_alloc :: #force_no_inline proc(
	root: ^Node,
	called: []bool,
	out_alloc, tmp_alloc: mem.Allocator,
) -> (
	kind: Reverse_Kind,
	lit: string,
	inner_target: ^Node,
) {
	initial: [2048]byte = ---
	arena: Scratch_Arena
	scratch_arena_init(&arena, tmp_alloc, block_size = 4096, initial = initial[:])
	defer scratch_arena_destroy(&arena)
	tmp := scratch_arena_allocator(&arena)

	Spine_Item :: struct {
		node:    ^Node, // literal leaf when `lo < 0`, or `.Cat` node whose kids[lo:hi] hold the literal run
		lo, hi:  int,
		lit_len: int,
		is_lit:  bool,
	}
	node_lit_len :: #force_inline proc "contextless" (n: ^Node) -> int {
		return len(n.text) if n.kind == .Str else utf8.rune_size(n.r)
	}
	write_item :: proc(dst: []byte, off: int, item: Spine_Item) -> int {
		off := off
		buf: [4]byte
		if item.lo < 0 {
			t := literal_text(item.node, &buf)
			copy(dst[off:], t)
			return off + len(t)
		}
		for k in item.node.kids[item.lo:item.hi] {
			t := literal_text(k, &buf)
			copy(dst[off:], t)
			off += len(t)
		}
		return off
	}
	collect_spine :: proc(n: ^Node, called: []bool, out: ^[dynamic]Spine_Item) {
		#partial switch n.kind {
		case .Empty:
		case .Assert:
			if n.assert >= .Fail {
				append(out, Spine_Item{})
			}
		case .Char, .Str:
			if literal(n) {
				append(out, Spine_Item{node = n, lo = -1, lit_len = node_lit_len(n), is_lit = true})
			} else {
				append(out, Spine_Item{})
			}
		case .Group:
			if called == nil || !called[n.group] {
				collect_spine(n.kids[0], called, out)
			} else {
				append(out, Spine_Item{})
			}
		case .Look:
			if n.look == .Atomic {
				collect_spine(n.kids[0], called, out)
			} else {
				append(out, Spine_Item{})
			}
		case .Cat:
			for i := 0; i < len(n.kids); {
				if j := literal_run_end(n.kids[:], i); j > i {
					total := 0
					for k in n.kids[i:j] {
						total += node_lit_len(k)
					}
					append(out, Spine_Item{node = n, lo = i, hi = j, lit_len = total, is_lit = true})
					i = j
				} else {
					collect_spine(n.kids[i], called, out)
					i += 1
				}
			}
		case:
			append(out, Spine_Item{})
		}
	}

	spine := make([dynamic]Spine_Item, 0, 16, tmp)
	collect_spine(root, called, &spine)

	// Trailing contiguous literals after a non-literal prefix give a ReverseSuffix candidate.
	suf_start, suf_len := len(spine), 0
	for suf_start > 0 && spine[suf_start - 1].is_lit {
		suf_len += spine[suf_start - 1].lit_len
		if suf_len > 64 {
			suf_len = 0
			break
		}
		suf_start -= 1
	}
	if suf_len >= 2 && suf_start > 0 {
		suf := make([]byte, suf_len, out_alloc)
		if len(suf) == suf_len && !gate_failed(out_alloc) {
			off := 0
			for item in spine[suf_start:] {
				off = write_item(suf, off, item)
			}
			return .Suffix, string(suf), nil
		}
		return .None, "", nil
	}

	if len(spine) < 3 {
		return .None, "", nil
	}
	best := -1
	for i in 1 ..< len(spine) - 1 {
		item := spine[i]
		if item.is_lit && item.lit_len >= 3 {
			if best < 0 || item.lit_len > spine[best].lit_len {
				best = i
			}
		}
	}
	if best >= 0 {
		item := spine[best]
		inner := make([]byte, item.lit_len, out_alloc)
		if len(inner) == item.lit_len && !gate_failed(out_alloc) {
			_ = write_item(inner, 0, item)
			target := item.node if item.lo < 0 else item.node.kids[item.lo]
			return .Inner, string(inner), target
		}
	}
	return .None, "", nil
}
