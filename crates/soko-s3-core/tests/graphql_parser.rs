use soko_s3_core::graphql::*;

#[test]
fn parses_executable_documents_and_values() {
    let doc=parse_document(r#"query Q($x: [UInt64!] = [18446744073709551615]) @skip(if: false) { alias: object(key: "mutation", offset: 2147483648) { ...F ... on Object { name } } } fragment F on Object { key }"#).unwrap();
    let op = select_operation(&doc, Some("Q")).unwrap();
    assert_eq!(op.kind, OperationKind::Query);
    assert_eq!(
        op.variables[0].default_value,
        Some(Value::List(vec![Value::Int("18446744073709551615".into())]))
    );
    let Selection::Field(field) = &op.selection_set.selections[0] else {
        panic!()
    };
    assert_eq!(field.alias.as_deref(), Some("alias"));
    assert_eq!(field.arguments[1].value, Value::Int("2147483648".into()));
}
#[test]
fn strings_and_invalid_tokens() {
    let doc = parse_document(
        r#"{ f(a: "\uD83D\uDE00\n\u0041", b: """
      hello
        world
    """, c: """escaped \""" quote""") }"#,
    )
    .unwrap();
    let Selection::Field(field) = &select_operation(&doc, None)
        .unwrap()
        .selection_set
        .selections[0]
    else {
        panic!()
    };
    assert_eq!(field.arguments[0].value, Value::String("😀\nA".into()));
    assert_eq!(
        field.arguments[1].value,
        Value::String("hello\n  world".into())
    );
    assert_eq!(
        field.arguments[2].value,
        Value::String("escaped \"\"\" quote".into())
    );
    for s in [
        r#"{ f(a: "\uD800") }"#,
        r#"{ f(a: "\uDC00") }"#,
        r#"{ f(a: "\x") }"#,
        r#"{ f(a: "oops) }"#,
        "{ f(a: 01) }",
        "{ f } trailing",
    ] {
        assert!(
            matches!(parse_document(s), Err(GraphQlParseError::Syntax(_))),
            "{s}"
        );
    }
}
#[test]
fn guards_and_selection() {
    for s in [
        "# query\nmutation { deleteBucket }",
        "\u{feff} mutation,Op { createBucket }",
        "query Q { f } mutation M { f }",
        "subscription { f }",
    ] {
        assert_eq!(
            validate_read_only_document(s, Some("Q")),
            Err(GraphQlParseError::ReadOnlyViolation)
        );
    }
    for s in ["# mutation\n{ f }", "{ f(key: \"mutation\") }"] {
        assert!(validate_read_only_document(s, None).is_ok());
    }
    let s = "query Q1 { f } query Q2 { f }";
    assert!(validate_read_only_document(s, None).is_err());
    assert!(validate_read_only_document(s, Some("Q2")).is_ok());
    assert!(validate_mutation_document("mutation { f }", None).is_ok());
    assert!(matches!(
        validate_mutation_document("{ f }", None),
        Err(GraphQlParseError::MutationRequired(_))
    ));
    assert!(matches!(
        validate_mutation_document("subscription { f }", None),
        Err(GraphQlParseError::UnsupportedOperation(_))
    ));
}
#[test]
fn structural_errors() {
    for s in [
        "query Q { f } query Q { f }",
        "{ f } query Q { f }",
        "{ ...Missing }",
        "{ ...A } fragment A on T { ...A }",
        "{ ...A } fragment A on T { ...B } fragment B on T { ...A }",
        "{ f } fragment A on T { f } fragment A on T { f }",
    ] {
        assert!(
            matches!(parse_document(s), Err(GraphQlParseError::Validation(_))),
            "{s}"
        );
    }
}
#[test]
fn limits() {
    let cases = [
        " ".repeat(MAX_GRAPHQL_DOCUMENT_BYTES + 1),
        format!("{{ {} }}", "f ".repeat(MAX_GRAPHQL_SELECTIONS + 1)),
        format!("{{ {} }}", "f ".repeat(MAX_GRAPHQL_TOKENS)),
        format!(
            "{}f{}",
            "{ f ".repeat(MAX_GRAPHQL_DEPTH + 1),
            "}".repeat(MAX_GRAPHQL_DEPTH + 1)
        ),
        format!(
            "{{ f(a: {}0{}) }}",
            "[".repeat(MAX_GRAPHQL_DEPTH + 1),
            "]".repeat(MAX_GRAPHQL_DEPTH + 1)
        ),
    ];
    for s in cases {
        assert!(matches!(
            parse_document(&s),
            Err(GraphQlParseError::LimitExceeded(_))
        ));
    }
}
#[test]
fn uint64_and_keys() {
    for (s, n) in [
        ("0", 0),
        ("2147483648", 2147483648),
        ("18446744073709551615", u64::MAX),
    ] {
        assert_eq!(parse_uint64_literal(s).unwrap(), n);
    }
    for s in ["-1", "+1", "01", "1.5", "18446744073709551616"] {
        assert!(parse_uint64_literal(s).is_err());
    }
    assert!(validate_s3_object_key_literal("dir/file.txt").is_ok());
    for s in ["a/../b", "./a", "..", ""] {
        assert!(validate_s3_object_key_literal(s).is_err());
    }
}

#[test]
fn block_string_many_blank_lines() {
    for middle in ["value", ""] {
        let source = format!(
            "{{ f(a: \"\"\"{}{}{}\"\"\") }}",
            "\n".repeat(120_000),
            middle,
            "\n".repeat(120_000)
        );
        let doc = parse_document(&source).unwrap();
        let Selection::Field(field) = &select_operation(&doc, None)
            .unwrap()
            .selection_set
            .selections[0]
        else {
            panic!()
        };
        assert_eq!(field.arguments[0].value, Value::String(middle.into()));
    }
}
