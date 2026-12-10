use super::lexer::{Token, TokenKind as T};
use super::{GraphQlParseError as Error, MAX_GRAPHQL_DEPTH, MAX_GRAPHQL_SELECTIONS};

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
pub enum OperationKind {
    Query,
    Mutation,
    Subscription,
}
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
    pub name: String,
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
pub struct SelectionSet {
    pub selections: Vec<Selection>,
}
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
pub struct Argument {
    pub name: String,
    pub value: Value,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Directive {
    pub name: String,
    pub arguments: Vec<Argument>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FragmentSpread {
    pub name: String,
    pub directives: Vec<Directive>,
}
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
    Variable(String),
    Int(String),
    Float(String),
    String(String),
    Boolean(bool),
    Null,
    Enum(String),
    List(Vec<Value>),
    Object(Vec<(String, Value)>),
}

pub(crate) fn parse(tokens: Vec<Token>) -> Result<Document, Error> {
    let mut p = Parser {
        tokens,
        i: 0,
        selections: 0,
    };
    let mut definitions = Vec::new();
    while p.i < p.tokens.len() {
        definitions.push(p.definition()?);
    }
    if definitions.is_empty() {
        return Err(p.err());
    }
    Ok(Document { definitions })
}
struct Parser {
    tokens: Vec<Token>,
    i: usize,
    selections: usize,
}
impl Parser {
    fn err(&self) -> Error {
        Error::Syntax(format!(
            "unexpected token at {}",
            self.tokens.get(self.i).map_or(0, |t| t.offset)
        ))
    }
    fn peek(&self) -> Option<&T> {
        self.tokens.get(self.i).map(|t| &t.kind)
    }
    fn eat(&mut self, t: T) -> bool {
        if self.peek() == Some(&t) {
            self.i += 1;
            true
        } else {
            false
        }
    }
    fn expect(&mut self, t: T) -> Result<(), Error> {
        if self.eat(t) { Ok(()) } else { Err(self.err()) }
    }
    fn name(&mut self) -> Result<String, Error> {
        match self.peek().cloned() {
            Some(T::Name(s)) => {
                self.i += 1;
                Ok(s)
            }
            _ => Err(self.err()),
        }
    }
    fn named(&mut self, s: &str) -> bool {
        if matches!(self.peek(),Some(T::Name(n)) if n==s) {
            self.i += 1;
            true
        } else {
            false
        }
    }
    fn depth(&self, d: usize) -> Result<(), Error> {
        if d > MAX_GRAPHQL_DEPTH {
            Err(Error::LimitExceeded("depth".into()))
        } else {
            Ok(())
        }
    }
    fn definition(&mut self) -> Result<Definition, Error> {
        if self.peek() == Some(&T::LBrace) {
            return Ok(Definition::Operation(OperationDefinition {
                kind: OperationKind::Query,
                name: None,
                variables: vec![],
                directives: vec![],
                selection_set: self.set(1)?,
            }));
        }
        if self.named("fragment") {
            let name = self.name()?;
            if name == "on" {
                return Err(self.err());
            }
            if !self.named("on") {
                return Err(self.err());
            }
            let type_condition = self.name()?;
            let directives = self.directives(false)?;
            let selection_set = self.set(1)?;
            return Ok(Definition::Fragment(FragmentDefinition {
                name,
                type_condition,
                directives,
                selection_set,
            }));
        }
        let kind = if self.named("query") {
            OperationKind::Query
        } else if self.named("mutation") {
            OperationKind::Mutation
        } else if self.named("subscription") {
            OperationKind::Subscription
        } else {
            return Err(self.err());
        };
        let name = if matches!(self.peek(), Some(T::Name(_))) {
            Some(self.name()?)
        } else {
            None
        };
        let variables = self.variables()?;
        let directives = self.directives(false)?;
        let selection_set = self.set(1)?;
        Ok(Definition::Operation(OperationDefinition {
            kind,
            name,
            variables,
            directives,
            selection_set,
        }))
    }
    fn variables(&mut self) -> Result<Vec<VariableDefinition>, Error> {
        let mut out = vec![];
        if self.eat(T::LParen) {
            while !self.eat(T::RParen) {
                self.expect(T::Dollar)?;
                let name = self.name()?;
                self.expect(T::Colon)?;
                let ty = self.ty(1)?;
                let default_value = if self.eat(T::Equals) {
                    Some(self.value(1, true)?)
                } else {
                    None
                };
                self.directives(true)?;
                out.push(VariableDefinition {
                    name,
                    ty,
                    default_value,
                });
            }
            if out.is_empty() {
                return Err(self.err());
            }
        }
        Ok(out)
    }
    fn ty(&mut self, d: usize) -> Result<TypeRef, Error> {
        self.depth(d)?;
        let ty = if self.eat(T::LBracket) {
            let t = self.ty(d + 1)?;
            self.expect(T::RBracket)?;
            TypeRef::List(Box::new(t))
        } else {
            TypeRef::Named(self.name()?)
        };
        Ok(if self.eat(T::Bang) {
            TypeRef::NonNull(Box::new(ty))
        } else {
            ty
        })
    }
    fn set(&mut self, d: usize) -> Result<SelectionSet, Error> {
        self.depth(d)?;
        self.expect(T::LBrace)?;
        let mut selections = vec![];
        while !self.eat(T::RBrace) {
            self.selections += 1;
            if self.selections > MAX_GRAPHQL_SELECTIONS {
                return Err(Error::LimitExceeded("selections".into()));
            }
            selections.push(self.selection(d)?);
        }
        if selections.is_empty() {
            return Err(self.err());
        }
        Ok(SelectionSet { selections })
    }
    fn selection(&mut self, d: usize) -> Result<Selection, Error> {
        if self.eat(T::Spread) {
            let condition = if self.named("on") {
                Some(self.name()?)
            } else {
                None
            };
            if condition.is_some() || matches!(self.peek(), Some(T::At | T::LBrace)) {
                let directives = self.directives(false)?;
                let selection_set = self.set(d + 1)?;
                return Ok(Selection::InlineFragment(InlineFragment {
                    type_condition: condition,
                    directives,
                    selection_set,
                }));
            }
            let name = self.name()?;
            let directives = self.directives(false)?;
            return Ok(Selection::FragmentSpread(FragmentSpread {
                name,
                directives,
            }));
        }
        let first = self.name()?;
        let (alias, name) = if self.eat(T::Colon) {
            (Some(first), self.name()?)
        } else {
            (None, first)
        };
        let arguments = self.arguments(false)?;
        let directives = self.directives(false)?;
        let selection_set = if self.peek() == Some(&T::LBrace) {
            Some(self.set(d + 1)?)
        } else {
            None
        };
        Ok(Selection::Field(Field {
            alias,
            name,
            arguments,
            directives,
            selection_set,
        }))
    }
    fn arguments(&mut self, constant: bool) -> Result<Vec<Argument>, Error> {
        let mut out = vec![];
        if self.eat(T::LParen) {
            while !self.eat(T::RParen) {
                let name = self.name()?;
                self.expect(T::Colon)?;
                let value = self.value(1, constant)?;
                out.push(Argument { name, value });
            }
            if out.is_empty() {
                return Err(self.err());
            }
        }
        Ok(out)
    }
    fn directives(&mut self, constant: bool) -> Result<Vec<Directive>, Error> {
        let mut out = vec![];
        while self.eat(T::At) {
            let name = self.name()?;
            let arguments = self.arguments(constant)?;
            out.push(Directive { name, arguments });
        }
        Ok(out)
    }
    fn value(&mut self, d: usize, constant: bool) -> Result<Value, Error> {
        self.depth(d)?;
        if self.eat(T::Dollar) {
            if constant {
                return Err(self.err());
            }
            return Ok(Value::Variable(self.name()?));
        }
        if self.eat(T::LBracket) {
            let mut v = vec![];
            while !self.eat(T::RBracket) {
                v.push(self.value(d + 1, constant)?);
            }
            return Ok(Value::List(v));
        }
        if self.eat(T::LBrace) {
            let mut v = vec![];
            while !self.eat(T::RBrace) {
                let n = self.name()?;
                self.expect(T::Colon)?;
                v.push((n, self.value(d + 1, constant)?));
            }
            return Ok(Value::Object(v));
        }
        let t = self.peek().cloned().ok_or_else(|| self.err())?;
        self.i += 1;
        match t {
            T::IntValue(v) => Ok(Value::Int(v)),
            T::FloatValue(v) => Ok(Value::Float(v)),
            T::StringValue(v) => Ok(Value::String(v)),
            T::Name(v) => Ok(match v.as_str() {
                "true" => Value::Boolean(true),
                "false" => Value::Boolean(false),
                "null" => Value::Null,
                _ => Value::Enum(v),
            }),
            _ => Err(self.err()),
        }
    }
}
