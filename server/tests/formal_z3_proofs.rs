use std::path::PathBuf;
use std::process::Command;

#[test]
fn formal_z3_invariants_all_proven_unsat() {
    let script = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("scripts")
        .join("verify_invariants_z3.py");
    assert!(
        script.exists(),
        "Z3 verification script missing at {}",
        script.display()
    );
    let output = Command::new("python3")
        .arg(&script)
        .output()
        .expect("failed to execute python3 scripts/verify_invariants_z3.py");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "Z3 formal verification failed (status {:?}):\nSTDOUT:\n{}\nSTDERR:\n{}",
        output.status.code(),
        stdout,
        stderr
    );
    assert!(
        stdout.contains("All 12 theorem families formally verified."),
        "unexpected Z3 output:\n{}",
        stdout
    );
}
