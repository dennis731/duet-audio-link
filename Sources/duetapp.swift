// Duet.app — GUI shell around the proven hole-punch transport.
// macOS 12+ compatible SwiftUI (CLT-buildable). One file: transport + audio + UI.
import AVFoundation
import Darwin
import Foundation
import SwiftUI

let SR = 48000.0
let CHUNK = 960
let BYTES = CHUNK * 2
let DEFAULT_PORT: UInt16 = 5601

func dieNever(_ m: String) -> Never { FileHandle.standardError.write(Data("duet: \(m)\n".utf8)); exit(1) }

// MARK: - UDP (POSIX, bound, non-blocking; both sides dial = firewall punch)
final class UDPSock {
    let fd: Int32
    init(bindPort: UInt16) {
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { dieNever("socket") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = bindPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        let b = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard b == 0 else { dieNever("bind :\(bindPort)") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
    }
    static func resolve(_ host: String, port: UInt16) -> sockaddr_in? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_DGRAM,
                             ai_protocol: IPPROTO_UDP, ai_addrlen: 0,
                             ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let r = res else { return nil }
        defer { freeaddrinfo(r) }
        return r.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
    }
    func send(_ data: Data, to addr: sockaddr_in) {
        var a = addr
        _ = data.withUnsafeBytes { raw in
            withUnsafePointer(to: &a) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
    func receiveNow() -> Data? {
        var buf = [UInt8](repeating: 0, count: 65536)
        var from = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(fd, &buf, buf.count, 0, $0, &len)
            }
        }
        guard n > 0 else { return nil }
        return Data(buf[0..<n])
    }
}

// MARK: - Audio (mic tap -> int16 48k out; rx jitter -> player)
final class AudioIO {
    let eng = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SR, channels: 1, interleaved: false)!
    var sendBuf = Data()
    var rx = [Data]()
    var rxLock = NSLock()
    var conv: AVAudioConverter?
    var playing = false
    var micLevel = 0.0          // 0..1
    var spkLevel = 0.0
    var muted = false

    init() {
        eng.attach(player)
        eng.connect(player, to: eng.mainMixerNode, format: format)
        do { try eng.start() } catch { print("engine start failed: \(error)") }
        if eng.isRunning { player.play(); playing = true }
        let input = eng.inputNode
        let inf = input.outputFormat(forBus: 0)
        guard inf.sampleRate > 1000 else { print("no mic device"); return }
        input.installTap(onBus: 0, bufferSize: 1024, format: inf) { [weak self] buf, _ in
            guard let self = self else { return }
            if self.conv == nil || abs(self.conv!.inputFormat.sampleRate - buf.format.sampleRate) > 1 {
                self.conv = AVAudioConverter(from: buf.format, to: self.format)
            }
            let out = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: AVAudioFrameCount(buf.frameLength * 2))!
            var err: NSError?
            var done = false
            _ = self.conv!.convert(to: out, error: &err) { _, st in
                if done { st.pointee = .noDataNow; return nil }
                done = true; st.pointee = .haveData; return buf
            }
            guard let fl = out.floatChannelData else { return }
            let n = Int(out.frameLength)
            guard n > 0 else { return }
            let src = UnsafeBufferPointer(start: fl[0], count: n)
            var peak = 0.0
            let i16 = (0..<n).map { s -> Int16 in
                let v = max(-1, min(1, src[s]))
                if Double(abs(v)) > peak { peak = Double(abs(v)) }
                return Int16((v * 32767).rounded())
            }
            self.micLevel = peak
            let payload = self.muted ? [Int16](repeating: 0, count: n) : i16
            payload.withUnsafeBufferPointer { self.sendBuf.append(Data(buffer: $0)) }
        }
    }
    func pushRx(_ d: Data) {
        var off = 0
        rxLock.lock()
        while off + BYTES <= d.count { rx.append(d.subdata(in: off..<(off + BYTES))); off += BYTES }
        if rx.count > 25 { rx.removeFirst(rx.count - 25) }   // hard cap, keep latency sane
        rxLock.unlock()
    }
    func drainPlayback() {
        guard playing else { rxLock.lock(); rx.removeAll(); rxLock.unlock(); return }
        rxLock.lock()
        var drained = 0
        while rx.count > 0, drained < 4 {
            let chunk = rx.removeFirst()
            drained += 1
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(CHUNK))!
            b.frameLength = AVAudioFrameCount(CHUNK)
            var peak = 0.0
            chunk.withUnsafeBytes { raw in
                let ints = raw.bindMemory(to: Int16.self)
                for i in 0..<CHUNK {
                    let f = Float(ints[i]) / 32768.0
                    b.floatChannelData![0][i] = f
                    if Double(abs(f)) > peak { peak = Double(abs(f)) }
                }
            }
            spkLevel = peak
            player.scheduleBuffer(b, at: nil, options: [])
        }
        rxLock.unlock()
    }
}

// MARK: - session state
final class Session: ObservableObject {
    enum Phase { case idle, live, off }
    @Published var phase: Phase = .idle
    @Published var link = ""
    @Published var statusText = "Ready."
    @Published var rttMs = -1.0
    @Published var rxBytes = 0
    @Published var txBytes = 0
    @Published var mic = 0.0
    @Published var spk = 0.0
    @Published var muted = false

    let audio = AudioIO()
    var sock: UDPSock?
    var peer: sockaddr_in?
    var timer: Timer?
    var pingSent = [Data: Date]()   // token -> send wall time
    var lastPing = Date()
    var keep = Date()

    func localIP() -> String {
        // tailscale first, en0 fallback
        for bin in ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale"] {
            if FileManager.default.isExecutableFile(atPath: bin),
               let out = Self.run(bin, ["ip", "-4"])?.trimmingCharacters(in: .whitespacesAndNewlines),
               out.hasPrefix("100.") { return out }
        }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "127.0.0.1" }
        defer { freeifaddrs(ifaddr) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let flags = Int32(cur.pointee.ifa_flags)
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               String(cString: cur.pointee.ifa_name) == "en0",
               flags & IFF_UP != 0 {
                var storage = sa.pointee
                return withUnsafePointer(to: &storage) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(sp, socklen_t(MemoryLayout<sockaddr_in>.size),
                                       &host, socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST) == 0 {
                            return String(cString: host)
                        }
                        return "0.0.0.0"
                    }
                }
            }
            p = cur.pointee.ifa_next
        }
        return "127.0.0.1"
    }
    static func run(_ path: String, _ args: [String]) -> String? {
        let t = Process()
        t.executableURL = URL(fileURLWithPath: path)
        t.arguments = args
        let pipe = Pipe()
        t.standardOutput = pipe
        t.standardError = FileHandle.nullDevice
        do { try t.run() } catch { return nil }
        t.waitUntilExit()
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: d, encoding: .utf8)
    }
    func tailscaleState() -> String {
        let app = FileManager.default.fileExists(atPath: "/Applications/Tailscale.app")
        let cli = FileManager.default.isExecutableFile(atPath: "/usr/local/bin/tailscale")
        if !app && !cli { return "not-installed" }
        if let out = Self.run("/Applications/Tailscale.app/Contents/MacOS/Tailscale", ["ip", "-4"])?.trimmingCharacters(in: .whitespacesAndNewlines), out.hasPrefix("100.") { return "ready" }
        if let out = Self.run("/usr/local/bin/tailscale", ["ip", "-4"])?.trimmingCharacters(in: .whitespacesAndNewlines), out.hasPrefix("100.") { return "ready" }
        return "installed-off"
    }
    func installTailscale() {
        NSWorkspace.shared.open(URL(string: "https://tailscale.com/download/mac")!)
    }
    func loginTailscale() {
        let bin = FileManager.default.fileExists(atPath: "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
            ? "/Applications/Tailscale.app/Contents/MacOS/Tailscale" : "/usr/local/bin/tailscale"
        let t = Process()
        t.executableURL = URL(fileURLWithPath: bin)
        t.arguments = ["up"]
        try? t.run()   // launches browser flow async; harmless if it needs the app's helper
    }
    func generateLink(port: UInt16 = DEFAULT_PORT) {
        let ip = localIP()
        link = "duet://join?host=\(ip)&port=\(port)&name=\(ProcessInfo.processInfo.hostName.replacingOccurrences(of: " ", with: "-"))"
    }
    func start(port: UInt16 = DEFAULT_PORT) {
        stopSession()
        sock = UDPSock(bindPort: port)
        generateLink(port: port)
        phase = .off   // waiting for peer traffic
        statusText = "Session open — send the link. (Self-test: your own IP shown)"
        kick()
    }
    func join(url: String) {
        stopSession()
        guard let q = URLComponents(string: url),
              let host = q.queryItems?.first(where: { $0.name == "host" })?.value,
              !host.isEmpty else { statusText = "Not a duet link — paste the whole duet://… address."; return }
        let port = UInt16(q.queryItems?.first(where: { $0.name == "port" })?.value ?? "") ?? DEFAULT_PORT
        peer = UDPSock.resolve(host, port: port)
        guard peer != nil else { statusText = "Can't reach \(host) yet — on the same network/tailnet? Try after both are up."; return }
        sock = UDPSock(bindPort: DEFAULT_PORT)
        phase = .live
        statusText = "Punching to \(host):\(port)…"
        kick()
    }
    private func kick() {
        timer = Timer.scheduledTimer(withTimeInterval: Double(CHUNK) / SR, repeats: true) { [weak self] _ in self?.tick() }
    }
    private func tick() {
        guard let sock = sock else { return }
        let now = Date()
        if let p = peer, now.timeIntervalSince(lastPing) > (now.timeIntervalSince(keep) < 4 ? 0.02 : 60) {
            sock.send(Data([0x50]), to: p)
            lastPing = now
        }
        while audio.sendBuf.count >= BYTES, let p = peer {
            sock.send(audio.sendBuf.subdata(in: 0..<BYTES), to: p)
            audio.sendBuf.removeSubrange(0..<BYTES)
            txBytes += BYTES
        }
        for _ in 0..<6 {
            guard let (d, from) = sock.receiveFrom(), d.count > 0 else { break }
            if peer == nil {
                peer = from; keep = now; lastPing = Date.distantPast
                if phase == .off { phase = .live; statusText = "Connected." }
            }
            switch d[d.startIndex] {
            case 0x50:  break
            case 0x52:
                let tok = d.subdata(in: (d.startIndex+1)..<min(d.startIndex+9, d.count))
                var q = Data([0x51]); q.append(tok)
                sock.send(q, to: from)
            case 0x51:
                let tok = d.subdata(in: (d.startIndex+1)..<min(d.startIndex+9, d.count))
                if let t0 = pingSent[tok] { rttMs = now.timeIntervalSince(t0) * 1000 }
            default:
                rxBytes += d.count
                audio.pushRx(d)
            }
        }
        if peer != nil, rttMs < 0 || now.timeIntervalSince(lastRtt) > 2 {
            lastRtt = now
            let t0 = now.timeIntervalSince1970
            let token = withUnsafeBytes(of: t0) { Data($0) }
            if token.count == 8 { pingSent[token] = now }
            var msg = Data([0x52]); msg.append(token)
            sock.send(msg, to: peer!)
        }
        audio.drainPlayback()
        if now.timeIntervalSince(lastUI) > 0.4 {
            lastUI = now
            mic = audio.micLevel; spk = audio.spkLevel
            audio.muted = muted
        }
    }
    private var lastRtt = Date.distantPast
    private var lastUI = Date.distantPast
    func stopSession() {
        timer?.invalidate(); timer = nil
        sock = nil; peer = nil
        phase = .idle
        link = ""; txBytes = 0; rxBytes = 0; rttMs = -1
    }
}

// NOTE: host-side needs the SENDER ADDRESS of first inbound packet. receiveNow() above
// discards it; app uses receiveFrom() variant below via extension.
extension UDPSock {
    func receiveFrom() -> (Data, sockaddr_in)? {
        var buf = [UInt8](repeating: 0, count: 65536)
        var from = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(fd, &buf, buf.count, 0, $0, &len)
            }
        }
        guard n > 0 else { return nil }
        return (Data(buf[0..<n]), from)
    }
}

// MARK: - UI
struct Meter: View {
    let label: String
    let value: Double
    var body: some View {
        HStack {
            Text(label).frame(width: 34, alignment: .leading).font(.caption)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.gray.opacity(0.2))
                    Capsule().fill(value > 0.95 ? Color.orange : Color.green)
                        .frame(width: max(2, g.size.width * min(1, value)))
                }
            }.frame(height: 8)
        }
    }
}

struct ContentView: View {
    @ObservedObject var s: Session
    init(session: Session) { _s = ObservedObject(wrappedValue: session) }
    @State private var paste = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("🎸 Duet").font(.title2.bold())
                Spacer()
                Circle().fill(statusColor).frame(width: 10, height: 10)
                Text(statusWord).font(.caption)
            }
            Divider()
            Text(tailscaleRow).font(.callout).foregroundColor(.secondary)
            HStack {
                Button("Install Tailscale") { s.installTailscale() }
                    .disabled(tsState != "not-installed")
                Button("Sign in to Tailscale") { s.loginTailscale() }
                    .disabled(tsState != "installed-off")
                Spacer()
            }
            Divider()
            if s.phase == .idle {
                Button(action: { s.start() }) {
                    Text("Start a session").frame(maxWidth: .infinity).padding(6)
                }.controlSize(.large)
                TextField("…or paste a duet:// link", text: $paste)
                    .textFieldStyle(.roundedBorder)
                Button("Join") { s.join(url: paste) }.disabled(paste.isEmpty)
            } else {
                if !s.link.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Your link — send this to them:").font(.caption)
                        HStack {
                            TextField("", text: .constant(s.link)).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(s.link, forType: .string)
                            }
                        }
                    }
                }
                Meter(label: "in", value: s.mic)
                Meter(label: "out", value: s.spk)
                Toggle("Mute my mic", isOn: $s.muted)
                HStack(spacing: 20) {
                    Text(s.rttMs >= 0 ? String(format: "latency %.1f ms", s.rttMs) : "latency —")
                    Text("↓ \(s.rxBytes/1024) KB ↑ \(s.txBytes/1024) KB").font(.caption)
                }.font(.callout)
                Button("Stop", role: .destructive) { s.stopSession() }
            }
            Text(s.statusText).font(.footnote).foregroundColor(.secondary)
        }
        .padding(20)
        .frame(width: 440, height: 420)
    }
    var tsState: String { s.tailscaleState() }
    var tailscaleRow: String {
        switch tsState {
        case "ready": return "Tailscale: connected · my address \(s.localIP())"
        case "installed-off": return "Tailscale: installed, not signed in"
        default: return "Tailscale: not installed — needed to connect over the internet"
        }
    }
    var statusColor: Color {
        switch s.phase { case .idle: return .gray; case .off: return .yellow; case .live: return .green }
    }
    var statusWord: String {
        switch s.phase { case .idle: return "offline"; case .off: return "waiting"; case .live: return "LIVE" }
    }
}

@main
struct DuetGUI: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var s = Session()
    var body: some Scene {
        WindowGroup {
            ContentView(session: s)
                .onAppear { appDelegate.session = s; appDelegate.handlePending() }
        }
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
final class AppDelegate: NSObject, NSApplicationDelegate {
    var session: Session?
    var pendingURL: String?
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let u = urls.first else { return }
        let str = u.absoluteString
        if let s = session { s.join(url: str) } else { pendingURL = str }
    }
    func handlePending() {
        if let p = pendingURL, let s = session { s.join(url: p); pendingURL = nil }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}
