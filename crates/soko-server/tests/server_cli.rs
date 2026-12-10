use std::process::Command;

fn soko() -> Command {
    Command::new(env!("CARGO_BIN_EXE_soko-server"))
}

#[test]
fn help_uses_server_binary_name() {
    let output = soko().arg("--help").output().expect("run server help");
    assert!(output.status.success());
    assert!(String::from_utf8_lossy(&output.stdout).contains("soko-server"));
}

#[test]
fn invalid_phase_two_options_exit_two() {
    for args in [
        vec!["compact", "--min-dead-ratio", "0"],
        vec!["serve", "--tls-cert", "cert"],
        vec!["serve", "--tls-key", "key"],
        vec!["serve", "--segment-max-bytes", "0"],
        vec!["serve", "--graphql-max-object-bytes", "0"],
        vec!["serve", "--graphql-max-object-bytes", "16777217"],
        vec!["serve", "--compact-dead-ratio", "0"],
    ] {
        let output = soko().args(args).output().expect("run soko");
        assert_eq!(
            output.status.code(),
            Some(2),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}

#[test]
fn graphql_cli_value_overrides_toml_before_validation() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let config = dir.path().join("server.toml");
    std::fs::write(&config, "graphql_max_object_bytes = 0\n").expect("write configuration");
    let output = soko()
        .arg("serve")
        .arg("--config")
        .arg(&config)
        .args([
            "--graphql-max-object-bytes",
            "1",
            "--segment-max-bytes",
            "0",
        ])
        .output()
        .expect("run server");
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("segment_max_bytes"));

    std::fs::write(&config, "graphql_max_object_bytes = 1\n").expect("write configuration");
    let output = soko()
        .arg("serve")
        .arg("--config")
        .arg(&config)
        .args(["--graphql-max-object-bytes", "0"])
        .output()
        .expect("run server");
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("graphql_max_object_bytes"));
}

#[test]
fn generated_key_is_valid_toml() {
    let output = soko()
        .args([
            "key",
            "generate",
            "--caps",
            "read,write",
            "--buckets",
            "photos",
        ])
        .output()
        .expect("run soko");
    assert!(output.status.success());
    let value: toml::Value =
        toml::from_str(std::str::from_utf8(&output.stdout).expect("UTF-8")).expect("TOML");
    let key = &value["keys"][0];
    assert_eq!(key["caps"].as_array().expect("caps").len(), 2);
    assert_eq!(key["buckets"][0].as_str(), Some("photos"));
    assert!(
        !key["secret_access_key"]
            .as_str()
            .expect("secret")
            .is_empty()
    );
}

#[test]
fn bucket_and_maintenance_commands_work() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let path = dir.path().to_str().expect("path");
    for args in [
        vec!["bucket", "create", "photos"],
        vec!["bucket", "list"],
        vec!["gc"],
        vec!["compact"],
        vec!["verify"],
        vec!["bucket", "delete", "photos"],
    ] {
        let output = soko()
            .args(["--data-dir", path])
            .args(&args)
            .output()
            .expect("run soko");
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        if args == ["bucket", "list"] {
            assert!(String::from_utf8_lossy(&output.stdout).contains("photos"));
        }
    }
}
