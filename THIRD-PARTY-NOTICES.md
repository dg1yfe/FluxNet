# Third-party notices

FluxNet itself is BSD-3-Clause ([LICENSE](LICENSE)). This file lists third-party code that is
compiled into FluxNet binaries, with the licence FluxNet uses it under and the notices those
licences require.

> **Scope.** For now this file covers the **`flux_as296` sidecar** (`sidecar/flux_as296/`) and
> the **`flux_tun` sidecar** (`sidecar/flux_tun/`), plus the Wintun driver DLL shipped with it on
> Windows. The other components (the Elixir release and its Hex deps, `flux_native`,
> `flux_flexapi`, `flxapi32`, `flux_launcher`, `flux_rawfd`) are not catalogued here yet.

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

## `flux_tun` (the IP-over-AX.25 TUN sidecar) and `flux_tun_helper`

Crate versions are those in `sidecar/flux_tun/Cargo.lock` (2026-11-06). Linux builds contain only
`libc`. macOS and Windows builds use `tun-rs` and its dependencies:

| Code | Version | Licence offered | Used under | Where it ends up |
|---|---|---|---|---|
| `tun-rs` | 2.8.11 | Apache-2.0 | Apache-2.0 | macOS and Windows builds |
| `route_manager` | 0.2.17 | Apache-2.0 | Apache-2.0 | macOS builds |
| `libc` | 0.2.191 | MIT OR Apache-2.0 | MIT | all builds |
| `bytes` | 1.12.1 | MIT | MIT | macOS and Windows builds |
| `bitflags` | 2.13.2 | MIT OR Apache-2.0 | MIT | macOS and Windows builds |
| `byteorder` | 1.5.0 | Unlicense OR MIT | MIT | macOS and Windows builds |
| `cfg-if` | 1.0.5 | MIT OR Apache-2.0 | MIT | macOS and Windows builds |
| `getifaddrs` | 0.6.2 | MIT OR Apache-2.0 | MIT | macOS and Windows builds |
| `ipnet` | 2.12.2 | MIT OR Apache-2.0 | MIT | macOS and Windows builds |
| `log` | 0.4.35 | MIT OR Apache-2.0 | MIT | macOS and Windows builds |
| `nix` | 0.31.3 | MIT | MIT | macOS builds |
| `memoffset` | 0.9.1 | MIT | MIT | macOS builds (via `nix`) |
| `netconfig-rs` | 0.1.6 | MIT | MIT | Windows builds |
| `encoding_rs` | 0.8.44 | (Apache-2.0 OR MIT) AND BSD-3-Clause | MIT, and BSD-3-Clause for its WHATWG data | Windows builds |
| `libloading` | 0.9.0 | ISC | ISC | Windows builds (loads `wintun.dll`) |
| `winreg` | 0.56.0 | MIT | MIT | Windows builds |
| `widestring` | 1.2.1 | MIT OR Apache-2.0 | MIT | Windows builds |
| `scopeguard` | 1.2.0 | MIT OR Apache-2.0 | MIT | Windows builds |
| `simdutf8` | 0.1.5 | MIT OR Apache-2.0 | MIT | Windows builds |
| `core_detect` | 1.0.0 | MIT/Apache-2.0 | MIT | Windows builds |
| `multiversion_no_op` | 1.0.0 | Apache-2.0 OR MIT | MIT | Windows builds |
| `thiserror` | 2.0.21 | MIT OR Apache-2.0 | MIT | Windows builds |
| `windows`, `windows-core`, `windows-collections`, `windows-future`, `windows-numerics`, `windows-result`, `windows-strings`, `windows-threading`, `windows-sys`, `windows-link` | 0.61.3, 0.61.2, 0.2.0, 0.2.1, 0.2.0, 0.3.4, 0.4.2, 0.1.0, 0.61.2, 0.1.3 and 0.2.1 (in that order) | MIT OR Apache-2.0 | MIT | Windows builds |

Build-time only (procedural macros, not in the binary): `proc-macro2`, `quote`, `syn`,
`unicode-ident`, `thiserror-impl`, `windows-implement`, `windows-interface`.

MIT copyright lines (the MIT text is the one above): `bytes` Copyright (c) 2018 Carl Lerche;
`byteorder` Copyright (c) 2015 Andrew Gallant; `getifaddrs` Matt Mastracci (crate author; its
licence file has no copyright line); `ipnet` Copyright 2017 Juniper Networks, Inc.; `log`,
`bitflags` Copyright (c) 2014 The Rust Project Developers; `core_detect` Copyright (c) 2017-2020
The Rust Project Developers; `memoffset` Copyright (c) 2017 Gilad Naaman; `netconfig-rs` Copyright
(c) 2022 Alexander Shishenko; `winreg` Copyright (c) 2015 Igor Shaula; `scopeguard` Copyright (c)
2016-2019 Ulrik Sverdrup "bluss" and scopeguard developers; `simdutf8` Hans Kratz (crate author);
`widestring` the widestring developers (no copyright line in its licence file); `thiserror` David
Tolnay (crate author); `encoding_rs`, `multiversion_no_op` Copyright Mozilla Foundation; `windows*`
Copyright (c) Microsoft Corporation; `nix` Copyright (c) 2015 Carl Lerche + nix-rust Authors;
`cfg-if` Copyright (c) 2014 Alex Crichton; `libc` Copyright (c) The Rust Project Developers.

### `tun-rs` and `route_manager` — Apache License 2.0

`tun-rs`: Copyright 2024 tun-rs. `route_manager`: its licence file carries the unfilled
template line. Neither crate ships a NOTICE file.

```

                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright 2024 tun-rs

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.
```

### `libloading` — ISC licence

```
Copyright © 2015, Simonas Kazlauskas

Permission to use, copy, modify, and/or distribute this software for any purpose with or without
fee is hereby granted, provided that the above copyright notice and this permission notice appear
in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH REGARD TO THIS
SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE
AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT,
NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF
THIS SOFTWARE.
```

### `encoding_rs` — WHATWG data (BSD-3-Clause)

```
Copyright © WHATWG (Apple, Google, Mozilla, Microsoft).

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## Wintun (`wintun.dll`, Windows bundle only)

The Windows bundle ships the prebuilt, signed `wintun.dll` from
`https://www.wintun.net/builds/wintun-0.14.1.zip` (SHA-256
`07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51`, as published on wintun.net),
unmodified, next to `flux_tun.exe`, which uses it only through the `wintun.h` API. It is
WireGuard LLC's, under its "Prebuilt Binaries License", shipped in the bundle as
`wintun-LICENSE.txt`. It is never committed to this repository; the build fetches it and checks the
hash.

