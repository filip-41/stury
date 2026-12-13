use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::SystemTime;

fn emit_rerun_tree(dir: &Path) {
    println!("cargo:rerun-if-changed={}", dir.display());
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            emit_rerun_tree(&path);
        } else {
            println!("cargo:rerun-if-changed={}", path.display());
        }
    }
}

fn newest_mtime(path: &Path) -> Option<SystemTime> {
    let meta = std::fs::metadata(path).ok()?;
    if meta.is_file() {
        return meta.modified().ok();
    }
    if !meta.is_dir() {
        return None;
    }
    let mut newest: Option<SystemTime> = None;
    let Ok(entries) = std::fs::read_dir(path) else {
        return None;
    };
    for entry in entries.flatten() {
        if let Some(t) = newest_mtime(&entry.path()) {
            newest = Some(match newest {
                Some(prev) if prev >= t => prev,
                _ => t,
            });
        }
    }
    newest
}

fn is_lib_stale(lib_path: &Path, inputs: &[&Path]) -> bool {
    let Ok(lib_meta) = std::fs::metadata(lib_path) else {
        return true;
    };
    let Ok(lib_mtime) = lib_meta.modified() else {
        return true;
    };
    for input in inputs {
        if let Some(src_mtime) = newest_mtime(input)
            && src_mtime > lib_mtime
        {
            return true;
        }
    }
    false
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let ui_dist = manifest_dir.join("ui").join("dist");
    let _ = std::fs::create_dir_all(&ui_dist);
    emit_rerun_tree(&ui_dist);

    let repo_root = manifest_dir
        .parent()
        .expect("hub/ should live inside the stury repository");

    let capi_dir = repo_root.join("src").join("capi");
    let refusal_odin = repo_root.join("src").join("engine").join("refusal.odin");
    emit_rerun_tree(&capi_dir);
    if refusal_odin.exists() {
        println!("cargo:rerun-if-changed={}", refusal_odin.display());
    }

    let custom_lib_dir = env::var("STURY_LIB_DIR")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    let lib_dir = custom_lib_dir
        .clone()
        .unwrap_or_else(|| repo_root.join("build").join("capi"));

    let lib_file = if cfg!(target_os = "windows") {
        "stury.lib"
    } else {
        "libstury.a"
    };
    let lib_path = lib_dir.join(lib_file);

    let needs_build = if custom_lib_dir.is_none() {
        !lib_path.exists() || is_lib_stale(&lib_path, &[&capi_dir, &refusal_odin])
    } else {
        !lib_path.exists()
    };

    if needs_build {
        let mut cmd = Command::new("make");
        cmd.arg("-C").arg(repo_root).arg("build-capi-static");
        if let Ok(odin) = env::var("ODIN") {
            cmd.arg(format!("ODIN={odin}"));
        }
        let status = cmd
            .status()
            .expect("failed to invoke make build-capi-static");
        if !status.success() {
            panic!("make build-capi-static failed (set STURY_LIB_DIR or ODIN if needed)");
        }
    }

    println!("cargo:rerun-if-env-changed=STURY_LIB_DIR");
    println!("cargo:rerun-if-env-changed=ODIN");
    println!("cargo:rerun-if-changed={}", lib_path.display());
    println!("cargo:rustc-link-search=native={}", lib_dir.display());
    println!("cargo:rustc-link-lib=static=stury");

    #[cfg(target_os = "macos")]
    {
        println!("cargo:rustc-link-arg=-Wl,-dead_strip");
    }

    #[cfg(target_os = "linux")]
    {
        println!("cargo:rustc-link-lib=dylib=m");
        println!("cargo:rustc-link-lib=dylib=pthread");
        println!("cargo:rustc-link-arg=-Wl,--gc-sections");
    }

    #[cfg(target_os = "windows")]
    {
        println!("cargo:rustc-link-lib=dylib=kernel32");
    }
}
