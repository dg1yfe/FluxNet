"""Drive flux_tun over its Port protocol (packet: 4) for the real-device self-tests.

  tun_driver.py linux   <flux_tun> <device> <foreign device>
  tun_driver.py macos   <flux_tun> [refuse]
  tun_driver.py windows <flux_tun> <adapter name>

The host side is 10.250.0.1, the far end of the device 10.250.0.2. Each mode
checks both directions through a real device:
  * radio -> host: inject an ICMP echo request from 10.250.0.2 to 10.250.0.1
    (PACKET to the sidecar) and expect the OS's echo reply back as a PACKET;
  * host -> radio (macOS, Windows): send a UDP datagram to 10.250.0.2 from a
    socket and expect it as a PACKET.
"""
import os
import queue
import socket
import struct
import subprocess
import sys
import threading
import time

HOST = [10, 250, 0, 1]
FAR = [10, 250, 0, 2]


def csum(b):
    if len(b) % 2:
        b += b"\0"
    s = sum(struct.unpack("!%dH" % (len(b) // 2), b))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return ~s & 0xFFFF


def ipv4(src, dst, proto, payload):
    h = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(payload), 0x1234, 0, 64, proto, 0,
                    bytes(src), bytes(dst))
    h = h[:10] + struct.pack("!H", csum(h)) + h[12:]
    return h + payload


def echo_request():
    icmp = struct.pack("!BBHHH", 8, 0, 0, 0x4242, 1) + b"flux_tun self-test"
    icmp = icmp[:2] + struct.pack("!H", csum(icmp)) + icmp[4:]
    return ipv4(FAR, HOST, 1, icmp)


class Sidecar:
    def __init__(self, exe):
        self.p = subprocess.Popen([exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.q = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while True:
            h = self.p.stdout.read(4)
            if len(h) < 4:
                self.q.put(None)
                return
            self.q.put(self.p.stdout.read(struct.unpack("!I", h)[0]))

    def send(self, body):
        self.p.stdin.write(struct.pack("!I", len(body)) + body)
        self.p.stdin.flush()

    def recv(self, timeout=20):
        try:
            m = self.q.get(timeout=timeout)
        except queue.Empty:
            raise SystemExit("timed out waiting for flux_tun")
        if m is None:
            raise SystemExit("flux_tun closed its stdout")
        return m

    def config(self, name, mtu=576, addrs=(), routes=()):
        body = bytes([1, len(name)]) + name.encode() + struct.pack("!H", mtu)
        if addrs or routes:
            body += bytes([len(addrs)]) + b"".join(bytes(a) + bytes([32]) for a in addrs)
            body += bytes([len(routes)]) + b"".join(bytes(n) + bytes([l]) for n, l in routes)
        self.send(body)

    def close(self):
        self.p.stdin.close()
        return self.p.wait(timeout=10)


def state(s):
    while True:
        m = s.recv()
        if m[0] == 0x82:
            return m[1], m[2:].decode(errors="replace")
        if m[0] == 0x85:
            print("log:", m[2:].decode(errors="replace"))


def expect_echo_reply(s):
    for attempt in range(10):
        s.send(b"\x02" + echo_request())
        deadline = time.time() + 2
        while time.time() < deadline:
            try:
                m = s.q.get(timeout=max(0.05, deadline - time.time()))
            except queue.Empty:
                break
            if m is None:
                raise SystemExit("flux_tun closed its stdout")
            if m[0] == 0x81 and m[1] >> 4 == 4 and m[10] == 1 and m[21] == 0:
                print("echo reply from", ".".join(map(str, m[13:17])))
                return
            print("skip", m[:4].hex())
    raise SystemExit("no echo reply")


def expect_host_datagram(s):
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    far = ".".join(map(str, FAR))
    for attempt in range(10):
        try:
            u.sendto(b"flux_tun host->radio", (far, 9))
        except OSError as e:
            print("sendto:", e)
        deadline = time.time() + 2
        while time.time() < deadline:
            try:
                m = s.q.get(timeout=max(0.05, deadline - time.time()))
            except queue.Empty:
                break
            if m is None:
                raise SystemExit("flux_tun closed its stdout")
            if m[0] == 0x81 and m[10] == 17 and list(m[17:21]) == FAR:
                print("host datagram to", far, "read from the device")
                return
            print("skip", m[:4].hex())
    raise SystemExit("the host's datagram to %s never reached the device" % far)


def linux(exe, dev, foreign):
    print("uid", os.getuid())
    s = Sidecar(exe)
    s.config(dev)
    st, info = state(s)
    assert st == 1, f"attach failed: {info}"
    print("attached:", info)
    expect_echo_reply(s)
    assert s.close() == 0, "flux_tun did not exit cleanly on stdin EOF"

    s = Sidecar(exe)
    s.config(foreign)
    st, info = state(s)
    assert st == 2, f"expected a refusal: {info}"
    print("refused as expected:", info)
    s.close()
    print("flux_tun Linux self-test: OK")


def macos(exe, refuse=None):
    print("uid", os.getuid())
    s = Sidecar(exe)
    s.config("fluxnet0")
    st, info = state(s)
    if refuse:
        assert st == 2, f"expected a refusal: {info}"
        print("refused as expected:", info)
        s.close()
        return
    assert st == 1, f"utun failed: {info}"
    print("up:", info)
    expect_echo_reply(s)
    expect_host_datagram(s)
    assert s.close() == 0, "flux_tun did not exit cleanly on stdin EOF"
    print("flux_tun macOS self-test: OK")


def windows(exe, name):
    s = Sidecar(exe)
    s.config(name, 576, [HOST], [(FAR, 32)])
    st, info = state(s)
    assert st == 1, f"Wintun failed: {info}"
    print("up:", info)
    # the adapter must really have MTU 576 (not Wintun's default 65535)
    assert "(MTU 576)" in info, f"adapter MTU is not 576: {info}"
    expect_host_datagram(s)
    expect_echo_reply(s)
    assert s.close() == 0, "flux_tun did not exit cleanly on stdin EOF"
    print("flux_tun Windows self-test: OK")


if __name__ == "__main__":
    {"linux": linux, "macos": macos, "windows": windows}[sys.argv[1]](*sys.argv[2:])
