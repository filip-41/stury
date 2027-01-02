//! TOML 1.1 lossless Concrete Syntax Tree (CST) parser, `TreeTape`/`TreeFacts` projector,
//! byte-preserving edit driver, and streaming writer (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

#[cfg(feature = "cst")]
mod edit;
mod parse;
#[cfg(feature = "cst")]
mod project;
mod scalar;
mod tape;
pub(crate) mod write;

use crate::model::DEFAULT_MAX_DEPTH;
#[cfg(feature = "cst")]
use crate::model::cst::driver::CstEditDriver;
#[cfg(feature = "cst")]
use crate::model::cst::{SyntaxKind, TokenKind};

#[cfg(feature = "cst")]
pub use edit::TomlCstAdapter;
#[cfg(feature = "cst")]
pub use parse::parse_toml_cst;
#[cfg(feature = "cst")]
pub(crate) use parse::parse_toml_cst_offset;
#[cfg(feature = "cst")]
pub use project::project_toml_tape;
#[doc(hidden)]
pub use scalar::{
    TomlDateTime, TomlDateTimeKind, TomlNumber, parse_toml_datetime, parse_toml_number,
};
pub use tape::{parse_toml_tape, validate};
pub(crate) use tape::{parse_toml_tape_offset, validate_offset};
pub use write::TomlWriter;

/// TOML-specific CST syntax node kind for a standard `[table]` header and its owned entries.
#[cfg(feature = "cst")]
pub(crate) const SK_TABLE_SECTION: SyntaxKind = SyntaxKind(100);
/// TOML-specific CST syntax node kind for an `[[array.of.tables]]` header and its owned entries.
#[cfg(feature = "cst")]
pub(crate) const SK_ARRAY_TABLE_SECTION: SyntaxKind = SyntaxKind(101);
/// TOML-specific CST syntax node kind for a `[a.b]` or `[[a.b]]` header wrapper.
#[cfg(feature = "cst")]
pub(crate) const SK_HEADER: SyntaxKind = SyntaxKind(102);
/// TOML-specific CST syntax node kind for a simple or dotted key path (`a.b."c"`).
#[cfg(feature = "cst")]
pub(crate) const SK_KEY_PATH: SyntaxKind = SyntaxKind(103);
/// TOML-specific CST syntax node kind wrapping one segment inside [`SK_KEY_PATH`] (`meta` = segment index).
#[cfg(feature = "cst")]
pub(crate) const SK_KEY_SEG: SyntaxKind = SyntaxKind(104);

/// TOML-specific token flag for multiline double-quoted (`"""..."""`) or single-quoted (`'''...'''`).
#[cfg(feature = "cst")]
pub(crate) const TF_MULTILINE: u8 = 1 << 6;
/// TOML-specific token flag for date/time/datetime temporal literals.
#[cfg(feature = "cst")]
pub(crate) const TF_TEMPORAL: u8 = 1 << 7;

/// Token kind used for TOML bare/quoted keys and temporal values (mapped onto core [`TokenKind`]).
#[cfg(feature = "cst")]
pub(crate) const TK_DATETIME: TokenKind = TokenKind::SCALAR;

/// Resource limits enforced during TOML CST parsing and semantic projection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TomlLimits {
    /// Maximum nesting depth of tables, arrays, and inline tables.
    pub max_depth: usize,
    /// Maximum logical DOM nodes created during parsing/projection (`0` = unlimited).
    pub max_nodes: usize,
}

impl Default for TomlLimits {
    #[inline]
    fn default() -> Self {
        Self {
            max_depth: DEFAULT_MAX_DEPTH,
            max_nodes: 0,
        }
    }
}

/// Options governing direct TOML tape/CST parsing and validation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TomlParseOptions {
    /// Depth and node budget limits.
    pub limits: TomlLimits,
    /// Optional per-parse hash seed (`None` derives a deterministic seed from input length).
    pub seed: Option<u64>,
}

#[cfg(feature = "cst")]
const TOML_DRIVER: TomlCstAdapter = TomlCstAdapter::new();

/// Returns the default TOML 1.1 [`CstEditDriver`] for `ops::edit::EditSession`.
#[cfg(feature = "cst")]
#[inline]
pub(crate) fn toml_driver() -> &'static dyn CstEditDriver {
    &TOML_DRIVER
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "cst")]
    use crate::model::cst::source::SourceBuf;

    #[test]
    fn toml_v11_constructs_accepted() {
        let v11_cases: &[&[u8]] = &[
            b"t = {\n  a = 1,\n}\n", // multiline inline table + trailing comma
            b"t = { a = 1, }\n",     // trailing comma in inline table
            b"tm = 12:30\n",         // datetime/time omitting seconds
            b"esc = \"\\e\"\n",      // \e escape
            b"hex = \"\\x41\"\n",    // \xHH escape
        ];
        let opts = TomlParseOptions::default();
        for &src in v11_cases {
            assert!(
                validate(src, &opts).is_ok(),
                "TOML 1.1 must accept {:?}",
                core::str::from_utf8(src)
            );
            assert!(
                parse_toml_tape(src, &opts).is_ok(),
                "tape must accept {:?}",
                core::str::from_utf8(src)
            );
            #[cfg(feature = "cst")]
            assert!(
                TomlCstAdapter::new()
                    .parse(SourceBuf::from_utf8(src.to_vec()).unwrap())
                    .is_ok(),
                "driver must accept {:?}",
                core::str::from_utf8(src)
            );
        }
    }

    #[cfg(feature = "cst")]
    #[test]
    fn single_pass_cst_matches_tape_semantics_and_preserves_bytes() {
        let valid_cases: &[&[u8]] = &[
            b"# banner\r\na.b = 1 # inline\r\n[sec]\r\n\"k\" = [ # open\r\n  1, # one\r\n  { x = 2, }, # v1.1\r\n]\r\n[[items]]\r\nname = 'ok'\r\n",
            b"t = { a.b = 1, a.c = 2 }\n",
            b"k = [1 , 2]\n",
            b"[a]\n[a.b]\nx = 0x10\n",
        ];
        for &src in valid_cases {
            let tree = parse_toml_cst(
                SourceBuf::from_utf8(src.to_vec()).unwrap(),
                &crate::formats::toml::TomlParseOptions::default(),
            )
            .expect("valid cst");
            let rendered = tree.render();
            assert_eq!(rendered.as_slice(), src, "lossless CST round-trip mismatch");
            let (cst_tape, _, _) = project_toml_tape(&tree).expect("project");
            let direct_tape =
                parse_toml_tape(src, &crate::formats::toml::TomlParseOptions::default())
                    .expect("direct tape");
            assert_eq!(cst_tape.nodes().len(), direct_tape.nodes().len());
            validate(src, &TomlParseOptions::default()).expect("validate");
        }

        let invalid_semantic: &[&[u8]] = &[
            b"a = 1\na = 2\n",
            b"a = 1\n\"\\u0061\" = 2\n",
            b"[a]\nx = 1\n[a]\ny = 2\n",
            b"a = { b = 1 }\n[a.c]\nd = 2\n",
            b"[a.b]\nx = 1\n[a]\nb.y = 2\n",
            b"[[a]]\nx = 1\n[a]\ny = 2\n",
        ];
        for &src in invalid_semantic {
            assert!(
                parse_toml_cst(
                    SourceBuf::from_utf8(src.to_vec()).unwrap(),
                    &crate::formats::toml::TomlParseOptions::default()
                )
                .is_err(),
                "single-pass CST must reject {:?}",
                core::str::from_utf8(src)
            );
            assert!(validate(src, &TomlParseOptions::default()).is_err());
            assert!(
                parse_toml_tape(src, &crate::formats::toml::TomlParseOptions::default()).is_err()
            );
        }
    }

    #[cfg(feature = "cst")]
    fn cst(src: &[u8]) -> crate::model::cst::tree::CstTree {
        parse_toml_cst(
            SourceBuf::from_utf8(src.to_vec()).unwrap(),
            &crate::formats::toml::TomlParseOptions::default(),
        )
        .unwrap()
    }

    fn wide_toml() -> alloc::string::String {
        use core::fmt::Write;
        // Cross the 16-key `INDEXED_AFTER` hash threshold (24 keys + dotted table lookup hit).
        let mut wide = alloc::string::String::new();
        for i in 0..24 {
            writeln!(wide, "k{i:02} = {i}").unwrap();
        }
        wide.push_str("sub.x = 1\nsub.y = 2\n");
        wide
    }

    #[cfg(feature = "cst")]
    #[test]
    fn toml_writer_raw_replace_depth_comments_and_aot_self_rename() {
        use crate::model::NodeKind;
        use crate::model::cst::driver::{CstEditDriver, EditStep, InsertSpec, Position, ValueSpec};
        use crate::model::cst::tree::{ChildId, CstTree};
        use crate::model::write::WriteOptions;
        use alloc::vec::Vec;

        // 1. Writer does not misuse Node::n() on scalars (would emit bogus comments / panic).
        let tree = cst(b"a = \"hello world!\"\n# b comment\nb = 2\n");
        let (tape, facts, _) = project_toml_tape(&tree).unwrap();
        let mut out = Vec::new();
        crate::model::write::write_tape_to_writer(
            &tape,
            facts.as_ref(),
            &mut TomlWriter::new(WriteOptions::default()).unwrap(),
            &mut out,
        )
        .unwrap();
        let out_str = core::str::from_utf8(&out).unwrap();
        assert_eq!(out_str.matches("# b comment").count(), 1, "got:\n{out_str}");
        assert!(out_str.contains("a = \"hello world!\""), "got:\n{out_str}");
        assert!(out_str.contains("b = 2"), "got:\n{out_str}");

        // 2. replace_raw & ValueSpec::Raw clone validated subtree (preserving SK::ARRAY / TK::NUMBER).
        let ad = TomlCstAdapter::new();
        let mut t2 = cst(b"a = 1 # keep\n");
        let key_a = |t: &mut CstTree| {
            ChildId::node(ad.resolve_path(t, &[EditStep::Key("a")]).unwrap()).unwrap()
        };
        for (use_set, raw, kind, expect_lo, expect_len, rendered) in [
            (true, "42", NodeKind::Int, Some(42), None, "a = 42 # keep\n"),
            (
                false,
                "[1, 2]",
                NodeKind::Array,
                None,
                Some(2),
                "a = [1, 2] # keep\n",
            ),
            (
                false,
                "{ x = 1 }",
                NodeKind::Object,
                None,
                Some(1),
                "a = { x = 1 } # keep\n",
            ),
        ] {
            let target = key_a(&mut t2);
            if use_set {
                ad.set(&mut t2, target, ValueSpec::Raw(raw.into())).unwrap();
            } else {
                ad.replace_raw(&mut t2, target, raw).unwrap();
            }
            let (tp, _, _) = project_toml_tape(&t2).unwrap();
            assert_eq!(tp.nodes()[2].kind(), Some(kind));
            if let Some(lo) = expect_lo {
                assert_eq!(tp.nodes()[2].lo(), lo);
            }
            if let Some(len) = expect_len {
                assert_eq!(tp.container_len(2), Some(len));
            }
            assert_eq!(core::str::from_utf8(&t2.render()).unwrap(), rendered);
        }

        let root2 = ChildId::node(t2.root()).unwrap();
        for (key, raw) in [("arr", "[1, 2]"), ("obj", "{ x = 1 }")] {
            ad.insert(
                &mut t2,
                root2,
                Position::Last,
                InsertSpec::Member {
                    key: key.into(),
                    value: ValueSpec::Raw(raw.into()),
                },
            )
            .unwrap();
        }
        let (tp_ins, _, _) = project_toml_tape(&t2).unwrap();
        assert_eq!(tp_ins.container_len(0), Some(3));
        for (key, kind, len) in [
            (b"arr".as_slice(), NodeKind::Array, 2),
            (b"obj".as_slice(), NodeKind::Object, 1),
        ] {
            let vi = tp_ins
                .nodes()
                .iter()
                .enumerate()
                .find_map(|(i, &n)| (tp_ins.raw_bytes(n) == Some(key)).then_some(i + 1))
                .expect("inserted key");
            assert_eq!(tp_ins.nodes()[vi].kind(), Some(kind));
            assert_eq!(tp_ins.container_len(vi as u32), Some(len));
        }
        assert_eq!(
            core::str::from_utf8(&t2.render()).unwrap(),
            "a = { x = 1 } # keep\narr = [1, 2]\nobj = { x = 1 }\n"
        );
        for bad in ["42 # bad", "42\n", "1\nb = 2"] {
            let target_bad = key_a(&mut t2);
            assert!(
                ad.replace_raw(&mut t2, target_bad, bad).is_err(),
                "must reject invalid raw payload {bad:?}"
            );
        }

        // 3. Unbounded dotted-key scan enforces max_depth eagerly.
        let tight = TomlParseOptions {
            limits: TomlLimits {
                max_depth: 2,
                max_nodes: 0,
            },
            ..Default::default()
        };
        assert!(parse_toml_tape(b"a.b = 1\n", &tight).is_ok());
        assert!(parse_toml_tape(b"a.b.c = 1\n", &tight).is_err());

        // 4. Section header inline comments preserved on projection and rewrite.
        for sec_src in [
            b"[sec] # header note\nk = 1\n".as_slice(),
            b"[[aot]] # header note\nk = 1\n".as_slice(),
        ] {
            let stree = cst(sec_src);
            let (stape, sfacts, _) = project_toml_tape(&stree).unwrap();
            let mut sout = Vec::new();
            crate::model::write::write_tape_to_writer(
                &stape,
                sfacts.as_ref(),
                &mut TomlWriter::new(WriteOptions::default()).unwrap(),
                &mut sout,
            )
            .unwrap();
            let sstr = core::str::from_utf8(&sout).unwrap();
            assert!(
                sstr.contains("# header note"),
                "missing header comment for {:?}:\n{sstr}",
                core::str::from_utf8(sec_src)
            );
        }

        // 5. No-op AOT self-rename allowed.
        let mut aot_tree = cst(b"[[items]]\nx = 1\n[[items]]\nx = 2\n");
        let first_aot = ad
            .resolve_path(&mut aot_tree, &[EditStep::Key("items"), EditStep::Index(0)])
            .unwrap();
        assert!(
            ad.rename(&mut aot_tree, ChildId::node(first_aot).unwrap(), "items")
                .is_ok()
        );
    }

    #[test]
    fn toml_explicit_seed_entry_points() {
        let opts = TomlParseOptions::default();
        let wide = wide_toml();
        let src = wide.as_bytes();

        let tape_a = parse_toml_tape(
            src,
            &crate::formats::toml::TomlParseOptions {
                seed: Some(0x1234_5678_9ABC_DEF0),
                ..opts
            },
        )
        .expect("seeded tape parse A");
        let tape_b = parse_toml_tape(
            src,
            &crate::formats::toml::TomlParseOptions {
                seed: Some(0x0FED_CBA9_8765_4321),
                ..opts
            },
        )
        .expect("seeded tape parse B");
        assert_eq!(tape_a.container_len(0), Some(25));
        assert_eq!(tape_a.nodes().len(), tape_b.nodes().len());
        validate(
            src,
            &crate::formats::toml::TomlParseOptions {
                seed: Some(0x1234_5678_9ABC_DEF0),
                ..opts
            },
        )
        .expect("seeded validate A");
        validate(
            src,
            &crate::formats::toml::TomlParseOptions {
                seed: Some(0x0FED_CBA9_8765_4321),
                ..opts
            },
        )
        .expect("seeded validate B");

        let mut dup_early = wide.clone();
        dup_early.push_str("k05 = 999\n");
        let mut dup_late = wide;
        dup_late.push_str("k20 = 999\n");
        for dup in [dup_early.as_bytes(), dup_late.as_bytes()] {
            assert!(
                parse_toml_tape(
                    dup,
                    &crate::formats::toml::TomlParseOptions {
                        seed: Some(7),
                        ..opts
                    }
                )
                .is_err()
            );
            assert!(
                validate(
                    dup,
                    &crate::formats::toml::TomlParseOptions {
                        seed: Some(7),
                        ..opts
                    }
                )
                .is_err()
            );
        }
    }

    #[cfg(feature = "cst")]
    #[test]
    fn toml_cst_reseed_index_projects_wide_table() {
        use crate::host::SplitMix64;

        let wide = wide_toml();
        let src = wide.as_bytes();

        let mut tree = cst(src);
        let orig_seed = tree.index_seed();

        let mut rng_a = SplitMix64::new(0x1234_5678_9ABC_DEF0);
        tree.seed_from_rng(&mut rng_a);
        let seed_a = tree.index_seed();
        assert_ne!(seed_a, orig_seed);
        let (len_a, nodes_a) = {
            let (tape_a, _, _) = project_toml_tape(&tree).expect("reseeded CST project A");
            (tape_a.container_len(0), tape_a.nodes().len())
        };

        let mut rng_b = SplitMix64::new(0x0FED_CBA9_8765_4321);
        tree.seed_from_rng(&mut rng_b);
        assert_ne!(tree.index_seed(), seed_a);
        let (len_b, nodes_b) = {
            let (tape_b, _, _) = project_toml_tape(&tree).expect("reseeded CST project B");
            (tape_b.container_len(0), tape_b.nodes().len())
        };

        let direct = parse_toml_tape(
            src,
            &crate::formats::toml::TomlParseOptions {
                seed: Some(seed_a),
                ..TomlParseOptions::default()
            },
        )
        .expect("direct seeded parse");
        assert_eq!(len_a, Some(25));
        assert_eq!(len_b, Some(25));
        assert_eq!(nodes_a, nodes_b);
        assert_eq!(nodes_a, direct.nodes().len());
    }

    #[test]
    fn toml_hash_probe_cap_promotes_to_btree_fallback_and_detects_duplicates() {
        use alloc::format;
        use alloc::string::String;
        use alloc::vec::Vec;

        // Build > 64 distinct keys that hash to the same slot mod 256 for `seed` so `DomArena`
        // hits `MAX_PROBE = 64` and promotes to its `BTreeMap` fallback.
        let seed: u64 = 0xCAFE_BABE_1234_5678;
        let mut keys: Vec<String> = Vec::new();
        let mut target: Option<usize> = None;
        let mut n = 0usize;
        while keys.len() < 80 {
            let k = format!("k{n}");
            let b = (tape::slot_hash(0, tape::hash_key(k.as_bytes(), seed)) as usize) & 255;
            match target {
                None => {
                    target = Some(b);
                    keys.push(k);
                }
                Some(tb) if b == tb => keys.push(k),
                _ => {}
            }
            n += 1;
        }

        let mut doc = String::new();
        for (i, k) in keys.iter().enumerate() {
            doc.push_str(&format!("{k} = {i}\n"));
        }
        let opts = TomlParseOptions::default();
        let tape = parse_toml_tape(
            doc.as_bytes(),
            &crate::formats::toml::TomlParseOptions {
                seed: Some(seed),
                ..opts
            },
        )
        .expect("colliding TOML keys must succeed via BTreeMap fallback");
        assert_eq!(tape.container_len(0), Some(80));
        validate(
            doc.as_bytes(),
            &crate::formats::toml::TomlParseOptions {
                seed: Some(seed),
                ..opts
            },
        )
        .expect("validate with colliding TOML keys must succeed");

        let mut dup = doc;
        dup.push_str(&format!("{} = 999\n", keys[79]));
        assert!(
            parse_toml_tape(
                dup.as_bytes(),
                &crate::formats::toml::TomlParseOptions {
                    seed: Some(seed),
                    ..opts
                }
            )
            .is_err(),
            "duplicate key after BTreeMap fallback must be rejected"
        );
        assert!(
            validate(
                dup.as_bytes(),
                &crate::formats::toml::TomlParseOptions {
                    seed: Some(seed),
                    ..opts
                }
            )
            .is_err()
        );
    }
}
