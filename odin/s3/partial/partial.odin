// Package partial holds the numbers and the rules of what a later call may use again: the parts of a
// download that did not end, and the answers in a cache directory. It says where the entry of a part
// lies in the table file, how a field is framed before it is hashed and taken off a file again, which
// files a download leaves behind, and when stored bytes may be given. The caller hashes, reads and writes.
package partial

ENTRY :: 32 // bytes of one entry: a SHA-256

// entry_offset is the place of the entry of part `index` in the table file. The caller makes
// sure that index < 2^58; a span has less than 2^48 parts.
entry_offset :: proc(index: u64) -> u64 { return index * ENTRY }

// length_byte is byte number i, below 8, of a length or a number before it is hashed, low byte first.
length_byte :: proc(n: u64, i: u64) -> u8 { return u8((n >> (8 * i)) & 0xff) }

// Leave says which files stay when a call ends.
Leave :: enum u8 {
	Both, // a later call may go on
	Data, // the data file was renamed over the destination: only the table goes
	None, // the parts are whole but not what the caller wants: a later call must not find them
}

leave :: proc(published: bool, mismatch: bool) -> Leave {
	if published { return .Data }
	if mismatch { return .None }
	return .Both
}

// number_add takes the next byte of a number, high byte first. Eight calls undo length_byte.
number_add :: proc(n: u64, b: u8) -> u64 { return n * 256 + u64(b) }

// Left is the text behind a field.
Left :: struct {
	ok:   bool, // the text holds the whole field
	size: u64,
}

// field_left takes a field of n bytes, with its length before it, off a text of `size` bytes.
field_left :: proc(size: u64, n: u64) -> Left {
	if size < 8 { return Left{false, 0} }
	if n > size - 8 { return Left{false, 0} }
	return Left{true, size - 8 - n}
}

// Next says how a GET through the cache goes on after an answer.
Next :: enum u8 {
	Give_New, // the body of the answer
	Give_Stored,
	Ask_Plain, // once more, without the condition
	Fail, // with the error of the answer
}

// after_get decides about one finished GET. fresh: it brought a whole body. same: it ended with 304.
// asked: it named the stored version. other: the 304 named another version than that.
after_get :: proc(fresh: bool, same: bool, asked: bool, other: bool) -> Next {
	if fresh { return .Give_New }
	if !same { return .Fail }
	if !asked { return .Fail }
	if other { return .Ask_Plain }
	return .Give_Stored
}
