# AGENTS.md: how to work on FluxNet

For anyone changing this repository, human or AI. What FluxNet is: [README.md](README.md).
Why it is built this way: [docs/decisions.md](docs/decisions.md).

## 1. Clean-room (FD-6)
This repository holds only original work and public-protocol facts.
- Describe behaviour: "the node answers the caller only after the target has answered".
- Never add proprietary code or binaries, material derived from them, or references to studies of
  the original. This covers code, comments, docs, tests and commit messages.
- Measured input/output vectors are facts and are welcome.
- Use invented callsigns (`N0CALL`) in tests and examples.

## 2. Behaviour first, then code
1. Before building or changing a feature that must match FlexNet or a protocol, write down the
   expected behaviour as numbered cases: input → output, on which port, with which callsigns, and
   what happens on failure. Include what the other side sends **on its own** (probes, keepalives,
   timers), not only the frame formats.
2. If the expected behaviour is unknown, say so. Don't fill the gap with a plausible guess.
3. A deliberate difference from FlexNet gets an entry in `docs/decisions.md`.

## 3. Tests that can fail
- The acceptance test comes from the written cases, not from the code, and ideally from someone
  other than the implementer.
- Check what goes on air: source, destination, digipeater path, repeated bits, port.
- Test with several ports and at least three stations wherever a frame can cross ports.
- Something in the test has to play the other side: a TNC, a neighbour node, a mailbox.
- Don't change an existing expectation just to make it pass. First find out which side is right.

## 4. Claims need evidence
In `docs/compatibility.md`, the manual and the release notes:
- "Compatible" or ✅ needs a measurement or a real counterpart. Passing unit tests alone means
  "implemented, not verified".
- Everything postponed, simplified or untested is listed as a known limitation, in words a station
  operator understands. Go through that list before each release.

## 5. Before a commit
```console
$ mix format --check-formatted
$ mix compile --warnings-as-errors
$ mix test                                # from the umbrella root
$ bash scripts/check-clean-room.sh
```
For changed Rust crates also `cargo fmt --check`, `cargo clippy -- -D warnings` and `cargo test`.
- Report every test failure, also one that goes away on a rerun.
- Keep commits small, with a message that says what changes for the user of the station.
- Report plainly what was not tested, above all on real hardware.

## 6. Releases
The version lives in `VERSION` only; the scheme is in [dist/README.md](dist/README.md). A release is
a pushed tag `v<VERSION>`. Update `dist/RELEASE-NOTES.md` and both install guides (German and
English) with it. Pushing and tagging are the maintainer's call.
The project pages `README.md` (English) and `README.de.md` (German) are updated together, like the
install guides: status, hardware, what is tested and what isn't, and the pictures in `docs/images/`.
