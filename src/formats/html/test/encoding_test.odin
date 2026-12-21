// Runs the html5lib encoding sniffing suite (82 cases) and encoding fault checks.
package html_tests

import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:formats/html"
import "stury:lib/base/encoding"
import "stury:testkit"

when ODIN_TEST || #config(STURY_HTML_INTERNALS, false) {
	@(private = "file")
	ENCODING_CASES := #load_directory("conformance/html5lib/encoding")

	@(test)
	encoding_sniff :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)
		cases := 0
		for f in ENCODING_CASES {
			text := string(f.data)
			for chunk in strings.split(text, "#data\n", context.temp_allocator)[1:] {
				data, _, want := strings.partition(chunk, "\n#encoding\n")
				want = strings.trim_space(want)
				src := transmute([]u8)data
				name, found := html.internal_sniff(src)
				if !found {
					tree, fault := html.internal_build(src, allocator = context.temp_allocator)
					if bad, faulted := fault.(tape.Fault); faulted {
						testing.expectf(t, bad.kind == .Bad_Char && html.Detail(bad.detail) == .Encoding, "%s %q: %v", f.name, data, fault)
						name, found = html.internal_label(src, bad.at)
					} else if fault == nil {
						name, found = html.internal_tree_encoding(&tree)
						html.internal_tree_destroy(&tree)
					} else {
						testing.expectf(t, false, "%s %q: %v", f.name, data, fault)
					}
				}
				if !found {
					name = "windows-1252"
				}
				testing.expectf(t, strings.equal_fold(name, want), "%s %q: got %s, want %s", f.name, data, name, want)
				cases += 1
			}
		}
		testing.expect_value(t, cases, 82)
	}

	@(test)
	encoding_faults :: proc(t: ^testing.T) {
		testkit.deadline(t)
		Case :: struct {
			src:    string,
			faults: bool,
			at:     u64,
		}
		cases := [?]Case {
			{"<meta charset=\"iso-8859-2\"><p>\xe9", true, 15},
			{"<meta http-equiv=content-type content='text/html; charset=shift_jis'>\xe9", true, 58},
			{"<meta charset=\"iso-8859-2\"><p>plain", false, 0},
			{"<meta charset=\"iso-2022-jp\"><p>\x1b$B", true, 15},
			{"<meta charset=\"iso-2022-jp\"><p>plain", false, 0},
			{"<meta charset=\"replacement\"><p>plain", true, 15},
			{"<meta charset=\"hz-gb-2312\"><p>plain", true, 15},
			{"<meta charset=\"utf-16le\"><p>\xc3\xa9", false, 0},
			{"<meta charset=\"x-user-defined\"><p>\xe9", true, 15},
			{"<meta charset=\"no-such-label\"><p>\xe9", false, 0},
			{"\xfe\xff\x00<", true, 0},
			{"\xff\xfe<\x00", true, 0},
		}
		for c in cases {
			tree, err := html.internal_build(transmute([]u8)c.src)
			f, faulted := err.(tape.Fault)
			if c.faults {
				testing.expectf(t, faulted && f.kind == .Bad_Char && f.at == c.at && html.Detail(f.detail) == .Encoding, "%q: %v", c.src, err)
			} else {
				testing.expectf(t, err == nil, "%q: %v", c.src, err)
				html.internal_tree_destroy(&tree)
			}
		}
		tree, err := html.internal_build(transmute([]u8)string("\xef\xbb\xbfx"))
		defer html.internal_tree_destroy(&tree)
		testing.expect(t, err == nil)
		body := html.internal_node(&tree, html.internal_node(&tree, html.internal_node(&tree, 1).first).last)^
		testing.expect_value(t, html.internal_decoded(&tree, tree.pieces[html.internal_node(&tree, body.first).a].span), "x")
	}

	@(test)
	transcoded_windows1252_and_latin1_meta_encodings_accepted :: proc(t: ^testing.T) {
		testkit.deadline(t)

		// Valid UTF-8 (e.g. transcoded via `--encoding windows-1252` or `--encoding latin1`) declaring
		// `windows-1252` or `ISO-8859-1` must succeed cleanly, both in prescan (<1024 B) and late meta (>1024 B).
		for src in ([]string{
			`<meta charset="windows-1252"><p>café €</p>`,
			`<meta charset="ISO-8859-1"><p>café</p>`,
			`<meta http-equiv="Content-Type" content="text/html; charset=windows-1252"><p>naïve</p>`,
		}) {
			doc, err := html.build(transmute([]u8)src)
			defer tape.destroy(&doc)
			testing.expectf(t, err == nil, "%q -> %v", src, err)
		}

		// Late `<meta charset="windows-1252">` past 1024 bytes with UTF-8 content.
		pad := strings.repeat(" ", 1100, context.temp_allocator)
		late := strings.concatenate({"<html><head><!--", pad, "--><meta charset=\"windows-1252\"></head><body><p>café</p></body></html>"}, context.temp_allocator)
		ldoc, lerr := html.build(transmute([]u8)late)
		defer tape.destroy(&ldoc)
		testing.expect_value(t, lerr, nil)

		// Raw untranscoded single-byte Windows-1252 without transcoding still faults with `.Encoding`.
		raw_bad := "<meta charset=\"windows-1252\"><p>caf\xe9</p>"
		_, berr := html.build(transmute([]u8)raw_bad)
		testing.expect_value(t, testkit.code_of(berr), "encoding")

		// End-to-end detect + transcode -> HTML build on raw Windows-1252 bytes.
		raw_win := "<meta charset=\"windows-1252\"><p>caf\xe9 \x80</p>"
		enc, ok := html.declared_encoding(transmute([]u8)raw_win)
		testing.expect(t, ok && enc == .Windows_1252)
		u8_src, _, owned, _, terr := encoding.transcode_to_utf8(transmute([]u8)raw_win, enc)
		defer if owned { delete(u8_src) }
		testing.expect_value(t, terr.kind, encoding.Error_Kind.None)
		doc, herr := html.build(u8_src)
		defer tape.destroy(&doc)
		testing.expect_value(t, herr, nil)
		s, _ := testkit.text_at(&doc, "html", "body", "p")
		testing.expect_value(t, s, "café €")

		// Piece-streaming validation and build accept a valid UTF-8 rune split across chunks (>1024B) under `<meta charset=windows-1252>`.
		split_src := strings.concatenate({"<!DOCTYPE html><meta charset=\"windows-1252\"><p>", pad, "café</p>"}, context.temp_allocator)
		cut := strings.index(split_src, "\xc3\xa9") + 1 // split right between 0xC3 and 0xA9
		{
			p := tape.Pieces{}
			defer tape.destroy(&p)
			verr := html.validate(transmute([]u8)split_src[:cut], .Html, {pieces = &p})
			testing.expect_value(t, verr, nil)
			testing.expect(t, p.more && p.keep > 0)
			p.from = p.keep
			p.last = true
			verr = html.validate(transmute([]u8)split_src[p.from:], .Html, {pieces = &p})
			testing.expect_value(t, verr, nil)
		}
		{
			p := tape.Pieces{}
			defer tape.destroy(&p)
			_, berr1 := html.build(transmute([]u8)split_src[:cut], .Html, {pieces = &p})
			testing.expect_value(t, berr1, nil)
			p.last = true
			pdoc, berr2 := html.build(transmute([]u8)split_src, .Html, {pieces = &p})
			defer tape.destroy(&pdoc)
			testing.expect_value(t, berr2, nil)
			ps, _ := testkit.text_at(&pdoc, "html", "body", "p")
			testing.expect(t, strings.has_suffix(ps, "café"))
		}
		// Late `<meta charset=windows-1252>` past byte 1024 also stitches a split UTF-8 rune cleanly across chunks.
		late_split := strings.concatenate({"<!DOCTYPE html><html><head><!--", pad, "--><meta charset=\"windows-1252\"></head><body><p>café</p></body></html>"}, context.temp_allocator)
		lcut := strings.index(late_split, "\xc3\xa9") + 1
		{
			p := tape.Pieces{}
			defer tape.destroy(&p)
			verr := html.validate(transmute([]u8)late_split[:lcut], .Html, {pieces = &p})
			testing.expect_value(t, verr, nil)
			p.from = p.keep
			p.last = true
			verr = html.validate(transmute([]u8)late_split[p.from:], .Html, {pieces = &p})
			testing.expect_value(t, verr, nil)
		}
	}
} else {
	_ :: strings
	_ :: testing
	_ :: tape
	_ :: html
	_ :: encoding
	_ :: testkit
}
