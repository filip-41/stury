package render_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:render"

// Benchmark probe for `stury:render` covering plain-text aligned tables, GFM Markdown tables,
// wide sorted single-object tables, and multi-document batches over `bench/fixtures`.

DOCS_BATCH_MAX_BYTES :: 1 << 20

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
read_fixture :: proc(fixtures, rel: string) -> []u8 {
	path := fmt.tprintf("%s/%s", fixtures, rel)
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		probe_fail("render probe: cannot read %s: %v", path, err)
	}
	return data
}

@(private = "file")
read_ndjson_prefix :: proc(fixtures, rel: string, max_bytes: int) -> (buf: []u8, lines: [][]u8, used_bytes: int) {
	path := fmt.tprintf("%s/%s", fixtures, rel)
	f, oerr := os.open(path)
	if oerr != nil {
		probe_fail("render probe: cannot open %s: %v", path, oerr)
	}
	defer os.close(f)

	raw := make([]u8, max_bytes)
	n, rerr := os.read(f, raw)
	if rerr != nil && rerr != .EOF {
		delete(raw)
		probe_fail("render probe: cannot read %s: %v", path, rerr)
	}
	end := n
	if n == max_bytes {
		for end > 0 && raw[end - 1] != '\n' {
			end -= 1
		}
		if end == 0 {
			delete(raw)
			probe_fail("render probe: no whole line in first %d bytes of %s", max_bytes, path)
		}
	}
	text := string(raw[:end])
	out := make([dynamic][]u8)
	for line in strings.split_lines_iterator(&text) {
		if len(line) > 0 {
			append(&out, transmute([]u8)line)
		}
	}
	return raw, out[:], end
}

@(private = "file")
fnv1a :: proc "contextless" (b: []u8) -> u64 {
	h := u64(14695981039346656037)
	for c in b {
		h = (h ~ u64(c)) * 1099511628211
	}
	return h
}

Doc_Case :: struct {
	doc:  tape.Document,
	mode: render.Mode,
	opts: render.Options,
}

bench_doc :: proc(c: ^Doc_Case) -> u64 {
	out, err := render.write(&c.doc, c.mode, c.opts, context.allocator)
	if err != nil {
		probe_fail("render probe: write failed: %v", err)
	}
	defer delete(out)
	return u64(len(out)) * 31 + (u64(out[0]) * 17 + u64(out[len(out) / 2]) * 7 + u64(out[len(out) - 1]) if len(out) > 0 else 0) + 1
}

parity_doc :: proc(c: ^Doc_Case) -> string {
	out, err := render.write(&c.doc, c.mode, c.opts, context.allocator)
	if err != nil {
		probe_fail("render probe: parity write failed: %v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d hash=%016x", len(out), fnv1a(out))
}

Docs_Batch_Case :: struct {
	docs: []tape.Document,
	opts: render.Options,
}

bench_docs_batch :: proc(c: ^Docs_Batch_Case) -> u64 {
	out, err := render.write_docs(c.docs, .Table, c.opts, context.allocator)
	if err != nil {
		probe_fail("render probe: write_docs failed: %v", err)
	}
	defer delete(out)
	return u64(len(out)) * 31 + (u64(out[0]) * 17 + u64(out[len(out) / 2]) * 7 + u64(out[len(out) - 1]) if len(out) > 0 else 0) + 1
}

parity_docs_batch :: proc(c: ^Docs_Batch_Case) -> string {
	out, err := render.write_docs(c.docs, .Table, c.opts, context.allocator)
	if err != nil {
		probe_fail("render probe: parity write_docs failed: %v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d hash=%016x", len(out), fnv1a(out))
}

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	if bench.selected("table_logs", "markdown_logs") {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		doc, err := json.build(src, .Json)
		if err != nil {
			probe_fail("render probe: build logs.json failed: %v", err)
		}
		defer tape.destroy(&doc)
		logs_node, p := tape.member({&doc, nil}, tape.ROOT, "logs")
		if p != .Found {
			probe_fail("render probe: logs.json missing .logs")
		}

		tc := Doc_Case{doc = doc, mode = .Table, opts = {node = logs_node}}
		bench.run_with("table_logs", len(src), &tc, bench_doc, parity_doc)

		mc := Doc_Case{doc = doc, mode = .Markdown, opts = {node = logs_node}}
		bench.run_with("markdown_logs", len(src), &mc, bench_doc, parity_doc)
	}

	if bench.selected("table_wide_sorted") {
		src := read_fixture(fixtures, "wide.json")
		defer delete(src)
		doc, err := json.build(src, .Json)
		if err != nil {
			probe_fail("render probe: build wide.json failed: %v", err)
		}
		defer tape.destroy(&doc)
		wc := Doc_Case{doc = doc, mode = .Table, opts = {sort_keys = true}}
		bench.run_with("table_wide_sorted", len(src), &wc, bench_doc, parity_doc)
	}

	if bench.selected("table_docs_batch") {
		raw, lines, used := read_ndjson_prefix(fixtures, "logs.ndjson", DOCS_BATCH_MAX_BYTES)
		defer {
			delete(lines)
			delete(raw)
		}
		docs := make([]tape.Document, len(lines))
		defer {
			for &d in docs {
				tape.destroy(&d)
			}
			delete(docs)
		}
		for line, i in lines {
			d, err := json.build(line, .Json)
			if err != nil {
				probe_fail("render probe: build logs.ndjson[%d] failed: %v", i, err)
			}
			docs[i] = d
		}
		bc := Docs_Batch_Case{docs = docs}
		bench.run_with("table_docs_batch", used, &bc, bench_docs_batch, parity_docs_batch)
	}
}
