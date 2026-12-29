//! `stury merge --install-git` / `--uninstall-git` installer and `run_merge --git` hardening helpers.

#![forbid(unsafe_code)]

use std::collections::BTreeSet;
use std::env;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::Command;

use stury::formats::detect::sniff_bytes_with_eof;
use stury::model::format::{CapFlags as C, FormatId as F};

use super::RunExit;
use super::args::CliOptions;
use super::diag::{CliError as E, EXIT_OK};
use super::input::Res;
use super::io::AtomicFileWriter;

const BLOCK_START: &str = "# >>> stury merge driver >>>";
const BLOCK_END: &str = "# <<< stury merge driver <<<";
const DEFAULT_DRIVER_NAME: &str = "stury";
const DRIVER_DISPLAY_NAME: &str = "stury lossless structural 3-way merge";

const PACKAGED_EXTENSIONS: &[&str] = &[
    ".xlsx", ".xlsm", ".xlsb", ".ods", ".docx", ".pptx", ".odt", ".odp",
];

const OOXML_ODF_EXCLUSIONS: &[&str] = &[
    "*.docx",
    "*.xlsx",
    "*.xlsm",
    "*.xlsb",
    "*.pptx",
    "*.ods",
    "*.odt",
    "*.odp",
    "[Content_Types].xml",
];

const DEFAULT_FORMATS: &[&str] = &[
    "json",
    "jsonc",
    "json5",
    "yaml",
    "toml",
    "hcl",
    "ini",
    "dotenv",
    "properties",
];

const HARD_REFUSED_FORMATS: &[&str] = &[
    "xlsx", "xlsm", "xlsb", "docx", "pptx", "ods", "odt", "odp", "ndjson", "jsonl", "json-seq",
    "csv", "tsv", "parquet", "arrow", "orc", "avro", "sty", "cbor", "msgpack", "html", "sqlite",
    "markdown", "md", "protobuf", "pb",
];

const ZIP_MAGICS: &[&[u8]] = &[b"PK\x03\x04", b"PK\x05\x06", b"PK\x07\x08"];

/// Formats and POSIX-single-quotes a binary path for Git's `sh -c` merge driver command.
///
/// Rejects embedded `\n`, `\r`, or `\0`. On Windows, strips `\\?\UNC\` (to `//`) before `\\?\`
/// and normalizes `\` to `/` for Git Bash `sh.exe`.
pub(crate) fn format_driver_command(bin_path: &str) -> Result<String, E> {
    if bin_path.is_empty() {
        return Err(E::usage("stury: --stury-bin path cannot be empty"));
    }
    if bin_path.bytes().any(|b| matches!(b, b'\n' | b'\r' | 0)) {
        return Err(E::usage(
            "stury: executable path contains forbidden control characters",
        ));
    }
    let normalized = normalize_bin_path(bin_path);
    let quoted = posix_single_quote(&normalized);
    // Intentionally omit %P: Git interpolates %P raw into `sh -c` before shell parsing,
    // allowing untrusted repository filenames containing quotes or `$(...)` to execute commands.
    Ok(format!("{quoted} merge --git --diff3 \"%O\" \"%A\" \"%B\""))
}

fn normalize_bin_path(raw: &str) -> String {
    let stripped = strip_verbatim_for_shell(raw);
    if cfg!(windows) {
        stripped.replace('\\', "/")
    } else {
        stripped
    }
}

/// Strips Windows verbatim prefixes, checking `\\?\UNC\` before `\\?\`.
pub(crate) fn strip_verbatim_for_shell(raw: &str) -> String {
    if let Some(unc) = raw.strip_prefix(r"\\?\UNC\") {
        format!("//{unc}")
    } else if let Some(rest) = raw.strip_prefix(r"\\?\") {
        rest.to_owned()
    } else {
        raw.to_owned()
    }
}

pub(crate) fn posix_single_quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('\'');
    for ch in s.chars() {
        if ch == '\'' {
            out.push_str("'\\''");
        } else {
            out.push(ch);
        }
    }
    out.push('\'');
    out
}

pub(crate) fn validate_driver_name(name: &str) -> Result<(), E> {
    if name.is_empty()
        || name.len() > 32
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
    {
        return Err(E::usage(format!(
            "stury: invalid --driver-name '{name}' (must match ^[A-Za-z0-9_-]{{1,32}}$)"
        )));
    }
    Ok(())
}

/// Rejects packaged OOXML/ODF/spreadsheet extensions and leading ZIP magic with `EXIT_USAGE (2)` before opening.
pub(crate) fn check_packaged_extension(path: &str) -> Result<(), E> {
    let lower = path.to_ascii_lowercase();
    if let Some(ext) = PACKAGED_EXTENSIONS.iter().find(|&&e| lower.ends_with(e)) {
        return Err(E::usage(format!(
            "stury: {path}: merge --git refuses packaged archive format '{ext}'"
        )));
    }
    if let Ok(meta) = fs::metadata(path)
        && meta.is_file()
        && let Ok(mut f) = fs::File::open(path)
    {
        use std::io::Read;
        let mut head = [0u8; 4];
        if let Ok(n) = f.read(&mut head)
            && ZIP_MAGICS.iter().any(|m| head[..n].starts_with(m))
        {
            return Err(E::usage(format!(
                "stury: {path}: merge --git refuses ZIP/OOXML/ODF archive input"
            )));
        }
    }
    Ok(())
}

/// Validates a raw merge input buffer under `--git` for ZIP/OOXML/ODF containers and markers.
pub(crate) fn check_git_merge_buffer(
    name: &str,
    bytes: &[u8],
    explicit_fmt: Option<F>,
) -> Result<(), E> {
    if ZIP_MAGICS.iter().any(|m| bytes.starts_with(m)) {
        return Err(E::usage(format!(
            "stury: {name}: merge --git refuses ZIP/OOXML/ODF archive input"
        )));
    }
    let sniff = sniff_bytes_with_eof(bytes, true);
    if sniff.is_zip || matches!(sniff.format, Some(F::Xlsx | F::Ods)) {
        return Err(E::usage(format!(
            "stury: {name}: merge --git refuses ZIP/OOXML/ODF archive input"
        )));
    }
    let is_xml = explicit_fmt == Some(F::Xml) || sniff.format == Some(F::Xml);
    if is_xml && has_ooxml_or_odf_markers(bytes) {
        return Err(E::usage(format!(
            "stury: {name}: merge --git refuses generic XML 3-way merge on OOXML/ODF package XML"
        )));
    }
    Ok(())
}

fn has_ooxml_or_odf_markers(bytes: &[u8]) -> bool {
    const MARKERS: &[&[u8]] = &[
        b"[Content_Types].xml",
        b"schemas.openxmlformats.org",
        b"http://purl.oclc.org/ooxml/",
        b"urn:oasis:names:tc:opendocument",
    ];
    let head = &bytes[..bytes.len().min(64 * 1024)];
    MARKERS
        .iter()
        .any(|m| memchr::memmem::find(head, m).is_some())
}

const fn json_dialect_rank(f: F) -> Option<u8> {
    match f {
        F::Json => Some(1),
        F::Jsonc => Some(2),
        F::Json5 => Some(3),
        _ => None,
    }
}

/// Sniffs all three merge buffers when neither `--from` nor a path extension identifies a format.
///
/// Widens mixed JSON dialects (`Json < Jsonc < Json5`) to the most permissive dialect present.
pub(crate) fn sniff_merge_format(base: &[u8], ours: &[u8], theirs: &[u8]) -> Result<F, E> {
    let mut detected = Vec::with_capacity(3);
    for buf in [base, ours, theirs] {
        if let Some(f) = sniff_bytes_with_eof(buf, true).format {
            detected.push(f);
        }
    }
    if detected.is_empty() {
        return Ok(F::Json);
    }
    if detected.iter().all(|&f| json_dialect_rank(f).is_some()) {
        return Ok(detected
            .into_iter()
            .max_by_key(|&f| json_dialect_rank(f).unwrap_or(0))
            .unwrap_or(F::Json));
    }
    let first = detected[0];
    if detected.iter().all(|&f| f == first) {
        return Ok(first);
    }
    let names: Vec<&str> = detected.iter().map(|f| f.name()).collect();
    Err(E::usage(format!(
        "stury: merge --git detected incompatible formats across base/ours/theirs: {} (pass --from FORMAT)",
        names.join(", ")
    )))
}

fn format_patterns(fmt: &str) -> Result<&'static [&'static str], E> {
    match fmt {
        "json" => Ok(&["*.json"]),
        "jsonc" => Ok(&["*.jsonc"]),
        "json5" => Ok(&["*.json5"]),
        "yaml" | "yml" => Ok(&["*.yaml", "*.yml"]),
        "toml" => Ok(&["*.toml"]),
        "hcl" | "tf" => Ok(&["*.hcl", "*.tf", "*.tfvars"]),
        "ini" => Ok(&["*.ini"]),
        "dotenv" => Ok(&[".env", ".env.*"]),
        "properties" => Ok(&["*.properties"]),
        "lua" => Ok(&["*.lua"]),
        "xml" => Ok(&["*.xml"]),
        other if HARD_REFUSED_FORMATS.contains(&other) => Err(E::usage(format!(
            "stury: merge --install-git refuses format '{other}' (OOXML/ODF/non-CST formats are not supported)"
        ))),
        other => {
            if let Some(fid) = F::from_name(other)
                && !fid.caps().flags.contains(C::HAS_CST)
            {
                return Err(E::usage(format!(
                    "stury: merge --install-git refuses non-CST format '{other}'"
                )));
            }
            Err(E::usage(format!(
                "stury: merge --install-git: unknown or unsupported format '{other}'"
            )))
        }
    }
}

fn resolve_enabled_formats(o: &CliOptions) -> Result<Vec<String>, E> {
    let mut list: Vec<String> = if let Some(ref raw) = o.merge_formats {
        raw.split(',')
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .collect()
    } else {
        DEFAULT_FORMATS.iter().map(|&s| s.to_owned()).collect()
    };
    if list.is_empty() {
        return Err(E::usage(
            "stury: --formats must specify at least one format",
        ));
    }
    if o.merge_enable_xml && !list.iter().any(|f| f == "xml") {
        list.push("xml".into());
    }
    if o.merge_enable_lua && !list.iter().any(|f| f == "lua") {
        list.push("lua".into());
    }
    // Deduplicate while validating every format.
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for fmt in list {
        let _ = format_patterns(&fmt)?;
        if seen.insert(fmt.clone()) {
            out.push(fmt);
        }
    }
    Ok(out)
}

fn git_output(args: &[&str]) -> Result<std::process::Output, E> {
    Command::new("git")
        .arg("-c")
        .arg("core.quotePath=false")
        .args(args)
        .output()
        .map_err(|e| E::usage(format!("stury: failed to invoke git: {e}")))
}

fn git_stdout_trimmed(args: &[&str]) -> Result<Option<String>, E> {
    let out = git_output(args)?;
    if !out.status.success() {
        return Ok(None);
    }
    let s = String::from_utf8(out.stdout)
        .map_err(|_| E::usage("stury: git returned non-UTF-8 output"))?;
    let trimmed = s.trim_end_matches(['\r', '\n']);
    Ok((!trimmed.is_empty()).then(|| trimmed.to_owned()))
}

fn expand_tilde(path: &str) -> PathBuf {
    if let Some(rest) = path.strip_prefix("~/")
        && let Some(home) = env::var_os("HOME")
    {
        return PathBuf::from(home).join(rest);
    }
    if path == "~"
        && let Some(home) = env::var_os("HOME")
    {
        return PathBuf::from(home);
    }
    PathBuf::from(path)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum InstallScope {
    Local,
    RepoAttributes,
    Global,
}

fn resolve_attributes_path(scope: InstallScope, mode_flag: &str) -> Result<(PathBuf, bool), E> {
    match scope {
        InstallScope::Global => {
            if let Some(existing) =
                git_stdout_trimmed(&["config", "--global", "--get", "core.attributesFile"])?
            {
                return Ok((expand_tilde(&existing), false));
            }
            let base = env::var_os("XDG_CONFIG_HOME")
                .map(PathBuf::from)
                .filter(|p| !p.as_os_str().is_empty())
                .or_else(|| env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))
                .ok_or_else(|| {
                    E::usage("stury: cannot determine global git attributes path ($XDG_CONFIG_HOME and $HOME unset)")
                })?;
            Ok((base.join("git").join("attributes"), true))
        }
        InstallScope::RepoAttributes => {
            let inside = git_stdout_trimmed(&["rev-parse", "--is-inside-work-tree"])?;
            if inside.as_deref() != Some("true") {
                return Err(E::usage(format!(
                    "stury: merge {mode_flag} requires being inside a git work tree"
                )));
            }
            let top = git_stdout_trimmed(&["rev-parse", "--show-toplevel"])?.ok_or_else(|| {
                E::usage("stury: failed to resolve git work tree top-level directory")
            })?;
            Ok((PathBuf::from(top).join(".gitattributes"), false))
        }
        InstallScope::Local => {
            let inside = git_stdout_trimmed(&["rev-parse", "--is-inside-work-tree"])?;
            if inside.as_deref() != Some("true") {
                return Err(E::usage(format!(
                    "stury: merge {mode_flag} requires being inside a git work tree"
                )));
            }
            let attr = git_stdout_trimmed(&["rev-parse", "--git-path", "info/attributes"])?
                .ok_or_else(|| E::usage("stury: failed to resolve git info/attributes path"))?;
            Ok((PathBuf::from(attr), false))
        }
    }
}

fn record_user_merge_pattern(line: &str, out: &mut BTreeSet<String>) {
    let trimmed = line.trim();
    if !trimmed.is_empty() && !trimmed.starts_with('#') {
        let mut parts = trimmed.split_whitespace();
        if let Some(pat) = parts.next()
            && parts.any(|tok| {
                tok.starts_with("merge=") || tok == "-merge" || tok == "merge" || tok == "!merge"
            })
        {
            out.insert(pat.to_owned());
        }
    }
}

/// Strips the managed sentinel block from `content` and returns `(remainder, existing_merge_patterns, removed_block)`.
///
/// `removed_block` is `true` only when a matching `BLOCK_END` line closes an active `BLOCK_START` section.
fn split_managed_block(content: &str) -> (String, BTreeSet<String>, bool) {
    let mut kept = Vec::new();
    let mut pending: Vec<&str> = Vec::new();
    let mut popped_blank: Option<&str> = None;
    let mut in_block = false;
    let mut removed_block = false;
    let mut user_merge_patterns = BTreeSet::new();
    for line in content.lines() {
        let trimmed = line.trim();
        if !in_block && trimmed == BLOCK_START {
            popped_blank = if kept.last().is_some_and(|l: &&str| l.trim().is_empty()) {
                kept.pop()
            } else {
                None
            };
            pending.push(line);
            in_block = true;
            continue;
        }
        if in_block {
            if trimmed == BLOCK_END {
                pending.clear();
                popped_blank = None;
                in_block = false;
                removed_block = true;
            } else if trimmed == BLOCK_START {
                if let Some(blank) = popped_blank.take() {
                    kept.push(blank);
                }
                for p in pending.drain(..) {
                    record_user_merge_pattern(p, &mut user_merge_patterns);
                    kept.push(p);
                }
                popped_blank = if kept.last().is_some_and(|l: &&str| l.trim().is_empty()) {
                    kept.pop()
                } else {
                    None
                };
                pending.push(line);
            } else {
                pending.push(line);
            }
            continue;
        }
        record_user_merge_pattern(line, &mut user_merge_patterns);
        kept.push(line);
    }
    if in_block {
        if let Some(blank) = popped_blank {
            kept.push(blank);
        }
        for line in pending {
            record_user_merge_pattern(line, &mut user_merge_patterns);
            kept.push(line);
        }
    }
    let mut rem = kept.join("\n");
    if !rem.is_empty() {
        rem.push('\n');
    }
    (rem, user_merge_patterns, removed_block)
}

fn build_managed_block(
    formats: &[String],
    driver_name: &str,
    user_rules: &BTreeSet<String>,
) -> (String, Vec<String>) {
    let mut lines = Vec::new();
    let mut skipped = Vec::new();
    let mut emitted_pats = BTreeSet::new();
    lines.push(BLOCK_START.to_owned());
    let has_xml = formats.iter().any(|f| f == "xml");
    for fmt in formats {
        if let Ok(pats) = format_patterns(fmt) {
            for &pat in pats {
                if user_rules.contains(pat) {
                    skipped.push(pat.to_owned());
                    continue;
                }
                if emitted_pats.insert(pat) {
                    lines.push(format!("{pat} merge={driver_name}"));
                }
            }
        }
    }
    if has_xml {
        for &excl in OOXML_ODF_EXCLUSIONS {
            if !user_rules.contains(excl) && emitted_pats.insert(excl) {
                lines.push(format!("{excl} -merge"));
            }
        }
    }
    lines.push(BLOCK_END.to_owned());
    let mut block = lines.join("\n");
    block.push('\n');
    (block, skipped)
}

fn read_existing_attributes(path: &Path, mode_flag: &str) -> Result<String, E> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => Err(E::runtime(format!(
            "stury: merge {mode_flag} refuses to overwrite symlink '{}'",
            path.display()
        ))),
        Ok(_) => fs::read_to_string(path).map_err(|e| E::rt_at(&path.display().to_string(), e)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => Err(E::rt_at(&path.display().to_string(), e)),
    }
}

fn write_attributes_atomic(path: &Path, content: &str, mode_flag: &str) -> Result<(), E> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        fs::create_dir_all(parent).map_err(|e| E::rt_at(&parent.display().to_string(), e))?;
    }
    let path_str = path
        .to_str()
        .ok_or_else(|| E::usage("stury: git attributes path is not valid UTF-8"))?;
    let label = format!("merge {mode_flag}");
    let mut w = AtomicFileWriter::create_with_label(path_str, true, true, &label)?;
    w.write_all(content.as_bytes())
        .map_err(|e| E::rt_at(path_str, e))?;
    w.sync_all().map_err(|e| E::rt_at(path_str, e))?;
    w.commit().map_err(|e| E::rt_at(path_str, e))
}

fn set_git_config(scope: InstallScope, key: &str, value: &str) -> Result<(), E> {
    let flag = if scope == InstallScope::Global {
        "--global"
    } else {
        "--local"
    };
    let out = git_output(&["config", flag, key, value])?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(E::runtime(format!(
            "stury: git config {flag} {key} failed: {}",
            stderr.trim()
        )));
    }
    Ok(())
}

fn unset_git_config_section(scope: InstallScope, section: &str) -> Result<(), E> {
    let flag = if scope == InstallScope::Global {
        "--global"
    } else {
        "--local"
    };
    // `git config --remove-section` exits non-zero if the section does not exist; ignore cleanly.
    let _ = git_output(&["config", flag, "--remove-section", section])?;
    Ok(())
}

pub(crate) fn run_merge_git_install(o: &CliOptions) -> Res {
    let scope = if o.merge_global {
        InstallScope::Global
    } else if o.merge_repo_attributes {
        InstallScope::RepoAttributes
    } else {
        InstallScope::Local
    };
    let driver_name = o
        .merge_driver_name
        .as_deref()
        .unwrap_or(DEFAULT_DRIVER_NAME);
    validate_driver_name(driver_name)?;

    let mode_flag = if o.merge_uninstall_git {
        "--uninstall-git"
    } else {
        "--install-git"
    };
    let (attr_path, needs_global_attr_cfg) = resolve_attributes_path(scope, mode_flag)?;
    let existing = read_existing_attributes(&attr_path, mode_flag)?;
    let (remainder, user_rules, removed_block) = split_managed_block(&existing);

    if o.merge_uninstall_git {
        if o.merge_dry_run {
            let mut out = io::stdout().lock();
            let flag = if scope == InstallScope::Global {
                "--global"
            } else {
                "--local"
            };
            if removed_block {
                let _ = writeln!(out, "# would update: {}", attr_path.display());
            } else {
                let _ = writeln!(
                    out,
                    "# unchanged (no managed block): {}",
                    attr_path.display()
                );
            }
            let _ = writeln!(
                out,
                "# would run: git config {flag} --remove-section merge.{driver_name}"
            );
            if removed_block {
                let _ = write!(out, "{remainder}");
            }
            return Ok(RunExit::Code(EXIT_OK));
        }
        if removed_block {
            write_attributes_atomic(&attr_path, &remainder, mode_flag)?;
        }
        unset_git_config_section(scope, &format!("merge.{driver_name}"))?;
        let mut out = io::stdout().lock();
        let _ = writeln!(
            out,
            "stury: uninstalled git merge driver '{driver_name}' from {}",
            attr_path.display()
        );
        return Ok(RunExit::Code(EXIT_OK));
    }

    let formats = resolve_enabled_formats(o)?;
    let bin_path = match o.merge_stury_bin {
        Some(ref p) => p.clone(),
        None => env::current_exe()
            .map_err(|e| E::rt_at("current_exe", e))?
            .to_str()
            .ok_or_else(|| E::usage("stury: executable path is not valid UTF-8"))?
            .to_owned(),
    };
    let driver_cmd = format_driver_command(&bin_path)?;
    let (block, skipped) = build_managed_block(&formats, driver_name, &user_rules);
    if !skipped.is_empty() {
        let mut se = io::stderr().lock();
        let _ = writeln!(
            se,
            "stury: warning: preserved existing user merge rule(s) for: {}",
            skipped.join(", ")
        );
    }

    let mut updated = remainder;
    if !updated.is_empty() && !updated.ends_with('\n') {
        updated.push('\n');
    }
    if !updated.is_empty() {
        updated.push('\n');
    }
    updated.push_str(&block);

    let wt_cfg_note = scope != InstallScope::Global
        && git_stdout_trimmed(&["config", "--local", "--get", "extensions.worktreeConfig"])?
            .is_some_and(|v| v.eq_ignore_ascii_case("true"));

    let cfg_flag = if scope == InstallScope::Global {
        "--global"
    } else {
        "--local"
    };
    if o.merge_dry_run {
        let mut out = io::stdout().lock();
        if wt_cfg_note {
            let _ = writeln!(
                out,
                "# note: extensions.worktreeConfig is enabled; config uses --local (shared repo config)"
            );
        }
        if needs_global_attr_cfg {
            let _ = writeln!(
                out,
                "git config --global core.attributesFile {}",
                posix_single_quote(&attr_path.display().to_string())
            );
        }
        let _ = writeln!(
            out,
            "git config {cfg_flag} merge.{driver_name}.name {}",
            posix_single_quote(DRIVER_DISPLAY_NAME)
        );
        let _ = writeln!(
            out,
            "git config {cfg_flag} merge.{driver_name}.driver {}",
            posix_single_quote(&driver_cmd)
        );
        let _ = writeln!(out, "# attributes file: {}", attr_path.display());
        let _ = write!(out, "{block}");
        return Ok(RunExit::Code(EXIT_OK));
    }

    if wt_cfg_note {
        let _ = writeln!(
            io::stderr().lock(),
            "stury: note: extensions.worktreeConfig is enabled; writing driver config to --local"
        );
    }
    write_attributes_atomic(&attr_path, &updated, mode_flag)?;
    if needs_global_attr_cfg {
        set_git_config(
            InstallScope::Global,
            "core.attributesFile",
            &attr_path.display().to_string(),
        )?;
    }
    set_git_config(
        scope,
        &format!("merge.{driver_name}.name"),
        DRIVER_DISPLAY_NAME,
    )?;
    set_git_config(scope, &format!("merge.{driver_name}.driver"), &driver_cmd)?;

    let mut out = io::stdout().lock();
    let _ = writeln!(
        out,
        "stury: installed git merge driver '{driver_name}' ({}) into {}",
        formats.join(", "),
        attr_path.display()
    );
    Ok(RunExit::Code(EXIT_OK))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strip_verbatim_unc_before_plain() {
        assert_eq!(
            strip_verbatim_for_shell(r"\\?\UNC\server\share\stury.exe"),
            r"//server\share\stury.exe"
        );
        assert_eq!(
            strip_verbatim_for_shell(r"\\?\C:\Program Files\stury\stury.exe"),
            r"C:\Program Files\stury\stury.exe"
        );
        assert_eq!(
            strip_verbatim_for_shell("/usr/local/bin/stury"),
            "/usr/local/bin/stury"
        );
    }

    #[test]
    fn driver_command_omits_percent_p_and_single_quotes() {
        let cmd = format_driver_command("/opt/my 'dir'/stury").unwrap();
        assert_eq!(
            cmd,
            "'/opt/my '\\''dir'\\''/stury' merge --git --diff3 \"%O\" \"%A\" \"%B\""
        );
        assert!(!cmd.contains("%P"));
        assert!(format_driver_command("/tmp/bad\nbin").is_err());
        assert!(format_driver_command("/tmp/bad\0bin").is_err());
    }

    #[test]
    fn json_dialect_widening_and_incompat_error() {
        let j = b"{\"a\": 1}";
        let jc = b"{\n  // c\n  \"a\": 1\n}";
        let j5 = b"{ a: 1, }";
        assert_eq!(sniff_merge_format(j, jc, j).unwrap(), F::Jsonc);
        assert_eq!(sniff_merge_format(j, jc, j5).unwrap(), F::Json5);
        assert_eq!(sniff_merge_format(j, b"", jc).unwrap(), F::Jsonc);
        let err = sniff_merge_format(j, b"key: value\n", j).unwrap_err();
        assert_eq!(err.exit_code, super::super::diag::EXIT_USAGE);
    }

    #[test]
    fn managed_block_preserves_user_rules_and_excludes_ooxml() {
        let orig = "*.json merge=custom\n*.md text\n";
        let (rem, user_rules, removed) = split_managed_block(orig);
        assert!(!removed);
        assert!(user_rules.contains("*.json"));
        let formats = vec!["json".into(), "xml".into(), "lua".into()];
        let (block, skipped) = build_managed_block(&formats, "stury", &user_rules);
        assert_eq!(skipped, vec!["*.json"]);
        assert!(!block.contains("*.json merge="));
        assert!(block.contains("*.xml merge=stury"));
        assert!(block.contains("*.lua merge=stury"));
        assert!(block.contains("*.docx -merge"));
        assert!(block.contains("[Content_Types].xml -merge"));
        let combined = format!("{rem}{block}");
        let (after, _, removed_after) = split_managed_block(&combined);
        assert!(removed_after);
        assert_eq!(after, orig);
    }

    #[test]
    fn managed_block_keeps_unterminated_lines_and_handles_merge_and_bang_merge() {
        let unterminated = "*.toml text\n\n# >>> stury merge driver >>>\n*.yaml merge=custom\n*.ini merge\n*.cfg !merge\n";
        let (rem, user_rules, removed) = split_managed_block(unterminated);
        assert!(!removed);
        assert_eq!(rem, unterminated);
        assert!(user_rules.contains("*.yaml"));
        assert!(user_rules.contains("*.ini"));
        assert!(user_rules.contains("*.cfg"));

        // Orphan sentinels with CRLF or missing trailing newline must report removed_block = false.
        let orphan_end = "*.toml text\r\n# <<< stury merge driver <<<";
        assert!(!split_managed_block(orphan_end).2);
        let orphan_start = "*.toml text\r\n# >>> stury merge driver >>>\r\n*.yaml text";
        assert!(!split_managed_block(orphan_start).2);
    }

    #[test]
    fn managed_block_flushes_unterminated_before_new_block() {
        let content = concat!(
            "*.toml text\n",
            "\n",
            "# >>> stury merge driver >>>\n",
            "*.yaml merge=custom\n",
            "*.ini text\n",
            "\n",
            "# >>> stury merge driver >>>\n",
            "*.json merge=stury\n",
            "# <<< stury merge driver <<<\n",
        );
        let (rem, user_rules, removed) = split_managed_block(content);
        assert!(removed);
        assert_eq!(
            rem,
            "*.toml text\n\n# >>> stury merge driver >>>\n*.yaml merge=custom\n*.ini text\n"
        );
        assert!(user_rules.contains("*.yaml"));
        assert!(!user_rules.contains("*.json"));
    }

    #[test]
    fn detects_ooxml_strict_namespace_marker() {
        let strict = br#"<document xmlns="http://purl.oclc.org/ooxml/wordprocessingml/main"/>"#;
        assert!(has_ooxml_or_odf_markers(strict));
        let err = check_git_merge_buffer("doc.xml", strict, Some(F::Xml)).unwrap_err();
        assert_eq!(err.exit_code, super::super::diag::EXIT_USAGE);
    }

    #[test]
    fn hard_refuses_ooxml_and_non_cst_formats() {
        for bad in [
            "xlsx", "docx", "pptx", "ods", "odt", "odp", "csv", "parquet",
        ] {
            assert!(format_patterns(bad).is_err(), "expected refusal for {bad}");
        }
    }

    #[test]
    fn xml_and_lua_conflict_markers_and_duplicate_key_guard() {
        use stury::ops::diff::{ConflictStrategy, MergeOptions, MergeResult, merge_cst};

        let mopts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            diff3: true,
            guard_duplicate_keys: true,
            ..Default::default()
        };

        // XML conflict markers
        let xb = br#"<cfg><host>a</host></cfg>"#;
        let xo = br#"<cfg><host>b</host></cfg>"#;
        let xt = br#"<cfg><host>c</host></cfg>"#;
        match merge_cst(xb, xo, xt, F::Xml, &mopts).unwrap() {
            MergeResult::Conflicts { output, conflicts } => {
                assert!(!conflicts.is_empty());
                let s = String::from_utf8(output).unwrap();
                assert!(s.contains("<<<<<<<"), "{s}");
                assert!(s.contains("|||||||"), "{s}");
                assert!(s.contains(">>>>>>>"), "{s}");
            }
            MergeResult::Clean(_) => panic!("expected XML conflict markers"),
        }

        // Lua conflict markers
        let lb = b"return { host = \"a\" }\n";
        let lo = b"return { host = \"b\" }\n";
        let lt = b"return { host = \"c\" }\n";
        match merge_cst(lb, lo, lt, F::Lua, &mopts).unwrap() {
            MergeResult::Conflicts { output, conflicts } => {
                assert!(!conflicts.is_empty());
                let s = String::from_utf8(output).unwrap();
                assert!(s.contains("<<<<<<<"), "{s}");
                assert!(s.contains(">>>>>>>"), "{s}");
            }
            MergeResult::Clean(_) => panic!("expected Lua conflict markers"),
        }

        // Duplicate-key guard on Lua table
        let ldup = b"return { host = \"a\", host = \"b\" }\n";
        assert!(merge_cst(lb, ldup, lt, F::Lua, &mopts).is_err());

        // Duplicate-key guard on JSON object
        let jb = br#"{"a": 1}"#;
        let jdup = br#"{"a": 1, "a": 2}"#;
        let jt = br#"{"a": 3}"#;
        assert!(merge_cst(jb, jdup, jt, F::Json, &mopts).is_err());
    }
}
