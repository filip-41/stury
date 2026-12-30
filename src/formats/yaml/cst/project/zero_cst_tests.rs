use super::*;
#[cfg(feature = "cst")]
use crate::formats::yaml::cst::parse_yaml_cst;
use crate::formats::yaml::cst::{validate_yaml, validate_yaml_with_depth};
#[cfg(feature = "cst")]
use crate::model::cst::source::SourceBuf;
use alloc::string::String;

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
    let deep = b"a:\n  b:\n    c: 1\n";
    assert!(validate_yaml_with_depth(deep, 3).is_ok());
    assert_eq!(
        validate_yaml_with_depth(deep, 2).unwrap_err(),
        EE::Limit(CstLimitError::DepthExceeded)
    );
    assert!(parse_yaml_to_tape_with_depth(deep, 3, DuplicateKeyPolicy::Last).is_ok());
    assert_eq!(
        parse_yaml_to_tape_with_depth(deep, 2, DuplicateKeyPolicy::Last).unwrap_err(),
        EE::Limit(CstLimitError::DepthExceeded)
    );
    assert_eq!(
        for_each_yaml_doc_tape::<EE>(deep, 2, DuplicateKeyPolicy::Last, |_| Ok(())).unwrap_err(),
        EE::Limit(CstLimitError::DepthExceeded)
    );
    // Alias expansion that exceeds max_depth in FastBackend also reports DepthExceeded.
    let alias_deep = b"x: &x\n  b: 1\nc:\n  d: *x\n";
    assert!(parse_yaml_to_tape_with_depth(alias_deep, 3, DuplicateKeyPolicy::Last).is_ok());
    assert_eq!(
        parse_yaml_to_tape_with_depth(alias_deep, 2, DuplicateKeyPolicy::Last).unwrap_err(),
        EE::Limit(CstLimitError::DepthExceeded)
    );
    assert_eq!(
        for_each_yaml_doc_tape::<EE>(alias_deep, 2, DuplicateKeyPolicy::Last, |_| Ok(()))
            .unwrap_err(),
        EE::Limit(CstLimitError::DepthExceeded)
    );
}

#[test]
fn yaml_security_scoping_and_complex_key_regressions() {
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    // 1. Pre-charge scalar cap before decode on alias expansion.
    let big = alloc::format!("a: &s \"{}\"\nb: *s\n", "x".repeat(2048));
    let tight_bytes = YamlProjectionLimits {
        max_alias_bytes: 512,
        ..YamlProjectionLimits::for_source_len(big.len())
    };
    assert!(
        parse_yaml_to_tape_with_limits(big.as_bytes(), DuplicateKeyPolicy::Last, tight_bytes)
            .is_err()
    );

    // 2. Multi-doc stream shares StreamBudget across all `---` documents.
    let mut multi = Vec::new();
    for _ in 0..40 {
        multi.extend_from_slice(b"---\na: &x [1, 2, 3, 4]\nb: *x\n");
    }
    let tight_nodes = YamlProjectionLimits {
        max_alias_nodes: 50,
        ..YamlProjectionLimits::for_source_len(multi.len())
    };
    assert!(parse_yaml_to_tape_with_limits(&multi, DuplicateKeyPolicy::Last, tight_nodes).is_err());

    // 3. allow_aliases: false rejects direct aliases, key aliases, merge aliases, and validate.
    let no_alias = YamlProjectionLimits {
        allow_aliases: false,
        ..YamlProjectionLimits::default()
    };
    for src in [
        b"a: &x 1\nb: *x\n".as_slice(),
        b"a: &k key\n*k: 1\n".as_slice(),
        b"a: &m {x: 1}\nb:\n  <<: *m\n".as_slice(),
    ] {
        assert!(
            parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, no_alias).is_err(),
            "must reject alias in {:?}",
            core::str::from_utf8(src)
        );
        assert!(
            validate_yaml_with_limits(src, no_alias).is_err(),
            "validate must reject alias in {:?}",
            core::str::from_utf8(src)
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
        let tree = parse_yaml_cst(SourceBuf::from_utf8(redef.to_vec()).unwrap()).unwrap();
        let (ctape, _, _) = project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap();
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
    assert!(parse_yaml_to_tape_with_depth(ckey_dup, 128, DuplicateKeyPolicy::Refuse).is_err());
    assert_yaml_zero_cst_matches_cst(ckey_dup, DuplicateKeyPolicy::Refuse);
    assert_yaml_zero_cst_matches_cst(ckey_dup, DuplicateKeyPolicy::Last);

    // 7. Mid-stream UTF-8 BOM after `...` (including blank/comment/consecutive BOM lines and BOM before `---`).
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
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(bom_stream.to_vec()).unwrap())
                .expect("BOM stream CST parse");
            assert_eq!(tree.render(), bom_stream);
        }
    }

    // 8. Mismatched flow bracket rejected.
    assert!(validate_yaml(b"[1, 2}\n").is_err());

    // 9. allow_aliases: false rejects dropped dup keys, complex keys, and shadowed merge maps.
    for alias_bypass in [
        b"x: &x 1\nk: *x\nk: 2\n".as_slice(),
        b"x: &x 1\n? [*x]\n: 2\n".as_slice(),
        b"x: &x 1\nt:\n  k: 2\n  <<: {k: *x}\n".as_slice(),
    ] {
        assert!(
            parse_yaml_to_tape_with_limits(alias_bypass, DuplicateKeyPolicy::Last, no_alias)
                .is_err(),
            "parse_yaml_to_tape_with_limits bypassed allow_aliases for {:?}",
            core::str::from_utf8(alias_bypass)
        );
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                alias_bypass,
                DuplicateKeyPolicy::Last,
                no_alias,
                |_| Ok(()),
            )
            .is_err(),
            "for_each_yaml_doc_tape_with_limits bypassed allow_aliases for {:?}",
            core::str::from_utf8(alias_bypass)
        );
        let ref_err =
            validate_yaml_refuse_dups_with_limits_offset(alias_bypass, no_alias, YamlSchema::Core)
                .expect_err("validate_yaml_refuse_dups_with_limits_offset must reject alias");
        assert!(
            !ref_err.duplicate_key,
            "expected alias error rather than dup key for {:?}",
            core::str::from_utf8(alias_bypass)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(alias_bypass.to_vec()).unwrap())
                .expect("valid YAML CST with anchor");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    no_alias,
                )
                .is_err(),
                "project_yaml_document_tape_with_limits bypassed allow_aliases for {:?}",
                core::str::from_utf8(alias_bypass)
            );
        }
    }

    // 10. Multi-doc %TAG expansion budget is shared across `---` documents.
    let mut tag_stream = Vec::new();
    for _ in 0..8 {
        tag_stream.extend_from_slice(b"%TAG !e! tag:example.com,2000:app/\n---\n!e!foo bar\n...\n");
    }
    let tight_tags = YamlProjectionLimits {
        max_expanded_tag_bytes: 64,
        ..YamlProjectionLimits::for_source_len(tag_stream.len())
    };
    assert!(
        validate_yaml_with_limits(&tag_stream, tight_tags).is_err(),
        "validate_yaml_with_limits must enforce shared max_expanded_tag_bytes"
    );
    assert!(
        parse_yaml_to_tape_with_limits(&tag_stream, DuplicateKeyPolicy::Last, tight_tags).is_err(),
        "parse_yaml_to_tape_with_limits must enforce shared max_expanded_tag_bytes"
    );
    assert!(
        for_each_yaml_doc_tape_with_limits::<EE>(
            &tag_stream,
            DuplicateKeyPolicy::Last,
            tight_tags,
            |_| Ok(()),
        )
        .is_err(),
        "for_each_yaml_doc_tape_with_limits must enforce shared max_expanded_tag_bytes"
    );

    // 11. Custom max_tag_handles and max_tag_prefix_bytes are enforced across all entry points.
    let tag_dir_src = b"%TAG !e! tag:example.com,2000:app/\n---\nfoo: bar\n";
    let no_tag_handles = YamlProjectionLimits {
        max_tag_handles: 0,
        ..YamlProjectionLimits::for_source_len(tag_dir_src.len())
    };
    let short_tag_prefix = YamlProjectionLimits {
        max_tag_prefix_bytes: 8,
        ..YamlProjectionLimits::for_source_len(tag_dir_src.len())
    };
    for lim in [no_tag_handles, short_tag_prefix] {
        assert!(validate_yaml_with_limits(tag_dir_src, lim).is_err());
        assert!(
            validate_yaml_refuse_dups_with_limits_offset(tag_dir_src, lim, YamlSchema::Core)
                .is_err()
        );
        assert!(
            parse_yaml_to_tape_with_limits(tag_dir_src, DuplicateKeyPolicy::Last, lim).is_err()
        );
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                tag_dir_src,
                DuplicateKeyPolicy::Last,
                lim,
                |_| Ok(()),
            )
            .is_err()
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(tag_dir_src.to_vec()).unwrap())
                .expect("CST parse for %TAG directive");
            assert!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, lim,)
                    .is_err()
            );
        }
    }
    // Raising max_tag_handles above default 64 and max_tag_prefix_bytes above default 4096
    // must work identically across all non-CST limit-accepting entry points.
    let mut many_handles = String::new();
    for i in 0..65 {
        use core::fmt::Write;
        writeln!(many_handles, "%TAG !t{i}! tag:example.com,2000:app{i}/").unwrap();
    }
    many_handles.push_str("---\nfoo: bar\n");
    let many_handles_bytes = many_handles.as_bytes();
    let default_many = YamlProjectionLimits::for_source_len(many_handles_bytes.len());
    let raised_handles = YamlProjectionLimits {
        max_tag_handles: 65,
        ..default_many
    };
    assert!(validate_yaml_with_limits(many_handles_bytes, default_many).is_err());
    assert!(validate_yaml_with_limits(many_handles_bytes, raised_handles).is_ok());
    assert!(
        validate_yaml_refuse_dups_with_limits_offset(
            many_handles_bytes,
            raised_handles,
            YamlSchema::Core,
        )
        .is_ok()
    );
    assert!(
        parse_yaml_to_tape_with_limits(
            many_handles_bytes,
            DuplicateKeyPolicy::Last,
            raised_handles,
        )
        .is_ok()
    );
    assert!(
        for_each_yaml_doc_tape_with_limits::<EE>(
            many_handles_bytes,
            DuplicateKeyPolicy::Last,
            raised_handles,
            |_| Ok(()),
        )
        .is_ok()
    );

    let long_prefix = alloc::format!(
        "%TAG !e! tag:example.com,2000:{}/\n---\nfoo: bar\n",
        "a".repeat(4075)
    );
    let long_prefix_bytes = long_prefix.as_bytes();
    let default_long = YamlProjectionLimits::for_source_len(long_prefix_bytes.len());
    let raised_prefix = YamlProjectionLimits {
        max_tag_prefix_bytes: 4097,
        ..default_long
    };
    assert!(validate_yaml_with_limits(long_prefix_bytes, default_long).is_err());
    assert!(validate_yaml_with_limits(long_prefix_bytes, raised_prefix).is_ok());
    assert!(
        validate_yaml_refuse_dups_with_limits_offset(
            long_prefix_bytes,
            raised_prefix,
            YamlSchema::Core,
        )
        .is_ok()
    );
    assert!(
        parse_yaml_to_tape_with_limits(long_prefix_bytes, DuplicateKeyPolicy::Last, raised_prefix,)
            .is_ok()
    );
    assert!(
        for_each_yaml_doc_tape_with_limits::<EE>(
            long_prefix_bytes,
            DuplicateKeyPolicy::Last,
            raised_prefix,
            |_| Ok(()),
        )
        .is_ok()
    );

    // Explicit seed entry point agrees with default seed on >16-key mappings (crossing
    // `SMALL_MAP_DEDUP_THRESHOLD`) across both `DirectTapeSink` and `FastBackend::hash_seed`.
    let mut seeded_plain = String::new();
    for i in 0..24 {
        use core::fmt::Write;
        writeln!(seeded_plain, "k{i:02}: {i}").unwrap();
    }
    let seeded_src = seeded_plain.as_bytes();
    let seeded_lim = YamlProjectionLimits::for_source_len(seeded_src.len());
    let seeded_tape_a = parse_yaml_to_tape_with_limits_and_seed(
        seeded_src,
        DuplicateKeyPolicy::Refuse,
        seeded_lim,
        YamlSchema::Core,
        0xDEAD_BEEF_CAFE_BABE,
    )
    .expect("seeded YAML plain parse A should succeed");
    let seeded_tape_b = parse_yaml_to_tape_with_limits_and_seed(
        seeded_src,
        DuplicateKeyPolicy::Refuse,
        seeded_lim,
        YamlSchema::Core,
        0x0FED_CBA9_8765_4321,
    )
    .expect("seeded YAML plain parse B should succeed");
    let default_tape =
        parse_yaml_to_tape_with_limits(seeded_src, DuplicateKeyPolicy::Refuse, seeded_lim)
            .expect("default-seeded YAML plain parse should succeed");
    assert_eq!(seeded_tape_a.container_len(0), Some(24));
    assert_eq!(seeded_tape_a.nodes().len(), default_tape.nodes().len());
    assert_eq!(seeded_tape_b.nodes().len(), default_tape.nodes().len());

    let mut seeded_plain_dup = seeded_plain;
    seeded_plain_dup.push_str("k05: 999\n");
    let dup_bytes = seeded_plain_dup.as_bytes();
    assert!(
        parse_yaml_to_tape_with_limits_and_seed(
            dup_bytes,
            DuplicateKeyPolicy::Refuse,
            YamlProjectionLimits::for_source_len(dup_bytes.len()),
            YamlSchema::Core,
            42,
        )
        .is_err()
    );

    let mut seeded_alias = String::from("base: &b 1\nk01: *b\nk02: !!str 2\n");
    for i in 3..24 {
        use core::fmt::Write;
        writeln!(seeded_alias, "k{i:02}: {i}").unwrap();
    }
    let alias_src = seeded_alias.as_bytes();
    let alias_lim = YamlProjectionLimits::for_source_len(alias_src.len());
    let alias_tape_a = parse_yaml_to_tape_with_limits_and_seed(
        alias_src,
        DuplicateKeyPolicy::Refuse,
        alias_lim,
        YamlSchema::Core,
        0xDEAD_BEEF_CAFE_BABE,
    )
    .expect("seeded YAML alias/tag parse A should succeed");
    let alias_tape_b = parse_yaml_to_tape_with_limits_and_seed(
        alias_src,
        DuplicateKeyPolicy::Refuse,
        alias_lim,
        YamlSchema::Core,
        0x0FED_CBA9_8765_4321,
    )
    .expect("seeded YAML alias/tag parse B should succeed");
    let alias_default =
        parse_yaml_to_tape_with_limits(alias_src, DuplicateKeyPolicy::Refuse, alias_lim)
            .expect("default-seeded YAML alias/tag parse should succeed");
    assert_eq!(alias_tape_a.container_len(0), Some(24));
    assert_eq!(alias_tape_a.nodes().len(), alias_default.nodes().len());
    assert_eq!(alias_tape_b.nodes().len(), alias_default.nodes().len());

    let mut alias_dup = seeded_alias;
    alias_dup.push_str("k05: *b\n");
    let alias_dup_bytes = alias_dup.as_bytes();
    let alias_dup_lim = YamlProjectionLimits::for_source_len(alias_dup_bytes.len());
    assert!(
        parse_yaml_to_tape_with_limits_and_seed(
            alias_dup_bytes,
            DuplicateKeyPolicy::Refuse,
            alias_dup_lim,
            YamlSchema::Core,
            42,
        )
        .is_err()
    );
    let alias_dup_last_a = parse_yaml_to_tape_with_limits_and_seed(
        alias_dup_bytes,
        DuplicateKeyPolicy::Last,
        alias_dup_lim,
        YamlSchema::Core,
        0xDEAD_BEEF_CAFE_BABE,
    )
    .expect("seeded YAML alias/tag Last-policy dedup A should succeed");
    let alias_dup_last_b = parse_yaml_to_tape_with_limits_and_seed(
        alias_dup_bytes,
        DuplicateKeyPolicy::Last,
        alias_dup_lim,
        YamlSchema::Core,
        0x0FED_CBA9_8765_4321,
    )
    .expect("seeded YAML alias/tag Last-policy dedup B should succeed");
    assert_eq!(alias_dup_last_a.container_len(0), Some(24));
    assert_eq!(
        alias_dup_last_a.nodes().len(),
        alias_dup_last_b.nodes().len()
    );

    // Raising max_tag_handles / max_tag_prefix_bytes on a second document after Doc 0 has
    // already been emitted through DirectTapeSink.
    let mut doc2_handles = String::from("first: 1\n...\n");
    for i in 0..65 {
        use core::fmt::Write;
        writeln!(doc2_handles, "%TAG !t{i}! tag:example.com,2000:app{i}/").unwrap();
    }
    doc2_handles.push_str("---\nfoo: bar\n");
    let doc2_handles_bytes = doc2_handles.as_bytes();
    let doc2_default_handles = YamlProjectionLimits::for_source_len(doc2_handles_bytes.len());
    let doc2_raised_handles = YamlProjectionLimits {
        max_tag_handles: 65,
        ..doc2_default_handles
    };
    let mut emitted = 0usize;
    assert!(
        for_each_yaml_doc_tape_with_limits::<EE>(
            doc2_handles_bytes,
            DuplicateKeyPolicy::Last,
            doc2_default_handles,
            |_| {
                emitted += 1;
                Ok(())
            },
        )
        .is_err()
    );
    assert_eq!(emitted, 1, "Doc 0 should be emitted before Doc 1 fails");
    emitted = 0;
    assert!(
        for_each_yaml_doc_tape_with_limits::<EE>(
            doc2_handles_bytes,
            DuplicateKeyPolicy::Last,
            doc2_raised_handles,
            |_| {
                emitted += 1;
                Ok(())
            },
        )
        .is_ok()
    );
    assert_eq!(emitted, 2);

    let doc2_prefix = alloc::format!(
        "first: 1\n...\n%TAG !e! tag:example.com,2000:{}/\n---\nfoo: bar\n",
        "a".repeat(4075)
    );
    let doc2_prefix_bytes = doc2_prefix.as_bytes();
    let doc2_default_prefix = YamlProjectionLimits::for_source_len(doc2_prefix_bytes.len());
    let doc2_raised_prefix = YamlProjectionLimits {
        max_tag_prefix_bytes: 4097,
        ..doc2_default_prefix
    };
    emitted = 0;
    assert!(
        for_each_yaml_doc_tape_with_limits::<EE>(
            doc2_prefix_bytes,
            DuplicateKeyPolicy::Last,
            doc2_default_prefix,
            |_| {
                emitted += 1;
                Ok(())
            },
        )
        .is_err()
    );
    assert_eq!(emitted, 1, "Doc 0 should be emitted before Doc 1 fails");
    emitted = 0;
    assert!(
        for_each_yaml_doc_tape_with_limits::<EE>(
            doc2_prefix_bytes,
            DuplicateKeyPolicy::Last,
            doc2_raised_prefix,
            |_| {
                emitted += 1;
                Ok(())
            },
        )
        .is_ok()
    );
    assert_eq!(emitted, 2);

    // 12. Inner tags on complex mapping keys must not be stripped during canonicalization.
    let tagged_ckey = b"? !!str 1: a\n: 10\n? 1: a\n: 20\n";
    assert_yaml_zero_cst_matches_cst(tagged_ckey, DuplicateKeyPolicy::Refuse);
    assert_yaml_zero_cst_matches_cst(tagged_ckey, DuplicateKeyPolicy::Last);
    let tape = parse_yaml_to_tape_with_depth(tagged_ckey, 128, DuplicateKeyPolicy::Refuse)
        .expect("tagged and untagged complex keys must stay distinct");
    assert_eq!(tape.container_len(0), Some(2));
    let outer_and_inner_ckey = b"? &outer\n  !!str 1: a\n: 10\n? !!str 1: a\n: 20\n";
    assert!(
        parse_yaml_to_tape_with_depth(outer_and_inner_ckey, 128, DuplicateKeyPolicy::Refuse)
            .is_err()
    );
    assert_yaml_zero_cst_matches_cst(outer_and_inner_ckey, DuplicateKeyPolicy::Refuse);
    assert_yaml_zero_cst_matches_cst(outer_and_inner_ckey, DuplicateKeyPolicy::Last);
}

#[test]
fn skip_balanced_flow_mismatch_memoization_and_valid_multiline() {
    let deep_same_line = alloc::format!("{}{}", "[".repeat(128), "}");
    let deep_multiline = alloc::format!("{}\n{}", "[".repeat(128), "}");
    let nested_mismatch_seq = b"[ [1, 2}, [3, 4] ]";
    let nested_mismatch_map = b"{ a: [1, 2} ]";
    for bad in [
        deep_same_line.as_bytes(),
        deep_multiline.as_bytes(),
        nested_mismatch_seq.as_slice(),
        nested_mismatch_map.as_slice(),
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
    let after_nl = b"\n\xEF\xBB\xBFfoo\n";
    let tape_nl = parse_yaml_to_tape(after_nl).expect("BOM after leading newline");
    assert_eq!(
        tape_nl.raw_bytes(tape_nl.nodes()[0]),
        Some("\u{FEFF}foo".as_bytes()),
        "BOM after leading newline must not be stripped as stream BOM"
    );
    assert_yaml_zero_cst_matches_cst(after_nl, DuplicateKeyPolicy::Last);

    let double_bom = b"\xEF\xBB\xBF\xEF\xBB\xBFfoo\n";
    let tape_double = parse_yaml_to_tape(double_bom).expect("double leading BOM");
    assert_eq!(
        tape_double.raw_bytes(tape_double.nodes()[0]),
        Some("\u{FEFF}foo".as_bytes()),
        "second consecutive BOM must stay literal"
    );
    assert_yaml_zero_cst_matches_cst(double_bom, DuplicateKeyPolicy::Last);

    let bom_only = b"\xEF\xBB\xBF";
    let tape_only = parse_yaml_to_tape(bom_only).expect("BOM-only YAML stream");
    assert_eq!(tape_only.nodes()[0].kind(), Some(NK::Null));
    assert_yaml_zero_cst_matches_cst(bom_only, DuplicateKeyPolicy::Last);

    let trailing_bom = b"a: 1\n...\n\xEF\xBB\xBF";
    let mut docs = 0usize;
    for_each_yaml_doc_tape::<EE>(
        trailing_bom,
        DEFAULT_YAML_MAX_DEPTH,
        DuplicateKeyPolicy::Last,
        |_| {
            docs += 1;
            Ok(())
        },
    )
    .expect("trailing BOM after ...");
    assert_eq!(docs, 1);
    assert_yaml_zero_cst_matches_cst(trailing_bom, DuplicateKeyPolicy::Last);
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(trailing_bom.to_vec()).unwrap())
            .expect("CST parse for trailing BOM after ...");
        assert_eq!(tree.render().as_slice(), trailing_bom);
    }

    let after_end_double_bom = b"a: 1\n...\n\xEF\xBB\xBF\xEF\xBB\xBFfoo\n";
    let mut second_doc_bytes: Vec<Option<Vec<u8>>> = Vec::new();
    for_each_yaml_doc_tape::<EE>(
        after_end_double_bom,
        DEFAULT_YAML_MAX_DEPTH,
        DuplicateKeyPolicy::Last,
        |tape| {
            second_doc_bytes.push(tape.raw_bytes(tape.nodes()[0]).map(<[u8]>::to_vec));
            Ok(())
        },
    )
    .expect("consecutive same-line BOMs after ...");
    assert_eq!(second_doc_bytes.len(), 2);
    assert_eq!(
        second_doc_bytes[1].as_deref(),
        Some("\u{FEFF}foo".as_bytes()),
        "second consecutive same-line BOM after ... must stay literal"
    );
    assert_yaml_zero_cst_matches_cst(after_end_double_bom, DuplicateKeyPolicy::Last);
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(after_end_double_bom.to_vec()).unwrap())
            .expect("CST parse for consecutive same-line BOMs after ...");
        assert_eq!(tree.render().as_slice(), after_end_double_bom);
    }

    let after_end_nl_boms = b"a: 1\n...\n\xEF\xBB\xBF\n\xEF\xBB\xBFb: 2\n";
    let mut nl_doc_keys: Vec<Option<Vec<u8>>> = Vec::new();
    for_each_yaml_doc_tape::<EE>(
        after_end_nl_boms,
        DEFAULT_YAML_MAX_DEPTH,
        DuplicateKeyPolicy::Last,
        |tape| {
            assert_eq!(tape.nodes()[0].kind(), Some(NK::Object));
            nl_doc_keys.push(tape.raw_bytes(tape.nodes()[1]).map(<[u8]>::to_vec));
            Ok(())
        },
    )
    .expect("newline-separated BOMs after ...");
    assert_eq!(nl_doc_keys.len(), 2);
    assert_eq!(
        nl_doc_keys[1].as_deref(),
        Some(b"b".as_slice()),
        "newline-separated BOMs after ... must both be stripped"
    );
    assert_yaml_zero_cst_matches_cst(after_end_nl_boms, DuplicateKeyPolicy::Last);
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(after_end_nl_boms.to_vec()).unwrap())
            .expect("CST parse for newline-separated BOMs after ...");
        assert_eq!(tree.render().as_slice(), after_end_nl_boms);
    }

    // Consecutive BOM before `---` must keep the second BOM literal instead of
    // misclassifying it as a `BOM + ---` document start marker.
    let double_bom_dashes = b"\xEF\xBB\xBF\xEF\xBB\xBF---\n";
    let mut dash_docs = Vec::new();
    for_each_yaml_doc_tape::<EE>(
        double_bom_dashes,
        DEFAULT_YAML_MAX_DEPTH,
        DuplicateKeyPolicy::Last,
        |tape| {
            dash_docs.push((
                tape.nodes()[0].kind(),
                tape.raw_bytes(tape.nodes()[0]).map(<[u8]>::to_vec),
            ));
            Ok(())
        },
    )
    .expect("double BOM followed by ---");
    assert_eq!(dash_docs.len(), 1);
    assert_eq!(dash_docs[0].0, Some(NK::String));
    assert_eq!(dash_docs[0].1.as_deref(), Some("\u{FEFF}---".as_bytes()));
    assert_yaml_zero_cst_matches_cst(double_bom_dashes, DuplicateKeyPolicy::Last);
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(double_bom_dashes.to_vec()).unwrap())
            .expect("CST parse for double BOM followed by ---");
        assert_eq!(tree.render().as_slice(), double_bom_dashes);
    }

    let double_bom_dashes_map = b"\xEF\xBB\xBF\xEF\xBB\xBF---\na: 1\n";
    assert!(parse_yaml_to_tape(double_bom_dashes_map).is_err());
    assert!(validate_yaml(double_bom_dashes_map).is_err());
    assert_yaml_zero_cst_matches_cst(double_bom_dashes_map, DuplicateKeyPolicy::Last);

    let after_end_double_bom_dashes_map = b"a: 1\n...\n\xEF\xBB\xBF\xEF\xBB\xBF---\nb: 2\n";
    assert!(parse_yaml_to_tape(after_end_double_bom_dashes_map).is_err());
    assert!(validate_yaml(after_end_double_bom_dashes_map).is_err());
    assert_yaml_zero_cst_matches_cst(after_end_double_bom_dashes_map, DuplicateKeyPolicy::Last);

    let double_bom_dashes_key = b"\xEF\xBB\xBF\xEF\xBB\xBF--- : 1\n";
    let tape_bom_key =
        parse_yaml_to_tape(double_bom_dashes_key).expect("double BOM before --- mapping key");
    assert_eq!(tape_bom_key.nodes()[0].kind(), Some(NK::Object));
    assert_eq!(
        tape_bom_key.raw_bytes(tape_bom_key.nodes()[1]),
        Some("\u{FEFF}---".as_bytes())
    );
    assert_yaml_zero_cst_matches_cst(double_bom_dashes_key, DuplicateKeyPolicy::Last);

    let bom_then_end = b"\xEF\xBB\xBF...\n";
    let mut end_docs = 0usize;
    for_each_yaml_doc_tape::<EE>(
        bom_then_end,
        DEFAULT_YAML_MAX_DEPTH,
        DuplicateKeyPolicy::Last,
        |tape| {
            assert_eq!(tape.nodes()[0].kind(), Some(NK::Null));
            end_docs += 1;
            Ok(())
        },
    )
    .expect("BOM directly before ...");
    assert_eq!(end_docs, 1);
    assert_yaml_zero_cst_matches_cst(bom_then_end, DuplicateKeyPolicy::Last);
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(bom_then_end.to_vec()).unwrap())
            .expect("CST parse for BOM directly before ...");
        assert_eq!(tree.render().as_slice(), bom_then_end);
    }
}

#[test]
fn yaml_merge_duplicate_key_policies_preserve_intra_anchor_dups_under_all() {
    fn obj_entries(tape: &TreeTape<'_>, obj_idx: usize) -> Vec<(String, String)> {
        let nodes = tape.nodes();
        assert_eq!(nodes[obj_idx].kind(), Some(NK::Object));
        let end = obj_idx + nodes[obj_idx].n() as usize;
        let mut out = Vec::new();
        let mut ki = obj_idx + 1;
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
        let end = nodes[0].n() as usize;
        let mut ki = 1;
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
        let fast = parse_yaml_to_tape_with_limits_and_schema(src, policy, lim, YamlSchema::Core);
        match expected {
            None => {
                assert!(
                    fast.is_err(),
                    "expected fast Err under {policy:?} for {:?}",
                    core::str::from_utf8(src)
                );
            }
            Some(exp) => {
                let exp_vec: Vec<(String, String)> = exp
                    .iter()
                    .map(|&(k, v)| (String::from(k), String::from(v)))
                    .collect();
                let tape = fast.unwrap_or_else(|e| {
                    panic!(
                        "fast Ok expected under {policy:?} for {:?}: {e:?}",
                        core::str::from_utf8(src)
                    )
                });
                let obj_idx = target_key.map_or(0, |k| find_child_obj(&tape, k));
                assert_eq!(
                    obj_entries(&tape, obj_idx),
                    exp_vec,
                    "fast entries mismatch under {policy:?} for {:?}",
                    core::str::from_utf8(src)
                );
            }
        }

        #[cfg(feature = "cst")]
        {
            let tree =
                parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
            let cst = project_yaml_document_tape_with_limits_and_schema(
                &tree,
                0,
                policy,
                lim,
                YamlSchema::Core,
            );
            match expected {
                None => assert!(
                    cst.is_err(),
                    "expected CST Err under {policy:?} for {:?}",
                    core::str::from_utf8(src)
                ),
                Some(exp) => {
                    let exp_vec: Vec<(String, String)> = exp
                        .iter()
                        .map(|&(k, v)| (String::from(k), String::from(v)))
                        .collect();
                    let (tape, _, _) = cst.unwrap_or_else(|e| {
                        panic!(
                            "CST Ok expected under {policy:?} for {:?}: {e:?}",
                            core::str::from_utf8(src)
                        )
                    });
                    let obj_idx = target_key.map_or(0, |k| find_child_obj(&tape, k));
                    assert_eq!(
                        obj_entries(&tape, obj_idx),
                        exp_vec,
                        "CST entries mismatch under {policy:?} for {:?}",
                        core::str::from_utf8(src)
                    );
                }
            }
        }
    }

    // 1. Single anchor with duplicate keys merged into root.
    let single = b"base: &b\n  x: 1\n  x: 2\n<<: *b\n";
    check_case(
        single,
        DuplicateKeyPolicy::All,
        None,
        Some(&[("base", "<container>"), ("x", "1"), ("x", "2")]),
    );
    check_case(
        single,
        DuplicateKeyPolicy::Last,
        None,
        Some(&[("base", "<container>"), ("x", "2")]),
    );
    check_case(
        single,
        DuplicateKeyPolicy::First,
        None,
        Some(&[("base", "<container>"), ("x", "1")]),
    );
    check_case(single, DuplicateKeyPolicy::Refuse, None, None);

    // 2. Merge sequence `<<: [*a, *b]` where `*a` has duplicate `x` and `*b` has `x` and `y`.
    let seq = b"a: &a\n  x: 1\n  x: 2\nb: &b\n  x: 3\n  y: 4\n<<: [*a, *b]\n";
    check_case(
        seq,
        DuplicateKeyPolicy::All,
        None,
        Some(&[
            ("a", "<container>"),
            ("b", "<container>"),
            ("x", "1"),
            ("x", "2"),
            ("y", "4"),
        ]),
    );
    check_case(
        seq,
        DuplicateKeyPolicy::Last,
        None,
        Some(&[
            ("a", "<container>"),
            ("b", "<container>"),
            ("x", "2"),
            ("y", "4"),
        ]),
    );
    check_case(
        seq,
        DuplicateKeyPolicy::First,
        None,
        Some(&[
            ("a", "<container>"),
            ("b", "<container>"),
            ("x", "1"),
            ("y", "4"),
        ]),
    );
    check_case(seq, DuplicateKeyPolicy::Refuse, None, None);

    // Same anchor listed twice in sequence: second occurrence is shadowed by the first.
    let repeat_anchor = b"a: &a\n  x: 1\n  x: 2\nc:\n  <<: [*a, *a]\n";
    check_case(
        repeat_anchor,
        DuplicateKeyPolicy::All,
        Some(b"c"),
        Some(&[("x", "1"), ("x", "2")]),
    );

    // 3. Explicit outer key shadows anchor with duplicate `x` (both before and after `<<`).
    let shadow_before = b"a: &a\n  x: 1\n  x: 2\n  y: 3\nc:\n  x: 0\n  <<: *a\n";
    let shadow_after = b"a: &a\n  x: 1\n  x: 2\n  y: 3\nc:\n  <<: *a\n  x: 0\n";
    for policy in [
        DuplicateKeyPolicy::All,
        DuplicateKeyPolicy::Last,
        DuplicateKeyPolicy::First,
    ] {
        check_case(
            shadow_before,
            policy,
            Some(b"c"),
            Some(&[("x", "0"), ("y", "3")]),
        );
        check_case(
            shadow_after,
            policy,
            Some(b"c"),
            Some(&[("y", "3"), ("x", "0")]),
        );
    }
    check_case(shadow_before, DuplicateKeyPolicy::Refuse, Some(b"c"), None);
    check_case(shadow_after, DuplicateKeyPolicy::Refuse, Some(b"c"), None);

    // 4. Nested merge `<<: *b` where `*b` merges `*c` with duplicate `x`.
    let nested = b"c: &c\n  x: 1\n  x: 2\nb: &b\n  <<: *c\n  y: 3\nd:\n  <<: *b\n";
    check_case(
        nested,
        DuplicateKeyPolicy::All,
        Some(b"d"),
        Some(&[("y", "3"), ("x", "1"), ("x", "2")]),
    );
    check_case(
        nested,
        DuplicateKeyPolicy::Last,
        Some(b"d"),
        Some(&[("y", "3"), ("x", "2")]),
    );
    check_case(
        nested,
        DuplicateKeyPolicy::First,
        Some(b"d"),
        Some(&[("y", "3"), ("x", "1")]),
    );
    check_case(nested, DuplicateKeyPolicy::Refuse, Some(b"d"), None);

    // Nested merge followed by another merge mapping in a sequence: `*c`'s `x` shadows `*e`'s
    // `x`, while `*b`'s direct `y` shadows `*c`'s `y`.
    let nested_seq = b"c: &c\n  x: 1\n  x: 2\n  y: 99\nb: &b\n  <<: *c\n  y: 3\ne: &e\n  x: 88\n  z: 4\nd:\n  <<: [*b, *e]\n";
    check_case(
        nested_seq,
        DuplicateKeyPolicy::All,
        Some(b"d"),
        Some(&[("y", "3"), ("x", "1"), ("x", "2"), ("z", "4")]),
    );
    check_case(
        nested_seq,
        DuplicateKeyPolicy::Last,
        Some(b"d"),
        Some(&[("y", "3"), ("x", "2"), ("z", "4")]),
    );
    check_case(
        nested_seq,
        DuplicateKeyPolicy::First,
        Some(b"d"),
        Some(&[("y", "3"), ("x", "1"), ("z", "4")]),
    );
    check_case(nested_seq, DuplicateKeyPolicy::Refuse, Some(b"d"), None);

    // 5. Cross-anchor merge precedence without intra-mapping duplicates remains allowed under
    // `Refuse` across all policies.
    let clean_seq = b"a: &a\n  x: 1\nb: &b\n  x: 3\n  y: 4\nc:\n  <<: [*a, *b]\n";
    for policy in [
        DuplicateKeyPolicy::All,
        DuplicateKeyPolicy::Last,
        DuplicateKeyPolicy::First,
        DuplicateKeyPolicy::Refuse,
    ] {
        check_case(
            clean_seq,
            policy,
            Some(b"c"),
            Some(&[("x", "1"), ("y", "4")]),
        );
    }

    // 6. Inline merge mapping with duplicates (no aliases) works with `allow_aliases: false`
    // and still enforces `Refuse`.
    let inline_merge = b"<<: [{x: 1, x: 2}, {x: 3, y: 4}]\n";
    check_case(
        inline_merge,
        DuplicateKeyPolicy::All,
        None,
        Some(&[("x", "1"), ("x", "2"), ("y", "4")]),
    );
    check_case(
        inline_merge,
        DuplicateKeyPolicy::Last,
        None,
        Some(&[("x", "2"), ("y", "4")]),
    );
    check_case(
        inline_merge,
        DuplicateKeyPolicy::First,
        None,
        Some(&[("x", "1"), ("y", "4")]),
    );
    check_case(inline_merge, DuplicateKeyPolicy::Refuse, None, None);
    let no_alias = YamlProjectionLimits {
        allow_aliases: false,
        ..YamlProjectionLimits::for_source_len(inline_merge.len())
    };
    let no_alias_tape = parse_yaml_to_tape_with_limits_and_schema(
        inline_merge,
        DuplicateKeyPolicy::All,
        no_alias,
        YamlSchema::Core,
    )
    .expect("inline merge without aliases must succeed under allow_aliases: false");
    assert_eq!(
        obj_entries(&no_alias_tape, 0),
        alloc::vec![
            (String::from("x"), String::from("1")),
            (String::from("x"), String::from("2")),
            (String::from("y"), String::from("4")),
        ]
    );

    // 7. Expansion budget still bounds duplicate keys expanded from merged anchors under `All`.
    let mut many_dups = String::from("base: &b\n");
    for i in 0..32 {
        use core::fmt::Write;
        writeln!(many_dups, "  x: {i}").unwrap();
    }
    many_dups.push_str("<<: *b\n");
    let tight = YamlProjectionLimits {
        max_alias_nodes: 20,
        ..YamlProjectionLimits::for_source_len(many_dups.len())
    };
    assert!(
        parse_yaml_to_tape_with_limits_and_schema(
            many_dups.as_bytes(),
            DuplicateKeyPolicy::All,
            tight,
            YamlSchema::Core,
        )
        .is_err()
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(many_dups.into_bytes()).unwrap())
            .expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits_and_schema(
                &tree,
                0,
                DuplicateKeyPolicy::All,
                tight,
                YamlSchema::Core,
            )
            .is_err()
        );
    }

    // 8. Complex keys with intra-anchor duplicates in merge sequence across all 4 policies.
    let complex_merge = b"a: &a\n  ? [1, 2]\n  : 1\n  ? [1, 2]\n  : 2\nb: &b\n  ? [1, 2]\n  : 3\n  y: 4\nc:\n  <<: [*a, *b]\n";
    check_case(
        complex_merge,
        DuplicateKeyPolicy::All,
        Some(b"c"),
        Some(&[("[1, 2]", "1"), ("[1, 2]", "2"), ("y", "4")]),
    );
    check_case(
        complex_merge,
        DuplicateKeyPolicy::Last,
        Some(b"c"),
        Some(&[("[1, 2]", "2"), ("y", "4")]),
    );
    check_case(
        complex_merge,
        DuplicateKeyPolicy::First,
        Some(b"c"),
        Some(&[("[1, 2]", "1"), ("y", "4")]),
    );
    check_case(complex_merge, DuplicateKeyPolicy::Refuse, Some(b"c"), None);

    // 9. Multiple `<<:` keys in one mapping where `*a` has duplicate `x` and `*b` has `x`/`y`.
    let multi_merge = b"a: &a\n  x: 1\n  x: 2\nb: &b\n  x: 3\n  y: 4\nc:\n  <<: *a\n  <<: *b\n";
    check_case(
        multi_merge,
        DuplicateKeyPolicy::All,
        Some(b"c"),
        Some(&[("x", "1"), ("x", "2"), ("y", "4")]),
    );
    check_case(
        multi_merge,
        DuplicateKeyPolicy::Last,
        Some(b"c"),
        Some(&[("x", "2"), ("y", "4")]),
    );
    check_case(
        multi_merge,
        DuplicateKeyPolicy::First,
        Some(b"c"),
        Some(&[("x", "1"), ("y", "4")]),
    );
    check_case(multi_merge, DuplicateKeyPolicy::Refuse, Some(b"c"), None);
}

#[test]
fn yaml_merge_tags_nested_seq_shadowed_complex_key_and_seq_budget() {
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    // 1. Merge target containers validate tags and account for `max_expanded_tag_bytes`.
    for bad_merge_tag in [
        b"<<: !undef!tag {x: 1}\n".as_slice(),
        b"<<: !undef!tag [{x: 1}]\n".as_slice(),
        b"<<: [!undef!tag {x: 1}]\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape(bad_merge_tag).unwrap_err(),
            EE::SyntaxError
        );
        assert_eq!(validate_yaml(bad_merge_tag).unwrap_err(), EE::SyntaxError);
        assert_yaml_zero_cst_matches_cst(bad_merge_tag, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_merge_tag.to_vec()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                EE::SyntaxError
            );
        }
    }

    // Expanded tag `"tag:example.com,2000:app/foo"` is 28 bytes.
    for inline_tagged_merge in [
        b"%TAG !e! tag:example.com,2000:app/\n---\n<<: !e!foo {x: 1}\n".as_slice(),
        b"%TAG !e! tag:example.com,2000:app/\n---\n<<: !e!foo [{x: 1}]\n".as_slice(),
    ] {
        let exact = YamlProjectionLimits {
            max_expanded_tag_bytes: 28,
            ..YamlProjectionLimits::for_source_len(inline_tagged_merge.len())
        };
        let under = YamlProjectionLimits {
            max_expanded_tag_bytes: 27,
            ..exact
        };
        assert!(
            parse_yaml_to_tape_with_limits(inline_tagged_merge, DuplicateKeyPolicy::Last, exact)
                .is_ok()
        );
        assert!(validate_yaml_with_limits(inline_tagged_merge, exact).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(inline_tagged_merge, DuplicateKeyPolicy::Last, under)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(inline_tagged_merge, under).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(inline_tagged_merge.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, exact,)
                    .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, under,)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
    }

    // Tagged anchor expanded through `<<: *b` accounts for both anchor and merge expansion.
    let alias_tagged_merge =
        b"%TAG !e! tag:example.com,2000:app/\n---\nbase: &b !e!foo {x: 1}\nchild:\n  <<: *b\n";
    let exact_alias_tag = YamlProjectionLimits {
        max_expanded_tag_bytes: 56,
        ..YamlProjectionLimits::for_source_len(alias_tagged_merge.len())
    };
    let under_alias_tag = YamlProjectionLimits {
        max_expanded_tag_bytes: 55,
        ..exact_alias_tag
    };
    assert!(
        parse_yaml_to_tape_with_limits(
            alias_tagged_merge,
            DuplicateKeyPolicy::Last,
            exact_alias_tag,
        )
        .is_ok()
    );
    assert!(validate_yaml_with_limits(alias_tagged_merge, exact_alias_tag).is_ok());
    assert_eq!(
        parse_yaml_to_tape_with_limits(
            alias_tagged_merge,
            DuplicateKeyPolicy::Last,
            under_alias_tag,
        )
        .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_yaml_with_limits(alias_tagged_merge, under_alias_tag).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(alias_tagged_merge.to_vec()).unwrap())
            .expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                exact_alias_tag,
            )
            .is_ok()
        );
        assert_eq!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                under_alias_tag,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }

    // 2. Nested merge sequences via aliases are rejected while direct `<<: *s` stays valid.
    for bad_nested_seq in [
        b"s: &s [{x: 1}]\na:\n  <<: [*s]\n".as_slice(),
        b"s0: &s0 [{x: 1}]\ns1: &s1 [*s0]\na:\n  <<: [*s1]\n".as_slice(),
        b"s0: &s0 [{x: 1}]\ns1: &s1 [*s0]\na:\n  <<: *s1\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape(bad_nested_seq).unwrap_err(),
            EE::SyntaxError
        );
        assert_eq!(validate_yaml(bad_nested_seq).unwrap_err(), EE::SyntaxError);
        assert_yaml_zero_cst_matches_cst(bad_nested_seq, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_nested_seq.to_vec()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                EE::SyntaxError
            );
        }
    }

    let valid_seq_alias = b"s: &s [{x: 1}]\na:\n  <<: *s\n";
    assert!(parse_yaml_to_tape(valid_seq_alias).is_ok());
    assert!(validate_yaml(valid_seq_alias).is_ok());
    assert_yaml_zero_cst_matches_cst(valid_seq_alias, DuplicateKeyPolicy::Last);

    // Nested merge inside a merged map can itself merge a sequence.
    let valid_map_with_seq_merge =
        b"c: &c {x: 1}\nd: &d {y: 2}\nb: &b\n  <<: [*c, *d]\na:\n  <<: [*b]\n";
    assert!(parse_yaml_to_tape(valid_map_with_seq_merge).is_ok());
    assert!(validate_yaml(valid_map_with_seq_merge).is_ok());
    assert_yaml_zero_cst_matches_cst(valid_map_with_seq_merge, DuplicateKeyPolicy::Last);

    // 3. Shadowed tagged complex keys validate tags without double-charging valid keys.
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
                parse_yaml_to_tape_with_depth(bad_ckey, DEFAULT_YAML_MAX_DEPTH, policy)
                    .unwrap_err(),
                EE::SyntaxError
            );
            assert_yaml_zero_cst_matches_cst(bad_ckey, policy);
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_ckey.to_vec()).unwrap())
                    .expect("CST parse");
                assert_eq!(
                    project_yaml_document_tape(&tree, 0, policy).unwrap_err(),
                    EE::SyntaxError
                );
            }
        }
        assert_eq!(validate_yaml(bad_ckey).unwrap_err(), EE::SyntaxError);
    }

    // Single valid tagged complex key at exact `max_expanded_tag_bytes` (28 bytes) must not
    // double-charge across `resolve_key_prepared` + `emit_complex_key`.
    let valid_tagged_ckey = b"%TAG !e! tag:example.com,2000:app/\n---\n? !e!foo [1, 2]\n: 10\n";
    let exact_ckey = YamlProjectionLimits {
        max_expanded_tag_bytes: 28,
        ..YamlProjectionLimits::for_source_len(valid_tagged_ckey.len())
    };
    let under_ckey = YamlProjectionLimits {
        max_expanded_tag_bytes: 27,
        ..exact_ckey
    };
    assert!(
        parse_yaml_to_tape_with_limits(valid_tagged_ckey, DuplicateKeyPolicy::Last, exact_ckey)
            .is_ok()
    );
    assert!(validate_yaml_with_limits(valid_tagged_ckey, exact_ckey).is_ok());
    assert_eq!(
        parse_yaml_to_tape_with_limits(valid_tagged_ckey, DuplicateKeyPolicy::Last, under_ckey)
            .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_yaml_with_limits(valid_tagged_ckey, under_ckey).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(valid_tagged_ckey.to_vec()).unwrap())
            .expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, exact_ckey,)
                .is_ok()
        );
        assert_eq!(
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, under_ckey,)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }

    // Shadowed valid tagged complex key still accounts toward `max_expanded_tag_bytes`.
    let shadowed_valid_ckey =
        b"%TAG !e! tag:example.com,2000:app/\n---\n? !e!foo [1, 2]\n: 10\n? [1, 2]\n: 20\n";
    let exact_shadow = YamlProjectionLimits {
        max_expanded_tag_bytes: 28,
        ..YamlProjectionLimits::for_source_len(shadowed_valid_ckey.len())
    };
    let under_shadow = YamlProjectionLimits {
        max_expanded_tag_bytes: 27,
        ..exact_shadow
    };
    assert!(
        parse_yaml_to_tape_with_limits(
            shadowed_valid_ckey,
            DuplicateKeyPolicy::Last,
            exact_shadow,
        )
        .is_ok()
    );
    assert_eq!(
        parse_yaml_to_tape_with_limits(
            shadowed_valid_ckey,
            DuplicateKeyPolicy::Last,
            under_shadow,
        )
        .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(shadowed_valid_ckey.to_vec()).unwrap())
            .expect("CST parse");
        assert_eq!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                under_shadow,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }

    // 4. Tight `max_alias_nodes` pre-check on large merge sequence `<<: [*a, *a, ...]`, plus
    // exact item-count boundary parity between `FastBackend` and `CstBackend`.
    let mut big_merge_seq = String::from("a: &a {x: 1}\nb:\n  <<: [");
    for i in 0..2048 {
        if i > 0 {
            big_merge_seq.push_str(", ");
        }
        big_merge_seq.push_str("*a");
    }
    big_merge_seq.push_str("]\n");
    let tight_seq = YamlProjectionLimits {
        max_alias_nodes: 8,
        ..YamlProjectionLimits::for_source_len(big_merge_seq.len())
    };
    assert_eq!(
        parse_yaml_to_tape_with_limits(
            big_merge_seq.as_bytes(),
            DuplicateKeyPolicy::Last,
            tight_seq,
        )
        .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_yaml_with_limits(big_merge_seq.as_bytes(), tight_seq).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(big_merge_seq.into_bytes()).unwrap())
            .expect("CST parse");
        assert_eq!(
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, tight_seq,)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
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
    assert!(
        parse_yaml_to_tape_with_limits(boundary_seq, DuplicateKeyPolicy::Last, exact_nodes).is_ok()
    );
    assert_eq!(
        parse_yaml_to_tape_with_limits(boundary_seq, DuplicateKeyPolicy::Last, under_nodes)
            .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(boundary_seq.to_vec()).unwrap())
            .expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                exact_nodes,
            )
            .is_ok()
        );
        assert_eq!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                under_nodes,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }

    // 5. `seq_items_exceed` pre-check hitting `rem_by_bytes` (`max_alias_bytes < max_alias_nodes * NODE_COST_BYTES`).
    let exact_bytes = YamlProjectionLimits {
        max_alias_nodes: 100,
        max_alias_bytes: 4 * NODE_COST_BYTES,
        ..YamlProjectionLimits::for_source_len(boundary_seq.len())
    };
    let under_bytes = YamlProjectionLimits {
        max_alias_bytes: 4 * NODE_COST_BYTES - 1,
        ..exact_bytes
    };
    assert!(
        parse_yaml_to_tape_with_limits(boundary_seq, DuplicateKeyPolicy::Last, exact_bytes).is_ok()
    );
    assert!(validate_yaml_with_limits(boundary_seq, exact_bytes).is_ok());
    assert_eq!(
        parse_yaml_to_tape_with_limits(boundary_seq, DuplicateKeyPolicy::Last, under_bytes)
            .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_yaml_with_limits(boundary_seq, under_bytes).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(boundary_seq.to_vec()).unwrap())
            .expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                exact_bytes,
            )
            .is_ok()
        );
        assert_eq!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                under_bytes,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }
    let mut big_bytes_seq = String::from("a: &a {x: 1}\nb:\n  <<: [");
    for i in 0..2048 {
        if i > 0 {
            big_bytes_seq.push_str(", ");
        }
        big_bytes_seq.push_str("*a");
    }
    big_bytes_seq.push_str("]\n");
    let tight_bytes_seq = YamlProjectionLimits {
        max_alias_nodes: 100_000,
        max_alias_bytes: 8 * NODE_COST_BYTES,
        ..YamlProjectionLimits::for_source_len(big_bytes_seq.len())
    };
    assert_eq!(
        parse_yaml_to_tape_with_limits(
            big_bytes_seq.as_bytes(),
            DuplicateKeyPolicy::Last,
            tight_bytes_seq,
        )
        .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_yaml_with_limits(big_bytes_seq.as_bytes(), tight_bytes_seq).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(big_bytes_seq.into_bytes()).unwrap())
            .expect("CST parse");
        assert_eq!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                tight_bytes_seq,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }
}

#[test]
fn yaml_complex_key_nested_tags_aliases_and_shadowed_values_validated() {
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    // 1. Nested tags and aliases inside complex keys must be validated across all entry points.
    for bad_nested_ckey in [
        b"? [!undef!tag 1]\n: 10\n".as_slice(),
        b"? {a: !undef!tag 1}\n: 10\n".as_slice(),
        b"? [*missing]\n: 10\n".as_slice(),
        b"? [!!int 'bad']\n: 10\n".as_slice(),
        b"? {<<: *missing}\n: 10\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape(bad_nested_ckey).unwrap_err(),
            EE::SyntaxError,
            "parse_yaml_to_tape must reject {:?}",
            core::str::from_utf8(bad_nested_ckey)
        );
        assert_eq!(
            validate_yaml(bad_nested_ckey).unwrap_err(),
            EE::SyntaxError,
            "validate_yaml must reject {:?}",
            core::str::from_utf8(bad_nested_ckey)
        );
        assert_yaml_zero_cst_matches_cst(bad_nested_ckey, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_nested_ckey.to_vec()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                EE::SyntaxError
            );
        }
    }

    // Nested complex-key tags charge `max_expanded_tag_bytes` once (28 + 28 == 56).
    let nested_ckey_tags =
        b"%TAG !e! tag:example.com,2000:app/\n---\n? [!e!foo 1, !e!bar 2]\n: 10\n";
    let exact_56 = YamlProjectionLimits {
        max_expanded_tag_bytes: 56,
        ..YamlProjectionLimits::for_source_len(nested_ckey_tags.len())
    };
    let under_28 = YamlProjectionLimits {
        max_expanded_tag_bytes: 28,
        ..exact_56
    };
    let under_55 = YamlProjectionLimits {
        max_expanded_tag_bytes: 55,
        ..exact_56
    };
    assert!(
        parse_yaml_to_tape_with_limits(nested_ckey_tags, DuplicateKeyPolicy::Last, exact_56)
            .is_ok()
    );
    assert!(validate_yaml_with_limits(nested_ckey_tags, exact_56).is_ok());
    for under in [under_28, under_55] {
        assert_eq!(
            parse_yaml_to_tape_with_limits(nested_ckey_tags, DuplicateKeyPolicy::Last, under)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(nested_ckey_tags, under).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(nested_ckey_tags.to_vec()).unwrap())
            .expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, exact_56,)
                .is_ok()
        );
        for under in [under_28, under_55] {
            assert_eq!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, under,)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
    }

    // 2. Shadowed mapping values (direct and inline merge) must still validate tags & aliases.
    for bad_shadow in [
        b"a: !undef!tag 1\na: 2\n".as_slice(),
        b"a: *missing\na: 2\n".as_slice(),
        b"a: &x !undef!tag 1\na: 2\n".as_slice(),
        b"a: !!int 'bad'\na: 2\n".as_slice(),
        b"a: 1\n<<: {a: !undef!tag 2}\n".as_slice(),
        b"a: 1\n<<: {a: *missing}\n".as_slice(),
        b"<<: {a: !undef!tag 1, a: 2}\n".as_slice(),
        b"<<: [{a: 1}, {a: *missing}]\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape(bad_shadow).unwrap_err(),
            EE::SyntaxError,
            "parse_yaml_to_tape must reject shadowed {:?}",
            core::str::from_utf8(bad_shadow)
        );
        assert_eq!(
            validate_yaml(bad_shadow).unwrap_err(),
            EE::SyntaxError,
            "validate_yaml must reject shadowed {:?}",
            core::str::from_utf8(bad_shadow)
        );
        assert_yaml_zero_cst_matches_cst(bad_shadow, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_shadow.to_vec()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                EE::SyntaxError
            );
        }
    }

    // Under `First`, later shadowed entries must also be validated.
    for bad_first in [
        b"a: 1\na: !undef!tag 2\n".as_slice(),
        b"a: 1\na: *missing\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape_with_depth(
                bad_first,
                DEFAULT_YAML_MAX_DEPTH,
                DuplicateKeyPolicy::First,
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
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    // 1. Alias-to-scalar key charges expanded tag bytes ONCE on alias use (28 + 28 == 56).
    let alias_scalar_key =
        b"%TAG !e! tag:example.com,2000:app/\n---\na: &k !e!foo x\nb: { *k : 1 }\n";
    let exact_56 = YamlProjectionLimits {
        max_expanded_tag_bytes: 56,
        ..YamlProjectionLimits::for_source_len(alias_scalar_key.len())
    };
    let under_55 = YamlProjectionLimits {
        max_expanded_tag_bytes: 55,
        ..exact_56
    };
    assert!(
        parse_yaml_to_tape_with_limits(alias_scalar_key, DuplicateKeyPolicy::Last, exact_56)
            .is_ok()
    );
    assert!(validate_yaml_with_limits(alias_scalar_key, exact_56).is_ok());
    assert_eq!(
        parse_yaml_to_tape_with_limits(alias_scalar_key, DuplicateKeyPolicy::Last, under_55)
            .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_yaml_with_limits(alias_scalar_key, under_55).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_yaml_zero_cst_matches_cst(alias_scalar_key, DuplicateKeyPolicy::Last);
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(alias_scalar_key.to_vec()).unwrap())
            .expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, exact_56,)
                .is_ok()
        );
        assert_eq!(
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, under_55,)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }

    // 1b. Expanded alias-to-scalar key matches expanded alias-to-scalar value node & byte cost:
    //     direct `m` resolves `*k`/`*v` (1 node + 3B `foo`), then `b: *m` expands `&m` (1)
    //     + alias hop (1) + target `foo` (1 + 3B) + sibling `1`/`x` (1 + 1B) = 5 nodes + 7B.
    for parity_src in [
        b"a: &k foo\nm: &m { *k : 1 }\nb: *m\n".as_slice(),
        b"a: &v foo\nm: &m { x : *v }\nb: *m\n".as_slice(),
    ] {
        let exact_nodes = YamlProjectionLimits {
            max_alias_nodes: 5,
            max_alias_bytes: 5 * NODE_COST_BYTES + 7,
            ..YamlProjectionLimits::for_source_len(parity_src.len())
        };
        let under_nodes = YamlProjectionLimits {
            max_alias_nodes: 4,
            ..exact_nodes
        };
        let under_bytes = YamlProjectionLimits {
            max_alias_bytes: exact_nodes.max_alias_bytes - 1,
            ..exact_nodes
        };
        assert!(
            parse_yaml_to_tape_with_limits(parity_src, DuplicateKeyPolicy::Last, exact_nodes)
                .is_ok()
        );
        assert!(validate_yaml_with_limits(parity_src, exact_nodes).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(parity_src, DuplicateKeyPolicy::Last, under_nodes)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            parse_yaml_to_tape_with_limits(parity_src, DuplicateKeyPolicy::Last, under_bytes)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(parity_src.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_nodes,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_nodes,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_bytes,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
    }

    // 2. Alias-to-complex key charges `repr.len()` ONCE:
    //    *k hop (1) + [1, 2, 3, 4] subtree (1 seq + 4 scalars = 5) = 6 nodes * 256B + 12B = 1548B.
    let alias_ckey = b"a: &k [1, 2, 3, 4]\nb: { *k : 1 }\n";
    let exact_ckey_bytes = 6 * NODE_COST_BYTES + b"[1, 2, 3, 4]".len();
    let exact_alias_ckey = YamlProjectionLimits {
        max_alias_bytes: exact_ckey_bytes,
        ..YamlProjectionLimits::for_source_len(alias_ckey.len())
    };
    let under_alias_ckey = YamlProjectionLimits {
        max_alias_bytes: exact_ckey_bytes - 1,
        ..exact_alias_ckey
    };
    assert!(
        parse_yaml_to_tape_with_limits(alias_ckey, DuplicateKeyPolicy::Last, exact_alias_ckey)
            .is_ok()
    );
    assert!(validate_yaml_with_limits(alias_ckey, exact_alias_ckey).is_ok());
    assert_eq!(
        parse_yaml_to_tape_with_limits(alias_ckey, DuplicateKeyPolicy::Last, under_alias_ckey)
            .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_yaml_with_limits(alias_ckey, under_alias_ckey).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_yaml_zero_cst_matches_cst(alias_ckey, DuplicateKeyPolicy::Last);
    #[cfg(feature = "cst")]
    {
        let tree =
            parse_yaml_cst(SourceBuf::from_utf8(alias_ckey.to_vec()).unwrap()).expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                exact_alias_ckey,
            )
            .is_ok()
        );
        assert_eq!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                under_alias_ckey,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
    }

    // 3. Merged complex key also charges `repr.len()` ONCE:
    //    *m (1) + &m (1) + entry (1) + [1, 2, 3, 4] subtree (5) + value `1` (1) = 9 nodes * 256B
    //    + repr `[1, 2, 3, 4]` (12B) + value `1` (1B) = 2317B.
    let merged_ckey = b"a: &m\n  ? [1, 2, 3, 4]\n  : 1\nb:\n  <<: *m\n";
    let exact_merged_bytes = 9 * NODE_COST_BYTES + b"[1, 2, 3, 4]".len() + 1;
    let exact_merged = YamlProjectionLimits {
        max_alias_bytes: exact_merged_bytes,
        ..YamlProjectionLimits::for_source_len(merged_ckey.len())
    };
    let under_merged = YamlProjectionLimits {
        max_alias_bytes: exact_merged_bytes - 1,
        ..exact_merged
    };
    assert!(
        parse_yaml_to_tape_with_limits(merged_ckey, DuplicateKeyPolicy::Last, exact_merged).is_ok()
    );
    assert!(validate_yaml_with_limits(merged_ckey, exact_merged).is_ok());
    assert_eq!(
        parse_yaml_to_tape_with_limits(merged_ckey, DuplicateKeyPolicy::Last, under_merged)
            .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_yaml_with_limits(merged_ckey, under_merged).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded)
    );
    assert_yaml_zero_cst_matches_cst(merged_ckey, DuplicateKeyPolicy::Last);
    #[cfg(feature = "cst")]
    {
        use crate::model::cst::editor::BatchEditor;
        let tree =
            parse_yaml_cst(SourceBuf::from_utf8(merged_ckey.to_vec()).unwrap()).expect("CST parse");
        assert!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                exact_merged,
            )
            .is_ok()
        );
        assert_eq!(
            project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                under_merged,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );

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
        let single_tree = parse_yaml_cst(SourceBuf::from_utf8(alias_scalar_key.to_vec()).unwrap())
            .expect("CST parse");
        let (stape, sfacts, sprov) =
            project_yaml_document_tape(&single_tree, 0, DuplicateKeyPolicy::Last).unwrap();
        let sfacts = sfacts.expect("facts present");
        // 0: root, 1: "a", 2: "x", 3: "b", 4: { *k: 1 }, 5: key "x" (*k), 6: 1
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

        // 5. Chained alias keys `&x -> &y -> *y` record `FK::YamlAlias` in hop order
        //    (`["y", "x"]`) and `TapeProvenance::YamlAlias` pointing to the first hop.
        let chain_src = b"a: &x foo\nb: *x\nc: { *y : 1 }\n";
        let mut chain_tree =
            parse_yaml_cst(SourceBuf::from_utf8(chain_src.to_vec()).unwrap()).expect("CST parse");
        let alias_x = (0..chain_tree.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| {
                chain_tree.is_kind(n, SK::YAML_ALIAS) && alias_bytes(&chain_tree, n) == Some(b"x")
            })
            .expect("*x alias present");
        let alias_y = (0..chain_tree.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| {
                chain_tree.is_kind(n, SK::YAML_ALIAS) && alias_bytes(&chain_tree, n) == Some(b"y")
            })
            .expect("*y alias present");
        BatchEditor::run(&mut chain_tree, |ed| {
            let anc_y = ed.alloc_synth_token(TK::ANCHOR, 0, b"&y", &[], &[])?;
            ed.push_child(alias_x, ChildId::token(anc_y)?);
            Ok(())
        })
        .expect("attach &y anchor to *x");
        let (ctape, cfacts, cprov) =
            project_yaml_document_tape(&chain_tree, 0, DuplicateKeyPolicy::Last).unwrap();
        let cfacts = cfacts.expect("facts present");
        // 0: root, 1: "a", 2: "foo", 3: "b", 4: "foo" (*x), 5: "c", 6: { *y: 1 }, 7: key "foo", 8: 1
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
            let tree =
                parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
            let (tape, facts, _) = project_yaml_document_tape(&tree, 0, policy).unwrap();
            if let Some(facts) = facts {
                for idx in 0..tape.nodes().len() as u32 {
                    assert!(
                        alias_facts_at(&facts, tape.src(), idx).is_empty(),
                        "shadowed alias key leaked FK::YamlAlias at tape node {idx}"
                    );
                }
            }
        }

        // 7. Direct alias key gets `TapeProvenance::YamlAlias` while merged alias key gets
        //    `TapeProvenance::YamlInherited` (both alias merge and inline merge).
        let merged_alias_key = b"a: &k foo\nm: &m { *k : 1 }\nb:\n  <<: *m\n";
        let mtree = parse_yaml_cst(SourceBuf::from_utf8(merged_alias_key.to_vec()).unwrap())
            .expect("CST parse");
        let (mtape, mfacts, mprov) =
            project_yaml_document_tape(&mtree, 0, DuplicateKeyPolicy::Last).unwrap();
        let mfacts = mfacts.expect("facts present");
        // 0: root, 1: "a", 2: "foo", 3: "m", 4: { *k: 1 }, 5: key "foo" (direct *k), 6: 1,
        // 7: "b", 8: { <<: *m }, 9: key "foo" (merged *k), 10: 1
        assert_eq!(mtape.raw_bytes(mtape.nodes()[5]), Some(b"foo".as_slice()));
        assert_eq!(alias_facts_at(&mfacts, mtape.src(), 5), vec![b"k".to_vec()]);
        assert!(matches!(mprov[5], TapeProvenance::YamlAlias { .. }));
        assert_eq!(mtape.raw_bytes(mtape.nodes()[9]), Some(b"foo".as_slice()));
        assert_eq!(alias_facts_at(&mfacts, mtape.src(), 9), vec![b"k".to_vec()]);
        assert!(matches!(mprov[9], TapeProvenance::YamlInherited { .. }));

        let inline_merged_alias_key = b"a: &k foo\nb:\n  <<: { *k : 1 }\n";
        let itree = parse_yaml_cst(SourceBuf::from_utf8(inline_merged_alias_key.to_vec()).unwrap())
            .expect("CST parse");
        let (itape, ifacts, iprov) =
            project_yaml_document_tape(&itree, 0, DuplicateKeyPolicy::Last).unwrap();
        let ifacts = ifacts.expect("facts present");
        // 0: root, 1: "a", 2: "foo", 3: "b", 4: { <<: { *k: 1 } }, 5: key "foo", 6: 1
        assert_eq!(itape.raw_bytes(itape.nodes()[5]), Some(b"foo".as_slice()));
        assert_eq!(alias_facts_at(&ifacts, itape.src(), 5), vec![b"k".to_vec()]);
        assert!(matches!(iprov[5], TapeProvenance::YamlInherited { .. }));
    }
}

#[test]
fn yaml_inline_merge_nested_shadowed_values_validated() {
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    // Nested shadowed values, nested inline merges, and sequences inside inline direct merges
    // must validate tags, scalar schema, and aliases across all entry points.
    for bad_inline in [
        b"<<:\n  x:\n    y: *missing\n    y: 2\n".as_slice(),
        b"<<:\n  x:\n    y: !undef!tag 1\n    y: 2\n".as_slice(),
        b"<<:\n  x:\n    y: !!int 'bad'\n    y: 2\n".as_slice(),
        b"<<:\n  x:\n    y: 1\n    <<: { y: *missing }\n".as_slice(),
        b"<<:\n  x:\n    <<: { y: *missing, y: 2 }\n".as_slice(),
        b"<<:\n  x:\n    - y: *missing\n      y: 2\n".as_slice(),
        b"<<:\n  x:\n    - y: !undef!tag 1\n      y: 2\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape(bad_inline).unwrap_err(),
            EE::SyntaxError,
            "parse_yaml_to_tape must reject {:?}",
            core::str::from_utf8(bad_inline)
        );
        assert_eq!(
            validate_yaml(bad_inline).unwrap_err(),
            EE::SyntaxError,
            "validate_yaml must reject {:?}",
            core::str::from_utf8(bad_inline)
        );
        assert_yaml_zero_cst_matches_cst(bad_inline, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_inline.to_vec()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                EE::SyntaxError
            );
        }
    }

    // Under `First`, later shadowed entries nested inside inline merges are also validated.
    for bad_first in [
        b"<<:\n  x:\n    y: 1\n    y: *missing\n".as_slice(),
        b"<<:\n  x:\n    y: 1\n    y: !undef!tag 2\n".as_slice(),
        b"<<:\n  x:\n    - y: 1\n      y: *missing\n".as_slice(),
    ] {
        assert_eq!(
            parse_yaml_to_tape_with_depth(
                bad_first,
                DEFAULT_YAML_MAX_DEPTH,
                DuplicateKeyPolicy::First,
            )
            .unwrap_err(),
            EE::SyntaxError
        );
        assert_yaml_zero_cst_matches_cst(bad_first, DuplicateKeyPolicy::First);
    }

    // `max_expanded_tag_bytes` exact 28 vs under 27 on shadowed tags inside inline merges,
    // and no double-charging when crossing an alias boundary (`InlineInherited -> Inherited`).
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
        let exact_28 = YamlProjectionLimits {
            max_expanded_tag_bytes: 28,
            ..YamlProjectionLimits::for_source_len(tag_case.len())
        };
        let under_27 = YamlProjectionLimits {
            max_expanded_tag_bytes: 27,
            ..exact_28
        };
        assert!(
            parse_yaml_to_tape_with_limits(tag_case, DuplicateKeyPolicy::Last, exact_28)
                .is_ok(),
            "exact 28 must pass for {:?}",
            core::str::from_utf8(tag_case)
        );
        assert!(validate_yaml_with_limits(tag_case, exact_28).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(tag_case, DuplicateKeyPolicy::Last, under_27)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(tag_case, under_27).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(tag_case.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_28,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_27,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
    }

    // Nested inline-merged entries inherit `TapeProvenance::YamlInherited` (not `Direct`)
    // and suppress `FK::YamlAnchor` on inherited descendants.
    #[cfg(feature = "cst")]
    {
        let nested_inline_anchor = b"<<:\n  x: &a\n    y: 1\n";
        let tree = parse_yaml_cst(SourceBuf::from_utf8(nested_inline_anchor.to_vec()).unwrap())
            .expect("CST parse");
        let (tape, facts, prov) =
            project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap();
        let facts = facts.expect("facts present");
        // 0: root, 1: key "x", 2: val &a { y: 1 }, 3: key "y", 4: val 1
        assert_eq!(tape.nodes().len(), 5);
        assert!(matches!(prov[0], TapeProvenance::Direct(_)));
        assert_eq!(tape.raw_bytes(tape.nodes()[1]), Some(b"x".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[3]), Some(b"y".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[4]), Some(b"1".as_slice()));
        for (idx, p) in prov.iter().enumerate().take(5).skip(1) {
            assert!(
                matches!(p, TapeProvenance::YamlInherited { .. }),
                "expected YamlInherited provenance at tape node {idx}, got {p:?}",
            );
        }
        for idx in 0..tape.nodes().len() as u32 {
            assert!(
                !facts
                    .facts_for(idx)
                    .iter()
                    .any(|e| matches!(e.kind, FK::YamlAnchor(_))),
                "unexpected FK::YamlAnchor emitted at tape node {idx}"
            );
        }
    }
}

#[test]
fn yaml_validate_subtree_depth_and_map_budget_precheck() {
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    // (a) Tighter projection `max_depth` than CST parse depth on shadowed values & complex keys.
    #[cfg(feature = "cst")]
    for (src, exact_depth) in [
        (b"a: [[[[1]]]]\na: 2\n".as_slice(), 5usize),
        (b"a: {b: {c: {d: 1}}}\na: 2\n".as_slice(), 4usize),
        (b"? [[[1]]]\n: 2\n".as_slice(), 4usize),
        (b"? {x: {y: 1}}\n: 2\n".as_slice(), 3usize),
    ] {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
        let exact = YamlProjectionLimits {
            max_depth: exact_depth,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        let under = YamlProjectionLimits {
            max_depth: exact_depth - 1,
            ..exact
        };
        assert!(
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, exact)
                .is_ok(),
            "exact depth {exact_depth} must pass for {:?}",
            core::str::from_utf8(src)
        );
        assert_eq!(
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, under)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded),
            "depth {} must fail for {:?}",
            exact_depth - 1,
            core::str::from_utf8(src)
        );
    }

    // (b) `ProjKind::Map` `stack.len() + 2 > rem` pre-check on alias-to-large-map complex key.
    let mut big_map = String::from("a: &big {");
    for i in 0..200 {
        if i > 0 {
            big_map.push_str(", ");
        }
        use core::fmt::Write;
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
        assert_eq!(
            parse_yaml_to_tape_with_limits(big_map.as_bytes(), DuplicateKeyPolicy::Last, tight,)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(big_map.as_bytes(), tight).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(big_map.as_bytes().to_vec()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, tight,)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
    }

    // Exact node boundaries on `RawMapEntry::Entry` (`stack.len() + 2 > rem`) and
    // `RawMapEntry::Merge` (`stack.len() + 1 > rem`) inside alias-to-map complex keys.
    for (src, exact_nodes) in [
        // *m (1) + map (1) + 3 entries * 2 (6) = 8
        (
            b"a: &m {k0: 0, k1: 1, k2: 2}\nb: { *m : 1 }\n".as_slice(),
            8,
        ),
        // a's merge {} (1) + *m (1) + map (1) + k0: 0 (2) + merge val {} (1) = 6
        (b"a: &m {<<: {}, k0: 0}\nb: { *m : 1 }\n".as_slice(), 6),
    ] {
        let exact = YamlProjectionLimits {
            max_alias_nodes: exact_nodes,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        let under = YamlProjectionLimits {
            max_alias_nodes: exact_nodes - 1,
            ..exact
        };
        assert!(parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, exact).is_ok());
        assert!(validate_yaml_with_limits(src, exact).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, under).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(src, under).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree =
                parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, exact,)
                    .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, under,)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
    }
}

#[cfg(feature = "cst")]
#[test]
fn yaml_self_referential_merge_materialize_rejected() {
    use crate::formats::yaml::cst::YamlCstAdapter;
    use crate::model::cst::driver::{CstEditDriver, EditStep};

    let mut tree =
        parse_yaml_cst(SourceBuf::from_utf8(b"a: &m\n  b:\n    <<: *m\n".to_vec()).unwrap())
            .unwrap();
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
            &mut unshared,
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

    let mut tree = parse_yaml_cst(SourceBuf::from_utf8(b"a: &a [*a]\n".to_vec()).unwrap()).unwrap();
    let seq = (0..tree.nodes().len() as u32)
        .map(NodeId)
        .find(|&n| tree.is_kind(n, SK::SEQUENCE))
        .expect("anchored sequence present");
    let alias = (0..tree.nodes().len() as u32)
        .map(NodeId)
        .find(|&n| tree.is_kind(n, SK::YAML_ALIAS))
        .expect("alias node present");

    // 1. `prepare_mutation` rejects self-referential alias with `EE::SyntaxError`.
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

    // 2. `resolve_step_mut` (backing `resolve_step_for_edit`) rejects with `EE::SyntaxError`.
    let adapter = YamlCstAdapter::default();
    assert_eq!(
        adapter.resolve_step_mut(&mut tree, alias, EditStep::Index(0), true, &mut unshared),
        Err(EE::SyntaxError)
    );
    assert!(unshared.is_empty());

    // 3. `resolve_provenance_mut` (backing `resolve_provenance_for_edit`) rejects with `EE::SyntaxError`.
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
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    // 1. Exact-budget acceptance with both `MergeTask::PopAlias` and `MergeTask::PopContainer`
    //    live on the merge stack while checking the inner merge sequence.
    //    - `m1` direct merge: seq (1) + `{}` (1) + `{}` (1) = 3 nodes
    //    - `r` merge: outer seq (1) + `*m1` (1) + `m1` (1) + merge entry (1)
    //      + inner seq (1) + `{}` (1) + `{}` (1) + outer `{}` (1) = 8 nodes
    //    Total exact budget = 11 nodes.
    for (src, exact_nodes) in [
        (
            b"m1: &m1\n  <<: [{}, {}]\nr:\n  <<: [*m1, {}]\n".as_slice(),
            11usize,
        ),
        // Inline chained merge sequence without aliases:
        // outer seq (1) + map (1) + merge entry (1) + inner seq (1) + 3 empty maps (3) = 7.
        (b"<<: [{<<: [{}, {}]}, {}]\n".as_slice(), 7usize),
    ] {
        let exact = YamlProjectionLimits {
            max_alias_nodes: exact_nodes,
            max_alias_bytes: exact_nodes * NODE_COST_BYTES,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        let under_nodes = YamlProjectionLimits {
            max_alias_nodes: exact_nodes - 1,
            ..exact
        };
        let under_bytes = YamlProjectionLimits {
            max_alias_bytes: exact_nodes * NODE_COST_BYTES - 1,
            ..exact
        };
        assert!(
            parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, exact).is_ok(),
            "exact budget {exact_nodes} must pass for {:?}",
            core::str::from_utf8(src)
        );
        assert!(validate_yaml_with_limits(src, exact).is_ok());
        for under in [under_nodes, under_bytes] {
            assert_eq!(
                parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, under).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_with_limits(src, under).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
        #[cfg(feature = "cst")]
        {
            let tree =
                parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, exact,)
                    .is_ok()
            );
            for under in [under_nodes, under_bytes] {
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        under,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }
    }

    // 2. Chained merge sequences under a small `max_alias_nodes` cap must reject early as
    //    soon as `pending_targets + seq_items > remaining_expansion_nodes()`.
    let mut chained = String::from("<<: ");
    let depth = 8usize;
    let width = 20usize;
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

    let tight = YamlProjectionLimits {
        max_alias_nodes: 30,
        ..YamlProjectionLimits::for_source_len(chained.len())
    };
    let tight_bytes = YamlProjectionLimits {
        max_alias_nodes: 100_000,
        max_alias_bytes: 30 * NODE_COST_BYTES,
        ..YamlProjectionLimits::for_source_len(chained.len())
    };
    for lim in [tight, tight_bytes] {
        assert_eq!(
            parse_yaml_to_tape_with_limits(chained.as_bytes(), DuplicateKeyPolicy::Last, lim)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(chained.as_bytes(), lim).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(chained.as_bytes().to_vec()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, lim,)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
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
        let mut tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).unwrap();
        let orig_bytes = tree.render();
        let orig_nodes = tree.nodes().len();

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

        let adapter = YamlCstAdapter::default();
        let mut unshared = Vec::new();
        assert_eq!(
            adapter.prepare_mutation(
                &mut tree,
                ChildId::node(bx_entry).unwrap(),
                MutationKind::DeleteEntry,
                true,
                &mut unshared,
            ),
            Err(EE::SyntaxError),
            "expected SyntaxError for {:?}",
            core::str::from_utf8(src),
        );
        assert!(
            unshared.is_empty(),
            "expected no unshare events for {:?}, got {unshared:?}",
            core::str::from_utf8(src),
        );
        assert_eq!(
            tree.render(),
            orig_bytes,
            "CST output must remain completely unmodified on failed self-referential merge delete"
        );
        assert_eq!(
            tree.nodes().len(),
            orig_nodes,
            "CST node table must remain completely unmodified"
        );
    }
}

#[test]
fn yaml_ancestor_cycle_precedes_alias_limits() {
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    let check_syntax_err = |src: &[u8], limits: YamlProjectionLimits| {
        assert_eq!(
            parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, limits).unwrap_err(),
            EE::SyntaxError,
            "parse_yaml_to_tape_with_limits must return SyntaxError for {:?}",
            core::str::from_utf8(src),
        );
        assert_eq!(
            validate_yaml_with_limits(src, limits).unwrap_err(),
            EE::SyntaxError,
            "validate_yaml_with_limits must return SyntaxError for {:?}",
            core::str::from_utf8(src),
        );
        assert_eq!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                src,
                DuplicateKeyPolicy::Last,
                limits,
                |_| Ok(()),
            )
            .unwrap_err(),
            EE::SyntaxError,
            "for_each_yaml_doc_tape_with_limits must return SyntaxError for {:?}",
            core::str::from_utf8(src),
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap())
                .expect("cyclic YAML syntax must parse into CST");
            assert_eq!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, limits,)
                    .unwrap_err(),
                EE::SyntaxError,
                "project_yaml_document_tape_with_limits must return SyntaxError for {:?}",
                core::str::from_utf8(src),
            );
        }
    };

    // Nested self-merge cycles must report SyntaxError rather than exhausting alias budgets.
    for &src in &[
        b"a: &r\n  b:\n    <<: *r\n".as_slice(),
        b"a: &r\n  b:\n    <<: [*r]\n".as_slice(),
        b"a: &r\n  b:\n    - <<: *r\n".as_slice(),
    ] {
        let default_limits = YamlProjectionLimits::for_source_len(src.len());
        let tight_limits = YamlProjectionLimits {
            max_alias_nodes: 3,
            max_alias_depth: 1,
            ..default_limits
        };
        check_syntax_err(src, default_limits);
        check_syntax_err(src, tight_limits);
    }

    // Valid single-hop alias merges (direct and sequence form) succeed under max_alias_depth=1.
    for &src in &[
        b"a: &a {x: 1}\nb:\n  <<: *a\n".as_slice(),
        b"a: &a {x: 1}\nb:\n  <<: [*a]\n".as_slice(),
    ] {
        let single_hop_limits = YamlProjectionLimits {
            max_alias_depth: 1,
            ..YamlProjectionLimits::for_source_len(src.len())
        };
        assert!(
            parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, single_hop_limits)
                .is_ok(),
            "single-hop merge must pass under max_alias_depth=1 for {:?}",
            core::str::from_utf8(src),
        );
        assert!(validate_yaml_with_limits(src, single_hop_limits).is_ok());
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                src,
                DuplicateKeyPolicy::Last,
                single_hop_limits,
                |_| Ok(()),
            )
            .is_ok()
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap())
                .expect("valid single-hop YAML must parse into CST");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    single_hop_limits,
                )
                .is_ok()
            );
        }
    }

    // Non-alias merge nesting depth remains strictly bounded under max_alias_depth=1.
    let deep_inline_merge = b"<<: {<<: {<<: {x: 1}}}\n";
    let depth_one = YamlProjectionLimits {
        max_alias_depth: 1,
        ..YamlProjectionLimits::for_source_len(deep_inline_merge.len())
    };
    assert_eq!(
        parse_yaml_to_tape_with_limits(deep_inline_merge, DuplicateKeyPolicy::Last, depth_one,)
            .unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded),
    );
    assert_eq!(
        validate_yaml_with_limits(deep_inline_merge, depth_one).unwrap_err(),
        EE::Limit(CstLimitError::NodeLimitExceeded),
    );

    // Tight-budget value-alias cycle must report SyntaxError before hitting node/depth limits.
    let value_cycle = b"a: &r\n  k1: 1\n  k2: 2\n  k3: 3\n  b: *r\n";
    let tight = YamlProjectionLimits {
        max_alias_nodes: 3,
        max_alias_depth: 1,
        ..YamlProjectionLimits::for_source_len(value_cycle.len())
    };
    check_syntax_err(value_cycle, tight);
}

#[test]
fn yaml_tag_directive_whitespace_guard() {
    use crate::formats::yaml::cst::validate_yaml_with_limits;

    let reserved = b"%TAGFOO bar\n---\na: 1\n";
    let real_space = b"%TAG !e! tag:example.com,2000:\n---\na: 1\n";
    let real_tab = b"%TAG\t!e!\ttag:example.com,2000:\n---\na: 1\n";
    let zero_tags = YamlProjectionLimits {
        max_tag_handles: 0,
        ..YamlProjectionLimits::for_source_len(real_space.len())
    };

    let tape =
        parse_yaml_to_tape_with_limits(reserved, DuplicateKeyPolicy::Last, zero_tags).unwrap();
    assert_eq!(tape.container_len(0), Some(1));
    assert_eq!(tape.raw_bytes(tape.nodes()[1]), Some(b"a".as_slice()));
    assert_eq!(tape.raw_bytes(tape.nodes()[2]), Some(b"1".as_slice()));
    assert!(
        parse_yaml_to_tape_with_limits(reserved, DuplicateKeyPolicy::Refuse, zero_tags).is_ok()
    );
    assert!(validate_yaml_with_limits(reserved, zero_tags).is_ok());
    assert!(
        validate_yaml_refuse_dups_with_limits_offset(reserved, zero_tags, YamlSchema::Core).is_ok()
    );
    #[cfg(feature = "cst")]
    {
        let tree = parse_yaml_cst(SourceBuf::from_utf8(reserved.to_vec()).unwrap()).expect("CST");
        let (ctape, _, _) =
            project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, zero_tags)
                .unwrap();
        assert_eq!(ctape.container_len(0), Some(1));
        assert_eq!(ctape.raw_bytes(ctape.nodes()[2]), Some(b"1".as_slice()));
    }

    for real_tag in [real_space.as_slice(), real_tab.as_slice()] {
        assert_eq!(
            parse_yaml_to_tape_with_limits(real_tag, DuplicateKeyPolicy::Last, zero_tags)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(real_tag, zero_tags).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_refuse_dups_with_limits_offset(real_tag, zero_tags, YamlSchema::Core)
                .unwrap_err()
                .err,
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree =
                parse_yaml_cst(SourceBuf::from_utf8(real_tag.to_vec()).unwrap()).expect("CST");
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    zero_tags,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
    }
}

#[test]
fn yaml_cyclic_and_non_cyclic_complex_alias_keys() {
    use crate::formats::yaml::cst::validate_yaml_with_limits;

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
        assert_eq!(
            parse_yaml_to_tape(src).unwrap_err(),
            EE::SyntaxError,
            "parse_yaml_to_tape must reject cyclic alias key {:?}",
            core::str::from_utf8(src)
        );
        assert_eq!(
            parse_yaml_to_tape_with_depth(src, DEFAULT_YAML_MAX_DEPTH, DuplicateKeyPolicy::Refuse,)
                .unwrap_err(),
            EE::SyntaxError,
            "parse_yaml_to_tape(Refuse) must reject {:?}",
            core::str::from_utf8(src)
        );
        assert_eq!(
            validate_yaml(src).unwrap_err(),
            EE::SyntaxError,
            "validate_yaml must reject {:?}",
            core::str::from_utf8(src)
        );
        assert_eq!(
            validate_yaml_with_limits(src, limits).unwrap_err(),
            EE::SyntaxError
        );
        assert_eq!(
            validate_yaml_refuse_dups_with_limits_offset(src, limits, YamlSchema::Core)
                .unwrap_err()
                .err,
            EE::SyntaxError
        );
        assert_eq!(
            for_each_yaml_doc_tape::<EE>(
                src,
                DEFAULT_YAML_MAX_DEPTH,
                DuplicateKeyPolicy::Last,
                |_| Ok(()),
            )
            .unwrap_err(),
            EE::SyntaxError
        );
        assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap())
                .expect("cyclic alias key syntax must parse into CST");
            assert_eq!(
                project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                EE::SyntaxError,
                "CstBackend must reject {:?}",
                core::str::from_utf8(src)
            );
        }
    }
    // Unspaced `*r: 1` (colon glued into anchor name) also rejects across all entry points.
    for &src in &[
        b"a: &r\n  *r: 1\n".as_slice(),
        b"a: &r\n  b:\n    *r: 1\n".as_slice(),
    ] {
        assert_eq!(parse_yaml_to_tape(src).unwrap_err(), EE::SyntaxError);
        assert_eq!(validate_yaml(src).unwrap_err(), EE::SyntaxError);
        assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
    }

    // Non-cyclic complex alias keys (sibling, shadowed anchor name, complex-key anchor
    // referenced by its own value, and DAG reuse) must succeed identically across all
    // backends.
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
        let nodes = tape.nodes();
        assert!(
            nodes.windows(2).any(|w| {
                tape.raw_bytes(w[0]) == Some(expected_key)
                    && tape.raw_bytes(w[1]) == Some(expected_val)
            }),
            "expected ({:?} => {:?}) in tape for {:?}",
            core::str::from_utf8(expected_key),
            core::str::from_utf8(expected_val),
            core::str::from_utf8(src),
        );
        assert!(validate_yaml(src).is_ok());
        assert!(
            validate_yaml_refuse_dups_with_limits_offset(src, limits, YamlSchema::Core).is_ok()
        );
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
    use alloc::format;
    use alloc::string::String;
    use alloc::vec::Vec;

    // Craft 80 distinct string keys colliding into the same bucket mod 256 for a known seed
    // so open-addressed tables exceed `MAX_PROBE = 64` and promote to `BTreeMap`/`BTreeSet`.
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
        doc.push_str(&format!("{k}: {i}\n"));
    }
    let lim = YamlProjectionLimits::for_source_len(doc.len());
    let tape = parse_yaml_to_tape_with_limits_and_seed(
        doc.as_bytes(),
        DuplicateKeyPolicy::Refuse,
        lim,
        YamlSchema::Core,
        seed,
    )
    .expect("colliding keys must succeed via BTreeSet fallback");
    assert_eq!(tape.container_len(0), Some(80));

    let mut dup_doc = doc.clone();
    dup_doc.push_str(&format!("{}: 999\n", keys[79]));
    assert!(
        parse_yaml_to_tape_with_limits_and_seed(
            dup_doc.as_bytes(),
            DuplicateKeyPolicy::Refuse,
            lim,
            YamlSchema::Core,
            seed,
        )
        .is_err(),
        "Refuse must still detect duplicate after BTree fallback"
    );

    // 2. FastProjector dedup_entries path (duplicate key forces fallback out of DirectTapeSink).
    let tape_last = parse_yaml_to_tape_with_limits_and_seed(
        dup_doc.as_bytes(),
        DuplicateKeyPolicy::Last,
        lim,
        YamlSchema::Core,
        seed,
    )
    .expect("dedup_entries BTreeMap fallback must succeed");
    assert_eq!(tape_last.container_len(0), Some(80));

    // 3. KeySet merge path (`<<: *base`).
    let mut merge_doc = String::from("base: &b\n");
    for (i, k) in keys.iter().enumerate() {
        merge_doc.push_str(&format!("  {k}: {i}\n"));
    }
    merge_doc.push_str("merged:\n  <<: *b\n");
    for (i, k) in keys.iter().take(70).enumerate() {
        merge_doc.push_str(&format!("  {k}: {}\n", i + 1000));
    }
    let mlim = YamlProjectionLimits::for_source_len(merge_doc.len());
    let mtape = parse_yaml_to_tape_with_limits_and_seed(
        merge_doc.as_bytes(),
        DuplicateKeyPolicy::Last,
        mlim,
        YamlSchema::Core,
        seed,
    )
    .expect("KeySet BTreeSet fallback during merge must succeed");
    assert_eq!(mtape.container_len(0), Some(2));
}
