package css_probe

import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:lib/core/tape"
import "stury:lib/ops/css"

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

// Format-free CSS selector compile and select benchmark probe (zero format imports, zero leaks).

CARD_GROUPS :: 32
ITEMS_PER_CARD :: 32
FLAT_SIBLINGS :: 2048

MOCK_FMT := tape.Format {
	name      = "mock_markup",
	dups      = .Group,
	facts     = {.Attribute},
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	same_text = mock_same,
	key_hash  = mock_hash,
}

mock_bounds :: proc "contextless" (_: []u8, _: tape.Token) -> (u8, u8) {
	return 0, 0
}

mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if tape.is_text_key(t) {
		return len(tape.TEXT_KEY)
	}
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if tape.is_text_key(t) {
		if len(buf) < len(tape.TEXT_KEY) {
			return "", false
		}
		copy(buf, tape.TEXT_KEY)
		return string(buf[:len(tape.TEXT_KEY)]), true
	}
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	copy(buf, raw)
	return string(buf[:len(raw)]), true
}

mock_same :: proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
	if tape.is_text_key(a) != tape.is_text_key(b) {
		return false
	}
	if tape.is_text_key(a) {
		return true
	}
	return a.n == b.n && string(src[a.lo:][:a.n]) == string(other[b.lo:][:b.n])
}

mock_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if tape.is_text_key(t) {
		return tape.text_hash(transmute([]u8)string(tape.TEXT_KEY), seed)
	}
	return tape.text_hash(src[t.lo:][:t.n], seed)
}


// ---------------------------------------------------------------------------
// Synthetic markup document store (zero format imports)
// ---------------------------------------------------------------------------

Markup_Store :: struct {
	src:    [dynamic]u8,
	nodes:  [dynamic]tape.Node,
	facts:  [dynamic]tape.Fact,
	counts: [dynamic]tape.Child_Count,
	doc:    tape.Document,
}

markup_store_destroy :: proc(ms: ^Markup_Store) {
	delete(ms.src)
	delete(ms.nodes)
	delete(ms.facts)
	delete(ms.counts)
	ms^ = {}
}

elem_open :: proc(ms: ^Markup_Store, tag: string) -> tape.Node_Index {
	append(&ms.src, '<')
	name_lo := u64(len(ms.src))
	append(&ms.src, tag)
	append(&ms.nodes, tape.Node{lo = name_lo, n = u32(len(tag)), kind = .String, role = .Key})
	val_idx := tape.Node_Index(len(ms.nodes))
	append(&ms.nodes, tape.Node{lo = name_lo - 1, n = 1, kind = .Object, role = .Value})
	return val_idx
}

elem_attr :: proc(ms: ^Markup_Store, val_idx: tape.Node_Index, name, val: string) {
	append(&ms.src, ' ')
	lo := u64(len(ms.src))
	append(&ms.src, name)
	append(&ms.src, `="`)
	val_lo := u64(len(ms.src))
	append(&ms.src, val)
	append(&ms.src, '"')
	hi := u64(len(ms.src))
	append(&ms.facts, probe_attr_fact(val_idx, lo, u32(len(name)), val_lo, hi))
}

elem_finish_open :: proc(ms: ^Markup_Store) {
	append(&ms.src, '>')
}

elem_close :: proc(ms: ^Markup_Store, val_idx: tape.Node_Index, tag: string, children: int) {
	append(&ms.src, "</")
	append(&ms.src, tag)
	append(&ms.src, '>')
	ms.nodes[val_idx].n = u32(len(ms.nodes)) - u32(val_idx)
	ms.nodes[val_idx].spelling = u16(min(children, int(tape.MAX_CHILDREN)))
	if children >= int(tape.MAX_CHILDREN) {
		append(&ms.counts, tape.Child_Count{node = val_idx, count = u32(children)})
	}
}

elem_leaf_text :: proc(ms: ^Markup_Store, val_idx: tape.Node_Index, tag, text: string) {
	append(&ms.src, '>')
	lo := u64(len(ms.src))
	append(&ms.src, text)
	append(&ms.src, "</")
	append(&ms.src, tag)
	append(&ms.src, '>')
	ms.nodes[val_idx].kind = .String
	ms.nodes[val_idx].lo = lo
	ms.nodes[val_idx].n = u32(len(text))
}

elem_leaf_empty :: proc(ms: ^Markup_Store, val_idx: tape.Node_Index) {
	append(&ms.src, "/>")
	ms.nodes[val_idx].kind = .Null
	ms.nodes[val_idx].n = 0
}

markup_finalize :: proc(ms: ^Markup_Store, root_children: int) {
	ms.nodes[0].n = u32(len(ms.nodes))
	ms.nodes[0].spelling = u16(min(root_children, int(tape.MAX_CHILDREN)))
	if root_children >= int(tape.MAX_CHILDREN) {
		append(&ms.counts, tape.Child_Count{node = 0, count = u32(root_children)})
	}
	ms.doc = tape.Document {
		src        = ms.src[:],
		nodes      = ms.nodes[:],
		facts      = ms.facts[:],
		counts     = ms.counts[:],
		present    = {.Attribute} if len(ms.facts) > 0 else {},
		format     = &MOCK_FMT,
		root_close = u64(len(ms.src)),
	}
}

// ---------------------------------------------------------------------------
// Fixture data and 6 benchmark cases
// ---------------------------------------------------------------------------

@(rodata)
COMPILE_SELECTORS := [?]string{
	"div.card > ul > li.active > a[href^='https://']",
	"section:has(> header + p.lead) > div:not(.hidden)",
	"table tbody > tr:nth-child(2n+1 of .row) > td[data-kind*='num' i]",
	":is(h1, h2, h3, .title) + p:not(:empty)",
	"article:has(+ aside.promo) > div > span:last-of-type",
	"nav > ul > li:nth-last-child(-n+3) > a[lang|='en'][rel~='noopener']",
	"#main > .grid > .card.featured > .body > p:only-of-type",
	"form input[type='email'][data-state$='valid']:not([disabled])",
}

Probe_Data :: struct {
	tree_store:      Markup_Store,
	flat_store:      Markup_Store,
	compile_bytes:   int,
	sel_descendant:  css.Selector,
	sel_class_attr:  css.Selector,
	sel_adj_sibling: css.Selector,
	sel_nth_last:    css.Selector,
	sel_has_direct:  css.Selector,
}

build_tree_fixture :: proc(ms: ^Markup_Store) {
	append(&ms.nodes, tape.Node{lo = 0, n = 1, kind = .Object, role = .Value})
	root_v := elem_open(ms, "main")
	elem_attr(ms, root_v, "id", "app")
	elem_finish_open(ms)

	nbuf: [32]u8
	for g in 0 ..< CARD_GROUPS {
		sec := elem_open(ms, "section")
		elem_attr(ms, sec, "class", "card featured" if (g & 1) == 0 else "card")
		elem_attr(ms, sec, "data-group", fmt.bprintf(nbuf[:], "g%02d", g))
		elem_finish_open(ms)

		hdr := elem_open(ms, "header")
		elem_leaf_text(ms, hdr, "header", "Section")

		ul := elem_open(ms, "ul")
		elem_finish_open(ms)
		for i in 0 ..< ITEMS_PER_CARD {
			li := elem_open(ms, "li")
			cls := "item active" if (i & 3) == 0 else "item muted"
			elem_attr(ms, li, "class", cls)
			elem_attr(ms, li, "lang", "en-US" if (i & 1) == 0 else "fr-FR")
			elem_finish_open(ms)

			a := elem_open(ms, "a")
			href := "https://example.com/item/active" if (i & 3) == 0 else "https://example.com/item/other"
			elem_attr(ms, a, "href", href)
			elem_leaf_text(ms, a, "a", "Link")

			if (i & 7) == 0 {
				badge := elem_open(ms, "span")
				elem_attr(ms, badge, "class", "badge")
				elem_leaf_empty(ms, badge)
				elem_close(ms, li, "li", 2)
			} else {
				elem_close(ms, li, "li", 1)
			}
		}
		elem_close(ms, ul, "ul", ITEMS_PER_CARD)
		elem_close(ms, sec, "section", 2)
	}
	elem_close(ms, root_v, "main", CARD_GROUPS)
	markup_finalize(ms, 1)
}

build_flat_fixture :: proc(ms: ^Markup_Store) {
	append(&ms.nodes, tape.Node{lo = 0, n = 1, kind = .Object, role = .Value})
	root_v := elem_open(ms, "list")
	elem_finish_open(ms)
	for i in 0 ..< FLAT_SIBLINGS {
		tag := "a" if (i & 1) == 0 else "b"
		v := elem_open(ms, tag)
		if (i & 15) == 0 {
			elem_attr(ms, v, "class", "hot")
		}
		elem_leaf_empty(ms, v)
	}
	elem_close(ms, root_v, "list", FLAT_SIBLINGS)
	markup_finalize(ms, 1)
}

bench_compile_selectors :: proc(_: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 64 {
		for s in COMPILE_SELECTORS {
			sel, err := css.compile(s, context.allocator)
			if err != nil {
				probe_fail("css probe: compile_selectors failed on %q: %v", s, err)
			}
			sum = sum * 31 + u64(len(sel.compounds)) + u64(len(sel.tests)) * 7 + u64(len(sel.text))
			css.destroy(&sel)
		}
	}
	return sum
}

run_select :: proc(doc: ^tape.Document, sel: ^css.Selector) -> u64 {
	opts: css.Options
	when !FACT_VALUE_AT {
		// The earlier tree's `css.Options` starts with its attribute reader.
		(^rawptr)(&opts)^ = rawptr(mock_attribute)
	}
	found, err := css.select(doc, tape.ROOT, sel, opts, context.allocator)
	if err != nil || found.partial {
		probe_fail("css probe: select failed: err=%v partial=%v", err, found.partial)
	}
	defer css.destroy_found(&found)
	sum := u64(len(found.matches)) * 31 + u64(len(found.steps)) * 17
	if len(found.matches) > 0 {
		sum += u64(found.matches[0].value) + u64(found.matches[len(found.matches) - 1].value)
	}
	return sum
}

bench_select_tag_descendant :: proc(d: ^Probe_Data) -> u64 {
	return run_select(&d.tree_store.doc, &d.sel_descendant)
}

bench_select_class_attr :: proc(d: ^Probe_Data) -> u64 {
	return run_select(&d.tree_store.doc, &d.sel_class_attr)
}

bench_select_adjacent_sibling :: proc(d: ^Probe_Data) -> u64 {
	return run_select(&d.flat_store.doc, &d.sel_adj_sibling)
}

bench_select_nth_last :: proc(d: ^Probe_Data) -> u64 {
	return run_select(&d.flat_store.doc, &d.sel_nth_last)
}

bench_select_has_direct :: proc(d: ^Probe_Data) -> u64 {
	return run_select(&d.tree_store.doc, &d.sel_has_direct)
}

// The A/B runs this probe on trees before and after `tape.Fact` gained `value_at`, so it builds attribute facts, and
// sets the earlier tree's attribute reader, by layout and with names both trees declare.
FACT_VALUE_AT :: offset_of(tape.Fact, spelling) == 20

probe_attr_fact :: proc(at: tape.Node_Index, lo: u64, name_n: u32, value_lo, hi: u64) -> tape.Fact {
	f := tape.Fact{lo = lo, node = at, n = u32(hi - lo), kind = .Attribute}
	when FACT_VALUE_AT {
		f.spelling = u16(name_n)
	} else {
		f.spelling = u16(value_lo - lo) | 1 << 8
	}
	return f
}

// Gives `format` the attribute reader the earlier tree's `tape.Format` holds second from its end.
probe_attr_reader :: proc(format: ^tape.Format) {
	when !FACT_VALUE_AT {
		(^rawptr)(uintptr(format) + size_of(tape.Format) - 2 * size_of(rawptr))^ = rawptr(mock_attribute)
	}
}

// The earlier tree's reader of an attribute fact spanning `name="value"`.
mock_attribute :: proc "contextless" (doc: ^tape.Document, f: tape.Fact) -> (name, value: tape.Token) {
	lead := tape.fact_lead(f.spelling)
	name = {lo = f.lo, n = u32(lead) - 2, kind = .String, role = .Key}
	value = {lo = f.lo + lead, n = f.n - u32(lead) - 1, kind = .String}
	return
}

main :: proc() {
	probe_attr_reader(&MOCK_FMT)
	d := new(Probe_Data)
	defer {
		css.destroy(&d.sel_descendant)
		css.destroy(&d.sel_class_attr)
		css.destroy(&d.sel_adj_sibling)
		css.destroy(&d.sel_nth_last)
		css.destroy(&d.sel_has_direct)
		markup_store_destroy(&d.tree_store)
		markup_store_destroy(&d.flat_store)
		free(d)
	}

	build_tree_fixture(&d.tree_store)
	build_flat_fixture(&d.flat_store)
	for s in COMPILE_SELECTORS {
		d.compile_bytes += len(s) * 64
	}

	err: tape.Error
	d.sel_descendant, err = css.compile("main section ul a")
	assert(err == nil)
	d.sel_class_attr, err = css.compile("section.featured > ul > li.active > a[href*='active']")
	assert(err == nil)
	d.sel_adj_sibling, err = css.compile("a + b")
	assert(err == nil)
	d.sel_nth_last, err = css.compile("list > :nth-last-child(-n+4)")
	assert(err == nil)
	d.sel_has_direct, err = css.compile("li:has(> span.badge)")
	assert(err == nil)

	bench.run_with("compile_selectors", d.compile_bytes, d, bench_compile_selectors)
	bench.run_with("select_tag_descendant", len(d.tree_store.src), d, bench_select_tag_descendant)
	bench.run_with("select_class_attr", len(d.tree_store.src), d, bench_select_class_attr)
	bench.run_with("select_adjacent_sibling", len(d.flat_store.src), d, bench_select_adjacent_sibling)
	bench.run_with("select_nth_last", len(d.flat_store.src), d, bench_select_nth_last)
	bench.run_with("select_has_direct", len(d.tree_store.src), d, bench_select_has_direct)
}
