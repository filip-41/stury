package cbor

import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// The names a CBOR user calls beside the reads, so that a program reading CBOR imports this package alone. The rest of
// `lib/core/tape` serves walks and hooks.

// A document and the place of a node in it.
Node_Index :: tape.Node_Index
Kind :: tape.Kind
ROOT :: tape.ROOT

// The number of a tag fact on a node.
fact_number :: tape.fact_number

// Paths and the demand of a scan.
Step :: tape.Step
Name :: tape.Name
Index :: tape.Index
demand_of :: tape.demand_of

// What a read gives back.
Error :: tape.Error
Fault :: tape.Fault
Bad_Option :: tape.Bad_Option
Presence :: tape.Presence

// Writes the message of `err`, an error of a read of `src`, into `buf` and returns it. A fault of a CBOR text is placed
// by its byte offset, as the text has no lines.
error_message :: proc "contextless" (buf: []u8, err: Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.Cbor))
}

// The readers over a document, or over the text a `find` answer or a record's key was read in.
Reader :: tape.Reader
answer :: tape.answer
query :: build.query
member :: tape.member
length :: tape.length
children :: tape.children
next_child :: tape.next_child
answer_node :: tape.answer_node
node_text :: tape.node_text
node_number :: tape.node_number
text_room :: tape.text_room
Number :: spell.Number
Number_Kind :: spell.Number_Kind
number_exact :: tape.number_exact
destroy :: tape.destroy
