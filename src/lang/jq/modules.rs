//! Explicit capability-driven jq module linker (`ModuleLoader`, search path resolution, path
//! validation, cycle detection, `import`/`include`, data imports, and `modulemeta`).

use alloc::collections::BTreeSet;
use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::lang::ModuleLoader;

use super::ast::*;
use super::parse::{const_expr_to_json, parse_program, write_json_escaped};
use super::{JqCompileOptions, JqError, JqErrorKind};

/// Maximum transitive module import nesting depth.
const MAX_MODULE_IMPORT_DEPTH: usize = 64;

/// Linked module function definition with optional namespace prefix (`alias::name` or `name`).
#[derive(Debug, Clone)]
pub(crate) struct LinkedDef {
    pub qualified_name: String,
    pub decl: DefDecl,
    /// Source text & file name for `$__loc__` and diagnostics inside this module.
    pub file: String,
    pub src: String,
    /// Namespace prefix of the module defining this function (for unqualified internal calls).
    pub own_ns: Option<String>,
    /// Aliases imported inside this module (`local_alias -> resolved_ns`).
    pub visible_aliases: Vec<(String, String)>,
}

/// Linked module JSON or raw data import (`import "data" as $d;`).
#[derive(Debug, Clone)]
pub(crate) struct LinkedData {
    pub var_names: Vec<String>,
    pub raw_text: bool,
    pub content: String,
}

/// Output of linking all transitive `import` / `include` directives of a jq program.
#[derive(Debug, Clone, Default)]
pub(crate) struct LinkedModules {
    pub imports: Vec<String>,
    pub defs: Vec<LinkedDef>,
    pub data: Vec<LinkedData>,
    pub module_meta: Vec<(String, String)>,
}

#[inline]
fn mod_err(src: &str, file: &str, off: usize, msg: impl Into<String>) -> JqError {
    JqError::at(src, file, off, JqErrorKind::Module, msg)
}

#[inline]
fn strip_dot_slash(mut s: &str) -> &str {
    while let Some(rest) = s.strip_prefix("./") {
        s = rest;
    }
    s
}

const MAX_TOTAL_MODULE_LOADS: usize = 512;

struct Linker<'a> {
    opts: &'a JqCompileOptions<'a>,
    max_depth: usize,
    active_stack: BTreeSet<String>,
    ns_counter: u32,
    total_loads: usize,
    out: LinkedModules,
}

pub(crate) fn link_modules(
    root: &ParsedProgram,
    root_src: &str,
    root_file: &str,
    opts: &JqCompileOptions<'_>,
    max_depth: usize,
) -> Result<LinkedModules, JqError> {
    if root.imports.is_empty() {
        return Ok(LinkedModules::default());
    }
    let norm_root_file = normalize_host_path(root_file);
    let mut linker = Linker {
        opts,
        max_depth,
        active_stack: BTreeSet::new(),
        ns_counter: 0,
        total_loads: 0,
        out: LinkedModules::default(),
    };
    let _ = linker.link_list(
        &root.imports,
        root_src,
        root_file,
        parent_dir(&norm_root_file),
        None,
        0,
    )?;
    Ok(linker.out)
}

impl<'a> Linker<'a> {
    fn link_list(
        &mut self,
        imports: &[ImportDecl],
        src: &str,
        file: &str,
        cur_dir: &str,
        enclosing_ns: Option<&str>,
        depth: usize,
    ) -> Result<Vec<(String, String)>, JqError> {
        let mut local_aliases = Vec::new();
        for imp in imports {
            if depth >= MAX_MODULE_IMPORT_DEPTH {
                return Err(JqError::at(
                    src,
                    file,
                    imp.offset,
                    JqErrorKind::Depth,
                    "module import recursion depth limit exceeded",
                ));
            }
            self.total_loads += 1;
            if self.total_loads > MAX_TOTAL_MODULE_LOADS {
                return Err(JqError::at(
                    src,
                    file,
                    imp.offset,
                    JqErrorKind::Depth,
                    "module import load budget exceeded",
                ));
            }
            validate_module_path(&imp.path, src, file, imp.offset)?;
            let (opt_search, optional, raw) = extract_import_meta(imp.meta.as_ref());
            let search_dirs = build_search_dirs(
                cur_dir,
                opt_search.as_deref(),
                self.opts.search_paths,
                src,
                file,
                imp.offset,
            )?;
            let ext = if imp.is_data { "json" } else { "jq" };
            let Some((resolved_path, content)) =
                find_module_file(&imp.path, ext, &search_dirs, self.opts.loader)
            else {
                if optional {
                    continue;
                }
                return Err(mod_err(
                    src,
                    file,
                    imp.offset,
                    format!("module not found: {}", imp.path),
                ));
            };

            let canon_path = normalize_path(&resolved_path);
            self.out.imports.push(resolved_path.clone());

            if imp.is_data {
                let alias = imp.alias.as_deref().unwrap_or("");
                let var_names = match enclosing_ns {
                    Some(ns) => vec![format!("{ns}::{alias}"), format!("{ns}::{alias}::{alias}")],
                    None => vec![String::from(alias), format!("{alias}::{alias}")],
                };
                self.out.data.push(LinkedData {
                    var_names,
                    raw_text: raw,
                    content,
                });
                continue;
            }

            if !self.active_stack.insert(canon_path.clone()) {
                return Err(mod_err(
                    src,
                    file,
                    imp.offset,
                    format!("circular import of {resolved_path}"),
                ));
            }

            let parsed = parse_program(&content, &resolved_path, self.max_depth)?;
            if !parsed.is_library_only {
                self.active_stack.remove(&canon_path);
                return Err(mod_err(
                    &content,
                    &resolved_path,
                    0,
                    "library should only have function definitions, not a main expression",
                ));
            }
            if let Some(meta_json) = &parsed.module_meta_json {
                self.out
                    .module_meta
                    .push((imp.path.clone(), meta_json.clone()));
            }

            let mod_ns = if let Some(alias) = &imp.alias {
                let ns = if enclosing_ns.is_none() {
                    alias.clone()
                } else {
                    self.ns_counter += 1;
                    format!("__mod{}_{alias}", self.ns_counter)
                };
                local_aliases.push((alias.clone(), ns.clone()));
                Some(ns)
            } else {
                enclosing_ns.map(String::from)
            };

            let child_aliases = self.link_list(
                &parsed.imports,
                &content,
                &resolved_path,
                parent_dir(&canon_path),
                mod_ns.as_deref(),
                depth + 1,
            )?;
            self.active_stack.remove(&canon_path);

            for decl in parsed.body.split_top_defs().0 {
                let qualified_name = match &mod_ns {
                    Some(ns) => format!("{ns}::{}", decl.name),
                    None => decl.name.clone(),
                };
                self.out.defs.push(LinkedDef {
                    qualified_name,
                    decl: decl.clone(),
                    file: resolved_path.clone(),
                    src: content.clone(),
                    own_ns: mod_ns.clone(),
                    visible_aliases: child_aliases.clone(),
                });
            }
        }
        Ok(local_aliases)
    }
}

fn validate_module_path(path: &str, src: &str, file: &str, off: usize) -> Result<(), JqError> {
    crate::lang::validate_module_rel_path(path).map_err(|msg| mod_err(src, file, off, msg))?;
    let mut prev: Option<&str> = None;
    for part in path.split('/') {
        if !part.is_empty() && part != "." && prev == Some(part) {
            return Err(mod_err(
                src,
                file,
                off,
                format!("module names must not have equal consecutive components: {path}"),
            ));
        }
        prev = Some(part);
    }
    Ok(())
}

fn extract_import_meta(meta: Option<&Expr>) -> (Option<String>, bool, bool) {
    let (mut search, mut optional, mut raw) = (None, false, false);
    if let Some(Expr {
        kind: ExprKind::Object(entries),
        ..
    }) = meta
    {
        for ent in entries {
            match (ent.key.as_static_str(), ent.value.as_ref().map(|e| &e.kind)) {
                (Some("search"), Some(ExprKind::Str(s))) => search = Some(s.clone()),
                (Some("optional"), Some(ExprKind::Bool(b))) => optional = *b,
                (Some("raw"), Some(ExprKind::Bool(b))) => raw = *b,
                _ => {}
            }
        }
    }
    (search, optional, raw)
}

fn normalize_host_path(path: &str) -> String {
    if path.contains('\\') {
        normalize_path(&path.replace('\\', "/"))
    } else {
        normalize_path(path)
    }
}

fn has_drive_prefix(path: &str) -> bool {
    let b = path.as_bytes();
    b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':'
}

fn parent_dir(path: &str) -> &str {
    if path.starts_with('<') {
        return "";
    }
    path.rfind('/').map_or("", |idx| &path[..idx])
}

fn join_path(base: &str, rel: &str) -> String {
    let rel_clean = strip_dot_slash(rel);
    if base.is_empty() {
        String::from(rel_clean)
    } else if rel_clean.is_empty() {
        String::from(base)
    } else {
        format!(
            "{}/{}",
            base.trim_end_matches('/'),
            rel_clean.trim_start_matches('/')
        )
    }
}

fn normalize_path(path: &str) -> String {
    let (prefix, rest) = if let Some(r) = path.strip_prefix('/') {
        ("/", r)
    } else if has_drive_prefix(path) {
        (
            &path[..2],
            path[2..].strip_prefix('/').unwrap_or(&path[2..]),
        )
    } else {
        ("", path)
    };
    let mut parts: Vec<&str> = Vec::new();
    for seg in rest.split('/') {
        match seg {
            "" | "." => {}
            ".." if parts.last().is_some_and(|&p| p != "..") => {
                parts.pop();
            }
            ".." if prefix.is_empty() => parts.push(".."),
            ".." => {}
            s => parts.push(s),
        }
    }
    let joined = parts.join("/");
    if prefix == "/" {
        format!("/{joined}")
    } else if !prefix.is_empty() {
        format!("{prefix}/{joined}")
    } else {
        joined
    }
}

fn is_within_root(cand: &str, root: &str) -> bool {
    if root.is_empty() {
        !cand.starts_with(['/', '~'])
            && !has_drive_prefix(cand)
            && cand != ".."
            && !cand.starts_with("../")
    } else if root == "/" {
        cand.starts_with('/')
    } else {
        let r = root.trim_end_matches('/');
        cand == r
            || cand
                .strip_prefix(r)
                .is_some_and(|tail| tail.starts_with('/'))
    }
}

fn build_search_dirs(
    cur_dir: &str,
    opt_search: Option<&str>,
    base_paths: &[&str],
    src: &str,
    file: &str,
    off: usize,
) -> Result<Vec<String>, JqError> {
    let norm_cur = normalize_host_path(cur_dir);
    let norm_roots: Vec<String> = if !base_paths.is_empty() {
        base_paths.iter().map(|&p| normalize_host_path(p)).collect()
    } else {
        vec![norm_cur.clone()]
    };
    let mut dirs = Vec::new();
    if let Some(s) = opt_search {
        let s_stripped = strip_dot_slash(s);
        if s.contains(['\\', '\0'])
            || s_stripped.starts_with(['/', '~'])
            || s_stripped.as_bytes().get(1) == Some(&b':')
        {
            return Err(mod_err(
                src,
                file,
                off,
                format!("module search path must be a relative path ({s})"),
            ));
        }
        let check_roots: Vec<String> = if (s == "." || s.starts_with("./")) && !norm_cur.is_empty()
        {
            vec![normalize_path(&join_path(&norm_cur, s))]
        } else {
            norm_roots
                .iter()
                .map(|r| normalize_path(&join_path(r, s)))
                .collect()
        };
        for cand in check_roots {
            if !norm_roots.iter().any(|r| is_within_root(&cand, r)) {
                return Err(mod_err(
                    src,
                    file,
                    off,
                    format!("module search path escapes search root ({s})"),
                ));
            }
            dirs.push(cand);
        }
    }
    dirs.extend(norm_roots);
    if dirs.is_empty() && !norm_cur.is_empty() {
        dirs.push(norm_cur);
    }
    Ok(dirs)
}

fn push_json_obj_inner(json: &str, out: &mut Vec<String>) {
    if let Some(inner) = json
        .trim()
        .strip_prefix('{')
        .and_then(|s| s.strip_suffix('}'))
    {
        let t = inner.trim();
        if !t.is_empty() {
            out.push(String::from(t));
        }
    }
}

fn json_kv_str(key: &str, val: &str) -> String {
    let mut s = format!("\"{key}\":");
    write_json_escaped(val, &mut s);
    s
}

/// Inspects a module by name using `opts` and returns its jq `modulemeta` JSON string
/// (`{...module_header, "deps": [...], "defs": [...]}`).
#[doc(hidden)]
pub fn inspect_module_meta(mod_name: &str, opts: &JqCompileOptions<'_>) -> Result<String, JqError> {
    validate_module_path(mod_name, mod_name, "<modulemeta>", 0)?;
    let search_dirs: Vec<String> = opts
        .search_paths
        .iter()
        .map(|&s| normalize_host_path(s))
        .collect();
    let Some((resolved_path, content)) =
        find_module_file(mod_name, "jq", &search_dirs, opts.loader)
    else {
        return Err(mod_err(
            mod_name,
            "<modulemeta>",
            0,
            format!("module not found: {mod_name}"),
        ));
    };
    let parsed = parse_program(&content, &resolved_path, opts.max_depth.max(8))?;
    let mut parts: Vec<String> = Vec::new();
    if let Some(meta_json) = &parsed.module_meta_json {
        push_json_obj_inner(meta_json, &mut parts);
    }
    let deps: Vec<String> = parsed
        .imports
        .iter()
        .map(|imp| {
            let mut dp = Vec::new();
            if let Some(me) = &imp.meta
                && let Ok(mj) = const_expr_to_json(me, &content, &resolved_path, imp.offset)
            {
                push_json_obj_inner(&mj, &mut dp);
            }
            if let Some(alias) = &imp.alias {
                dp.push(json_kv_str("as", alias));
            }
            dp.push(format!("\"is_data\":{}", imp.is_data));
            dp.push(json_kv_str("relpath", &imp.path));
            format!("{{{}}}", dp.join(","))
        })
        .collect();
    parts.push(format!("\"deps\":[{}]", deps.join(",")));
    let defs: Vec<String> = parsed
        .body
        .split_top_defs()
        .0
        .iter()
        .map(|d| {
            let mut s = String::new();
            write_json_escaped(&format!("{}/{}", d.name, d.params.len()), &mut s);
            s
        })
        .collect();
    parts.push(format!("\"defs\":[{}]", defs.join(",")));

    Ok(format!("{{{}}}", parts.join(",")))
}

fn find_module_file(
    mod_path: &str,
    ext: &str,
    search_dirs: &[String],
    loader: Option<&dyn ModuleLoader>,
) -> Option<(String, String)> {
    let loader = loader?;
    let base_name = mod_path.rsplit('/').next().unwrap_or(mod_path);
    let rels = [
        format!("{mod_path}.{ext}"),
        format!("{mod_path}/{base_name}.{ext}"),
    ];
    for dir in search_dirs {
        for rel in &rels {
            let cand = normalize_path(&join_path(dir, rel));
            if is_within_root(&cand, dir)
                && let Some(c) = loader.load(&cand)
            {
                return Some((cand, c));
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lang::jq::compile_jq_with_options;

    struct SingleLoader(&'static str, &'static str);
    impl ModuleLoader for SingleLoader {
        fn load(&self, path: &str) -> Option<String> {
            (path == self.0).then(|| String::from(self.1))
        }
    }

    #[test]
    fn windows_host_paths_normalize_while_import_backslashes_rejected() {
        let loader = SingleLoader("C:/Users/dev/mods/foo.jq", "def answer: 42;");
        let opts = JqCompileOptions {
            search_paths: &[r"C:\Users\dev\mods"],
            loader: Some(&loader),
            file_name: r"C:\Users\dev\app\main.jq",
            ..JqCompileOptions::default()
        };
        assert!(compile_jq_with_options(r#"import "foo" as f; f::answer"#, &opts).is_ok());
        assert!(compile_jq_with_options(r#"import "sub\\foo" as f; f::answer"#, &opts).is_err());
        assert_eq!(normalize_host_path(r"C:\a\b\..\c"), "C:/a/c");
        assert_eq!(normalize_host_path(r"C:\..\x"), "C:/x");
        assert!(is_within_root("C:/Users/dev/mods/sub", "C:/Users/dev/mods"));
        assert!(!is_within_root("C:/Users/other", "C:/Users/dev/mods"));
    }

    #[test]
    fn module_path_rejects_drive_prefix_tilde_and_nul() {
        for bad in [
            "C:/Windows/win.ini",
            "C:foo",
            "~/secret",
            "a\0b",
            ".//etc/passwd",
            "././/etc/passwd",
            "././C:/Windows/win.ini",
            "./C:foo",
            "./~/secret",
            "a//b",
            "a/",
            ".",
            "./",
        ] {
            assert!(
                validate_module_path(bad, bad, "<test>", 0).is_err(),
                "validate_module_path should reject {bad:?}"
            );
            assert!(
                crate::lang::validate_module_rel_path(bad).is_err(),
                "validate_module_rel_path should reject {bad:?}"
            );
        }
        assert!(validate_module_path("./foo/bar", "./foo/bar", "<test>", 0).is_ok());
        let loader = SingleLoader("/etc/passwd.jq", "def pwn: 1;");
        let opts = JqCompileOptions {
            search_paths: &[""],
            loader: Some(&loader),
            ..JqCompileOptions::default()
        };
        for src in [
            r#"import "C:/Windows/win.ini" as w; w::pwn"#,
            r#"import "C:foo" as w; w::pwn"#,
            r#"import "~/secret" as w; w::pwn"#,
            r#"import ".//etc/passwd" as w; w::pwn"#,
            r#"import "./C:/Windows/win.ini" as w; w::pwn"#,
            r#"import "./~/secret" as w; w::pwn"#,
            r#"import "foo" as w {search: "./~/secret"}; w::pwn"#,
            r#"import "foo" as w {search: ".//etc"}; w::pwn"#,
            "import \"a\\u0000b\" as w; w::pwn",
        ] {
            assert!(
                compile_jq_with_options(src, &opts).is_err(),
                "compile_jq_with_options should reject {src}"
            );
        }
        assert!(inspect_module_meta(".//etc/passwd", &opts).is_err());
    }
}
