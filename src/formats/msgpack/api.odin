package msgpack

import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Re-exports of `tape` types and readers so MessagePack callers import `stury:msgpack` alone.

Kind :: tape.Kind
ROOT :: tape.ROOT
NO_NODE :: tape.NO_NODE

Facts :: tape.Facts
facts_of :: tape.facts_of
fact_number :: tape.fact_number
Date_Kind :: tape.Date_Kind
date_kind :: tape.date_kind

Pieces :: tape.Pieces

Step :: tape.Step
Name :: tape.Name
Index :: tape.Index
Slice :: tape.Slice
Grain :: tape.Grain
demand_of :: tape.demand_of

Error :: tape.Error
Fault :: tape.Fault
Bad_Option :: tape.Bad_Option
Span_Answer :: tape.Span_Answer
Presence :: tape.Presence
Record :: tape.Record

// Writes a human-readable message for `err` using byte offsets (as MessagePack has no line numbers).
error_message :: proc "contextless" (buf: []u8, err: Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.Msgpack))
}

Reader :: tape.Reader
answer :: tape.answer
query :: build.query
member :: tape.member
element :: tape.element
length :: tape.length
children :: tape.children
next_child :: tape.next_child
answer_node :: tape.answer_node
node_text :: tape.node_text
node_number :: tape.node_number
span_bytes :: tape.span_bytes
Number :: spell.Number
Number_Kind :: spell.Number_Kind
number_form :: tape.number_form
destroy :: tape.destroy
