#!/bin/bash
# build-lab-i686-gnu.sh - LAB-ONLY cross-build of the 32-bit flxapi32.dll on a non-Windows host
# (macOS/Linux) with MinGW: `rustup target add i686-pc-windows-gnu` + `i686-w64-mingw32-gcc`.
#
# Release builds stay i686-pc-windows-msvc on Windows (dist/build.ps1 / CI). This exists so the
# shim can be iterated in a test VM without a Windows build host.
#
# Quirk: Rust's i686-pc-windows-gnu std references `_Unwind_Resume` (DWARF unwinding), while e.g.
# Homebrew's mingw-w64 i686 toolchain is SJLJ (only `_Unwind_SjLj_Resume`). The DLL is built with
# panic = "abort", so unwinding never happens; a trap stub is linked in through the linker command
# line only (not through the crate, which would add an export).
#
# Output: target/i686-pc-windows-gnu/release/flxapi32.dll
set -euo pipefail
cd "$(dirname "$0")"
CC=${CC:-i686-w64-mingw32-gcc}
command -v "$CC" >/dev/null || { echo "$CC not found (MinGW i686 toolchain)" >&2; exit 1; }
mkdir -p target/gnu-stub
cat > target/gnu-stub/unwind_stub.c <<'EOF'
/* LAB-ONLY: satisfy std's DWARF _Unwind_Resume reference on an SJLJ MinGW; panic=abort means
   it is never reached. */
void _Unwind_Resume(void *exc) { (void)exc; __builtin_trap(); }
EOF
"$CC" -O2 -c target/gnu-stub/unwind_stub.c -o target/gnu-stub/unwind_stub.o
RUSTFLAGS="${RUSTFLAGS:-} -C link-arg=$PWD/target/gnu-stub/unwind_stub.o" \
    cargo build --release --target i686-pc-windows-gnu "$@"
ls -l target/i686-pc-windows-gnu/release/flxapi32.dll
