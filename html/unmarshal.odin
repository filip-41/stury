package html

import "base:runtime"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Typed HTML5 unmarshaling (`unmarshal` / `unmarshal_fragment`) backed by `markup.unmarshal_doc`.

Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
Typed_Refusal :: typed.Typed_Refusal

@(require_results)
unmarshal :: proc(src: []u8, target: ^$T, spec := Spec.Html, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_into(src, target, T, spec, {}, read, opts, allocator)
}

@(require_results)
unmarshal_fragment :: proc(src: []u8, target: ^$T, fopts := Fragment_Options{}, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_into(src, target, T, .Fragment, fopts, read, opts, allocator)
}

@(private = "file")
Html_Build_Ctx :: struct {
	spec:  Spec,
	fopts: Fragment_Options,
}

@(private = "file")
html_build_doc :: proc(src: []u8, opts: tape.Options, scratch: runtime.Allocator, ctx: rawptr) -> (tape.Document, tape.Error) {
	bc := (^Html_Build_Ctx)(ctx)
	if bc.spec == .Fragment && (bc.fopts.context_name != "" || bc.fopts.scripting || bc.fopts.context_namespace != .Html) {
		return build_as_inner(src, bc.spec, opts, bc.fopts, scratch)
	}
	return build(src, bc.spec, opts, scratch)
}

@(private = "file")
unmarshal_into :: proc(src: []u8, target: rawptr, T: typeid, spec: Spec, fopts: Fragment_Options, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> tape.Error {
	if spec > max(Spec) { return tape.Bad_Option{"spec"} }
	bc := Html_Build_Ctx{spec = spec, fopts = fopts}
	cfg := markup.Unmarshal_Config{tag = TAG, rules = &RULES, table_key = table_key_text}
	return markup.unmarshal_doc(src, target, T, &FORMATS[spec], read, opts, cfg, html_build_doc, &bc, caller)
}
