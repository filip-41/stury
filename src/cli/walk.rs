//! Deterministic recursive directory walk (`lstat`-only, never following directory symlinks),
//! UTF-8 char-aware gitignore-style globs (`*`, `?`, `**`, `[abc]`, `{a,b}`), hierarchical
//! `.gitignore` (inside git work trees only) / `.ignore` / `.sturyignore`, and bounded `--files-from`.

#![forbid(unsafe_code)]

use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};

use stury::host::StdRead;
use stury::model::format::FormatId;
use stury::model::glob::{class_end_bytes, match_path_glob};

use super::args::{CliOptions, Subcommand};
use super::cancel;
use super::config::ProjectConfig;
use super::db::is_dbsty_dir;
use super::diag::CliError as E;
use super::io::{detect_format_from_path, read_stream_bounded};

const MAX_WALK_DEPTH: usize = 256;
const MAX_BRACE_EXPANSIONS: usize = 64;
const DEFAULT_FILES_FROM_MAX_BYTES: usize = 64 * 1024 * 1024;
const VCS_DIRS: &[&str] = &[".git", ".hg", ".svn", ".jj"];
const IGNORE_FILES: &[&str] = &[".gitignore", ".ignore", ".sturyignore"];

/// Parsed gitignore(5)-style glob pattern with optional brace expansion.
#[derive(Debug, Clone)]
pub(crate) struct CompiledGlob {
    pub(crate) raw: String,
    pub(crate) negated: bool,
    pub(crate) dir_only: bool,
    pub(crate) anchored: bool,
    patterns: Vec<String>,
}

impl CompiledGlob {
    pub(crate) fn parse(raw: &str) -> Result<Self, String> {
        if raw.is_empty() {
            return Err("glob pattern must not be empty".into());
        }
        if raw.as_bytes().contains(&0) {
            return Err("glob pattern must not contain NUL bytes".into());
        }
        let (s, negated) = match raw.strip_prefix('!') {
            Some(r) => (r, true),
            None if raw.starts_with("\\!") || raw.starts_with("\\#") => (&raw[1..], false),
            None => (raw, false),
        };
        let (s, dir_only) = s.strip_suffix('/').map_or((s, false), |r| (r, true));
        let (s, anchored) = s
            .strip_prefix('/')
            .map_or_else(|| (s, s.contains('/')), |r| (r, true));
        if s.is_empty() {
            return Err("glob pattern must not be empty".into());
        }
        validate_brackets(s)?;
        Ok(Self {
            raw: raw.to_owned(),
            negated,
            dir_only,
            anchored,
            patterns: expand_braces(s, MAX_BRACE_EXPANSIONS)?,
        })
    }

    pub(crate) fn matches(&self, rel: &str, is_dir: bool) -> bool {
        self.matches_with_case(rel, is_dir, false)
    }

    pub(crate) fn matches_with_case(&self, rel: &str, is_dir: bool, ic: bool) -> bool {
        if self.dir_only && !is_dir {
            return false;
        }
        let base = if self.anchored {
            rel
        } else {
            rel.rsplit('/').next().unwrap_or(rel)
        };
        self.patterns.iter().any(|p| {
            glob_match_path_ci(p, rel, ic) || (!self.anchored && glob_match_path_ci(p, base, ic))
        })
    }

    pub(crate) fn matches_dir_ancestor(&self, rel: &str) -> bool {
        rel.bytes()
            .enumerate()
            .any(|(i, b)| b == b'/' && self.matches(&rel[..i], true))
    }

    pub(crate) fn matches_file_or_ancestor(&self, rel: &str) -> bool {
        self.matches(rel, false) || (self.dir_only && self.matches_dir_ancestor(rel))
    }
}

fn validate_brackets(p: &str) -> Result<(), String> {
    let mut i = 0;
    while i < p.len() {
        let ch = p[i..].chars().next().unwrap();
        i += if ch == '\\' {
            1 + p[i + 1..].chars().next().map_or(0, char::len_utf8)
        } else if ch == '[' {
            class_end_bytes(&p[i..])
                .ok_or_else(|| format!("unclosed character class '[' in glob pattern '{p}'"))?
        } else {
            ch.len_utf8()
        };
    }
    Ok(())
}

fn expand_braces(pat: &str, limit: usize) -> Result<Vec<String>, String> {
    let (mut work, mut out) = (vec![pat.to_owned()], Vec::new());
    while let Some(cur) = work.pop() {
        let Some((open, close, alts)) = find_brace_group(&cur) else {
            out.push(cur);
            continue;
        };
        if work.len() + out.len() + alts.len() > limit {
            return Err(format!("glob brace expansion exceeds limit ({limit})"));
        }
        let (pre, suf) = (&cur[..open], &cur[close + 1..]);
        work.extend(alts.into_iter().rev().map(|a| format!("{pre}{a}{suf}")));
    }
    Ok(out)
}

fn find_brace_group(s: &str) -> Option<(usize, usize, Vec<String>)> {
    let esc = |i: usize| i + 1 + s[i + 1..].chars().next().map_or(1, char::len_utf8);
    let (b, mut i) = (s.as_bytes(), 0);
    while i < b.len() {
        if b[i] == b'\\' && i + 1 < b.len() {
            i = esc(i);
            continue;
        }
        if b[i] == b'['
            && let Some(len) = class_end_bytes(&s[i..])
        {
            i += len;
            continue;
        }
        if b[i] == b'{' {
            let (mut d, mut j, mut st, mut parts) = (1usize, i + 1, i + 1, Vec::new());
            while j < b.len() && d > 0 {
                if b[j] == b'\\' && j + 1 < b.len() {
                    j = esc(j);
                    continue;
                }
                match b[j] {
                    b'{' => d += 1,
                    b'}' => {
                        d -= 1;
                        if d == 0 {
                            parts.push(s[st..j].to_owned());
                            if parts.len() >= 2 {
                                return Some((i, j, parts));
                            }
                            break;
                        }
                    }
                    b',' if d == 1 => {
                        parts.push(s[st..j].to_owned());
                        st = j + 1;
                    }
                    _ => {}
                }
                j += 1;
            }
        }
        i += 1;
    }
    None
}

/// Segment-aware UTF-8 glob matcher supporting `*`, `?`, `**`, `[abc]`/`[a-z]`/`[!a-z]`, and `\x`.
#[inline]
pub(crate) fn glob_match_path_ci(pat: &str, text: &str, ic: bool) -> bool {
    match_path_glob(pat, text, ic)
}

pub(crate) fn has_positive_glob(globs: &[CompiledGlob]) -> bool {
    globs.iter().any(|g| !g.negated)
}

pub(crate) fn glob_list_matches(globs: &[CompiledGlob], rel: &str, fb: bool) -> bool {
    globs
        .iter()
        .rev()
        .find_map(|g| g.matches_file_or_ancestor(rel).then_some(!g.negated))
        .unwrap_or(fb)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum GlobHit {
    None,
    Include,
    Exclude,
    DirMatch,
}

fn cli_glob_match_file(globs: &[CompiledGlob], rel: &str) -> GlobHit {
    for g in globs.iter().rev() {
        if g.matches(rel, false) {
            return if g.negated {
                GlobHit::Exclude
            } else {
                GlobHit::Include
            };
        }
        if g.dir_only && !g.negated && g.matches_dir_ancestor(rel) {
            return GlobHit::DirMatch;
        }
    }
    GlobHit::None
}

fn cfg_dir_excluded(xs: &[CompiledGlob], rel: &str) -> bool {
    !xs.iter().any(|g| g.negated)
        && xs.iter().any(|g| {
            g.matches(rel, true)
                || g.raw
                    .strip_suffix("/**")
                    .and_then(|p| CompiledGlob::parse(p).ok())
                    .is_some_and(|pg| pg.matches(rel, true))
        })
}

struct IgnoreRule {
    glob: CompiledGlob,
    base: String,
}

fn load_ignore_file(path: &Path, base: &str, rules: &mut Vec<IgnoreRule>) {
    let Ok(text) = fs::read_to_string(path) else {
        return;
    };
    for raw in text.strip_prefix('\u{FEFF}').unwrap_or(&text).lines() {
        let s = raw.trim_end_matches('\r');
        let (b, mut end) = (s.as_bytes(), s.len());
        while end > 0 && b[end - 1] == b' ' {
            if b[..end - 1]
                .iter()
                .rev()
                .take_while(|&&c| c == b'\\')
                .count()
                % 2
                == 1
            {
                break;
            }
            end -= 1;
        }
        let line = &s[..end];
        if !line.is_empty()
            && !line.starts_with('#')
            && let Ok(glob) = CompiledGlob::parse(line)
        {
            rules.push(IgnoreRule {
                glob,
                base: base.to_owned(),
            });
        }
    }
}

fn load_dir_ignores(dir: &Path, base: &str, in_wt: bool, rules: &mut Vec<IgnoreRule>) {
    for name in &IGNORE_FILES[usize::from(!in_wt)..] {
        let p = dir.join(name);
        if p.is_file() {
            load_ignore_file(&p, base, rules);
        }
    }
}

fn is_ignored(rules: &[IgnoreRule], path: &str, is_dir: bool, ic: bool) -> bool {
    rules
        .iter()
        .rev()
        .find_map(|r| {
            let rel = if r.base.is_empty() {
                path
            } else {
                path.strip_prefix(r.base.as_str())?.strip_prefix('/')?
            };
            r.glob
                .matches_with_case(rel, is_dir, ic)
                .then_some(!r.glob.negated)
        })
        .unwrap_or(false)
}

fn read_git_ignorecase(cfg: &Path) -> Option<bool> {
    let mut in_core = false;
    for raw in fs::read_to_string(cfg).ok()?.lines() {
        let l = raw.trim();
        if l.starts_with('[') && l.ends_with(']') {
            in_core = l[1..l.len() - 1].trim().eq_ignore_ascii_case("core");
        } else if in_core
            && let Some((k, v)) = l.split_once('=')
            && k.trim().eq_ignore_ascii_case("ignorecase")
        {
            let val = v.split(['#', ';']).next().unwrap_or("").trim();
            if val.eq_ignore_ascii_case("true") {
                return Some(true);
            }
            if val.eq_ignore_ascii_case("false") {
                return Some(false);
            }
        }
    }
    None
}

pub(crate) const fn can_walk_command(cmd: Subcommand) -> bool {
    matches!(
        cmd,
        Subcommand::Query
            | Subcommand::Validate
            | Subcommand::Fmt
            | Subcommand::Edit
            | Subcommand::Inspect
            | Subcommand::Schema(Some(super::args::SchemaSubcmd::Infer))
    )
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum EntryKind {
    File,
    Dir,
    Other,
}

fn walk_before(a: &(String, EntryKind), b: &(String, EntryKind)) -> std::cmp::Ordering {
    let n = a.0.len().min(b.0.len());
    let key = |e: &(String, EntryKind)| {
        if n < e.0.len() {
            i32::from(e.0.as_bytes()[n])
        } else if e.1 == EntryKind::Dir {
            i32::from(b'/')
        } else {
            -1
        }
    };
    a.0.as_bytes()[..n]
        .cmp(&b.0.as_bytes()[..n])
        .then_with(|| key(a).cmp(&key(b)))
}

fn resolve_git_rel(base: &Path, raw: &str) -> PathBuf {
    let p = PathBuf::from(raw);
    if p.is_absolute() { p } else { base.join(p) }
}

#[derive(Default)]
struct RootCtx {
    ignore_case: bool,
    above_git: String,
    in_work_tree: bool,
    cfg_above: String,
    in_cfg_root: bool,
    ignores: Vec<IgnoreRule>,
}

struct Walker<'a> {
    globs: &'a [CompiledGlob],
    has_pos_glob: bool,
    from: Option<FormatId>,
    use_ignore: bool,
    hidden: bool,
    in_place: bool,
    cfg: Option<&'a ProjectConfig>,
    root: RootCtx,
    out: Vec<String>,
}

impl<'a> Walker<'a> {
    fn open_work_tree(&mut self, root: &Path) -> bool {
        let Ok(abs) = fs::canonicalize(root) else {
            return false;
        };
        let Some(top) = std::iter::successors(Some(abs.as_path()), |d| d.parent())
            .find(|d| d.join(".git").exists())
        else {
            return false;
        };
        let r = &mut self.root;
        r.in_work_tree = true;
        r.above_git = abs
            .strip_prefix(top)
            .ok()
            .map(norm_slash_path)
            .unwrap_or_default();
        let dot_git = top.join(".git");
        let git_dir = if dot_git.is_file() {
            fs::read_to_string(&dot_git)
                .ok()
                .and_then(|s| {
                    s.trim()
                        .strip_prefix("gitdir:")
                        .map(|x| resolve_git_rel(top, x.trim()))
                })
                .unwrap_or(dot_git)
        } else {
            dot_git
        };
        let common = fs::read_to_string(git_dir.join("commondir"))
            .ok()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
            .map_or_else(|| git_dir.clone(), |rel| resolve_git_rel(&git_dir, &rel));
        if let Some(ic) = read_git_ignorecase(&common.join("config")) {
            r.ignore_case = ic;
        }
        let excl = common.join("info").join("exclude");
        if excl.is_file() {
            load_ignore_file(&excl, "", &mut r.ignores);
        }
        if !r.above_git.is_empty() {
            load_dir_ignores(top, "", true, &mut r.ignores);
            let (mut cur, mut pre) = (top.to_path_buf(), String::new());
            let segs: Vec<&str> = r.above_git.split('/').collect();
            for (i, seg) in segs.iter().enumerate() {
                pre = join_rel(&pre, seg);
                if is_ignored(&r.ignores, &pre, true, r.ignore_case) {
                    return true;
                }
                cur.push(seg);
                if i + 1 < segs.len() {
                    load_dir_ignores(&cur, &pre, true, &mut r.ignores);
                }
            }
        }
        false
    }

    fn is_ignored(&self, sub: &str, is_dir: bool) -> bool {
        let r = &self.root;
        if !self.use_ignore || r.ignores.is_empty() {
            return false;
        }
        let p = if r.in_work_tree && !r.above_git.is_empty() {
            join_rel(&r.above_git, sub)
        } else {
            sub.to_owned()
        };
        is_ignored(&r.ignores, &p, is_dir, r.ignore_case)
    }

    fn walk_dir(&mut self, dir: &Path, rel: &str, depth: usize) -> Result<(), E> {
        cancel::check_cancelled()?;
        if depth > MAX_WALK_DEPTH {
            return Ok(());
        }
        let Ok(rd) = fs::read_dir(dir) else {
            self.out.push(dir.to_string_lossy().into_owned());
            return Ok(());
        };
        // Pure `lstat` (`symlink_metadata`): never follow directory or file symlinks during walk.
        let mut entries: Vec<_> = rd
            .flatten()
            .filter_map(|it| {
                let m = fs::symlink_metadata(it.path()).ok()?;
                let k = if m.file_type().is_symlink() {
                    EntryKind::Other
                } else if m.is_dir() {
                    EntryKind::Dir
                } else if m.is_file() {
                    EntryKind::File
                } else {
                    EntryKind::Other
                };
                Some((it.file_name().to_string_lossy().into_owned(), k))
            })
            .collect();
        stury::model::sort_by_cold(&mut entries, &mut walk_before);

        let mark = self.root.ignores.len();
        if self.use_ignore {
            let base = if self.root.in_work_tree {
                join_rel(&self.root.above_git, rel)
            } else {
                rel.to_owned()
            };
            load_dir_ignores(dir, &base, self.root.in_work_tree, &mut self.root.ignores);
        }
        let cfg_excl = self
            .cfg
            .filter(|_| self.root.in_cfg_root)
            .map(|c| &c.files.exclude)
            .filter(|x| !x.is_empty());
        for (name, kind) in &entries {
            cancel::check_cancelled()?;
            if *kind == EntryKind::Other
                || (*kind == EntryKind::Dir && VCS_DIRS.contains(&name.as_str()))
                || (!self.hidden && name.starts_with('.'))
            {
                continue;
            }
            let sub = join_rel(rel, name);
            let csub = if self.root.in_cfg_root {
                join_rel(&self.root.cfg_above, &sub)
            } else {
                String::new()
            };
            if *kind == EntryKind::Dir {
                let neg = self
                    .globs
                    .iter()
                    .rev()
                    .find_map(|g| g.matches(&sub, true).then_some(g.negated))
                    .unwrap_or(false);
                if self.is_ignored(&sub, true)
                    || neg
                    || cfg_excl.is_some_and(|x| cfg_dir_excluded(x, &csub))
                {
                    continue;
                }
                let child = dir.join(name);
                if !is_dbsty_dir(&child.to_string_lossy()) {
                    self.walk_dir(&child, &sub, depth + 1)?;
                }
            } else if !self.is_ignored(&sub, false)
                && !cfg_excl.is_some_and(|x| glob_list_matches(x, &csub, false))
                && self.file_accepted(cli_glob_match_file(self.globs, &sub), name, &csub)
            {
                self.out.push(dir.join(name).to_string_lossy().into_owned());
            }
        }
        self.root.ignores.truncate(mark);
        Ok(())
    }

    fn file_accepted(&self, hit: GlobHit, name: &str, cfg_rel: &str) -> bool {
        match hit {
            GlobHit::Include => return true,
            GlobHit::Exclude => return false,
            GlobHit::None if self.has_pos_glob => return false,
            GlobHit::None | GlobHit::DirMatch => {}
        }
        let cfg_in = self.cfg.filter(|_| self.root.in_cfg_root);
        if !self.has_pos_glob
            && let Some(inc) = cfg_in.map(|c| &c.files.include).filter(|x| !x.is_empty())
            && !glob_list_matches(inc, cfg_rel, !has_positive_glob(inc))
        {
            return false;
        }
        if self.in_place
            && [
                ".gz", ".gzip", ".zst", ".zstd", ".lz4", ".bz2", ".bzip2", ".xz", ".lzma2",
            ]
            .iter()
            .any(|s| name.to_ascii_lowercase().ends_with(s))
        {
            return false;
        }
        let Some(fmt) = cfg_in
            .and_then(|c| c.rule_format_for_rel(cfg_rel))
            .or_else(|| detect_format_from_path(Some(name)))
        else {
            return false;
        };
        self.from.is_none_or(|w| {
            fmt == w
                || matches!(
                    (fmt, w),
                    (FormatId::Json, FormatId::Jsonc | FormatId::Json5)
                )
        })
    }
}

fn join_rel(a: &str, b: &str) -> String {
    if a.is_empty() {
        b.to_owned()
    } else if b.is_empty() {
        a.to_owned()
    } else {
        format!("{a}/{b}")
    }
}

pub(crate) fn norm_slash_path(p: &Path) -> String {
    p.to_string_lossy().replace('\\', "/")
}

fn read_files_from(lp: &str, max_mem: Option<usize>, named: &mut Vec<String>) -> Result<(), E> {
    let cap = max_mem.map_or(DEFAULT_FILES_FROM_MAX_BYTES, |m| {
        m.min(DEFAULT_FILES_FROM_MAX_BYTES)
    });
    let raw = if lp == "-" {
        read_stream_bounded(&mut StdRead::new(io::stdin()), "<stdin>", cap)?
    } else {
        let f = File::open(lp).map_err(|e| E::usage(format!("stury: {lp}: {e}")))?;
        if f.metadata()
            .ok()
            .is_some_and(|m| m.is_file() && !usize::try_from(m.len()).is_ok_and(|n| n <= cap))
        {
            return Err(E::runtime(format!(
                "stury: {lp}: exceeds --files-from size limit ({cap} bytes)"
            )));
        }
        read_stream_bounded(&mut StdRead::new(f), lp, cap)?
    };
    let s = String::from_utf8_lossy(&raw);
    let s = s.strip_prefix('\u{FEFF}').unwrap_or(&s);
    if raw.contains(&0) {
        named.extend(s.split('\0').filter(|x| !x.is_empty()).map(str::to_owned));
    } else {
        named.extend(
            s.lines()
                .map(|l| l.trim_end_matches('\r'))
                .filter(|l| !l.is_empty())
                .map(str::to_owned),
        );
    }
    if lp == "-" && named.iter().any(|p| p == "-") {
        return Err(E::usage(
            "stury: --files-from - reads the file list from stdin, which cannot also be an input",
        ));
    }
    Ok(())
}

/// Expands `--files-from` (bounded) and recursively walks any directory arguments in `o.files`.
pub(crate) fn resolve_input_files(
    o: &mut CliOptions,
    cfg: Option<&ProjectConfig>,
) -> Result<(), E> {
    if !can_walk_command(o.subcommand) {
        return Ok(());
    }
    let mut named = o.files.clone();
    if let Some(ref lp) = o.files_from {
        read_files_from(lp, o.max_memory, &mut named)?;
    }
    let is_walk_dir = |p: &str| p != "-" && !is_dbsty_dir(p) && Path::new(p).is_dir();
    let has_dir = named.iter().any(|p| is_walk_dir(p));
    if named.is_empty() || (!has_dir && o.files_from.is_none()) {
        return Ok(());
    }
    if o.writes_in_place() && has_dir && !o.recursive {
        let flag = if o.in_place { "--in-place" } else { "--atomic" };
        return Err(E::usage(format!(
            "stury: {flag} on a directory requires -r/--recursive"
        )));
    }
    let globs: Vec<_> = o
        .globs
        .iter()
        .map(|p| {
            CompiledGlob::parse(p).map_err(|m| E::usage(format!("stury: invalid glob '{p}': {m}")))
        })
        .collect::<Result<_, _>>()?;
    let default_ic = cfg!(any(target_os = "macos", target_os = "windows"));
    let mut w = Walker {
        globs: &globs,
        has_pos_glob: has_positive_glob(&globs),
        from: o.from,
        use_ignore: !o.no_ignore,
        hidden: o.hidden,
        in_place: o.writes_in_place(),
        cfg,
        root: RootCtx::default(),
        out: Vec::with_capacity(named.len()),
    };
    for path in named {
        cancel::check_cancelled()?;
        if is_walk_dir(&path) {
            let p = Path::new(&path);
            w.root = RootCtx {
                ignore_case: default_ic,
                ..RootCtx::default()
            };
            if let Some((crel, false)) = cfg.and_then(|c| c.path_rel(p)) {
                w.root.in_cfg_root = true;
                if crel != "." {
                    w.root.cfg_above = crel;
                }
            }
            if !(w.use_ignore && w.open_work_tree(p)) {
                w.walk_dir(p, "", 0)?;
            }
        } else {
            w.out.push(path);
        }
    }
    o.files = w.out;
    o.walked = true;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn glob_wildcards_classes_utf8_and_double_star() {
        let g = CompiledGlob::parse("src/**/*.{json,yaml}").unwrap();
        assert!(g.matches("src/a.json", false));
        assert!(g.matches("src/sub/b.yaml", false));
        assert!(!g.matches("src/sub/c.toml", false));

        // `foo/**` must NOT match a file named `foo` itself.
        let ds = CompiledGlob::parse("foo/**").unwrap();
        assert!(!ds.matches("foo", false));
        assert!(ds.matches("foo/a.json", false));
        assert!(ds.matches("foo/sub/b.json", false));

        // UTF-8 multi-byte chars in `*`, `?`, `[...]`
        let u = CompiledGlob::parse("*é[α-ω]?.json").unwrap();
        assert!(u.matches("caféβx.json", false));
        assert!(!u.matches("caféZx.json", false));

        let c = CompiledGlob::parse("file_[0-9][!a-z].json").unwrap();
        assert!(c.matches("file_3X.json", false));
        assert!(!c.matches("file_3a.json", false));

        let q = CompiledGlob::parse("a?c.json").unwrap();
        assert!(q.matches("abc.json", false));
        assert!(!q.matches("abbc.json", false));

        let dir = CompiledGlob::parse("build/").unwrap();
        assert!(dir.matches("build", true));
        assert!(!dir.matches("build", false));
        assert!(dir.matches_file_or_ancestor("build/out.json"));
    }

    #[test]
    fn atomic_enforces_in_place_dir_and_compressed_extension_guards() {
        use stury::host::os_seed;

        let dir = std::env::temp_dir().join(format!("stury-walk-atomic-{:016x}", os_seed()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("ok.json"), b"{}").unwrap();
        for ext in [
            "a.json.gz",
            "b.json.bz2",
            "c.json.bzip2",
            "d.json.xz",
            "e.json.lzma2",
        ] {
            std::fs::write(dir.join(ext), b"{}").unwrap();
        }

        // `--atomic` on a directory without `-r` must fail just like `--in-place`.
        let mut o = CliOptions {
            subcommand: Subcommand::Edit,
            atomic: true,
            files: vec![dir.to_string_lossy().into_owned()],
            ..CliOptions::default()
        };
        let err = resolve_input_files(&mut o, None).expect_err("atomic dir without -r must fail");
        assert!(err.message.contains("-r/--recursive"), "{}", err.message);

        // `--atomic -r` skips compressed extensions including .bz2/.bzip2/.xz/.lzma2.
        o.recursive = true;
        resolve_input_files(&mut o, None).expect("atomic -r should succeed");
        assert_eq!(o.files.len(), 1, "expected only ok.json, got {:?}", o.files);
        assert!(o.files[0].ends_with("ok.json"), "{:?}", o.files);

        // `--atomic --diff` does not write in place, so directory without -r is allowed.
        let mut o_diff = CliOptions {
            subcommand: Subcommand::Edit,
            atomic: true,
            diff_preview: true,
            ..CliOptions::default()
        };
        assert!(!o_diff.writes_in_place());
        o_diff.files = vec![dir.to_string_lossy().into_owned()];
        resolve_input_files(&mut o_diff, None).expect("atomic --diff should not require -r");

        // `refuse_compressed_in_place` rejects `--atomic` on compressed files.
        let gz_path = dir.join("real.json.gz");
        {
            let mut cw = stury::io::compress::CompressWriter::new(
                std::fs::File::create(&gz_path).unwrap(),
                stury::io::compress::OutputCodec::Gzip,
                None,
            )
            .unwrap();
            std::io::Write::write_all(&mut cw, b"{\"k\":1}\n").unwrap();
            cw.finish().unwrap();
        }
        let o_atom = CliOptions {
            atomic: true,
            ..CliOptions::default()
        };
        let gz_src =
            crate::cli::io::open_input_cli(Some(&gz_path.to_string_lossy()), &o_atom).unwrap();
        let cerr = crate::cli::io::refuse_compressed_in_place(&gz_src, &o_atom)
            .expect_err("atomic on gzip input must fail");
        assert!(cerr.message.contains("--atomic"), "{}", cerr.message);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
