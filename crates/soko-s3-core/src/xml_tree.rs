//! Internal XML decoding for S3 response shapes.
use crate::types::{CoreError, is_valid_xml_1_0_char};
use quick_xml::{Reader, XmlVersion, events::Event};
const MAX_XML_DEPTH: usize = 64;
const MAX_XML_NODES: usize = 65_536;
#[derive(Debug)]
pub(crate) struct Node {
    pub name: String,
    pub text: String,
    pub children: Vec<Node>,
}
impl Node {
    pub fn child(&self, name: &str) -> Option<&Self> {
        self.children.iter().find(|v| v.name == name)
    }
    pub fn value(&self, name: &str) -> Result<String, CoreError> {
        self.optional_value(name)?.ok_or_else(invalid)
    }
    pub fn optional_value(&self, name: &str) -> Result<Option<String>, CoreError> {
        let mut nodes = self.values(name);
        let Some(node) = nodes.next() else {
            return Ok(None);
        };
        if !node.children.is_empty() || nodes.next().is_some() {
            return Err(invalid());
        }
        Ok(Some(node.text.clone()))
    }
    pub fn values<'a>(&'a self, name: &'a str) -> impl Iterator<Item = &'a Self> + 'a {
        self.children.iter().filter(move |v| v.name == name)
    }
}
fn invalid() -> CoreError {
    CoreError::InvalidValue("invalid S3 XML".into())
}
pub(crate) fn parse(input: &str) -> Result<Node, CoreError> {
    if !input.chars().all(is_valid_xml_1_0_char) {
        return Err(invalid());
    }
    let mut reader = Reader::from_str(input);
    let mut stack = Vec::<Node>::new();
    let mut root = None;
    let mut first_event = true;
    let mut nodes = 0usize;
    loop {
        let event = reader.read_event().map_err(|_| invalid())?;
        if matches!(event, Event::Decl(_)) && !first_event {
            return Err(invalid());
        }
        first_event = false;
        match event {
            Event::Start(element) => {
                nodes += 1;
                if nodes > MAX_XML_NODES || stack.len() >= MAX_XML_DEPTH {
                    return Err(invalid());
                }
                validate_attributes(&element)?;
                let name =
                    String::from_utf8(element.name().as_ref().to_vec()).map_err(|_| invalid())?;
                stack.push(Node {
                    name,
                    text: String::new(),
                    children: Vec::new(),
                });
            }
            Event::Empty(element) => {
                nodes += 1;
                if nodes > MAX_XML_NODES || stack.len() >= MAX_XML_DEPTH {
                    return Err(invalid());
                }
                validate_attributes(&element)?;
                let name =
                    String::from_utf8(element.name().as_ref().to_vec()).map_err(|_| invalid())?;
                let node = Node {
                    name,
                    text: String::new(),
                    children: Vec::new(),
                };
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(node);
                } else if root.replace(node).is_some() {
                    return Err(invalid());
                }
            }
            Event::End(element) => {
                let node = stack.pop().ok_or_else(invalid)?;
                if node.name.as_bytes() != element.name().as_ref() {
                    return Err(invalid());
                }
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(node);
                } else if root.replace(node).is_some() {
                    return Err(invalid());
                }
            }
            Event::Text(text) => {
                let decoded = text.decode().map_err(|_| invalid())?;
                if let Some(node) = stack.last_mut() {
                    node.text.push_str(&decoded);
                } else if !decoded
                    .bytes()
                    .all(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
                {
                    return Err(invalid());
                }
            }
            Event::CData(text) => {
                let decoded = text.decode().map_err(|_| invalid())?;
                stack
                    .last_mut()
                    .ok_or_else(invalid)?
                    .text
                    .push_str(&decoded);
            }
            Event::GeneralRef(reference) => {
                let name = reference.decode().map_err(|_| invalid())?;
                let raw = format!("&{name};");
                let value = quick_xml::escape::unescape(&raw).map_err(|_| invalid())?;
                if !value.chars().all(is_valid_xml_1_0_char) {
                    return Err(invalid());
                }
                stack.last_mut().ok_or_else(invalid)?.text.push_str(&value);
            }
            Event::Decl(decl) => {
                if root.is_some()
                    || !stack.is_empty()
                    || decl.version().map_err(|_| invalid())?.as_ref() != b"1.0"
                {
                    return Err(invalid());
                }
            }
            Event::DocType(_) => return Err(invalid()),
            Event::Eof => break,
            _ => {}
        }
    }
    if !stack.is_empty() {
        return Err(invalid());
    }
    root.ok_or_else(invalid)
}

fn validate_attributes(element: &quick_xml::events::BytesStart<'_>) -> Result<(), CoreError> {
    for attribute in element.attributes() {
        let attribute = attribute.map_err(|_| invalid())?;
        let value = attribute
            .normalized_value(XmlVersion::Implicit1_0)
            .map_err(|_| invalid())?;
        if !value.chars().all(is_valid_xml_1_0_char) {
            return Err(invalid());
        }
    }
    Ok(())
}
