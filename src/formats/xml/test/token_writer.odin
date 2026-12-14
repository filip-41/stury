package xml_tests

import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/xml"

// The token writer: the tokens of an object of one member are the text `write` gives of its document.

@(private = "file")
Step :: struct {
	kind: xml.Token_Kind,
	text: string,
}

// Takes each of `steps`, which must be taken.
@(private = "file")
take :: proc(t: ^testing.T, w: ^xml.Writer, steps: []Step) {
	for s in steps {
		testing.expectf(t, xml.token(w, s.kind, s.text) == nil, "%v", s)
	}
}

@(test)
tokens_write_and_refuse_sequences :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		opts:       xml.Write_Options,
		steps:      []Step,
		want:       string,
		want_err:   xml.Write_Error,
		want_nodes: int,
	}
	for c in ([?]Case{
		// Basic element + array + indent=2.
		{
			opts = {indent = 2},
			steps = {{.Object, ""}, {.Key, "r"}, {.Object, ""}, {.Key, "a"}, {.Number, "1"}, {.Key, "b"}, {.Array, ""}, {.String, "x&y"}, {.String, "z"}, {.Close, ""}, {.Close, ""}, {.Close, ""}},
			want = "<r>\n  <a>1</a>\n  <b>x&amp;y</b>\n  <b>z</b>\n</r>\n",
		},
		// Mixed `#text` content under `indent = 2` does not insert whitespace around `#text` children.
		{
			opts = {indent = 2},
			steps = {{.Object, ""}, {.Key, "r"}, {.Object, ""}, {.Key, "#text"}, {.String, "hi"}, {.Key, "b"}, {.String, "x"}, {.Close, ""}, {.Close, ""}},
			want = "<r>hi<b>x</b></r>\n",
		},
		// Repeated names write each element as its own member.
		{
			steps = {{.Object, ""}, {.Key, "r"}, {.Object, ""}, {.Key, "a"}, {.Number, "1"}, {.Key, "a"}, {.Number, "2"}, {.Close, ""}, {.Close, ""}},
			want = "<r><a>1</a><a>2</a></r>",
			want_nodes = 7,
		},
		// Invalid element name is refused.
		{
			steps = {{.Object, ""}, {.Key, "123 bad>name"}, {.String, "v"}, {.Close, ""}},
			want_err = xml.Refused{1, .No_Spelling},
		},
		// Unfinished sequence is refused.
		{
			steps = {{.Object, ""}},
			want_err = xml.Refused{1, .Malformed},
		},
		// Empty array under a name stands for no element, refused at its node.
		{
			steps = {{.Object, ""}, {.Key, "r"}, {.Object, ""}, {.Key, "a"}, {.Array, ""}, {.Close, ""}, {.Close, ""}, {.Close, ""}},
			want_err = xml.Refused{4, .No_Spelling},
		},
	}) {
		w: xml.Writer
		testing.expect(t, xml.writer_start(&w, .Xml, c.opts) == nil)
		take(t, &w, c.steps)
		text, err := xml.writer_end(&w)
		defer delete(text)
		if c.want_err != nil {
			testing.expect_value(t, err, c.want_err)
		} else {
			testing.expectf(t, err == nil && string(text) == c.want, "%v\n%s", err, text)
			if c.want_nodes > 0 {
				doc, berr := xml.build(text)
				defer xml.destroy(&doc)
				testing.expectf(t, berr == nil && len(doc.nodes) == c.want_nodes, "%v %d", berr, len(doc.nodes))
			}
		}
	}
}

@(test)
writer_start_refuses_options :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?]struct {
		opts: xml.Write_Options,
		want: string,
	}{{{format = tape.Dsv_Options{}}, "format"}, {{framing = .Lines}, "options"}, {{sort_keys = true}, "options"}, {{grow_header = true}, "header"}, {{header = {"a"}}, "header"}, {{node = 1}, "node"}}
	for c in cases {
		w: xml.Writer
		err := xml.writer_start(&w, .Xml, c.opts)
		testing.expectf(t, err == xml.Write_Error(xml.Bad_Option{c.want}), "%v: %v", c.want, err)
	}
	w: xml.Writer
	testing.expect_value(t, xml.writer_start(&w, xml.Spec(1)), xml.Write_Error(xml.Bad_Option{"spec"}))
	// A typed write starts no node of its value either.
	Value :: struct {
		r: int,
	}
	value := Value{1}
	_, merr := xml.marshal(&value, .Xml, {node = 1})
	testing.expect_value(t, merr, xml.Write_Error(xml.Bad_Option{"node"}))
}

@(test)
tokens_write_into_a_sink :: proc(t: ^testing.T) {
	testkit.deadline(t)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	w: xml.Writer
	testing.expect(t, xml.writer_start(&w, .Xml, {}, strings.to_writer(&b)) == nil)
	take(t, &w, {{.Object, ""}, {.Key, "r"}, {.String, "v"}, {.Close, ""}})
	text, err := xml.writer_end(&w)
	testing.expectf(t, err == nil && text == nil && strings.to_string(b) == "<r>v</r>", "%v %q", err, strings.to_string(b))
}

@(test)
a_dropped_writer_frees_its_tokens :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: xml.Writer
	testing.expect(t, xml.writer_start(&w) == nil)
	take(t, &w, {{.Object, ""}, {.Key, "r"}, {.Object, ""}, {.Key, "a"}, {.String, "v"}})
	xml.writer_drop(&w)
}

// A refusal of a token or of an unfinished text counts closes, and one of `write` names a node, which does not.
@(test)
refusal_indexes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	prefix := []Step{{.Object, ""}, {.Key, "r"}, {.Object, ""}, {.Key, "a"}, {.Object, ""}, {.Close, ""}}
	w: xml.Writer
	testing.expect(t, xml.writer_start(&w) == nil)
	take(t, &w, prefix)
	testing.expect_value(t, xml.token(&w, .Key, "\xff"), xml.Write_Error(xml.Refused{6, .No_Spelling}))
	_, err := xml.writer_end(&w)
	testing.expect_value(t, err, xml.Write_Error(xml.Refused{6, .Malformed}))

	testing.expect(t, xml.writer_start(&w) == nil)
	take(t, &w, prefix)
	take(t, &w, {{.Key, "1bad"}, {.Null, ""}, {.Close, ""}, {.Close, ""}})
	_, err = xml.writer_end(&w)
	testing.expect_value(t, err, xml.Write_Error(xml.Refused{5, .No_Spelling}))
}
