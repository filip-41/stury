// Helpers the XML tests share: refusal formatting, built documents, reader, and a log of a walk's tokens.
package xml_tests

import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:testkit"

// The fault `validate` returns for `text`, as `code@at`, or "" for a text it accepts.
refusal :: proc(text: string, opts := xml.Options{}) -> string {
	return testkit.refusal_of(xml.reads(.Xml), xml.as(.Xml), text, opts)
}

Refusal_Case :: struct {
	text:  string,
	fault: string,
}

expect_refusals :: proc(t: ^testing.T, cases: []Refusal_Case, opts := xml.Options{}, loc := #caller_location) {
	for c in cases {
		testing.expect_value(t, refusal(c.text, opts), c.fault, loc = loc)
	}
}

// The document of `text`, in the temporary allocator.
built :: proc(t: ^testing.T, text: string, opts := xml.Options{}, loc := #caller_location) -> (doc: tape.Document, ok: bool) {
	return testkit.built_temp(t, xml.reads(.Xml), xml.as(.Xml), text, opts, loc)
}

// The reader over `doc`, which holds no index.
reader :: proc(doc: ^tape.Document) -> tape.Reader {
	return {doc = doc}
}

// The tokens of the walk of `text` as `testkit.Token_Log` writes them, where the walk ended and its error, in the
// temporary allocator.
tokens_of :: proc(text: string, opts := xml.Options{}, skip := "", stop := 0) -> (tokens: string, hi: u64, err: tape.Error) {
	r := testkit.token_log_make(text, .Markup, skip, stop)
	regs: hook.Regs
	hi, err, _ = xml.walk(r.text, .Xml, opts, &r, &regs, testkit.log_token, context.temp_allocator)
	return strings.trim_space(strings.to_string(r.out)), hi, err
}
