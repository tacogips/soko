# Soko package decisions

Keep objectfs as a direct filesystem adapter with no dependency on the
S3 client or HTTP. It owns path resolution and local file lifetimes.
Keep signing independent of socket state. The S3 client supplies the same
encoded request target to sigv4 and http. Test that invariant across
escaped keys, duplicate query parameters and paginated responses.

The client owns operation selection, retry decisions and multipart state.
The S3 package validates supplemental CA bundles, schedules download ranges
and publishes staged files. Its loopback TLS fixture imports the S3 API.
HTTP owns connection lifetime and transport errors. Keep XML decoding
in s3xml. Do not let borrowed response data survive reuse of its input
buffer. Avoid introducing a server or TLS requirement for local use.

The pure `odin/publish` package owns the publication operation order used by
S3 and objectfs. Its Darwin sibling `odin/publish/disk` owns shared descriptor
traversal and sync policy. Each adapter owns its stage, destination and error
mapping. The replay imports both adapters and has no production callers.

The pure `odin/objectfs/paging` package owns the search and window arithmetic
of one listing page. It is separate because Raven extracts whole packages and
its core fragment has no strings. `objectfs` keeps the key comparison. The
runners `odin/objectfs/replay` and `odin/objectfs/replay_listing` import
objectfs and have no production callers.

The pure `odin/s3/effect` package decides what a failed write may have
done, from the evidence of each attempt. It is separate because Raven extracts
whole packages. `odin/s3` translates HTTP failures and answers into that
evidence. The runner `odin/s3/replay_effect` drives a PUT, a DELETE, a copy, and the
making and removing of a bucket. It imports s3 and http and has no production callers.

The pure `odin/s3/batch` package decides what the answer to a batch delete says
about one key and about the whole request. It never sees a name:
`odin/s3/delete_objects.odin` compares the names. It is separate for the same
reason. The runner `odin/s3/replay_batch` drives `delete_objects` with the traces
of one model. It imports s3 and http and has no production callers.

The pure `odin/s3/retry` package decides whether a failed attempt is repeated,
how long to wait and what is left of the budget. It is separate for the same
reason. `odin/s3` keeps the exported wrappers in `status.odin` and sleeps and
sends itself. The runner `odin/s3/replay` drives the public operations of s3
with scripted hooks and signs each request again with sigv4. It has no
production callers.

`retry` also decides whether a download begins again after its object changed.
The loop is `odin/s3/restart.odin`. The runner `odin/s3/replay_restart` drives
`download_file` and `download_file_parallel` with the traces of one model. It
imports s3 and http and has no production callers.

The pure `odin/s3/pages` package counts what a paged listing has used and
decides what follows each page. It is separate for the same reason. It sees
sizes only: `Walk` in `odin/s3/page.odin` keeps and compares the tokens. The
runner `odin/s3/replay_walk` drives `Walk` and `list_all` with the traces of
one model. It imports s3, http and s3xml and has no production callers.

The pure `odin/s3/parts` package cuts a download into parts and decides which
part a worker gets next and when the file is complete. It is separate for the
same reason. `odin/s3/part_group.odin` and `parallel.odin` hold the lock, the threads, the requests
and the writes. The runner `odin/s3/replay_parallel` drives `parts` and
`download_file_parallel` with the traces of one model. It imports s3, parts,
http and sigv4 and has no production callers.

The pure `odin/s3/partial` package says what a later call may use again. For a
download that goes on it gives the place of an entry in the table file and the
files that stay when a call ends; for the cache directory it says when stored
bytes may be given. Both frame a length in the same way before they hash it, and
the cache reads it back. It is separate for the same reason. `odin/s3/partial_id.odin` hashes and `odin/s3/resume.odin`
owns the files and their lock. The runner `odin/s3/replay_resume` drives
`download_file_parallel` several times for one destination with the traces of
one model. It imports s3, http and sigv4 and has no production callers.

The pure `odin/s3/progress` package decides which byte counts of a transfer the
caller hears about, so that they rise and stay within the total. It is separate
for the same reason. `odin/s3/transfer_progress.odin` calls the hook, and the
upload and the parallel download count the bytes.

The pure `odin/s3/delivery` package counts what the caller of a streamed download
was given and says when it is told about the object. It is separate for the same
reason. `odin/s3/stream.odin` checks the answers and calls the hooks. The runner
`odin/s3/replay_stream` drives `get_object_stream` with the traces of one model. It
imports s3 and http and has no production callers.

The pure `odin/s3/spans` package says which byte ranges one request of the pinned
reader fetches, where each lies in the answer, and how much memory a call may take.
It is separate for the same reason. `odin/s3/reader_plan.odin` sorts and loops, and
`odin/s3/reader.odin` owns the memory. The reader and the parallel download share the
workers in `odin/s3/part_group.odin`, and with them the package `parts`. The runner
`odin/s3/replay_reader` drives the calls of one reader with the traces of one model.
It imports s3 and http and has no production callers.

The cache directory has no package of its own. `odin/s3/cache_entry.odin` names, reads
and writes one file, and `odin/s3/cache.odin` makes the calls. The runner
`odin/s3/replay_cache` drives `get_object_cached` with the traces of one model. It
imports s3 and http and has no production callers.

The pure `odin/s3/checksum` package holds how a SHA-256 is written in Base64, which header
values of an answer count for the whole object, and what the reader is told. It is separate
for the same reason. `odin/s3/stated_sha256.odin` owns the loops over the text and the
headers, and the client hashes. The runner `odin/s3/replay_checksum` drives
`get_object_bytes`, `download_file` and `download_file_parallel` with the traces of one
model. It imports s3 and http and has no production callers. Its hashes are constants from Python.

A create-only upload has no package of its own. `odin/s3/upload_condition.odin`
reads the refusal, and the upload controller asks `effect` what the attempts may
have done. The runner `odin/s3/replay_create` drives `upload_reader` against a
small store in memory with the traces of one model. It imports s3 and http and
has no production callers.

The pure `odin/s3/layout` package cuts an upload: the length of a part, the number of parts,
and whether the parts in memory fit. It is separate for the same reason. The plan in
`odin/s3/multipart_plan.odin` checks the options and asks it; where a part lies comes from
`parts`, which the parallel download uses too. `odin/s3/multipart.odin` owns the workers of
every upload, `odin/s3/multipart_requests.odin` their requests, and `odin/s3/upload_bytes.odin`
the upload of memory. The runner `odin/s3/replay_bytes` drives `upload_bytes` with real threads
and the traces of one model. It imports s3 and http and has no production callers. Its hashes
are constants from Python.

The pure packages `odin/decimal` and `odin/calendar` are leaves that several
packages share, as `odin/publish` is. `decimal` holds the digit step of the
number readers, the reader of `first-last/total` and the resolution of a byte
range. `s3`, `s3xml` and `objectfs` import it. `calendar` converts between days
and dates for `s3` and `sigv4`. They are packages because Raven extracts whole
packages; they see neither strings nor clocks. The callers own the loops over
the text and their error values. `test:numbers` runs their tests.

The pure `odin/sigv4/fold` package holds the two byte rules by which a signed
request writes a header: names in lower case, and the blanks in a value. It is
separate for the same reason. `odin/sigv4/sign.odin` owns the loops over the
text, the grouping by name and the sort. `odin/sigv4/hash.odin` owns SHA-256
over pieces, and `odin/s3` hashes through it; `verify:packages` refuses the core
hash there outside tests. `objectfs` uses the core hash itself, because it must
not depend on the S3 side. A test in `tests/storage` compares the two.

Three models of older packages have a runner too. `odin/s3xml/replay` drives
the phase machine and `parse_document` of s3xml. `odin/s3/multipart/replay`
drives the upload controller of s3 and also offers it the events that the model
does not allow. `odin/sigv4/replay` drives the signing calls. They import the
package that they check and have no production callers. Their tests share
`odin/tracecheck`, which replays a trace held in memory, cut or changed. Only
tests import it.

The HTTP build prepares TLS sources in the HTTP client's `odin/tls` directory. Check native linkage
separately with the repository TLS tests.

```sh
mise run builds:prepare
mise run build:tls
deps=.agents/skills/odin-package-design/scripts/deps.py
mise exec -- python "$deps" odin/decimal --forbid odin/s3 --forbid odin/s3xml --forbid odin/sigv4 --forbid odin/objectfs --forbid odin/publish --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/calendar --forbid odin/s3 --forbid odin/s3xml --forbid odin/sigv4 --forbid odin/objectfs --forbid odin/publish --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/objectfs --forbid odin/s3 --forbid vendor/odin-http-client/odin/http --forbid odin/testdir --forbid-tests-under odin/objectfs
mise exec -- python "$deps" odin/objectfs/paging --forbid odin/objectfs/replay --forbid odin/publish --forbid odin/s3 --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/sigv4 --forbid vendor/odin-http-client/odin/http --forbid odin/s3
mise exec -- python "$deps" odin/sigv4/fold --forbid odin/s3 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3 --require vendor/odin-http-client/odin/http --require odin/sigv4 --require odin/s3xml --forbid odin/objectfs --forbid odin/testdir --forbid-tests-under odin/s3
mise exec -- python "$deps" odin/s3/batch --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/checksum --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/delivery --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/effect --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/layout --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/pages --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/partial --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/parts --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/progress --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/retry --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3/spans --forbid odin/sigv4 --forbid odin/s3xml --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/s3xml --forbid odin/s3 --forbid odin/sigv4 --forbid odin/publish --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/publish --forbid odin/publish/disk --forbid odin/s3 --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
mise exec -- python "$deps" odin/publish/disk --forbid odin/s3 --forbid odin/objectfs --forbid vendor/odin-http-client/odin/http
```
