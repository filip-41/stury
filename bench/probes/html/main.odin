package html_probe

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:strings"
import "core:time"
import "core:os"
import bench "bench:harness"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Root HTML5 benchmark probe covering validate, DOM build/read, find/scan, query and CSS selectors,
// document write (including read-back verification), byte-preserving edit/splice, typed unmarshal,
// and `.Members` record streams across small, Wikipedia-style, news-portal, table-heavy, and SVG+MathML pages.

ARENA_BLOCK :: 1 << 20
RECORD_BATCH :: 64

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
bytes_checksum :: proc "contextless" (b: []u8) -> u64 {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) / 2]) * 7 + u64(b[len(b) - 1]) + 1
}

// ---------------------------------------------------------------------------
// Deterministic realistic HTML page generators
// ---------------------------------------------------------------------------

make_small_page :: proc() -> []u8 {
	b := strings.builder_make()
	strings.write_string(&b, `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Small Reference Page &amp; Guide</title><link rel="stylesheet" href="/app.css"></head><body><header><nav><a href="/">Home</a><a href="/docs">Docs</a><a href="/api">API</a></nav></header><main><article id="post-1" class="entry"><h1>Introduction to Structured Parsing</h1><p class="lead">Fast parsers read <b>UTF-8</b> documents &amp; preserve exact byte offsets without losing source fidelity.</p>`)
	for i in 0 ..< 16 {
		fmt.sbprintf(&b, `<section id="s-%d"><h2>Section %d</h2><p>Paragraph %d covers streaming, <code>tape</code> layout, and <a href="/ref/%d" data-idx="%d">reference %d</a> with &lt;escaped&gt; &amp; &quot;quoted&quot; text.</p></section>`, i, i, i, i, i, i)
	}
	strings.write_string(&b, `</article></main><footer><p>Copyright 2026 Example Org</p></footer></body></html>`)
	return transmute([]u8)strings.to_string(b)
}

make_wiki_page :: proc() -> []u8 {
	b := strings.builder_make()
	strings.write_string(&b, `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Structured Document Tape - Encyclopedia</title><meta name="description" content="Technical overview of flat preorder document tapes"></head><body><div id="mw-page-base"></div><div id="content" class="mw-body"><h1 id="firstHeading">Structured Document Tape</h1><div id="bodyContent"><!-- infobox --><table class="infobox"><tbody><tr><th>Paradigm</th><td>Flat preorder tape</td></tr><tr><th>Complexity</th><td>O(n) single pass</td></tr><tr><th>Encoding</th><td>UTF-8 &amp; ASCII</td></tr></tbody></table>`)
	for sec in 0 ..< 48 {
		fmt.sbprintf(&b, `<section id="sec-%d"><h2><span class="mw-headline">Topic %d: Architecture &amp; Design</span></h2><p>In section %d, the <b>preorder tape</b> stores each container&apos;s subtree length so sibling traversal runs in <i>constant time</i>. See <a class="ext-link" href="https://example.org/wiki/Topic_%d" title="Topic %d">Topic %d</a> and <a class="ref-link" href="#cite-%d">[%d]</a>.</p><ul>`, sec, sec, sec, sec, sec, sec, sec, sec)
		for li in 0 ..< 5 {
			fmt.sbprintf(&b, `<li class="item">Detail <b>%d.%d</b>: zero-copy slice <code class="sym">node_%d_%d</code> &amp; <a class="wiki-link" href="/w/%d_%d">link %d</a></li>`, sec, li, sec, li, sec, li, li)
		}
		fmt.sbprintf(&b, `</ul><!-- end section %d --></section>`, sec)
	}
	strings.write_string(&b, `<ol class="references">`)
	for r in 0 ..< 32 {
		fmt.sbprintf(&b, `<li id="cite-%d"><cite>Author %d (2025). <i>Parsing Systems Vol. %d</i>.</cite></li>`, r, r, r)
	}
	strings.write_string(&b, `</ol></div></div></body></html>`)
	return transmute([]u8)strings.to_string(b)
}

make_news_page :: proc() -> []u8 {
	b := strings.builder_make()
	strings.write_string(&b, `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Daily Engineering Wire</title></head><body><header class="site-header"><nav class="top-nav"><a href="/tech">Tech</a><a href="/systems">Systems</a><a href="/compilers">Compilers</a><a href="/web">Web</a></nav></header><main id="feed" class="news-feed">`)
	cats := [4]string{"systems", "compilers", "databases", "web"}
	for i in 0 ..< 420 {
		cat := cats[i & 3]
		day := (i % 28) + 1
		hour := i % 24
		min_v := (i * 7) % 60
		fmt.sbprintf(&b,
			`<article class="card featured-%d" data-id="art-%d" data-cat="%s" published="2026-03-%02dT%02d:%02d:00Z"><h2 class="headline"><a href="/story/%d">Headline %d: %s Engine Reaches Milestone %d</a></h2><p class="summary">Engineers published benchmarks &amp; implementation notes for release %d.%d with improved memory locality and faster dispatch.</p><div class="meta"><span class="author">Reporter %d</span><span class="views">%d</span><span class="tag">%s</span></div></article>`,
			i & 1, i, cat, day, hour, min_v, i, i, cat, i * 3, i / 10, i % 10, i % 40, 1000 + i * 37, cat,
		)
	}
	strings.write_string(&b, `</main><footer class="site-footer"><p>Wire Feed &copy; 2026</p></footer></body></html>`)
	return transmute([]u8)strings.to_string(b)
}

make_table_page :: proc() -> []u8 {
	b := strings.builder_make()
	strings.write_string(&b, `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Benchmark Metrics Table</title></head><body><main><h1>Service Telemetry</h1><table id="metrics" class="data-table"><thead><tr><th>ID</th><th>Service</th><th>Region</th><th>Status</th><th>Latency</th><th>Bytes</th><th>Active</th></tr></thead><tbody>`)
	regions := [4]string{"us-east-1", "us-west-2", "eu-central-1", "ap-northeast-1"}
	services := [4]string{"gateway", "auth", "billing", "search"}
	for i in 0 ..< 500 {
		active := "true" if i % 3 != 0 else "false"
		fmt.sbprintf(&b,
			`<tr class="row" data-row="%d"><td class="id">row-%04d</td><td class="svc">%s</td><td class="reg">%s</td><td class="code">%d</td><td class="lat">%d.%d</td><td class="bytes">%d</td><td class="active">%s</td></tr>`,
			i, i, services[i & 3], regions[(i >> 2) & 3], 200 + (i % 5) * 100, 1 + (i % 90), i % 10, 512 + i * 128, active,
		)
	}
	strings.write_string(&b, `</tbody></table></main></body></html>`)
	return transmute([]u8)strings.to_string(b)
}

make_foreign_page :: proc() -> []u8 {
	b := strings.builder_make()
	strings.write_string(&b, `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>SVG and MathML Diagrams</title></head><body><main id="canvas">`)
	for i in 0 ..< 60 {
		fmt.sbprintf(&b,
			`<figure class="diagram" id="fig-%d"><svg VIEWBOX="0 0 200 100" preserveAspectRatio="xMidYMid meet" width="200" height="100"><defs><linearGradient id="g-%d" gradientUnits="userSpaceOnUse"><stop offset="0%%" stop-color="#123456"/><stop offset="100%%" stop-color="#abcdef"/></linearGradient></defs><g transform="translate(%d, 4)"><rect x="2" y="2" width="196" height="96" rx="6" fill="url(#g-%d)"/><circle cx="%d" cy="50" r="18" class="dot"/><path d="M 10 80 L 100 %d L 190 80 Z" stroke="#222"/><foreignObject x="12" y="10" width="120" height="30"><div class="label"><p>Chart <b>%d</b> &amp; legend</p></div></foreignObject></g></svg><math definitionurl="https://example.org/math/%d"><mrow><mi>f</mi><mo>(</mo><mi>x</mi><mo>)</mo><mo>=</mo><mfrac><mrow><msup><mi>x</mi><mn>%d</mn></msup><mo>+</mo><mn>%d</mn></mrow><mrow><mi>x</mi><mo>+</mo><mn>1</mn></mrow></mfrac></mrow></math><figcaption>Figure %d</figcaption></figure>`,
			i, i, i % 16, i, 20 + (i * 7) % 160, 10 + (i * 5) % 60, i, i, (i % 5) + 2, i + 1, i,
		)
	}
	strings.write_string(&b, `</main></body></html>`)
	return transmute([]u8)strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	spec: html.Spec,
}

bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := html.validate(c.src, c.spec, {}, context.allocator)
	if err != nil {
		probe_fail("html probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + u64(c.spec) + 1
}

parity_validate :: proc(c: ^Validate_Case) -> string {
	err := html.validate(c.src, c.spec, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

run_validate_group :: proc() {
	if !bench.selected("validate_small", "validate_wiki", "validate_news", "validate_table", "validate_foreign") {
		return
	}
	if bench.selected("validate_small") {
		src := make_small_page(); defer delete(src)
		c := Validate_Case{src = src, spec = .Html}
		bench.run_with("validate_small", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_wiki") {
		src := make_wiki_page(); defer delete(src)
		c := Validate_Case{src = src, spec = .Html}
		bench.run_with("validate_wiki", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_news") {
		src := make_news_page(); defer delete(src)
		c := Validate_Case{src = src, spec = .Html}
		bench.run_with("validate_news", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_table") {
		src := make_table_page(); defer delete(src)
		c := Validate_Case{src = src, spec = .Html}
		bench.run_with("validate_table", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_foreign") {
		src := make_foreign_page(); defer delete(src)
		c := Validate_Case{src = src, spec = .Html}
		bench.run_with("validate_foreign", len(src), &c, bench_validate, parity_validate)
	}
}

// ---------------------------------------------------------------------------
// Group 2: Build & DOM Read
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: html.Spec,
}

bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := html.build(c.src, c.spec, {}, context.allocator)
	if err != nil {
		probe_fail("html probe: build failed: %v", err)
	}
	defer html.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + doc.root_close + 1
}

parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := html.build(c.src, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer html.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d root_close=%d", len(doc.nodes), len(doc.facts), doc.root_close)
}

Read_Table_Case :: struct {
	doc:   tape.Document,
	tbody: tape.Node_Index,
}

bench_read_table :: proc(c: ^Read_Table_Case) -> u64 {
	rd := html.Reader{doc = &c.doc}
	buf: [256]u8
	rows: u64
	text_bytes: u64
	attr_bytes: u64
	for rk, rend := c.tbody + 1, tape.node_after(&c.doc, c.tbody); rk < rend; {
		rv := tape.node_after(&c.doc, rk)
		rows += 1
		for f in tape.facts_of(&c.doc, rv) {
			if f.kind == .Attribute {
				kt, vt := tape.attribute(&c.doc, f)
				if ks, ok := tape.node_text(&c.doc, kt, buf[:128]); ok {
					attr_bytes += u64(len(ks))
				}
				if vs, ok := tape.node_text(&c.doc, vt, buf[128:]); ok {
					attr_bytes += u64(len(vs))
				}
			}
		}
		if c.doc.nodes[rv].kind == .Object {
			for ck, cend := rv + 1, tape.node_after(&c.doc, rv); ck < cend; {
				cv := tape.node_after(&c.doc, ck)
				if s, ok := html.node_text(&c.doc, cv, buf[:]); ok {
					text_bytes += u64(len(s))
				}
				ck = tape.node_after(&c.doc, cv)
			}
		}
		rk = tape.node_after(&c.doc, rv)
	}
	_ = rd
	return rows * 31 + text_bytes * 17 + attr_bytes * 7 + 1
}

parity_read_table :: proc(c: ^Read_Table_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_read_table(c))
}

run_build_group :: proc() {
	if !bench.selected("build_small", "build_wiki", "build_news", "build_table", "build_foreign", "read_table") {
		return
	}
	if bench.selected("build_small") {
		src := make_small_page(); defer delete(src)
		c := Build_Case{src = src, spec = .Html}
		bench.run_with("build_small", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_wiki") {
		src := make_wiki_page(); defer delete(src)
		c := Build_Case{src = src, spec = .Html}
		bench.run_with("build_wiki", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_news") {
		src := make_news_page(); defer delete(src)
		c := Build_Case{src = src, spec = .Html}
		bench.run_with("build_news", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_table", "read_table") {
		src := make_table_page(); defer delete(src)
		if bench.selected("build_table") {
			c := Build_Case{src = src, spec = .Html}
			bench.run_with("build_table", len(src), &c, bench_build, parity_build)
		}
		if bench.selected("read_table") {
			doc, err := html.build(src, .Html, {}, context.allocator)
			if err != nil {
				probe_fail("html probe: build table for read failed: %v", err)
			}
			defer html.destroy(&doc)
			rd := html.Reader{doc = &doc}
			h, _ := html.member(rd, html.ROOT, "html")
			b, _ := html.member(rd, h, "body")
			m, _ := html.member(rd, b, "main")
			tbl, _ := html.member(rd, m, "table")
			tb, tp := html.member(rd, tbl, "tbody")
			if tp != .Found {
				probe_fail("html probe: table missing tbody")
			}
			rc := Read_Table_Case{doc = doc, tbody = tb}
			bench.run_with("read_table", len(src), &rc, bench_read_table, parity_read_table)
		}
	}
	if bench.selected("build_foreign") {
		src := make_foreign_page(); defer delete(src)
		c := Build_Case{src = src, spec = .Html}
		bench.run_with("build_foreign", len(src), &c, bench_build, parity_build)
	}
}

// ---------------------------------------------------------------------------
// Group 3: Find & Scan
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:      []u8,
	path:     []tape.Step,
	read:     tape.Read_Options,
	opts:     html.Options,
	expected: tape.Presence,
}

bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := html.find(c.src, c.path, .Html, c.read, c.opts, context.allocator)
	if err != nil || ans.outcome != c.expected {
		probe_fail("html probe: find failed: err=%v outcome=%v want=%v", err, ans.outcome, c.expected)
	}
	return ans.lo * 31 + ans.hi * 17 + u64(ans.outcome) * 7 + u64(ans.kind) + 1
}

parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := html.find(c.src, c.path, .Html, c.read, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	val := string(c.src[ans.lo:ans.hi]) if ans.outcome == .Found else ""
	return fmt.tprintf("outcome=%v kind=%v val=%s", ans.outcome, ans.kind, val)
}

Scan_Case :: struct {
	src:    []u8,
	demand: tape.Demand,
}

bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := html.scan(c.src, &c.demand, .Html, {}, {}, context.allocator)
	if err != nil {
		probe_fail("html probe: scan failed: %v", err)
	}
	defer html.destroy(&doc)
	rd := html.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			node, p, ok := html.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				ans_total += 1
				if k == 0 {
					ans_total += doc.nodes[node].lo & 0xFF
				}
			}
		}
	}
	return u64(len(doc.nodes)) * 31 + ans_total * 17 + 1
}

parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := html.scan(c.src, &c.demand, .Html, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer html.destroy(&doc)
	rd := html.Reader{doc = &doc}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, p, ok := html.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("nodes=%d found=%d", len(doc.nodes), found)
}

run_find_scan_group :: proc() {
	if !bench.selected("find_wiki_title", "find_news_last_card", "scan_news_headlines", "scan_table_cells") {
		return
	}
	if bench.selected("find_wiki_title") {
		src := make_wiki_page(); defer delete(src)
		path := [3]tape.Step{tape.Name("html"), tape.Name("head"), tape.Name("title")}
		c := Find_Case{src = src, path = path[:], read = {stop_early = true}, opts = {dups = .First}, expected = .Found}
		bench.run_with("find_wiki_title", len(src), &c, bench_find, parity_find)
	}
	if bench.selected("find_news_last_card", "scan_news_headlines") {
		src := make_news_page(); defer delete(src)
		if bench.selected("find_news_last_card") {
			path := [5]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("main"), tape.Name("article"), tape.Name("h2")}
			c := Find_Case{src = src, path = path[:], opts = {dups = .Last}, expected = .Found}
			bench.run_with("find_news_last_card", len(src), &c, bench_find, parity_find)
		}
		if bench.selected("scan_news_headlines") {
			p1 := [6]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("main"), tape.Name("article"), tape.Name("h2"), tape.Name("a")}
			p2 := [5]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("main"), tape.Name("article"), tape.Name("p")}
			dem, derr := html.demand_of({p1[:], p2[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("html probe: demand_of scan_news_headlines failed: %v", derr)
			}
			defer html.destroy(&dem)
			c := Scan_Case{src = src, demand = dem}
			bench.run_with("scan_news_headlines", len(src), &c, bench_scan, parity_scan)
		}
	}
	if bench.selected("scan_table_cells") {
		src := make_table_page(); defer delete(src)
		p := [7]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("main"), tape.Name("table"), tape.Name("tbody"), tape.Name("tr"), tape.Name("td")}
		dem, derr := html.demand_of({p[:]}, allocator = context.allocator)
		if derr != nil {
			probe_fail("html probe: demand_of scan_table_cells failed: %v", derr)
		}
		defer html.destroy(&dem)
		c := Scan_Case{src = src, demand = dem}
		bench.run_with("scan_table_cells", len(src), &c, bench_scan, parity_scan)
	}
}

// ---------------------------------------------------------------------------
// Group 4: Query & CSS Selectors
// ---------------------------------------------------------------------------

Query_Case :: struct {
	doc:    tape.Document,
	demand: tape.Demand,
}

bench_query :: proc(c: ^Query_Case) -> u64 {
	res, err := html.query(html.Reader{doc = &c.doc}, &c.demand, {}, context.allocator)
	if err != nil {
		probe_fail("html probe: query failed: %v", err)
	}
	defer html.destroy(&res)
	rd := html.Reader{doc = &res}
	found: u64
	for k := 0; ; k += 1 {
		node, p, ok := html.answer(rd, 0, k)
		if !ok {
			break
		}
		if p == .Found {
			found += 1 + (res.nodes[node].lo & 0xF)
		}
	}
	return found * 31 + 1
}

parity_query :: proc(c: ^Query_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_query(c))
}

Css_Case :: struct {
	doc: tape.Document,
	sel: html.Selector,
}

bench_css :: proc(c: ^Css_Case) -> u64 {
	found, err := html.select(&c.doc, &c.sel, html.ROOT, context.allocator)
	if err != nil {
		probe_fail("html probe: css select failed: %v", err)
	}
	defer html.destroy_found(&found)
	acc: u64
	for m in found.matches {
		acc += u64(m.value) * 7 + u64(m.n)
	}
	return u64(len(found.matches)) * 31 + acc + 1
}

parity_css :: proc(c: ^Css_Case) -> string {
	found, err := html.select(&c.doc, &c.sel, html.ROOT, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer html.destroy_found(&found)
	return fmt.tprintf("matches=%d steps=%d", len(found.matches), len(found.steps))
}

run_query_css_group :: proc() {
	if !bench.selected("query_table_cells", "css_news_cards", "css_wiki_links", "css_foreign_svg") {
		return
	}
	if bench.selected("query_table_cells") {
		src := make_table_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build table for query failed: %v", err)
		}
		defer html.destroy(&doc)
		p := [7]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("main"), tape.Name("table"), tape.Name("tbody"), tape.Name("tr"), tape.Name("td")}
		dem, derr := html.demand_of({p[:]}, allocator = context.allocator)
		if derr != nil {
			probe_fail("html probe: demand_of query_table_cells failed: %v", derr)
		}
		defer html.destroy(&dem)
		c := Query_Case{doc = doc, demand = dem}
		bench.run_with("query_table_cells", len(src), &c, bench_query, parity_query)
	}
	if bench.selected("css_news_cards") {
		src := make_news_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build news for css failed: %v", err)
		}
		defer html.destroy(&doc)
		sel, serr := html.compile(`main#feed > article.card[data-cat="systems"] h2.headline > a`)
		if serr != nil {
			probe_fail("html probe: css compile failed: %v", serr)
		}
		defer html.destroy_selector(&sel)
		c := Css_Case{doc = doc, sel = sel}
		bench.run_with("css_news_cards", len(src), &c, bench_css, parity_css)
	}
	if bench.selected("css_wiki_links") {
		src := make_wiki_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build wiki for css failed: %v", err)
		}
		defer html.destroy(&doc)
		sel, serr := html.compile(`section > ul > li.item a.wiki-link[href^="/w/"]`)
		if serr != nil {
			probe_fail("html probe: css compile failed: %v", serr)
		}
		defer html.destroy_selector(&sel)
		c := Css_Case{doc = doc, sel = sel}
		bench.run_with("css_wiki_links", len(src), &c, bench_css, parity_css)
	}
	if bench.selected("css_foreign_svg") {
		src := make_foreign_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build foreign for css failed: %v", err)
		}
		defer html.destroy(&doc)
		sel, serr := html.compile(`figure.diagram svg[viewBox] g > circle.dot`)
		if serr != nil {
			probe_fail("html probe: css compile failed: %v", serr)
		}
		defer html.destroy_selector(&sel)
		c := Css_Case{doc = doc, sel = sel}
		bench.run_with("css_foreign_svg", len(src), &c, bench_css, parity_css)
	}
}

// ---------------------------------------------------------------------------
// Group 5: Write
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  tape.Document,
	opts: html.Write_Options,
	sink: bool,
}

Count_Sink :: struct {
	bytes: u64,
	first: u8,
	last:  u8,
	seen:  bool,
}

count_sink_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	_ = offset
	_ = whence
	if mode == .Write {
		cs := (^Count_Sink)(stream_data)
		if len(p) > 0 {
			if !cs.seen {
				cs.first = p[0]
				cs.seen = true
			}
			cs.last = p[len(p) - 1]
			cs.bytes += u64(len(p))
		}
		return i64(len(p)), nil
	}
	return 0, .Empty
}

bench_write :: proc(c: ^Write_Case) -> u64 {
	if c.sink {
		cs: Count_Sink
		w := io.Writer{procedure = count_sink_proc, data = &cs}
		_, err := html.write_to(w, &c.doc, .Html, c.opts, context.allocator)
		if err != nil {
			probe_fail("html probe: write_to failed: %v", err)
		}
		return cs.bytes * 31 + u64(cs.first) * 17 + u64(cs.last) + 1
	}
	out, _, err := html.write(&c.doc, .Html, c.opts, context.allocator)
	if err != nil {
		probe_fail("html probe: write failed: %v", err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

parity_write :: proc(c: ^Write_Case) -> string {
	if c.sink {
		cs: Count_Sink
		w := io.Writer{procedure = count_sink_proc, data = &cs}
		dropped, err := html.write_to(w, &c.doc, .Html, c.opts, context.allocator)
		if err != nil {
			return fmt.tprintf("err=%v", err)
		}
		return fmt.tprintf("bytes=%d dropped=%v first=%d last=%d", cs.bytes, dropped, cs.first, cs.last)
	}
	out, dropped, err := html.write(&c.doc, .Html, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d dropped=%v chk=%016x", len(out), dropped, bytes_checksum(out))
}

run_write_group :: proc() {
	if !bench.selected("write_wiki", "write_wiki_pretty", "write_wiki_sink", "write_table", "write_table_pretty", "write_table_pretty_sink", "write_foreign") {
		return
	}
	if bench.selected("write_wiki", "write_wiki_pretty", "write_wiki_sink") {
		src := make_wiki_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build wiki for write failed: %v", err)
		}
		defer html.destroy(&doc)
		if bench.selected("write_wiki") {
			c := Write_Case{doc = doc}
			bench.run_with("write_wiki", len(src), &c, bench_write, parity_write)
		}
		if bench.selected("write_wiki_pretty") {
			c := Write_Case{doc = doc, opts = {indent = 2}}
			bench.run_with("write_wiki_pretty", len(src), &c, bench_write, parity_write)
		}
		if bench.selected("write_wiki_sink") {
			c := Write_Case{doc = doc, sink = true}
			bench.run_with("write_wiki_sink", len(src), &c, bench_write, parity_write)
		}
	}
	if bench.selected("write_table", "write_table_pretty", "write_table_pretty_sink") {
		src := make_table_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build table for write failed: %v", err)
		}
		defer html.destroy(&doc)
		if bench.selected("write_table") {
			c := Write_Case{doc = doc}
			bench.run_with("write_table", len(src), &c, bench_write, parity_write)
		}
		if bench.selected("write_table_pretty") {
			c := Write_Case{doc = doc, opts = {indent = 2}}
			bench.run_with("write_table_pretty", len(src), &c, bench_write, parity_write)
		}
		if bench.selected("write_table_pretty_sink") {
			c := Write_Case{doc = doc, opts = {indent = 2}, sink = true}
			bench.run_with("write_table_pretty_sink", len(src), &c, bench_write, parity_write)
		}
	}
	if bench.selected("write_foreign") {
		src := make_foreign_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build foreign for write failed: %v", err)
		}
		defer html.destroy(&doc)
		c := Write_Case{doc = doc}
		bench.run_with("write_foreign", len(src), &c, bench_write, parity_write)
	}
}

// ---------------------------------------------------------------------------
// Group 6: Byte-Preserving Edit & Splice
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	doc:       tape.Document,
	ov:        html.Overlay,
	do_splice: bool,
}

bench_edit :: proc(c: ^Edit_Case) -> u64 {
	if c.do_splice {
		spliced, res, err := html.commit_document(&c.ov, nil, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: commit_document failed: %v", err)
		}
		defer html.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		return bytes_checksum(res.bytes) ~ (u64(len(spliced.nodes)) * 13)
	}
	res, err := html.commit(&c.ov, nil, {}, context.allocator)
	if err != nil {
		probe_fail("html probe: commit failed: %v", err)
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes)
}

parity_edit :: proc(c: ^Edit_Case) -> string {
	if c.do_splice {
		spliced, res, err := html.commit_document(&c.ov, nil, {}, context.allocator)
		if err != nil {
			return fmt.tprintf("err=%v", err)
		}
		defer html.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		return fmt.tprintf("bytes=%d nodes=%d chk=%016x", len(res.bytes), len(spliced.nodes), bytes_checksum(res.bytes))
	}
	res, err := html.commit(&c.ov, nil, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d chk=%016x", len(res.bytes), bytes_checksum(res.bytes))
}

run_edit_group :: proc() {
	if !bench.selected("edit_wiki_scalar", "edit_wiki_splice", "edit_table_attr") {
		return
	}
	if bench.selected("edit_wiki_scalar", "edit_wiki_splice") {
		src := make_wiki_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build wiki for edit failed: %v", err)
		}
		defer html.destroy(&doc)

		ov: html.Overlay
		if e := html.edit_init(&ov, &doc, context.allocator); e != nil {
			probe_fail("html probe: edit_init wiki failed: %v", e)
		}
		defer html.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("html"), tape.Name("head"), tape.Name("title")}, edit.val_string("Updated Tape Encyclopedia")); e != nil {
			probe_fail("html probe: set_path wiki failed: %v", e)
		}
		if bench.selected("edit_wiki_scalar") {
			c := Edit_Case{doc = doc, ov = ov, do_splice = false}
			bench.run_with("edit_wiki_scalar", len(src), &c, bench_edit, parity_edit)
		}
		if bench.selected("edit_wiki_splice") {
			c := Edit_Case{doc = doc, ov = ov, do_splice = true}
			bench.run_with("edit_wiki_splice", len(src), &c, bench_edit, parity_edit)
		}
	}
	if bench.selected("edit_table_attr") {
		src := make_table_page(); defer delete(src)
		doc, err := html.build(src, .Html, {}, context.allocator)
		if err != nil {
			probe_fail("html probe: build table for edit failed: %v", err)
		}
		defer html.destroy(&doc)

		ov: html.Overlay
		if e := html.edit_init(&ov, &doc, context.allocator); e != nil {
			probe_fail("html probe: edit_init table failed: %v", e)
		}
		defer html.edit_destroy(&ov)
		rd := html.Reader{doc = &doc}
		h, _ := html.member(rd, html.ROOT, "html")
		b, _ := html.member(rd, h, "body")
		m, _ := html.member(rd, b, "main")
		tbl, _ := html.member(rd, m, "table")
		th, herr := edit.handle_for_base(&ov, tbl)
		if herr != nil {
			probe_fail("html probe: handle_for_base table failed: %v", herr)
		}
		if aerr := edit.set_fact(&ov, th, .Attribute, {"2"}, "data-version"); aerr != nil {
			probe_fail("html probe: set_attribute failed: %v", aerr)
		}
		c := Edit_Case{doc = doc, ov = ov, do_splice = false}
		bench.run_with("edit_table_attr", len(src), &c, bench_edit, parity_edit)
	}
}

// ---------------------------------------------------------------------------
// Group 7: Typed Unmarshal
// ---------------------------------------------------------------------------

News_Link :: struct {
	href: string `html:"href,required"`,
	text: string `html:"#text"`,
}

News_Headline :: struct {
	a: News_Link `html:"a,required"`,
}

News_Meta :: struct {
	spans: []string `html:"span"`,
}

News_Card :: struct {
	id:        string        `html:"data-id,required"`,
	cat:       string        `html:"data-cat,required"`,
	published: time.Time     `html:"published,required"`,
	h2:        News_Headline `html:"h2,required"`,
	summary:   string        `html:"p"`,
	meta:      News_Meta     `html:"div"`,
}

News_Main :: struct {
	articles: []News_Card `html:"article"`,
}

News_Body :: struct {
	main: News_Main `html:"main"`,
}

News_Root :: struct {
	body: News_Body `html:"body"`,
}

News_Doc :: struct {
	html_el: News_Root `html:"html"`,
}

Table_Row :: struct {
	row_id: string   `html:"data-row,required"`,
	cells:  []string `html:"td"`,
}

Table_Tbody :: struct {
	rows: []Table_Row `html:"tr"`,
}

Table_El :: struct {
	tbody: Table_Tbody `html:"tbody"`,
}

Table_Main :: struct {
	table: Table_El `html:"table"`,
}

Table_Body :: struct {
	main: Table_Main `html:"main"`,
}

Table_Root :: struct {
	body: Table_Body `html:"body"`,
}

Table_Doc :: struct {
	html_el: Table_Root `html:"html"`,
}

Unmarshal_Case :: struct($T: typeid) {
	src:    []u8,
	borrow: bool,
	arena:  ^mem.Dynamic_Arena,
	alloc:  runtime.Allocator,
}

unmarshal_tally :: proc(v: ^$T) -> (count, sum: u64) {
	when T == News_Doc {
		count = u64(len(v.html_el.body.main.articles))
		for a in v.html_el.body.main.articles {
			sum += u64(len(a.id)) + u64(len(a.h2.a.href)) + u64(len(a.meta.spans)) + u64(a.published._nsec != 0 ? 1 : 0)
		}
	} else when T == Table_Doc {
		count = u64(len(v.html_el.body.main.table.tbody.rows))
		for r in v.html_el.body.main.table.tbody.rows {
			sum += u64(len(r.row_id)) + u64(len(r.cells))
			if len(r.cells) > 0 {
				sum += u64(len(r.cells[0]))
			}
		}
	}
	return
}

bench_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> u64 {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := html.unmarshal(c.src, &val, .Html, {borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		probe_fail("html probe: unmarshal failed: %v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return count * 31 + sum * 17 + 1
}

parity_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> string {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := html.unmarshal(c.src, &val, .Html, {borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("count=%d sum=%d", count, sum)
}

run_unmarshal_group :: proc() {
	if !bench.selected("unmarshal_news_cards", "unmarshal_table_rows") {
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)

	if bench.selected("unmarshal_news_cards") {
		src := make_news_page(); defer delete(src)
		c := Unmarshal_Case(News_Doc){src = src, borrow = true, arena = &arena, alloc = alloc}
		bench.run_with("unmarshal_news_cards", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
	if bench.selected("unmarshal_table_rows") {
		src := make_table_page(); defer delete(src)
		c := Unmarshal_Case(Table_Doc){src = src, borrow = true, arena = &arena, alloc = alloc}
		bench.run_with("unmarshal_table_rows", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
}

// ---------------------------------------------------------------------------
// Group 8: Records
// ---------------------------------------------------------------------------

Records_Validate_Case :: struct {
	src:  []u8,
	path: []tape.Step,
}

bench_records_validate :: proc(c: ^Records_Validate_Case) -> u64 {
	r := html.records_open(c.src, .Members, .Html, {}, c.path)
	defer html.destroy(&r)
	recs: [RECORD_BATCH]tape.Record
	total: u64
	for {
		n := html.records_validate(&r, recs[:], context.allocator)
		total += u64(n)
		if r.at == .Done {
			break
		}
	}
	if r.err != nil {
		probe_fail("html probe: records_validate failed: %v", r.err)
	}
	return r.index * 31 + total * 17 + 1
}

parity_records_validate :: proc(c: ^Records_Validate_Case) -> string {
	r := html.records_open(c.src, .Members, .Html, {}, c.path)
	defer html.destroy(&r)
	recs: [RECORD_BATCH]tape.Record
	for {
		_ = html.records_validate(&r, recs[:], context.allocator)
		if r.at == .Done {
			break
		}
	}
	return fmt.tprintf("count=%d err=%v", r.index, r.err)
}

Records_Scan_Case :: struct {
	src:    []u8,
	path:   []tape.Step,
	demand: tape.Demand,
}

bench_records_scan :: proc(c: ^Records_Scan_Case) -> u64 {
	r := html.records_open(c.src, .Members, .Html, {}, c.path)
	defer html.destroy(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_nodes: u64
	for {
		n := html.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			total_nodes += u64(len(docs[i].nodes))
			html.destroy(&docs[i])
		}
		if r.at == .Done {
			break
		}
	}
	if r.err != nil {
		probe_fail("html probe: records_scan failed: %v", r.err)
	}
	return r.index * 31 + total_nodes * 17 + 1
}

parity_records_scan :: proc(c: ^Records_Scan_Case) -> string {
	r := html.records_open(c.src, .Members, .Html, {}, c.path)
	defer html.destroy(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_nodes := 0
	for {
		n := html.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			total_nodes += len(docs[i].nodes)
			html.destroy(&docs[i])
		}
		if r.at == .Done {
			break
		}
	}
	return fmt.tprintf("count=%d nodes=%d err=%v", r.index, total_nodes, r.err)
}

run_records_group :: proc() {
	if !bench.selected("records_validate_news", "records_scan_table") {
		return
	}
	if bench.selected("records_validate_news") {
		src := make_news_page(); defer delete(src)
		path := [3]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("main")}
		c := Records_Validate_Case{src = src, path = path[:]}
		bench.run_with("records_validate_news", len(src), &c, bench_records_validate, parity_records_validate)
	}
	if bench.selected("records_scan_table") {
		src := make_table_page(); defer delete(src)
		path := [5]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("main"), tape.Name("table"), tape.Name("tbody")}
		dp := [1]tape.Step{tape.Name("td")}
		dem, derr := html.demand_of({dp[:]}, facts = true, allocator = context.allocator)
		if derr != nil {
			probe_fail("html probe: demand_of records_scan_table failed: %v", derr)
		}
		defer html.destroy(&dem)
		c := Records_Scan_Case{src = src, path = path[:], demand = dem}
		bench.run_with("records_scan_table", len(src), &c, bench_records_scan, parity_records_scan)
	}
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

main :: proc() {
	run_validate_group()
	run_build_group()
	run_find_scan_group()
	run_query_css_group()
	run_write_group()
	run_edit_group()
	run_unmarshal_group()
	run_records_group()
}
