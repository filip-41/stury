//! End-to-end integration tests for `stury merge --install-git`, `--uninstall-git`,
//! and hardened `stury merge --git`.

use std::fs;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_stury")
}

struct TempDir(PathBuf);

impl TempDir {
    fn new(tag: &str) -> Self {
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let id = SEQ.fetch_add(1, Ordering::Relaxed);
        let dir =
            std::env::temp_dir().join(format!("stury-merge-git-{tag}-{}-{id}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        Self(dir)
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.0.join(rel)
    }

    fn write(&self, rel: &str, data: impl AsRef<[u8]>) -> PathBuf {
        let p = self.path(rel);
        if let Some(parent) = p.parent() {
            fs::create_dir_all(parent).expect("create parent dirs");
        }
        fs::write(&p, data.as_ref()).expect("write fixture");
        p
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn run_stury(cwd: Option<&PathBuf>, args: &[&str]) -> Output {
    let mut cmd = Command::new(bin());
    if let Some(dir) = cwd {
        cmd.current_dir(dir);
    }
    cmd.args(args)
        .env_remove("STURY_CONFIG")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    cmd.output().expect("run stury")
}

fn run_git(cwd: &PathBuf, args: &[&str]) -> Output {
    Command::new("git")
        .current_dir(cwd)
        .args(args)
        .env("GIT_AUTHOR_NAME", "Test")
        .env("GIT_AUTHOR_EMAIL", "test@example.com")
        .env("GIT_COMMITTER_NAME", "Test")
        .env("GIT_COMMITTER_EMAIL", "test@example.com")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .expect("run git")
}

#[test]
fn merge_install_git_dry_run_install_uninstall_and_preserves_user_rules() {
    let tmp = TempDir::new("install");
    let repo = tmp.path("repo");
    fs::create_dir_all(&repo).unwrap();
    assert!(run_git(&repo, &["init", "-b", "main"]).status.success());

    // Pre-seed a user rule in .git/info/attributes.
    let info_attr = repo.join(".git").join("info").join("attributes");
    fs::create_dir_all(info_attr.parent().unwrap()).unwrap();
    fs::write(&info_attr, "*.json merge=custom\n*.md text\n").unwrap();

    // --dry-run does not mutate files or git config.
    let dry = run_stury(
        Some(&repo),
        &[
            "merge",
            "--install-git",
            "--dry-run",
            "--enable-xml",
            "--enable-lua",
        ],
    );
    assert_eq!(
        dry.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&dry.stderr)
    );
    let dry_out = String::from_utf8(dry.stdout).unwrap();
    assert!(dry_out.contains("merge.stury.driver"), "{dry_out}");
    assert!(!dry_out.contains("%P"), "driver must omit %P: {dry_out}");
    assert!(dry_out.contains("\"%O\" \"%A\" \"%B\""), "{dry_out}");
    assert!(dry_out.contains("*.docx -merge"), "{dry_out}");
    assert!(dry_out.contains("*.lua merge=stury"), "{dry_out}");
    assert_eq!(
        fs::read_to_string(&info_attr).unwrap(),
        "*.json merge=custom\n*.md text\n"
    );

    // Real install preserves user *.json rule and adds managed block.
    let inst = run_stury(
        Some(&repo),
        &["merge", "--install-git", "--enable-xml", "--enable-lua"],
    );
    assert_eq!(
        inst.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&inst.stderr)
    );
    let inst_err = String::from_utf8_lossy(&inst.stderr);
    assert!(
        inst_err.contains("*.json"),
        "expected warning for preserved rule: {inst_err}"
    );
    let content = fs::read_to_string(&info_attr).unwrap();
    assert!(content.contains("*.json merge=custom"), "{content}");
    assert!(content.contains("*.yaml merge=stury"), "{content}");
    assert!(content.contains("*.xml merge=stury"), "{content}");
    assert!(content.contains("*.docx -merge"), "{content}");
    assert!(content.contains("*.lua merge=stury"), "{content}");

    let drv = run_git(&repo, &["config", "--local", "--get", "merge.stury.driver"]);
    assert!(drv.status.success());
    let drv_s = String::from_utf8(drv.stdout).unwrap();
    assert!(!drv_s.contains("%P"), "{drv_s}");
    assert!(
        drv_s.contains("merge --git --diff3 \"%O\" \"%A\" \"%B\""),
        "{drv_s}"
    );

    // Uninstall strips managed block and removes git config section.
    let un = run_stury(Some(&repo), &["merge", "--uninstall-git"]);
    assert_eq!(
        un.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&un.stderr)
    );
    let after = fs::read_to_string(&info_attr).unwrap();
    assert_eq!(after, "*.json merge=custom\n*.md text\n");
    let drv_after = run_git(&repo, &["config", "--local", "--get", "merge.stury.driver"]);
    assert!(!drv_after.status.success());
}

#[test]
fn merge_install_git_works_in_linked_worktree() {
    let tmp = TempDir::new("worktree");
    let repo = tmp.path("repo");
    let wt = tmp.path("wt");
    fs::create_dir_all(&repo).unwrap();
    assert!(run_git(&repo, &["init", "-b", "main"]).status.success());
    tmp.write("repo/README.md", "hi\n");
    assert!(run_git(&repo, &["add", "."]).status.success());
    assert!(run_git(&repo, &["commit", "-m", "init"]).status.success());
    assert!(
        run_git(
            &repo,
            &["worktree", "add", "-b", "feat", wt.to_str().unwrap()]
        )
        .status
        .success()
    );

    let inst = run_stury(Some(&wt), &["merge", "--install-git"]);
    assert_eq!(
        inst.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&inst.stderr)
    );
    let attr_path_out = run_git(&wt, &["rev-parse", "--git-path", "info/attributes"]);
    assert!(attr_path_out.status.success());
    let attr_path_str = String::from_utf8(attr_path_out.stdout).unwrap();
    let attr_path = wt.join(attr_path_str.trim());
    let attr = fs::read_to_string(&attr_path).unwrap();
    assert!(attr.contains("*.json merge=stury"), "{attr}");
}

#[cfg(unix)]
#[test]
fn merge_install_git_refuses_symlink_attributes_file() {
    use std::os::unix::fs::symlink;

    let tmp = TempDir::new("symlink");
    let repo = tmp.path("repo");
    fs::create_dir_all(&repo).unwrap();
    assert!(run_git(&repo, &["init", "-b", "main"]).status.success());
    let victim = tmp.write("victim.txt", "do-not-touch\n");
    let repo_attr = repo.join(".gitattributes");
    symlink(&victim, &repo_attr).unwrap();

    let out = run_stury(
        Some(&repo),
        &["merge", "--install-git", "--repo-attributes"],
    );
    assert_ne!(out.status.code(), Some(0));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("symlink"), "{err}");
    assert_eq!(fs::read_to_string(&victim).unwrap(), "do-not-touch\n");
}

#[test]
fn merge_git_hardening_refuses_zip_ooxml_and_compressed_and_widens_json() {
    let tmp = TempDir::new("harden");

    // 1. Refuse .docx extension on any of the three inputs with exit 2.
    let ok = tmp.write("ok.json", r#"{"a":1}"#);
    let docx = tmp.write("doc.docx", b"PK\x03\x04fake");
    for args in [
        vec![
            "merge",
            "--git",
            docx.to_str().unwrap(),
            ok.to_str().unwrap(),
            ok.to_str().unwrap(),
        ],
        vec![
            "merge",
            "--git",
            ok.to_str().unwrap(),
            docx.to_str().unwrap(),
            ok.to_str().unwrap(),
        ],
        vec![
            "merge",
            "--git",
            ok.to_str().unwrap(),
            ok.to_str().unwrap(),
            docx.to_str().unwrap(),
        ],
    ] {
        let out = run_stury(None, &args);
        assert_eq!(
            out.status.code(),
            Some(2),
            "args={args:?} stderr={}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    // 2. Refuse ZIP magic even without packaged extension on THEIRS input.
    let zip_noext = tmp.write("blob.dat", b"PK\x03\x04\x14\x00\x00\x00");
    let out = run_stury(
        None,
        &[
            "merge",
            "--git",
            ok.to_str().unwrap(),
            ok.to_str().unwrap(),
            zip_noext.to_str().unwrap(),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(2),
        "stderr={}",
        String::from_utf8_lossy(&out.stderr)
    );

    // 3. Refuse OOXML marker XML under --git.
    let ooxml_xml = tmp.write(
        "sheet.xml",
        br#"<?xml version="1.0"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>"#,
    );
    let out = run_stury(
        None,
        &[
            "merge",
            "--git",
            ooxml_xml.to_str().unwrap(),
            ooxml_xml.to_str().unwrap(),
            ooxml_xml.to_str().unwrap(),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(2),
        "stderr={}",
        String::from_utf8_lossy(&out.stderr)
    );

    // 4. Refuse compressed input on BASE or THEIRS pre-decompression.
    let gz = tmp.write("a.json.gz", b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff");
    let out = run_stury(
        None,
        &[
            "merge",
            "--git",
            gz.to_str().unwrap(),
            ok.to_str().unwrap(),
            ok.to_str().unwrap(),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(2),
        "stderr={}",
        String::from_utf8_lossy(&out.stderr)
    );

    // 5. Extensionless 3-buffer sniffing widens Json + Jsonc -> Jsonc cleanly.
    let b = tmp.write("base", b"{\n  \"a\": 1,\n  \"b\": 2\n}\n");
    let o = tmp.write(
        "ours",
        b"{\n  // our comment\n  \"a\": 10,\n  \"b\": 2\n}\n",
    );
    let t = tmp.write("theirs", b"{\n  \"a\": 1,\n  \"b\": 20\n}\n");
    let out = run_stury(
        None,
        &[
            "merge",
            "--git",
            "--diff3",
            b.to_str().unwrap(),
            o.to_str().unwrap(),
            t.to_str().unwrap(),
        ],
    );
    assert_eq!(
        out.status.code(),
        Some(0),
        "stderr={}",
        String::from_utf8_lossy(&out.stderr)
    );
    let merged = fs::read_to_string(&o).unwrap();
    assert!(merged.contains("// our comment"), "{merged}");
    assert!(merged.contains("\"a\": 10"), "{merged}");
    assert!(merged.contains("\"b\": 20"), "{merged}");
}
