//! soko - A Rust project
//!
//! This crate provides the core functionality for the soko project.

/// A placeholder function that returns a greeting message.
///
/// # Examples
///
/// ```
/// use soko::hello;
/// assert_eq!(hello(), "Hello from soko!");
/// ```
pub fn hello() -> &'static str {
    "Hello from soko!"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_hello() {
        assert_eq!(hello(), "Hello from soko!");
    }
}
