//! Comprehensive conformance integration suite for unified preorder-tape tree navigation:
//! - RFC 9535 JSONPath (including Errata 8343 & 8352, §2.4 functions, RFC 9485 I-Regexp, §2.7 paths)
//! - W3C XPath 1.0 (all 13 axes, virtual namespaces, all 27 §4 functions, existential comparisons)
//! - CSS Selectors Level 4 (all combinators, 7 attr ops + 46 HTML CI attrs, :nth-child of S, all 4 :has() scopes, pup suffixes)

use stury::engine::nav::{
    ElementView, IRegexp, NavError, NavOptions, NavValue, TapeElementView, TapeIndex, eval_plan,
    is_valid_iregexp, is_vns,
};

fn eval_nodes(tape: &TreeTape<'_>, plan: &NavPlan) -> Result<Vec<u32>, NavError> {
    let idx = TapeIndex::new(tape);
    match eval_plan(&idx, plan, &NavOptions::default())?.value {
        NavValue::NodeSet(ns) => Ok(ns),
        _ => Ok(Vec::new()),
    }
}
use stury::formats::json;
use stury::formats::xml::cst::{parse_xml_cst, project_xml_tape};
use stury::ir::nav::{
    CssPseudo, DisplaySuffix, HasScope, NavAxis, NavDialect, NavOp, NavPlan, NavPred, NodeTest,
};
use stury::lang::{CompileErrorKind, css, jsonpath, xpath};
use stury::model::cst::SourceBuf;
use stury::model::{NodeKind, TreeTape};

fn parse_xml(src: &str) -> stury::model::cst::CstTree {
    parse_xml_cst(
        SourceBuf::from_utf8(src.as_bytes().to_vec()).expect("utf8"),
        stury::formats::xml::MAX_XML_DEPTH,
    )
    .expect("valid XML")
}

fn json_vals_as_strings(tape: &TreeTape<'_>, handles: &[u32]) -> Vec<String> {
    let mut out = Vec::new();
    let mut buf = Vec::new();
    for &h in handles {
        let n = tape.nodes()[h as usize];
        let s = match n.kind() {
            Some(NodeKind::String) => {
                tape.decode_string(n, &mut buf).unwrap().unwrap();
                String::from_utf8(buf.clone()).unwrap()
            }
            Some(NodeKind::Number) => {
                String::from_utf8(tape.raw_bytes(n).unwrap().to_vec()).unwrap()
            }
            Some(NodeKind::True) => String::from("true"),
            Some(NodeKind::False) => String::from("false"),
            Some(NodeKind::Null) => String::from("null"),
            Some(NodeKind::Array) => String::from("[array]"),
            Some(NodeKind::Object) => String::from("{object}"),
            _ => String::from("?"),
        };
        out.push(s);
    }
    out
}

fn elem_ids(tape: &TreeTape<'_>, handles: &[u32]) -> Vec<String> {
    handles
        .iter()
        .map(|&h| {
            let v = TapeElementView::new(tape, h);
            v.attr_value(b"id", false)
                .map(|b| String::from_utf8_lossy(b).into_owned())
                .unwrap_or_else(|| String::from_utf8_lossy(v.tag_qname()).into_owned())
        })
        .collect()
}

fn jp_vals(tape: &TreeTape<'_>, q: &str) -> Vec<String> {
    let p = jsonpath::compile(q, &Default::default())
        .unwrap_or_else(|e| panic!("jsonpath compile `{q}`: {e}"));
    json_vals_as_strings(tape, &eval_nodes(tape, &p).unwrap())
}

fn xp_ids(tape: &TreeTape<'_>, q: &str) -> Vec<String> {
    let p = xpath::compile(q, &Default::default())
        .unwrap_or_else(|e| panic!("xpath compile `{q}`: {e}"));
    elem_ids(tape, &eval_nodes(tape, &p).unwrap())
}

fn xp_ids_opts(tape: &TreeTape<'_>, q: &str, opts: &xpath::XPathOptions) -> Vec<String> {
    let p = xpath::compile(q, opts).unwrap_or_else(|e| panic!("xpath compile `{q}`: {e}"));
    elem_ids(tape, &eval_nodes(tape, &p).unwrap())
}

fn css_ids(tape: &TreeTape<'_>, q: &str) -> Vec<String> {
    let p =
        css::compile(q, &Default::default()).unwrap_or_else(|e| panic!("css compile `{q}`: {e}"));
    elem_ids(tape, &eval_nodes(tape, &p).unwrap())
}

fn css_ids_opts(tape: &TreeTape<'_>, q: &str, opts: &css::CssOptions) -> Vec<String> {
    let p = css::compile(q, opts).unwrap_or_else(|e| panic!("css compile `{q}`: {e}"));
    elem_ids(tape, &eval_nodes(tape, &p).unwrap())
}

fn xp_eval(tape: &TreeTape<'_>, q: &str) -> NavValue {
    let p = xpath::compile(q, &Default::default())
        .unwrap_or_else(|e| panic!("xpath compile `{q}`: {e}"));
    let idx = TapeIndex::new(tape);
    eval_plan(&idx, &p, &NavOptions::default()).unwrap().value
}

#[cfg(feature = "query-core")]
fn eval_nav_ok(
    eng: &stury::ops::query::QueryEngine,
    tape: &TreeTape<'_>,
    plan: &NavPlan,
) -> Vec<stury::model::columnar::ScalarValue> {
    eng.eval_nav_on_tape(tape, plan, &NavOptions::default(), None, None, None)
        .unwrap()
}

// ================================================================================================
// 1. RFC 9535 JSONPath Conformance
// ================================================================================================

#[test]
fn jsonpath_basic_slices_negative_and_preserve_list_duplicates() {
    let src = br#"{"a": [10, 20, 30, 40, 50], "b": {"x": 1, "y": 2}}"#;
    let mut tape = json::build(src, stury::formats::json::ParseOptions::default()).unwrap();

    // PreserveList MUST NOT deduplicate and MUST preserve selector order; negative & zero steps.
    for (q, want) in [
        ("$.a[2, 0, 2, -1]", vec!["30", "10", "30", "50"]),
        ("$.a[3:0:-1]", vec!["40", "30", "20"]),
        ("$.a[::-2]", vec!["50", "30", "10"]),
        ("$.a[0:5:0]", vec![]),
    ] {
        assert_eq!(jp_vals(&tape, q), want, "{q}");
    }

    // Hash-populated tape must match unhashed immutable tape identically.
    tape.ensure_key_hashes();
    assert_eq!(jp_vals(&tape, "$.b['x', 'y', 'x']"), vec!["1", "2", "1"]);
}

#[test]
fn jsonpath_singular_query_errata_8343_8352_and_strict_grammar() {
    // Reject leading/trailing whitespace, empty [], trailing comma, -0 index, leading zeros, dot-space.
    for bad in [
        " $",
        "$ ",
        "$[]",
        "$[0,]",
        "$[-0]",
        "$[01]",
        "$. a",
        "$.. a",
        "$[?@.a == 1 &&]",
        "$[?1]",                       // bare literal not allowed as test-expr
        "$[?true]",                    // bare boolean literal not allowed as test-expr
        "$[?!true]",                   // cannot negate keyword literal
        "$[?length(@.a)]",             // ValueType function cannot be bare test-expr
        "$[?!length(@.a)]",            // ValueType function cannot be negated
        "$[?match(@.a, 'x') == true]", // LogicalType function cannot be in comparison
        "$[?count (@.a) == 1]",        // no space between func name and '('
        "$[?@.* == 1]",                // non-singular query in comparison
        "$[?@..a == 1]",               // non-singular descendant in comparison
        "$[?@[ 'a' ] == 1]",           // whitespace inside brackets breaks singular-query rule!
        "$[?@[0:1] == 1]",             // slice is non-singular
        "$[?!@.a == 1]",               // cannot negate comparison without parens
        "$['\\uD800']",                // lone high surrogate
        "$['\\\"']",                   // \" invalid inside single quotes
        "$[\"\\'\"]",                  // \' invalid inside double quotes
    ] {
        assert!(
            jsonpath::compile(bad, &Default::default()).is_err(),
            "expected RFC 9535 compile error for: {bad}"
        );
    }

    // Valid per RFC 9535 & Errata 8343/8352:
    for good in [
        "$[ 'a' ]",                    // whitespace inside brackets valid outside singular-query
        "$[?@['a'] == 1]",             // singular query without bracket whitespace
        "$[?!(@.a == 1)]",             // Erratum 8343: negated parenthesized comparison
        "$[?!@.a]",                    // negated existence test
        "$[?!match(@.a, 'foo')]",      // negated LogicalType function
        "$[?count(@.*) == 2]",         // NodesType arg to count()
        "$[?value(@.a) == 1]",         // NodesType arg to value()
        "$[?length(@.a) == 3]",        // singular query promoted to ValueType
        "$[?@.a == -0]",               // -0 IS valid as filter number literal
        "$[?match(@.a, '[unclosed')]", // invalid I-Regexp compiles cleanly -> LogicalFalse!
    ] {
        assert!(
            jsonpath::compile(good, &Default::default()).is_ok(),
            "expected valid RFC 9535 query: {good}"
        );
    }
}

#[test]
fn jsonpath_nothing_vs_null_functions_iregexp_and_normalized_paths() {
    let src = br#"{
        "items": [
            {"id": "a", "v": null, "s": "caf\u00e9", "t": "^abc$"},
            {"id": "b", "s": "line1\nline2", "t": "123"},
            {"id": "c", "v": [1, 2], "s": "Hello World", "t": "abc"}
        ],
        "nested": {"a'b": {"c\\d": [10, 20]}}
    }"#;
    let tape = json::build(src, stury::formats::json::ParseOptions::default()).unwrap();

    // Nothing != null, Nothing == Nothing, all 5 §2.4 functions, and RFC 9485 I-Regexp.
    for (q, want) in [
        ("$.items[?@.v == null].id", vec!["a"]),
        ("$.items[?@.v == @.missing].id", vec!["b"]),
        ("$.items[?@.v != null].id", vec!["b", "c"]),
        ("$.items[?length(@.s) == 4].id", vec!["a"]), // "café" = 4 chars
        ("$.items[?length(@.v) == 2].id", vec!["c"]),
        ("$.items[?count(@.v[*]) == 2].id", vec!["c"]),
        ("$.items[?value(@.v[0]) == 1].id", vec!["c"]),
        (r#"$.items[?match(@.t, "^abc$")].id"#, vec!["a"]), // literal "^abc$", NOT "abc"
        (r#"$.items[?match(@.s, "line1.line2")].id"#, vec![]),
        (r#"$.items[?match(@.t, "\\p{Nd}+")].id"#, vec!["b"]),
        (r#"$.items[?search(@.s, "World")].id"#, vec!["c"]),
        (r#"$.items[?match(@.t, "\\d+")].id"#, vec![]), // invalid I-Regexp -> LogicalFalse
    ] {
        assert_eq!(jp_vals(&tape, q), want, "{q}");
    }
    assert!(!is_valid_iregexp(r"\d+"));
    assert!(is_valid_iregexp(r"\p{Lu}[a-z]+"));

    // Linear-time Thompson NFA: pathological pattern must not hang or blow up!
    let evil_tape = json::build(
        br#"{"s": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!"}"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    assert!(jp_vals(&evil_tape, r#"$[?match(@.s, "(a+)+b")]"#).is_empty());

    // RFC 9535 §2.7 normalized path escaping.
    let p_norm = jsonpath::compile(
        "$.nested..[1]",
        &jsonpath::JsonPathOptions {
            track_normalized_paths: true,
            ..Default::default()
        },
    )
    .unwrap();
    let res = eval_plan(&TapeIndex::new(&tape), &p_norm, &NavOptions::default()).unwrap();
    assert_eq!(
        res.normalized_paths,
        vec![r#"$['nested']['a\'b']['c\\d'][1]"#]
    );
}

#[test]
fn jsonpath_multi_step_filter_duplicate_keys_parity() {
    let dup = br#"[{"a":{"x":1},"a":{"b":2}},{"a":{"b":2},"a":{"b":2}},{"a":{"b":3}}]"#;
    let mut tape = json::build(dup, stury::formats::json::ParseOptions::default()).unwrap();

    for hashed in [false, true] {
        if hashed {
            tape.ensure_key_hashes();
        }
        // Existence test must inspect later duplicate `"a"` members instead of breaking on the first.
        let p_exist = jsonpath::compile("$[?@.a.b]", &Default::default()).unwrap();
        let p_exist_slow =
            jsonpath::compile(r#"$[?@["a","nonexistent"]["b"]]"#, &Default::default()).unwrap();
        assert_eq!(
            eval_nodes(&tape, &p_exist).unwrap(),
            eval_nodes(&tape, &p_exist_slow).unwrap()
        );
        assert_eq!(eval_nodes(&tape, &p_exist).unwrap().len(), 3);

        // Singular comparison must fall back when an intermediate key is duplicated:
        // item 0 yields exactly 1 `.a.b` node (`2`) -> match;
        // item 1 yields 2 `.a.b` nodes (`[2, 2]`) -> Nothing -> no match;
        // item 2 yields 1 `.a.b` node (`3`) -> != 2 -> no match.
        let p_cmp = jsonpath::compile("$[?@.a.b == 2]", &Default::default()).unwrap();
        let p_cnt = jsonpath::compile(
            "$[?count(@.a.b) == 1 && value(@.a.b) == 2]",
            &Default::default(),
        )
        .unwrap();
        let got = eval_nodes(&tape, &p_cmp).unwrap();
        assert_eq!(got, eval_nodes(&tape, &p_cnt).unwrap());
        assert_eq!(got.len(), 1);
    }
}

// ================================================================================================
// 2. W3C XPath 1.0 Conformance
// ================================================================================================

#[test]
fn xpath_all_13_axes_attr_ns_traps_and_doc_order() {
    let xml = r#"<?xml version="1.0"?>
<?pi-a hello?>
<!-- top comment -->
<root xmlns="http://ex.org/def" xmlns:p="http://ex.org/p" id="r">
  <p:item id="i1" p:k="v1">first<sub id="s1">10</sub></p:item>
  <!-- mid -->
  <p:item id="i2" xmlns="" xmlns:p="http://ex.org/p2"><plain id="s2">20</plain></p:item>
  <p:item id="i3">30</p:item>
</root>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();
    let idx = TapeIndex::new(&tape);

    let opts = xpath::XPathOptions {
        namespaces: vec![
            (String::from("d"), String::from("http://ex.org/def")),
            (String::from("p"), String::from("http://ex.org/p")),
            (String::from("p2"), String::from("http://ex.org/p2")),
        ],
        ..Default::default()
    };

    // Child, descendant, namespace-aware QName, shadowed prefix, attr/ns axis traps, & siblings.
    for (q, want) in [
        ("/d:root/p:item", vec!["i1", "i3"]),
        ("/d:root/p2:item", vec!["i2"]),
        ("//plain", vec!["s2"]),
        // CRITICAL XPath trap #1 & #2: `following::*` from Attr/NS starts at `first_content(owner_elem)`!
        (
            "//p:item[@id='i1']/@id/following::*",
            vec!["s1", "i2", "s2", "i3"],
        ),
        (
            "//p:item[@id='i1']/namespace::xml/following::*",
            vec!["s1", "i2", "s2", "i3"],
        ),
        // CRITICAL XPath trap #3: `parent::*` of Attr/NS is owning Element!
        ("//p:item[@id='i1']/@id/parent::*", vec!["i1"]),
        ("//p:item[@id='i1']/namespace::xml/parent::*", vec!["i1"]),
        // CRITICAL XPath trap #4: `preceding::*` of Attr excludes owner_elem and ancestors!
        (
            "//p:item[@id='i3']/@id/preceding::*",
            vec!["i1", "s1", "i2", "s2"],
        ),
        // `preceding-sibling::*[1]`, `following-sibling::*`, `ancestor::*[1]`.
        ("//p:item[@id='i3']/preceding-sibling::*[1]", vec!["i2"]),
        ("//p:item[@id='i1']/following-sibling::*", vec!["i2", "i3"]),
        ("//plain/ancestor::*[1]", vec!["i2"]),
    ] {
        assert_eq!(xp_ids_opts(&tape, q, &opts), want, "{q}");
    }

    // Rightmost-Spine Climbing `prev_sibling` unit verification directly on TapeIndex!
    let p2 = xpath::compile("/d:root/p2:item", &opts).unwrap();
    let i2_handle = eval_nodes(&tape, &p2).unwrap()[0];
    let i3_handle =
        eval_nodes(&tape, &xpath::compile("//p:item[@id='i3']", &opts).unwrap()).unwrap()[0];
    assert_eq!(idx.prev_sibling(i3_handle), Some(i2_handle));

    // Virtual namespace axis: implicit `xml` binding + shadowed `p` binding + single-u64 W3C doc order!
    let p_order = xpath::compile(
        "//p:item[@id='i1']/* | //p:item[@id='i1']/@id | //p:item[@id='i1']/namespace::xml | //p:item[@id='i1']",
        &opts,
    )
    .unwrap();
    let res = eval_plan(&idx, &p_order, &NavOptions::default()).unwrap();
    let ordered = res.value.as_nodes().unwrap();
    assert_eq!(ordered.len(), 4);
    assert_eq!(
        tape.nodes()[ordered[0] as usize].kind(),
        Some(NodeKind::Element)
    ); // owner elem first
    assert!(is_vns(ordered[1])); // virtual namespace second
    assert_eq!(
        tape.nodes()[ordered[2] as usize].kind(),
        Some(NodeKind::Attr)
    ); // attribute third
    assert_eq!(
        tape.nodes()[ordered[3] as usize].kind(),
        Some(NodeKind::Element)
    ); // child element fourth

    // Comments and processing instructions.
    let p_pi = xpath::compile("/processing-instruction('pi-a')", &Default::default()).unwrap();
    let pi_nodes = eval_nodes(&tape, &p_pi).unwrap();
    assert_eq!(pi_nodes.len(), 1);
    assert_eq!(idx.xpath_string_value(pi_nodes[0]), "hello");

    let p_comm = xpath::compile("//comment()", &Default::default()).unwrap();
    assert_eq!(eval_nodes(&tape, &p_comm).unwrap().len(), 2);
}

#[test]
fn xpath_all_27_functions_ieee_rules_existential_cmp_and_disambiguation() {
    let xml = r#"<doc xml:lang="en-US">
        <ul id="u1"><li id="a">10</li><li id="b">20</li></ul>
        <ul id="u2"><li id="c">30</li><li id="d">40</li></ul>
        <div id="d1"><mod><and><or>ok</or></and></mod></div>
        <mix id="m">  hello   world  </mix>
    </doc>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();

    let eval_num = |q: &str| -> f64 {
        match xp_eval(&tape, q) {
            NavValue::Number(n) => n,
            other => panic!("expected Number for `{q}`, got {other:?}"),
        }
    };
    let eval_str = |q: &str| -> String {
        match xp_eval(&tape, q) {
            NavValue::String(s) => s,
            other => panic!("expected String for `{q}`, got {other:?}"),
        }
    };
    let eval_bool = |q: &str| -> bool {
        match xp_eval(&tape, q) {
            NavValue::Boolean(b) => b,
            other => panic!("expected Boolean for `{q}`, got {other:?}"),
        }
    };

    // Per-parent `//ul/li[1]`, global `(//ul/li)[1]`, `last()`/`position()`, `id()`, `lang()`, ASTA.
    for (q, want) in [
        ("//ul/li[1]", vec!["a", "c"]),
        ("(//ul/li)[1]", vec!["a"]),
        ("//ul/li[position() = last()]", vec!["b", "d"]),
        ("id('b d')", vec!["b", "d"]),
        ("//mix[lang('en')]", vec!["m"]),
        ("//mix[lang('fr')]", vec![]),
        ("//doc//ul//li", vec!["a", "b", "c", "d"]),
        ("/doc/ul/li", vec!["a", "b", "c", "d"]),
    ] {
        assert_eq!(xp_ids(&tape, q), want, "{q}");
    }

    // Existential node-set & boolean comparisons.
    for (q, want) in [
        ("//li = '10'", true),
        ("//li != '10'", true),
        ("//li > 35", true),
        ("//li > 50", false),
        ("starts-with('stury', 'stu')", true),
        ("contains('stury', 'ur')", true),
        ("boolean(//li) and not(false()) and true()", true),
    ] {
        assert_eq!(eval_bool(q), want, "{q}");
    }

    // Numeric functions: count, sum, number, floor, ceiling, round (-0.5 -> -0.0!).
    for (q, want) in [
        ("count(//li)", 4.0),
        ("sum(//li)", 100.0),
        ("number('  -42.5  ')", -42.5),
        ("floor(2.9)", 2.0),
        ("floor(-2.1)", -3.0),
        ("ceiling(2.1)", 3.0),
        ("round(-1.5)", -1.0),
        ("round(0.5)", 1.0),
        ("string-length('café')", 4.0),
    ] {
        assert_eq!(eval_num(q), want, "{q}");
    }
    assert!(eval_num("number('1e5')").is_nan());
    let r_neg_half = eval_num("round(-0.5)");
    assert_eq!(r_neg_half, 0.0);
    assert!(
        r_neg_half.is_sign_negative(),
        "XPath round(-0.5) must be -0.0"
    );

    // String & name functions + lexical disambiguation (`/doc/div/mod/and/or`).
    for (q, want) in [
        ("string(/doc/div/mod/and/or)", "ok"),
        ("concat('a', '-', 'b', 'c')", "a-bc"),
        ("substring-before('a:b:c', ':')", "a"),
        ("substring-after('a:b:c', ':')", "b:c"),
        ("substring('12345', 1.5, 2.6)", "234"),
        ("substring('12345', 0, 3)", "12"),
        ("substring('12345', 0 div 0, 3)", ""),
        ("substring('12345', 1, 0 div 0)", ""),
        ("substring('12345', -42, 1 div 0)", "12345"),
        ("substring('12345', -1 div 0, 1 div 0)", ""),
        ("normalize-space(//mix)", "hello world"),
        ("translate('--aaa--', 'abc-', 'ABC')", "AAA"),
        ("local-name(/doc)", "doc"),
        ("name(/doc)", "doc"),
        ("namespace-uri(/doc)", ""),
    ] {
        assert_eq!(eval_str(q), want, "{q}");
    }
}

// ================================================================================================
// 3. CSS Selectors Level 4 Conformance
// ================================================================================================

#[test]
fn css4_combinators_attrs_46_html_ci_pseudo_and_pup_suffix() {
    let xml = r#"<html id="root">
        <body id="b">
            <div id="d1" class="card featured" data-role="Hero" type="SUBMIT" lang="en-US">
                <span id="s1">   <!-- comment --> </span>
                <p id="p1" class="lead">Hello world</p>
                <p id="p2" class="note">Second</p>
                <span id="s2">non-empty</span>
            </div>
            <form id="f1">
                <input id="cb1" type="checkbox" checked="checked"/>
                <input id="cb2" type="checkbox" disabled="disabled"/>
                <button id="btn1">Go</button>
            </form>
        </body>
    </html>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();

    // Combinators, attribute operators (46 HTML CI attrs + i/s flags), structural, logical, form & content pseudos.
    for (q, want) in [
        ("div > p", vec!["p1", "p2"]),
        ("span + p", vec!["p1"]),
        ("span ~ p", vec!["p1", "p2"]),
        ("p + span", vec!["s2"]),
        ("[type]", vec!["d1", "cb1", "cb2"]),
        ("[type=submit]", vec!["d1"]),
        ("[type=submit s]", vec![]),
        ("[data-role=hero]", vec![]),
        ("[data-role=hero i]", vec!["d1"]),
        ("[class~=featured]", vec!["d1"]),
        ("[lang|=en]", vec!["d1"]),
        ("[data-role^=He]", vec!["d1"]),
        ("[data-role$=ro]", vec!["d1"]),
        ("[data-role*=er]", vec!["d1"]),
        (":root", vec!["root"]),
        ("div > :empty", vec!["s1"]),
        ("div > :first-child", vec!["s1"]),
        ("div > :last-child", vec!["s2"]),
        ("div > :nth-child(2n of p)", vec!["p2"]),
        ("div > :nth-last-child(1 of span)", vec!["s2"]),
        ("div > :nth-of-type(2)", vec!["p2", "s2"]),
        ("div > :is(p.lead, span:not(:empty))", vec!["p1", "s2"]),
        ("div > :where(p):not(.note)", vec!["p1"]),
        (":checked", vec!["cb1"]),
        (":disabled", vec!["cb2"]),
        (":enabled", vec!["cb1", "btn1"]),
        ("p:contains('Hello')", vec!["p1"]),
    ] {
        assert_eq!(css_ids(&tape, q), want, "{q}");
    }

    // Quirks mode `.class` / `#id` case-insensitivity.
    let q_opts = css::CssOptions {
        quirks_mode: true,
        ..Default::default()
    };
    assert_eq!(css_ids_opts(&tape, ".FEATURED", &q_opts), vec!["d1"]);

    // `pup` display suffixes.
    for (q, want) in [
        ("div > p json{}", DisplaySuffix::Json),
        ("div > p text{}", DisplaySuffix::Text),
        ("div > p html{}", DisplaySuffix::Html),
        ("div > p attr{class}", DisplaySuffix::Attr("class".into())),
    ] {
        assert_eq!(
            css::compile(q, &Default::default()).unwrap().display_suffix,
            want,
            "{q}"
        );
    }
}

#[test]
fn css4_all_has_scopes_and_deep_linear_time() {
    let xml = r#"<root id="r">
        <a id="a1"><b id="b1"><c id="c1"/></b></a>
        <a id="a2"><x id="x1"><c id="c2"/></x></a>
        <a id="a3"/>
        <d id="d1"/>
        <e id="e1"><f id="f1"/></e>
        <g id="g1"/>
    </root>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();

    for (q, want) in [
        ("a:has(c)", vec!["a1", "a2"]),
        ("a:has(> b)", vec!["a1"]),
        ("a:has(+ d)", vec!["a3"]),
        ("d:has(+ e f)", vec!["d1"]),
        ("a:has(~ g)", vec!["a1", "a2", "a3"]),
        ("a:has(~ e f)", vec!["a1", "a2", "a3"]),
    ] {
        assert_eq!(css_ids(&tape, q), want, "{q}");
    }

    // Deep nested tree + wide sibling linear-time test: Reverse-Preorder Sibling-Folding Stack
    // Automaton resolves `div:has(span)` and `p:has(~ span)` in O(N) with <= depth + 1 frames!
    let depth = 128usize;
    let width = 1_000usize;
    let mut deep = String::with_capacity(depth * 12 + width * 8 + 64);
    deep.push_str("<root>");
    for _ in 0..depth {
        deep.push_str("<div>");
    }
    deep.push_str("<span/>");
    for _ in 0..depth {
        deep.push_str("</div>");
    }
    for _ in 0..width {
        deep.push_str("<p/>");
    }
    deep.push_str("<span/>");
    deep.push_str("</root>");
    let deep_cst = parse_xml(&deep);
    let (deep_tape, _, _) = project_xml_tape(&deep_cst).unwrap();
    assert_eq!(
        eval_nodes(
            &deep_tape,
            &css::compile("div:has(span)", &Default::default()).unwrap()
        )
        .unwrap()
        .len(),
        depth
    );
    assert_eq!(
        eval_nodes(
            &deep_tape,
            &css::compile("p:has(~ span)", &Default::default()).unwrap()
        )
        .unwrap()
        .len(),
        width
    );
}

#[test]
fn css4_namespaces_complex_is_not_and_element_view() {
    let xml = r#"<r xmlns="http://ex.org/a" xmlns:s="http://ex.org/svg">
        <s:rect id="r1" width="10"/>
        <box id="b1" xmlns=""><solo id="u1">text</solo></box>
    </r>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();

    let opts = css::CssOptions {
        namespaces: vec![
            (String::from("svg"), String::from("http://ex.org/svg")),
            (String::from("a"), String::from("http://ex.org/a")),
        ],
        html_mode: false,
        ..Default::default()
    };

    for (q, want) in [
        ("svg|rect", vec!["r1"]),
        ("*|rect", vec!["r1"]),
        ("|box", vec!["b1"]),
        ("a|r > |box > :only-child", vec!["u1"]),
        (":is(|box > |solo)", vec!["u1"]),
    ] {
        assert_eq!(css_ids_opts(&tape, q, &opts), want, "{q}");
    }

    // Verify ElementView trait methods directly on projected tape.
    let r1 = eval_nodes(&tape, &css::compile("svg|rect", &opts).unwrap()).unwrap()[0];
    let view = TapeElementView::new(&tape, r1);
    assert_eq!(view.tag_qname(), b"s:rect");
    assert_eq!(view.local_name(), b"rect");
    assert_eq!(view.ns_uri(), b"http://ex.org/svg");
    assert_eq!(view.attr_value(b"width", false), Some(b"10".as_slice()));
    assert!(view.is_empty_element());
}

// ================================================================================================
// 4. UTF-8 Boundaries, Arithmetic Bounds, Ordering, Semantics, and Complexity Guarantees
// ================================================================================================

#[test]
fn css_multibyte_utf8_display_suffix_and_nth_child_extreme_bounds() {
    // Multi-byte UTF-8 characters preceding `{...}` must slice on char boundaries.
    for q in [
        "դ7{}}}}}}",
        "日本語{}",
        "étext{}",
        "div > café text{}",
        "a/* 日本語 */ > b",
        "p:contains(日本語)",
    ] {
        let _ = css::compile(q, &Default::default());
    }
    let ok = css::compile("café text{}", &Default::default()).unwrap();
    assert_eq!(ok.display_suffix, DisplaySuffix::Text);

    // Extreme An+B values (including `i32::MIN` and `-1n-2147483647`) must never overflow or panic.
    let xml = r#"<root><a id="a1"/><a id="a2"/><a id="a3"/></root>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();

    for sel in [
        "a:nth-child(-1n-2147483647)",
        "a:nth-child(1n-2147483647)",
        "a:nth-child(-1n+2147483647)",
        "a:nth-child(-2147483647n-2147483647)",
        "a:nth-child(0n-2147483647)",
    ] {
        let plan = css::compile(sel, &Default::default()).unwrap();
        let _ = eval_nodes(&tape, &plan).unwrap();
    }

    // Direct IR check covering exact `i32::MIN` with `a = -1`.
    let extreme = NavPlan::with_ops(
        NavDialect::Css,
        vec![
            NavOp::Root,
            NavOp::Step {
                axis: NavAxis::Descendant,
                test: NodeTest::element(None, true, Some(String::from("a")), true),
            },
            NavOp::Filter(NavPred::CssPseudo(CssPseudo::NthChild {
                a: -1,
                b: i32::MIN,
                from_end: false,
                of_filter: None,
            })),
        ],
    );
    assert!(eval_nodes(&tape, &extreme).unwrap().is_empty());
}

#[test]
fn xpath_id_in_paths_unions_predicates_xml_id_and_unary_minus_depth() {
    let xml = r#"<doc>
        <ul id="u1"><li id="a">1</li><li id="b">2</li></ul>
        <ul id="other" xml:id="u2"><li id="c">3</li></ul>
    </doc>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();

    for (q, want) in [
        ("id('u1')/li", vec!["a", "b"]),
        ("id('b') | id('a')", vec!["a", "b"]),
        ("id('a b')[1]", vec!["a"]),
        // Non-matching `id` attribute must not shadow a matching `xml:id`.
        ("id('u2')/li", vec!["c"]),
    ] {
        assert_eq!(xp_ids(&tape, q), want, "{q}");
    }
    assert_eq!(xp_eval(&tape, "count(id('u1')/li)"), NavValue::Number(2.0));

    // Non-node-set EvalExpr inside a multi-step path returns `NavError::TypeError`.
    let bad_path = NavPlan::with_ops(
        NavDialect::XPath,
        vec![
            NavOp::EvalExpr(NavPred::Number(1.0)),
            NavOp::Step {
                axis: NavAxis::Child,
                test: NodeTest::Any,
            },
        ],
    );
    assert!(matches!(
        eval_nodes(&tape, &bad_path),
        Err(NavError::TypeError(_))
    ));

    // Unary `-` parses iteratively and enforces `max_depth` without stack overflow.
    let deep_neg = format!("{}1", "-".repeat(100_000));
    let err = xpath::compile(&deep_neg, &Default::default()).unwrap_err();
    assert_eq!(err.kind, CompileErrorKind::Depth);
    assert_eq!(xp_eval(&tape, "---5"), NavValue::Number(-5.0));
}

#[test]
fn jsonpath_multi_selector_order_duplicate_key_deep_eq_and_iregexp_unicat() {
    // RFC 9535 §2.5.1.2: node-major selector ordering matches `compile_with_paths`.
    let arr = br#"[{"a":1,"b":2},{"a":3,"b":4}]"#;
    let tape = json::build(arr, stury::formats::json::ParseOptions::default()).unwrap();
    let p_plain = jsonpath::compile("$[*]['a', 'b']", &Default::default()).unwrap();
    let p_paths = jsonpath::compile(
        "$[*]['a', 'b']",
        &jsonpath::JsonPathOptions {
            track_normalized_paths: true,
            ..Default::default()
        },
    )
    .unwrap();
    let plain_vals = json_vals_as_strings(&tape, &eval_nodes(&tape, &p_plain).unwrap());
    let path_res = eval_plan(&TapeIndex::new(&tape), &p_paths, &NavOptions::default()).unwrap();
    let path_vals = json_vals_as_strings(&tape, path_res.value.as_nodes().unwrap());
    assert_eq!(plain_vals, vec!["1", "2", "3", "4"]);
    assert_eq!(path_vals, plain_vals);
    assert_eq!(
        path_res.normalized_paths,
        vec!["$[0]['a']", "$[0]['b']", "$[1]['a']", "$[1]['b']"]
    );

    // Deep object equality with duplicate keys compares resolved unique key-value sets.
    let dup_src = br#"[
        {"lhs": {"x": 1, "x": 1}, "rhs": {"x": 1, "y": 2}},
        {"lhs": {"x": 1, "x": 2}, "rhs": {"x": 2}},
        {"lhs": {"x": 1, "x": 2}, "rhs": {"x": 2, "x": 1}}
    ]"#;
    let dup_tape = json::build(dup_src, stury::formats::json::ParseOptions::default()).unwrap();
    let eq_q = jsonpath::compile("$[?@.lhs == @.rhs]", &Default::default()).unwrap();
    let eq_hits = eval_nodes(&dup_tape, &eq_q).unwrap();
    assert_eq!(eq_hits.len(), 1);
    let idx_hit = eval_plan(
        &TapeIndex::new(&dup_tape),
        &jsonpath::compile(
            "$[?@.lhs == @.rhs]",
            &jsonpath::JsonPathOptions {
                track_normalized_paths: true,
                ..Default::default()
            },
        )
        .unwrap(),
        &NavOptions::default(),
    )
    .unwrap();
    assert_eq!(idx_hit.normalized_paths, vec!["$[1]"]);

    // Exact RFC 9485 Unicode General Category matching across scripts and unassigned slots.
    assert!(IRegexp::compile(r"\p{Nl}").unwrap().is_full_match("Ⅰ"));
    assert!(!IRegexp::compile(r"\p{Nd}").unwrap().is_full_match("Ⅰ"));
    assert!(IRegexp::compile(r"\p{Mc}").unwrap().is_full_match("ा"));
    assert!(!IRegexp::compile(r"\p{Mn}").unwrap().is_full_match("ा"));
    assert!(IRegexp::compile(r"\p{Lm}").unwrap().is_full_match("ʰ"));
    assert!(IRegexp::compile(r"\p{Nd}+").unwrap().is_full_match("๕৫09"));
    assert!(
        IRegexp::compile(r"\p{Cn}")
            .unwrap()
            .is_full_match("\u{0378}")
    );
    assert!(
        IRegexp::compile(r"\P{L}")
            .unwrap()
            .is_full_match("\u{0378}")
    );
    assert!(
        IRegexp::compile(r"\p{Co}")
            .unwrap()
            .is_full_match("\u{E000}")
    );

    // Quantifiers above 256 compile within `MAX_NFA_STATES`; excessive states reject cleanly.
    let re300 = IRegexp::compile("a{300}").unwrap();
    assert!(re300.is_full_match(&"a".repeat(300)));
    assert!(!re300.is_full_match(&"a".repeat(299)));
    assert!(IRegexp::compile("a{5000}").is_none());
    assert!(IRegexp::compile("(){1000000}").unwrap().is_full_match(""));

    // Cached regex compilation across thousands of items.
    let mut big = String::from("[");
    for i in 0..2_000 {
        if i > 0 {
            big.push(',');
        }
        if i % 2 == 0 {
            big.push_str(r#"{"x":"alpha"}"#);
        } else {
            big.push_str(r#"{"x":"123"}"#);
        }
    }
    big.push(']');
    let big_tape = json::build(
        big.as_bytes(),
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    let re_q = jsonpath::compile(r#"$[?match(@.x, "[a-z]+")]"#, &Default::default()).unwrap();
    assert_eq!(eval_nodes(&big_tape, &re_q).unwrap().len(), 1_000);
}

#[test]
fn css_html_mode_class_id_optgroup_disabled_and_custom_plan_invariants() {
    // Uppercase CLASS/ID attributes match in HTML mode and stay case-sensitive in XML mode.
    let xml = r#"<root>
        <div CLASS="card primary" ID="d1"/>
        <select>
            <optgroup disabled="disabled">
                <option id="o1">One</option>
            </optgroup>
            <optgroup>
                <option id="o2">Two</option>
            </optgroup>
        </select>
    </root>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();

    assert_eq!(
        eval_nodes(&tape, &css::compile(".card", &Default::default()).unwrap())
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        eval_nodes(&tape, &css::compile("#d1", &Default::default()).unwrap())
            .unwrap()
            .len(),
        1
    );

    let xml_opts = css::CssOptions {
        html_mode: false,
        ..Default::default()
    };
    assert!(
        eval_nodes(&tape, &css::compile(".card", &xml_opts).unwrap())
            .unwrap()
            .is_empty()
    );
    assert!(
        eval_nodes(&tape, &css::compile("#d1", &xml_opts).unwrap())
            .unwrap()
            .is_empty()
    );

    // `[*|HREF]` folds ASCII case for unnamespaced attributes on HTML elements, while keeping
    // namespaced attributes (`xlink:href`) case-sensitive.
    let ns_attr_xml = r#"<root xmlns:xlink="http://www.w3.org/1999/xlink">
        <a id="a1" href="/x"/>
        <a id="a2" xlink:href="/y"/>
    </root>"#;
    let ns_attr_cst = parse_xml(ns_attr_xml);
    let (ns_attr_tape, _, _) = project_xml_tape(&ns_attr_cst).unwrap();
    assert_eq!(css_ids(&ns_attr_tape, "[*|HREF]"), vec!["a1"]);
    assert_eq!(css_ids(&ns_attr_tape, "[*|href]"), vec!["a1", "a2"]);

    // `[*|type="TEXT"]` folds value case only for unnamespaced HTML attributes, keeping
    // namespaced attributes (`xlink:type="text"`) case-sensitive, and stays case-sensitive
    // when `html_mode: false` even on XHTML elements.
    let ns_type_xml = r#"<root xmlns:xlink="http://www.w3.org/1999/xlink">
        <a id="a1" xlink:type="text"/>
        <input id="i1" type="text"/>
        <input xmlns="http://www.w3.org/1999/xhtml" id="x1" type="text"/>
    </root>"#;
    let ns_type_cst = parse_xml(ns_type_xml);
    let (ns_type_tape, _, _) = project_xml_tape(&ns_type_cst).unwrap();
    assert_eq!(
        css_ids(&ns_type_tape, r#"[*|type="TEXT"]"#),
        vec!["i1", "x1"]
    );
    assert_eq!(
        css_ids_opts(&ns_type_tape, r#"[*|type="TEXT"]"#, &xml_opts),
        Vec::<String>::new()
    );
    assert_eq!(
        css_ids(&ns_type_tape, r#"[*|type="text"]"#),
        vec!["a1", "i1", "x1"]
    );

    // `html|DIV` matches XHTML `<div>` case-insensitively while `|DIV` stays case-sensitive.
    let html_ns_xml = r#"<root>
        <div id="h1" xmlns="http://www.w3.org/1999/xhtml"/>
        <div id="n1"/>
    </root>"#;
    let html_ns_cst = parse_xml(html_ns_xml);
    let (html_ns_tape, _, _) = project_xml_tape(&html_ns_cst).unwrap();
    let html_ns_opts = css::CssOptions {
        namespaces: vec![(
            String::from("html"),
            String::from("http://www.w3.org/1999/xhtml"),
        )],
        ..Default::default()
    };
    assert_eq!(
        css_ids_opts(&html_ns_tape, "html|DIV", &html_ns_opts),
        vec!["h1"]
    );
    assert!(css_ids_opts(&html_ns_tape, "|DIV", &html_ns_opts).is_empty());

    // `<option>` inside `<optgroup disabled>` matches `:disabled` and not `:enabled`.
    assert_eq!(css_ids(&tape, "option:disabled"), vec!["o1"]);
    assert_eq!(css_ids(&tape, "option:enabled"), vec!["o2"]);

    // Custom `RelativeHas` with a single `NavAxis::Child` step respects its axis (grandparent match).
    let tree = r#"<r id="r"><a id="a1"><b id="b1"><c id="c1"/></b></a></r>"#;
    let tree_cst = parse_xml(tree);
    let (tree_tape, _, _) = project_xml_tape(&tree_cst).unwrap();
    let custom_has = NavPlan::with_ops(
        NavDialect::Css,
        vec![
            NavOp::Root,
            NavOp::Step {
                axis: NavAxis::Descendant,
                test: NodeTest::element(None, true, None, true),
            },
            NavOp::RelativeHas {
                scope: HasScope::Child,
                sub: NavPlan::with_ops(
                    NavDialect::Css,
                    vec![NavOp::Step {
                        axis: NavAxis::Child,
                        test: NodeTest::element(None, true, Some(String::from("c")), true),
                    }],
                ),
            },
        ],
    );
    assert_eq!(
        elem_ids(&tree_tape, &eval_nodes(&tree_tape, &custom_has).unwrap()),
        vec!["a1"]
    );

    // Empty intermediate node-set followed by `NavOp::Root` (directly or via `Union`) resets to root.
    let reset_plan = NavPlan::with_ops(
        NavDialect::XPath,
        vec![
            NavOp::Step {
                axis: NavAxis::Child,
                test: NodeTest::element(None, false, Some(String::from("missing")), false),
            },
            NavOp::Union(vec![NavPlan::with_ops(
                NavDialect::XPath,
                vec![
                    NavOp::Root,
                    NavOp::Step {
                        axis: NavAxis::Descendant,
                        test: NodeTest::element(None, false, Some(String::from("c")), false),
                    },
                ],
            )]),
        ],
    );
    assert_eq!(
        elem_ids(&tree_tape, &eval_nodes(&tree_tape, &reset_plan).unwrap()),
        vec!["c1"]
    );
}

#[test]
fn doc_order_staircase_preceding_vns_and_linear_nested_has_scaling() {
    // `DescendantOrSelf` with mixed element + attribute + virtual namespace inputs stays in W3C doc order.
    let xml = r#"<r xmlns:p="http://ex.org/p" id="r"><a id="a1" k="v"><b id="b1"/></a></r>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();
    let idx = TapeIndex::new(&tape);

    let dos_q = xpath::compile(
        "(//a | //a/@k | //a/namespace::xml)/descendant-or-self::node()",
        &Default::default(),
    )
    .unwrap();
    let dos_res = eval_plan(&idx, &dos_q, &NavOptions::default()).unwrap();
    let dos_nodes = dos_res.value.as_nodes().unwrap();
    assert_eq!(dos_nodes.len(), 4);
    for pair in dos_nodes.windows(2) {
        assert!(
            idx.doc_order_key(pair[0]) < idx.doc_order_key(pair[1]),
            "out-of-order handles: {dos_nodes:?}"
        );
    }

    // Wide document verifying linear-time nested `:has()`, comma `:has(a, b)`, `:not(:has(...))`,
    // `preceding::*`, `preceding-sibling::*[1]`, `:is(item + item)`, and `namespace::*`.
    let n = 800usize;
    let mut wide = String::with_capacity(n * 48 + 128);
    wide.push_str(r#"<root xmlns:a="http://ex.org/a" xmlns:b="http://ex.org/b">"#);
    for i in 0..n {
        if i % 4 == 0 {
            wide.push_str("<div><p><span/></p></div>");
        } else {
            wide.push_str("<div><p/></div>");
        }
    }
    wide.push_str("<!-- c --><?pi x?><tail/></root>");
    let wide_cst = parse_xml(&wide);
    let (wide_tape, _, _) = project_xml_tape(&wide_cst).unwrap();

    // Tight step budget proves O(N) scaling (an O(N^2) or O(N^3) loop would blow past 80_000 steps).
    let tight = NavOptions {
        max_steps: 80_000,
        ..Default::default()
    };
    let nested_has = css::compile("div:has(p:has(span))", &Default::default()).unwrap();
    assert_eq!(
        eval_plan(&TapeIndex::new(&wide_tape), &nested_has, &tight)
            .unwrap()
            .value
            .as_nodes()
            .unwrap()
            .len(),
        n / 4
    );
    let comma_has = css::compile("div:has(span, b)", &Default::default()).unwrap();
    assert_eq!(
        eval_plan(&TapeIndex::new(&wide_tape), &comma_has, &tight)
            .unwrap()
            .value
            .as_nodes()
            .unwrap()
            .len(),
        n / 4
    );
    let not_has = css::compile("div:not(:has(span))", &Default::default()).unwrap();
    assert_eq!(
        eval_plan(&TapeIndex::new(&wide_tape), &not_has, &tight)
            .unwrap()
            .value
            .as_nodes()
            .unwrap()
            .len(),
        n - n / 4
    );

    // Grust Staircase `preceding::*` across all `div`s runs in O(N) and enforces `max_steps`.
    let prec_q = xpath::compile("//div/preceding::div", &Default::default()).unwrap();
    assert_eq!(
        eval_plan(&TapeIndex::new(&wide_tape), &prec_q, &tight)
            .unwrap()
            .value
            .as_nodes()
            .unwrap()
            .len(),
        n - 1
    );
    let tiny = NavOptions {
        max_steps: 20,
        ..Default::default()
    };
    assert_eq!(
        eval_plan(&TapeIndex::new(&wide_tape), &prec_q, &tiny),
        Err(NavError::StepLimitExceeded)
    );

    // Single-step `preceding-sibling::*[1]` and CSS `:is(div + div)` run via `prev_sibling` in O(N).
    let ps1 = xpath::compile("//div/preceding-sibling::*[1]", &Default::default()).unwrap();
    assert_eq!(
        eval_plan(&TapeIndex::new(&wide_tape), &ps1, &tight)
            .unwrap()
            .value
            .as_nodes()
            .unwrap()
            .len(),
        n - 1
    );
    let css_adj = css::compile(":is(div + div)", &Default::default()).unwrap();
    assert_eq!(
        eval_plan(&TapeIndex::new(&wide_tape), &css_adj, &tight)
            .unwrap()
            .value
            .as_nodes()
            .unwrap()
            .len(),
        n - 1
    );
    // Skipping comment + PI siblings backward lands on the last `div`.
    let tail_prev = xpath::compile("//tail/preceding-sibling::*[1]", &Default::default()).unwrap();
    assert_eq!(eval_nodes(&wide_tape, &tail_prev).unwrap().len(), 1);

    // Virtual namespace lookup across all elements is indexed by owner and stable across calls.
    let wide_idx = TapeIndex::new(&wide_tape);
    let ns_q = xpath::compile("//div/namespace::*", &Default::default()).unwrap();
    let ns1 = eval_plan(&wide_idx, &ns_q, &tight).unwrap();
    let ns2 = eval_plan(&wide_idx, &ns_q, &tight).unwrap();
    assert_eq!(ns1.value.as_nodes().unwrap().len(), n * 3); // xml + a + b
    assert_eq!(ns1.value, ns2.value);
}

#[test]
fn nav_ancestor_bloom_reverse_axis_last_and_unescape() {
    use stury::model::{ParseErrorKind, unescape_json_string_append};

    // 1. Ancestor bloom filter soundness: subject class inside `:is()`/`:not()` must not leak
    //    into ancestor bloom requirements, and deep CSS/XPath ancestor chains stay exact.
    let xml = r#"<root id="r">
        <div id="d1" class="a"><section class="b"><article class="c">
            <div id="hit" class="inner"><p id="p1">ok</p></div>
        </article></section></div>
        <div id="d2" class="a"><section class="x"><article class="c">
            <div id="miss" class="inner"><p id="p2">no</p></div>
        </article></section></div>
    </root>"#;
    let cst = parse_xml(xml);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();
    for (q, want) in [
        (".a .b .c div.inner", vec!["hit"]),
        ("div.inner:is(.a .b .c div.inner)", vec!["hit"]),
        ("div.inner:not(.a .b .c div.inner)", vec!["miss"]),
        ("p:is(div section article p)", vec!["p1", "p2"]),
        ("#d1 section article p", vec!["p1"]),
    ] {
        assert_eq!(css_ids(&tape, q), want, "{q}");
    }
    assert_eq!(
        xp_ids(&tape, "//p[ancestor::article/ancestor::section]"),
        vec!["p1", "p2"]
    );

    // 2. Reverse-axis `[last()]`, `[position() = last()]`, and `[1]` early-exit parity (including
    //    chained predicates, attribute/namespace origins, and strict document order).
    let list = r#"<root id="r"><g id="g1"><i id="i1" k="1"/><i id="i2" k="2"/><i id="i3" k="3"/></g><g id="g2"><i id="i4" k="4"/></g></root>"#;
    let list_cst = parse_xml(list);
    let (lt, _, _) = project_xml_tape(&list_cst).unwrap();
    for (q, want) in [
        ("//i[@id='i4']/preceding::i[last()]", vec!["i1"]),
        (
            "//i[@id='i4']/preceding::i[position() = last()]",
            vec!["i1"],
        ),
        ("//i[@id='i4']/preceding::i[1]", vec!["i3"]),
        ("//i[@id='i4']/preceding::i[last()][@k='1']", vec!["i1"]),
        ("//i[@id='i4']/preceding::i[last()][@k='9']", vec![]),
        ("//i[@id='i4']/@k/preceding::i[last()]", vec!["i1"]),
        ("//i[@id='i3']/preceding-sibling::i[last()]", vec!["i1"]),
        (
            "//i[@id='i3']/preceding-sibling::i[position() = last()]",
            vec!["i1"],
        ),
        ("//i[@id='i3']/preceding-sibling::i[1]", vec!["i2"]),
        ("//i[@id='i1']/ancestor::*[last()]", vec!["r"]),
        ("//i[@id='i1']/ancestor::*[1]", vec!["g1"]),
        ("//i[@id='i1']/ancestor-or-self::*[last()]", vec!["r"]),
        ("//i[@id='i1']/ancestor-or-self::*[1]", vec!["i1"]),
    ] {
        assert_eq!(xp_ids(&lt, q), want, "{q}");
    }

    // 3. `unescape_json_string_append`: long clean spans, dense escapes, consecutive `\uXXXX`, surrogates,
    //    and strict error parity.
    let mut out = Vec::new();
    let long_clean = b"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    out.clear();
    unescape_json_string_append(long_clean, &mut out).unwrap();
    assert_eq!(out, long_clean);
    out.clear();
    unescape_json_string_append(
        br#"pre\u0041\u00e9\u65e5\u672c\uD83D\uDE00\uD83D\uDE01\n\t\"\\\/post"#,
        &mut out,
    )
    .unwrap();
    assert_eq!(out, "preAé日本😀😁\n\t\"\\/post".as_bytes());
    unescape_json_string_append(br#"!\u0021"#, &mut out).unwrap();
    assert_eq!(out, "preAé日本😀😁\n\t\"\\/post!!".as_bytes());
    for (bad, want) in [
        (&b"abc\\"[..], ParseErrorKind::UnexpectedEof),
        (&b"\\x"[..], ParseErrorKind::InvalidEscape),
        (&b"\\u123"[..], ParseErrorKind::UnexpectedEof),
        (&b"\\u123G"[..], ParseErrorKind::InvalidUnicodeEscape),
        (&b"\\uDC00"[..], ParseErrorKind::InvalidUnicodeEscape),
        (&b"\\uD83D"[..], ParseErrorKind::UnexpectedEof),
        (&b"\\uD83D\\u12"[..], ParseErrorKind::UnexpectedEof),
        (&b"\\uD83D\\n"[..], ParseErrorKind::InvalidUnicodeEscape),
        (&b"\\uD83D\\u0041"[..], ParseErrorKind::InvalidUnicodeEscape),
        (&b"\\uD83Dabc"[..], ParseErrorKind::InvalidUnicodeEscape),
    ] {
        out.clear();
        assert_eq!(
            unescape_json_string_append(bad, &mut out),
            Err(want),
            "{bad:?}"
        );
    }
}

#[cfg(feature = "query-core")]
#[test]
fn nav_languages_host_cross_language_embeds_and_guardrails() {
    use stury::formats::json as fjson;
    use stury::model::columnar::ScalarValue;
    use stury::ops::query::QueryEngine;

    let eng = QueryEngine::new();
    let json = br#"{
        "items": [
            {"name": "alpha", "a": 2, "b": 3, "code": "AB-12", "k": "x", "v": 10},
            {"name": "beta",  "a": 1, "b": 1, "code": "bad",   "k": "x", "v": 20},
            {"name": "gamma", "a": 4, "b": 1, "code": "CD-99", "k": "y", "v": 5}
        ],
        "html": "<div><script>{\"port\":8080}</script><a href=\"/ok\">go</a></div>",
        "line": "k=42"
    }"#;
    let jtape = fjson::build(json, stury::formats::json::ParseOptions::default()).unwrap();

    // 1 & 2. JSONPath trailing ~jq/~sql/~css/~peg/~sq and inline filter predicates.
    for (q, want) in [
        (
            "$.items[*] ~jq{.name}",
            vec![
                ScalarValue::Utf8("alpha".into()),
                ScalarValue::Utf8("beta".into()),
                ScalarValue::Utf8("gamma".into()),
            ],
        ),
        (
            "$.html ~css{ script text{} } ~jq{ fromjson | .port }",
            vec![ScalarValue::Int64(8080)],
        ),
        ("~sq{ input.line }", vec![ScalarValue::Utf8("k=42".into())]),
        (
            "$.items[? ~jq(@){ .a + .b } == 5].name",
            vec![
                ScalarValue::Utf8("alpha".into()),
                ScalarValue::Utf8("gamma".into()),
            ],
        ),
        (
            "$.items[? ~peg(@.code){ c <- [A-Z]+ '-' [0-9]+ }].name",
            vec![
                ScalarValue::Utf8("alpha".into()),
                ScalarValue::Utf8("gamma".into()),
            ],
        ),
    ] {
        assert_eq!(
            eval_nav_ok(
                &eng,
                &jtape,
                &jsonpath::compile(q, &Default::default()).unwrap()
            ),
            want,
            "{q}"
        );
    }

    let sql_out = eval_nav_ok(
        &eng,
        &jtape,
        &jsonpath::compile(
            "$.items[*] ~sql{ SELECT k, SUM(v) AS s FROM _ GROUP BY k ORDER BY k }",
            &Default::default(),
        )
        .unwrap(),
    );
    assert_eq!(sql_out.len(), 1);
    assert!(matches!(&sql_out[0], ScalarValue::List(rows) if rows.len() == 2));

    let peg_out = eval_nav_ok(
        &eng,
        &jtape,
        &jsonpath::compile(
            "$.line ~peg{ main <- { k: [a-z]+, '=', v: [0-9]+ :int } }",
            &Default::default(),
        )
        .unwrap(),
    );
    assert!(matches!(&peg_out[0], ScalarValue::Struct(fs) if fs.len() == 2));

    // 3. XPath inline predicates and trailing embeds
    let xml = r#"<root><item code="AB-12">hello</item><item code="bad">no</item><script>{"port":9000}</script></root>"#;
    let xcst = parse_xml(xml);
    let (xtape, _, _) = project_xml_tape(&xcst).unwrap();
    for (q, want) in [
        (
            "//item[~peg(@code){ c <- [A-Z]+ '-' [0-9]+ }]/text()",
            vec![ScalarValue::Utf8("hello".into())],
        ),
        (
            "//script/text() ~jq{ fromjson | .port }",
            vec![ScalarValue::Int64(9000)],
        ),
        (
            "~jq{ \"xp-root\" }",
            vec![ScalarValue::Utf8("xp-root".into())],
        ),
    ] {
        assert_eq!(
            eval_nav_ok(
                &eng,
                &xtape,
                &xpath::compile(q, &Default::default()).unwrap()
            ),
            want,
            "{q}"
        );
    }

    // 4. CSS trailing embeds, chains, and standalone
    let html = r#"<root><div class="card"><a class="story" href="/a">hi</a></div><script>{"port":3000}</script></root>"#;
    let hcst = parse_xml(html);
    let (htape, _, _) = project_xml_tape(&hcst).unwrap();
    for (q, want) in [
        (
            "a.story text{} ~sq{ upper(input) }",
            vec![ScalarValue::Utf8("HI".into())],
        ),
        (
            "script text{} ~jq{ fromjson | .port }",
            vec![ScalarValue::Int64(3000)],
        ),
        (
            "div.card ~css{ a attr{href} } ~sq{ upper(input) }",
            vec![ScalarValue::Utf8("/A".into())],
        ),
    ] {
        assert_eq!(
            eval_nav_ok(&eng, &htape, &css::compile(q, &Default::default()).unwrap()),
            want,
            "{q}"
        );
    }

    // 5. CSS `~` combinator/attribute/quote/comment/escape safety regressions
    for sel in [
        "h1 ~ p",
        "h1~p",
        "h1~p:first-child",
        "[class~=featured]",
        "p:has(~ span)",
        r#"a[href="~jq{x}"]"#,
        "div /* ~jq{.} */",
        r"div\~a",
    ] {
        if sel.contains("/*") || sel.contains('\\') {
            let _ = css::compile(sel, &Default::default());
        } else {
            let p = css::compile(sel, &Default::default())
                .unwrap_or_else(|e| panic!("CSS selector failed: {sel}: {e}"));
            assert!(
                p.post_embeds_slice().is_empty(),
                "must not split embed on {sel}"
            );
        }
    }

    // CSS comment containing `~jq{...}` before a real trailing embed must not split inside comment.
    let css_cmt_err = css::compile("a /* ~jq{.} */", &Default::default());
    assert!(
        css_cmt_err.is_err() || css_cmt_err.unwrap().post_embeds_slice().is_empty(),
        "commented ~jq must not become a post_embed"
    );

    // JSONPath comparison against UInt64 returned from ~jq.
    let big_tape = fjson::build(
        br#"[{"n":18446744073709551610},{"n":5}]"#,
        stury::formats::json::ParseOptions::default(),
    )
    .unwrap();
    assert_eq!(
        eval_nav_ok(
            &eng,
            &big_tape,
            &jsonpath::compile("$[? ~jq(@){ .n } == @.n].n", &Default::default()).unwrap()
        )
        .len(),
        2
    );

    // JSONPath nested embed target depth limit enforced (no stack overflow).
    let mut deep_jp = String::from("@");
    for _ in 0..150 {
        deep_jp = format!("~jq({deep_jp}){{.}}");
    }
    assert!(
        jsonpath::compile(&format!("$[?{deep_jp}]"), &Default::default()).is_err(),
        "deeply nested JSONPath embed target must hit max_depth"
    );

    // 6. Format-tag guardrail rejected across jsonpath, xpath, css
    assert!(jsonpath::compile("$.a ~json{.}", &Default::default()).is_err());
    assert!(xpath::compile("//a ~json{.}", &Default::default()).is_err());
    assert!(css::compile("a ~json{.}", &Default::default()).is_err());

    // 7. Cross-language embed depth limit enforced
    let mut nested = String::from("~jq{ . }");
    for i in 0..9 {
        nested = if i % 2 == 0 {
            format!("~jsonpath{{ $ {nested} }}")
        } else {
            format!("~jq{{ {nested} }}")
        };
    }
    let err = eng.query_jq_json(&nested, b"{}");
    assert!(
        err.is_err() || err.unwrap().error.is_some(),
        "deep alternating embed must fail"
    );
}

#[test]
fn xpath_namespace_qname_never_matches() {
    let plan = xpath::compile("//root/namespace::xml:foo", &Default::default()).unwrap();
    assert!(matches!(
        plan.ops.last(),
        Some(NavOp::Step {
            axis: NavAxis::Namespace,
            test: NodeTest::Text,
        })
    ));
    let cst = parse_xml(r#"<root xmlns:foo="urn:x"/>"#);
    let (tape, _, _) = project_xml_tape(&cst).unwrap();
    assert!(eval_nodes(&tape, &plan).unwrap().is_empty());
    assert_eq!(
        eval_nodes(
            &tape,
            &xpath::compile("//root/namespace::xml", &Default::default()).unwrap()
        )
        .unwrap()
        .len(),
        1
    );
    assert_eq!(
        eval_nodes(
            &tape,
            &xpath::compile("//root/namespace::foo", &Default::default()).unwrap()
        )
        .unwrap()
        .len(),
        1
    );
    assert!(
        eval_nodes(
            &tape,
            &xpath::compile(
                "//root/namespace::p:*",
                &xpath::XPathOptions {
                    namespaces: vec![(String::from("p"), String::from("urn:x"))],
                    ..Default::default()
                },
            )
            .unwrap()
        )
        .unwrap()
        .is_empty()
    );
    assert!(
        parse_xml_cst(
            SourceBuf::from_utf8(br#"<root xmlns:xml:foo="urn:x"/>"#.to_vec()).unwrap(),
            stury::formats::xml::MAX_XML_DEPTH
        )
        .is_err()
    );
}

#[cfg(feature = "fmt-markdown")]
#[test]
fn css_content_and_regex_functional_pseudos() {
    use stury::formats::markdown::parse_markdown;

    let md = b"# Parent\nDirect Alpha text.\n\n## Child\nNested Beta secret.\n";
    let (tape, _) = parse_markdown(
        md,
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();

    // :icontains, :direct-contains, :direct-icontains, :matches(/pattern/flags).
    for (q, want) in [
        ("section:icontains(\"ALPHA\")", 1usize),
        ("section:icontains(\"BETA\")", 2),
        ("section:direct-contains(\"Beta\")", 1),
        ("section:direct-icontains(\"alpha\")", 1),
        ("section:direct-icontains(\"beta\")", 1),
        ("h2:matches(/^child$/i)", 1),
        ("h2:matches(/^child$/)", 0),
        ("section:matches(/Alpha.+secret/s)", 1),
    ] {
        assert_eq!(
            eval_nodes(&tape, &css::compile(q, &Default::default()).unwrap())
                .unwrap()
                .len(),
            want,
            "{q}"
        );
    }

    // Invalid regex, unsupported flags, and oversized NFA fail at compile time (matching runtime limits).
    assert!(css::compile("h1:matches(/[unclosed/)", &Default::default()).is_err());
    assert!(css::compile("h1:matches(/foo/z)", &Default::default()).is_err());
    assert!(css::compile("h1:matches(/a{1000}{1000}/)", &Default::default()).is_err());
}
