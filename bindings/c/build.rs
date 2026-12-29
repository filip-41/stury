//! Linker metadata for `libstury_c` (`install_name`, `SONAME`, and Windows `.def` exports).

use std::env;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    let target_family = env::var("CARGO_CFG_TARGET_FAMILY").unwrap_or_default();

    if target_os == "macos" {
        println!("cargo:rustc-cdylib-link-arg=-Wl,-install_name,@rpath/libstury_c.1.dylib");
    } else if target_os == "windows" && target_env == "msvc" {
        let manifest_dir =
            PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR must be set"));
        let def_path = manifest_dir.join("stury.def");
        println!("cargo:rerun-if-changed=stury.def");
        println!("cargo:rustc-cdylib-link-arg=/DEF:{}", def_path.display());
    } else if target_family == "unix"
        && !matches!(target_os.as_str(), "ios" | "tvos" | "watchos" | "visionos")
    {
        println!("cargo:rustc-cdylib-link-arg=-Wl,-soname,libstury_c.so.1");
    }
}
