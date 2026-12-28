package s3xml

import "core:strings"
import "core:testing"

// Limits given to parse_document.

@(private = "file")
nested :: proc(n: int) -> string {
	open := strings.repeat("<a>", n, context.temp_allocator)
	close := strings.repeat("</a>", n, context.temp_allocator)
	return strings.concatenate({open, close}, context.temp_allocator)
}

@(private = "file")
expect_parse :: proc(t: ^testing.T, name, text: string, want: Failure, depth := MAX_DEPTH, nodes := MAX_NODES) {
	d, f := parse_document(transmute([]u8)text, context.allocator, depth, nodes)
	defer document_destroy(&d)
	testing.expectf(t, f == want, "%s: got %v, want %v", name, f, want)
	if f != .None { testing.expectf(t, d.nodes == nil && d.text == nil, "%s: a failure owns nothing", name) }
}

@(test)
given_limits_are_met_and_exceeded :: proc(t: ^testing.T) {
	expect_parse(t, "2 deep of 2", nested(2), .None, depth = 2)
	expect_parse(t, "3 deep of 2", nested(3), .Limit, depth = 2)
	expect_parse(t, "3 nodes of 3", "<a><b/><c/></a>", .None, nodes = 3)
	expect_parse(t, "4 nodes of 3", "<a><b/><c/><d/></a>", .Limit, nodes = 3)
	expect_parse(t, "second root at the node limit", "<a/><b/>", .Malformed, nodes = 1)
}

@(test)
limits_are_clamped :: proc(t: ^testing.T) {
	// Parser.stack has MAX_DEPTH places: a larger limit must not reach the machine.
	expect_parse(t, "64 deep of 1000", nested(MAX_DEPTH), .None, depth = 1000)
	expect_parse(t, "65 deep of 1000", nested(MAX_DEPTH + 1), .Limit, depth = 1000)
	expect_parse(t, "depth 0", "<a/>", .Limit, depth = 0)
	expect_parse(t, "nodes 0", "<a/>", .Limit, nodes = 0)
	expect_parse(t, "depth -1", "<a/>", .Limit, depth = -1)
	expect_parse(t, "nodes -1", "<a/>", .Limit, nodes = -1)

	many := strings.concatenate({"<a>", strings.repeat("<b/>", MAX_NODES - 1, context.temp_allocator), "</a>"}, context.temp_allocator)
	expect_parse(t, "all nodes of more", many, .None, nodes = MAX_NODES + 1)
	more := strings.concatenate({"<a>", strings.repeat("<b/>", MAX_NODES, context.temp_allocator), "</a>"}, context.temp_allocator)
	expect_parse(t, "one node too many", more, .Limit, nodes = MAX_NODES + 1)
}

@(test)
crossed_tags_are_refused :: proc(t: ^testing.T) {
	// Both are complete but for the names.
	expect_parse(t, "another name", "<a></b>", .Malformed)
	expect_parse(t, "crossed", "<a><b></a></b>", .Malformed)
	expect_parse(t, "a longer name", "<a></aa>", .Malformed)
	expect_parse(t, "nested", "<a><b></b></a>", .None)
}

@(test)
default_limits_stay :: proc(t: ^testing.T) {
	d, f := parse_document(transmute([]u8)nested(MAX_DEPTH), context.allocator)
	defer document_destroy(&d)
	testing.expect_value(t, f, Failure.None)
	testing.expect_value(t, len(d.nodes), MAX_DEPTH)
	_, f = parse_document(transmute([]u8)nested(MAX_DEPTH + 1), context.allocator)
	testing.expect_value(t, f, Failure.Limit)
}
