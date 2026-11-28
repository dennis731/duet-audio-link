# duet

Raw real-time audio between two people. No DSP, no noise gate, no meeting lobby —
mic to speaker as if two amps share a cable. Built to stop fighting Zoom/Teams
compressors when playing music or instruments with someone.

## Status (v0, 28 Nov 2026)
- Core pipeline proven: capture-agnostic 48kHz mono PCM16, 20ms datagrams over UDP,
  jitter-buffered playback / file sink. Loopback test: 192000→192000 bytes, sample
  error 0.0 (bit-perfect).
- Binary: `swiftc -O Sources/main.swift -o duet -framework AVFoundation -framework Network`

## Usage
    ./duet --listen 5601                  # receive → speakers
    ./duet --peer HOST:5601 --mic         # send mic → HOST
    ./duet --peer HOST:5601 --in file.pcm # send a raw PCM file (48k mono int16)
    ./duet --listen 5601 --out got.pcm    # receive → file (no playback)

Note: first `--mic` run from Terminal triggers the macOS microphone permission prompt —
approve once, it sticks.

## Roadmap
1. **Pairing UX** — one big button: "Start" → share code/link. Uses Tailscale:
   tsnet (Go) or just `tailscale` CLI reachability; peer = tailnet name, no port
   forwarding, DERP relay fallback when NAT refuses direct.
2. **Opus music mode** (256–512kbps) optional for high-RTT links; keep raw PCM default.
3. Latency HUD (round-trip ms, buffer level) + stereo.
4. GUI shell (SwiftUI) once the CLI survives a real Whangārei↔Auckland session.

## Reference points
Sonobus / Jamulus / JackTrip — all prove the audio approach; duet's difference is
the install→code→play simplicity.
