use super::*;
#[cfg(feature = "cst")]
use crate::formats::yaml::cst::parse_yaml_cst;
use crate::formats::yaml::cst::{validate_yaml, validate_yaml_with_opts};
#[cfg(feature = "cst")]
use crate::model::cst::source::SourceBuf;
use alloc::format;
use alloc::string::String;
use core::fmt::Write as _;

fn opts_for(dup_policy: DuplicateKeyPolicy, limits: YamlProjectionLimits) -> YamlReadOptions {
    YamlReadOptions {
        dup_policy,
        limits,
        schema: YamlSchema::Core,
        seed: DEFAULT_YAML_SEED,
    }
}

fn opts_with_depth(
    src: &[u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
) -> YamlReadOptions {
    let mut o = YamlReadOptions::with_depth(src.len(), max_depth);
    o.dup_policy = dup_policy;
    o
}

fn opts_with_seed(
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    seed: u64,
) -> YamlReadOptions {
    YamlReadOptions {
        dup_policy,
        limits,
        schema: YamlSchema::Core,
        seed,
    }
}

fn parse_lim(
    src: &[u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
) -> Result<TreeTape<'_>, EE> {
    parse_yaml_to_tape_with_opts(src, opts_for(dup_policy, limits))
}

fn validate_lim(src: &[u8], limits: YamlProjectionLimits) -> Result<(), EE> {
    validate_yaml_with_opts(src, opts_for(DuplicateKeyPolicy::Last, limits))
}

fn for_each_lim<'a>(
    src: &'a [u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), EE>,
) -> Result<(), EE> {
    for_each_yaml_doc_tape_with_opts(src, opts_for(dup_policy, limits), on_doc)
}

#[cfg(feature = "cst")]
fn parse_cst(src: &[u8]) -> CstTree {
    parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse")
}

#[cfg(feature = "cst")]
fn assert_cst_roundtrip(src: &[u8]) {
    assert_eq!(parse_cst(src).render().as_slice(), src);
}

#[cfg(not(feature = "cst"))]
fn assert_cst_roundtrip(_src: &[u8]) {}

fn assert_all_paths_ok(
    src: &[u8],
    limits: YamlProjectionLimits,
    include_cst: bool,
    include_refuse: bool,
) {
    let label = core::str::from_utf8(src);
    assert!(
        parse_lim(src, DuplicateKeyPolicy::Last, limits).is_ok(),
        "parse must pass for {label:?}"
    );
    assert!(
        validate_lim(src, limits).is_ok(),
        "validate must pass for {label:?}"
    );
    assert!(
        for_each_lim(src, DuplicateKeyPolicy::Last, limits, |_| Ok(())).is_ok(),
        "for_each must pass for {label:?}"
    );
    if include_refuse {
        assert!(
            validate_yaml_refuse_dups_with_limits_offset(src, limits, YamlSchema::Core).is_ok(),
            "refuse_dups validate must pass for {label:?}"
        );
    }
    #[cfg(feature = "cst")]
    if include_cst {
        let tree = parse_cst(src);
        assert!(
            project_yaml_document_tape_with_opts(
                &tree,
                0,
                opts_for(DuplicateKeyPolicy::Last, limits)
            )
            .is_ok(),
            "CST projection must pass for {label:?}"
        );
    }
    #[cfg(not(feature = "cst"))]
    let _ = include_cst;
}

fn assert_all_paths_err(
    src: &[u8],
    limits: YamlProjectionLimits,
    expected: Option<EE>,
    include_cst: bool,
    include_refuse: bool,
) {
    let label = core::str::from_utf8(src);
    let check = |res: Result<(), EE>, path: &str| match expected {
        Some(exp) => assert_eq!(
            res.unwrap_err(),
            exp,
            "{path} expected {exp:?} for {label:?}"
        ),
        None => assert!(res.is_err(), "{path} expected Err for {label:?}"),
    };
    check(
        parse_lim(src, DuplicateKeyPolicy::Last, limits).map(|_| ()),
        "parse",
    );
    check(validate_lim(src, limits), "validate");
    check(
        for_each_lim(src, DuplicateKeyPolicy::Last, limits, |_| Ok(())),
        "for_each",
    );
    if include_refuse {
        check(
            validate_yaml_refuse_dups_with_limits_offset(src, limits, YamlSchema::Core)
                .map_err(|e| e.err),
            "refuse_dups",
        );
    }
    #[cfg(feature = "cst")]
    if include_cst {
        let tree = parse_cst(src);
        check(
            project_yaml_document_tape_with_opts(
                &tree,
                0,
                opts_for(DuplicateKeyPolicy::Last, limits),
            )
            .map(|_| ()),
            "cst_project",
        );
    }
    #[cfg(not(feature = "cst"))]
    let _ = include_cst;
}

fn assert_limit_boundary(
    src: &[u8],
    exact: YamlProjectionLimits,
    under_list: &[YamlProjectionLimits],
) {
    assert_all_paths_ok(src, exact, true, false);
    for &under in under_list {
        assert_all_paths_err(
            src,
            under,
            Some(EE::Limit(CstLimitError::NodeLimitExceeded)),
            true,
            false,
        );
    }
}

fn assert_syntax_err_all(src: &[u8]) {
    assert_all_paths_err(
        src,
        YamlProjectionLimits::for_source_len(src.len()),
        Some(EE::SyntaxError),
        true,
        false,
    );
    assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
}

fn assert_yaml_zero_cst_matches_cst(src: &[u8], policy: DuplicateKeyPolicy) {
    let mut fast_docs = Vec::new();
    let fast_res = for_each_yaml_doc_tape::<EE>(src, DEFAULT_YAML_MAX_DEPTH, policy, |tape| {
        let nodes = tape.nodes().to_vec();
        let raw: Vec<Option<Vec<u8>>> = nodes
            .iter()
            .map(|&n| tape.raw_bytes(n).map(<[u8]>::to_vec))
            .collect();
        let lens: Vec<(u32, u32)> = (0..nodes.len() as u32)
            .filter_map(|idx| tape.container_len(idx).map(|c| (idx, c)))
            .collect();
        fast_docs.push((nodes, raw, lens, tape.root_close()));
        Ok(())
    });

    if policy == DuplicateKeyPolicy::Last {
        let val_res = validate_yaml(src);
        assert_eq!(
            val_res.is_ok(),
            fast_res.is_ok(),
            "validate_yaml mismatch for {:?}: fast={:?}, val={:?}",
            core::str::from_utf8(src),
            fast_res.as_ref().err(),
            val_res.err()
        );
        let single_res = parse_yaml_to_tape(src);
        assert_eq!(
            single_res.is_ok(),
            fast_res.is_ok(),
            "parse_yaml_to_tape mismatch for {:?}",
            core::str::from_utf8(src)
        );
    }

    #[cfg(feature = "cst")]
    {
        let cst_res = SourceBuf::from_utf8(src.to_vec())
            .map_err(EE::Limit)
            .and_then(|sb| {
                let tree = parse_yaml_cst(sb)?;
                let mut docs = Vec::new();
                for i in 0..document_nodes(&tree).len() {
                    let (tape, _, _) = project_yaml_document_tape(&tree, i, policy)?;
                    let nodes = tape.nodes().to_vec();
                    let raw: Vec<Option<Vec<u8>>> = nodes
                        .iter()
                        .map(|&n| tape.raw_bytes(n).map(<[u8]>::to_vec))
                        .collect();
                    let lens: Vec<(u32, u32)> = (0..nodes.len() as u32)
                        .filter_map(|idx| tape.container_len(idx).map(|c| (idx, c)))
                        .collect();
                    docs.push((nodes, raw, lens, tape.root_close()));
                }
                Ok(docs)
            });

        match (cst_res, fast_res) {
            (Err(_), Err(_)) => {}
            (Ok(cd), Ok(())) => {
                assert_eq!(
                    fast_docs.len(),
                    cd.len(),
                    "doc count mismatch for {:?}",
                    core::str::from_utf8(src)
                );
                for (di, ((cn, cr, cl, crc), (fnodes, fraw, flens, frc))) in
                    cd.iter().zip(fast_docs.iter()).enumerate()
                {
                    assert_eq!(
                        fnodes.len(),
                        cn.len(),
                        "doc {di} node count mismatch for {:?}",
                        core::str::from_utf8(src)
                    );
                    for (ni, (&c, &f)) in cn.iter().zip(fnodes.iter()).enumerate() {
                        assert_eq!(
                            (f.kind(), f.role(), f.flags(), f.n()),
                            (c.kind(), c.role(), c.flags(), c.n()),
                            "doc {di} node {ni} meta mismatch for {:?}",
                            core::str::from_utf8(src)
                        );
                        if (f.flags() & tape_flags::IN_ARENA) == 0
                            && (c.flags() & tape_flags::IN_ARENA) == 0
                        {
                            assert_eq!(f.lo, c.lo, "doc {di} node {ni} lo mismatch");
                        }
                        assert_eq!(fraw[ni], cr[ni], "doc {di} node {ni} raw mismatch");
                    }
                    assert_eq!(flens, cl, "doc {di} container lens mismatch");
                    assert_eq!(frc, crc, "doc {di} root_close mismatch");
                }
            }
            (c, f) => panic!(
                "verdict mismatch ({policy:?}) for {:?}: cst={:?}, fast={:?}",
                core::str::from_utf8(src),
                c.err(),
                f.err()
            ),
        }
    }
}

#[test]
fn zero_cst_yaml_matches_cst_across_yaml12_corpus() {
    let cases: &[&[u8]] = &[
        b"",
        b"# only comment\n",
        b"\xEF\xBB\xBFa: 1\nb: true\nc: null\nd: 0x10\ne: 0o77\nf: .inf\ng: -.inf\nh: .nan\n",
        b"%YAML 1.2\n%TAG !e! tag:example.com,2000:app/\n---\n!e!foo bar\n...\n---\n[1, {a: 'it''s', b: \"a\\nb\"}, [k: v]]\n",
        b"base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\n  z: *b\n",
        b"a: &a\n  k: 1\nb: &b\n  k: 2\n  m: 3\nc:\n  <<: [*a, *b]\n  n: 4\n",
        b"? &k [1, 2]\n: first\n*k : second\n",
        b"a: &x old\nold: 0\n? [&x new]\n: 1\n*x : 2\n",
        b"lit: |-\n  line1\n  line2\nfold: >2+\n    p1\n    p2\n\n",
        b"a: 1\na: 2\n",
        b"1: int\n'1': str\n0x1: hex\n",
        b"!!str 123\n",
        b"!!int '42'\n",
        b"!!bool true\n",
        b"!!null ~\n",
        b"!!float 3\n",
        b"a:\n",
        b"---\n---\n",
        // Invalid cases
        b"a: *missing\n",
        b"a: &c [*c]\n",
        b"a:\n  <<: 123\n",
        b"a:\n  <<: [123]\n",
        b"!!int 'not_a_number'\n",
        b"!!bool 'maybe'\n",
        b"!undef!tag val\n",
        b"a: \"unterminated\n",
        b"a:\n\t- bad_tab\n",
        b"a: \x01ctrl\n",
        b"a: \xFF\xFE\n",
        b"[1, 2",
    ];
    for &src in cases {
        for policy in [
            DuplicateKeyPolicy::Last,
            DuplicateKeyPolicy::First,
            DuplicateKeyPolicy::All,
            DuplicateKeyPolicy::Refuse,
        ] {
            assert_yaml_zero_cst_matches_cst(src, policy);
        }
    }
    for (src, check_validate) in [
        (b"a:\n  b:\n    c: 1\n".as_slice(), true),
        (b"x: &x\n  b: 1\nc:\n  d: *x\n".as_slice(), false),
    ] {
        let ok_opts = opts_with_depth(src, 3, DuplicateKeyPolicy::Last);
        let err_opts = opts_with_depth(src, 2, DuplicateKeyPolicy::Last);
        if check_validate {
            assert!(validate_yaml_with_opts(src, ok_opts).is_ok());
            assert_eq!(
                validate_yaml_with_opts(src, err_opts).unwrap_err(),
                EE::Limit(CstLimitError::DepthExceeded)
            );
        }
        assert!(parse_yaml_to_tape_with_opts(src, ok_opts).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_opts(src, err_opts).unwrap_err(),
            EE::Limit(CstLimitError::DepthExceeded)
        );
        assert_eq!(
            for_each_yaml_doc_tape::<EE>(src, 2, DuplicateKeyPolicy::Last, |_| Ok(())).unwrap_err(),
            EE::Limit(CstLimitError::DepthExceeded)
        );
    }
}

#[test]
fn yaml_security_scoping_and_complex_key_regressions() {
    // 1. Pre-charge scalar cap before decode on alias expansion.
    let big = format!("a: &s \"{}\"\nb: *s\n", "x".repeat(2048));
    let tight_bytes = YamlProjectionLimits {
        max_alias_bytes: 512,
        ..YamlProjectionLimits::for_source_len(big.len())
    };
    assert!(parse_lim(big.as_bytes(), DuplicateKeyPolicy::Last, tight_bytes).is_err());

    // 2. Multi-doc stream shares StreamBudget across all `---` documents.
    let mut multi = Vec::new();
    for _ in 0..40 {
        multi.extend_from_slice(b"---\na: &x [1, 2, 3, 4]\nb: *x\n");
    }
    let tight_nodes = YamlProjectionLimits {
        max_alias_nodes: 50,
        ..YamlProjectionLimits::for_source_len(multi.len())
    };
    assert!(parse_lim(&multi, DuplicateKeyPolicy::Last, tight_nodes).is_err());

    // 3 & 9. allow_aliases: false rejects direct, key, merge, dropped-dup, complex-key, and shadowed-merge aliases.
    let no_alias = YamlProjectionLimits {
        allow_aliases: false,
        ..YamlProjectionLimits::default()
    };
    for src in [
        b"a: &x 1\nb: *x\n".as_slice(),
        b"a: &k key\n*k: 1\n".as_slice(),
        b"a: &m {x: 1}\nb:\n  <<: *m\n".as_slice(),
    ] {
        assert_all_paths_err(src, no_alias, None, false, false);
    }
    for alias_bypass in [
        b"x: &x 1\nk: *x\nk: 2\n".as_slice(),
        b"x: &x 1\n? [*x]\n: 2\n".as_slice(),
        b"x: &x 1\nt:\n  k: 2\n  <<: {k: *x}\n".as_slice(),
    ] {
        assert_all_paths_err(alias_bypass, no_alias, None, true, false);
        let ref_err =
            validate_yaml_refuse_dups_with_limits_offset(alias_bypass, no_alias, YamlSchema::Core)
                .expect_err("refuse_dups must reject alias");
        assert!(
            !ref_err.duplicate_key,
            "expected alias error rather than dup key for {:?}",
            core::str::from_utf8(alias_bypass)
        );
    }

    // 4. Lexical anchor scoping across redefinition.
    let redef = b"first: &x 1\nb: &b\n  a: *x\nredef: &x 2\ncopy: *b\n";
    let tape = parse_yaml_to_tape(redef).expect("redef valid");
    let last = tape
        .nodes()
        .iter()
        .rev()
        .find(|n| n.kind() == Some(NK::Number))
        .unwrap();
    assert_eq!(tape.raw_bytes(*last), Some(b"1".as_slice()));
    #[cfg(feature = "cst")]
    {
        let cst = parse_cst(redef);
        let (ctape, _, _) = project_yaml_document_tape(&cst, 0, DuplicateKeyPolicy::Last).unwrap();
        let clast = ctape
            .nodes()
            .iter()
            .rev()
            .find(|n| n.kind() == Some(NK::Number))
            .unwrap();
        assert_eq!(ctape.raw_bytes(*clast), Some(b"1".as_slice()));
    }

    // 5. Anchors defined inside a merge sequence visible to subsequent elements.
    let merge_seq = b"target:\n  <<: [&m {x: 1}, *m]\n";
    assert_yaml_zero_cst_matches_cst(merge_seq, DuplicateKeyPolicy::Last);
    assert!(parse_yaml_to_tape(merge_seq).is_ok());

    // 6. canonical_complex_key matches across backends with comment + anchor on complex key.
    let ckey_dup = b"? &a # note\n  [1, 2]\n: 10\n? [1, 2]\n: 20\n";
    assert!(
        parse_yaml_to_tape_with_opts(
            ckey_dup,
            opts_with_depth(ckey_dup, 128, DuplicateKeyPolicy::Refuse)
        )
        .is_err()
    );
    assert_yaml_zero_cst_matches_cst(ckey_dup, DuplicateKeyPolicy::Refuse);
    assert_yaml_zero_cst_matches_cst(ckey_dup, DuplicateKeyPolicy::Last);

    // 7. Mid-stream UTF-8 BOM after `...` and before `---`.
    for bom_stream in [
        b"a: 1\n...\n\xEF\xBB\xBFb: 2\n".as_slice(),
        b"a: 1\n...\n\n# between\n\xEF\xBB\xBFb: 2\n".as_slice(),
        b"a: 1\n...\n\xEF\xBB\xBF\n\xEF\xBB\xBFb: 2\n".as_slice(),
        b"a: 1\n\xEF\xBB\xBF---\nb: 2\n".as_slice(),
        b"hello\n\xEF\xBB\xBF---\nworld\n".as_slice(),
        b"|\nhello\n\xEF\xBB\xBF---\nworld\n".as_slice(),
    ] {
        assert_yaml_zero_cst_matches_cst(bom_stream, DuplicateKeyPolicy::Last);
        let mut count = 0usize;
        for_each_yaml_doc_tape::<EE>(bom_stream, 128, DuplicateKeyPolicy::Last, |_| {
            count += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(count, 2);
        assert_cst_roundtrip(bom_stream);
    }

    // 8. Mismatched flow bracket rejected.
    assert!(validate_yaml(b"[1, 2}\n").is_err());

    // 10. Multi-doc %TAG expansion budget is shared across `---` documents.
    let mut tag_stream = Vec::new();
    for _ in 0..8 {
        tag_stream.extend_from_slice(b"%TAG !e! tag:example.com,2000:app/\n---\n!e!foo bar\n...\n");
    }
    let tight_tags = YamlProjectionLimits {
        max_expanded_tag_bytes: 64,
        ..YamlProjectionLimits::for_source_len(tag_stream.len())
    };
    assert_all_paths_err(&tag_stream, tight_tags, None, false, false);

    // 11. Custom max_tag_handles and max_tag_prefix_bytes enforced across all entry points.
    let tag_dir_src = b"%TAG !e! tag:example.com,2000:app/\n---\nfoo: bar\n";
    for lim in [
        YamlProjectionLimits {
            max_tag_handles: 0,
            ..YamlProjectionLimits::for_source_len(tag_dir_src.len())
        },
        YamlProjectionLimits {
            max_tag_prefix_bytes: 8,
            ..YamlProjectionLimits::for_source_len(tag_dir_src.len())
        },
    ] {
        assert_all_paths_err(tag_dir_src, lim, None, true, true);
    }

    let mut many_handles = String::new();
    for i in 0..65 {
        writeln!(many_handles, "%TAG !t{i}! tag:example.com,2000:app{i}/").unwrap();
    }
    many_handles.push_str("---\nfoo: bar\n");
    let long_prefix = format!(
        "%TAG !e! tag:example.com,2000:{}/\n---\nfoo: bar\n",
        "a".repeat(4075)
    );
    for (src, raise) in [
        (
            many_handles.as_bytes(),
            (|l: &mut YamlProjectionLimits| l.max_tag_handles = 65)
                as fn(&mut YamlProjectionLimits),
        ),
        (
            long_prefix.as_bytes(),
            (|l: &mut YamlProjectionLimits| l.max_tag_prefix_bytes = 4097)
                as fn(&mut YamlProjectionLimits),
        ),
    ] {
        let def = YamlProjectionLimits::for_source_len(src.len());
        let mut raised = def;
        raise(&mut raised);
        assert!(validate_lim(src, def).is_err());
        assert_all_paths_ok(src, raised, false, true);
    }

    // Explicit seed agrees with default seed on >16-key mappings across DirectTapeSink and FastBackend.
    let mut seeded_plain = String::new();
    for i in 0..24 {
        writeln!(seeded_plain, "k{i:02}: {i}").unwrap();
    }
    let mut seeded_alias = String::from("base: &b 1\nk01: *b\nk02: !!str 2\n");
    for i in 3..24 {
        writeln!(seeded_alias, "k{i:02}: {i}").unwrap();
    }
    for (base_doc, dup_line, check_last) in [
        (seeded_plain, "k05: 999\n", false),
        (seeded_alias, "k05: *b\n", true),
    ] {
        let src = base_doc.as_bytes();
        let lim = YamlProjectionLimits::for_source_len(src.len());
        let ta = parse_yaml_to_tape_with_opts(
            src,
            opts_with_seed(DuplicateKeyPolicy::Refuse, lim, 0xDEAD_BEEF_CAFE_BABE),
        )
        .expect("seeded parse A");
        let tb = parse_yaml_to_tape_with_opts(
            src,
            opts_with_seed(DuplicateKeyPolicy::Refuse, lim, 0x0FED_CBA9_8765_4321),
        )
        .expect("seeded parse B");
        let td = parse_lim(src, DuplicateKeyPolicy::Refuse, lim).expect("default parse");
        assert_eq!(ta.container_len(0), Some(24));
        assert_eq!(ta.nodes().len(), td.nodes().len());
        assert_eq!(tb.nodes().len(), td.nodes().len());

        let mut dup = base_doc;
        dup.push_str(dup_line);
        let dlim = YamlProjectionLimits::for_source_len(dup.len());
        assert!(
            parse_yaml_to_tape_with_opts(
                dup.as_bytes(),
                opts_with_seed(DuplicateKeyPolicy::Refuse, dlim, 42)
            )
            .is_err()
        );
        if check_last {
            let la = parse_yaml_to_tape_with_opts(
                dup.as_bytes(),
                opts_with_seed(DuplicateKeyPolicy::Last, dlim, 0xDEAD_BEEF_CAFE_BABE),
            )
            .expect("Last dedup A");
            let lb = parse_yaml_to_tape_with_opts(
                dup.as_bytes(),
                opts_with_seed(DuplicateKeyPolicy::Last, dlim, 0x0FED_CBA9_8765_4321),
            )
            .expect("Last dedup B");
            assert_eq!(la.container_len(0), Some(24));
            assert_eq!(la.nodes().len(), lb.nodes().len());
        }
    }

    // Raising max_tag_handles / max_tag_prefix_bytes on Doc 1 after Doc 0 emitted via DirectTapeSink.
    let mut doc2_handles = String::from("first: 1\n...\n");
    for i in 0..65 {
        writeln!(doc2_handles, "%TAG !t{i}! tag:example.com,2000:app{i}/").unwrap();
    }
    doc2_handles.push_str("---\nfoo: bar\n");
    let doc2_prefix = format!(
        "first: 1\n...\n%TAG !e! tag:example.com,2000:{}/\n---\nfoo: bar\n",
        "a".repeat(4075)
    );
    for (src, raise) in [
        (
            doc2_handles.as_bytes(),
            (|l: &mut YamlProjectionLimits| l.max_tag_handles = 65)
                as fn(&mut YamlProjectionLimits),
        ),
        (
            doc2_prefix.as_bytes(),
            (|l: &mut YamlProjectionLimits| l.max_tag_prefix_bytes = 4097)
                as fn(&mut YamlProjectionLimits),
        ),
    ] {
        let def = YamlProjectionLimits::for_source_len(src.len());
        let mut raised = def;
        raise(&mut raised);
        let mut emitted = 0usize;
        assert!(
            for_each_lim(src, DuplicateKeyPolicy::Last, def, |_| {
                emitted += 1;
                Ok(())
            })
            .is_err()
        );
        assert_eq!(emitted, 1, "Doc 0 should be emitted before Doc 1 fails");
        emitted = 0;
        assert!(
            for_each_lim(src, DuplicateKeyPolicy::Last, raised, |_| {
                emitted += 1;
                Ok(())
            })
            .is_ok()
        );
        assert_eq!(emitted, 2);
    }

    // 12. Inner tags on complex mapping keys must not be stripped during canonicalization.
    let tagged_ckey = b"? !!str 1: a\n: 10\n? 1: a\n: 20\n";
    assert_yaml_zero_cst_matches_cst(tagged_ckey, DuplicateKeyPolicy::Refuse);
    assert_yaml_zero_cst_matches_cst(tagged_ckey, DuplicateKeyPolicy::Last);
    let tape = parse_yaml_to_tape_with_opts(
        tagged_ckey,
        opts_with_depth(tagged_ckey, 128, DuplicateKeyPolicy::Refuse),
    )
    .expect("tagged and untagged complex keys must stay distinct");
    assert_eq!(tape.container_len(0), Some(2));
    let outer_and_inner_ckey = b"? &outer\n  !!str 1: a\n: 10\n? !!str 1: a\n: 20\n";
    assert!(
        parse_yaml_to_tape_with_opts(
            outer_and_inner_ckey,
            opts_with_depth(outer_and_inner_ckey, 128, DuplicateKeyPolicy::Refuse),
        )
        .is_err()
    );
    assert_yaml_zero_cst_matches_cst(outer_and_inner_ckey, DuplicateKeyPolicy::Refuse);
    assert_yaml_zero_cst_matches_cst(outer_and_inner_ckey, DuplicateKeyPolicy::Last);
}

#[test]
fn skip_balanced_flow_mismatch_memoization_and_valid_multiline() {
    let deep_same_line = format!("{}{}", "[".repeat(128), "}");
    let deep_multiline = format!("{}\n{}", "[".repeat(128), "}");
    for bad in [
        deep_same_line.as_bytes(),
        deep_multiline.as_bytes(),
        b"[ [1, 2}, [3, 4] ]".as_slice(),
        b"{ a: [1, 2} ]".as_slice(),
    ] {
        assert!(validate_yaml(bad).is_err());
        assert!(parse_yaml_to_tape(bad).is_err());
        assert_yaml_zero_cst_matches_cst(bad, DuplicateKeyPolicy::Last);
    }

    let valid_multiline = b"[ {a: 1}, [2, 3]: 4\n]";
    assert!(validate_yaml(valid_multiline).is_ok());
    let tape = parse_yaml_to_tape(valid_multiline)
        .expect("valid multiline flow container with closed inner sibling");
    assert_eq!(tape.nodes()[0].kind(), Some(NK::Array));
    assert_eq!(tape.container_len(0), Some(2));
    assert_yaml_zero_cst_matches_cst(valid_multiline, DuplicateKeyPolicy::Last);
}

#[test]
fn unified_doc0_bom_boundary_cases() {
    for &(src, expected_kind, expected_raw, node_idx, expected_docs, check_cst) in &[
        (
            b"\n\xEF\xBB\xBFfoo\n".as_slice(),
            Some(NK::String),
            Some("\u{FEFF}foo".as_bytes()),
            0usize,
            1usize,
            false,
        ),
        (
            b"\xEF\xBB\xBF\xEF\xBB\xBFfoo\n".as_slice(),
            Some(NK::String),
            Some("\u{FEFF}foo".as_bytes()),
            0,
            1,
            false,
        ),
        (
            b"\xEF\xBB\xBF".as_slice(),
            Some(NK::Null),
            None,
            0,
            1,
            false,
        ),
        (
            b"a: 1\n...\n\xEF\xBB\xBF".as_slice(),
            Some(NK::Object),
            None,
            0,
            1,
            true,
        ),
        (
            b"a: 1\n...\n\xEF\xBB\xBF\xEF\xBB\xBFfoo\n".as_slice(),
            Some(NK::String),
            Some("\u{FEFF}foo".as_bytes()),
            0,
            2,
            true,
        ),
        (
            b"a: 1\n...\n\xEF\xBB\xBF\n\xEF\xBB\xBFb: 2\n".as_slice(),
            Some(NK::Object),
            Some(b"b".as_slice()),
            1,
            2,
            true,
        ),
        (
            b"\xEF\xBB\xBF\xEF\xBB\xBF---\n".as_slice(),
            Some(NK::String),
            Some("\u{FEFF}---".as_bytes()),
            0,
            1,
            true,
        ),
        (
            b"\xEF\xBB\xBF\xEF\xBB\xBF--- : 1\n".as_slice(),
            Some(NK::Object),
            Some("\u{FEFF}---".as_bytes()),
            1,
            1,
            false,
        ),
        (
            b"\xEF\xBB\xBF...\n".as_slice(),
            Some(NK::Null),
            None,
            0,
            1,
            true,
        ),
    ] {
        let mut docs = Vec::new();
        for_each_yaml_doc_tape::<EE>(src, DEFAULT_YAML_MAX_DEPTH, DuplicateKeyPolicy::Last, |t| {
            docs.push((
                t.nodes()[0].kind(),
                t.nodes()
                    .get(node_idx)
                    .and_then(|&n| t.raw_bytes(n))
                    .map(<[u8]>::to_vec),
            ));
            Ok(())
        })
        .expect("BOM case must parse");
        assert_eq!(docs.len(), expected_docs);
        let last = docs.last().unwrap();
        assert_eq!(last.0, expected_kind);
        if let Some(exp) = expected_raw {
            assert_eq!(last.1.as_deref(), Some(exp));
        }
        assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
        if check_cst {
            assert_cst_roundtrip(src);
        }
    }

    for bad in [
        b"\xEF\xBB\xBF\xEF\xBB\xBF---\na: 1\n".as_slice(),
        b"a: 1\n...\n\xEF\xBB\xBF\xEF\xBB\xBF---\nb: 2\n".as_slice(),
    ] {
        assert!(parse_yaml_to_tape(bad).is_err());
        assert!(validate_yaml(bad).is_err());
        assert_yaml_zero_cst_matches_cst(bad, DuplicateKeyPolicy::Last);
    }
}

#[test]
fn yaml_merge_duplicate_key_policies_preserve_intra_anchor_dups_under_all() {
    fn obj_entries(tape: &TreeTape<'_>, obj_idx: usize) -> Vec<(String, String)> {
        let nodes = tape.nodes();
        assert_eq!(nodes[obj_idx].kind(), Some(NK::Object));
        let end = obj_idx + nodes[obj_idx].n() as usize;
        let (mut out, mut ki) = (Vec::new(), obj_idx + 1);
        while ki < end {
            let vi = tape.next_sibling(ki);
            assert!(vi < end);
            let key = core::str::from_utf8(tape.raw_bytes(nodes[ki]).unwrap())
                .unwrap()
                .into();
            let val = if nodes[vi].is_container() {
                String::from("<container>")
            } else {
                core::str::from_utf8(tape.raw_bytes(nodes[vi]).unwrap())
                    .unwrap()
                    .into()
            };
            out.push((key, val));
            ki = tape.next_sibling(vi);
        }
        out
    }

    fn find_child_obj(tape: &TreeTape<'_>, key: &[u8]) -> usize {
        let nodes = tape.nodes();
        let (end, mut ki) = (nodes[0].n() as usize, 1);
        while ki < end {
            let vi = tape.next_sibling(ki);
            if tape.raw_bytes(nodes[ki]) == Some(key) {
                return vi;
            }
            ki = tape.next_sibling(vi);
        }
        panic!("missing key {:?}", core::str::from_utf8(key));
    }

    fn check_case(
        src: &[u8],
        policy: DuplicateKeyPolicy,
        target_key: Option<&[u8]>,
        expected: Option<&[(&str, &str)]>,
    ) {
        assert_yaml_zero_cst_matches_cst(src, policy);
        let lim = YamlProjectionLimits::for_source_len(src.len());
        let verify_tape = |res: Result<TreeTape<'_>, EE>, backend: &str| match expected {
            None => assert!(
                res.is_err(),
                "{backend} expected Err under {policy:?} for {:?}",
                core::str::from_utf8(src)
            ),
            Some(exp) => {
                let exp_vec: Vec<(String, String)> = exp
                    .iter()
                    .map(|&(k, v)| (String::from(k), String::from(v)))
                    .collect();
                let tape = res.unwrap_or_else(|e| {
                    panic!(
                        "{backend} expected Ok under {policy:?} for {:?}: {e:?}",
                        core::str::from_utf8(src)
                    )
                });
                let obj_idx = target_key.map_or(0, |k| find_child_obj(&tape, k));
                assert_eq!(obj_entries(&tape, obj_idx), exp_vec);
            }
        };
        verify_tape(parse_lim(src, policy, lim), "fast");
        #[cfg(feature = "cst")]
        {
            let tree = parse_cst(src);
            let cst = project_yaml_document_tape_with_opts(&tree, 0, opts_for(policy, lim))
                .map(|(t, _, _)| t);
            verify_tape(cst, "CST");
        }
    }

    type PolicyRow<'a> = (
        &'a [u8],
        Option<&'a [u8]>,
        &'a [(DuplicateKeyPolicy, Option<&'a [(&'a str, &'a str)]>)],
    );
    let table: &[PolicyRow<'_>] = &[
        (
            b"base: &b\n  x: 1\n  x: 2\n<<: *b\n",
            None,
            &[
                (
                    DuplicateKeyPolicy::All,
                    Some(&[("base", "<container>"), ("x", "1"), ("x", "2")]),
                ),
                (
                    DuplicateKeyPolicy::Last,
                    Some(&[("base", "<container>"), ("x", "2")]),
                ),
                (
                    DuplicateKeyPolicy::First,
                    Some(&[("base", "<container>"), ("x", "1")]),
                ),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
        (
            b"a: &a\n  x: 1\n  x: 2\nb: &b\n  x: 3\n  y: 4\n<<: [*a, *b]\n",
            None,
            &[
                (
                    DuplicateKeyPolicy::All,
                    Some(&[
                        ("a", "<container>"),
                        ("b", "<container>"),
                        ("x", "1"),
                        ("x", "2"),
                        ("y", "4"),
                    ]),
                ),
                (
                    DuplicateKeyPolicy::Last,
                    Some(&[
                        ("a", "<container>"),
                        ("b", "<container>"),
                        ("x", "2"),
                        ("y", "4"),
                    ]),
                ),
                (
                    DuplicateKeyPolicy::First,
                    Some(&[
                        ("a", "<container>"),
                        ("b", "<container>"),
                        ("x", "1"),
                        ("y", "4"),
                    ]),
                ),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
        (
            b"a: &a\n  x: 1\n  x: 2\nc:\n  <<: [*a, *a]\n",
            Some(b"c"),
            &[(DuplicateKeyPolicy::All, Some(&[("x", "1"), ("x", "2")]))],
        ),
        (
            b"a: &a\n  x: 1\n  x: 2\n  y: 3\nc:\n  x: 0\n  <<: *a\n",
            Some(b"c"),
            &[
                (DuplicateKeyPolicy::All, Some(&[("x", "0"), ("y", "3")])),
                (DuplicateKeyPolicy::Last, Some(&[("x", "0"), ("y", "3")])),
                (DuplicateKeyPolicy::First, Some(&[("x", "0"), ("y", "3")])),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
        (
            b"a: &a\n  x: 1\n  x: 2\n  y: 3\nc:\n  <<: *a\n  x: 0\n",
            Some(b"c"),
            &[
                (DuplicateKeyPolicy::All, Some(&[("y", "3"), ("x", "0")])),
                (DuplicateKeyPolicy::Last, Some(&[("y", "3"), ("x", "0")])),
                (DuplicateKeyPolicy::First, Some(&[("y", "3"), ("x", "0")])),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
        (
            b"c: &c\n  x: 1\n  x: 2\nb: &b\n  <<: *c\n  y: 3\nd:\n  <<: *b\n",
            Some(b"d"),
            &[
                (
                    DuplicateKeyPolicy::All,
                    Some(&[("y", "3"), ("x", "1"), ("x", "2")]),
                ),
                (DuplicateKeyPolicy::Last, Some(&[("y", "3"), ("x", "2")])),
                (DuplicateKeyPolicy::First, Some(&[("y", "3"), ("x", "1")])),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
        (
            b"c: &c\n  x: 1\n  x: 2\n  y: 99\nb: &b\n  <<: *c\n  y: 3\ne: &e\n  x: 88\n  z: 4\nd:\n  <<: [*b, *e]\n",
            Some(b"d"),
            &[
                (
                    DuplicateKeyPolicy::All,
                    Some(&[("y", "3"), ("x", "1"), ("x", "2"), ("z", "4")]),
                ),
                (
                    DuplicateKeyPolicy::Last,
                    Some(&[("y", "3"), ("x", "2"), ("z", "4")]),
                ),
                (
                    DuplicateKeyPolicy::First,
                    Some(&[("y", "3"), ("x", "1"), ("z", "4")]),
                ),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
        (
            b"a: &a\n  x: 1\nb: &b\n  x: 3\n  y: 4\nc:\n  <<: [*a, *b]\n",
            Some(b"c"),
            &[
                (DuplicateKeyPolicy::All, Some(&[("x", "1"), ("y", "4")])),
                (DuplicateKeyPolicy::Last, Some(&[("x", "1"), ("y", "4")])),
                (DuplicateKeyPolicy::First, Some(&[("x", "1"), ("y", "4")])),
                (DuplicateKeyPolicy::Refuse, Some(&[("x", "1"), ("y", "4")])),
            ],
        ),
        (
            b"<<: [{x: 1, x: 2}, {x: 3, y: 4}]\n",
            None,
            &[
                (
                    DuplicateKeyPolicy::All,
                    Some(&[("x", "1"), ("x", "2"), ("y", "4")]),
                ),
                (DuplicateKeyPolicy::Last, Some(&[("x", "2"), ("y", "4")])),
                (DuplicateKeyPolicy::First, Some(&[("x", "1"), ("y", "4")])),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
        (
            b"a: &a\n  ? [1, 2]\n  : 1\n  ? [1, 2]\n  : 2\nb: &b\n  ? [1, 2]\n  : 3\n  y: 4\nc:\n  <<: [*a, *b]\n",
            Some(b"c"),
            &[
                (
                    DuplicateKeyPolicy::All,
                    Some(&[("[1, 2]", "1"), ("[1, 2]", "2"), ("y", "4")]),
                ),
                (
                    DuplicateKeyPolicy::Last,
                    Some(&[("[1, 2]", "2"), ("y", "4")]),
                ),
                (
                    DuplicateKeyPolicy::First,
                    Some(&[("[1, 2]", "1"), ("y", "4")]),
                ),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
        (
            b"a: &a\n  x: 1\n  x: 2\nb: &b\n  x: 3\n  y: 4\nc:\n  <<: *a\n  <<: *b\n",
            Some(b"c"),
            &[
                (
                    DuplicateKeyPolicy::All,
                    Some(&[("x", "1"), ("x", "2"), ("y", "4")]),
                ),
                (DuplicateKeyPolicy::Last, Some(&[("x", "2"), ("y", "4")])),
                (DuplicateKeyPolicy::First, Some(&[("x", "1"), ("y", "4")])),
                (DuplicateKeyPolicy::Refuse, None),
            ],
        ),
    ];
    for &(src, target_key, rows) in table {
        for &(policy, expected) in rows {
            check_case(src, policy, target_key, expected);
        }
    }

    // Inline merge without aliases works under `allow_aliases: false`.
    let inline_merge = b"<<: [{x: 1, x: 2}, {x: 3, y: 4}]\n";
    let no_alias = YamlProjectionLimits {
        allow_aliases: false,
        ..YamlProjectionLimits::for_source_len(inline_merge.len())
    };
    let no_alias_tape = parse_lim(inline_merge, DuplicateKeyPolicy::All, no_alias)
        .expect("inline merge without aliases must succeed under allow_aliases: false");
    assert_eq!(
        obj_entries(&no_alias_tape, 0),
        alloc::vec![
            (String::from("x"), String::from("1")),
            (String::from("x"), String::from("2")),
            (String::from("y"), String::from("4")),
        ]
    );

    // Expansion budget bounds duplicate keys expanded from merged anchors under `All`.
    let mut many_dups = String::from("base: &b\n");
    for i in 0..32 {
        writeln!(many_dups, "  x: {i}").unwrap();
    }
    many_dups.push_str("<<: *b\n");
    let tight = YamlProjectionLimits {
        max_alias_nodes: 20,
        ..YamlProjectionLimits::for_source_len(many_dups.len())
    };
    assert!(parse_lim(many_dups.as_bytes(), DuplicateKeyPolicy::All, tight).is_err());
    #[cfg(feature = "cst")]
    assert!(
        project_yaml_document_tape_with_opts(
            &parse_cst(many_dups.as_bytes()),
            0,
            opts_for(DuplicateKeyPolicy::All, tight),
        )
        .is_err()
    );
}

#[test]
fn yaml_merge_tags_nested_seq_shadowed_complex_key_and_seq_budget() {
    // 1 & 2. Invalid merge tags and nested merge sequences via aliases reject across all paths.
    for bad in [
        b"<<: !undef!tag {x: 1}\n".as_slice(),
        b"<<: !undef!tag [{x: 1}]\n".as_slice(),
        b"<<: [!undef!tag {x: 1}]\n".as_slice(),
        b"s: &s [{x: 1}]\na:\n  <<: [*s]\n".as_slice(),
        b"s0: &s0 [{x: 1}]\ns1: &s1 [*s0]\na:\n  <<: [*s1]\n".as_slice(),
        b"s0: &s0 [{x: 1}]\ns1: &s1 [*s0]\na:\n  <<: *s1\n".as_slice(),
    ] {
        assert_syntax_err_all(bad);
    }

    // Valid direct sequence alias and nested map with sequence merge.
    for ok_src in [
        b"s: &s [{x: 1}]\na:\n  <<: *s\n".as_slice(),
        b"c: &c {x: 1}\nd: &d {y: 2}\nb: &b\n  <<: [*c, *d]\na:\n  <<: [*b]\n".as_slice(),
    ] {
        assert!(parse_yaml_to_tape(ok_src).is_ok());
        assert!(validate_yaml(ok_src).is_ok());
        assert_yaml_zero_cst_matches_cst(ok_src, DuplicateKeyPolicy::Last);
    }

    // Exact tag-expansion boundaries (`tag:example.com,2000:app/foo` = 28 bytes).
    for &(src, exact_bytes) in &[
        (
            b"%TAG !e! tag:example.com,2000:app/\n---\n<<: !e!foo {x: 1}\n".as_slice(),
            28usize,
        ),
        (
            b"%TAG !e! tag:example.com,2000:app/\n---\n<<: !e!foo [{x: 1}]\n".as_slice(),
            28,
        ),
        (
            b"%TAG !e! tag:example.com,2000:app/\n---\nbase: &b !e!foo {x: 1}\nchild:\n  <<: *b\n"
                .as_slice(),
            56,
        ),
        (
            b"%TAG !e! tag:example.com,2000:app/\n---\n? !e!foo [1, 2]\n: 10\n".as_slice(),
            28,
        ),
        (
            b"%TAG !e! tag:example.com,2000:app/\n---\n? !e!foo [1, 2]\n: 10\n? [1, 2]\n: 20\n"
                .as_slice(),
            28,
        ),
    ] {
        let exact = YamlProjectionLimits {
            max_expanded_tag_bytes: exact_bytes,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        let under = YamlProjectionLimits {
            max_expanded_tag_bytes: exact_bytes - 1,
            ..exact
        };
        assert_limit_boundary(src, exact, &[under]);
    }

    // 3. Shadowed tagged complex keys reject invalid tags under all 4 policies.
    for bad_ckey in [
        b"? !undef!tag [1, 2]\n: 10\n? [1, 2]\n: 20\n".as_slice(),
        b"? [1, 2]\n: 10\n? !undef!tag [1, 2]\n: 20\n".as_slice(),
    ] {
        for policy in [
            DuplicateKeyPolicy::Last,
            DuplicateKeyPolicy::First,
            DuplicateKeyPolicy::Refuse,
            DuplicateKeyPolicy::All,
        ] {
            assert_eq!(
                parse_yaml_to_tape_with_opts(
                    bad_ckey,
                    opts_with_depth(bad_ckey, DEFAULT_YAML_MAX_DEPTH, policy)
                )
                .unwrap_err(),
                EE::SyntaxError
            );
            assert_yaml_zero_cst_matches_cst(bad_ckey, policy);
            #[cfg(feature = "cst")]
            assert_eq!(
                project_yaml_document_tape(&parse_cst(bad_ckey), 0, policy).unwrap_err(),
                EE::SyntaxError
            );
        }
        assert_eq!(validate_yaml(bad_ckey).unwrap_err(), EE::SyntaxError);
    }

    // 4 & 5. Large merge sequence node & byte budget pre-checks and exact boundaries.
    let mut big_merge_seq = String::from("a: &a {x: 1}\nb:\n  <<: [");
    for i in 0..2048 {
        if i > 0 {
            big_merge_seq.push_str(", ");
        }
        big_merge_seq.push_str("*a");
    }
    big_merge_seq.push_str("]\n");
    for tight in [
        YamlProjectionLimits {
            max_alias_nodes: 8,
            ..YamlProjectionLimits::for_source_len(big_merge_seq.len())
        },
        YamlProjectionLimits {
            max_alias_nodes: 100_000,
            max_alias_bytes: 8 * NODE_COST_BYTES,
            ..YamlProjectionLimits::for_source_len(big_merge_seq.len())
        },
    ] {
        assert_all_paths_err(
            big_merge_seq.as_bytes(),
            tight,
            Some(EE::Limit(CstLimitError::NodeLimitExceeded)),
            true,
            false,
        );
    }

    let boundary_seq = b"<<: [{}, {}, {}]\n";
    let exact_nodes = YamlProjectionLimits {
        max_alias_nodes: 4,
        ..YamlProjectionLimits::for_source_len(boundary_seq.len())
    };
    let under_nodes = YamlProjectionLimits {
        max_alias_nodes: 3,
        ..exact_nodes
    };
    assert_limit_boundary(boundary_seq, exact_nodes, &[under_nodes]);

    let exact_bytes = YamlProjectionLimits {
        max_alias_nodes: 100,
        max_alias_bytes: 4 * NODE_COST_BYTES,
        ..YamlProjectionLimits::for_source_len(boundary_seq.len())
    };
    let under_bytes = YamlProjectionLimits {
        max_alias_bytes: 4 * NODE_COST_BYTES - 1,
        ..exact_bytes
    };
    assert_limit_boundary(boundary_seq, exact_bytes, &[under_bytes]);
}

#[test]
fn yaml_complex_key_nested_tags_aliases_and_shadowed_values_validated() {
    // 1 & 2. Nested complex keys and shadowed mapping values reject bad tags/aliases.
    for bad in [
        b"? [!undef!tag 1]\n: 10\n".as_slice(),
        b"? {a: !undef!tag 1}\n: 10\n".as_slice(),
        b"? [*missing]\n: 10\n".as_slice(),
        b"? [!!int 'bad']\n: 10\n".as_slice(),
        b"? {<<: *missing}\n: 10\n".as_slice(),
        b"a: !undef!tag 1\na: 2\n".as_slice(),
        b"a: *missing\na: 2\n".as_slice(),
        b"a: &x !undef!tag 1\na: 2\n".as_slice(),
        b"a: !!int 'bad'\na: 2\n".as_slice(),
        b"a: 1\n<<: {a: !undef!tag 2}\n".as_slice(),
        b"a: 1\n<<: {a: *missing}\n".as_slice(),
        b"<<: {a: !undef!tag 1, a: 2}\n".as_slice(),
        b"<<: [{a: 1}, {a: *missing}]\n".as_slice(),
    ] {
        assert_syntax_err_all(bad);
    }

    // Nested complex-key tags charge `max_expanded_tag_bytes` once (28 + 28 == 56).
    let nested_ckey_tags =
        b"%TAG !e! tag:example.com,2000:app/\n---\n? [!e!foo 1, !e!bar 2]\n: 10\n";
    let exact_56 = YamlProjectionLimits {
        max_expanded_tag_bytes: 56,
        ..YamlProjectionLimits::for_source_len(nested_ckey_tags.len())
    };
    assert_limit_boundary(
        nested_ckey_tags,
        exact_56,
        &[
            YamlProjectionLimits {
                max_expanded_tag_bytes: 28,
                ..exact_56
            },
            YamlProjectionLimits {
                max_expanded_tag_bytes: 55,
                ..exact_56
            },
        ],
    );

    // Under `First`, later shadowed entries must also be validated.
    for bad_first in [
        b"a: 1\na: !undef!tag 2\n".as_slice(),
        b"a: 1\na: *missing\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape_with_opts(
                bad_first,
                opts_with_depth(bad_first, DEFAULT_YAML_MAX_DEPTH, DuplicateKeyPolicy::First)
            )
            .unwrap_err(),
            EE::SyntaxError
        );
        assert_yaml_zero_cst_matches_cst(bad_first, DuplicateKeyPolicy::First);
    }

    // Valid anchor defined inside a shadowed mapping value remains lexically resolvable.
    let shadowed_anchor = b"a: &x 1\na: 2\nb: *x\n";
    let tape = parse_yaml_to_tape(shadowed_anchor).expect("shadowed anchor valid");
    assert_eq!(tape.container_len(0), Some(2));
    assert_eq!(tape.raw_bytes(tape.nodes()[2]), Some(b"2".as_slice()));
    assert_eq!(tape.raw_bytes(tape.nodes()[4]), Some(b"1".as_slice()));
    assert!(validate_yaml(shadowed_anchor).is_ok());
    assert_yaml_zero_cst_matches_cst(shadowed_anchor, DuplicateKeyPolicy::Last);
}

#[test]
fn yaml_alias_key_and_complex_key_single_charging() {
    // 1. Alias-to-scalar key charges expanded tag bytes ONCE on alias use (28 + 28 == 56).
    let alias_scalar_key =
        b"%TAG !e! tag:example.com,2000:app/\n---\na: &k !e!foo x\nb: { *k : 1 }\n";
    let exact_56 = YamlProjectionLimits {
        max_expanded_tag_bytes: 56,
        ..YamlProjectionLimits::for_source_len(alias_scalar_key.len())
    };
    assert_limit_boundary(
        alias_scalar_key,
        exact_56,
        &[YamlProjectionLimits {
            max_expanded_tag_bytes: 55,
            ..exact_56
        }],
    );
    assert_yaml_zero_cst_matches_cst(alias_scalar_key, DuplicateKeyPolicy::Last);

    // 1b. Expanded alias-to-scalar key matches expanded alias-to-scalar value cost (5 nodes + 7B).
    for parity_src in [
        b"a: &k foo\nm: &m { *k : 1 }\nb: *m\n".as_slice(),
        b"a: &v foo\nm: &m { x : *v }\nb: *m\n".as_slice(),
    ] {
        let exact = YamlProjectionLimits {
            max_alias_nodes: 5,
            max_alias_bytes: 5 * NODE_COST_BYTES + 7,
            ..YamlProjectionLimits::for_source_len(parity_src.len())
        };
        assert_limit_boundary(
            parity_src,
            exact,
            &[
                YamlProjectionLimits {
                    max_alias_nodes: 4,
                    ..exact
                },
                YamlProjectionLimits {
                    max_alias_bytes: exact.max_alias_bytes - 1,
                    ..exact
                },
            ],
        );
    }

    // 2 & 3. Alias-to-complex key and merged complex key charge `repr.len()` ONCE.
    for &(src, exact_bytes) in &[
        (
            b"a: &k [1, 2, 3, 4]\nb: { *k : 1 }\n".as_slice(),
            6 * NODE_COST_BYTES + b"[1, 2, 3, 4]".len(),
        ),
        (
            b"a: &m\n  ? [1, 2, 3, 4]\n  : 1\nb:\n  <<: *m\n".as_slice(),
            9 * NODE_COST_BYTES + b"[1, 2, 3, 4]".len() + 1,
        ),
    ] {
        let exact = YamlProjectionLimits {
            max_alias_bytes: exact_bytes,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        assert_limit_boundary(
            src,
            exact,
            &[YamlProjectionLimits {
                max_alias_bytes: exact_bytes - 1,
                ..exact
            }],
        );
        assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
    }

    #[cfg(feature = "cst")]
    {
        use crate::model::cst::editor::BatchEditor;
        let alias_facts_at = |facts: &TreeFacts, src: &[u8], idx: u32| -> Vec<Vec<u8>> {
            facts
                .facts_for(idx)
                .iter()
                .filter_map(|e| match e.kind {
                    FK::YamlAlias(sp) => facts.resolve_span(sp, src).map(<[u8]>::to_vec),
                    _ => None,
                })
                .collect()
        };

        // 4. Single-hop direct alias key records `FK::YamlAlias` and `TapeProvenance::YamlAlias`.
        let single_tree = parse_cst(alias_scalar_key);
        let (stape, sfacts, sprov) =
            project_yaml_document_tape(&single_tree, 0, DuplicateKeyPolicy::Last).unwrap();
        let sfacts = sfacts.expect("facts present");
        assert_eq!(stape.raw_bytes(stape.nodes()[5]), Some(b"x".as_slice()));
        assert_eq!(alias_facts_at(&sfacts, stape.src(), 5), vec![b"k".to_vec()]);
        assert!(matches!(
            sprov[5],
            TapeProvenance::YamlAlias {
                alias_site,
                anchor_node,
            } if alias_bytes(&single_tree, alias_site) == Some(b"k")
                && anchor_bytes(&single_tree, anchor_node) == Some(b"k")
        ));

        // 5. Chained alias keys `&x -> &y -> *y` record `FK::YamlAlias` in hop order.
        let mut chain_tree = parse_cst(b"a: &x foo\nb: *x\nc: { *y : 1 }\n");
        let find_alias = |t: &CstTree, name: &[u8]| {
            (0..t.nodes().len() as u32)
                .map(NodeId)
                .find(|&n| t.is_kind(n, SK::YAML_ALIAS) && alias_bytes(t, n) == Some(name))
                .expect("alias present")
        };
        let (alias_x, alias_y) = (find_alias(&chain_tree, b"x"), find_alias(&chain_tree, b"y"));
        BatchEditor::run(&mut chain_tree, |ed| {
            let anc_y = ed.alloc_synth_token(TK::ANCHOR, 0, b"&y", &[], &[])?;
            ed.push_child(alias_x, ChildId::token(anc_y)?);
            Ok(())
        })
        .expect("attach &y anchor to *x");
        let (ctape, cfacts, cprov) =
            project_yaml_document_tape(&chain_tree, 0, DuplicateKeyPolicy::Last).unwrap();
        let cfacts = cfacts.expect("facts present");
        assert_eq!(ctape.raw_bytes(ctape.nodes()[7]), Some(b"foo".as_slice()));
        assert_eq!(
            alias_facts_at(&cfacts, ctape.src(), 7),
            vec![b"y".to_vec(), b"x".to_vec()]
        );
        assert_eq!(
            cprov[7],
            TapeProvenance::YamlAlias {
                alias_site: alias_y,
                anchor_node: alias_x,
            }
        );

        // 6. Shadowed alias keys leak zero `FK::YamlAlias` facts under `Last` and `First`.
        for (src, policy) in [
            (
                b"a: &k foo\nb: { *k : 1, foo : 2 }\n".as_slice(),
                DuplicateKeyPolicy::Last,
            ),
            (
                b"a: &k foo\nb: { foo : 1, *k : 2 }\n".as_slice(),
                DuplicateKeyPolicy::First,
            ),
        ] {
            let cst = parse_cst(src);
            let (tape, facts, _) = project_yaml_document_tape(&cst, 0, policy).unwrap();
            if let Some(facts) = facts {
                for idx in 0..tape.nodes().len() as u32 {
                    assert!(alias_facts_at(&facts, tape.src(), idx).is_empty());
                }
            }
        }

        // 7. Direct alias key gets `YamlAlias`; merged alias key gets `YamlInherited`.
        let mcst = parse_cst(b"a: &k foo\nm: &m { *k : 1 }\nb:\n  <<: *m\n");
        let (mtape, mfacts, mprov) =
            project_yaml_document_tape(&mcst, 0, DuplicateKeyPolicy::Last).unwrap();
        let mfacts = mfacts.expect("facts present");
        for &(idx, is_alias) in &[(5usize, true), (9, false)] {
            assert_eq!(mtape.raw_bytes(mtape.nodes()[idx]), Some(b"foo".as_slice()));
            assert_eq!(
                alias_facts_at(&mfacts, mtape.src(), idx as u32),
                vec![b"k".to_vec()]
            );
            assert_eq!(
                matches!(mprov[idx], TapeProvenance::YamlAlias { .. }),
                is_alias
            );
            assert_eq!(
                matches!(mprov[idx], TapeProvenance::YamlInherited { .. }),
                !is_alias
            );
        }

        let icst = parse_cst(b"a: &k foo\nb:\n  <<: { *k : 1 }\n");
        let (itape, ifacts, iprov) =
            project_yaml_document_tape(&icst, 0, DuplicateKeyPolicy::Last).unwrap();
        assert_eq!(itape.raw_bytes(itape.nodes()[5]), Some(b"foo".as_slice()));
        assert_eq!(
            alias_facts_at(&ifacts.expect("facts"), itape.src(), 5),
            vec![b"k".to_vec()]
        );
        assert!(matches!(iprov[5], TapeProvenance::YamlInherited { .. }));
    }
}

#[test]
fn yaml_inline_merge_nested_shadowed_values_validated() {
    for bad_inline in [
        b"<<:\n  x:\n    y: *missing\n    y: 2\n".as_slice(),
        b"<<:\n  x:\n    y: !undef!tag 1\n    y: 2\n".as_slice(),
        b"<<:\n  x:\n    y: !!int 'bad'\n    y: 2\n".as_slice(),
        b"<<:\n  x:\n    y: 1\n    <<: { y: *missing }\n".as_slice(),
        b"<<:\n  x:\n    <<: { y: *missing, y: 2 }\n".as_slice(),
        b"<<:\n  x:\n    - y: *missing\n      y: 2\n".as_slice(),
        b"<<:\n  x:\n    - y: !undef!tag 1\n      y: 2\n".as_slice(),
    ] {
        assert_syntax_err_all(bad_inline);
    }

    for bad_first in [
        b"<<:\n  x:\n    y: 1\n    y: *missing\n".as_slice(),
        b"<<:\n  x:\n    y: 1\n    y: !undef!tag 2\n".as_slice(),
        b"<<:\n  x:\n    - y: 1\n      y: *missing\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape_with_opts(
                bad_first,
                opts_with_depth(bad_first, DEFAULT_YAML_MAX_DEPTH, DuplicateKeyPolicy::First)
            )
            .unwrap_err(),
            EE::SyntaxError
        );
        assert_yaml_zero_cst_matches_cst(bad_first, DuplicateKeyPolicy::First);
    }

    for tag_case in [
        b"%TAG !e! tag:example.com,2000:app/\n---\n<<:\n  x:\n    y: !e!foo 1\n    y: 2\n"
            .as_slice(),
        b"%TAG !e! tag:example.com,2000:app/\n---\na: &a\n  <<:\n    x:\n      y: !e!foo 1\n      y: 2\nb: *a\n"
            .as_slice(),
        b"%TAG !e! tag:example.com,2000:app/\n---\na: &a\n  y: !e!foo 1\n  y: 2\nb:\n  <<:\n    x: *a\n"
            .as_slice(),
        b"%TAG !e! tag:example.com,2000:app/\n---\na: &a\n  y: !e!foo 1\n  y: 2\nb:\n  <<:\n    x:\n      <<: *a\n"
            .as_slice(),
    ] {
        let exact = YamlProjectionLimits {
            max_expanded_tag_bytes: 28,
            ..YamlProjectionLimits::for_source_len(tag_case.len())
        };
        assert_limit_boundary(
            tag_case,
            exact,
            &[YamlProjectionLimits {
                max_expanded_tag_bytes: 27,
                ..exact
            }],
        );
    }

    #[cfg(feature = "cst")]
    {
        let cst = parse_cst(b"<<:\n  x: &a\n    y: 1\n");
        let (tape, facts, prov) =
            project_yaml_document_tape(&cst, 0, DuplicateKeyPolicy::Last).unwrap();
        let facts = facts.expect("facts present");
        assert_eq!(tape.nodes().len(), 5);
        assert!(matches!(prov[0], TapeProvenance::Direct(_)));
        assert_eq!(tape.raw_bytes(tape.nodes()[1]), Some(b"x".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[3]), Some(b"y".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[4]), Some(b"1".as_slice()));
        for p in &prov[1..5] {
            assert!(matches!(p, TapeProvenance::YamlInherited { .. }));
        }
        for idx in 0..tape.nodes().len() as u32 {
            assert!(
                !facts
                    .facts_for(idx)
                    .iter()
                    .any(|e| matches!(e.kind, FK::YamlAnchor(_)))
            );
        }
    }
}

#[test]
fn yaml_validate_subtree_depth_and_map_budget_precheck() {
    #[cfg(feature = "cst")]
    for (src, exact_depth) in [
        (b"a: [[[[1]]]]\na: 2\n".as_slice(), 5usize),
        (b"a: {b: {c: {d: 1}}}\na: 2\n".as_slice(), 4usize),
        (b"? [[[1]]]\n: 2\n".as_slice(), 4usize),
        (b"? {x: {y: 1}}\n: 2\n".as_slice(), 3usize),
    ] {
        let tree = parse_cst(src);
        let exact = YamlProjectionLimits {
            max_depth: exact_depth,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        let under = YamlProjectionLimits {
            max_depth: exact_depth - 1,
            ..exact
        };
        assert!(
            project_yaml_document_tape_with_opts(
                &tree,
                0,
                opts_for(DuplicateKeyPolicy::Last, exact)
            )
            .is_ok()
        );
        assert_eq!(
            project_yaml_document_tape_with_opts(
                &tree,
                0,
                opts_for(DuplicateKeyPolicy::Last, under)
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }

    let mut big_map = String::from("a: &big {");
    for i in 0..200 {
        if i > 0 {
            big_map.push_str(", ");
        }
        let _ = write!(big_map, "k{i}: {i}");
    }
    big_map.push_str("}\nb: { *big : 1 }\n");
    for tight in [
        YamlProjectionLimits {
            max_alias_nodes: 10,
            ..YamlProjectionLimits::for_source_len(big_map.len())
        },
        YamlProjectionLimits {
            max_alias_nodes: 100_000,
            max_alias_bytes: 8 * NODE_COST_BYTES,
            ..YamlProjectionLimits::for_source_len(big_map.len())
        },
    ] {
        assert_all_paths_err(
            big_map.as_bytes(),
            tight,
            Some(EE::Limit(CstLimitError::NodeLimitExceeded)),
            true,
            false,
        );
    }

    for (src, exact_nodes) in [
        (
            b"a: &m {k0: 0, k1: 1, k2: 2}\nb: { *m : 1 }\n".as_slice(),
            8,
        ),
        (b"a: &m {<<: {}, k0: 0}\nb: { *m : 1 }\n".as_slice(), 6),
    ] {
        let exact = YamlProjectionLimits {
            max_alias_nodes: exact_nodes,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        assert_limit_boundary(
            src,
            exact,
            &[YamlProjectionLimits {
                max_alias_nodes: exact_nodes - 1,
                ..exact
            }],
        );
    }
}

#[cfg(feature = "cst")]
#[test]
fn yaml_self_referential_merge_materialize_rejected() {
    use crate::formats::yaml::cst::YamlCstAdapter;
    use crate::model::cst::driver::{CstEditDriver, EditStep};

    let mut tree = parse_cst(b"a: &m\n  b:\n    <<: *m\n");
    let target_map = (0..tree.nodes().len() as u32)
        .map(NodeId)
        .find(|&n| tree.is_kind(n, SK::MAPPING) && tree.node_has_flag(n, NF::MERGED_MAP))
        .expect("merged child mapping present");
    let source_entry = tree.parent_of(target_map);
    assert!(tree.is_kind(source_entry, SK::ENTRY));
    assert!(tree.is_ancestor_of(source_entry, target_map));

    let adapter = YamlCstAdapter::default();
    let mut unshared = Vec::new();
    assert_eq!(
        adapter.resolve_step_mut(
            &mut tree,
            target_map,
            EditStep::Key("b"),
            true,
            &mut unshared
        ),
        Err(EE::SyntaxError)
    );
    assert!(unshared.is_empty());
    assert_eq!(
        adapter.resolve_provenance_mut(
            &mut tree,
            TapeProvenance::YamlInherited {
                target_map,
                source_node: source_entry,
            },
            true,
            &mut unshared,
        ),
        Err(EE::SyntaxError)
    );
    assert!(unshared.is_empty());
}

#[cfg(feature = "cst")]
#[test]
fn yaml_self_referential_alias_unshare_rejected() {
    use crate::formats::yaml::cst::YamlCstAdapter;
    use crate::model::cst::driver::{CstEditDriver, EditStep, MutationKind};

    let mut tree = parse_cst(b"a: &a [*a]\n");
    let find = |k: SK| {
        (0..tree.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| tree.is_kind(n, k))
            .unwrap()
    };
    let (seq, alias) = (find(SK::SEQUENCE), find(SK::YAML_ALIAS));
    let adapter = YamlCstAdapter::default();
    let mut unshared = Vec::new();

    assert_eq!(
        super::super::anchors::prepare_mutation(
            &mut tree,
            ChildId::node(alias).unwrap(),
            MutationKind::ValueReplace,
            true,
            &mut unshared,
        ),
        Err(EE::SyntaxError)
    );
    assert!(unshared.is_empty());
    assert_eq!(
        adapter.resolve_step_mut(&mut tree, alias, EditStep::Index(0), true, &mut unshared),
        Err(EE::SyntaxError)
    );
    assert!(unshared.is_empty());
    assert_eq!(
        adapter.resolve_provenance_mut(
            &mut tree,
            TapeProvenance::YamlAlias {
                alias_site: alias,
                anchor_node: seq,
            },
            true,
            &mut unshared,
        ),
        Err(EE::SyntaxError)
    );
    assert!(unshared.is_empty());
}

#[test]
fn yaml_chained_merge_sequence_queued_target_budget() {
    for (src, exact_nodes) in [
        (
            b"m1: &m1\n  <<: [{}, {}]\nr:\n  <<: [*m1, {}]\n".as_slice(),
            11usize,
        ),
        (b"<<: [{<<: [{}, {}]}, {}]\n".as_slice(), 7usize),
    ] {
        let exact = YamlProjectionLimits {
            max_alias_nodes: exact_nodes,
            max_alias_bytes: exact_nodes * NODE_COST_BYTES,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        assert_limit_boundary(
            src,
            exact,
            &[
                YamlProjectionLimits {
                    max_alias_nodes: exact_nodes - 1,
                    ..exact
                },
                YamlProjectionLimits {
                    max_alias_bytes: exact_nodes * NODE_COST_BYTES - 1,
                    ..exact
                },
            ],
        );
    }

    let mut chained = String::from("<<: ");
    let (depth, width) = (8usize, 20usize);
    for _ in 0..depth {
        chained.push_str("[{<<: ");
    }
    chained.push_str("[{}");
    for _ in 1..width {
        chained.push_str(", {}");
    }
    chained.push(']');
    for _ in 0..depth {
        chained.push('}');
        for _ in 1..width {
            chained.push_str(", {}");
        }
        chained.push(']');
    }
    chained.push('\n');

    for lim in [
        YamlProjectionLimits {
            max_alias_nodes: 30,
            ..YamlProjectionLimits::for_source_len(chained.len())
        },
        YamlProjectionLimits {
            max_alias_nodes: 100_000,
            max_alias_bytes: 30 * NODE_COST_BYTES,
            ..YamlProjectionLimits::for_source_len(chained.len())
        },
    ] {
        assert_all_paths_err(
            chained.as_bytes(),
            lim,
            Some(EE::Limit(CstLimitError::NodeLimitExceeded)),
            true,
            false,
        );
    }
}

#[cfg(feature = "cst")]
#[test]
fn yaml_self_referential_merge_delete_no_partial_mutation() {
    use crate::formats::yaml::cst::YamlCstAdapter;
    use crate::model::cst::driver::{CstEditDriver, MutationKind};

    let cases: &[&[u8]] = &[
        b"a: &a\n  y: 2\n  b:\n    x: 1\n    <<: *a\n  x: 99\n",
        b"a: &a\n  y: 2\n  b:\n    x: 1\n    <<: *a\n  x: 99\nc: *a\n",
        b"d: &d 1\na: &a\n  y: 2\n  b:\n    x: *d\n    <<: *a\n  x: 99\nc: *a\n",
    ];
    for &src in cases {
        let mut tree = parse_cst(src);
        let (orig_bytes, orig_nodes) = (tree.render(), tree.nodes().len());
        let b_map = (0..tree.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| tree.is_kind(n, SK::MAPPING) && tree.node_has_flag(n, NF::MERGED_MAP))
            .expect("merged mapping `b` present");
        let bx_entry = tree
            .children_of(b_map)
            .iter()
            .filter_map(|c| c.as_node())
            .find(|&n| tree.is_kind(n, SK::ENTRY))
            .expect("direct `x` entry present in `b`");

        let mut unshared = Vec::new();
        assert_eq!(
            YamlCstAdapter::default().prepare_mutation(
                &mut tree,
                ChildId::node(bx_entry).unwrap(),
                MutationKind::DeleteEntry,
                true,
                &mut unshared,
            ),
            Err(EE::SyntaxError)
        );
        assert!(unshared.is_empty());
        assert_eq!(tree.render(), orig_bytes);
        assert_eq!(tree.nodes().len(), orig_nodes);
    }
}

#[test]
fn yaml_ancestor_cycle_precedes_alias_limits() {
    for &src in &[
        b"a: &r\n  b:\n    <<: *r\n".as_slice(),
        b"a: &r\n  b:\n    <<: [*r]\n".as_slice(),
        b"a: &r\n  b:\n    - <<: *r\n".as_slice(),
    ] {
        let def = YamlProjectionLimits::for_source_len(src.len());
        let tight = YamlProjectionLimits {
            max_alias_nodes: 3,
            max_alias_depth: 1,
            ..def
        };
        assert_all_paths_err(src, def, Some(EE::SyntaxError), true, false);
        assert_all_paths_err(src, tight, Some(EE::SyntaxError), true, false);
    }

    for &src in &[
        b"a: &a {x: 1}\nb:\n  <<: *a\n".as_slice(),
        b"a: &a {x: 1}\nb:\n  <<: [*a]\n".as_slice(),
    ] {
        let single_hop = YamlProjectionLimits {
            max_alias_depth: 1,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        assert_all_paths_ok(src, single_hop, true, false);
    }

    let deep_inline_merge = b"<<: {<<: {<<: {x: 1}}}\n";
    let depth_one = YamlProjectionLimits {
        max_alias_depth: 1,
        ..YamlProjectionLimits::for_source_len(deep_inline_merge.len())
    };
    assert_all_paths_err(
        deep_inline_merge,
        depth_one,
        Some(EE::Limit(CstLimitError::NodeLimitExceeded)),
        true,
        false,
    );

    let value_cycle = b"a: &r\n  k1: 1\n  k2: 2\n  k3: 3\n  b: *r\n";
    let tight = YamlProjectionLimits {
        max_alias_nodes: 3,
        max_alias_depth: 1,
        ..YamlProjectionLimits::for_source_len(value_cycle.len())
    };
    assert_all_paths_err(value_cycle, tight, Some(EE::SyntaxError), true, false);
}

#[test]
fn yaml_tag_directive_whitespace_guard() {
    let reserved = b"%TAGFOO bar\n---\na: 1\n";
    let real_space = b"%TAG !e! tag:example.com,2000:\n---\na: 1\n";
    let real_tab = b"%TAG\t!e!\ttag:example.com,2000:\n---\na: 1\n";
    let zero_tags = YamlProjectionLimits {
        max_tag_handles: 0,
        ..YamlProjectionLimits::for_source_len(real_space.len())
    };

    let tape = parse_lim(reserved, DuplicateKeyPolicy::Last, zero_tags).unwrap();
    assert_eq!(tape.container_len(0), Some(1));
    assert_eq!(tape.raw_bytes(tape.nodes()[1]), Some(b"a".as_slice()));
    assert_eq!(tape.raw_bytes(tape.nodes()[2]), Some(b"1".as_slice()));
    assert!(parse_lim(reserved, DuplicateKeyPolicy::Refuse, zero_tags).is_ok());
    assert_all_paths_ok(reserved, zero_tags, true, true);

    for real_tag in [real_space.as_slice(), real_tab.as_slice()] {
        assert_all_paths_err(
            real_tag,
            zero_tags,
            Some(EE::Limit(CstLimitError::NodeLimitExceeded)),
            true,
            true,
        );
    }
}

#[test]
fn yaml_cyclic_and_non_cyclic_complex_alias_keys() {
    let cyclic_cases: &[&[u8]] = &[
        b"a: &r\n  *r : 1\n",
        b"a: &r\n  ? *r\n  : 1\n",
        b"a: &r { *r : 1 }\n",
        b"a: &r\n  b:\n    *r : 1\n",
        b"a: &r\n  - *r : 1\n",
        b"a: &r\n  <<: { *r : 1 }\n",
        b"a:\n  <<: &m\n    *m : 1\n",
        b"a:\n  <<: &s\n    - *s : 1\n",
        b"a: &r\n  ? [*r]\n  : 1\n",
        b"? &k [*k]\n: 1\n",
        b"a: &a\n  b: &b\n    *a : 1\n  b: 2\n  *b : 3\n",
    ];
    for &src in cyclic_cases {
        let limits = YamlProjectionLimits::for_source_len(src.len());
        assert_all_paths_err(src, limits, Some(EE::SyntaxError), true, true);
        assert_eq!(
            parse_yaml_to_tape_with_opts(
                src,
                opts_with_depth(src, DEFAULT_YAML_MAX_DEPTH, DuplicateKeyPolicy::Refuse)
            )
            .unwrap_err(),
            EE::SyntaxError
        );
        assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
    }
    for &src in &[
        b"a: &r\n  *r: 1\n".as_slice(),
        b"a: &r\n  b:\n    *r: 1\n".as_slice(),
    ] {
        assert_eq!(parse_yaml_to_tape(src).unwrap_err(), EE::SyntaxError);
        assert_eq!(validate_yaml(src).unwrap_err(), EE::SyntaxError);
        assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
    }

    for &(src, expected_key, expected_val) in &[
        (
            b"k: &k {x: 1}\nm:\n  *k : 2\n".as_slice(),
            b"{x: 1}".as_slice(),
            b"2".as_slice(),
        ),
        (
            b"k: &k {x: 1}\nm: { *k : 2 }\n".as_slice(),
            b"{x: 1}".as_slice(),
            b"2".as_slice(),
        ),
        (
            b"k: &k {x: 1}\nm:\n  ? *k\n  : 2\n".as_slice(),
            b"{x: 1}".as_slice(),
            b"2".as_slice(),
        ),
        (
            b"m:\n  a: &k {x: 1}\n  *k : 2\n".as_slice(),
            b"{x: 1}".as_slice(),
            b"2".as_slice(),
        ),
        (
            b"a: &r\n  x: &r {k: 1}\n  *r : 2\n".as_slice(),
            b"{k: 1}".as_slice(),
            b"2".as_slice(),
        ),
        (
            b"k: &k {x: 1}\nm:\n  ? [*k, *k]\n  : 2\n".as_slice(),
            b"[*k, *k]".as_slice(),
            b"2".as_slice(),
        ),
    ] {
        let limits = YamlProjectionLimits::for_source_len(src.len());
        let tape = parse_yaml_to_tape(src).expect("non-cyclic complex alias key must pass");
        assert!(tape.nodes().windows(2).any(|w| {
            tape.raw_bytes(w[0]) == Some(expected_key) && tape.raw_bytes(w[1]) == Some(expected_val)
        }));
        assert_all_paths_ok(src, limits, true, true);
        assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
        assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Refuse);
    }

    let key_anchor_self_val = b"m:\n  ? &k [1, 2]\n  : *k\n";
    assert!(parse_yaml_to_tape(key_anchor_self_val).is_ok());
    assert!(validate_yaml(key_anchor_self_val).is_ok());
    assert_yaml_zero_cst_matches_cst(key_anchor_self_val, DuplicateKeyPolicy::Last);
}

#[test]
fn yaml_hash_probe_cap_promotes_to_btree_fallback_across_all_paths() {
    let seed: u64 = 0x1234_5678_9ABC_DEF0;
    let mut keys: Vec<String> = Vec::new();
    let mut target_bucket: Option<usize> = None;
    let mut n = 0usize;
    while keys.len() < 80 {
        let k = format!("k{n}");
        let rk = RK::String(Cow::Borrowed(k.as_bytes()));
        let b = (hash_resolved_key(&rk, seed) as usize) & 255;
        match target_bucket {
            None => {
                target_bucket = Some(b);
                keys.push(k);
            }
            Some(tb) if b == tb => keys.push(k),
            _ => {}
        }
        n += 1;
    }

    // 1. DirectTapeSink path (no aliases/duplicates) + duplicate Refuse check.
    let mut doc = String::new();
    for (i, k) in keys.iter().enumerate() {
        writeln!(doc, "{k}: {i}").unwrap();
    }
    let lim = YamlProjectionLimits::for_source_len(doc.len());
    let tape = parse_yaml_to_tape_with_opts(
        doc.as_bytes(),
        opts_with_seed(DuplicateKeyPolicy::Refuse, lim, seed),
    )
    .expect("colliding keys must succeed via BTreeSet fallback");
    assert_eq!(tape.container_len(0), Some(80));

    let mut dup_doc = doc;
    writeln!(dup_doc, "{}: 999", keys[79]).unwrap();
    assert!(
        parse_yaml_to_tape_with_opts(
            dup_doc.as_bytes(),
            opts_with_seed(DuplicateKeyPolicy::Refuse, lim, seed),
        )
        .is_err()
    );

    // 2. FastProjector dedup_entries path.
    let tape_last = parse_yaml_to_tape_with_opts(
        dup_doc.as_bytes(),
        opts_with_seed(DuplicateKeyPolicy::Last, lim, seed),
    )
    .expect("dedup_entries BTreeMap fallback must succeed");
    assert_eq!(tape_last.container_len(0), Some(80));

    // 3. KeySet merge path (`<<: *base`).
    let mut merge_doc = String::from("base: &b\n");
    for (i, k) in keys.iter().enumerate() {
        writeln!(merge_doc, "  {k}: {i}").unwrap();
    }
    merge_doc.push_str("merged:\n  <<: *b\n");
    for (i, k) in keys.iter().take(70).enumerate() {
        writeln!(merge_doc, "  {k}: {}", i + 1000).unwrap();
    }
    let mlim = YamlProjectionLimits::for_source_len(merge_doc.len());
    let mtape = parse_yaml_to_tape_with_opts(
        merge_doc.as_bytes(),
        opts_with_seed(DuplicateKeyPolicy::Last, mlim, seed),
    )
    .expect("KeySet BTreeMap fallback during merge must succeed");
    assert_eq!(mtape.container_len(0), Some(2));
}
