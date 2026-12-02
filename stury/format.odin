package stury

import "stury:engine"

// Format specification union, lookup, detection, route planning/explain, and cross-format conversion over the engine registry.

Spec :: engine.Spec
Format_Error :: engine.Format_Error
Diff_Error :: engine.Diff_Error
Compression_Kind :: engine.Compression_Kind

// Query routing and explain types.
Route_Kind :: engine.Route_Kind
Route_Why :: engine.Route_Why
Route_Whys :: engine.Route_Whys
Active_Hint :: engine.Active_Hint
Route_Options :: engine.Route_Options
Decision :: engine.Decision
Plan_Pin :: engine.Plan_Pin

// Format lookup, compression detection, and content sniffing.
format_by_name :: engine.format_by_name
format_of_path :: engine.format_of_path
detect_format :: engine.detect_format
detect_compression :: engine.detect_compression
strip_compression_suffix :: engine.strip_compression_suffix

// Route planning and human/JSON explain formatting.
decide :: engine.decide
explain :: engine.explain
explain_to :: engine.explain_to
explain_plan :: engine.explain_plan
route_kind_name :: engine.route_kind_name
route_why_text :: engine.route_why_text
plan_pin_of :: engine.plan_pin_of
explain_pin_json :: engine.explain_pin_json
parse_plan_pin_json :: engine.parse_plan_pin_json
compare_plan_pin :: engine.compare_plan_pin
destroy_plan_pin :: engine.destroy_plan_pin

// Cross-format conversion (buffer or streaming `io.Writer`).
format :: proc {
	engine.format,
	engine.format_to,
}
