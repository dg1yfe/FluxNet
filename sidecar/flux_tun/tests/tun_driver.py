"""Drive flux_tun over its Port protocol (packet: 4) for the Linux self-test."""
import os
import struct
import subprocess
import sys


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
    return ipv4([10, 250, 0, 2], [10, 250, 0, 1], 1, icmp)


class Sidecar:
    def __init__(self, exe):
        self.p = subprocess.Popen([exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def send(self, body):
        self.p.stdin.write(struct.pack("!I", len(body)) + body)
        self.p.stdin.flush()

    def recv(self):
        n = struct.unpack("!I", self.p.stdout.read(4))[0]
        return self.p.stdout.read(n)

    def config(self, name, mtu=256):
        self.send(bytes([1, len(name)]) + name.encode() + struct.pack("!H", mtu))

    def close(self):
        self.p.stdin.close()
        return self.p.wait(timeout=5)


def main(exe, dev, foreign):
    print("uid", os.getuid())
    s = Sidecar(exe)
    s.config(dev)
    st = s.recv()
    assert st[0] == 0x82 and st[1] == 1, f"attach failed: {st!r}"
    print("attached:", st[2:].decode())
    s.send(b"\x02" + echo_request())
    for _ in range(50):
        m = s.recv()
        if m[0] == 0x81 and m[1] >> 4 == 4 and m[10] == 1 and m[21] == 0:
            print("echo reply from", ".".join(map(str, m[13:17])))
            break
        print("skip", m[:4].hex())
    else:
        raise SystemExit("no echo reply")
    assert s.close() == 0, "flux_tun did not exit cleanly on stdin EOF"

    s = Sidecar(exe)
    s.config(foreign)
    st = s.recv()
    assert st[0] == 0x82 and st[1] == 2, f"expected a refusal: {st!r}"
    print("refused as expected:", st[2:].decode())
    s.close()
    print("flux_tun Linux self-test: OK")


if __name__ == "__main__":
    main(*sys.argv[1:])
