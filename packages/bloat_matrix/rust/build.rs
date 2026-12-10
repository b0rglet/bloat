//! Link settings the library needs on every build, including the dnix
//! source builds, whose Rust flags dnix sets itself. Both keep Apple's linker
//! from linking the same inputs differently from one link to the next.

use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo::rerun-if-changed=build.rs");
    println!("cargo::rerun-if-env-changed=CC");
    println!("cargo::rerun-if-env-changed=DEVELOPER_DIR");
    if env::var("CARGO_CFG_TARGET_VENDOR").as_deref() != Ok("apple") {
        return;
    }
    // WebRTC's Objective-C code calls through selector stubs and objc2 calls
    // objc_msgSend directly. With the default fast stubs, the linker gives
    // objc_msgSend two GOT entries and picks which one the selector stubs load
    // differently from link to link. Small stubs branch to the one
    // objc_msgSend stub instead, which costs WebRTC's Objective-C messages one
    // branch each.
    println!("cargo::rustc-link-arg-cdylib=-Wl,-objc_stubs_small");
    // C code (zstd, aws-lc, webrtc-sys's bridge) probes large stack frames
    // through ___chkstk_darwin, which libSystem exports and the clang runtime
    // webrtc-sys links also defines. The linker took one or the other in
    // about one link in twenty. Objects on the command line always win, so
    // linking the runtime's stack probe objects directly settles it.
    for object in stack_probe_objects() {
        println!("cargo::rustc-link-arg-cdylib={}", object.display());
    }
}

/// The clang runtime's two stack probe objects for the target, extracted from
/// the archive webrtc-sys links (the same Xcode's).
fn stack_probe_objects() -> Vec<PathBuf> {
    let os = env::var("CARGO_CFG_TARGET_OS").unwrap();
    let abi = env::var("CARGO_CFG_TARGET_ABI").unwrap_or_default();
    let runtime = match (os.as_str(), abi.as_str()) {
        ("macos", _) => "osx",
        ("ios", "sim") => "iossim",
        ("ios", _) => "ios",
        _ => panic!("no clang runtime is known for {os} ({abi})"),
    };
    let arch = match env::var("CARGO_CFG_TARGET_ARCH").unwrap().as_str() {
        "aarch64" => "arm64",
        "x86_64" => "x86_64",
        other => panic!("no clang runtime slice is known for {other}"),
    };
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let cc = env::var("CC").unwrap_or_else(|_| "cc".to_owned());
    let resources = run(Command::new(cc).arg("-print-resource-dir"));
    let archive = format!("{}/lib/darwin/libclang_rt.{runtime}.a", resources.trim());
    let thin = out.join(format!("libclang_rt.{runtime}.{arch}.a"));
    run(Command::new("lipo")
        .arg(&archive)
        .args(["-thin", arch, "-output"])
        .arg(&thin));
    let members = ["chkstk_darwin.S.o", "chkstk_darwin2.S.o"];
    run(Command::new("ar")
        .arg("-x")
        .arg(&thin)
        .args(members)
        .current_dir(&out));
    members.iter().map(|member| out.join(member)).collect()
}

fn run(command: &mut Command) -> String {
    let output = command
        .output()
        .unwrap_or_else(|error| panic!("{command:?} did not start: {error}"));
    assert!(
        output.status.success(),
        "{command:?} failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}
