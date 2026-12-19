package s3xml

import "core:strings"
import "core:testing"

@(test)
list_url_fields_decode_once_with_late_encoding :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	expected_values := [?]string{"%2F", "/", " ", "+", "x&y"}
	for encoded, i in ([?]string{"%252F", "%2F", "+", "%2B", "x&amp;y"}) {
		expected := expected_values[i]
		xml := strings.concatenate({"<ListBucketResult><Name>b</Name><MaxKeys>1</MaxKeys><IsTruncated>true</IsTruncated><ContinuationToken>", encoded, "</ContinuationToken><NextContinuationToken>", encoded, "</NextContinuationToken><Contents><Key>", encoded, "</Key><LastModified>d</LastModified><ETag>e</ETag><Size>1</Size></Contents><EncodingType>url</EncodingType></ListBucketResult>"}, context.temp_allocator)
		r, o := parse_list_objects_v2(200, xml)
		if o.kind == .Success {
			ct, _ := r.continuation_token.?
			nt, _ := r.next_continuation_token.?
			testing.expect_value(t, ct, expected)
			testing.expect_value(t, nt, expected)
			testing.expect_value(t, r.contents[0].key, expected)
		} else {testing.expect(t, false, "list parse succeeds")}
		destroy_outcome(&o)
		destroy_list_objects_v2(&r)
	}
}

// Bukko paginated_list_prefix (s3_soko.rs): seven keys under documents/h/pages/
// plus attachments/x.png, pages of three. The codec decodes every page
// independently; only this test plays the caller that follows tokens on
// truncation. Prefix listing: 3/3/1 = 7 entries; empty-prefix listing:
// 3/3/2 = 8 entries (the Rust assertion `list_prefix("") == 8`).

@(private = "file")
list_page_xml :: proc(prefix: string, keys: []string, next: string) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "<ListBucketResult><Name>b</Name><Prefix>")
	strings.write_string(&sb, prefix)
	strings.write_string(&sb, "</Prefix><MaxKeys>3</MaxKeys><IsTruncated>")
	strings.write_string(&sb, "true" if next != "" else "false")
	strings.write_string(&sb, "</IsTruncated>")
	for k in keys {
		strings.write_string(&sb, "<Contents><Key>")
		strings.write_string(&sb, k)
		strings.write_string(&sb, "</Key><LastModified>t</LastModified><ETag>e</ETag><Size>1</Size></Contents>")
	}
	if next != "" {
		strings.write_string(&sb, "<NextContinuationToken>")
		strings.write_string(&sb, next)
		strings.write_string(&sb, "</NextContinuationToken>")
	}
	strings.write_string(&sb, "</ListBucketResult>")
	return strings.to_string(sb)
}

// replay_pages decodes each page on its own and returns the total entries.
@(private = "file")
replay_pages :: proc(
	t: ^testing.T,
	prefix: string,
	pages: []string,
	sizes: []int,
	tokens: []string,
	expected_keys: []string,
) -> int {
	total := 0
	for page, i in pages {
		r, o := parse_list_objects_v2(200, page)
		if o.kind != .Success {
			testing.expectf(t, false, "page %d outcome %v", i, o.kind)
			destroy_outcome(&o)
			return total
		}
		testing.expect_value(t, len(r.contents), sizes[i])
		testing.expect_value(t, r.prefix, prefix)
		tok, has := r.next_continuation_token.?
		last := i == len(pages) - 1
		testing.expect_value(t, has, !last)
		testing.expect_value(t, r.is_truncated, !last)
		if has {testing.expect_value(t, tok, tokens[i])}
		for c in r.contents {
			testing.expect(t, strings.has_prefix(c.key, prefix), "key under prefix")
			if total < len(expected_keys) {
				testing.expect_value(t, c.key, expected_keys[total])
			}
			total += 1
		}
		destroy_list_objects_v2(&r)
	}
	return total
}

@(test)
bukko_paginated_list_prefix_fixture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p := [?]string {
		"documents/h/pages/000000.png",
		"documents/h/pages/000001.png",
		"documents/h/pages/000002.png",
		"documents/h/pages/000003.png",
		"documents/h/pages/000004.png",
		"documents/h/pages/000005.png",
		"documents/h/pages/000006.png",
	}
	tokens := [?]string{"tok1==", "tok2=="}
	prefixed := [?]string {
		list_page_xml("documents/h/", p[0:3], tokens[0]),
		list_page_xml("documents/h/", p[3:6], tokens[1]),
		list_page_xml("documents/h/", p[6:7], ""),
	}
	sizes_a := [?]int{3, 3, 1}
	testing.expect_value(t, replay_pages(t, "documents/h/", prefixed[:], sizes_a[:], tokens[:], p[:]), 7)

	all := [?]string{"attachments/x.png", p[0], p[1], p[2], p[3], p[4], p[5], p[6]}
	unprefixed := [?]string {
		list_page_xml("", all[0:3], tokens[0]),
		list_page_xml("", all[3:6], tokens[1]),
		list_page_xml("", all[6:8], ""),
	}
	sizes_b := [?]int{3, 3, 2}
	testing.expect_value(t, replay_pages(t, "", unprefixed[:], sizes_b[:], tokens[:], all[:]), 8)
}
