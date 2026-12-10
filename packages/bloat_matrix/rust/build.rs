//! Link settings the library needs on every build, including the dnix
//! source builds, whose Rust flags dnix sets itself.

fn main() {
    println!("cargo::rerun-if-changed=build.rs");
    // WebRTC's Objective-C code calls through selector stubs and objc2 calls
    // objc_msgSend directly. With the default fast stubs, Apple's linker gives
    // objc_msgSend two GOT entries and picks which one the selector stubs load
    // differently from link to link, so the library's bytes change. Small
    // stubs branch to the one objc_msgSend stub instead, which costs WebRTC's
    // Objective-C messages one branch each.
    if std::env::var("CARGO_CFG_TARGET_VENDOR").as_deref() == Ok("apple") {
        println!("cargo::rustc-link-arg-cdylib=-Wl,-objc_stubs_small");
    }
}
