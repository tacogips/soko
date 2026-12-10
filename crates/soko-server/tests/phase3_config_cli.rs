use std::{fs, process::Command};

use soko_server::config::{ServerConfig, parse_io_engine, parse_read_hint};
use soko_storage::{IoEngineMode, ReadHintPolicy};

fn soko() -> Command {
    Command::new(env!("CARGO_BIN_EXE_soko-server"))
}

#[test]
fn phase3_defaults_match_specification() {
    let defaults = ServerConfig::default();
    assert_eq!(defaults.tail_cache_bytes, 0);
    assert_eq!(defaults.tail_cache_max_slice, 262_144);
    assert_eq!(defaults.read_hint, ReadHintPolicy::Auto);
    assert_eq!(defaults.io_engine, IoEngineMode::Auto);
    defaults.validate().expect("default config must be valid");
}

#[test]
fn parsers_accept_valid_values_and_reject_invalid() {
    assert_eq!(parse_read_hint("auto").unwrap(), ReadHintPolicy::Auto);
    assert_eq!(
        parse_read_hint("sequential").unwrap(),
        ReadHintPolicy::Sequential
    );
    assert_eq!(parse_read_hint("random").unwrap(), ReadHintPolicy::Random);
    assert_eq!(parse_read_hint("off").unwrap(), ReadHintPolicy::Off);
    assert!(parse_read_hint("fast").is_err());

    assert_eq!(parse_io_engine("auto").unwrap(), IoEngineMode::Auto);
    assert_eq!(parse_io_engine("pread").unwrap(), IoEngineMode::Pread);
    assert_eq!(parse_io_engine("io_uring").unwrap(), IoEngineMode::IoUring);
    assert!(parse_io_engine("epoll").is_err());
}

#[test]
fn toml_parses_valid_phase3_fields_and_rejects_invalid() {
    for (hint_str, expected_hint) in [
        ("auto", ReadHintPolicy::Auto),
        ("sequential", ReadHintPolicy::Sequential),
        ("random", ReadHintPolicy::Random),
        ("off", ReadHintPolicy::Off),
    ] {
        for (engine_str, expected_engine) in
            [("auto", IoEngineMode::Auto), ("pread", IoEngineMode::Pread)]
        {
            let input = format!(
                r#"
tail_cache_bytes = 67108864
tail_cache_max_slice = 131072
read_hint = "{hint_str}"
io_engine = "{engine_str}"
"#
            );
            let cfg = ServerConfig::from_toml(&input).expect("valid TOML");
            cfg.validate().expect("valid config");
            assert_eq!(cfg.tail_cache_bytes, 67_108_864);
            assert_eq!(cfg.tail_cache_max_slice, 131_072);
            assert_eq!(cfg.read_hint, expected_hint);
            assert_eq!(cfg.io_engine, expected_engine);
        }
    }

    assert!(ServerConfig::from_toml(r#"read_hint = "fast""#).is_err());
    assert!(ServerConfig::from_toml(r#"io_engine = "epoll""#).is_err());
    assert!(ServerConfig::from_toml(r#"unknown_phase3_key = 1"#).is_err());
}

#[test]
fn validate_checks_tail_cache_max_slice_bounds() {
    let mut cfg = ServerConfig {
        tail_cache_max_slice: 1,
        ..Default::default()
    };
    assert!(cfg.validate().is_ok());

    cfg.tail_cache_max_slice = u64::from(u32::MAX);
    assert!(cfg.validate().is_ok());

    cfg.tail_cache_max_slice = 0;
    assert!(cfg.validate().is_err());

    cfg.tail_cache_max_slice = u64::from(u32::MAX) + 1;
    assert!(cfg.validate().is_err());
}

#[cfg(not(all(target_os = "linux", feature = "io-uring")))]
#[test]
fn validate_rejects_io_uring_when_unsupported() {
    let cfg = ServerConfig::from_toml(r#"io_engine = "io_uring""#)
        .expect("TOML parses io_engine = io_uring");
    let err = cfg
        .validate()
        .expect_err("io_uring must fail validation on unsupported builds");
    let msg = format!("{err:#}");
    assert!(
        msg.contains("io_uring"),
        "expected io_uring diagnostic, got: {msg}"
    );
}

#[test]
fn cli_rejects_invalid_phase3_flag_values_with_exit_code_2() {
    let too_large = (u64::from(u32::MAX) + 1).to_string();
    for args in [
        vec!["serve", "--tail-cache-max-slice", "0"],
        vec!["serve", "--tail-cache-max-slice", too_large.as_str()],
        vec!["serve", "--read-hint", "invalid"],
        vec!["serve", "--io-engine", "invalid"],
    ] {
        let output = soko().args(&args).output().expect("run soko");
        assert_eq!(
            output.status.code(),
            Some(2),
            "args={args:?}, stderr={}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}

#[test]
fn cli_flag_overrides_toml_tail_cache_max_slice() {
    let dir = tempfile::tempdir().expect("tempdir");
    let toml_path = dir.path().join("soko.toml");
    fs::write(&toml_path, "tail_cache_max_slice = 4096\n").expect("write toml");

    let output = soko()
        .args([
            "serve",
            "--config",
            toml_path.to_str().expect("utf8 path"),
            "--tail-cache-max-slice",
            "0",
        ])
        .output()
        .expect("run soko");
    assert_eq!(
        output.status.code(),
        Some(2),
        "stderr={}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[cfg(not(all(target_os = "linux", feature = "io-uring")))]
#[test]
fn cli_rejects_io_uring_via_flag_and_toml_with_exit_code_2() {
    let output = soko()
        .args(["serve", "--io-engine", "io_uring"])
        .output()
        .expect("run soko");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(2), "stderr={stderr}");
    assert!(
        stderr.contains("io_uring"),
        "expected io_uring diagnostic in stderr, got: {stderr}"
    );

    let dir = tempfile::tempdir().expect("tempdir");
    let toml_path = dir.path().join("soko.toml");
    fs::write(&toml_path, "io_engine = \"io_uring\"\n").expect("write toml");

    let output = soko()
        .args(["serve", "--config", toml_path.to_str().expect("utf8 path")])
        .output()
        .expect("run soko");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(2), "stderr={stderr}");
    assert!(
        stderr.contains("io_uring"),
        "expected io_uring diagnostic in stderr, got: {stderr}"
    );

    // CLI override beats TOML io_engine = "pread"
    fs::write(&toml_path, "io_engine = \"pread\"\n").expect("write toml");
    let output = soko()
        .args([
            "serve",
            "--config",
            toml_path.to_str().expect("utf8 path"),
            "--io-engine",
            "io_uring",
        ])
        .output()
        .expect("run soko");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(2), "stderr={stderr}");
    assert!(
        stderr.contains("io_uring"),
        "expected io_uring diagnostic in stderr, got: {stderr}"
    );
}
