package xsd

import "stury:lib/schema/rules"

@(private)
Builtin_Type :: enum u8 {
	None,
	String,
	Normalized_String,
	Token,
	Language,
	Boolean,
	Integer,
	Int,
	Long,
	Short,
	Byte,
	Unsigned_Int,
	Unsigned_Long,
	Unsigned_Short,
	Unsigned_Byte,
	Positive_Integer,
	Non_Negative_Integer,
	Negative_Integer,
	Non_Positive_Integer,
	Decimal,
	Float,
	Double,
	Date,
	Date_Time,
	Date_Time_Stamp,
	Time,
	Duration,
	Year_Month_Duration,
	Day_Time_Duration,
	G_Year,
	G_Year_Month,
	G_Month,
	G_Month_Day,
	G_Day,
	Any_Uri,
	Base64_Binary,
	Hex_Binary,
	Id,
	Idref,
	Idrefs,
	Ncname,
	Nmtoken,
	Nmtokens,
	Name,
	Qname,
	Entity,
	Entities,
	Notation,
	Any_Simple_Type,
	Any_Type,
}

// Patterns shared with DTD attribute parsing (`DTD_ATTR_PATTERNS`).
@(private = "file") PAT_NCNAME_BODY  :: `[A-Za-z_][A-Za-z0-9._-]*`
@(private = "file") PAT_NMTOKEN_BODY :: `[A-Za-z0-9._:-]+`
@(private) PAT_NCNAME             :: `^` + PAT_NCNAME_BODY + `$`
@(private) PAT_NCNAME_LIST        :: `^` + PAT_NCNAME_BODY + `(?:[ \t\r\n]+` + PAT_NCNAME_BODY + `)*$`
@(private) PAT_NMTOKEN            :: `^` + PAT_NMTOKEN_BODY + `$`
@(private) PAT_NMTOKEN_LIST       :: `^` + PAT_NMTOKEN_BODY + `(?:[ \t\r\n]+` + PAT_NMTOKEN_BODY + `)*$`

// W3C XML Schema Part 2 lexical ECMA-262 regular expressions.
@(private = "file") PAT_NORMALIZED_STRING  :: `^[^\r\n\t]*$`
@(private = "file") PAT_TOKEN              :: `^(?:[^ \t\r\n]+(?: [^ \t\r\n]+)*)?$`
@(private = "file") PAT_BASE64_BINARY      :: `^[ \t\r\n]*(?:(?:[A-Za-z0-9+/][ \t\r\n]*){4})*(?:[A-Za-z0-9+/][ \t\r\n]*[AQgw][ \t\r\n]*=[ \t\r\n]*=[ \t\r\n]*|(?:[A-Za-z0-9+/][ \t\r\n]*){2}[AEIMQUYcgkosw048][ \t\r\n]*=[ \t\r\n]*)?$`
@(private = "file") LANGUAGE_BODY          :: `[a-zA-Z]{1,8}(?:-[a-zA-Z0-9]{1,8})*`
@(private = "file") HEX_BINARY_BODY        :: `(?:[0-9A-Fa-f]{2})*`
@(private = "file") NAME_BODY              :: `[A-Za-z_:][A-Za-z0-9._:-]*`
@(private = "file") QNAME_BODY             :: `(?:` + PAT_NCNAME_BODY + `:)?` + PAT_NCNAME_BODY
@(private = "file") FLOAT_BODY             :: `(?:[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|[+-]?INF|NaN)`

@(private = "file") XSD_YEAR_BODY      :: `-?(?:[1-9][0-9]{3,}|0[0-9]{3})`
@(private = "file") XSD_MONTH_DAY_BODY :: `(?:(?:0[13578]|1[02])-(?:0[1-9]|[12][0-9]|3[01])|(?:0[469]|11)-(?:0[1-9]|[12][0-9]|30)|02-(?:0[1-9]|[12][0-9]))`
@(private = "file") XSD_TIME_BODY      :: `(?:(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?|24:00:00(?:\.0+)?)`
@(private = "file") XSD_TZ_BODY        :: `(?:Z|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00))`
@(private = "file") XSD_DUR_TIME       :: `T(?:[0-9]+H(?:[0-9]+M)?(?:[0-9]+(?:\.[0-9]+)?S)?|[0-9]+M(?:[0-9]+(?:\.[0-9]+)?S)?|[0-9]+(?:\.[0-9]+)?S)`

@(private = "file") DATE_BODY            :: XSD_YEAR_BODY + `-` + XSD_MONTH_DAY_BODY + XSD_TZ_BODY + `?`
@(private = "file") DATE_TIME_BODY       :: XSD_YEAR_BODY + `-` + XSD_MONTH_DAY_BODY + `T` + XSD_TIME_BODY + XSD_TZ_BODY + `?`
@(private = "file") DATE_TIME_STAMP_BODY :: XSD_YEAR_BODY + `-` + XSD_MONTH_DAY_BODY + `T` + XSD_TIME_BODY + XSD_TZ_BODY
@(private = "file") TIME_BODY            :: XSD_TIME_BODY + XSD_TZ_BODY + `?`
@(private = "file") DURATION_BODY        :: `-?P(?:(?:[0-9]+Y(?:[0-9]+M)?(?:[0-9]+D)?|[0-9]+M(?:[0-9]+D)?|[0-9]+D)(?:` + XSD_DUR_TIME + `)?|` + XSD_DUR_TIME + `)`
@(private = "file") YM_DURATION_BODY     :: `-?P(?:[0-9]+Y(?:[0-9]+M)?|[0-9]+M)`
@(private = "file") DT_DURATION_BODY     :: `-?P(?:[0-9]+D(?:` + XSD_DUR_TIME + `)?|` + XSD_DUR_TIME + `)`
@(private = "file") GYEAR_BODY           :: XSD_YEAR_BODY + XSD_TZ_BODY + `?`
@(private = "file") GYEAR_MONTH_BODY     :: XSD_YEAR_BODY + `-(?:0[1-9]|1[0-2])` + XSD_TZ_BODY + `?`
@(private = "file") GMONTH_BODY          :: `--(?:0[1-9]|1[0-2])` + XSD_TZ_BODY + `?`
@(private = "file") GMONTH_DAY_BODY      :: `--` + XSD_MONTH_DAY_BODY + XSD_TZ_BODY + `?`
@(private = "file") GDAY_BODY            :: `---(?:0[1-9]|[12][0-9]|3[01])` + XSD_TZ_BODY + `?`

@(private = "file")
Builtin_Spec :: struct {
	minimum:          string,
	maximum:          string,
	pattern:          string,
	format:           string,
	content_encoding: string,
	list_item:        string,
	scalar:           rules.Scalar_Type,
	kinds:            rules.Kinds,
	empty_capable:    bool, // allows `""` -> also permits `.Null` for empty XML `<e/>`
	temporal:         bool, // ordered date/time/duration/Gregorian datatype (range facets unsupported)
}

@(private = "file", rodata)
BUILTIN_SPECS := #partial [Builtin_Type]Builtin_Spec{
	.Any_Type             = {kinds = rules.EVERY_KIND},
	.Any_Simple_Type      = {kinds = {.String, .Integer, .Number, .Bool, .Null}, empty_capable = true},
	.String               = {kinds = {.String, .Null}, empty_capable = true},
	.Normalized_String    = {kinds = {.String, .Null}, pattern = PAT_NORMALIZED_STRING, empty_capable = true},
	.Token                = {kinds = {.String, .Null}, pattern = PAT_TOKEN, empty_capable = true},
	.Language             = {kinds = {.String}, pattern = `^` + LANGUAGE_BODY + `$`, list_item = LANGUAGE_BODY},
	.Boolean              = {kinds = {.Bool}, list_item = `(?:true|false|1|0)`},
	.Integer              = {kinds = {.Integer}, scalar = {kind = .Int64}, list_item = `[+-]?[0-9]+`},
	.Int                  = {kinds = {.Integer}, minimum = "-2147483648", maximum = "2147483647", scalar = {kind = .Int32}, list_item = `[+-]?[0-9]+`},
	.Long                 = {kinds = {.Integer}, minimum = "-9223372036854775808", maximum = "9223372036854775807", scalar = {kind = .Int64}, list_item = `[+-]?[0-9]+`},
	.Short                = {kinds = {.Integer}, minimum = "-32768", maximum = "32767", scalar = {kind = .Int16}, list_item = `[+-]?[0-9]+`},
	.Byte                 = {kinds = {.Integer}, minimum = "-128", maximum = "127", scalar = {kind = .Int8}, list_item = `[+-]?[0-9]+`},
	.Unsigned_Int         = {kinds = {.Integer}, minimum = "0", maximum = "4294967295", scalar = {kind = .UInt32}, list_item = `\+?[0-9]+`},
	.Unsigned_Long        = {kinds = {.Integer}, minimum = "0", maximum = "18446744073709551615", scalar = {kind = .UInt64}, list_item = `\+?[0-9]+`},
	.Unsigned_Short       = {kinds = {.Integer}, minimum = "0", maximum = "65535", scalar = {kind = .UInt16}, list_item = `\+?[0-9]+`},
	.Unsigned_Byte        = {kinds = {.Integer}, minimum = "0", maximum = "255", scalar = {kind = .UInt8}, list_item = `\+?[0-9]+`},
	.Positive_Integer     = {kinds = {.Integer}, minimum = "1", scalar = {kind = .UInt64}, list_item = `\+?0*[1-9][0-9]*`},
	.Non_Negative_Integer = {kinds = {.Integer}, minimum = "0", scalar = {kind = .UInt64}, list_item = `\+?[0-9]+`},
	.Negative_Integer     = {kinds = {.Integer}, maximum = "-1", scalar = {kind = .Int64}, list_item = `-0*[1-9][0-9]*`},
	.Non_Positive_Integer = {kinds = {.Integer}, maximum = "0", scalar = {kind = .Int64}, list_item = `(?:\+?0+|-0*[0-9]+)`},
	.Decimal              = {kinds = {.Number}, scalar = {kind = .Decimal}, list_item = `[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)`},
	.Float                = {kinds = {.Number}, scalar = {kind = .F32}, list_item = FLOAT_BODY},
	.Double               = {kinds = {.Number}, scalar = {kind = .F64}, list_item = FLOAT_BODY},
	.Date                 = {kinds = {.String}, pattern = `^` + DATE_BODY + `$`, list_item = DATE_BODY, scalar = {kind = .Date}, temporal = true},
	.Date_Time            = {kinds = {.String}, pattern = `^` + DATE_TIME_BODY + `$`, list_item = DATE_TIME_BODY, scalar = {kind = .Timestamp}, temporal = true},
	.Date_Time_Stamp      = {kinds = {.String}, pattern = `^` + DATE_TIME_STAMP_BODY + `$`, list_item = DATE_TIME_STAMP_BODY, scalar = {kind = .Timestamp, with_tz = true}, temporal = true},
	.Time                 = {kinds = {.String}, pattern = `^` + TIME_BODY + `$`, list_item = TIME_BODY, scalar = {kind = .Time}, temporal = true},
	.Duration             = {kinds = {.String}, pattern = `^` + DURATION_BODY + `$`, list_item = DURATION_BODY, temporal = true},
	.Year_Month_Duration  = {kinds = {.String}, pattern = `^` + YM_DURATION_BODY + `$`, list_item = YM_DURATION_BODY, temporal = true},
	.Day_Time_Duration    = {kinds = {.String}, pattern = `^` + DT_DURATION_BODY + `$`, list_item = DT_DURATION_BODY, temporal = true},
	.G_Year               = {kinds = {.String}, pattern = `^` + GYEAR_BODY + `$`, list_item = GYEAR_BODY, temporal = true},
	.G_Year_Month         = {kinds = {.String}, pattern = `^` + GYEAR_MONTH_BODY + `$`, list_item = GYEAR_MONTH_BODY, temporal = true},
	.G_Month              = {kinds = {.String}, pattern = `^` + GMONTH_BODY + `$`, list_item = GMONTH_BODY, temporal = true},
	.G_Month_Day          = {kinds = {.String}, pattern = `^` + GMONTH_DAY_BODY + `$`, list_item = GMONTH_DAY_BODY, temporal = true},
	.G_Day                = {kinds = {.String}, pattern = `^` + GDAY_BODY + `$`, list_item = GDAY_BODY, temporal = true},
	.Any_Uri              = {kinds = {.String, .Null}, format = "uri-reference", empty_capable = true},
	.Base64_Binary        = {kinds = {.String, .Bytes, .Null}, pattern = PAT_BASE64_BINARY, content_encoding = "base64", empty_capable = true},
	.Hex_Binary           = {kinds = {.String, .Bytes, .Null}, pattern = `^` + HEX_BINARY_BODY + `$`, list_item = `(?:[0-9A-Fa-f]{2})+`, empty_capable = true},
	.Id                   = {kinds = {.String}, pattern = PAT_NCNAME, list_item = PAT_NCNAME_BODY},
	.Idref                = {kinds = {.String}, pattern = PAT_NCNAME, list_item = PAT_NCNAME_BODY},
	.Idrefs               = {kinds = {.String}, pattern = PAT_NCNAME_LIST},
	.Ncname               = {kinds = {.String}, pattern = PAT_NCNAME, list_item = PAT_NCNAME_BODY},
	.Nmtoken              = {kinds = {.String}, pattern = PAT_NMTOKEN, list_item = PAT_NMTOKEN_BODY},
	.Nmtokens             = {kinds = {.String}, pattern = PAT_NMTOKEN_LIST},
	.Name                 = {kinds = {.String}, pattern = `^` + NAME_BODY + `$`, list_item = NAME_BODY},
	.Qname                = {kinds = {.String}, pattern = `^` + QNAME_BODY + `$`, list_item = QNAME_BODY},
	.Entity               = {kinds = {.String}, pattern = PAT_NCNAME, list_item = PAT_NCNAME_BODY},
	.Entities             = {kinds = {.String}, pattern = PAT_NCNAME_LIST},
	.Notation             = {kinds = {.String}, pattern = PAT_NCNAME, list_item = PAT_NCNAME_BODY},
}

@(private = "file")
Builtin_Entry :: struct {
	name: string,
	bt:   Builtin_Type,
}

// Lexicographically sorted (ASCII byte order) XSD built-in datatype name table for binary search.
@(private = "file", rodata)
BUILTIN_NAMES := [?]Builtin_Entry{
	{"ENTITIES",           .Entities},
	{"ENTITY",             .Entity},
	{"ID",                 .Id},
	{"IDREF",              .Idref},
	{"IDREFS",             .Idrefs},
	{"NCName",             .Ncname},
	{"NMTOKEN",            .Nmtoken},
	{"NMTOKENS",           .Nmtokens},
	{"NOTATION",           .Notation},
	{"Name",               .Name},
	{"QName",              .Qname},
	{"anyAtomicType",      .Any_Simple_Type},
	{"anySimpleType",      .Any_Simple_Type},
	{"anyType",            .Any_Type},
	{"anyURI",             .Any_Uri},
	{"base64Binary",       .Base64_Binary},
	{"boolean",            .Boolean},
	{"byte",               .Byte},
	{"date",               .Date},
	{"dateTime",           .Date_Time},
	{"dateTimeStamp",      .Date_Time_Stamp},
	{"dayTimeDuration",    .Day_Time_Duration},
	{"decimal",            .Decimal},
	{"double",             .Double},
	{"duration",           .Duration},
	{"float",              .Float},
	{"gDay",               .G_Day},
	{"gMonth",             .G_Month},
	{"gMonthDay",          .G_Month_Day},
	{"gYear",              .G_Year},
	{"gYearMonth",         .G_Year_Month},
	{"hexBinary",          .Hex_Binary},
	{"int",                .Int},
	{"integer",            .Integer},
	{"language",           .Language},
	{"long",               .Long},
	{"negativeInteger",    .Negative_Integer},
	{"nonNegativeInteger", .Non_Negative_Integer},
	{"nonPositiveInteger", .Non_Positive_Integer},
	{"normalizedString",   .Normalized_String},
	{"positiveInteger",    .Positive_Integer},
	{"short",              .Short},
	{"string",             .String},
	{"time",               .Time},
	{"token",              .Token},
	{"unsignedByte",       .Unsigned_Byte},
	{"unsignedInt",        .Unsigned_Int},
	{"unsignedLong",       .Unsigned_Long},
	{"unsignedShort",      .Unsigned_Short},
	{"yearMonthDuration",  .Year_Month_Duration},
}

@(private)
lookup_builtin_type :: proc "contextless" (local: string) -> Builtin_Type {
	lo, hi := 0, len(BUILTIN_NAMES)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		nm := BUILTIN_NAMES[mid].name
		if local == nm { return BUILTIN_NAMES[mid].bt }
		if local < nm { hi = mid } else { lo = mid + 1 }
	}
	return .None
}

@(private)
builtin_is_empty_capable :: proc "contextless" (bt: Builtin_Type) -> bool {
	return BUILTIN_SPECS[bt].empty_capable
}

@(private)
builtin_is_temporal :: proc "contextless" (bt: Builtin_Type) -> bool {
	return BUILTIN_SPECS[bt].temporal
}

@(private)
builtin_list_item_pattern :: proc "contextless" (bt: Builtin_Type) -> string {
	s := BUILTIN_SPECS[bt].list_item
	return s if s != "" else `[^ \t\r\n]+`
}

@(private)
builtin_parent :: proc "contextless" (bt: Builtin_Type) -> (Builtin_Type, bool) {
	switch bt {
	case .None, .Any_Type:
		return .None, false
	case .Any_Simple_Type:
		return .Any_Type, true
	case .String, .Boolean, .Decimal, .Float, .Double, .Date, .Date_Time, .Time,
	     .Duration, .G_Year, .G_Year_Month, .G_Month, .G_Month_Day, .G_Day,
	     .Any_Uri, .Base64_Binary, .Hex_Binary, .Qname, .Notation,
	     .Idrefs, .Nmtokens, .Entities:
		return .Any_Simple_Type, true
	case .Normalized_String:   return .String, true
	case .Token:               return .Normalized_String, true
	case .Language, .Nmtoken, .Name: return .Token, true
	case .Ncname:              return .Name, true
	case .Id, .Idref, .Entity: return .Ncname, true
	case .Date_Time_Stamp:     return .Date_Time, true
	case .Year_Month_Duration, .Day_Time_Duration: return .Duration, true
	case .Integer:             return .Decimal, true
	case .Long, .Non_Positive_Integer, .Non_Negative_Integer: return .Integer, true
	case .Int:                 return .Long, true
	case .Short:               return .Int, true
	case .Byte:                return .Short, true
	case .Negative_Integer:    return .Non_Positive_Integer, true
	case .Positive_Integer, .Unsigned_Long: return .Non_Negative_Integer, true
	case .Unsigned_Int:        return .Unsigned_Long, true
	case .Unsigned_Short:      return .Unsigned_Int, true
	case .Unsigned_Byte:       return .Unsigned_Short, true
	}
	return .None, false
}

@(private)
builtin_xsd_name :: proc "contextless" (bt: Builtin_Type) -> string {
	for entry in BUILTIN_NAMES {
		if entry.bt == bt && entry.name != "anyAtomicType" {
			return entry.name
		}
	}
	return ""
}

@(private)
build_builtin_node :: proc "contextless" (bt: Builtin_Type, assert_format: bool) -> (n: rules.Node) {
	sp := BUILTIN_SPECS[bt]
	id_role := rules.Xml_Id_Role.None
	#partial switch bt {
	case .Id:     id_role = .Id
	case .Idref:  id_role = .Idref
	case .Idrefs: id_role = .Idrefs
	}
	n = {
		kinds            = sp.kinds,
		scalar           = sp.scalar,
		xsd_calendar     = sp.scalar.kind == .Date || sp.scalar.kind == .Timestamp,
		xsd_decimal      = bt == .Decimal,
		xml_id_role      = id_role,
		xsd_type_flags   = {.Any_Type} if bt == .Any_Type else {},
		xsd_builtin      = u8(bt),
		content_encoding = sp.content_encoding,
		array            = -1,
		object           = -1,
		rules            = {
			minimum       = sp.minimum,
			maximum       = sp.maximum,
			pattern       = sp.pattern,
			format        = sp.format,
			assert_format = assert_format && sp.format != "",
		},
	}
	return
}
