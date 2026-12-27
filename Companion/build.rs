// Puts the NewExplorer app icon into newexplorer-companion.exe on Windows (resource 1, used by the tray
// and the desktop window too). Other targets build without it.
fn main() {
    println!("cargo:rerun-if-env-changed=NX_BUILD_SUFFIX");
    let mut name = std::env::var("CARGO_PKG_VERSION").unwrap();
    if let Ok(code) = std::env::var("NX_BUILD_SUFFIX") {
        assert!(code.len() <= 40 && code.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'));
        name.push('.');
        name.push_str(&code);
    }
    println!("cargo:rustc-env=NX_BUILD_NAME={name}");
    println!("cargo:rerun-if-changed=assets/companion.rc");
    println!("cargo:rerun-if-changed=assets/newexplorer.ico");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let result = embed_resource::compile("assets/companion.rc", embed_resource::NONE);
    if cfg!(windows) {
        // A Windows build must carry the icon.
        result.manifest_required().unwrap();
    } else {
        // Cross-checking from another system may have no resource compiler.
        result.manifest_optional().unwrap();
    }
}
