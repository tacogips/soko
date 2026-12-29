# Presigned URLs, and making, removing and listing buckets

Batch 13 of the Soko completion plan.

## Problem

`crates/soko-client` has `presign_url`, `create_bucket`, `delete_bucket` and `list_buckets`. The Odin client has only the signer (`sigv4.presign_url`) and the decoder of the bucket list. Three things are not right in Rust and are not copied:

- A presigned URL signs the host as the endpoint spells it. Other programs send the host in lower case and leave out the default port, so a URL for `https://S3.Example.com:443` is refused.
- A repeated `create_bucket` or `delete_bucket` ends with 409 or 404 when only the first answer was lost. The caller cannot see that its own first attempt may be the cause.
- `list_buckets` returns the raw text. A server that sends only a first page is not noticed. Our decoder has the same gap.

## API

New files `odin/s3/presign.odin` and `odin/s3/buckets.odin`. Everything is additive; no member of `s3.Error` changes. New members go to the end of `Operation` (`Create_Bucket`, `Delete_Bucket`, `List_Buckets`) and `Capability` (`Admin`). Bukko switches over neither.

```odin
Presign_Method :: enum u8 { Get, Head, Put, Delete }
MAX_PRESIGN_SECONDS :: sigv4.MAX_PRESIGN_EXPIRES // 604800, seven days
// The URL is owned by the client's allocator: delete(url, c.allocator).
presign_object :: proc(c: ^Client, method: Presign_Method, bucket, key: string, expires_seconds: u64, fail: ^Failure = nil) -> (url: string, err: Error)

create_bucket :: proc(c: ^Client, bucket: string, fail: ^Failure = nil) -> Error
delete_bucket :: proc(c: ^Client, bucket: string, fail: ^Failure = nil) -> Error
// Release with s3xml.destroy_list_buckets and the client's allocator.
list_buckets  :: proc(c: ^Client, fail: ^Failure = nil) -> (s3xml.List_Buckets_Result, Error)
```

### Capabilities

`Create_Bucket` and `Delete_Bucket` need `Admin`, `List_Buckets` needs `List`, as in Rust. `ALL_CAPABILITIES` keeps its four members, so `default_config` and a nil set do **not** give `Admin`; Rust's builder does. A caller writes `ALL_CAPABILITIES + {.Admin}`. Say so at the constant, whose name now promises more than it holds.

### `presign_object`

Sends nothing. The checks run in this order, and the first that fails gives the error:

| Check | Error |
| --- | --- |
| capability of the matching operation (`Get_Object`, `Head_Object`, `Put_Object`, `Delete_Object`) | `Policy_Denied` |
| the client signs | `Invalid_Credentials` |
| 1 to 604800 seconds | `Invalid_Input` |
| bucket; key | `Invalid_Bucket`; `Invalid_Key` |
| the clock | `Clock`, also for a time that has no text |
| bucket and endpoint together, for virtual hosts | `Invalid_Endpoint` (sigv4: `Invalid_Authority`) |

`Failure.operation` is that operation, `attempts` is 0, `effect` is `None`.

The client builds an endpoint text for `sigv4.presign_url`: scheme, host in lower case, port unless it is 443 for https or 80 for http, base path unchanged. Path, query and signature stay the work of `sigv4`, which does not change. Requests of the client itself keep the host as configured.

The URL is a password: whoever has it can use it until it expires. It holds the session token, if there is one, and stops working when that token expires. No URL, token or key goes into `Failure`. A URL for `Put` lets its holder replace the object with any bytes: only the host is signed.

### `create_bucket`, `delete_bucket`

- `PUT` and `DELETE` on the target of `head_bucket`, without a body. Bucket names are checked before anything is sent.
- `is_write` and `is_bucket_level` include both. So `Failure.effect` is set, and a 404 is `Not_Found_Bucket`.
- A 409 is `Http_Error`, as today; `Failure.code` says which: `BucketAlreadyOwnedByYou`, `BucketAlreadyExists`, `BucketNotEmpty`. It is not repeated.
- `effect = Unknown` with one of the first two codes, or with `Not_Found_Bucket`: an earlier attempt of this call may have done it. With `None` it was somebody else, or an earlier call.
- "You own it already" is not turned into a success. The caller can do that, with the code.

### `list_buckets`

- `GET` on the service: the endpoint's host in both addressing modes, its base path, or `/` when that is empty. New private `build_service_target(parts, allocator)` in `endpoint.odin`.
- One request, up to `max_response_bytes`. Names and dates are as the server sent them.
- `s3xml.List_Buckets_Result` gets a last field `more: bool`: `IsTruncated` is `true`, or `ContinuationToken` or `NextContinuationToken` is not empty. An `IsTruncated` other than `true` or `false`, or one of the three given twice, is `Wrong_Shape`.
- With `more`, the call returns `Page_Budget` and no list. A list is complete or it is an error.
- An error document in a 200 gives `code_error(code)` with code and request id, and is not repeated, as in `list_page`. Other bad bodies: `Invalid_Response`, `Limit` or `Allocation`.
- A 404 is `Http_Error` with the fallback code `UnknownError`, because no bucket was asked for; `NoSuchBucket` in the document still wins.

## Invariants

- U1: a URL is returned only for an operation that the client may do, and for 1 to 604800 seconds from the client's clock.
- U2: path and object of the URL are byte for byte those of the client's own request. The host is the same, in the spelling that other programs send.
- U3: no bucket is made or removed without `Admin`, or listed without `List`.
- U4: effect `None` means that this call neither made nor removed the bucket, and `Committed` that it did.
- U5: a list that the server calls incomplete is never returned.

### Quint: `odin/s3/specs/effect.qnt` (extended, drafted), runner `odin/s3/replay_effect`

Two new kinds, `make` and `drop`. The store is then the bucket itself; `theirs` is a bucket that somebody else made or filled. The eleven checked-in traces stay as they are. TLC visits all 5,141 states and finds no violation.

| Action | The runner's transport | Drives |
| --- | --- | --- |
| `exchange("answer")`, `make` | `PUT /example-bucket`: 200 and the bucket is there, or 409 `BucketAlreadyOwnedByYou` | `create_bucket`, `run`, `judge` |
| `exchange("answer")`, `drop` | `DELETE /example-bucket`: 204 and it is gone, 404 `NoSuchBucket`, or 409 `BucketNotEmpty` | `delete_bucket` |
| `lost`, `busy` with `does`, `cut` | does the work or not, then fails as named | the repeat, `Failure.effect` |
| `rival` `write`, `remove` | another client makes, fills or removes the bucket | the answer that follows |

New runs: `make`, `make_taken`, `make_new`, `drop`, `drop_filled`, `drop_empty`. Wrong rules: `conflict_is_ours` (a 409 counts as done) breaks `committed_is_true`; `missing_is_none` (a lost answer counts as refused) breaks `none_is_true` and `decisive`. Add the names to both entries in `raven.json`, check in the six right traces, and extend `decode.odin` (kinds, `Http_Error`, `Not_Found_Bucket`). The runner's server decides from method and URI alone; a request with a body or for another path gets 400. Compare the fields of today.

### Lean

No new theorem. U4 rests on `judge` and `add` of `odin/s3/effect`, which do not change: `refused_exact` covers every status from 300 to 499, so also 404 and 409, and `none_sound` and `committed_sound` cover every sequence of attempts. A theorem about the table of capabilities would only repeat the table. U1, U2, U3 and U5 are tested, not proved; the documents say so. The limits of the expiry are also in `sigv4.qnt` and its replay.

## Tests with expected values

New `odin/s3/presign_test.odin`, `odin/s3/buckets_test.odin`. The clock is 1767225600 (`20260101T000000Z`).

| Test | Expected |
| --- | --- |
| U2: `http://127.0.0.1:9`, `https://s3.example.com`, `https://s3.example.com:8443/base/`, `https://[::1]:9000/a%2Fb`, each addressing that `client_init` takes, buckets `example-bucket` and `a.b`, keys `k`, `a b/猫?x=1&y#z`, `a//b/`, `%41+~` | the text before `?` equals `build_target(..).uri` |
| `https://S3.Example.COM:443/Base`; `http://127.0.0.1:80`; `https://s3.example.com:80` | host `s3.example.com`, path starts `/Base/`; host `127.0.0.1`; host `s3.example.com:80` |
| query of one URL, 3600 seconds, with and without a token | exactly the names Algorithm, Credential, Date, Expires, SignedHeaders (, Security-Token), Signature in this order; `X-Amz-Date=20260101T000000Z`, `X-Amz-Expires=3600`, `X-Amz-SignedHeaders=host` |
| 0, 1, 604800, 604801, max u64 seconds | `Invalid_Input`, URL, URL, `Invalid_Input`, `Invalid_Input` |
| all 32 capability sets with all methods and the three bucket calls | the table above; refused: `Policy_Denied`, 0 requests, no URL |
| `ALL_CAPABILITIES`, the default config and a nil set | no `Admin`; `create_bucket` is `Policy_Denied` |
| `Admin` taken away in the sleep before a repeat | `Policy_Denied`, 1 request, effect `Unknown` after a lost answer |
| anonymous client; failing clock; clock at 253402300800 (year 10000); bad bucket; empty and 1025 byte key; two failing checks at once | the errors and the order of the table; 0 requests for all presigning |
| virtual host whose name is 254 bytes long with the bucket | `Invalid_Endpoint` for all but `list_buckets` |
| requests of the bucket calls, both addressings, with and without a base path | `PUT`/`DELETE` on the URI of `head_bucket`, no body; `GET` on `http://127.0.0.1:9/`, `https://s3.example.com/`, `https://s3.example.com/base` |
| create: 200; 409 with each code; lost, then 409; 503 twice with one retry | `None`; `Http_Error` with the code, `None`, 1 request; `Http_Error`, `Unknown`, 2; `Unavailable`, `Unknown`, 2 |
| delete: 204; 404; lost, then 404; 409 `BucketNotEmpty`; 403 | `None`; `Not_Found_Bucket`, `None`; `Not_Found_Bucket`, `Unknown`; `Http_Error`, `None`; `Access_Denied`, `None` |
| list: two buckets, none, a name with `&amp;` and `猫` | the names in order; empty; decoded |
| list: `IsTruncated` `true`, `false`, `maybe`; each token filled, empty, given twice | `Page_Budget`; list; `Invalid_Response`; `Page_Budget`, list, `Invalid_Response` |
| list: 404 without a document; 200 with `AccessDenied`, with `InternalError`; above the limit; cut twice with one retry | `Http_Error`; `Access_Denied`; `Unavailable` after 1 request; `Limit`; `Unavailable` after 2 |
| allocation sweep of a URL with a token, a list of two, and a create with one repeat | `Allocation` or a refused write, never success; no leak, no bad free |
| `map_status`, `fallback_code`, `required_capabilities` for every operation of today | unchanged |

**Real HTTP**: new `tests/buckets/main.odin` and `tests/signing/buckets.py` on `loopback.py`. The Python side has its own check of a signed query, written from the AWS description with `hashlib` and `hmac`, not from our signer, and a clock that the test sets.

1. The program makes, lists and removes buckets with signed headers: a create whose answer is lost and then gets 409 (`Unknown`), a create of a foreign bucket (`None`), a remove of a bucket with an object, of an empty one, of a missing one, and a list with a token.
2. The program prints URLs. Python's `urllib` uses them without our client: PUT, GET, HEAD and DELETE of the key `a b/猫?x=1&y#z`. Refused with 403: the URL of a GET used for a DELETE, a changed key, a changed expiry, and the same URL one second after its end. It still works in its last second.
3. For `https://S3.Example.COM:443/Base` Python computes the whole URL, and the text must be equal. Nothing is sent to it.

Check the exact list of requests and the store at the end.

## Mutation controls

`replay_effect/mutation_test.odin`, each caught by the named comparison: a 409 answered as 200 without doing anything (`make_run`, status); a rival's object is not seen by the remove (`drop_filled_run`, status or object); the present control `Lost_As_Dial` on `drop_run` (effect).

Once, in a scratch copy, change the shipped code and record what caught it: `Admin` added to `ALL_CAPABILITIES`; create needs only `Write`; each method of `presign_object` mapped to `Read`; anonymous not refused; host not in lower case; default port kept; port 443 dropped for http; `is_write` without each new operation; `is_bucket_level` without each; `more` ignored; each of its three sources ignored; the service target with the bucket's host; 409 taken as success. Each mutant needs only the tests of `odin/s3` or `odin/s3xml`; a control that can loop runs with a time limit that kills the program.

## Tasks and documents

- New task `test:buckets`, in `depends` of `test`, with `build:port-raven` and `build:tls`: the build of `tests/buckets` and `buckets.py`, with the flags of `test:writes`. The native tests run in the present tasks of `odin/s3` and `odin/s3xml`.
- The new tests run once under the address sanitizer. No thread or lock changes, no new package.
- Bring up to date: `README.md` (what a URL gives away, `Admin`, the 409), `ODIN-PACKAGES.md` (the runner of `effect`), `ODIN-MIGRATION.md` (one row), `docs/migration/ravenuse-soko.md`, and `design.md` (its line that puts bucket administration and presigned URLs outside), `implementation.md` ("Caching and presign remain open") and `tests.md` in `odin/s3`; `design.md` of `odin/s3xml` for `more`.

## Not covered

- `create_bucket` sends no location, as in Rust. Amazon refuses that outside `us-east-1` with the code `IllegalLocationConstraintException`.
- Access rules, versioning and other settings of buckets, and a bucket list in pages.
- Presigned URLs with signed conditions, content type, range or version, for parts of an upload, or for lists.
- Keys with a segment `.` or `..`: most programs shorten such a path before they send it. The server then refuses the signature; no other object is reached. An IPv6 host is likewise not brought into its shortest form.
