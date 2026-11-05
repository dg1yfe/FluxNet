# Third-party notices

FluxNet itself is BSD-3-Clause ([LICENSE](LICENSE)). This file lists third-party code that is
compiled into FluxNet binaries, with the licence FluxNet uses it under and the notices those
licences require.

> **Scope.** For now this file covers the **`flux_as296` sidecar** (`sidecar/flux_as296/`), the
> first component whose dependencies were catalogued. The other components (the Elixir release
> and its Hex deps, `flux_native`, `flux_flexapi`, `flxapi32`, `flux_launcher`, `flux_rawfd`) are
> not catalogued here yet.

## `flux_as296` (the AS296 modem sidecar)

Crate versions are those in `sidecar/flux_as296/Cargo.lock` (2026-11-05).

| Code | Version | Licence offered | Used under | Where it ends up |
|---|---|---|---|---|
| **HIDAPI** (C library, Alan Ott / Signal 11 Software and contributors), vendored in the `hidapi` crate as `etc/hidapi/` | as shipped in `hidapi` 2.6.7 | **a choice of three**: GPL-3.0, a BSD-style licence, or the original HIDAPI licence | **the BSD-style licence** (`LICENSE-bsd.txt`) | **macOS builds only**: the crate compiles `etc/hidapi/mac/hid.c` (IOHIDManager). Linux and Windows builds use the crate's pure-Rust backends and contain no HIDAPI C code |
| `hidapi` crate (hidapi-rs) | 2.6.7 | MIT | MIT | all builds |
| `basic-udev` | 0.1.3 | MIT OR Apache-2.0 | MIT | Linux builds |
| `nix` | 0.30.1 | MIT | MIT | Linux builds |
| `bitflags` | 2.13.2 | MIT OR Apache-2.0 | MIT | Linux builds (via `nix`) |
| `cfg-if` | 1.0.5 | MIT OR Apache-2.0 | MIT | all builds |
| `libc` | 0.2.191 | MIT OR Apache-2.0 | MIT | Linux and macOS builds |
| `windows-sys` | 0.61.2 | MIT OR Apache-2.0 | MIT | Windows builds |
| `windows-link` | 0.2.1 | MIT OR Apache-2.0 | MIT | Windows builds |

Build-time only (not in the binary): `cc`, `pkg-config`, `shlex`, `find-msvc-tools` (all MIT OR
Apache-2.0). Test-only: `serde_json` and its dependencies.

### HIDAPI — BSD-style licence (the licence FluxNet uses it under)

HIDAPI is offered under GPL-3.0, a BSD-style licence, or the original HIDAPI licence, "at the
discretion of the user of HIDAPI" (`etc/hidapi/LICENSE.txt` in the `hidapi` crate). FluxNet
chooses the **BSD-style licence**:

```
Copyright (c) 2010, Alan Ott, Signal 11 Software
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

    * Redistributions of source code must retain the above copyright notice,
      this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above copyright
      notice, this list of conditions and the following disclaimer in the
      documentation and/or other materials provided with the distribution.
    * Neither the name of Signal 11 Software nor the names of its
      contributors may be used to endorse or promote products derived from
      this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```

### MIT licence (the `hidapi` crate and the Rust crates above)

Each crate is used under this licence text, with its own copyright line:

- `hidapi`: Copyright 2017 The hidapi-rs Developers
- `basic-udev`: Sean Cross (crate author; the crate ships no licence file)
- `nix`: Copyright (c) 2015 Carl Lerche + nix-rust Authors
- `bitflags`: Copyright (c) 2014 The Rust Project Developers
- `cfg-if`: Copyright (c) 2014 Alex Crichton
- `libc`: Copyright (c) The Rust Project Developers
- `windows-sys`, `windows-link`: Copyright (c) Microsoft Corporation.

```
Permission is hereby granted, free of charge, to any person obtaining a copy of this software and
associated documentation files (the "Software"), to deal in the Software without restriction,
including without limitation the rights to use, copy, modify, merge, publish, distribute,
sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial
portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT
NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES
OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```
