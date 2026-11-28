# duet

**Download the app:** https://github.com/dennis731/duet-audio-link/releases/latest
(Unzip → right-click Open first time → allow microphone. macOS 12+, Intel & Apple Silicon.)

Raw real-time audio between two people. No DSP, no noise gate, no meeting lobby —
mic to speaker as if two amps share a cable. Built to stop fighting Zoom/Teams
compressors when playing music or instruments with someone.

## Status (v1-punch, 28 Nov 2026)
- **Cross-machine verified:** iMac → Mac mini over Tailscale, firewall hole-punched:
  192000/192000 bytes, `cmp` = identical (bit-perfect), tailnet RTT 1.16ms, 0% loss.
- `duet-punch` (Sources/punch.swift) is the working transport: POSIX UDP bound socket +
  'P' ping punch (20Hz for 2s, then keepalive) — macOS application firewall never sees a
  pure inbound flow, so no admin/entitlements needed. Build:
  `swiftc -O Sources/punch.swift -o duet-punch -framework AVFoundation`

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
