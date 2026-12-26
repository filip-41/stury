fn main() {
    println!("cargo:rerun-if-changed=vendor/yyjson/yyjson.h");
    println!("cargo:rerun-if-changed=vendor/yyjson/yyjson.c");
    println!("cargo:rerun-if-changed=vendor/yyjson/shim.c");

    cc::Build::new()
        .include("vendor/yyjson")
        .define("YYJSON_DISABLE_WRITER", "1")
        .define("YYJSON_DISABLE_UTILS", "1")
        .file("vendor/yyjson/yyjson.c")
        .file("vendor/yyjson/shim.c")
        .opt_level(3)
        .warnings(false)
        .compile("yyjson_peer");
}
