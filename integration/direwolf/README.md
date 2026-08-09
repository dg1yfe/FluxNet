# FluxNet ⇄ Direwolf interop test (radio-less)

Proves FluxNet interoperates with a real, third-party soundcard TNC
([Direwolf](https://github.com/wb2osz/direwolf)) — its KISS framing and on-air
AX.25 encoding are modulated to 1200-baud AFSK, demodulated, and round-tripped
correctly — **without any radio hardware**.

The trick is a virtual audio loopback ([BlackHole](https://existential.audio/blackhole)):
Direwolf's transmit audio is fed straight back into its own receiver.

```
FluxNet ──KISS/TCP──▶ Direwolf ──1200 AFSK──▶ BlackHole ──▶ Direwolf ──KISS/TCP──▶ FluxNet
 (L2 gen_statem)       (modulator)          (loopback)     (demodulator)      (L2 gen_statem)
```

Two FluxNet stations (`TEST-1`, `TEST-2`) share the one Direwolf instance (both
connect to its KISS-over-TCP port; Direwolf broadcasts received frames to all
KISS clients, exactly like a shared RF channel). Callsign-pair routing in
`FluxChannel.KISS.TCP` delivers each frame to the right link.

## Prerequisites (macOS example)

```console
$ brew install direwolf
$ brew install blackhole-2ch      # virtual audio loopback device
```

(On Linux, use a snd-aloop ALSA loopback and set `ADEVICE plughw:Loopback,...`.)

## Run

1. Start Direwolf with the loopback config (from this directory):

   ```console
   $ direwolf -t 0 -c direwolf.conf
   ...
   Audio device for both receive and transmit: BlackHole 2ch  (channel 0)
   Ready to accept KISS TCP client application 0 on port 8001 ...
   ```

2. In another terminal, from the umbrella root, run the QSO driver:

   ```console
   $ mix run integration/direwolf/qso_loopback.exs
   ```

## Expected output

```
=== 1. Connect  TEST-1 -> TEST-2  (over Direwolf 1200 AFSK / BlackHole) ===
    RF   TEST-1>TEST-2 [sabm]
    L2   :connected
    RF   TEST-2>TEST-1 [ua]
    L2   :connected
=== connect: :ok ===

=== 2. Data  TEST-1 -> TEST-2 : "Hello over the air, de TEST-1\r" ===
    L2   {:data, "Hello over the air, de TEST-1\r"}
=== data: :ok ===

=== 3. Disconnect ===
    RF   TEST-1>TEST-2 [i] "Hello over the air, de TEST-1\r"
    RF   TEST-2>TEST-1 [rr]
    ...
=== disconnect: :ok ===

# RESULT: PASS — full connected-mode QSO over Direwolf
```

`RF` lines are frames actually demodulated from the audio loopback (via the
channel's `monitor/2` hook); `L2` lines are the state-machine events. Verified
with **Direwolf 1.8.1**.

## Notes

- **`FULLDUP ON` is required** in the Direwolf config: on a single-instance
  loopback the receiver must run while transmitting, or Direwolf never hears its
  own audio.
- The device name `"BlackHole 2ch"` contains a space and **must be quoted** in
  `ADEVICE`.
- Generous `t1` (8 s) in the driver accommodates real modem TX timing (TXDELAY +
  audio duration); nothing here is latency-sensitive.
