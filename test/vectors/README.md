# Golden vectors — the acceptance gate

Authoritative **input → output** vectors for FluxNet's pure primitives and protocol behaviours. They
are **facts about open protocols** (e.g. the AX.25 FCS of a known byte string), not code — and they
are the bar the implementation must meet: every Rust NIF and Elixir module must reproduce them
**bit-exactly**.

## Vector sets

| File | Covers | Notes |
|------|--------|-------|
| `crc16_x25.json` | AX.25 FCS (CRC-16/X-25) | incl. canonical `"123456789"` → `0x906E` |
| `callsign.json` | callsign ⇄ 7-byte on-air / internal forms, SSID 0–15 | round-trips |
| `kiss.json` | KISS framing/escaping (FEND/FESC) + the KISS-link checksum variant | |
| `sixpack.json` | 6PACK serial-TNC codec: 6-bit packing + additive checksum, `SOF … EOF` | encode + decode |
| `ax25_frame.json` *(planned)* | AX.25 address/control/PID encode + decode | connected-mode + UI |
| `dama-vectors.json` | DAMA master and slave on the original FlexNet/32 (both builds, 27 cases): timed on-air traces against a scripted AXUDP station, with the application actions | **installed, not edited here**: an exported, behaviour-only vector set. Replayed by `apps/flux_channel/test/dama_vectors_test.exs` on a simulated clock |
| `flexapi-vectors.json` | the FlexNet-API mailbox (`flux_flexapi`): request/reply bytes per opcode, the connect and TX-buffer sequences, listen slots, monitor records with their on-air frames | **installed, not edited here**: an exported vector set. `sync-flexapi-vectors.sh <exported .json>` installs one and writes `flexapi-vectors.source` (schema, SHA-256, count, grades). Grades per vector: `measured` (the original FlexNet/32, live) / `derived` (from its interface behaviour) / `inferred`. Run by `sidecar/flux_flexapi/tests/flexapi_vectors.rs` (the mailbox server), `sidecar/flxapi32/src/vectors_test.rs` (the client shim) and `apps/flux_channel/test/flex_api_vectors_test.exs` (the core's feed) |

## Format

Each file is a JSON array of `{ "name", "in": <hex/fields>, "out": <hex/fields> }` cases, consumable
from both test suites:

- **Rust:** `cargo test` loads the JSON and asserts the NIF output matches.
- **Elixir:** ExUnit loads the same JSON and asserts the module output matches.

Keeping one shared data file means the Rust primitive and its Elixir wrapper are held to the identical
spec.

## Provenance

These vectors encode public protocol behaviour and are validated independently. They are mirrored here
as plain data; FluxNet includes no proprietary artifacts (see `../../docs/architecture.md` §
clean-room note).
