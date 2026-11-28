// duet — raw-audio peer link. MVP core: mic/file -> 48k mono PCM16 -> UDP -> play/file.
// No DSP, no compression, no gate. Latency budget ~40ms jitter buffer.
import AVFoundation
import Foundation
import Network

// MARK: - config
struct Config {
    var listenPort: UInt16? = nil
    var peer: (host: String, port: UInt16)? = nil
    var inFile: String? = nil      // stream this raw-PCM file (48k mono int16)
    var outFile: String? = nil     // write received audio to this raw-PCM file
    var useMic = false
}

func parseArgs() -> Config {
    var c = Config()
    let a = CommandLine.arguments
    var i = 1
    while i < a.count {
        switch a[i] {
        case "--listen": i += 1; c.listenPort = UInt16(a[i])
        case "--peer":   i += 1; let p = a[i].split(separator: ":"); c.peer = (String(p[0]), p.count > 1 ? (UInt16(p[1]) ?? 5601) : 5601)
        case "--in":     i += 1; c.inFile = a[i]
        case "--out":    i += 1; c.outFile = a[i]
        case "--mic":    c.useMic = true
        default: break
        }
        i += 1
    }
    return c
}

let SR: Double = 48000
let CHUNK = 960 // samples -> 20ms, 1920 bytes int16 mono
var fmt: AVAudioFormat { AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SR, channels: 1, interleaved: false)! }

// MARK: - audio engine
final class Engine {
    let av = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let jitter = JitterBuffer()
    var converter: AVAudioConverter?

    init() {
        av.attach(player)
        av.connect(player, to: av.mainMixerNode, format: fmt)
    }

    func startPlayback() throws {
        try av.start()
        player.play()
        // drain jitter buffer on a realtime-ish cadence
        Timer.scheduledTimer(withTimeInterval: Double(CHUNK) / SR, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if let buf = self.jitter.pop(asFloat: true) {
                self.player.scheduleBuffer(buf, at: nil, options: [])
            }
        }
    }

    func captureMic(send: @escaping (Data) -> Void) {
        let input = av.inputNode
        let inFmt = input.outputFormat(forBus: 0)
        print("mic format: \(inFmt.sampleRate)Hz ch\(inFmt.channelCount)")
        var pcm = Data()
        input.installTap(onBus: 0, bufferSize: 1024, format: inFmt) { [weak self] buf, _ in
            guard let self = self else { return }
            if self.converter == nil || abs(self.converter!.inputFormat.sampleRate - buf.format.sampleRate) > 1 {
                self.converter = AVAudioConverter(from: buf.format, to: self.fmtOut())
            }
            let out = AVAudioPCMBuffer(pcmFormat: self.fmtOut(), frameCapacity: AVAudioFrameCount(buf.frameLength * 2))!
            var err: NSError?
            var done = false
            _ = self.converter!.convert(to: out, error: &err) { _, statusPtr in
                if done { statusPtr.pointee = .noDataNow; return nil }
                done = true
                statusPtr.pointee = .haveData
                return buf
            }
            guard let fl = out.floatChannelData else { return }
            let n = Int(out.frameLength)
            if n == 0 { return }
            pcm.reserveCapacity(n * 2)
            let src = UnsafeBufferPointer(start: fl[0], count: n)
            var out16 = [Int16](unsafeUninitializedCapacity: n) { b, c in
                for i in 0..<n { b[i] = Int16((max(-1, min(1, src[i])) * 32767).rounded()) }
                c = n
            }
            out16.withUnsafeBufferPointer { pcm.append(Data(buffer: $0)) }
            while pcm.count >= CHUNK * 2 {
                send(pcm.subdata(in: 0..<(CHUNK * 2)))
                pcm.removeSubrange(0..<(CHUNK * 2))
            }
        }
    }

    func fmtOut() -> AVAudioFormat { fmt }
}

// MARK: - jitter buffer (raw int16 chunks <-> float buffers)
final class JitterBuffer {
    private var chunks: [Data] = []
    private let lock = NSLock()
    func push(_ d: Data) { lock.lock(); chunks.append(d); lock.unlock() }
    func pop(asFloat: Bool) -> AVAudioPCMBuffer? {
        lock.lock(); guard !chunks.isEmpty else { lock.unlock(); return nil }
        let d = chunks.removeFirst(); lock.unlock()
        let n = d.count / 2
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        buf.frameLength = AVAudioFrameCount(n)
        d.withUnsafeBytes { raw in
            let ints = raw.bindMemory(to: Int16.self)
            for i in 0..<n { buf.floatChannelData![0][i] = Float(ints[i]) / 32768.0 }
        }
        return buf
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return chunks.count }
}

// MARK: - UDP
final class UDP {
    var listener: NWListener?
    var conn: NWConnection?
    var onData: ((Data) -> Void)?
    var totalRx = 0, totalTx = 0

    func startListen(port: UInt16) throws {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        listener!.stateUpdateHandler = { s in print("[listen] \(s)") }
        listener!.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            func rcv() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
                    if let d = data { self?.totalRx += d.count; self?.onData?(d) }
                    rcv()
                }
            }
            rcv()
        }
        listener!.start(queue: .main)
    }

    func connect(host: String, port: UInt16) {
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        c.stateUpdateHandler = { s in print("[peer] \(s)") }
        c.start(queue: .main)
        conn = c
    }

    func send(_ d: Data) {
        conn?.send(content: d, completion: .idempotent)
        totalTx += d.count
    }
}

// MARK: - main
setvbuf(stdout, nil, _IOLBF, 0)
let cfg = parseArgs()
let eng = Engine()
let net = UDP()
let fileHandle = cfg.outFile.flatMap { url_or_nil($0) }

func url_or_nil(_ p: String) -> FileHandle? {
    let fm = FileManager.default
    if !fm.fileExists(atPath: p) { fm.createFile(atPath: p, contents: nil) }
    return try? FileHandle(forWritingTo: URL(fileURLWithPath: p))
}

net.onData = { d in
    if let fh = fileHandle { try? fh.write(contentsOf: d) } else { eng.jitter.push(d) }
}

do {
    if let lp = cfg.listenPort {
        try net.startListen(port: lp)
        if cfg.outFile == nil { try eng.startPlayback() }
        print("listening on :\(lp) -> \(cfg.outFile ?? "playback")")
    }
    if let peer = cfg.peer {
        net.connect(host: peer.host, port: peer.port)
        if let f = cfg.inFile {
            // stream file in realtime chunks
            guard let data = FileManager.default.contents(atPath: f) else { fatalError("no \(f)") }
            let secs = Double(data.count / 2) / SR
            print("streaming \(f) (\(String(format: "%.1f", secs))s)")
            var off = 0
            let q = DispatchQueue(label: "stream")
            var t = TimeInterval(0)
            while off < data.count {
                let d = data.subdata(in: off..<min(off + CHUNK * 2, data.count))
                q.asyncAfter(deadline: .now() + t) { net.send(d) }
                off += CHUNK * 2
                t += Double(CHUNK) / SR
            }
        } else if cfg.useMic {
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                print("mic permission: \(ok)")
                guard ok else { exit(1) }
                try? eng.av.start()
                eng.captureMic { d in net.send(d) }
            }
        }
    }
} catch { fatalError("\(error)") }

// status heartbeat
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
    print("[stats] rx=\(net.totalRx) tx=\(net.totalTx) jitterQ=\(eng.jitter.count)")
}
dispatchMain()
