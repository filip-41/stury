package xsd

import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
Xsd_QName :: struct {
	ns:    string,
	local: string,
}

@(private)
Xsd_QName_Ref :: struct {
	qn:   Xsd_QName,
	node: tape.Node_Index,
}

@(private)
Xsd_Facet_Kind :: enum u8 {
	Min_Inclusive,
	Max_Inclusive,
	Min_Exclusive,
	Max_Exclusive,
	Min_Length,
	Max_Length,
	Length,
	Pattern,
	Enumeration,
	Total_Digits,
	Fraction_Digits,
	White_Space,
}

@(private)
Xsd_Facet :: struct {
	value: string,
	node:  tape.Node_Index,
	kind:  Xsd_Facet_Kind,
}

@(private)
Xsd_Simple_Kind :: enum u8 {
	Restriction,
	List,
	Union,
}

@(private)
Xsd_Deriv_Flag :: enum u8 {
	Extension,
	Restriction,
	List,
	Union,
	Substitution,
}

@(private)
Xsd_Deriv_Flags :: bit_set[Xsd_Deriv_Flag; u8]

@(private)
Xsd_Simple_Type :: struct {
	name:         string,
	doc_text:     string,
	base:         Xsd_QName, // Restriction `base` or List `itemType` (`local != ""` when set)
	inline_base:  ^Xsd_Simple_Type,
	facets:       []Xsd_Facet,
	member_types: []Xsd_QName,
	inline_union: []^Xsd_Simple_Type,
	node:         tape.Node_Index,
	kind:         Xsd_Simple_Kind,
	final:        Xsd_Deriv_Flags,
	has_final:    bool,
}

@(private)
Xsd_Attr_Use :: enum u8 {
	Optional,
	Required,
	Prohibited,
}

@(private)
Xsd_Attr :: struct {
	name:        string,
	ref:         Xsd_QName,
	type_ref:    Xsd_QName,
	default_val: string,
	fixed_val:   string,
	doc_text:    string,
	inline_type: ^Xsd_Simple_Type,
	node:        tape.Node_Index,
	use:            Xsd_Attr_Use,
	has_default:    bool,
	has_fixed:      bool,
	has_form:       bool,
	form_qualified: bool,
	from_global:    bool,
}

@(private)
Xsd_Attr_Group :: struct {
	name:            string,
	attrs:           []Xsd_Attr,
	attr_group_refs: []Xsd_QName_Ref,
	any_attr_wc:     rules.Xml_Wildcard,
	node:            tape.Node_Index,
	any_attr:        bool,
}

@(private)
Xsd_Particle_Kind :: enum u8 {
	Element,
	Sequence,
	Choice,
	All,
	Group_Ref,
	Any,
}

@(private)
Xsd_Particle :: struct {
	group_ref: Xsd_QName,
	children:  []Xsd_Particle,
	elem:      ^Xsd_Element,
	wildcard:  rules.Xml_Wildcard,
	min_occ:   u64,
	max_occ:   u64,
	node:      tape.Node_Index,
	kind:      Xsd_Particle_Kind,
}

@(private)
Xsd_Derivation :: enum u8 {
	None,
	Complex_Extension,
	Complex_Restriction,
	Simple_Extension,
	Simple_Restriction,
}

@(private)
Xsd_Complex_Type :: struct {
	name:               string,
	doc_text:           string,
	base:               Xsd_QName,
	facets:             []Xsd_Facet,
	attrs:              []Xsd_Attr,
	attr_group_refs:    []Xsd_QName_Ref,
	any_attr_wc:        rules.Xml_Wildcard,
	particle:           ^Xsd_Particle,
	inline_simple_base: ^Xsd_Simple_Type,
	node:               tape.Node_Index,
	derivation:         Xsd_Derivation,
	block:              Xsd_Deriv_Flags,
	final:              Xsd_Deriv_Flags,
	has_block:          bool,
	has_final:          bool,
	is_abstract:        bool,
	mixed:              bool,
	any_attr:           bool,
}

@(private)
Xsd_Element :: struct {
	name:           string,
	doc_text:       string,
	ref:            Xsd_QName,
	type_ref:       Xsd_QName,
	default_val:    string,
	fixed_val:      string,
	inline_complex: ^Xsd_Complex_Type,
	inline_simple:  ^Xsd_Simple_Type,
	min_occ:        u64,
	max_occ:        u64,
	node:           tape.Node_Index,
	block:          Xsd_Deriv_Flags,
	has_block:      bool,
	nillable:       bool,
	is_abstract:    bool,
	has_default:    bool,
	has_fixed:      bool,
}

@(private)
Xsd_Group :: struct {
	name:     string,
	particle: ^Xsd_Particle,
}

@(private)
Xsd_Schema :: struct {
	target_namespace:    string,
	attr_form_qualified: bool,
	block_default:       Xsd_Deriv_Flags,
	final_default:    Xsd_Deriv_Flags,
	elements:         [dynamic]^Xsd_Element,
	complex_types:    [dynamic]^Xsd_Complex_Type,
	simple_types:     [dynamic]^Xsd_Simple_Type,
	groups:           [dynamic]^Xsd_Group,
	attr_groups:      [dynamic]^Xsd_Attr_Group,
	global_attrs:     [dynamic]Xsd_Attr,
	elem_map:         map[string]int,
	complex_map:      map[string]int,
	simple_map:       map[string]int,
	group_map:        map[string]int,
	attr_group_map:   map[string]int,
	global_attr_map:  map[string]int,
}
