use super::{GraphQlParseError as Error, MAX_GRAPHQL_DOCUMENT_BYTES, MAX_GRAPHQL_TOKENS};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TokenKind {
    Bang,
    Dollar,
    Amp,
    LParen,
    RParen,
    Spread,
    Colon,
    Equals,
    At,
    LBracket,
    RBracket,
    LBrace,
    Pipe,
    RBrace,
    Name(String),
    IntValue(String),
    FloatValue(String),
    StringValue(String),
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Token {
    pub kind: TokenKind,
    pub offset: usize,
}
fn syntax() -> Error {
    Error::Syntax("invalid token or string".into())
}

pub(crate) fn tokenize(source: &str) -> Result<Vec<Token>, Error> {
    if source.len() > MAX_GRAPHQL_DOCUMENT_BYTES {
        return Err(Error::LimitExceeded("document bytes".into()));
    }
    let mut i = 0;
    let mut tokens = Vec::new();
    let b = source.as_bytes();
    while i < b.len() {
        if matches!(b[i], b' ' | b'\t' | b'\r' | b'\n' | b',') {
            i += 1;
            continue;
        }
        if source[i..].starts_with('\u{feff}') {
            i += 3;
            continue;
        }
        if b[i] == b'#' {
            while i < b.len() && !matches!(b[i], b'\r' | b'\n') {
                i += 1;
            }
            continue;
        }
        let start = i;
        let kind = match b[i] {
            b'!' => {
                i += 1;
                TokenKind::Bang
            }
            b'$' => {
                i += 1;
                TokenKind::Dollar
            }
            b'&' => {
                i += 1;
                TokenKind::Amp
            }
            b'(' => {
                i += 1;
                TokenKind::LParen
            }
            b')' => {
                i += 1;
                TokenKind::RParen
            }
            b':' => {
                i += 1;
                TokenKind::Colon
            }
            b'=' => {
                i += 1;
                TokenKind::Equals
            }
            b'@' => {
                i += 1;
                TokenKind::At
            }
            b'[' => {
                i += 1;
                TokenKind::LBracket
            }
            b']' => {
                i += 1;
                TokenKind::RBracket
            }
            b'{' => {
                i += 1;
                TokenKind::LBrace
            }
            b'|' => {
                i += 1;
                TokenKind::Pipe
            }
            b'}' => {
                i += 1;
                TokenKind::RBrace
            }
            b'.' if source[i..].starts_with("...") => {
                i += 3;
                TokenKind::Spread
            }
            b'"' => TokenKind::StringValue(string(source, &mut i)?),
            b'-' | b'0'..=b'9' => {
                if b[i] == b'-' {
                    i += 1;
                }
                if i == b.len() {
                    return Err(syntax());
                }
                if b[i] == b'0' {
                    i += 1;
                    if i < b.len() && b[i].is_ascii_digit() {
                        return Err(syntax());
                    }
                } else if (b'1'..=b'9').contains(&b[i]) {
                    while i < b.len() && b[i].is_ascii_digit() {
                        i += 1;
                    }
                } else {
                    return Err(syntax());
                }
                let mut float = false;
                if i < b.len() && b[i] == b'.' {
                    float = true;
                    i += 1;
                    let p = i;
                    while i < b.len() && b[i].is_ascii_digit() {
                        i += 1;
                    }
                    if p == i {
                        return Err(syntax());
                    }
                }
                if i < b.len() && matches!(b[i], b'e' | b'E') {
                    float = true;
                    i += 1;
                    if i < b.len() && matches!(b[i], b'+' | b'-') {
                        i += 1;
                    }
                    let p = i;
                    while i < b.len() && b[i].is_ascii_digit() {
                        i += 1;
                    }
                    if p == i {
                        return Err(syntax());
                    }
                }
                if i < b.len() && (b[i].is_ascii_alphabetic() || matches!(b[i], b'_' | b'.')) {
                    return Err(syntax());
                }
                if float {
                    TokenKind::FloatValue(source[start..i].into())
                } else {
                    TokenKind::IntValue(source[start..i].into())
                }
            }
            c if c.is_ascii_alphabetic() || c == b'_' => {
                i += 1;
                while i < b.len() && (b[i].is_ascii_alphanumeric() || b[i] == b'_') {
                    i += 1;
                }
                TokenKind::Name(source[start..i].into())
            }
            _ => return Err(syntax()),
        };
        tokens.push(Token {
            kind,
            offset: start,
        });
        if tokens.len() > MAX_GRAPHQL_TOKENS {
            return Err(Error::LimitExceeded("tokens".into()));
        }
    }
    Ok(tokens)
}
fn string(s: &str, i: &mut usize) -> Result<String, Error> {
    if s[*i..].starts_with("\"\"\"") {
        *i += 3;
        let mut raw = String::new();
        loop {
            if *i >= s.len() {
                return Err(syntax());
            }
            if s[*i..].starts_with("\\\"\"\"") {
                raw.push_str("\"\"\"");
                *i += 4;
            } else if s[*i..].starts_with("\"\"\"") {
                *i += 3;
                break;
            } else {
                let c = s[*i..].chars().next().ok_or_else(syntax)?;
                if c < ' ' && !matches!(c, '\t' | '\n' | '\r') {
                    return Err(syntax());
                }
                raw.push(c);
                *i += c.len_utf8();
            }
        }
        let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
        let mut lines: Vec<&str> = normalized.split('\n').collect();
        let indent = lines
            .iter()
            .skip(1)
            .filter(|l| !l.trim_matches([' ', '\t']).is_empty())
            .map(|l| l.len() - l.trim_start_matches([' ', '\t']).len())
            .min()
            .unwrap_or(0);
        for l in lines.iter_mut().skip(1) {
            *l = &l[indent.min(l.len() - l.trim_start_matches([' ', '\t']).len())..];
        }
        let start = lines
            .iter()
            .position(|l| !l.trim_matches([' ', '\t']).is_empty())
            .unwrap_or(lines.len());
        let end = lines
            .iter()
            .rposition(|l| !l.trim_matches([' ', '\t']).is_empty())
            .map_or(start, |i| i + 1);
        return Ok(lines[start..end].join("\n"));
    }
    *i += 1;
    let mut out = String::new();
    while *i < s.len() {
        let c = s[*i..].chars().next().ok_or_else(syntax)?;
        *i += c.len_utf8();
        match c {
            '"' => return Ok(out),
            '\\' => {
                let e = s[*i..].chars().next().ok_or_else(syntax)?;
                *i += e.len_utf8();
                match e {
                    '"' | '\\' | '/' => out.push(e),
                    'b' => out.push('\u{8}'),
                    'f' => out.push('\u{c}'),
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    'u' => {
                        let a = hex(s, i)?;
                        let cp = if (0xd800..=0xdbff).contains(&a) {
                            if !s[*i..].starts_with("\\u") {
                                return Err(syntax());
                            }
                            *i += 2;
                            let b = hex(s, i)?;
                            if !(0xdc00..=0xdfff).contains(&b) {
                                return Err(syntax());
                            }
                            0x10000 + ((a - 0xd800) << 10) + (b - 0xdc00)
                        } else {
                            a
                        };
                        out.push(char::from_u32(cp).ok_or_else(syntax)?);
                    }
                    _ => return Err(syntax()),
                }
            }
            c if c < ' ' => return Err(syntax()),
            _ => out.push(c),
        }
    }
    Err(syntax())
}
fn hex(s: &str, i: &mut usize) -> Result<u32, Error> {
    let end = i.checked_add(4).ok_or_else(syntax)?;
    let part = s.get(*i..end).ok_or_else(syntax)?;
    if !part.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Err(syntax());
    }
    *i = end;
    u32::from_str_radix(part, 16).map_err(|_| syntax())
}
