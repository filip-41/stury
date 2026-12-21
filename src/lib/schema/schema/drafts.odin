// JSON Schema drafts (Draft 4, 6, 7, 2019-09, 2020-12), vocabularies, and keyword tables.
package schema

import "core:strings"
import "stury:lib/schema/rules"

// The drafts the reader takes, oldest first. A schema is read into one form whatever its draft: `definitions` is
// `$defs`, a tuple `items` is `prefixItems`, `additionalItems` is `items`, `dependencies` is `dependentRequired` and
// `dependentSchemas`, draft-04's boolean `exclusiveMinimum` makes `minimum` exclusive, `id` is `$id`, a plain-name
// fragment `$id` is an `$anchor`, and 2019-09's `$recursiveAnchor` and `$recursiveRef` are a dynamic anchor and
// reference. The table `KEYWORDS` says which keyword each draft has.
Draft :: enum u8 {
	D04,
	D06,
	D07,
	D2019_09,
	D2020_12,
}

// The vocabularies whose keywords a dialect has. A draft before 2019-09 has them all.
@(private = "file")
Vocab :: enum u8 {
	Core,
	Applicator,
	Unevaluated,
	Validation,
	Format,
	// The meta-data vocabulary and the annotations a description keeps: `readOnly`, `writeOnly`, `description`, `title`,
	// `default`, `examples`, `deprecated`, the content keywords (a vocabulary of their own in the standard) and `xml`.
	Meta,
	// The format-assertion vocabulary, which makes `format` assert.
	Format_Assert,
}

@(private)
Vocabs :: bit_set[Vocab; u8]

@(private)
ALL_VOCABS :: Vocabs{.Core, .Applicator, .Unevaluated, .Validation, .Format, .Meta}

@(private)
Vocabulary :: struct {
	name: string,
	set:  Vocabs,
}

@(private)
VOCAB_URI_2019 :: "https://json-schema.org/draft/2019-09/vocab/"
@(private)
VOCAB_URI_2020 :: "https://json-schema.org/draft/2020-12/vocab/"

// The standard vocabularies, under the URI prefix of their draft. Meta-data has only the keywords the reader keeps, and
// content none. In 2019-09 the applicator vocabulary holds the unevaluated keywords.
@(private = "file", rodata)
VOCABS_2019 := [?]Vocabulary {
	{"core", {.Core}},
	{"applicator", {.Applicator, .Unevaluated}},
	{"validation", {.Validation}},
	{"format", {.Format}},
	{"meta-data", {.Meta}},
	{"content", {}},
}

@(private = "file", rodata)
VOCABS_2020 := [?]Vocabulary {
	{"core", {.Core}},
	{"applicator", {.Applicator}},
	{"unevaluated", {.Unevaluated}},
	{"validation", {.Validation}},
	{"format-annotation", {.Format}},
	{"format-assertion", {.Format, .Format_Assert}},
	{"meta-data", {.Meta}},
	{"content", {}},
}

// The vocabularies the standard vocabulary URI `uri` gives, and whether it is one.
@(private)
vocabulary_of :: proc(uri: string) -> (set: Vocabs, known: bool) {
	if strings.has_prefix(uri, VOCAB_URI_2019) {
		for v in VOCABS_2019 { if v.name == uri[len(VOCAB_URI_2019):] { return v.set, true } }
	} else if strings.has_prefix(uri, VOCAB_URI_2020) {
		for v in VOCABS_2020 { if v.name == uri[len(VOCAB_URI_2020):] { return v.set, true } }
	}
	return
}

// The first draft that defines each format. A `format` newer than the draft it is read in is foreign and only annotates.
@(private, rodata)
FORMAT_DRAFTS := [rules.String_Format]Draft {
	.None                  = .D04, // an unknown format is never foreign
	.Date_Time             = .D04,
	.Date                  = .D07,
	.Time                  = .D07,
	.Duration              = .D2019_09,
	.Email                 = .D04,
	.Idn_Email             = .D07,
	.Hostname              = .D04,
	.Idn_Hostname          = .D07,
	.Ipv4                  = .D04,
	.Ipv6                  = .D04,
	.Uri                   = .D04,
	.Uri_Reference         = .D06,
	.Iri                   = .D07,
	.Iri_Reference         = .D07,
	.Uri_Template          = .D06,
	.Uuid                  = .D2019_09,
	.Json_Pointer          = .D06,
	.Relative_Json_Pointer = .D07,
	.Regex                 = .D07,
	.Local_Time            = .D2020_12, // stury extension (not in standard JSON Schema)
	.Local_Date_Time       = .D2020_12, // stury extension (not in standard JSON Schema)
}

// The keywords of every draft, each spelled once. `.None` is a name no draft knows.
@(private)
Keyword :: enum u8 {
	None,
	Schema,
	Id,
	Id_Draft_4,
	Ref,
	Anchor,
	Dynamic_Ref,
	Dynamic_Anchor,
	Recursive_Ref,
	Recursive_Anchor,
	Vocabulary,
	Comment,
	Defs,
	Definitions,
	Prefix_Items,
	Items,
	Additional_Items,
	Contains,
	Additional_Properties,
	Properties,
	Pattern_Properties,
	Dependent_Schemas,
	Dependent_Required,
	Dependencies,
	Property_Names,
	If,
	Then,
	Else,
	All_Of,
	Any_Of,
	One_Of,
	Not,
	Unevaluated_Items,
	Unevaluated_Properties,
	Type,
	Const,
	Enum,
	Multiple_Of,
	Maximum,
	Exclusive_Maximum,
	Minimum,
	Exclusive_Minimum,
	Max_Length,
	Min_Length,
	Pattern,
	Max_Items,
	Min_Items,
	Unique_Items,
	Max_Contains,
	Min_Contains,
	Max_Properties,
	Min_Properties,
	Required,
	Format,
	Read_Only,
	Write_Only,
	Description,
	Xml,
	Title,
	Default,
	Examples,
	Deprecated,
	Content_Encoding,
	Content_Media_Type,
	Content_Schema,
}


// A keyword of the drafts from `first` to `last`, and the vocabulary it belongs to. A keyword in a draft that has no
// row for it is an unknown keyword, which is an annotation.
@(private = "file")
Row :: struct {
	name:        string,
	vocab:       Vocab,
	first, last: Draft,
}

@(private, rodata)
KEYWORDS := [Keyword]Row {
	.None = {},
	.Schema = {"$schema", .Core, .D04, .D2020_12},
	.Id = {"$id", .Core, .D06, .D2020_12},
	.Id_Draft_4 = {"id", .Core, .D04, .D04},
	.Ref = {"$ref", .Core, .D04, .D2020_12},
	.Anchor = {"$anchor", .Core, .D2019_09, .D2020_12},
	.Dynamic_Ref = {"$dynamicRef", .Core, .D2020_12, .D2020_12},
	.Dynamic_Anchor = {"$dynamicAnchor", .Core, .D2020_12, .D2020_12},
	.Recursive_Ref = {"$recursiveRef", .Core, .D2019_09, .D2019_09},
	.Recursive_Anchor = {"$recursiveAnchor", .Core, .D2019_09, .D2019_09},
	.Vocabulary = {"$vocabulary", .Core, .D2019_09, .D2020_12},
	.Comment = {"$comment", .Core, .D07, .D2020_12},
	.Defs = {"$defs", .Core, .D2019_09, .D2020_12},
	.Definitions = {"definitions", .Core, .D04, .D07},
	.Prefix_Items = {"prefixItems", .Applicator, .D2020_12, .D2020_12},
	.Items = {"items", .Applicator, .D04, .D2020_12},
	.Additional_Items = {"additionalItems", .Applicator, .D04, .D2019_09},
	.Contains = {"contains", .Applicator, .D06, .D2020_12},
	.Additional_Properties = {"additionalProperties", .Applicator, .D04, .D2020_12},
	.Properties = {"properties", .Applicator, .D04, .D2020_12},
	.Pattern_Properties = {"patternProperties", .Applicator, .D04, .D2020_12},
	.Dependent_Schemas = {"dependentSchemas", .Applicator, .D2019_09, .D2020_12},
	.Dependent_Required = {"dependentRequired", .Validation, .D2019_09, .D2020_12},
	.Dependencies = {"dependencies", .Applicator, .D04, .D07},
	.Property_Names = {"propertyNames", .Applicator, .D06, .D2020_12},
	.If = {"if", .Applicator, .D07, .D2020_12},
	.Then = {"then", .Applicator, .D07, .D2020_12},
	.Else = {"else", .Applicator, .D07, .D2020_12},
	.All_Of = {"allOf", .Applicator, .D04, .D2020_12},
	.Any_Of = {"anyOf", .Applicator, .D04, .D2020_12},
	.One_Of = {"oneOf", .Applicator, .D04, .D2020_12},
	.Not = {"not", .Applicator, .D04, .D2020_12},
	.Unevaluated_Items = {"unevaluatedItems", .Unevaluated, .D2019_09, .D2020_12},
	.Unevaluated_Properties = {"unevaluatedProperties", .Unevaluated, .D2019_09, .D2020_12},
	.Type = {"type", .Validation, .D04, .D2020_12},
	.Const = {"const", .Validation, .D06, .D2020_12},
	.Enum = {"enum", .Validation, .D04, .D2020_12},
	.Multiple_Of = {"multipleOf", .Validation, .D04, .D2020_12},
	.Maximum = {"maximum", .Validation, .D04, .D2020_12},
	.Exclusive_Maximum = {"exclusiveMaximum", .Validation, .D04, .D2020_12},
	.Minimum = {"minimum", .Validation, .D04, .D2020_12},
	.Exclusive_Minimum = {"exclusiveMinimum", .Validation, .D04, .D2020_12},
	.Max_Length = {"maxLength", .Validation, .D04, .D2020_12},
	.Min_Length = {"minLength", .Validation, .D04, .D2020_12},
	.Pattern = {"pattern", .Validation, .D04, .D2020_12},
	.Max_Items = {"maxItems", .Validation, .D04, .D2020_12},
	.Min_Items = {"minItems", .Validation, .D04, .D2020_12},
	.Unique_Items = {"uniqueItems", .Validation, .D04, .D2020_12},
	.Max_Contains = {"maxContains", .Validation, .D2019_09, .D2020_12},
	.Min_Contains = {"minContains", .Validation, .D2019_09, .D2020_12},
	.Max_Properties = {"maxProperties", .Validation, .D04, .D2020_12},
	.Min_Properties = {"minProperties", .Validation, .D04, .D2020_12},
	.Required = {"required", .Validation, .D04, .D2020_12},
	.Format = {"format", .Format, .D04, .D2020_12},
	.Read_Only = {"readOnly", .Meta, .D07, .D2020_12},
	.Write_Only = {"writeOnly", .Meta, .D07, .D2020_12},
	.Description = {"description", .Meta, .D04, .D2020_12},
	.Xml = {"xml", .Meta, .D04, .D2020_12},
	.Title = {"title", .Meta, .D04, .D2020_12},
	.Default = {"default", .Meta, .D04, .D2020_12},
	.Examples = {"examples", .Meta, .D06, .D2020_12},
	.Deprecated = {"deprecated", .Meta, .D2019_09, .D2020_12},
	.Content_Encoding = {"contentEncoding", .Meta, .D07, .D2020_12},
	.Content_Media_Type = {"contentMediaType", .Meta, .D07, .D2020_12},
	.Content_Schema = {"contentSchema", .Meta, .D2019_09, .D2020_12},
}

// Open-addressed table of keywords hashed by the length, first, last and middle bytes.
@(private = "file", rodata)
KEYWORD_SLOTS := [128]Keyword {
	0 = .Unevaluated_Properties,
	1 = .Contains,
	2 = .Write_Only,
	3 = .Const,
	8 = .Required,
	9 = .Recursive_Ref,
	10 = .Definitions,
	11 = .Else,
	12 = .Items,
	13 = .Type,
	19 = .Anchor,
	20 = .Multiple_Of,
	21 = .Unevaluated_Items,
	22 = .Deprecated,
	23 = .Properties,
	28 = .Dynamic_Anchor,
	30 = .Recursive_Anchor,
	32 = .Pattern_Properties,
	35 = .Pattern,
	40 = .Vocabulary,
	42 = .Title,
	43 = .Dependent_Required,
	45 = .Examples,
	46 = .Additional_Items,
	47 = .Exclusive_Maximum,
	48 = .Exclusive_Minimum,
	52 = .If,
	54 = .Id_Draft_4,
	56 = .Max_Properties,
	57 = .Min_Properties,
	58 = .Format,
	59 = .Enum,
	60 = .Content_Schema,
	61 = .Max_Items,
	62 = .Min_Items,
	63 = .Read_Only,
	64 = .Defs,
	66 = .Max_Contains,
	67 = .Min_Contains,
	69 = .Any_Of,
	71 = .Max_Length,
	72 = .Min_Length,
	73 = .Dependencies,
	75 = .Description,
	77 = .Xml,
	78 = .Prefix_Items,
	82 = .Then,
	85 = .Id,
	86 = .Content_Encoding,
	88 = .Maximum,
	89 = .Minimum,
	93 = .One_Of,
	95 = .Content_Media_Type,
	96 = .Comment,
	97 = .Default,
	99 = .Dynamic_Ref,
	101 = .Not,
	105 = .All_Of,
	108 = .Schema,
	113 = .Additional_Properties,
	118 = .Unique_Items,
	121 = .Dependent_Schemas,
	122 = .Ref,
	124 = .Property_Names,
}

// Reports whether `name` is a recognized JSON Schema keyword in `draft`.
is_known_keyword :: proc "contextless" (name: string, draft := Draft.D2020_12) -> bool {
	if kw := keyword_of(name); kw != .None {
		return keyword_in(kw, draft, ALL_VOCABS)
	}
	return false
}

// The keyword spelled `name` in some draft, or `.None`.
@(private)
keyword_of :: proc "contextless" (name: string) -> Keyword {
	if len(name) < 2 || len(name) > 21 { return .None }
	h := (len(name) * 111 + int(name[0]) * 92 + int(name[len(name) - 1]) * 115 + int(name[len(name) / 2]) * 76) & 127
	for k := KEYWORD_SLOTS[h]; k != .None; k = KEYWORD_SLOTS[h] {
		if KEYWORDS[k].name == name { return k }
		h = (h + 1) & 127
	}
	return .None
}

// Whether `kw` is a keyword in `draft` when the dialect's vocabularies include its own.
@(private)
keyword_in :: proc "contextless" (kw: Keyword, draft: Draft, vocab: Vocabs) -> bool {
	row := KEYWORDS[kw]
	return kw != .None && row.first <= draft && draft <= row.last && row.vocab in vocab
}
