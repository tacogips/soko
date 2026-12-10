# GraphQL Core Parser & Read-Only Guard Implementation Plan

**Status**: In Progress
**Plan ID**: `graphql-core-parser`
**Design Reference**: `design-docs/specs/design-graphql.md#5-shared-sans-io-graphql-parser--read-only-guard-soko-s3-coregraphql`
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

---

## Design Document Reference

**Source**: `design-docs/specs/design-graphql.md` (Sections 2, 4, 5, 8) and `design-docs/specs/design-soko-client.md` (Layer 1).

### Intent & Context

Implement a zero-external-dependency, `#![forbid(unsafe_code)]`, Sans I/O GraphQL October 2021 executable-document lexer, recursive-descent AST parser, structural/complexity validator, `UInt64` literal parser, S3 literal object-key dot-segment validator, and strict read-only document validator inside `crates/soko-s3-core`. Sharing one parser between `soko-server` (Wave 2) and `soko-client` / `soko-reader` (Wave 2) eliminates parser-differential bypasses and preserves `soko-s3-core`'s zero-async-runtime boundary without modifying `Cargo.toml` or `Cargo.lock`.

### Non-Goals

- Do NOT add any crate dependencies (`serde`, `serde_json`, `tokio`, `async-graphql`, etc.) to `crates/soko-s3-core/Cargo.toml`.
- Do NOT implement GraphQL type-system SDL parsing, schema execution, HTTP framing, or subscriptions execution.
- Do NOT modify existing S3 modules (`auth.rs`, `sigv4.rs`, `xml.rs`, `range.rs`, `conditional.rs`).

---

## Target Files & Contract Signatures

### 1. `crates/soko-s3-core/src/lib.rs`

Export `pub mod graphql;`. Preserve `#![forbid(unsafe_code)]` and all existing exports.

### 2. `crates/soko-s3-core/src/graphql/mod.rs`

Public facade re-exporting constants, AST types, error types, and entry points:

```rust
pub const MAX_GRAPHQL_DOCUMENT_BYTES: usize = 256 * 1024;
pub const MAX_GRAPHQL_TOKENS: usize = 16_384;
pub const MAX_GRAPHQL_DEPTH: usize = 32;
pub const MAX_GRAPHQL_SELECTIONS: usize = 1_024;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum GraphQlParseError {
    #[error("GraphQL syntax error: {0}")]
    Syntax(String),
    #[error("GraphQL validation error: {0}")]
    Validation(String),
    #[error("GraphQL document exceeds complexity limit: {0}")]
    LimitExceeded(String),
    #[error("write/mutation or subscription operations are forbidden in read-only mode")]
    ReadOnlyViolation,
    #[error("GraphQL mutation required: {0}")]
    MutationRequired(String),
    #[error("unsupported GraphQL operation: {0}")]
    UnsupportedOperation(String),
}

pub fn parse_document(source: &str) -> Result<Document, GraphQlParseError>;
pub fn select_operation<'a>(
    doc: &'a Document,
    operation_name: Option<&str>,
) -> Result<&'a OperationDefinition, GraphQlParseError>;
pub fn validate_read_only_document(
    source: &str,
    operation_name: Option<&str>,
) -> Result<Document, GraphQlParseError>;
pub fn validate_mutation_document(
    source: &str,
    operation_name: Option<&str>,
) -> Result<Document, GraphQlParseError>;
pub fn parse_uint64_literal(raw: &str) -> Result<u64, GraphQlParseError>;
pub fn validate_s3_object_key_literal(key: &str) -> Result<crate::types::ObjectKey, crate::types::CoreError>;
```

### 3. `crates/soko-s3-core/src/graphql/lexer.rs`

Tokenizes GraphQL October 2021 lexical grammar using pure `std`:

```rust
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TokenKind {
    Bang, Dollar, Amp, LParen, RParen, Spread, Colon, Equals, At,
    LBracket, RBracket, LBrace, Pipe, RBrace,
    Name(String),
    IntValue(String),    // Raw lexeme preserved for exact i32/u64 parsing
    FloatValue(String),
    StringValue(String), // Unescaped single-line or block string value
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Token {
    pub kind: TokenKind,
    pub offset: usize,
}

pub(crate) fn tokenize(source: &str) -> Result<Vec<Token>, GraphQlParseError>;
```

### 4. `crates/soko-s3-core/src/graphql/parser.rs`

Executable-document AST & recursive-descent parser:

```rust
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Document {
    pub definitions: Vec<Definition>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Definition {
    Operation(OperationDefinition),
    Fragment(FragmentDefinition),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OperationKind { Query, Mutation, Subscription }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OperationDefinition {
    pub kind: OperationKind,
    pub name: Option<String>,
    pub variables: Vec<VariableDefinition>,
    pub directives: Vec<Directive>,
    pub selection_set: SelectionSet,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VariableDefinition {
    pub name: String, // Without leading '$'
    pub ty: TypeRef,
    pub default_value: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TypeRef {
    Named(String),
    List(Box<TypeRef>),
    NonNull(Box<TypeRef>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SelectionSet { pub selections: Vec<Selection> }

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Selection {
    Field(Field),
    FragmentSpread(FragmentSpread),
    InlineFragment(InlineFragment),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Field {
    pub alias: Option<String>,
    pub name: String,
    pub arguments: Vec<Argument>,
    pub directives: Vec<Directive>,
    pub selection_set: Option<SelectionSet>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Argument { pub name: String, pub value: Value }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Directive { pub name: String, pub arguments: Vec<Argument> }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FragmentSpread { pub name: String, pub directives: Vec<Directive> }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InlineFragment {
    pub type_condition: Option<String>,
    pub directives: Vec<Directive>,
    pub selection_set: SelectionSet,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FragmentDefinition {
    pub name: String,
    pub type_condition: String,
    pub directives: Vec<Directive>,
    pub selection_set: SelectionSet,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Value {
    Variable(String), // Without leading '$'
    Int(String),      // Raw lexeme
    Float(String),
    String(String),
    Boolean(bool),
    Null,
    Enum(String),
    List(Vec<Value>),
    Object(Vec<(String, Value)>),
}
```

### 5. `crates/soko-s3-core/src/graphql/validate.rs`

Structural validation (`validate_document_structure`), operation selection per GraphQL §6.1 (`select_operation`), strict read-only guard (`validate_read_only_document`), mutation guard (`validate_mutation_document`), `parse_uint64_literal`, and `validate_s3_object_key_literal`.

### 6. `crates/soko-s3-core/tests/graphql_parser.rs`

Dedicated integration test suite covering lexer, parser, complexity limits, structural validation, `UInt64` literal parsing, S3 key dot-segment validation, and adversarial read-only bypass attempts.

---

## Repository Conventions to Imitate

- `crates/soko-s3-core/src/xml_tree.rs` & `crates/soko-s3-core/src/xml.rs`: strict depth/node budget checks (`MAX_XML_DEPTH`, `MAX_XML_NODES`) returning typed errors without panicking on untrusted input.
- `crates/soko-s3-core/src/auth.rs:has_dot_segment`: literal `.` / `..` path-segment rejection (`key.split('/').any(|s| s == "." || s == "..")`).
- `crates/soko-s3-core/src/types.rs:ObjectKey::new`: XML 1.0 character and byte-length checks.
- Keep every Rust file strictly under `1000` lines.

---

## Key Pitfalls & What NOT To Do

1. **Read-only guard MUST reject ANY mutation/subscription in the document**: Never allow `query A { buckets { name } } mutation B { deleteBucket(name: "x") }` even when `operation_name == Some("A")`. Inspect ALL `Definition::Operation` nodes and fail immediately with `ReadOnlyViolation` if any is `Mutation` or `Subscription`.
2. **No naive keyword/regex scanning**: Legitimate queries like `{ headObject(bucket: "b", key: "mutation") { key } }` or `# mutation\n{ buckets { name } }` MUST succeed, while `# query\nmutation { deleteBucket(name: "x") }`, BOM-prefixed `\u{feff}mutation { ... }`, comma-separated `mutation,M{...}`, or block-string obfuscations MUST be lexed/parsed properly.
3. **Block strings (`"""..."""`)**: Support escaped `\"""` inside block strings and standard GraphQL block-string indentation stripping; reject unterminated strings and invalid escape sequences (`\uXXXX` including UTF-16 surrogate pairs `\uD800`..`\uDFFF` and rejecting lone surrogates).
4. **Fragment validation**: Reject fragment named `on`, duplicate fragment/operation names, undefined fragment spreads, and cyclic fragment graphs (A -> B -> A, or self-recursion A -> A) via DFS gray/black coloring.
5. **Depth & selection limits**: Enforce `MAX_GRAPHQL_DOCUMENT_BYTES` before tokenizing, `MAX_GRAPHQL_TOKENS` during lexing, and `MAX_GRAPHQL_DEPTH` (covering nested selection sets AND nested list/object/type values!) + `MAX_GRAPHQL_SELECTIONS` during parsing to prevent stack overflow on pathological input.
6. **Raw `Int` lexemes**: Store `Value::Int(String)` rather than `i32` so `2147483648` and `18446744073709551615` (`u64::MAX`) parse losslessly in `parse_uint64_literal`. Reject leading `+`, leading zeros like `01` (per GraphQL IntValue grammar), negative values in `parse_uint64_literal`, and overflow `> u64::MAX`.
7. **Anonymous shorthand queries**: `{ buckets { name } }` parses as `OperationKind::Query, name: None`; anonymous operations cannot coexist with any other operation definition in the same document (GraphQL §5.2.2.1).

---

## Test Cases (`crates/soko-s3-core/tests/graphql_parser.rs`)

- Shorthand `{ buckets { name } }`, named query with variables/defaults/directives/aliases/fragments/inline fragments -> parses exact AST.
- Comments (`# ...`), BOM (`\u{feff}`), insignificant commas, escaped strings (`\n`, `\"`, `\u0041`, valid surrogate pair `\uD83D\uDE00`), block strings `"""..."""` with `\"""` -> exact decoded strings.
- Invalid escapes, lone surrogates, unterminated string, trailing garbage -> `GraphQlParseError::Syntax`.
- Document `> 256 KiB`, `> 16_384` tokens, depth `> 32` (selection sets AND nested lists), `> 1_024` selections -> `GraphQlParseError::LimitExceeded`.
- Duplicate operation name, duplicate fragment name, undefined fragment spread, direct/indirect fragment cycle, anonymous + named operation in same document -> `GraphQlParseError::Validation`.
- `validate_read_only_document`:
  - `# query\nmutation { deleteBucket(name: "a") }` -> `ReadOnlyViolation`.
  - `\u{feff}\n  mutation,Op { createBucket(name: "a") { name } }` -> `ReadOnlyViolation`.
  - `query Q { buckets { name } } mutation M { deleteBucket(name: "a") }` with `operation_name = Some("Q")` -> `ReadOnlyViolation`.
  - `subscription { buckets { name } }` -> `ReadOnlyViolation`.
  - Multiple queries with `operation_name = None` -> `Validation` (ambiguous); with `operation_name = Some("Q2")` -> `Ok`.
  - `{ headObject(bucket: "b", key: "mutation") { key } }` and `# mutation\n{ buckets { name } }` -> `Ok`.
- `validate_mutation_document`: mutation succeeds; query fails `MutationRequired`; subscription fails `UnsupportedOperation`.
- `parse_uint64_literal`: `"0"` -> `0`, `"2147483648"` -> `2147483648`, `"18446744073709551615"` -> `u64::MAX`; `"-1"`, `"18446744073709551616"`, `"+1"`, `"1.5"` -> `Err`.
- `validate_s3_object_key_literal`: `"dir/file.txt"` -> `Ok`; `"a/../b"`, `"./a"`, `".."`, `""` -> `Err`.

---

## Module Status

| Module | File Path | Status | Tests |
|--------|-----------|--------|-------|
| Public facade | `crates/soko-s3-core/src/graphql/mod.rs` | IMPLEMENTED | `graphql_parser.rs` |
| Lexer | `crates/soko-s3-core/src/graphql/lexer.rs` | IMPLEMENTED | `graphql_parser.rs` |
| AST & Parser | `crates/soko-s3-core/src/graphql/parser.rs` | IMPLEMENTED | `graphql_parser.rs` |
| Validator & Guards | `crates/soko-s3-core/src/graphql/validate.rs` | IMPLEMENTED | `graphql_parser.rs` |
| Crate export | `crates/soko-s3-core/src/lib.rs` | IMPLEMENTED | `graphql_parser.rs` |

## Dependencies

| Plan | Depends On | Status |
|------|------------|--------|
| `graphql-core-parser` | None (Wave 1) | READY |

## Verification & Completion Criteria

Run in foreground:
1. `CARGO_TERM_QUIET=true mise exec -- cargo check -p soko-s3-core --all-targets --locked` (exit 0, zero warnings, zero lockfile changes).
2. `CARGO_TERM_QUIET=true mise exec -- cargo test -p soko-s3-core --test graphql_parser --locked` (exit 0, all new GraphQL parser/read-only tests pass).
3. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p soko-s3-core --all-targets --locked -- -D warnings` (exit 0).
4. `wc -l crates/soko-s3-core/src/graphql/*.rs crates/soko-s3-core/tests/graphql_parser.rs` (every file `< 1000` lines).

Checklist:
- [x] All modules under `crates/soko-s3-core/src/graphql/` implemented with `#![forbid(unsafe_code)]` and zero new dependencies
- [x] All unit/integration tests in `crates/soko-s3-core/tests/graphql_parser.rs` passing
- [x] `cargo check`, `cargo test`, and `cargo clippy -- -D warnings` pass with `--locked`
- [x] Progress log updated

## Progress Log

### Session: 2026-12-10
**Tasks Completed**: Plan authored.
**Tasks In Progress**: Awaiting Wave 1 execution.
**Blockers**: None.

### Session: 2026-12-10 — implementation
**Tasks Completed**: Shared GraphQL lexer, parser, structural validation, operation guards, UInt64 and object-key validation, and integration tests.
**Verification**: Assigned locked check, integration test (7 passed), clippy, and file-size checks passed; complete logs are in `tmp/graphql-rw-and-cli-split-20261210-1/graphql-core-parser/`.
**Tasks In Progress**: Formal review and downstream integration remain assigned to later workflow steps.
**Blockers**: None.

## Related Plans

- **Next (Wave 2)**: `impl-plans/active/graphql-server-endpoint.md`, `impl-plans/active/graphql-client-sdk-cli.md`
- **Parallel (Wave 1)**: `impl-plans/active/server-rename-and-config.md`
