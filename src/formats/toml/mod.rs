//! TOML 1.0/1.1 lossless Concrete Syntax Tree (CST) parser, `TreeTape`/`TreeFacts` projector,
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
pub(crate) use parse::parse_toml_cst_with_limits_and_seed_offset;
#[cfg(feature = "cst")]
pub use parse::{parse_toml_cst, parse_toml_cst_with_limits, parse_toml_cst_with_spec};
pub use parse::{validate, validate_with_spec};
#[cfg(feature = "cst")]
pub use project::project_toml_tape;
#[doc(hidden)]
pub use scalar::{
    TomlDateTime, TomlDateTimeKind, TomlNumber, parse_toml_datetime, parse_toml_number,
};
pub(crate) use tape::parse_toml_tape_with_options_and_seed_offset;
pub(crate) use tape::validate_with_options_and_seed_offset;
pub use tape::{
    parse_toml_tape, parse_toml_tape_with_options, parse_toml_tape_with_options_and_seed,
    validate_with_options, validate_with_options_and_seed,
};
pub use write::{TomlWriter, write_toml};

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

/// TOML specification version governing 1.0 vs 1.1 syntax rules and emitter output.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum TomlSpec {
    /// Strict TOML 1.0 (single-line inline tables without trailing commas, mandatory datetime seconds,
    /// no `\e`/`\xHH` escapes).
    V1_0,
    /// TOML 1.1 (multiline inline tables with trailing commas, optional datetime seconds,
    /// `\e` and `\xHH` escapes).
    #[default]
    V1_1,
}

impl TomlSpec {
    /// Returns `true` for [`TomlSpec::V1_1`].
    #[inline]
    #[must_use]
    pub const fn is_v11(self) -> bool {
        matches!(self, Self::V1_1)
    }
}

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

/// Options governing direct TOML tape parsing and validation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TomlParseOptions {
    /// TOML specification version (`V1_0` or `V1_1`).
    pub spec: TomlSpec,
    /// Depth and node budget limits.
    pub limits: TomlLimits,
}

#[cfg(feature = "cst")]
const TOML_DRIVER_V11: TomlCstAdapter = TomlCstAdapter::new(TomlSpec::V1_1);

/// Returns the default TOML 1.1 [`CstEditDriver`] for `ops::edit::EditSession`.
#[cfg(feature = "cst")]
#[inline]
pub(crate) fn toml_driver() -> &'static dyn CstEditDriver {
    &TOML_DRIVER_V11
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "cst")]
    use crate::model::cst::source::SourceBuf;

    #[test]
    fn toml_v10_rejects_v11_only_constructs_and_v11_accepts() {
        let v11_cases: &[&[u8]] = &[
            b"t = {\n  a = 1,\n}\n", // multiline inline table + trailing comma
            b"t = { a = 1, }\n",     // trailing comma in inline table
            b"tm = 12:30\n",         // datetime/time omitting seconds
            b"esc = \"\\e\"\n",      // \e escape
            b"hex = \"\\x41\"\n",    // \xHH escape
        ];
        let v10_opts = TomlParseOptions {
            spec: TomlSpec::V1_0,
            limits: TomlLimits::default(),
        };
        let v11_opts = TomlParseOptions {
            spec: TomlSpec::V1_1,
            limits: TomlLimits::default(),
        };
        for &src in v11_cases {
            assert!(
                validate_with_spec(src, TomlSpec::V1_0).is_err(),
                "V1_0 must reject {:?}",
                core::str::from_utf8(src)
            );
            assert!(
                parse_toml_tape_with_options(src, &v10_opts).is_err(),
                "tape V1_0 must reject {:?}",
                core::str::from_utf8(src)
            );
            #[cfg(feature = "cst")]
            assert!(
                TomlCstAdapter::new(TomlSpec::V1_0)
                    .parse(SourceBuf::from_utf8(src.to_vec()).unwrap())
                    .is_err(),
                "driver V1_0 must reject {:?}",
                core::str::from_utf8(src)
            );
            assert!(
                validate_with_spec(src, TomlSpec::V1_1).is_ok(),
                "V1_1 must accept {:?}",
                core::str::from_utf8(src)
            );
            assert!(
                parse_toml_tape_with_options(src, &v11_opts).is_ok(),
                "tape V1_1 must accept {:?}",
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
            let tree =
                parse_toml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("valid cst");
            let rendered = tree.render();
            assert_eq!(rendered.as_slice(), src, "lossless CST round-trip mismatch");
            let (cst_tape, _, _) = project_toml_tape(&tree).expect("project");
            let direct_tape = parse_toml_tape(src).expect("direct tape");
            assert_eq!(cst_tape.nodes().len(), direct_tape.nodes().len());
            validate(src).expect("validate");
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
                parse_toml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).is_err(),
                "single-pass CST must reject {:?}",
                core::str::from_utf8(src)
            );
            assert!(validate(src).is_err());
            assert!(parse_toml_tape(src).is_err());
        }
    }

    #[cfg(feature = "cst")]
    #[test]
    fn toml_writer_raw_replace_depth_comments_and_aot_self_rename() {
        use crate::model::NodeKind;
        use crate::model::cst::driver::{CstEditDriver, EditStep, InsertSpec, Position, ValueSpec};
        use crate::model::write::WriteOptions;
        use alloc::vec::Vec;

        // 1. Writer does not misuse Node::n() on scalars (would emit bogus comments / panic).
        let src = b"a = \"hello world!\"\n# b comment\nb = 2\n";
        let tree = parse_toml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).unwrap();
        let (tape, facts, _) = project_toml_tape(&tree).unwrap();
        let mut out = Vec::new();
        write_toml(&tape, facts.as_ref(), WriteOptions::default(), &mut out).unwrap();
        let out_str = core::str::from_utf8(&out).unwrap();
        assert_eq!(out_str.matches("# b comment").count(), 1, "got:\n{out_str}");
        assert!(out_str.contains("a = \"hello world!\""), "got:\n{out_str}");
        assert!(out_str.contains("b = 2"), "got:\n{out_str}");

        // 2. replace_raw & ValueSpec::Raw clone validated subtree (preserving SK::ARRAY / TK::NUMBER).
        let ad = TomlCstAdapter::new(TomlSpec::V1_1);
        let mut t2 =
            parse_toml_cst(SourceBuf::from_utf8(b"a = 1 # keep\n".to_vec()).unwrap()).unwrap();
        let target = ad.resolve_path(&t2, &[EditStep::Key("a")]).unwrap();
        ad.set(
            &mut t2,
            crate::model::cst::tree::ChildId::node(target).unwrap(),
            ValueSpec::Raw("42".into()),
        )
        .unwrap();
        let (tp2, _, _) = project_toml_tape(&t2).unwrap();
        assert_eq!(tp2.nodes()[2].kind(), Some(NodeKind::Int));
        assert_eq!(tp2.nodes()[2].lo(), 42);
        let rendered2 = t2.render();
        assert_eq!(core::str::from_utf8(&rendered2).unwrap(), "a = 42 # keep\n");

        let target2 = ad.resolve_path(&t2, &[EditStep::Key("a")]).unwrap();
        ad.replace_raw(
            &mut t2,
            crate::model::cst::tree::ChildId::node(target2).unwrap(),
            "[1, 2]",
        )
        .unwrap();
        let (tp3, _, _) = project_toml_tape(&t2).unwrap();
        assert_eq!(tp3.nodes()[2].kind(), Some(NodeKind::Array));
        assert_eq!(tp3.container_len(2), Some(2));
        let rendered3 = t2.render();
        assert_eq!(
            core::str::from_utf8(&rendered3).unwrap(),
            "a = [1, 2] # keep\n"
        );

        let target3 = ad.resolve_path(&t2, &[EditStep::Key("a")]).unwrap();
        ad.replace_raw(
            &mut t2,
            crate::model::cst::tree::ChildId::node(target3).unwrap(),
            "{ x = 1 }",
        )
        .unwrap();
        let (tp4, _, _) = project_toml_tape(&t2).unwrap();
        assert_eq!(tp4.nodes()[2].kind(), Some(NodeKind::Object));
        assert_eq!(tp4.container_len(2), Some(1));
        assert_eq!(
            core::str::from_utf8(&t2.render()).unwrap(),
            "a = { x = 1 } # keep\n"
        );
        let root2 = crate::model::cst::tree::ChildId::node(t2.root()).unwrap();
        ad.insert(
            &mut t2,
            root2,
            Position::Last,
            InsertSpec::Member {
                key: "arr".into(),
                value: ValueSpec::Raw("[1, 2]".into()),
            },
        )
        .unwrap();
        ad.insert(
            &mut t2,
            root2,
            Position::Last,
            InsertSpec::Member {
                key: "obj".into(),
                value: ValueSpec::Raw("{ x = 1 }".into()),
            },
        )
        .unwrap();
        let (tp_ins, _, _) = project_toml_tape(&t2).unwrap();
        assert_eq!(tp_ins.container_len(0), Some(3));
        let arr_val = tp_ins
            .nodes()
            .iter()
            .enumerate()
            .find_map(|(i, &n)| (tp_ins.raw_bytes(n) == Some(b"arr")).then_some(i + 1))
            .expect("inserted arr key");
        assert_eq!(tp_ins.nodes()[arr_val].kind(), Some(NodeKind::Array));
        assert_eq!(tp_ins.container_len(arr_val as u32), Some(2));
        let obj_val = tp_ins
            .nodes()
            .iter()
            .enumerate()
            .find_map(|(i, &n)| (tp_ins.raw_bytes(n) == Some(b"obj")).then_some(i + 1))
            .expect("inserted obj key");
        assert_eq!(tp_ins.nodes()[obj_val].kind(), Some(NodeKind::Object));
        assert_eq!(tp_ins.container_len(obj_val as u32), Some(1));
        assert_eq!(
            core::str::from_utf8(&t2.render()).unwrap(),
            "a = { x = 1 } # keep\narr = [1, 2]\nobj = { x = 1 }\n"
        );
        for bad in ["42 # bad", "42\n", "1\nb = 2"] {
            let target_bad = ad.resolve_path(&t2, &[EditStep::Key("a")]).unwrap();
            assert!(
                ad.replace_raw(
                    &mut t2,
                    crate::model::cst::tree::ChildId::node(target_bad).unwrap(),
                    bad,
                )
                .is_err(),
                "V1_1 must reject invalid raw payload {bad:?}"
            );
        }
        let ad_v10 = TomlCstAdapter::new(TomlSpec::V1_0);
        let mut t_v10 = parse_toml_cst_with_spec(
            SourceBuf::from_utf8(b"a = 1\n".to_vec()).unwrap(),
            TomlSpec::V1_0,
        )
        .unwrap();
        let target_v10 = ad_v10.resolve_path(&t_v10, &[EditStep::Key("a")]).unwrap();
        assert!(
            ad_v10
                .replace_raw(
                    &mut t_v10,
                    crate::model::cst::tree::ChildId::node(target_v10).unwrap(),
                    "{ \n x = 1 \n }",
                )
                .is_err(),
            "V1_0 must reject multiline inline table raw payload"
        );

        // 3. Unbounded dotted-key scan enforces max_depth eagerly.
        let tight = TomlParseOptions {
            spec: TomlSpec::V1_1,
            limits: TomlLimits {
                max_depth: 2,
                max_nodes: 0,
            },
        };
        assert!(parse_toml_tape_with_options(b"a.b = 1\n", &tight).is_ok());
        assert!(parse_toml_tape_with_options(b"a.b.c = 1\n", &tight).is_err());

        // 4. Section header inline comments preserved on projection and rewrite.
        for sec_src in [
            b"[sec] # header note\nk = 1\n".as_slice(),
            b"[[aot]] # header note\nk = 1\n".as_slice(),
        ] {
            let stree = parse_toml_cst(SourceBuf::from_utf8(sec_src.to_vec()).unwrap()).unwrap();
            let (stape, sfacts, _) = project_toml_tape(&stree).unwrap();
            let mut sout = Vec::new();
            write_toml(&stape, sfacts.as_ref(), WriteOptions::default(), &mut sout).unwrap();
            let sstr = core::str::from_utf8(&sout).unwrap();
            assert!(
                sstr.contains("# header note"),
                "missing header comment for {:?}:\n{sstr}",
                core::str::from_utf8(sec_src)
            );
        }

        // 5. No-op AOT self-rename allowed.
        let mut aot_tree = parse_toml_cst(
            SourceBuf::from_utf8(b"[[items]]\nx = 1\n[[items]]\nx = 2\n".to_vec()).unwrap(),
        )
        .unwrap();
        let first_aot = ad
            .resolve_path(&aot_tree, &[EditStep::Key("items"), EditStep::Index(0)])
            .unwrap();
        assert!(
            ad.rename(
                &mut aot_tree,
                crate::model::cst::tree::ChildId::node(first_aot).unwrap(),
                "items"
            )
            .is_ok()
        );
    }

    #[test]
    fn toml_explicit_seed_entry_points() {
        use alloc::string::String;
        use core::fmt::Write;

        let opts = TomlParseOptions::default();
        // Cross the 16-key `INDEXED_AFTER` hash threshold (24 keys + dotted table lookup hit).
        let mut wide = String::new();
        for i in 0..24 {
            writeln!(wide, "k{i:02} = {i}").unwrap();
        }
        wide.push_str("sub.x = 1\nsub.y = 2\n");
        let src = wide.as_bytes();

        let tape_a = parse_toml_tape_with_options_and_seed(src, &opts, 0x1234_5678_9ABC_DEF0)
            .expect("seeded tape parse A");
        let tape_b = parse_toml_tape_with_options_and_seed(src, &opts, 0x0FED_CBA9_8765_4321)
            .expect("seeded tape parse B");
        assert_eq!(tape_a.container_len(0), Some(25));
        assert_eq!(tape_a.nodes().len(), tape_b.nodes().len());
        validate_with_options_and_seed(src, &opts, 0x1234_5678_9ABC_DEF0)
            .expect("seeded validate A");
        validate_with_options_and_seed(src, &opts, 0x0FED_CBA9_8765_4321)
            .expect("seeded validate B");

        let mut dup_early = wide.clone();
        dup_early.push_str("k05 = 999\n");
        let mut dup_late = wide;
        dup_late.push_str("k20 = 999\n");
        for dup in [dup_early.as_bytes(), dup_late.as_bytes()] {
            assert!(parse_toml_tape_with_options_and_seed(dup, &opts, 7).is_err());
            assert!(validate_with_options_and_seed(dup, &opts, 7).is_err());
        }
    }

    #[cfg(feature = "cst")]
    #[test]
    fn toml_cst_reseed_index_projects_wide_table() {
        use crate::host::SplitMix64;
        use alloc::string::String;
        use core::fmt::Write;

        let mut wide = String::new();
        for i in 0..24 {
            writeln!(wide, "k{i:02} = {i}").unwrap();
        }
        wide.push_str("sub.x = 1\nsub.y = 2\n");
        let src = wide.as_bytes();

        let mut tree = parse_toml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap())
            .expect("wide TOML CST parse");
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

        let direct =
            parse_toml_tape_with_options_and_seed(src, &TomlParseOptions::default(), seed_a)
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
        let hash_for = |bytes: &[u8]| -> u64 {
            const K: u64 = 0x517c_c1b7_2722_0a95;
            let mut h: u64 = 0xcbf2_9ce4_8422_2325 ^ seed ^ (bytes.len() as u64);
            let (chunks, rem) = bytes.as_chunks::<8>();
            for c in chunks {
                h = (h.rotate_left(5) ^ u64::from_le_bytes(*c)).wrapping_mul(K);
            }
            for &b in rem {
                h = (h.rotate_left(5) ^ u64::from(b)).wrapping_mul(K);
            }
            h ^= h >> 33;
            h = h.wrapping_mul(0xff51_afd7_ed55_8ccd);
            let kh = h ^ (h >> 33);
            (kh ^ (kh >> 32)).wrapping_mul(0x9e37_79b9_7f4a_7c15)
        };

        let mut keys: Vec<String> = Vec::new();
        let mut target: Option<usize> = None;
        let mut n = 0usize;
        while keys.len() < 80 {
            let k = format!("k{n}");
            let b = (hash_for(k.as_bytes()) as usize) & 255;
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
        let tape = parse_toml_tape_with_options_and_seed(doc.as_bytes(), &opts, seed)
            .expect("colliding TOML keys must succeed via BTreeMap fallback");
        assert_eq!(tape.container_len(0), Some(80));
        validate_with_options_and_seed(doc.as_bytes(), &opts, seed)
            .expect("validate with colliding TOML keys must succeed");

        let mut dup = doc;
        dup.push_str(&format!("{} = 999\n", keys[79]));
        assert!(
            parse_toml_tape_with_options_and_seed(dup.as_bytes(), &opts, seed).is_err(),
            "duplicate key after BTreeMap fallback must be rejected"
        );
        assert!(validate_with_options_and_seed(dup.as_bytes(), &opts, seed).is_err());
    }
}
