# Querying and rewriting HTML and XML

Scraping links out of HTML pages, querying namespaced Atom feeds, validating XML against XSD or DTD schemas, and rewriting large HTML files often means switching between `htmlq`, `xmllint`, `xmlstarlet`, and custom scripts. Those tools remain handy if you already use them (and `xmllint` covers RelaxNG and broader libxml2 features). `stury` brings CSS selectors, XPath 1.0, streaming HTML5 rewriting, XML projection, DTD/XSD checks, and sandboxed XInclude into one CLI.

Here is a quick extraction from [`playground/files/page.html`](../../playground/files/page.html):

```sh
stury --css 'a.story text{}' playground/files/page.html
```

```text
First
Second
```

Every `sq` example below passes `--sq` explicitly because `stury` defaults to `--jq` unless you set `query_lang = "sq"` under `[defaults]` in `stury.toml`.

## Extracting from HTML with `--css`

Pass `--css` with any CSS selector, followed by an optional display suffix to pick what each match emits:

| Display suffix | Output per matching element |
| --- | --- |
| `text{}` | Plain text content |
| `attr{NAME}` | Value of attribute `NAME` |
| `html{}` | Outer HTML of the matched element |
| `json{}` | JSON object with `tag`, attributes, and `text` |
| `table{}` | Rows of an HTML `<table>` as JSON objects keyed by `<th>` headers |

Running each suffix against [`playground/files/page.html`](../../playground/files/page.html):

```sh
stury --css 'a.story attr{href}' playground/files/page.html
# /a
# /b

stury --css 'a.story html{}' playground/files/page.html
# <a class="story" href="/a">First</a>
# <a class="story" href="/b">Second</a>

stury --css 'a.story json{}' playground/files/page.html
```

```json
{
  "tag": "a",
  "class": "story",
  "href": "/a",
  "text": "First"
}
{
  "tag": "a",
  "class": "story",
  "href": "/b",
  "text": "Second"
}
```

For HTML tables, `table{}` turns `<table>` rows straight into structured records that you can render with `--table` or convert to CSV with `--to csv`:

```sh
stury --css 'table table{}' --table table.html
```

```text
┌─────────┬──────┐
│ Service │ Port │
├─────────┼──────┤
│ api     │ 8080 │
│ web     │ 443  │
└─────────┴──────┘
(2 rows)
```

### Combining CSS selectors with `--sq`

You have two ways to feed CSS matches into `--sq` pipelines.

First, pipe `--css '... json{}' --to ndjson` into `stury --from ndjson --sq`:

```sh
stury --css 'a.story json{}' --to ndjson playground/files/page.html \
| stury --from ndjson --sq '
for a in inputs {
  yield { title: a.text, href: a.href }
}
'
```

Second, embed `~css(expr):table{...}` directly inside `--sq`. The `~css` embed parses an HTML or XML string, and `:table` collects all matches into an array so `for` can iterate over them. Pass `-R -s` when reading a raw HTML file, or target a string field inside JSON or NDJSON (such as an API payload holding an HTML fragment):

```sh
# Directly on an HTML file
stury -R -s --sq '
for a in ~css(input):table{a.story json{}} {
  yield { title: a.text, href: a.href }
}
' playground/files/page.html

# Over JSON records that contain an HTML string field
printf '{"page":"home","html":"<ul><li><a class=\\"story\\" href=\\"/a\\">First</a></li><li><a class=\\"story\\" href=\\"/b\\">Second</a></li></ul>"}\n' \
| stury --sq '
for a in ~css(input.html):table{a.story json{}} {
  yield { page: input.page, title: a.text, href: a.href }
}
'
```

```json
{
  "page": "home",
  "title": "First",
  "href": "/a"
}
{
  "page": "home",
  "title": "Second",
  "href": "/b"
}
```

## Streaming HTML5 rewrites with `stury rewrite --html`

When you need to sanitize, inject attributes into, or strip elements from large HTML files, `stury rewrite --html` streams the document in one forward pass using constant memory. Because it never buffers the whole document tree, lookahead selectors like `:has()` are rejected; stick to tag, class, ID, attribute, and ancestor selectors.

All rewrite rules can be repeated and combined in one command:

| Rule flag | What it does |
| --- | --- |
| `--remove SEL` | Delete matching elements and their contents |
| `--remove-keep SEL` | Remove the opening and closing tags while keeping inner content |
| `--set-attr SEL K=V` | Set attribute `K` to `V` on matching elements |
| `--remove-attr SEL K` | Delete attribute `K` from matching elements |
| `--set-text SEL TEXT` | Replace inner content with HTML-escaped plain text |
| `--replace SEL CONTENT` | Replace the entire element with `CONTENT` |
| `--before SEL CONTENT` | Insert `CONTENT` immediately before the element |
| `--after SEL CONTENT` | Insert `CONTENT` immediately after the element |
| `--prepend SEL CONTENT` | Insert `CONTENT` right after the start tag |
| `--append SEL CONTENT` | Insert `CONTENT` right before the end tag |
| `--rename SEL TAG` | Rename matching elements to `<TAG>` |

For `--replace`, `--before`, `--after`, `--prepend`, and `--append`, `CONTENT` is inserted as raw HTML by default (or explicitly with an `html:` prefix). Prefix the value with `text:` when you want literal text escaped for HTML (`<`, `>`, `&`).

Rewriting [`playground/files/page.html`](../../playground/files/page.html) to strip ads, add `rel="noopener"`, and update the `<title>`:

```sh
stury rewrite --html \
  --remove 'a.ad' \
  --set-attr 'a.story' 'rel=noopener' \
  --set-text 'title' 'Top Stories' \
  playground/files/page.html
```

```html
<!doctype html>
<title>Top Stories</title>
<ul>
  <li><a class="story" href="/a" rel="noopener">First</a>
  <li><a class="story" href="/b" rel="noopener">Second</a>
  <li>
</ul>
```

Combining tag unwrapping, attribute removal, renaming, insertions, and `text:` escaping on a single snippet:

```html
<!-- snippet.html -->
<div class="card"><span class="badge">Old</span><p class="body" data-tmp="1">Hello</p></div>
```

```sh
stury rewrite --html \
  --remove-keep 'span.badge' \
  --remove-attr 'p.body' 'data-tmp' \
  --rename 'div.card' 'article' \
  --before 'p.body' '<h2>Heading</h2>' \
  --after 'p.body' 'text:<safe footer>' \
  --prepend 'p.body' '<strong>Note:</strong> ' \
  --append 'p.body' 'text: (updated)' \
  snippet.html
```

```html
<article class="card">Old<h2>Heading</h2><p class="body"><strong>Note:</strong> Hello (updated)</p>&lt;safe footer&gt;</article>
```

And replacing an entire element with escaped literal text:

```sh
stury rewrite --html --replace 'span.badge' 'text:<NEW>' snippet.html
# <div class="card">&lt;NEW&gt;<p class="body" data-tmp="1">Hello</p></div>
```

### In-place rewrites, compression, and encodings

`stury rewrite --html` supports the same I/O flags as the rest of the CLI:

- `-i` (`--in-place`) atomically overwrites the input file(s). It refuses compressed files so you do not accidentally replace a `.gz` archive with plain text; use `-o FILE` instead.
- `-o FILE` (`--output`) writes to a new file atomically.
- `--compress gzip|zstd|lz4` (with optional `--compress-level N`) compresses output, and `--decompress` (or automatic magic-byte sniffing) reads `.gz`, `.zst`, `.lz4`, `.bz2`, and `.xz` inputs.
- `--encoding ENC` (such as `windows-1252`, `latin1`, or `utf-16le`) and `--encoding-lossy` transcode legacy HTML encodings on the fly.

```sh
# Rewrite in place
stury rewrite --html --remove 'a.ad' -i page.html

# Rewrite and gzip the output, then rewrite the gzipped file again
stury rewrite --html --set-attr 'a.story' 'rel=noopener' --compress gzip -o page.html.gz playground/files/page.html
stury rewrite --html --decompress --set-text 'title' 'Clean News' page.html.gz

# Transcode Windows-1252 HTML while adding lang="fr"
stury rewrite --html --encoding windows-1252 --set-attr 'p' 'lang=fr' win_page.html
```

## Querying XML with `--xpath` and namespaces

For XML without namespaces, `--xpath` evaluates W3C XPath 1.0 expressions directly:

```sh
stury --xpath '//item/@sku' playground/files/order.xml
```

```json
"A1"
"B2"
```

### Avoiding the default `xmlns="..."` trap

Most real-world XML feeds and configs declare a default namespace on the root element, like [`playground/files/feed.xml`](../../playground/files/feed.xml):

```xml
<feed xmlns="http://www.w3.org/2005/Atom"><entry id="7"><title>Hi</title></entry></feed>
```

In XPath 1.0, unprefixed element names only match elements in **no namespace**. If you run `--xpath '//entry'` on an Atom feed, it returns zero matches. `stury` detects this and prints a hint on stderr so you do not have to guess why nothing came back:

```sh
stury --xpath '//entry' playground/files/feed.xml
# stderr:
# hint: document declares a default XML namespace (xmlns="http://www.w3.org/2005/Atom"); unprefixed XPath names only match nodes in no namespace. Try --xpath-ns ns="http://www.w3.org/2005/Atom" and prefix elements with ns:
```

Bind any short prefix to the namespace URI with `--xpath-ns PREFIX=URI` (repeatable for multiple namespaces) and prefix element names in your query:

```sh
stury --xpath-ns a=http://www.w3.org/2005/Atom --xpath '//a:entry/a:title/text()' playground/files/feed.xml
# "Hi"

stury --xpath-ns a=http://www.w3.org/2005/Atom --xpath '//a:entry/@id' playground/files/feed.xml
# "7"
```

Attributes like `@id` are not in the default namespace, so they stay unprefixed.

## Reading XML into `--sq`, JSON, and YAML

When you query XML with `--sq` using default settings, `stury` preserves XML attributes separately from element values so you can read attributes with `.&name` and element text with `text(...)`:

```sh
stury --sq '
for item in input.order.item[*] {
  yield { order_id: input.order.&id, sku: item.&sku, qty: text(item) }
}
' playground/files/order.xml
```

```json
{
  "order_id": "42",
  "sku": "A1",
  "qty": "3"
}
{
  "order_id": "42",
  "sku": "B2",
  "qty": "zero"
}
```

When converting XML to JSON or YAML (or writing scripts against XML whose child counts vary), three projection flags prevent common surprises.

### Preventing single-item array flips with `--xml-arrays` and `--with-attrs`

Normally, `<order><item>3</item></order>` projects `item` as an object, while two `<item>` elements project `item` as an array. Pass `--xml-arrays TAG[,TAG...]` to force those tags to always project as arrays even when only one occurs. Add `--with-attrs` to include XML attributes as `"@name"` keys and element text as `"#text"`:

```sh
# single_order.xml: <order id="7"><item sku="A1">3</item></order>
stury fmt --xml-arrays item --with-attrs --to json single_order.xml
```

```json
{
  "order": {
    "@id": "7",
    "item": [
      {
        "@sku": "A1",
        "#text": "3"
      }
    ]
  }
}
```

The same flags work when converting to YAML (`stury fmt --with-attrs --xml-arrays item --to yaml playground/files/order.xml`) or inside `--sq` (where you read `item["@sku"]` and `item["#text"]`).

### Controlling mixed content with `--xml-mixed`

Elements that mix text and inline tags, like `<p id="intro">Hello <b>world</b> and <em>friends</em>!</p>`, can be projected in three ways via `--xml-mixed`:

1. `preserve` (default): keeps child elements by tag name and collects surrounding text runs under `"#text"`.
2. `text`: flattens the element and all its descendants into one concatenated text string in document order.
3. `structured`: emits an ordered list of `{ "#text": ... }` and `{ "<tag>": ... }` segments (under `"#children"` when `--with-attrs` adds attributes) and keeps exact document interleaving.

```sh
# preserve (with --with-attrs)
stury fmt --with-attrs --xml-mixed preserve --to json mixed.xml
```

```json
{
  "p": {
    "@id": "intro",
    "#text": [
      "Hello ",
      " and ",
      "!"
    ],
    "b": "world",
    "em": "friends"
  }
}
```

```sh
# text (with --with-attrs)
stury fmt --with-attrs --xml-mixed text --to json mixed.xml
```

```json
{
  "p": {
    "@id": "intro",
    "#text": "Hello world and friends!"
  }
}
```

```sh
# structured (with --with-attrs)
stury fmt --with-attrs --xml-mixed structured --to json mixed.xml
```

```json
{
  "p": {
    "@id": "intro",
    "#children": [
      { "#text": "Hello " },
      { "b": "world" },
      { "#text": " and " },
      { "em": "friends" },
      { "#text": "!" }
    ]
  }
}
```

Without `--with-attrs`, `text` collapses the `<p>` value straight to `"Hello world and friends!"` and `structured` puts the segment array directly under `"p"`.

### Wrapping XML output with `--root`

When converting JSON, YAML, or TOML to XML with `--to xml`, pass `--root NAME` to set the outer element name:

```sh
printf '{"name":"api","port":8080}\n' | stury fmt --to xml --root service
```

```xml
<service>
  <name>api</name>
  <port>8080</port>
</service>
```

## Validating XML and expanding XInclude safely

### W3C XSD 1.0 and DTD validation

Validate an XML file against a W3C XSD 1.0 schema with `stury check --schema FILE.xsd`. On [`playground/files/order.xml`](../../playground/files/order.xml), the second `<item>` contains `"zero"` where [`playground/files/order.xsd`](../../playground/files/order.xsd) expects `xs:integer`:

```sh
stury check --schema playground/files/order.xsd playground/files/order.xml
# playground/files/order.xml: /order/item: [xsd-numeric] invalid numeric
# exit code: 1
```

For XML Document Type Definitions (DTDs), `stury check` supports both internal subsets and standalone `.dtd` files:

```sh
# Validate against an internal <!DOCTYPE ... [ ... ]> subset inside the XML file
stury check --dtd internal_note.xml

# Validate against an external .dtd file
stury check --schema note.dtd note.xml
```

Both exit with `0` when the document is valid and `1` when validation fails.

### Sandboxed XInclude 1.0 expansion (`--xinclude`)

Pass `--xinclude` to expand `<xi:include>` directives (both `parse="xml"` and `parse="text"`, plus direct-child `<xi:fallback>` when an included file inside the sandbox does not exist). By default, includes are rooted to the XML document's directory (or the current working directory for stdin); override that root with `--xinclude-base DIR`.

Given `docs/book.xml`:

```xml
<book xmlns:xi="http://www.w3.org/2001/XInclude">
  <xi:include href="parts/chapter.xml"/>
  <license><xi:include href="parts/license.txt" parse="text"/></license>
  <xi:include href="parts/optional.xml">
    <xi:fallback><note>No appendix</note></xi:fallback>
  </xi:include>
</book>
```

Expanding and querying it:

```sh
stury fmt --xinclude --to xml docs/book.xml
```

```xml
<book xmlns:xi="http://www.w3.org/2001/XInclude">
  <chapter id="1">
    <title>Intro</title>
  </chapter>
  <license>MIT License &lt;2026&gt;
</license>
  <note>No appendix</note>
</book>
```

```sh
stury --xinclude --xinclude-base docs --xpath '//chapter/title/text()' docs/book.xml
# "Intro"
```

Because XInclude can otherwise become an SSRF or file-read vector, `stury` sandboxes expansion strictly:

- Every `href` is resolved inside the base directory, checking both lexical `..` segments and canonicalized symlinks (including dangling symlinks). Paths escaping the base directory fail with exit code `5` and never trigger `<xi:fallback>`.
- URI schemes (`http://`, `https://`, `file://`, and so on), UNC paths, NUL bytes, and `xpointer` attributes are rejected.
- Circular include chains are detected and rejected.
- Only regular UTF-8 files are read, with hard caps of nesting depth `32`, `256` total includes, and `16 MiB` combined live/output bytes (or `--max-memory` if lower).
- `--xinclude` works on query, `fmt`, and `validate`/`check`, and is disallowed on `edit`, `patch`, `diff`, `merge`, `inspect`, `config`, `serve`, and `mcp`.

## Querying and converting Markdown

`stury` parses CommonMark and GitHub-Flavored Markdown (`.md`, `.markdown`) into the same ordered markup tree model used for HTML and XML, preserving raw YAML/TOML frontmatter (`<frontmatter lang="...">`), headings, links, code fences, and tables:

```sh
# Query Markdown headings and links with CSS selectors or XPath 1.0
stury --css 'h2 text{}' README.md
stury --css 'a attr{href}' docs/guide.md
stury --xpath '//h1/text()' README.md

# Convert Markdown <-> HTML
stury fmt --to html README.md -o README.html
stury fmt --to markdown page.html -o page.md

# Inspect frontmatter and heading counts without re-rendering
stury inspect README.md

# Query Markdown as relational tables via --md-view (sections, tables, code, links)
stury --md-view sections --sql 'SELECT level, heading, frontmatter FROM _' docs/guide.md
stury --md-view tables --sheet 0 --sql 'SELECT * FROM _' README.md
stury --md-view code --jq 'select(.lang == "rust") | .body' README.md
stury fmt --md-view links --to csv docs/guide.md
```

When `--md-view` is omitted, `--css`, `--xpath`, `--jq`, `--sq`, and `fmt --to html|xml|markdown` read the markup tree while `--sql` defaults to `sections` (or `tables` when `--sheet` / `--all-sheets` is passed). When converting tabular data (`csv`, `parquet`, SQL results, or `--md-view`), `--to markdown` renders a GFM pipe table (respecting `--max-width`). When converting markup trees (`html`, `markdown`) without `--max-width` or `--md-view`, `--to markdown` emits full Markdown. The Markdown parser defaults to `max_nodes = 1M`.

## Lossless XML and HTML editing

When you need to update an XML or HTML element or attribute without reformatting untouched whitespace, comments, or sibling order, use `stury edit` instead of `fmt` or `rewrite`:

```sh
stury edit --sq 'set input.order.item[1] = "5"' playground/files/order.xml
```

```xml
<order id="42">
  <item sku="A1">3</item>
  <item sku="B2">5</item>
</order>
```

See [Lossless config, markup, and spreadsheet editing](./lossless-editing.md) for the full walkthrough of `stury edit`, `stury patch`, and attribute updates.

## See also

- [Lossless config, markup, and spreadsheet editing](./lossless-editing.md) for byte-preserving XML and HTML edits
- [Using stury if you know yq, jq, DuckDB, Miller, xmllint, htmlq, or taplo](./coming-from-other-tools.md) for side-by-side `xmllint` and `htmlq` comparisons
- [CLI reference](../cli.md) for all `--css`, `--xpath`, `rewrite`, `--xml-*`, and `--xinclude` flags
- [Lossless updates and semantic facts in `sq`](../sq/update-and-facts.md) for `.&attr` and `text()` reference
- [Validating configs and enforcing rules in CI](./ci-and-validation.md) for running XSD/DTD checks in CI pipelines
