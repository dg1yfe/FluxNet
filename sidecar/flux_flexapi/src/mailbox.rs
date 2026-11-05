//! The `FlexNet API RAM` shared-memory mailbox — the 1224-byte request/reply
//! record that carries every FlexNet API call on NT-family Windows.
//!
//! Layout verified by reverse-engineering `Flxapi32.dll` (`flexnet_call`
//! @0x100027f0) and documented in the analysis project's `gateway-ipc.md`:
//!
//! | field    | off | dword | writer | meaning                                    |
//! |----------|-----|-------|--------|--------------------------------------------|
//! | ready    | 0   | [0]   | server | `== 2` when the region/server is ready     |
//! | req_pid  | 4   | [1]   | client | `_getpid()` of the caller (request id)     |
//! | ack_pid  | 8   | [2]   | server | echoes `req_pid` when the reply is done    |
//! | cmd      | 12  | [3]   | client | command number; server clears to 0 on done |
//! | cmd_echo | 16  | [4]   | server | echoes `cmd` (must match)                  |
//! | status   | 20  | [5]   | server | reply status; **nonzero = success**        |
//! | request  | 24  | [6…]  | client | input bytes (≤ 600)                        |
//! | reply    | 624 | [0x9C…] | server | output bytes (≤ 600)                      |
//!
//! A call succeeds iff `ack_pid == req_pid && cmd_echo == cmd && status != 0`.

/// Total size of the mailbox region, `0x4C8` bytes.
pub const MAILBOX_SIZE: usize = 1224;

/// Value the server writes to `ready` (dword[0]) once the region is live.
pub const READY_MARKER: u32 = 2;

// Byte offsets of the header dwords.
const OFF_READY: usize = 0;
const OFF_REQ_PID: usize = 4;
const OFF_ACK_PID: usize = 8;
const OFF_CMD: usize = 12;
const OFF_CMD_ECHO: usize = 16;
const OFF_STATUS: usize = 20;

/// Offset and capacity of the client's request data area.
pub const REQ_DATA_OFF: usize = 24;
pub const REQ_DATA_MAX: usize = 600;
/// Offset and capacity of the server's reply data area.
pub const REPLY_DATA_OFF: usize = 624;
pub const REPLY_DATA_MAX: usize = 600;

/// A typed view over a ≥1224-byte mutable buffer. The same view is used over a
/// heap buffer (tests) and over the `MapViewOfFile` pointer (the live server).
pub struct MailboxView<'a> {
    buf: &'a mut [u8],
}

impl<'a> MailboxView<'a> {
    /// Wrap a buffer. Panics if it is smaller than [`MAILBOX_SIZE`].
    pub fn new(buf: &'a mut [u8]) -> Self {
        assert!(buf.len() >= MAILBOX_SIZE, "mailbox buffer too small");
        Self { buf }
    }

    fn dword(&self, off: usize) -> u32 {
        u32::from_le_bytes(self.buf[off..off + 4].try_into().unwrap())
    }

    fn set_dword(&mut self, off: usize, v: u32) {
        self.buf[off..off + 4].copy_from_slice(&v.to_le_bytes());
    }

    // --- header accessors -----------------------------------------------------
    pub fn ready(&self) -> u32 {
        self.dword(OFF_READY)
    }
    /// Mark the region ready (server side): writes [`READY_MARKER`].
    pub fn set_ready(&mut self) {
        self.set_dword(OFF_READY, READY_MARKER);
    }
    pub fn req_pid(&self) -> u32 {
        self.dword(OFF_REQ_PID)
    }
    pub fn set_req_pid(&mut self, v: u32) {
        self.set_dword(OFF_REQ_PID, v);
    }
    pub fn ack_pid(&self) -> u32 {
        self.dword(OFF_ACK_PID)
    }
    pub fn set_ack_pid(&mut self, v: u32) {
        self.set_dword(OFF_ACK_PID, v);
    }
    pub fn cmd(&self) -> u32 {
        self.dword(OFF_CMD)
    }
    pub fn set_cmd(&mut self, v: u32) {
        self.set_dword(OFF_CMD, v);
    }
    pub fn cmd_echo(&self) -> u32 {
        self.dword(OFF_CMD_ECHO)
    }
    pub fn set_cmd_echo(&mut self, v: u32) {
        self.set_dword(OFF_CMD_ECHO, v);
    }
    pub fn status(&self) -> u32 {
        self.dword(OFF_STATUS)
    }
    pub fn set_status(&mut self, v: u32) {
        self.set_dword(OFF_STATUS, v);
    }

    // --- data areas -----------------------------------------------------------
    /// The client's request bytes (full 600-byte window; callers slice to the
    /// per-command request length).
    pub fn request_data(&self) -> &[u8] {
        &self.buf[REQ_DATA_OFF..REQ_DATA_OFF + REQ_DATA_MAX]
    }

    /// Write the server's reply bytes, truncated to the 600-byte window.
    /// Returns the number of bytes written.
    pub fn write_reply(&mut self, data: &[u8]) -> usize {
        let n = data.len().min(REPLY_DATA_MAX);
        self.buf[REPLY_DATA_OFF..REPLY_DATA_OFF + n].copy_from_slice(&data[..n]);
        n
    }

    /// Server: finish a request — echo the ids/cmd, set status, clear `cmd`.
    /// Mirrors what the client validates in `flexnet_call`.
    pub fn complete(&mut self, status: u32) {
        let pid = self.req_pid();
        let cmd = self.cmd();
        self.set_ack_pid(pid);
        self.set_cmd_echo(cmd);
        self.set_status(status);
        self.set_cmd(0); // server clears cmd to signal completion
    }

    /// Server: finish a request whose handler writes no status (a void handler
    /// or an opcode without a case): echo the ids/cmd and clear `cmd`, but leave
    /// `status` as the previous command set it, as both original kernels do.
    pub fn complete_keep_status(&mut self) {
        let pid = self.req_pid();
        let cmd = self.cmd();
        self.set_ack_pid(pid);
        self.set_cmd_echo(cmd);
        self.set_cmd(0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ready_marker_roundtrip() {
        let mut buf = vec![0u8; MAILBOX_SIZE];
        let mut mb = MailboxView::new(&mut buf);
        assert_eq!(mb.ready(), 0);
        mb.set_ready();
        assert_eq!(mb.ready(), READY_MARKER);
    }

    #[test]
    fn complete_echoes_and_clears() {
        let mut buf = vec![0u8; MAILBOX_SIZE];
        let mut mb = MailboxView::new(&mut buf);
        mb.set_req_pid(0x1234);
        mb.set_cmd(0x36); // ax_init
        mb.complete(1);
        assert_eq!(mb.ack_pid(), 0x1234);
        assert_eq!(mb.cmd_echo(), 0x36);
        assert_eq!(mb.status(), 1);
        assert_eq!(mb.cmd(), 0, "cmd must be cleared to signal completion");
    }

    #[test]
    fn reply_is_windowed_to_600() {
        let mut buf = vec![0u8; MAILBOX_SIZE];
        let mut mb = MailboxView::new(&mut buf);
        let big = vec![0xABu8; REPLY_DATA_MAX + 50];
        assert_eq!(mb.write_reply(&big), REPLY_DATA_MAX);
        // exactly the 600-byte window is written: last reply byte set…
        assert_eq!(buf[REPLY_DATA_OFF + REPLY_DATA_MAX - 1], 0xAB);
        // …and the byte just before the reply region (end of request area) is untouched
        assert_eq!(buf[REPLY_DATA_OFF - 1], 0);
    }

    #[test]
    #[should_panic]
    fn rejects_undersized_buffer() {
        let mut buf = vec![0u8; MAILBOX_SIZE - 1];
        let _ = MailboxView::new(&mut buf);
    }
}
