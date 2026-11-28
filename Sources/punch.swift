// duet — POSIX UDP transport with hole-punch (no listener socket; both sides dial).
// Replaces NWListener/NWConnection data path so the macOS app firewall never sees a
// pure inbound flow. Usage: duet --punch HOST[:PORT] [--port LOCALPORT] [--mic | --in FILE] [--play | --out FILE]
import AVFoundation
import Foundation
import Darwin

let SR = 48000.0
let CHUNK = 960                    // samples per packet (20 ms)
let BYTES = CHUNK * 2              // int16 mono
let PUNCH_PORT_DEFAULT: UInt16 = 5601

func die(_ m: String) -> Never { FileHandle.standardError.write(Data("duet: \(m)\n".utf8)); exit(1) }

// MARK: - socket
final class UDPSock {
    let fd: Int32
    init(bindPort: UInt16) {
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { die("socket: \(String(cString: strerror(errno)))") }
        // non-blocking set after bind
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
        guard b == 0 else { die("bind :\(bindPort): \(String(cString: strerror(errno)))") }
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
    func setNonBlocking() {
        let fl = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK)
    }
    /// non-blocking receive; nil when nothing queued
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
    func close() { Darwin.close(fd) }
}

// MARK: - audio
final class Audio {
    let eng = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SR, channels: 1, interleaved: false)!
    var sendBuf = Data()          // int16 pending send
    var rx = [Data]()             // jitter: chunks of exactly BYTES int16
    var rxLock = NSLock()
    var conv: AVAudioConverter?
    var framesPlayed = 0, framesQueued = 0

    var playing = false
    init(playback: Bool) {
        eng.attach(player)
        eng.connect(player, to: eng.mainMixerNode, format: format)
        do { try eng.start() } catch { print("engine start failed: \(error)") }
        if playback && eng.isRunning { player.play(); playing = true }
    }
    func startMic() {
        guard eng.isRunning else { print("mic: engine not running — check input device"); return }
        let input = eng.inputNode
        let inf = input.outputFormat(forBus: 0)
        print("mic: \(Int(inf.sampleRate))Hz ch\(inf.channelCount)")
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
            let i16 = (0..<n).map { Int16((max(-1, min(1, src[$0])) * 32767).rounded()) }
            i16.withUnsafeBufferPointer { self.sendBuf.append(Data(buffer: $0)) }
        }
    }
    func pushRx(_ d: Data) {
        var off = 0
        rxLock.lock()
        while off + BYTES <= d.count { rx.append(d.subdata(in: off..<(off + BYTES))); off += BYTES }
        rxLock.unlock()
    }
    func drainPlayback(maxQueue: Int = 5) {
        guard playing else { rxLock.lock(); rx.removeAll(); rxLock.unlock(); return }
        rxLock.lock()
        while rx.count > 0 {
            let chunk = rx.removeFirst()
            framesQueued += CHUNK
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(CHUNK))!
            b.frameLength = AVAudioFrameCount(CHUNK)
            chunk.withUnsafeBytes { raw in
                let ints = raw.bindMemory(to: Int16.self)
                for i in 0..<CHUNK { b.floatChannelData![0][i] = Float(ints[i]) / 32768.0 }
            }
            player.scheduleBuffer(b, at: nil, options: [])
            if framesQueued - framesPlayed > maxQueue * CHUNK { break }
        }
        rxLock.unlock()
        if let t = player.lastRenderTime { framesPlayed = Int(t.sampleTime) }
    }
}

// MARK: - main
setvbuf(stdout, nil, _IOLBF, 0)
var peerHost = "", peerPort = PUNCH_PORT_DEFAULT, localPort = PUNCH_PORT_DEFAULT
var modeMic = false, inFile: String? = nil, outFile: String? = nil, noPlay = false
var args = CommandLine.arguments; var i = 1
while i < args.count {
    switch args[i] {
    case "--punch":
        i += 1
        let p = args[i].split(separator: ":")
        peerHost = String(p[0]); peerPort = p.count > 1 ? (UInt16(p[1]) ?? PUNCH_PORT_DEFAULT) : PUNCH_PORT_DEFAULT
    case "--port": i += 1; localPort = UInt16(args[i]) ?? localPort
    case "--mic": modeMic = true
    case "--in": i += 1; inFile = args[i]
    case "--out": i += 1; outFile = args[i]; noPlay = true
    default: die("unknown arg \(args[i])")
    }
    i += 1
}
guard !peerHost.isEmpty else { die("need --punch HOST[:PORT]") }
guard let peerAddr = UDPSock.resolve(peerHost, port: peerPort) else { die("cannot resolve \(peerHost)") }
print("duet punching \(peerHost):\(peerPort) from :\(localPort)")
let sock = UDPSock(bindPort: localPort)
sock.setNonBlocking()
let audio = Audio(playback: !noPlay)
if modeMic { AVCaptureDevice.requestAccess(for: .audio) { ok in if !ok { die("mic denied") } }; audio.startMic() }
var outFH: FileHandle? = nil
if let o = outFile {
    FileManager.default.createFile(atPath: o, contents: nil)
    outFH = try? FileHandle(forWritingTo: URL(fileURLWithPath: o))
}
var fileData: Data? = inFile.flatMap { FileManager.default.contents(atPath: $0) }
var fileOff = 0
let t0 = Date()
var lastPunch = TimeInterval(-1)
var sent = 0, recvBytes = 0, punchPings = 0

let timer = Timer.scheduledTimer(withTimeInterval: Double(CHUNK) / SR, repeats: true) { _ in
    let now = Date().timeIntervalSince(t0)
    // hole punch: 1-byte ping at 20Hz for first 2s, then keepalive 1/min
    if lastPunch < 0 || (now - lastPunch > (punchPings > 100 ? 60 : 0.02)) {
        sock.send(Data([0x50]), to: peerAddr)   // 'P' ping
        lastPunch = now; punchPings += 1
    }
    // file-mode pacing
    if var fd = fileData, fileOff < fd.count {
        let end = min(fileOff + BYTES, fd.count)
        audio.sendBuf.append(fd.subdata(in: fileOff..<end))
        fileOff = end
    }
    // ship outbound audio
    while audio.sendBuf.count >= BYTES {
        sock.send(audio.sendBuf.subdata(in: 0..<BYTES), to: peerAddr)
        audio.sendBuf.removeSubrange(0..<BYTES)
        sent += BYTES
    }
    // drain inbound (up to a few datagrams per tick)
    for _ in 0..<4 {
        guard let d = sock.receiveNow() else { break }
        if d == Data([0x50]) { continue }          // bare ping
        recvBytes += d.count
        if outFH != nil { try? outFH?.write(contentsOf: d) } else { audio.pushRx(d) }
    }
    if !noPlay { audio.drainPlayback() }
}
// status every 5s
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
    print("[\(String(format: "%.0f", Date().timeIntervalSince(t0)))s] tx=\(sent) rx=\(recvBytes) pings=\(punchPings)")
}
if let fdat = fileData {
    if fdat.isEmpty { die("empty --in file") }
    DispatchQueue.main.asyncAfter(deadline: .now() + Double(fdat.count / BYTES) * 0.03 + 10) { exit(0) }
}
RunLoop.current.run(until: Date.distantFuture)
