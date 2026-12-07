# Plan 4: Embedded Web GUI (`/_soko/`) & JSON Management API (`soko-server`)

**Plan ID**: `gui-auth-adapters-plan-4-web-gui`
**Status**: Completed
**Parallelizable**: No (depends on Plan 3)
**Design Reference**: `design-docs/specs/design-gui-auth-adapters.md#5-embedded-web-gui-_soko--api-_sokoapi`
**Created**: 2026-12-07

## Deliverables
- `crates/soko-server/assets/gui/index.html`, `style.css`, `app.js` (self-contained MinIO Console-style responsive Web UI with zero external CDN dependencies: left sidebar navigation with Object Browser, Buckets & Mounts where a bucket can be Native / Local Directory / SFTP Connection, Access Keys, and Users; initial admin setup, login/logout, folder breadcrumbs, prefix search, drag-and-drop upload, object detail/metadata inspector drawer, inline preview for images/PDF/text, download, delete, live SFTP/LocalDir Test Connection, and copyable S3 CLI snippets)
- `crates/soko-server/src/gui.rs` (NEW: static asset serving at `/_soko/`, browser `GET /` -> `302 /_soko/` redirect when `Accept: text/html` and no `Authorization`, session cookie parsing/setting)
- `crates/soko-server/src/gui_api.rs` (NEW: `/_soko/api/auth/*`, `/_soko/api/buckets/*`, `/_soko/api/keys/*`, `/_soko/api/mounts/*`, `/_soko/api/users/*` with SQLite session enforcement and admin role checks)
- `crates/soko-server/src/server.rs` (dispatch `/_soko` and `/_soko/*` and HTML `GET /` to `gui::maybe_handle_gui`)
- `crates/soko-server/tests/e2e_gui_and_sqlite_auth.rs` (E2E HTTP tests covering initial setup, login/logout cookie flow, unauthorized rejection, bucket/object CRUD via GUI API across native + mounted buckets, dynamic LocalDir/SFTP mount creation via GUI API immediately accessible via S3 protocol, dynamic S3 access key creation via GUI API immediately authenticating S3 SigV4 requests, and HTML/JS/CSS asset serving)

## Completion Criteria
- [x] All GUI API & S3 integration tests pass with `cargo nextest run --workspace` (357/357 passed).
- [x] `cargo fmt --all` and `cargo clippy --workspace --all-targets -- -D warnings` pass cleanly.
- [x] Every Rust file under `crates/` is strictly under 1000 lines.

## Progress Log
### Session: 2026-12-07
- **Status**: Completed.
- **Notes**: Implemented embedded MinIO Console-style Web GUI (`index.html`, `style.css`, `app.js`), `gui.rs`, `gui_api.rs`, `config.rs` env-var SFTP auth fields (`password_env`, `private_key_env`, `passphrase_env`), `server.rs`/`lib.rs` wiring, and `e2e_gui_and_sqlite_auth.rs` enforcing all Lean-proven invariants from `verification/AdaptersAndGuiAuth.lean`.
