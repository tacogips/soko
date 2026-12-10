//! Runtime-neutral GraphQL executable-document parsing and validation.
mod lexer;
mod parser;
mod validate;

pub use lexer::{Token, TokenKind};
pub use parser::*;
pub use validate::{
    parse_uint64_literal, select_operation, validate_mutation_document,
    validate_read_only_document, validate_s3_object_key_literal,
};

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

pub fn parse_document(source: &str) -> Result<Document, GraphQlParseError> {
    let tokens = lexer::tokenize(source)?;
    let doc = parser::parse(tokens)?;
    validate::validate_document_structure(&doc)?;
    Ok(doc)
}
