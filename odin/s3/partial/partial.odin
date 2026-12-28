// Package partial holds the numbers and the rule of a download that a later call can go on with:
// where the entry of a part lies in the table file, how a field is framed before it is hashed,
// and which files a call leaves behind. The caller hashes, reads and writes.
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
