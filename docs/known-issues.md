# Known issues

Defects that are understood but not fixed yet. Each entry says what is proven,
what is not, and what a fix needs.

## `FluxChannel.RawFd` leaks one file descriptor per `open/1`

- **What:** the fd received from `flux_rawfd` via `SCM_RIGHTS` is never closed.
  Every `RawFd.open/1` (each AXIP socket acquisition, e.g. per channel start or
  restart) leaves one fd open in the BEAM for the life of the VM.
- **Cause (proven from OTP source, `erts/emulator/nifs/unix/unix_socket_syncio.c`
  `essio_open_with_fd` and `prim_socket_nif.c` close):** `RawFd.wrap/2` calls
  `:socket.open(fd, …)`, which defaults to `dup: true`. OTP then `dup()`s the fd
  and closes only the duplicate on `:socket.close` (`closeOnClose`). The
  original fd stays open. With `dup: false` OTP never closes the fd at all.
- **Why not fixed:** OTP offers no call to `close()` a raw integer fd. A fix needs
  a tiny NIF (e.g. in `flux_native`, Unix-only) or a protocol change in which the
  helper and core agree on ownership differently.
- **Impact:** small, bounded by the number of AXIP socket acquisitions. Not
  related to the rare RawFdTest failure (2026-11-05), which needs the *wrapped*
  fd to be closed and reused; nothing closes the leaked one.
