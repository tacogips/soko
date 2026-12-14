# odin/http test status (round 2)

## Verification

Run `mise run test:http` and `mise run test:tls` from the repository root.
Both prepare the local Odin TLS package via `scripts/prepare_tls.py`.
The coordinator verified 52 native tests with 100 required Quint ITF
histories, 42 Lean theorems and nine TLS loopback cases. The fixtures
include a TCP FIN in the middle of a TLS record and separate handshake
and body stalls. The ITF comparison exercises the phase model. Real
I/O is checked by the socket and TLS tests.

A zero-byte receive on a nonempty request now yields unexpected EOF in
the local TLS package. A zero-byte write yields a short write. The deadline
guard publishes its timeout before waking the socket and rechecks the
deadline atomically. Connection success, final response headers and each
payload advance immediately rearm the guard.

## Test files

- `http_test.odin`: differential, boundary and framing tests, plus the fake-clock
  trickle and idle-reset tests.
- `limits_test.odin`: limit boundaries, file faults, URI and request bounds.
- `loopback_test.odin`: real-socket tests on 127.0.0.1: success, stalls,
  resets, trickle, guard cancel and join, deadlines.
- `itf_test.odin`: replays Quint ITF traces against `model.odin`. It always
  replays two built-in traces. The mise task also requires 100 generated traces.

## Known limitations

- There is no caller-driven cancel API. "Cancellation" means the deadline
  guard's `shutdown` plus its cancel-and-join on every exit path.
- The resolver cannot be interrupted. The deadline is only rechecked after it returns.
- Loopback tests bind only to 127.0.0.1. No external network is used.
