package xsd_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/xsd"
import "stury:testkit/util"
import "stury:formats/xml"

@(test)
xsd_and_dtd_oom_sweep_and_poisoning_allocator :: proc(t: ^testing.T) {
	util.deadline(t)

	RICH_XSD :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" targetNamespace="urn:t" xmlns:tns="urn:t">
		<xs:simpleType name="Code">
			<xs:restriction base="xs:string">
				<xs:pattern value="[A-Z]{2}-[0-9]{2}|[\p{L}é]+"/>
				<xs:enumeration value="AA-01"/>
				<xs:enumeration value="BB-02"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:complexType name="Base">
			<xs:sequence>
				<xs:element name="id" type="xs:integer"/>
			</xs:sequence>
			<xs:attribute name="k" type="xs:string" use="required"/>
		</xs:complexType>
		<xs:element name="root">
			<xs:complexType>
				<xs:complexContent>
					<xs:extension base="tns:Base">
						<xs:sequence>
							<xs:element name="code" type="tns:Code"/>
							<xs:choice>
								<xs:element name="a" type="xs:string"/>
								<xs:element name="b" type="xs:decimal"/>
							</xs:choice>
							<xs:element name="tag" type="xs:string" maxOccurs="unbounded"/>
						</xs:sequence>
					</xs:extension>
				</xs:complexContent>
			</xs:complexType>
		</xs:element>
	</xs:schema>`

	RICH_DTD :: `
	<!ENTITY % items "a, (b | c)+, d?">
	<!ELEMENT root (%items;)>
	<!ELEMENT a (#PCDATA)>
	<!ELEMENT b (#PCDATA | em)*>
	<!ELEMENT em (#PCDATA)>
	<!ELEMENT c EMPTY>
	<!ELEMENT d ANY>
	<!ATTLIST root id ID #REQUIRED mode (fast | safe) "fast">
	`

	xdoc, berr := xml.build(transmute([]u8)string(RICH_XSD), .Xml, {dups = .Group})
	testing.expect_value(t, berr, tape.Error(nil))
	defer tape.destroy_document(&xdoc)

	Xsd_Ctx :: struct {
		doc:          ^tape.Document,
		other_errors: int,
	}
	xctx := Xsd_Ctx{doc = &xdoc}
	xsweep := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		p := (^Xsd_Ctx)(data)
		meta: xsd.Schema_Meta
		d, err := xsd.compile_xsd(p.doc, {attributes = .At_Prefix}, a, &meta)
		if err.kind != .None && err.kind != .No_Memory { p.other_errors += 1 }
		xsd.error_destroy(&err)
		xsd.schema_meta_destroy(&meta)
		rules.description_destroy(&d)
	}, &xctx, limit = 4000)
	testing.expectf(t, xsweep.bad == 0, "XSD OOM sweep: %d leaks/bad frees (first at %d)", xsweep.bad, xsweep.first_bad)
	testing.expect_value(t, xctx.other_errors, 0)

	Dtd_Ctx :: struct {
		src:          []u8,
		other_errors: int,
	}
	dctx := Dtd_Ctx{src = transmute([]u8)string(RICH_DTD)}
	dsweep := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		p := (^Dtd_Ctx)(data)
		meta: xsd.Schema_Meta
		d, err := xsd.compile_dtd(p.src, {attributes = .At_Prefix}, a, &meta)
		if err.kind != .None && err.kind != .No_Memory { p.other_errors += 1 }
		xsd.error_destroy(&err)
		xsd.schema_meta_destroy(&meta)
		rules.description_destroy(&d)
	}, &dctx, limit = 4000)
	testing.expectf(t, dsweep.bad == 0, "DTD OOM sweep: %d leaks/bad frees (first at %d)", dsweep.bad, dsweep.first_bad)
	testing.expect_value(t, dctx.other_errors, 0)

	// Poisoning allocator check (ensures no stale interior pointers after realloc).
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	po := util.Poisoning{backing = mem.tracking_allocator(&track)}
	pa := util.poisoning_allocator(&po)
	c1, e1 := compile_xsd(transmute([]u8)string(RICH_XSD), {}, pa)
	testing.expect_value(t, e1.kind, xsd.Error_Kind.None)
	destroy(c1)
	c2, e2 := compile_dtd(transmute([]u8)string(RICH_DTD), {}, pa)
	testing.expect_value(t, e2.kind, xsd.Error_Kind.None)
	destroy(c2)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Errors during `simpleContent` base resolution / facet application must not leak `enum_of` / `all_of` slices.
@(test)
xsd_simple_content_error_no_leak :: proc(t: ^testing.T) {
	util.deadline(t)
	src :: `
	<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
		<xs:simpleType name="Color">
			<xs:restriction base="xs:string">
				<xs:enumeration value="red"/>
				<xs:enumeration value="blue"/>
			</xs:restriction>
		</xs:simpleType>
		<xs:complexType name="BaseColor">
			<xs:simpleContent>
				<xs:restriction base="Color">
					<xs:pattern value="[unclosed"/>
				</xs:restriction>
			</xs:simpleContent>
		</xs:complexType>
		<xs:complexType name="SubColor">
			<xs:simpleContent>
				<xs:extension base="BaseColor">
					<xs:attribute name="k" type="xs:string"/>
				</xs:extension>
			</xs:simpleContent>
		</xs:complexType>
		<xs:element name="c" type="SubColor"/>
	</xs:schema>`

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	ta := mem.tracking_allocator(&track)

	c, err := compile_xsd(transmute([]u8)string(src), {}, ta)
	testing.expect(t, c == nil)
	testing.expect_value(t, err.kind, xsd.Error_Kind.Bad_Facet)
	xsd.error_destroy(&err)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Scaling guarantees: wide required/optional choices and left-skewed choices stay O(N) with bounded peak memory,
// wide DTD ATTLISTs stay linear with cached attribute nodes, `.Xml_Facts` emits 0 orphaned strings, and PE-heavy DTDs stay compact.
@(test)
xsd_and_dtd_scaling_and_zero_orphan_guarantees :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. N=200 disjoint `<xs:choice>`: must emit ~401 members (not 40,201) and < 1 MiB plan peak!
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:choice>`)
		for i in 0 ..< 200 {
			fmt.sbprintf(&sb, `<xs:element name="e%d" type="xs:string"/>`, i)
		}
		strings.write_string(&sb, `</xs:choice></xs:complexType></xs:element></xs:schema>`)
		src := strings.to_string(sb)

		xdoc, berr := xml.build(transmute([]u8)src, .Xml, {dups = .Group})
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy_document(&xdoc)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		ta := mem.tracking_allocator(&track)

		d, xerr := xsd.compile_xsd(&xdoc, {}, ta)
		testing.expect_value(t, xerr.kind, xsd.Error_Kind.None)
		defer rules.description_destroy(&d)

		total_members := 0
		for obj in d.objects { total_members += len(obj.members) }
		testing.expectf(t, total_members <= 450, "N=200 choice emitted %d members (want <= 450, not O(N^2))", total_members)

		plan, cerr := check.compile(&d, ta)
		testing.expect(t, cerr.kind == .None)
		defer check.plan_destroy(&plan)
		testing.expectf(t, track.peak_memory_allocated < 1024 * 1024, "N=200 choice peak memory %d bytes (want < 1 MiB)", track.peak_memory_allocated)

		// Verify choice semantics still hold on first arm, last arm, empty, and conflicting pair!
		c := Compiled{description = d, plan = plan}
		expect_json(t, &c, `{"r":{"e0":"ok"}}`, true)
		expect_json(t, &c, `{"r":{"e199":"ok"}}`, true)
		expect_json(t, &c, `{"r":{}}`, false)
		expect_json(t, &c, `{"r":{"e0":"a","e199":"b"}}`, false)
	}

	// 2. 100 elements sharing an `attributeGroup` with a complex `simpleType` under default `.Xml_Facts`:
	//    `AttrEnum` is compiled ONCE (cached in `attr_st_nodes`), not 100 times, AND enforces XML attributes live!
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
			<xs:simpleType name="AttrEnum">
				<xs:restriction base="xs:string">
					<xs:pattern value="ATTR_PAT_[0-9]+"/>
					<xs:enumeration value="ATTR_PAT_1"/>
					<xs:enumeration value="ATTR_PAT_2"/>
				</xs:restriction>
			</xs:simpleType>
			<xs:attributeGroup name="CommonAttrs">
				<xs:attribute name="code" type="AttrEnum" use="required"/>
			</xs:attributeGroup>
			<xs:element name="root"><xs:complexType><xs:sequence>`)
		for i in 0 ..< 100 {
			fmt.sbprintf(&sb, `<xs:element name="item%d" minOccurs="0"><xs:complexType><xs:sequence><xs:element name="v" type="xs:string"/></xs:sequence><xs:attributeGroup ref="CommonAttrs"/></xs:complexType></xs:element>`, i)
		}
		strings.write_string(&sb, `</xs:sequence></xs:complexType></xs:element></xs:schema>`)
		src := strings.to_string(sb)

		c := must_compile_xsd(t, src)
		defer destroy(c)

		// `AttrEnum` pattern string appears only ONCE in `d.texts` (single cached compilation across 100 elements).
		pat_hits := 0
		for txt in c.description.texts {
			if strings.contains(txt, "ATTR_PAT_[0-9]+") {
				pat_hits += 1
			}
		}
		testing.expect_value(t, pat_hits, 1)
		// Built-in & attribute simpleType caching keeps `d.nodes` compact (~110 nodes, not 300+!).
		testing.expectf(t, len(c.description.nodes) <= 130, "expected caching to keep d.nodes <= 130, got %d", len(c.description.nodes))

		// Verify XML attribute validation is actually enforced on element instances.
		expect_xml(t, c, `<root><item0 code="ATTR_PAT_1"><v>ok</v></item0><item99 code="ATTR_PAT_2"><v>ok</v></item99></root>`, true)
		expect_xml(t, c, `<root><item0 code="BAD"><v>ok</v></item0></root>`, false)
		expect_xml(t, c, `<root><item0><v>ok</v></item0></root>`, false)
	}

	// 3. PE-heavy DTD peak memory stays tightly bounded thanks to zero-copy `pad_lead` PE frames.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "<!ENTITY % leaf \"(#PCDATA)\">\n<!ELEMENT root (")
		for i in 0 ..< 200 {
			if i > 0 { strings.write_string(&sb, ", ") }
			fmt.sbprintf(&sb, "f%d", i)
		}
		strings.write_string(&sb, ")>\n")
		for i in 0 ..< 200 {
			fmt.sbprintf(&sb, "<!ELEMENT f%d %%leaf;>\n", i)
		}
		src := strings.to_string(sb)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		ta := mem.tracking_allocator(&track)

		d, derr := xsd.compile_dtd(transmute([]u8)src, {}, ta)
		testing.expect_value(t, derr.kind, xsd.Error_Kind.None)
		rules.description_destroy(&d)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expectf(t, track.peak_memory_allocated < 256 * 1024, "PE-heavy DTD peak memory %d bytes (want < 256 KiB)", track.peak_memory_allocated)
	}

	// 4. N=200 optional single-scalar choice `(a0?) | ... | (a199?)`: must stay O(N) (<= 650 members) and < 1 MiB peak.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="r"><xs:complexType><xs:choice>`)
		for i in 0 ..< 200 {
			fmt.sbprintf(&sb, `<xs:element name="a%d" type="xs:string" minOccurs="0"/>`, i)
		}
		strings.write_string(&sb, `</xs:choice></xs:complexType></xs:element></xs:schema>`)
		src := strings.to_string(sb)

		xdoc, berr := xml.build(transmute([]u8)src, .Xml, {dups = .Group})
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy_document(&xdoc)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		ta := mem.tracking_allocator(&track)

		d, xerr := xsd.compile_xsd(&xdoc, {}, ta)
		testing.expect_value(t, xerr.kind, xsd.Error_Kind.None)
		defer rules.description_destroy(&d)

		total_members := 0
		for obj in d.objects { total_members += len(obj.members) }
		testing.expectf(t, total_members <= 650, "N=200 optional choice emitted %d members (want <= 650)", total_members)

		plan, cerr := check.compile(&d, ta)
		testing.expect(t, cerr.kind == .None)
		defer check.plan_destroy(&plan)
		testing.expectf(t, track.peak_memory_allocated < 1024 * 1024, "N=200 optional choice peak %d bytes (want < 1 MiB)", track.peak_memory_allocated)

		c := Compiled{description = d, plan = plan}
		expect_json(t, &c, `{"r":{}}`, true)
		expect_json(t, &c, `{"r":null}`, true)
		expect_json(t, &c, `{"r":{"a0":"ok"}}`, true)
		expect_json(t, &c, `{"r":{"a199":"ok"}}`, true)
		expect_json(t, &c, `{"r":{"a0":"x","a199":"y"}}`, false)
	}

	// 5. Left-skewed nested DTD choice of depth 120: flattened in summarize_particle so peak stays < 512 KiB.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "<!ELEMENT r ")
		for _ in 0 ..< 119 { strings.write_byte(&sb, '(') }
		strings.write_string(&sb, "a0")
		for i in 1 ..< 120 { fmt.sbprintf(&sb, " | a%d)", i) }
		strings.write_string(&sb, ">\n")
		for i in 0 ..< 120 { fmt.sbprintf(&sb, "<!ELEMENT a%d (#PCDATA)>\n", i) }
		src := strings.to_string(sb)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		ta := mem.tracking_allocator(&track)

		d, derr := xsd.compile_dtd(transmute([]u8)src, {}, ta)
		testing.expect_value(t, derr.kind, xsd.Error_Kind.None)
		defer rules.description_destroy(&d)
		testing.expectf(t, track.peak_memory_allocated < 512 * 1024, "left-skew choice N=120 peak %d bytes (want < 512 KiB)", track.peak_memory_allocated)

		plan, cerr := check.compile(&d)
		testing.expect(t, cerr.kind == .None)
		defer check.plan_destroy(&plan)
		c := Compiled{description = d, plan = plan}
		expect_json(t, &c, `{"r":{"a0":"x"}}`, true)
		expect_json(t, &c, `{"r":{"a119":"x"}}`, true)
		expect_json(t, &c, `{"r":{"a0":"x","a119":"y"}}`, false)
	}

	// 6. 600 attributes on a single DTD element stay linear via lazy hash-set dedup and cached attr kind nodes.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "<!ELEMENT r EMPTY>\n<!ATTLIST r\n")
		for i in 0 ..< 600 {
			fmt.sbprintf(&sb, "  k%d CDATA #IMPLIED\n", i)
		}
		strings.write_string(&sb, ">\n")
		src := strings.to_string(sb)

		d, derr := xsd.compile_dtd(transmute([]u8)src, {attributes = .At_Prefix})
		testing.expect_value(t, derr.kind, xsd.Error_Kind.None)
		defer rules.description_destroy(&d)
		// Cached CDATA attribute node keeps `d.nodes` tiny (<= 16 nodes for 600 attributes!).
		testing.expectf(t, len(d.nodes) <= 16, "600 CDATA attrs emitted %d nodes (want <= 16 via caching)", len(d.nodes))
	}
}
