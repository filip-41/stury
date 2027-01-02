#![no_main]

use libfuzzer_sys::fuzz_target;
use stury::formats::dotenv::{
    self, DotenvCstAdapter, DotenvOptions, DotenvWriter, parse_dotenv_cst, project_dotenv_tape,
};
use stury::formats::hcl::{
    self, HclAlignmentPolicy, HclCstAdapter, HclLimits, parse_hcl_cst, project_hcl_tape, write_hcl,
};
use stury::formats::ini::{
    self, IniCstAdapter, IniOptions, IniWriter, parse_ini_cst, project_ini_tape,
};
use stury::formats::lua::{
    self, LuaCstAdapter, LuaOptions, LuaWriter, parse_lua_cst, project_lua_tape,
};
use stury::formats::properties::{
    self, PropertiesCstAdapter, PropertiesOptions, PropertiesWriter, parse_properties_cst,
    project_properties_tape,
};
use stury::formats::toml::{
    self, TomlCstAdapter, TomlLimits, TomlWriter, parse_toml_cst, project_toml_tape,
};
use stury::model::cst::driver::CstEditDriver;
use stury::model::cst::{ChildId, SourceBuf};
use stury::model::format::Duplicates;
use stury::model::write::WriteOptions;
use stury::model::{NodeKind, TreeTape};
use stury::ops::edit::{EditStep, FactEdit, FactSelector, InsertSpec, Position};
use stury_fuzz::{
    collect_cst_nodes, comment_policy_for_bit, decode_tape_key, make_value_spec,
    write_and_finish_tree,
};

const MAX_FUZZ_INPUT: usize = 16_384;
const MAX_CONFIG_DEPTH: usize = 48;
const MAX_CONFIG_NODES: usize = 2_048;

fn duplicates_for_byte(b: u8) -> Duplicates {
    [
        Duplicates::Last,
        Duplicates::First,
        Duplicates::All,
        Duplicates::Refuse,
    ][usize::from(b % 4)]
}

fn position_for_byte(b: u8) -> Position {
    [Position::First, Position::Last, Position::At(0)][usize::from(b % 3)]
}

fn first_object_key(tape: &TreeTape<'_>) -> Option<String> {
    let root = *tape.nodes().first()?;
    if root.kind() != Some(NodeKind::Object) || tape.container_len(0)? == 0 {
        return None;
    }
    decode_tape_key(tape, *tape.nodes().get(1)?, &mut Vec::new())
}

macro_rules! fuzz_path_config {
    ($label:expr, $input:expr, $b1:expr, $added_key:expr, $validate:expr, $parse:expr, $project:expr, $write:expr, $adapter:expr, |$tree:ident, $ad:ident, $path:ident, $val:ident| $on_key:expr) => {{
        let input: Vec<u8> = $input;
        let _ = ($validate)(&input);
        let Ok(src) = SourceBuf::from_utf8(input.clone()) else {
            return;
        };
        let Ok(mut $tree) = ($parse)(src) else { return };
        assert_eq!(
            $tree.render(),
            input,
            "{} lossless CST render() != input",
            $label
        );
        let key = if let Ok((tape, facts, _)) = ($project)(&$tree) {
            let mut out = Vec::new();
            let _ = ($write)(&tape, facts.as_ref(), &mut out);
            first_object_key(&tape)
        } else {
            None
        };
        let $ad = $adapter;
        let $val = make_value_spec($b1, false);
        if let Some(ref k) = key {
            let path = [EditStep::Key(k.as_str())];
            if let Ok(nid) = $ad.resolve_path(&mut $tree, &path)
                && let Ok($path) = ChildId::node(nid)
            {
                $on_key;
            }
        } else if let Some(root) = $ad.root_value_node(&$tree)
            && let Ok(root_cid) = ChildId::node(root)
        {
            let _ = $ad.insert(
                &mut $tree,
                root_cid,
                position_for_byte($b1),
                InsertSpec::Member {
                    key: String::from($added_key),
                    value: $val,
                },
            );
        }
        let rendered = $tree.render();
        let _ = ($validate)(&rendered);
    }};
}

macro_rules! fuzz_node_config {
    ($label:expr, $input:expr, $opts:expr, $wopts:expr, $b1:expr, $validate:path, $parse:path, $project:path, $writer:ty, $adapter:ty, |$iv:ident| $insert:expr, $rename:expr, $fact:expr, |$ad:ident, $tree:ident, $cid:ident| $extra:expr) => {{
        let (input, opts): (Vec<u8>, _) = ($input, $opts);
        let _ = $validate(&input, opts);
        let Ok(src) = SourceBuf::from_utf8(input.clone()) else {
            return;
        };
        let Ok(mut $tree) = $parse(src, opts) else {
            return;
        };
        assert_eq!(
            $tree.render(),
            input,
            "{} lossless CST render() != input",
            $label
        );
        if let Ok((tape, facts, _)) = $project(&$tree, opts)
            && let Ok(mut w) = <$writer>::new($wopts)
        {
            let _ = write_and_finish_tree(&mut w, &tape, facts.as_ref());
        }
        let $ad = <$adapter>::new(opts);
        let nodes = collect_cst_nodes(&$tree, 32);
        if let Some(&nid) = nodes.get(usize::from($b1) % nodes.len())
            && let Ok($cid) = ChildId::node(nid)
        {
            let $iv = make_value_spec($b1, false);
            match $b1 % 6 {
                0 => {
                    let _ = $ad.set(&mut $tree, $cid, $iv);
                }
                1 => {
                    let _ = $ad.insert(&mut $tree, $cid, position_for_byte($b1), $insert);
                }
                2 => {
                    let _ = $ad.delete(&mut $tree, $cid, comment_policy_for_bit(($b1 & 1) != 0));
                }
                3 => {
                    let _ = $ad.rename(&mut $tree, $cid, $rename);
                }
                4 => {
                    let _ = $ad.set_fact(&mut $tree, $cid, $fact);
                }
                _ => {
                    let _ = $extra;
                }
            }
        }
        let rendered = $tree.render();
        let _ = $validate(&rendered, opts);
    }};
}

fuzz_target!(|data: &[u8]| {
    if data.len() < 3 || data.len() > MAX_FUZZ_INPUT {
        return;
    }

    let (b0, b1, payload) = (data[0], data[1], &data[2..]);
    let dups = duplicates_for_byte(b0 >> 3);
    let mut write_opts = WriteOptions::default();
    write_opts.indent = (b0 >> 5) & 3;
    write_opts.compact = (b0 & 0x80) != 0;
    write_opts.sort_keys = (b1 & 64) != 0;
    write_opts.ascii = (b1 & 128) != 0;

    // Exercise raw UTF-8 (or lossy UTF-8 fallback so every fuzz input reaches the parser & CST).
    let utf8_bytes = if core::str::from_utf8(payload).is_ok() {
        payload.to_vec()
    } else {
        let _ = toml::validate(payload, &stury::formats::toml::TomlParseOptions::default());
        let _ = hcl::validate(payload);
        let _ = ini::validate_with_options(payload, IniOptions::default());
        let _ = dotenv::validate_with_options(payload, DotenvOptions::default());
        let _ = properties::validate_with_options(payload, PropertiesOptions::default());
        let _ = lua::validate_with_options(payload, LuaOptions::default());
        String::from_utf8_lossy(payload).into_owned().into_bytes()
    };

    match b0 % 8 {
        0 | 1 => {
            let limits = TomlLimits {
                max_depth: MAX_CONFIG_DEPTH,
                max_nodes: MAX_CONFIG_NODES,
            };
            fuzz_path_config!(
                "TOML",
                utf8_bytes,
                b1,
                "added_key",
                |b| toml::validate(b, &stury::formats::toml::TomlParseOptions::default()),
                |s| parse_toml_cst(
                    s,
                    &stury::formats::toml::TomlParseOptions { limits, seed: None }
                ),
                project_toml_tape,
                |t, f, o: &mut Vec<u8>| {
                    use stury::model::write::FormatWriter;
                    let mut w = TomlWriter::new(write_opts)?;
                    w.write_tree(t, f, &mut *o)?;
                    w.finish(o)
                },
                TomlCstAdapter::new(),
                |tree, ad, cid, val| match b1 % 5 {
                    0 => {
                        let _ = ad.set(&mut tree, cid, val);
                    }
                    1 => {
                        let _ = ad.delete(&mut tree, cid, comment_policy_for_bit((b1 & 1) != 0));
                    }
                    2 => {
                        let _ = ad.rename(&mut tree, cid, "renamed_key");
                    }
                    3 => {
                        if let Some(root) = ad.root_value_node(&tree)
                            && let Ok(rc) = ChildId::node(root)
                        {
                            let _ = ad.insert(
                                &mut tree,
                                rc,
                                Position::Last,
                                InsertSpec::Member {
                                    key: String::from("appended_key"),
                                    value: val,
                                },
                            );
                        }
                    }
                    _ => {
                        if let Some(root) = ad.root_value_node(&tree)
                            && let Ok(rc) = ChildId::node(root)
                        {
                            let _ = ad.insert(
                                &mut tree,
                                rc,
                                position_for_byte(b1),
                                InsertSpec::Member {
                                    key: String::from("added_key"),
                                    value: val,
                                },
                            );
                        }
                    }
                }
            );
        }
        2 => {
            let limits = HclLimits {
                max_depth: MAX_CONFIG_DEPTH,
                max_nodes: MAX_CONFIG_NODES,
            };
            let policy = if (b1 & 32) == 0 {
                HclAlignmentPolicy::MinimalDiff
            } else {
                HclAlignmentPolicy::CanonicalGroupFmt
            };
            fuzz_path_config!(
                "HCL2",
                utf8_bytes,
                b1,
                "added_attr",
                hcl::validate,
                |s| parse_hcl_cst(s, limits),
                project_hcl_tape,
                |t, f, o| write_hcl(t, f, write_opts, o),
                HclCstAdapter::new(policy),
                |tree, ad, cid, val| match b1 % 6 {
                    0 => {
                        let _ = ad.set(&mut tree, cid, val);
                    }
                    1 => {
                        let _ = ad.delete(&mut tree, cid, comment_policy_for_bit((b1 & 1) != 0));
                    }
                    2 => {
                        let _ = ad.rename(&mut tree, cid, "renamed_attr");
                    }
                    3 => {
                        let _ = ad.set_fact(
                            &mut tree,
                            cid,
                            FactEdit::HeadComment(String::from("fuzz comment")),
                        );
                    }
                    4 => {
                        let _ = ad.delete_fact(&mut tree, cid, FactSelector::HeadComment);
                    }
                    _ => {
                        if let Some(root) = ad.root_value_node(&tree)
                            && let Ok(rc) = ChildId::node(root)
                        {
                            let _ = ad.insert(
                                &mut tree,
                                rc,
                                position_for_byte(b1),
                                InsertSpec::Member {
                                    key: String::from("added_attr"),
                                    value: val,
                                },
                            );
                        }
                    }
                }
            );
        }
        3 => fuzz_node_config!(
            "INI",
            utf8_bytes,
            IniOptions {
                duplicates: dups,
                max_nodes: MAX_CONFIG_NODES
            },
            write_opts,
            b1,
            ini::validate_with_options,
            parse_ini_cst,
            project_ini_tape,
            IniWriter,
            IniCstAdapter,
            |v| InsertSpec::Member {
                key: String::from("new_key"),
                value: v
            },
            "renamed",
            FactEdit::HeadComment(String::from("ini comment")),
            |ad, tree, cid| ad.replace_raw(&mut tree, cid, "raw_val")
        ),
        4 | 5 => {
            let expand = (b0 % 8) == 5;
            fuzz_node_config!(
                format!("Dotenv (expand={expand})"),
                utf8_bytes,
                DotenvOptions {
                    duplicates: dups,
                    expand,
                    max_nodes: MAX_CONFIG_NODES
                },
                write_opts,
                b1,
                dotenv::validate_with_options,
                parse_dotenv_cst,
                project_dotenv_tape,
                DotenvWriter,
                DotenvCstAdapter,
                |v| InsertSpec::Member {
                    key: String::from("NEW_VAR"),
                    value: v
                },
                "RENAMED_VAR",
                FactEdit::InlineComment(String::from("env note")),
                |ad, tree, cid| ad.delete_fact(&mut tree, cid, FactSelector::HeadComment)
            );
        }
        6 => fuzz_node_config!(
            "Java .properties",
            utf8_bytes,
            PropertiesOptions {
                duplicates: dups,
                max_nodes: MAX_CONFIG_NODES
            },
            write_opts,
            b1,
            properties::validate_with_options,
            parse_properties_cst,
            project_properties_tape,
            PropertiesWriter,
            PropertiesCstAdapter,
            |v| InsertSpec::Member {
                key: String::from("prop.new"),
                value: v
            },
            "prop.renamed",
            FactEdit::HeadComment(String::from("prop comment")),
            |ad, tree, cid| ad.replace_raw(&mut tree, cid, "escaped\\=val")
        ),
        _ => fuzz_node_config!(
            "Lua",
            utf8_bytes,
            LuaOptions {
                duplicates: dups,
                max_depth: MAX_CONFIG_DEPTH,
                max_nodes: MAX_CONFIG_NODES
            },
            write_opts,
            b1,
            lua::validate_with_options,
            parse_lua_cst,
            project_lua_tape,
            LuaWriter,
            LuaCstAdapter,
            |v| if (b1 & 16) == 0 {
                InsertSpec::Member {
                    key: String::from("lua_key"),
                    value: v,
                }
            } else {
                InsertSpec::Item(v)
            },
            "lua_renamed",
            FactEdit::HeadComment(String::from("lua comment")),
            |ad, tree, cid| ad.replace_raw(&mut tree, cid, "123")
        ),
    }
});
