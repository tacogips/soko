# Design References

This directory contains reference materials for system design and implementation.

## External References

| Name | URL | Description |
|------|-----|-------------|
| The Rust Book | https://doc.rust-lang.org/book/ | Official Rust programming language book |
| Rust API Guidelines | https://rust-lang.github.io/api-guidelines/ | Rust API design best practices |
| Rust Design Patterns | https://rust-unofficial.github.io/patterns/ | Common Rust design patterns |
| shiguredo/s3-rs | https://github.com/shiguredo/s3-rs | Minimal-dependency Sans I/O Rust S3 client reference (Apache-2.0) |
| rustfs/rustfs | https://github.com/rustfs/rustfs | High-performance Rust S3 server reference (pinned dir FDs, bounded buffer pools, worker/disk thread isolation, SIMD checksums) |
| AWS S3 REST API & SigV4 | https://docs.aws.amazon.com/AmazonS3/latest/API/Welcome.html | S3 wire protocol, XML responses, and Signature Version 4 specification |
| RFC 9110 (HTTP Semantics) | https://www.rfc-editor.org/rfc/rfc9110 | Byte Range Requests (`Range`, `206`, `416`) and Conditional Requests (`ETag`, `304`, `412`) |
| Finding a Needle in Haystack (OSDI 2010) | https://www.usenix.org/event/osdi10/tech/full_papers/Beaver.pdf | Packed Object Storage architecture for high-throughput small image reads |
| DuckDB Parquet / S3 Reading | https://duckdb.org/docs/data/parquet/overview.html | Partial Range GET and Row Group parallel reading patterns |
| QPDF Linearization | https://qpdf.readthedocs.io/en/stable/linearization.html | Fast Web View PDF linearization for progressive byte-range viewing |
| redb | https://github.com/cberner/redb | Pure-Rust embedded ACID key-value store for metadata persistence |
| hyper | https://hyper.rs/ | Low-level Rust HTTP server and client library |
| rustix | https://github.com/bytecodealliance/rustix | Safe Rust bindings to POSIX/Linux syscalls (`pread`, `sendfile`, `fadvise`) |
| moka | https://github.com/moka-rs/moka | Concurrent LRU/TinyLFU cache for file descriptors and metadata |

## Reference Documents

Reference documents should be organized by topic:

```text
references/
├── README.md              # This index file
├── rust/                  # Rust patterns and practices
└── <topic>/               # Other topic-specific references
```
